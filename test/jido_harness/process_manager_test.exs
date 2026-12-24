defmodule Jido.Harness.ProcessManagerTest do
  use ExUnit.Case, async: false

  import Jido.Harness.TestHelpers

  alias Jido.Harness.ProcessDriver.Erlexec
  alias Jido.Harness.ProcessManager
  alias Jido.Harness.ProcessSpec
  alias Jido.Harness.{Signal, SignalFactory}
  alias Jido.Harness.TestHelpers

  defmodule ControlledExitDriver do
    @behaviour Jido.Harness.ProcessDriver

    @impl true
    def start(_spec, owner) do
      test_pid = Application.fetch_env!(:jido_harness, :process_manager_test_pid)
      os_pid = System.unique_integer([:positive])

      exec_pid =
        spawn_link(fn ->
          send(test_pid, {:driver_ready, self(), owner, os_pid})

          receive do
            {:exit, reason, caller} ->
              send(caller, {:driver_exiting, self(), reason})
              exit(reason)
          end
        end)

      {:ok, exec_pid, os_pid}
    end

    @impl true
    def send_input(_process, _data), do: :ok

    @impl true
    def signal(process, signal) do
      if test_pid = Application.get_env(:jido_harness, :process_manager_test_pid),
        do: send(test_pid, {:driver_signal, process, signal})

      :ok
    end
  end

  setup do
    journal_dir = Path.join(System.tmp_dir!(), "jido-harness-process-test-#{System.unique_integer([:positive])}")
    original = Application.get_env(:jido_harness, :process_manager)
    Application.put_env(:jido_harness, :process_manager, %{journal_dir: journal_dir})

    on_exit(fn ->
      cleanup_processes()

      if original,
        do: Application.put_env(:jido_harness, :process_manager, original),
        else: Application.delete_env(:jido_harness, :process_manager)

      File.rm_rf!(journal_dir)
    end)

    :ok
  end

  test "executes structured argv and replays ordered stdout and stderr" do
    assert {:ok, id} =
             Jido.Harness.Process.start(%{
               executable: "/bin/sh",
               argv: ["-c", "printf stdout-value; printf stderr-value >&2"],
               stdin: false,
               metadata: %{purpose: "test"}
             })

    assert {:ok, info} = Jido.Harness.Process.await(id, 5_000)
    assert info.state == :exited
    assert info.exit_status == 0
    assert info.metadata == %{purpose: "test"}

    assert {:ok, signals} = Jido.Harness.Process.replay(id, limit: 20)
    assert Enum.map(signals, &Signal.sequence/1) == Enum.to_list(1..length(signals))

    assert Enum.any?(
             signals,
             &(Signal.kind(&1) == :process_stdout and SignalFactory.process_data(&1) == "stdout-value")
           )

    assert Enum.any?(
             signals,
             &(Signal.kind(&1) == :process_stderr and SignalFactory.process_data(&1) == "stderr-value")
           )

    assert Signal.kind(List.last(signals)) == :process_exited

    assert {:ok, stat} = File.stat(info.journal_dir)
    assert Bitwise.band(stat.mode, 0o777) == 0o700

    assert Enum.all?(Path.wildcard(Path.join(info.journal_dir, "*.jsonl")), fn path ->
             {:ok, file_stat} = File.stat(path)
             Bitwise.band(file_stat.mode, 0o777) == 0o600
           end)
  end

  test "drains output that arrives immediately after the execution exit signal" do
    {id, worker, exec_pid, os_pid} = start_controlled_process(%{output_drain_ms: 100})
    state = begin_exit_drain(worker, exec_pid)
    quiet_token = state.exit_drain_token
    deadline_token = state.exit_drain_deadline_token
    send(worker, {:stdout, os_pid, "late-output"})
    state = await_worker_state(worker, &(&1.sequence > state.sequence))
    refute state.exit_drain_token == quiet_token
    assert state.exit_drain_deadline_token == deadline_token
    send(worker, {:finish_exit, state.exit_drain_token})

    assert {:ok, %{state: :exited}} = Jido.Harness.Process.await(id, 5_000)
    assert {:ok, signals} = Jido.Harness.Process.replay(id, limit: 20)

    assert Enum.any?(signals, &(Signal.kind(&1) == :process_stdout and SignalFactory.process_data(&1) == "late-output"))
    assert Signal.kind(List.last(signals)) == :process_exited
  end

  test "continuous output cannot extend the exit drain without limit" do
    {id, worker, exec_pid, os_pid} = start_controlled_process(%{output_drain_ms: 10})
    _state = begin_exit_drain(worker, exec_pid)
    producer = spawn(fn -> output_loop(worker, os_pid) end)
    send(producer, :emit)

    assert {:ok, %{state: :exited}} = Jido.Harness.Process.await(id, 1_000)
    send(producer, :stop)

    assert {:ok, signals} = Jido.Harness.Process.replay(id, limit: 100)

    assert Enum.any?(
             signals,
             &(Signal.kind(&1) == :process_stdout and SignalFactory.process_data(&1) == "trailing-output")
           )

    assert Signal.kind(List.last(signals)) == :process_exited
  end

  test "an observed exit is not replaced by drain-window control messages" do
    lifecycle_owner =
      spawn(fn ->
        receive do
          :stop -> :ok
        end
      end)

    owner_monitor = Process.monitor(lifecycle_owner)

    {id, worker, exec_pid, _os_pid} =
      start_controlled_process(
        %{output_drain_ms: 500, runtime_timeout_ms: 5_000, idle_timeout_ms: 5_000},
        lifecycle_owner
      )

    running = :sys.get_state(worker)
    _state = begin_exit_drain(worker, exec_pid)

    assert {:error, :not_running} = Jido.Harness.Process.send_input(id, "ignored")
    assert :ok = Jido.Harness.Process.cancel(id)
    assert :ok = Jido.Harness.Process.kill(id)

    send(worker, {:runtime_timeout, running.runtime_token})
    send(worker, {:idle_timeout, running.idle_token})
    send(worker, {:runtime_timeout, nil})
    send(worker, {:idle_timeout, nil})
    send(worker, {:finish_exit, nil})
    send(worker, {:finish_exit_deadline, nil})
    send(worker, {:escalate, :sigterm})
    send(worker, {:escalate, :sigkill})
    send(worker, {:EXIT, exec_pid, :duplicate_exit})

    Process.exit(lifecycle_owner, :shutdown)
    assert_receive {:DOWN, ^owner_monitor, :process, ^lifecycle_owner, :shutdown}, 1_000
    send(worker, {:DOWN, running.owner_monitor, :process, lifecycle_owner, :shutdown})

    state = :sys.get_state(worker)
    assert state.exit_reason == :normal
    assert state.stop_reason == nil
    assert state.runtime_token == nil
    assert state.idle_token == nil
    refute_received {:driver_signal, _process, _signal}

    send(worker, {:finish_exit_deadline, state.exit_drain_deadline_token})
    assert {:ok, %{state: :exited, exit_status: 0}} = Jido.Harness.Process.await(id, 1_000)

    send(worker, {:EXIT, exec_pid, :duplicate_after_terminal})
    terminal = :sys.get_state(worker)
    assert terminal.status == :exited
    assert terminal.exit_drain_token == nil
    assert terminal.exit_drain_deadline_token == nil
  end

  test "zero output drain finalizes an observed exit immediately" do
    {id, _worker, exec_pid, _os_pid} = start_controlled_process(%{output_drain_ms: 0})
    exec_monitor = Process.monitor(exec_pid)
    send(exec_pid, {:exit, :normal, self()})
    assert_receive {:driver_exiting, ^exec_pid, :normal}, 1_000
    assert_receive {:DOWN, ^exec_monitor, :process, ^exec_pid, :normal}, 1_000

    assert {:ok, %{state: :exited, exit_status: 0}} = Jido.Harness.Process.await(id, 1_000)
    assert {:ok, signals} = Jido.Harness.Process.replay(id, limit: 20)
    assert Signal.kind(List.last(signals)) == :process_exited
  end

  test "supports stdin, EOF, cursor replay, and pull streaming" do
    assert {:ok, id} = Jido.Harness.Process.start(executable: "/bin/cat", stdin: true)
    assert :ok = Jido.Harness.Process.send_input(id, "one\ntwo\n")
    assert :ok = Jido.Harness.Process.close_input(id)
    assert {:ok, %{state: :exited}} = Jido.Harness.Process.await(id, 5_000)

    assert {:ok, all_signals} = Jido.Harness.Process.replay(id, limit: 20)
    first = List.first(all_signals)
    assert {:ok, later} = Jido.Harness.Process.replay(id, cursor: Signal.sequence(first), limit: 20)
    assert Enum.all?(later, &(Signal.sequence(&1) > Signal.sequence(first)))

    assert {:ok, stream} = Jido.Harness.Process.stream(id, poll_interval_ms: 1)
    streamed = Enum.to_list(stream)
    assert Enum.map(streamed, &Signal.sequence/1) == Enum.map(all_signals, &Signal.sequence/1)

    assert {:error, %Jido.Harness.Error{category: :validation}} =
             Jido.Harness.Process.replay(id, cursor: -1, limit: 100)

    assert {:error, %Jido.Harness.Error{category: :validation}} =
             Jido.Harness.Process.replay(id, limit: 10_001)

    assert {:error, %Jido.Harness.Error{category: :validation}} = Jido.Harness.Process.send_input(id, :not_binary)
  end

  test "await timeout is non-destructive and releases its waiter" do
    assert {:ok, id} =
             Jido.Harness.Process.start(%{
               executable: "/bin/sh",
               argv: ["-c", "sleep 0.1"],
               stdin: false
             })

    assert {:error, :timeout} = Jido.Harness.Process.await(id, 10)
    assert {:ok, %{state: state}} = Jido.Harness.Process.info(id)
    assert state in [:starting, :running]

    [{worker, _value}] = Registry.lookup(Jido.Harness.ProcessRegistry, id)
    assert eventually(fn -> :sys.get_state(worker).waiters == %{} end)

    assert {:ok, %{state: :exited}} = Jido.Harness.Process.await(id, 5_000)
  end

  test "survives the starting caller and enforces runtime and idle timeouts" do
    parent = self()

    {pid, monitor} =
      spawn_monitor(fn ->
        result =
          Jido.Harness.Process.start(%{
            executable: "/bin/sh",
            argv: ["-c", "sleep 0.1; printf detached"],
            stdin: false
          })

        send(parent, {:started, result})
      end)

    assert_receive {:started, {:ok, detached_id}}, 1_000
    assert_receive {:DOWN, ^monitor, :process, ^pid, :normal}, 1_000
    assert {:ok, %{state: :exited}} = Jido.Harness.Process.await(detached_id, 5_000)

    assert {:ok, timeout_id} =
             Jido.Harness.Process.start(%{
               executable: "/bin/sleep",
               argv: ["30"],
               stdin: false,
               runtime_timeout_ms: 50
             })

    assert {:ok, %{state: :timed_out}} = Jido.Harness.Process.await(timeout_id, 5_000)

    assert {:ok, idle_id} =
             Jido.Harness.Process.start(%{
               executable: "/bin/sleep",
               argv: ["30"],
               stdin: false,
               idle_timeout_ms: 50
             })

    assert {:ok, %{state: :timed_out}} = Jido.Harness.Process.await(idle_id, 5_000)
  end

  test "rejects shell strings and unknown process options" do
    assert {:error, %Jido.Harness.Error{category: :validation}} =
             Jido.Harness.Process.start(%{executable: "/bin/echo", command: "unsafe"})

    assert {:ok, spec} = ProcessManager.unsafe_shell_spec("printf explicit")
    assert spec.executable =~ "sh"
    assert spec.argv == ["-c", "printf explicit"]

    assert {:ok, failure_id} =
             Jido.Harness.Process.start(%{executable: "/bin/sh", argv: ["-c", "exit 3"], stdin: false})

    assert {:ok, %{state: :failed, exit_status: 3, error: {:exit_status, 3}}} =
             Jido.Harness.Process.await(failure_id, 5_000)

    assert {:error, %Jido.Harness.Error{category: :validation}} =
             Jido.Harness.Process.start(%{executable: "/bin/echo", pty: ["not", "keyword"]})

    assert {:error, %Jido.Harness.Error{message: "process specification must be a map"}} =
             Jido.Harness.Process.start([:invalid])

    assert {:error, %Jido.Harness.Error{message: "await timeout must be :infinity or a non-negative integer"}} =
             Jido.Harness.Process.await("missing", -1)

    assert {:error, %Jido.Harness.Error{message: "options must be a keyword list"}} =
             Jido.Harness.Process.replay("missing", %{cursor: 0})
  end

  test "runs concurrent processes and an opt-in PTY" do
    ids =
      Enum.map(1..8, fn number ->
        assert {:ok, id} =
                 Jido.Harness.Process.start(%{
                   executable: "/bin/echo",
                   argv: [Integer.to_string(number)],
                   stdin: false
                 })

        id
      end)

    Enum.each(ids, fn id ->
      assert {:ok, info} = Jido.Harness.Process.await(id, 5_000)
      assert {:ok, signals} = Jido.Harness.Process.replay(id, limit: 20)
      assert info.state == :exited, inspect(%{info: info, signals: signals}, pretty: true)
    end)

    if File.exists?("/usr/bin/tty") do
      assert {:ok, pty_id} =
               Jido.Harness.Process.start(%{executable: "/usr/bin/tty", pty: true, stdin: true})

      assert {:ok, %{state: :exited}} = Jido.Harness.Process.await(pty_id, 5_000)
      assert {:ok, signals} = Jido.Harness.Process.replay(pty_id, limit: 20)

      assert Enum.any?(signals, fn signal ->
               Signal.kind(signal) == :process_stdout and String.contains?(SignalFactory.process_data(signal), "/dev/")
             end)
    end
  end

  test "escalates cancellation and kills the whole process group" do
    config = Application.get_env(:jido_harness, :process_manager, %{})

    Application.put_env(
      :jido_harness,
      :process_manager,
      Map.merge(config, %{cancel_grace_ms: 25, term_grace_ms: 25})
    )

    assert {:ok, id} =
             Jido.Harness.Process.start(%{
               executable: "/bin/sh",
               argv: ["-c", "trap '' INT TERM; /bin/sh -c 'trap \"\" INT TERM; sleep 30' & printf \"%s\\n\" $!; wait"],
               stdin: false
             })

    child_pid = await_stdout_integer(id)
    assert :ok = Jido.Harness.Process.cancel(id)
    assert {:ok, %{state: :cancelled}} = Jido.Harness.Process.await(id, 5_000)
    Process.sleep(25)
    assert {_output, status} = System.cmd("/bin/kill", ["-0", Integer.to_string(child_pid)], stderr_to_stdout: true)
    assert status != 0
  end

  test "an abrupt process-manager worker crash cannot orphan its process group" do
    assert {:ok, id} =
             Jido.Harness.Process.start(%{
               executable: "/bin/sh",
               argv: ["-c", "/bin/sh -c 'sleep 30' & printf \"%s\\n\" $!; wait"],
               stdin: false
             })

    child_pid = await_stdout_integer(id)
    [{worker, _value}] = Registry.lookup(Jido.Harness.ProcessRegistry, id)
    monitor = Process.monitor(worker)
    Process.exit(worker, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^worker, :killed}, 1_000

    assert eventually(fn -> Registry.lookup(Jido.Harness.ProcessRegistry, id) == [] end)
    assert eventually(fn -> not process_alive?(child_pid) end)
  end

  test "continues with bounded memory and telemetry when the journal cannot open" do
    base = Path.join(System.tmp_dir!(), "jido-harness-journal-block-#{System.unique_integer([:positive])}")
    File.write!(base, "file")
    config = Application.get_env(:jido_harness, :process_manager, %{})
    Application.put_env(:jido_harness, :process_manager, Map.put(config, :journal_dir, base))

    handler = "journal-failure-#{System.unique_integer([:positive])}"
    owner = self()

    :telemetry.attach(
      handler,
      [:jido, :harness, :replay_store, :error],
      fn name, measurements, metadata, _config ->
        send(owner, {:telemetry, name, measurements, metadata})
      end,
      nil
    )

    on_exit(fn ->
      :telemetry.detach(handler)
      File.rm(base)
    end)

    assert {:ok, id} =
             Jido.Harness.Process.start(%{executable: "/bin/echo", argv: ["memory-only"], stdin: false})

    assert_receive {:telemetry, [:jido, :harness, :replay_store, :error], %{count: 1}, _metadata}, 1_000
    assert {:ok, %{state: :exited, journal_dir: nil}} = Jido.Harness.Process.await(id, 5_000)
    assert {:ok, signals} = Jido.Harness.Process.replay(id, limit: 20)

    assert Enum.any?(signals, fn signal ->
             Signal.kind(signal) == :process_stdout and
               String.contains?(SignalFactory.process_data(signal), "memory-only")
           end)
  end

  test "a disk read failure returns memory events immediately and permits later writes" do
    {id, worker, _exec_pid, os_pid} = start_controlled_process(%{})
    send(worker, {:stdout, os_pid, "before read error"})
    state = :sys.get_state(worker)
    contents = File.read!(state.signal_log.handle.journal.path)
    File.rm!(state.signal_log.handle.journal.path)

    assert {:ok, signals} = Jido.Harness.Process.replay(id, limit: 100)

    assert Enum.any?(signals, fn signal ->
             Signal.kind(signal) == :process_stdout and SignalFactory.process_data(signal) == "before read error"
           end)

    state = :sys.get_state(worker)
    assert state.signal_log.handle.journal.read_failed?
    refute state.signal_log.handle.journal.failed?

    File.write!(state.signal_log.handle.journal.path, contents)
    send(worker, {:stdout, os_pid, "after read error"})
    _state = :sys.get_state(worker)
    assert {:ok, [signal]} = Jido.Harness.Process.replay(id, cursor: state.sequence, limit: 1)
    assert Signal.kind(signal) == :process_stdout
    assert SignalFactory.process_data(signal) == "after read error"
    refute :sys.get_state(worker).signal_log.handle.journal.read_failed?
  end

  test "redacts request environment credentials from persisted process output" do
    secret = "fixture-secret-#{System.unique_integer([:positive])}"

    assert {:ok, id} =
             Jido.Harness.Process.start(%{
               executable: "/bin/sh",
               argv: ["-c", "printf %s \"$HARNESS_API_TOKEN\""],
               env: %{"HARNESS_API_TOKEN" => secret},
               stdin: false
             })

    assert {:ok, %{state: :exited, journal_dir: journal_dir}} = Jido.Harness.Process.await(id, 5_000)
    assert {:ok, signals} = Jido.Harness.Process.replay(id, limit: 20)

    assert Enum.any?(signals, fn signal ->
             Signal.kind(signal) == :process_stdout and SignalFactory.process_data(signal) == "[REDACTED]"
           end)

    persisted = journal_dir |> Path.join("*.jsonl") |> Path.wildcard() |> Enum.map_join(&File.read!/1)
    refute persisted =~ secret
  end

  test "replacement environment excludes ambient host variables" do
    sentinel_name = "JIDO_HARNESS_HOST_SENTINEL"
    previous = System.get_env(sentinel_name)
    System.put_env(sentinel_name, "must-not-leak")

    on_exit(fn ->
      if previous,
        do: System.put_env(sentinel_name, previous),
        else: System.delete_env(sentinel_name)
    end)

    assert {:ok, id} =
             Jido.Harness.Process.start(%{
               executable: "/bin/sh",
               argv: ["-c", "printf '%s|%s' \"${JIDO_HARNESS_HOST_SENTINEL-unset}\" \"$RUN_SCOPE\""],
               env: %{"RUN_SCOPE" => "scoped"},
               env_mode: :replace,
               stdin: false
             })

    assert {:ok, %{state: :exited}} = Jido.Harness.Process.await(id, 5_000)
    assert {:ok, signals} = Jido.Harness.Process.replay(id, limit: 20)

    assert Enum.any?(signals, fn signal ->
             Signal.kind(signal) == :process_stdout and SignalFactory.process_data(signal) == "unset|scoped"
           end)
  end

  test "overlay environment can remove ambient host variables explicitly" do
    nil_name = "JIDO_HARNESS_NIL_SENTINEL"
    false_name = "JIDO_HARNESS_FALSE_SENTINEL"
    previous_nil = System.get_env(nil_name)
    previous_false = System.get_env(false_name)
    System.put_env(nil_name, "must-not-leak")
    System.put_env(false_name, "must-not-leak")

    on_exit(fn ->
      if previous_nil, do: System.put_env(nil_name, previous_nil), else: System.delete_env(nil_name)
      if previous_false, do: System.put_env(false_name, previous_false), else: System.delete_env(false_name)
    end)

    assert {:ok, id} =
             Jido.Harness.Process.start(%{
               executable: "/bin/sh",
               argv: [
                 "-c",
                 "printf '%s|%s' \"${JIDO_HARNESS_NIL_SENTINEL-unset}\" \"${JIDO_HARNESS_FALSE_SENTINEL-unset}\""
               ],
               env: %{nil_name => nil, false_name => false},
               env_mode: :overlay,
               stdin: false
             })

    assert {:ok, %{state: :exited}} = Jido.Harness.Process.await(id, 5_000)
    assert {:ok, signals} = Jido.Harness.Process.replay(id, limit: 20)

    assert Enum.any?(signals, fn signal ->
             Signal.kind(signal) == :process_stdout and SignalFactory.process_data(signal) == "unset|unset"
           end)
  end

  test "runs the deterministic long-session fixture in a short PR-safe mode" do
    fixture = TestHelpers.fixture_path("long_running_cli.exs")

    assert {:ok, id} =
             Jido.Harness.Process.start(%{
               executable: System.find_executable("elixir"),
               argv: [fixture, "100", "20"],
               stdin: false,
               runtime_timeout_ms: 10_000,
               idle_timeout_ms: 3_000
             })

    assert {:ok, %{state: :exited, exit_status: 0}} = Jido.Harness.Process.await(id, 5_000)
    assert {:ok, signals} = Jido.Harness.Process.replay(id, limit: 100)
    assert Enum.count(signals, &(Signal.kind(&1) == :process_stdout)) >= 2
  end

  describe "process specification validation" do
    setup do
      {:ok, spec: ProcessSpec.new!(%{executable: "/bin/echo"})}
    end

    test "rejects invalid fields on an already-built specification", %{spec: spec} do
      invalid = [
        {%{executable: " "}, "executable must be a non-empty string"},
        {%{argv: ["ok", 1]}, "argv must be a list of strings"},
        {%{env: %{"NAME" => 1}}, "env must use string names and string, false, or nil values"},
        {%{env: %{name: "value"}}, "env must use string names and string, false, or nil values"},
        {%{env_mode: :merge}, "env_mode must be :overlay or :replace"},
        {%{stdin: :closed}, "stdin must be a boolean"},
        {%{startup_timeout_ms: 0}, "startup_timeout_ms must be a positive integer"},
        {%{runtime_timeout_ms: -5}, "runtime_timeout_ms must be :infinity or a positive integer"},
        {%{idle_timeout_ms: "1s"}, "idle_timeout_ms must be :infinity or a positive integer"},
        {%{metadata: [purpose: :test]}, "metadata and retention must be maps"}
      ]

      for {changes, message} <- invalid do
        assert {:error, %Jido.Harness.Error{category: :validation, message: ^message}} =
                 ProcessSpec.new(struct(spec, changes))
      end

      assert {:ok, %ProcessSpec{executable: "/bin/echo"}} = ProcessSpec.new(spec)
    end

    test "rejects values the schema cannot parse and non-map input" do
      assert {:error, %Jido.Harness.Error{message: "invalid process specification", details: %{reason: _reason}}} =
               ProcessSpec.new(%{executable: "/bin/echo", env_mode: :merge})

      assert {:error,
              %Jido.Harness.Error{message: "process specification must be a map", details: %{value: ~s("echo")}}} =
               ProcessSpec.new("echo")

      assert_raise Jido.Harness.Error, "unknown process option", fn ->
        ProcessSpec.new!(%{executable: "/bin/echo", shell: true})
      end

      assert %ProcessSpec{argv: ["hi"], cwd: cwd} = ProcessSpec.new!(executable: "/bin/echo", argv: ["hi"])
      assert cwd == File.cwd!()
    end
  end

  describe "erlexec driver" do
    test "signalling a process group that does not exist reports the kill failure" do
      assert {:error, {:signal_failed, :sigterm, status, output}} = Erlexec.signal(2_000_000_000, :sigterm)
      assert status != 0
      assert is_binary(output)

      assert {:error, {:signal_failed, 9, _status, _output}} = Erlexec.signal(2_000_000_000, 9)
    end

    test "a missing working directory is a validation error" do
      spec = %{ProcessSpec.new!(%{executable: "/bin/echo"}) | cwd: "/nonexistent/jido-harness"}

      assert {:error, %Jido.Harness.Error{category: :validation, details: %{cwd: "/nonexistent/jido-harness"}}} =
               Erlexec.start(spec, self())
    end

    test "a PTY process without stdin receives end-of-input and exits" do
      assert {:ok, id} = Jido.Harness.Process.start(%{executable: "/bin/cat", pty: true, stdin: false})
      assert {:ok, %{state: :exited, exit_status: 0}} = Jido.Harness.Process.await(id, 5_000)
    end
  end

  describe "process manager" do
    test "lists, awaits, pages, and streams with default options" do
      assert {:ok, id} = Jido.Harness.Process.start(%{executable: "/bin/echo", argv: ["defaults"], stdin: false})
      assert {:ok, %{state: :exited}} = ProcessManager.await_process(id)

      assert id in Enum.map(ProcessManager.list_processes(), & &1.process_id)
      assert id in Enum.map(ProcessManager.list_processes(states: [:exited]), & &1.process_id)
      refute id in Enum.map(ProcessManager.list_processes(states: [:running]), & &1.process_id)

      assert {:ok, page} = ProcessManager.replay_page_process(id)
      assert page.gaps == []
      assert Enum.map(page.records, &Signal.kind/1) |> List.last() == :process_exited

      assert {:ok, stream} = ProcessManager.stream_process(id)
      assert Enum.any?(stream, &(SignalFactory.process_data(&1) == "defaults\n"))
    end

    test "a running process cannot be pruned" do
      assert {:ok, id} = Jido.Harness.Process.start(%{executable: "/bin/cat", stdin: true})
      assert {:error, :running} = Jido.Harness.Process.prune(id)
      assert {:ok, %{state: state}} = Jido.Harness.Process.info(id)
      assert state in [:starting, :running]
    end

    test "a second live reader is refused while another reader waits" do
      assert {:ok, id} = Jido.Harness.Process.start(%{executable: "/bin/cat", stdin: true})
      [{worker, _value}] = Registry.lookup(Jido.Harness.ProcessRegistry, id)

      {:ok, first} = ProcessManager.live_stream_process(id)
      reader = Task.async(fn -> Enum.take(first, 2) end)
      await_worker_state(worker, &(not is_nil(&1.output_waiter)))

      {:ok, second} = ProcessManager.live_stream_process(id)
      assert {:live_output, :reader_busy} = catch_exit(Enum.take(second, 2))

      assert :ok = Jido.Harness.Process.send_input(id, "unblock\n")
      assert [started, stdout] = Task.await(reader)
      assert Signal.kind(started) == :process_started
      assert SignalFactory.process_data(stdout) == "unblock\n"
    end

    test "a waiter that exits is removed from the worker" do
      assert {:ok, id} = Jido.Harness.Process.start(%{executable: "/bin/cat", stdin: true})
      [{worker, _value}] = Registry.lookup(Jido.Harness.ProcessRegistry, id)

      waiter = spawn(fn -> Jido.Harness.Process.await(id, :infinity) end)
      await_worker_state(worker, &(map_size(&1.waiters) > 0))

      Process.exit(waiter, :kill)
      await_worker_state(worker, &(&1.waiters == %{}))

      assert :ok = Jido.Harness.Process.close_input(id)
      assert {:ok, %{state: :exited}} = Jido.Harness.Process.await(id, 5_000)
    end
  end

  defp await_stdout_integer(id, attempts \\ 100)

  defp await_stdout_integer(_id, 0), do: flunk("managed process did not emit a child pid")

  defp await_stdout_integer(id, attempts) do
    case Jido.Harness.Process.replay(id, limit: 20) do
      {:ok, signals} ->
        case Enum.find(signals, &(Signal.kind(&1) == :process_stdout)) do
          nil ->
            Process.sleep(10)
            await_stdout_integer(id, attempts - 1)

          signal ->
            signal |> SignalFactory.process_data() |> String.trim() |> String.to_integer()
        end

      _ ->
        Process.sleep(10)
        await_stdout_integer(id, attempts - 1)
    end
  end

  defp eventually(function, attempts \\ 100)

  defp eventually(function, attempts) when attempts > 0 do
    if function.() do
      true
    else
      Process.sleep(10)
      eventually(function, attempts - 1)
    end
  end

  defp eventually(_function, 0), do: false

  defp start_controlled_process(manager_options, lifecycle_owner \\ nil) do
    original_driver = Application.get_env(:jido_harness, :process_driver)
    original_test_pid = Application.get_env(:jido_harness, :process_manager_test_pid)
    manager_config = Application.get_env(:jido_harness, :process_manager, %{})
    spec_options = Map.take(manager_options, [:runtime_timeout_ms, :idle_timeout_ms])
    manager_options = Map.drop(manager_options, [:runtime_timeout_ms, :idle_timeout_ms])

    Application.put_env(:jido_harness, :process_driver, ControlledExitDriver)
    Application.put_env(:jido_harness, :process_manager_test_pid, self())
    Application.put_env(:jido_harness, :process_manager, Map.merge(manager_config, manager_options))

    on_exit(fn ->
      if original_driver,
        do: Application.put_env(:jido_harness, :process_driver, original_driver),
        else: Application.delete_env(:jido_harness, :process_driver)

      if original_test_pid,
        do: Application.put_env(:jido_harness, :process_manager_test_pid, original_test_pid),
        else: Application.delete_env(:jido_harness, :process_manager_test_pid)
    end)

    spec = Map.merge(%{executable: "/bin/true", stdin: true}, spec_options)

    result =
      if lifecycle_owner,
        do: ProcessManager.start_owned_process(spec, lifecycle_owner),
        else: Jido.Harness.Process.start(spec)

    assert {:ok, id} = result
    assert_receive {:driver_ready, exec_pid, worker, os_pid}, 1_000
    assert [{^worker, _value}] = Registry.lookup(Jido.Harness.ProcessRegistry, id)

    # This driver records signals but does not implement OS termination.
    # Always remove its worker so later tests cannot inherit a running fixture.
    on_exit(fn ->
      if Process.alive?(worker), do: DynamicSupervisor.terminate_child(Jido.Harness.ProcessSupervisor, worker)
    end)

    {id, worker, exec_pid, os_pid}
  end

  defp begin_exit_drain(worker, exec_pid) do
    exec_monitor = Process.monitor(exec_pid)
    send(exec_pid, {:exit, :normal, self()})
    assert_receive {:driver_exiting, ^exec_pid, :normal}, 1_000
    assert_receive {:DOWN, ^exec_monitor, :process, ^exec_pid, :normal}, 1_000
    await_worker_state(worker, &(not is_nil(&1.exit_drain_token)))
  end

  defp await_worker_state(worker, predicate, attempts \\ 1_000)

  defp await_worker_state(_worker, _predicate, 0), do: flunk("process worker did not reach the expected state")

  defp await_worker_state(worker, predicate, attempts) do
    state = :sys.get_state(worker)
    if predicate.(state), do: state, else: await_worker_state(worker, predicate, attempts - 1)
  end

  defp output_loop(worker, os_pid) do
    receive do
      :emit ->
        send(worker, {:stdout, os_pid, "trailing-output"})
        Process.send_after(self(), :emit, 1)
        output_loop(worker, os_pid)

      :stop ->
        :ok
    end
  end

  defp process_alive?(pid) do
    {_output, status} = System.cmd("/bin/kill", ["-0", Integer.to_string(pid)], stderr_to_stdout: true)
    status == 0
  end
end
