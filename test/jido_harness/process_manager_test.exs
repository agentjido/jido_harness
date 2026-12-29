defmodule Jido.Harness.ProcessManagerTest do
  use ExUnit.Case, async: true

  import Jido.Harness.TestHelpers,
    only: [subscribe_signals: 1, await_server_state: 2, os_process_exits?: 1, fixture_path: 1]

  alias Jido.Harness.ProcessDriver.Erlexec
  alias Jido.Harness.ProcessManager
  alias Jido.Harness.ProcessSpec
  alias Jido.Harness.{Signal, SignalFactory}

  setup :subscribe_signals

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
    # cat runs until the test closes its input.
    assert {:ok, id} = Jido.Harness.Process.start(%{executable: "/bin/cat", stdin: true})

    assert {:error, :timeout} = Jido.Harness.Process.await(id, 10)
    assert {:ok, %{state: state}} = Jido.Harness.Process.info(id)
    assert state in [:starting, :running]

    # The timed-out caller cancels its wait before it returns.
    [{worker, _value}] = Registry.lookup(Jido.Harness.ProcessRegistry, id)
    assert :sys.get_state(worker).waiters == %{}

    assert :ok = Jido.Harness.Process.close_input(id)
    assert {:ok, %{state: :exited}} = Jido.Harness.Process.await(id, 5_000)
  end

  test "survives the starting caller and enforces runtime and idle timeouts" do
    parent = self()

    {pid, monitor} =
      spawn_monitor(fn ->
        send(parent, {:started, Jido.Harness.Process.start(%{executable: "/bin/cat", stdin: true})})
      end)

    assert_receive {:started, {:ok, detached_id}}, 1_000
    assert_receive {:DOWN, ^monitor, :process, ^pid, :normal}, 1_000
    assert {:ok, %{state: :running}} = Jido.Harness.Process.info(detached_id)
    assert :ok = Jido.Harness.Process.close_input(detached_id)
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

    assert Jido.Harness.Process.info(id) == {:error, :not_found}
    assert os_process_exits?(child_pid)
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
    fixture = fixture_path("long_running_cli.exs")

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
      await_server_state(worker, &(not is_nil(&1.output_waiter)))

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
      await_server_state(worker, &(map_size(&1.waiters) > 0))

      Process.exit(waiter, :kill)
      await_server_state(worker, &(&1.waiters == %{}))

      assert :ok = Jido.Harness.Process.close_input(id)
      assert {:ok, %{state: :exited}} = Jido.Harness.Process.await(id, 5_000)
    end
  end

  defp await_stdout_integer(id) do
    assert_receive {:harness_signal, ^id, :process_stdout}, 5_000
    assert {:ok, signals} = Jido.Harness.Process.replay(id, limit: 20)
    signal = Enum.find(signals, &(Signal.kind(&1) == :process_stdout))
    signal |> SignalFactory.process_data() |> String.trim() |> String.to_integer()
  end
end
