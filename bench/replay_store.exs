# Run with: mix run bench/replay_store.exs
# No provider process, credentials, or external service is used.
Code.require_file("replay_store_break_even.exs", __DIR__)

defmodule ReplayStoreBench do
  alias Jido.Harness.Buffer
  alias Jido.Harness.ReplayStore.{ETS, File, Memory}
  alias ReplayStoreBench.BreakEven

  @stores [Buffer, Memory, ETS, File]
  @timed [:append, :tail_read, :empty_read, :cleanup]

  def run do
    config = %{
      count: positive_env("HARNESS_STORE_RECORDS", 16_000),
      reads: positive_env("HARNESS_STORE_READS", 1_000),
      budget: positive_env("HARNESS_STORE_BYTES", 4_194_304),
      runs: positive_env("HARNESS_STORE_RUNS", 3),
      dir: Path.join(System.tmp_dir!(), "jido_harness_bench_#{System.unique_integer([:positive])}")
    }

    print(%{
      environment: %{
        revision: revision(),
        otp: System.otp_release(),
        elixir: System.version(),
        schedulers: System.schedulers_online(),
        word_size: :erlang.system_info(:wordsize),
        warmup_runs: 1,
        measured_runs: config.runs
      }
    })

    results =
      for resources <- [1, 32], bytes <- [256, 4_096], module <- @stores, into: %{} do
        # Each scenario runs once to warm code and allocators, then `runs` times with new owners.
        [_warmup | measured] = for _ <- 0..config.runs, do: scenario(module, resources, bytes, config)
        result = summarize(module, resources, bytes, config, measured)
        print(result)
        {{resources, bytes, module}, result}
      end

    for bytes <- [256, 4_096],
        {baseline, candidate} <- [{Buffer, Memory}, {Buffer, ETS}, {Buffer, File}, {File, Memory}, {File, ETS}],
        read <- [:tail_read, :empty_read] do
      b = results[{1, bytes, baseline}]
      c = results[{1, bytes, candidate}]

      print(%{
        break_even: %{baseline: inspect(baseline), candidate: inspect(candidate), payload_bytes: bytes, read: read},
        reads_per_1000_appends: format(BreakEven.reads_per_1000_appends(input(b, read), input(c, read)))
      })
    end

    Elixir.File.rm_rf!(config.dir)
  end

  defp scenario(module, resources, bytes, config) do
    per_owner = max(div(config.count, resources), 100)
    before_vm = :erlang.memory(:total)
    workers = for _ <- 1..resources, do: spawn_worker(module, per_owner, config, bytes)
    collect(workers, :opened)

    timings = for phase <- [:append, :tail_read, :empty_read], into: %{}, do: {phase, phase(workers, phase)}
    retained = phase(workers, :snapshot)
    during_vm = :erlang.memory(:total)
    cleanup = phase(workers, :cleanup)
    after_vm = :erlang.memory(:total)

    for {pid, ref} <- workers do
      send(pid, :stop)

      receive do
        {:DOWN, ^ref, :process, ^pid, :normal} -> :ok
      end
    end

    Map.merge(timings, %{
      records: per_owner,
      retained: retained.stats,
      cleanup: cleanup,
      vm: %{before: before_vm, retained: during_vm, after_cleanup: after_vm}
    })
  end

  # Starts one phase in every owner at once. Elapsed is the wall time until the
  # last owner finishes; worker time is each owner's own time, summed.
  defp phase(workers, name) do
    started = System.monotonic_time(:microsecond)
    for {pid, _} <- workers, do: send(pid, name)
    stats = collect(workers, name)
    %{elapsed_us: System.monotonic_time(:microsecond) - started, stats: stats}
  end

  defp collect(workers, name) do
    for {pid, _} <- workers do
      receive do
        {^pid, ^name, stats} -> stats
      after
        300_000 -> raise "#{name} timed out"
      end
    end
  end

  defp spawn_worker(module, count, config, bytes) do
    parent = self()

    spawn_monitor(fn ->
      handle = open(module, config)
      send(parent, {self(), :opened, %{}})
      loop(parent, module, handle, count, config.reads, String.duplicate("x", bytes))
    end)
  end

  defp loop(parent, module, handle, count, reads, payload) do
    receive do
      :append ->
        {stats, handle} =
          measure(fn ->
            Enum.reduce(1..count, handle, fn n, handle ->
              append(module, handle, %{"sequence" => n, "format_version" => 1, "payload" => payload})
            end)
          end)

        reply(parent, :append, stats, module, handle, count, reads, payload)

      :tail_read ->
        {stats, _} =
          measure(fn -> for n <- 1..reads, do: read(module, handle, count - rem(n, min(count, 100)) - 1) end)

        reply(parent, :tail_read, stats, module, handle, count, reads, payload)

      :empty_read ->
        {stats, _} = measure(fn -> for _ <- 1..reads, do: read(module, handle, count) end)
        reply(parent, :empty_read, stats, module, handle, count, reads, payload)

      :snapshot ->
        :erlang.garbage_collect()
        reply(parent, :snapshot, memory(module, handle), module, handle, count, reads, payload)

      :cleanup ->
        directory = if module == File, do: module.info(handle).directory
        {stats, _} = measure(fn -> if module != Buffer, do: :ok = module.delete(handle) end)
        cleaned(parent, stats, directory)
    end
  end

  # The handle is out of scope here, so garbage collection can release it.
  defp cleaned(parent, stats, directory) do
    :erlang.garbage_collect()

    memory = %{
      process_memory_bytes: elem(Process.info(self(), :memory), 1),
      ets_memory_bytes: owned_ets_bytes(),
      disk_bytes: if(directory && Elixir.File.exists?(directory), do: disk_bytes(directory), else: 0)
    }

    send(parent, {self(), :cleanup, Map.merge(stats, memory)})

    receive do
      :stop -> :ok
    end
  end

  defp reply(parent, name, stats, module, handle, count, reads, payload) do
    send(parent, {self(), name, stats})
    loop(parent, module, handle, count, reads, payload)
  end

  defp owned_ets_bytes do
    :ets.all()
    |> Enum.filter(&(:ets.info(&1, :owner) == self()))
    |> Enum.reduce(0, fn table, total -> total + :ets.info(table, :memory) * :erlang.system_info(:wordsize) end)
  end

  defp open(Buffer, config), do: Buffer.new(config.budget)

  defp open(File, config) do
    # Keep the default ratio of 32 segments per disk budget (8 MiB of 256 MiB).
    options = %{
      journal_dir: config.dir,
      disk_limit_bytes: config.budget,
      segment_bytes: max(div(config.budget, 32), 1),
      max_signals: 100_000
    }

    {:ok, handle} =
      File.open(%{kind: :run, id: "bench-#{System.unique_integer([:positive])}", format_version: 2}, options)

    handle
  end

  defp open(module, config) do
    {:ok, handle} =
      module.open(%{kind: :run, id: "bench", format_version: 2}, %{max_bytes: config.budget, max_signals: 100_000})

    handle
  end

  defp append(Buffer, handle, record), do: Buffer.append(handle, record)

  defp append(module, handle, record) do
    {:ok, handle} = module.append(handle, record)
    handle
  end

  # This is the original memory replay path, including its full-prefix scan.
  defp read(Buffer, handle, cursor),
    do: handle |> Buffer.signals() |> Enum.filter(&(&1["sequence"] > cursor)) |> Enum.take(1)

  defp read(module, handle, cursor) do
    {:ok, page, _handle} = module.read(handle, cursor, %{max_signals: 1, max_bytes: 1_048_576})
    page.records
  end

  defp memory(Buffer, handle) do
    %{
      retained_signals: length(Buffer.signals(handle)),
      logical_bytes: handle.bytes,
      ets_memory_bytes: 0,
      disk_bytes: 0,
      process_memory_bytes: elem(Process.info(self(), :memory), 1)
    }
  end

  defp memory(module, handle) do
    info = module.info(handle)

    %{
      retained_signals: info.retained_signals,
      logical_bytes: info.retained_bytes,
      ets_memory_bytes:
        if(module == ETS, do: :ets.info(handle.data, :memory) * :erlang.system_info(:wordsize), else: 0),
      disk_bytes: disk_bytes(info[:directory]),
      process_memory_bytes: elem(Process.info(self(), :memory), 1)
    }
  end

  defp disk_bytes(nil), do: 0

  defp disk_bytes(directory) do
    Path.wildcard(Path.join(directory, "*"), match_dot: true)
    |> Enum.reduce(0, fn path, total -> total + Elixir.File.stat!(path).size end)
  end

  defp measure(fun) do
    {_, before} = Process.info(self(), :reductions)
    {us, result} = :timer.tc(fun)
    {_, after_count} = Process.info(self(), :reductions)
    {%{us: us, reductions: after_count - before}, result}
  end

  defp summarize(module, resources, bytes, config, runs) do
    timings =
      for phase <- @timed, into: %{} do
        {phase,
         %{
           worker_us_sum: spread(runs, &sum(phase_stats(&1, phase), :us)),
           elapsed_us: spread(runs, &phase_elapsed(&1, phase)),
           reductions_sum: spread(runs, &sum(phase_stats(&1, phase), :reductions))
         }}
      end

    retained = fn key -> runs |> Enum.map(&sum(&1.retained, key)) |> BreakEven.median() |> round() end
    cleaned = fn key -> runs |> Enum.map(&sum(&1.cleanup.stats, key)) |> BreakEven.median() |> round() end

    Map.merge(timings, %{
      adapter: inspect(module),
      resources: resources,
      payload_bytes: bytes,
      records_per_resource: hd(runs).records,
      reads_per_resource: config.reads,
      logical_limit_per_resource: config.budget,
      retained_signals: retained.(:retained_signals),
      retained_signals_per_run: Enum.map(runs, &sum(&1.retained, :retained_signals)),
      logical_bytes: retained.(:logical_bytes),
      process_memory_bytes: retained.(:process_memory_bytes),
      ets_memory_bytes: retained.(:ets_memory_bytes),
      disk_bytes: retained.(:disk_bytes),
      cleanup_process_memory_bytes: cleaned.(:process_memory_bytes),
      cleanup_ets_memory_bytes: cleaned.(:ets_memory_bytes),
      cleanup_disk_bytes: cleaned.(:disk_bytes),
      vm_retained_bytes: runs |> Enum.map(& &1.vm.retained) |> BreakEven.median() |> round(),
      vm_after_cleanup_bytes: runs |> Enum.map(& &1.vm.after_cleanup) |> BreakEven.median() |> round()
    })
  end

  defp phase_stats(run, :cleanup), do: run.cleanup.stats
  defp phase_stats(run, phase), do: run[phase].stats
  defp phase_elapsed(run, :cleanup), do: run.cleanup.elapsed_us
  defp phase_elapsed(run, phase), do: run[phase].elapsed_us

  defp spread(runs, fun) do
    values = Enum.map(runs, fun)
    %{median: BreakEven.median(values), min: Enum.min(values), max: Enum.max(values), runs: values}
  end

  defp input(result, read) do
    %{
      resources: result.resources,
      records: result.records_per_resource,
      reads: result.reads_per_resource,
      retained_signals: result.retained_signals,
      append_us: result.append.worker_us_sum.runs,
      read_us: result[read].worker_us_sum.runs
    }
  end

  defp format({:ok, value}), do: Float.round(value, 1)
  defp format({:error, reason}), do: "invalid: #{reason}"

  defp revision do
    case System.cmd("git", ["rev-parse", "--short=12", "HEAD"], stderr_to_stdout: true) do
      {sha, 0} -> String.trim(sha)
      _ -> "unknown"
    end
  rescue
    ErlangError -> "unknown"
  end

  defp print(map), do: IO.puts(Jason.encode!(map))
  defp sum(stats, key), do: Enum.reduce(stats, 0, &(&1[key] + &2))

  defp positive_env(name, default) do
    case Integer.parse(System.get_env(name, Integer.to_string(default))) do
      {value, ""} when value > 0 -> value
      _ -> raise "#{name} must be a positive integer"
    end
  end
end

ReplayStoreBench.run()
