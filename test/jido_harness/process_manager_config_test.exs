defmodule Jido.Harness.ProcessManagerConfigTest do
  # These tests replace the process driver or change process manager settings,
  # which every process in the VM reads.
  use ExUnit.Case, async: false

  import Jido.Harness.TestHelpers,
    only: [restore_suite_config: 1, subscribe_signals: 1, await_server_state: 2, os_process_exits?: 1]

  alias Jido.Harness.ProcessManager
  alias Jido.Harness.{Signal, SignalFactory}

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

  setup [:restore_suite_config, :subscribe_signals]

  test "drains output that arrives immediately after the execution exit signal" do
    {id, worker, exec_pid, os_pid} = start_controlled_process(%{output_drain_ms: 100})
    state = begin_exit_drain(worker, exec_pid)
    quiet_token = state.exit_drain_token
    deadline_token = state.exit_drain_deadline_token
    send(worker, {:stdout, os_pid, "late-output"})
    state = await_server_state(worker, &(&1.sequence > state.sequence))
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

  test "escalates cancellation and kills the whole process group" do
    config = Application.get_env(:jido_harness, :process_manager, %{})
    Application.put_env(:jido_harness, :process_manager, Map.merge(config, %{cancel_grace_ms: 25, term_grace_ms: 25}))

    assert {:ok, id} =
             Jido.Harness.Process.start(%{
               executable: "/bin/sh",
               argv: ["-c", "trap '' INT TERM; /bin/sh -c 'trap \"\" INT TERM; sleep 30' & printf \"%s\\n\" $!; wait"],
               stdin: false
             })

    child_pid = await_stdout_integer(id)
    assert :ok = Jido.Harness.Process.cancel(id)
    assert {:ok, %{state: :cancelled}} = Jido.Harness.Process.await(id, 5_000)
    assert os_process_exits?(child_pid)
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

  defp start_controlled_process(manager_options, lifecycle_owner \\ nil) do
    manager_config = Application.get_env(:jido_harness, :process_manager, %{})
    spec_options = Map.take(manager_options, [:runtime_timeout_ms, :idle_timeout_ms])
    manager_options = Map.drop(manager_options, [:runtime_timeout_ms, :idle_timeout_ms])

    Application.put_env(:jido_harness, :process_driver, ControlledExitDriver)
    Application.put_env(:jido_harness, :process_manager_test_pid, self())
    Application.put_env(:jido_harness, :process_manager, Map.merge(manager_config, manager_options))

    on_exit(fn -> Application.delete_env(:jido_harness, :process_manager_test_pid) end)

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
    await_server_state(worker, &(not is_nil(&1.exit_drain_token)))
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

  defp await_stdout_integer(id) do
    assert_receive {:harness_signal, ^id, :process_stdout}, 5_000
    assert {:ok, signals} = Jido.Harness.Process.replay(id, limit: 20)
    signal = Enum.find(signals, &(Signal.kind(&1) == :process_stdout))
    signal |> SignalFactory.process_data() |> String.trim() |> String.to_integer()
  end
end
