defmodule Jido.Harness.RunManagerTest do
  use ExUnit.Case, async: true

  # Failure and cancellation scenarios stop transports, which log the stop.
  @moduletag :capture_log

  import ExUnit.CaptureLog
  import Jido.Harness.TestHelpers, only: [subscribe_signals: 1, await_process: 1, find_transport: 1]

  alias Jido.Harness.ProviderStatus
  alias Jido.Harness.Run
  alias Jido.Harness.{Signal, SignalFactory}

  setup :subscribe_signals

  test "returns normalized results with ordered replay and one terminal event" do
    assert {:ok, run_id} =
             Run.start(:test, %{prompt: "ok", provider_session_id: "provider-session"})

    assert {:ok, result} = Run.await(run_id, 5_000)

    assert result.run_id == run_id
    assert result.provider == :test
    assert result.provider_session_id == "provider-session"
    assert result.status == :completed
    assert result.text == "fixture-ok"
    assert result.usage == %{"size" => 10, "used" => 3}
    assert Enum.count(result.signals, &Signal.terminal?/1) == 1

    assert {:ok, replayed} = Run.replay(run_id, limit: 100)
    assert Enum.map(replayed, &Signal.sequence/1) == Enum.to_list(1..length(replayed))
    assert Enum.count(replayed, &Signal.terminal?/1) == 1
    assert Signal.kind(List.first(replayed)) == :run_started
    assert Signal.kind(List.last(replayed)) == :run_completed

    assert {:ok, stream} = Run.stream(run_id, poll_interval_ms: 1)
    assert Enum.map(Enum.to_list(stream), &Signal.sequence/1) == Enum.map(replayed, &Signal.sequence/1)

    assert {:error, %Jido.Harness.Error{category: :validation}} =
             Run.replay(run_id, cursor: -1, limit: 100)

    assert {:error, %Jido.Harness.Error{category: :validation}} =
             Run.replay(run_id, limit: 10_001)
  end

  test "provider-emitted failures produce a normalized result error" do
    assert {:ok, result} = Jido.Harness.run(:test, "terminal-fail", await_timeout: 5_000)
    assert result.status == :failed

    assert %Jido.Harness.Error{
             category: :execution,
             provider: :test,
             run_id: run_id,
             message: "fixture terminal failure"
           } = result.error

    assert run_id == result.run_id
    assert Enum.count(result.signals, &Signal.terminal?/1) == 1
  end

  test "failed ACP startup retains redacted stderr and lifecycle diagnostics" do
    assert {:ok, result} =
             Jido.Harness.run(:test, "fixture",
               env: %{
                 "HARNESS_FIXTURE_EXIT_BEFORE_INIT" => "1",
                 "HARNESS_FIXTURE_SECRET_TOKEN" => "fixture-private-token"
               },
               await_timeout: 5_000
             )

    assert_process_failure(result, "fixture startup failed")
  end

  test "ACP exits during a turn retain diagnostics at the run boundary" do
    assert {:ok, result} =
             Jido.Harness.run(:test, "exit-with-stderr",
               env: %{"HARNESS_FIXTURE_SECRET_TOKEN" => "fixture-private-token"},
               await_timeout: 5_000
             )

    assert_process_failure(result, "fixture command failed")
    assert {:ok, replay} = Run.replay(result.run_id, limit: 100)
    assert SignalFactory.payload(List.last(replay))["process"] == result.error.details.process
  end

  test "a timed out process does not affect the next fake ACP run" do
    for _iteration <- 1..10 do
      assert {:ok, process} =
               Jido.Harness.Process.start(%{executable: "/bin/sleep", argv: ["20"], runtime_timeout_ms: 25})

      assert {:ok, %{state: :timed_out}} = Jido.Harness.Process.await(process, 2_000)
      assert :ok = Jido.Harness.Process.prune(process)
      assert {:ok, result} = Jido.Harness.run(:test, "fixture", await_timeout: 5_000)
      assert result.status == :completed
      assert result.usage == %{"size" => 10, "used" => 3}
      assert :ok = Run.prune(result.run_id)
    end
  end

  test "retains provider model configuration in results, replay, and streams" do
    assert {:ok, result} =
             Jido.Harness.run(:test, "provider-start",
               model: "requested-model",
               env: %{"HARNESS_FIXTURE_MODEL_STATE" => "1"},
               await_timeout: 5_000
             )

    assert Enum.count(result.signals, &(Signal.kind(&1) == :run_started)) == 1
    assert Enum.count(result.signals, &Signal.run_terminal?/1) == 1
    assert {:ok, replayed} = Run.replay(result.run_id, limit: 100)
    assert {:ok, stream} = Run.stream(result.run_id, poll_interval_ms: 1)

    for signals <- [result.signals, replayed, Enum.to_list(stream)] do
      opened = Enum.find(signals, &(SignalFactory.payload(&1)["kind"] == "acp_session_configuration"))
      assert SignalFactory.payload(opened)["source"] == "session_open"

      assert hd(SignalFactory.payload(opened)["configuration"]["configOptions"])["currentValue"] ==
               "fixture-effective-model"

      update = Enum.find(signals, &(SignalFactory.payload(&1)["kind"] == "acp_update"))
      assert hd(SignalFactory.payload(update)["update"]["configOptions"])["currentValue"] == "fixture-effective-model"
      refute inspect(Enum.map(signals, &SignalFactory.payload/1)) =~ "requested-model"
    end
  end

  test "does not report a requested model as provider configuration without evidence" do
    assert {:ok, result} = Jido.Harness.run(:test, "ok", model: "requested-model", await_timeout: 5_000)
    refute Enum.any?(result.signals, &(SignalFactory.payload(&1)["kind"] == "acp_session_configuration"))
    refute inspect(Enum.map(result.signals, &SignalFactory.payload/1)) =~ "requested-model"
  end

  test "finite ACP runs resolve approvals without adding run approval state" do
    assert {:ok, approved} =
             Jido.Harness.run(:test, %{prompt: "approval", approval_mode: :auto_approve}, await_timeout: 5_000)

    assert approved.status == :completed
    assert approved.text == "approved"

    assert Enum.any?(approved.signals, fn signal ->
             Signal.kind(signal) == :approval_resolved and SignalFactory.payload(signal)["decision"] == "approve"
           end)

    assert {:ok, denied} = Jido.Harness.run(:test, "approval", await_timeout: 5_000)
    assert denied.status == :completed
    assert denied.text == "denied"

    assert {:error, %Jido.Harness.Error{details: %{field: :approval_mode, protocol: :acp}}} =
             Run.start(:test, %{prompt: "approval", approval_mode: :prompt})
  end

  test "retains a bounded text tail for large results and marks truncation" do
    # The suite keeps a 256-byte text tail for this provider.
    assert {:ok, result} = Jido.Harness.run(:small_tail, "large", await_timeout: 5_000)
    assert result.status == :completed
    assert result.text_truncated?
    assert byte_size(result.text) == 256
    assert String.ends_with?(String.duplicate("0123456789", 1_000), result.text)

    assert {:ok, events} = Run.replay(result.run_id, limit: 100)
    assert Enum.any?(events, &(Signal.kind(&1) == :output_text_delta))
  end

  test "status exposes smoke readiness and lifecycle capabilities" do
    assert {:ok, status} = Jido.Harness.status(:test)
    assert status.smoke_ready
    assert ProviderStatus.ready?(status)
    assert status.capabilities.resume?
    refute status.capabilities.native_cancel?
  end

  @tag requirement: "readiness requires the ACP executable"
  test "readiness requires the ACP executable" do
    # The suite configures a missing ACP executable for this provider.
    assert {:ok, status} = Jido.Harness.status(:missing_acp)
    assert status.smoke_ready
    refute status.session_ready
    refute ProviderStatus.ready?(status)
  end

  test "emits direct run and adapter lifecycle telemetry without request data" do
    owner = self()
    handler = "run-lifecycle-#{System.unique_integer([:positive])}"

    :telemetry.attach_many(
      handler,
      [
        [:jido, :harness, :run, :start],
        [:jido, :harness, :run, :stop],
        [:jido, :harness, :adapter, :start],
        [:jido, :harness, :adapter, :stop]
      ],
      fn name, measurements, metadata, _config ->
        send(owner, {:lifecycle_telemetry, name, measurements, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    assert {:ok, run_id} = Run.start(:test, %{prompt: "secret prompt"})
    assert {:ok, %{status: :completed}} = Run.await(run_id, 5_000)

    for event <- [
          [:jido, :harness, :run, :start],
          [:jido, :harness, :adapter, :start],
          [:jido, :harness, :adapter, :stop],
          [:jido, :harness, :run, :stop]
        ] do
      # Other tests' runs emit the same events.
      assert_receive {:lifecycle_telemetry, ^event, measurements, %{run_id: ^run_id} = metadata}, 5_000
      assert metadata.provider == :test
      refute inspect({measurements, metadata}) =~ "secret prompt"
    end
  end

  @tag requirement: "an await timeout does not cancel the run"
  test "await timeout does not cancel a run" do
    assert {:ok, run_id} = Run.start(:test, %{prompt: "slow"})
    assert {:error, :timeout} = Run.await(run_id, 10)
    assert {:ok, %{state: :running}} = Run.info(run_id)

    [{worker, _value}] = Registry.lookup(Jido.Harness.RunRegistry, run_id)
    # The timed-out caller cancels its wait before it returns.
    assert :sys.get_state(worker).waiters == %{}

    assert {:ok, %{status: :completed}} = Run.await(run_id, 5_000)
  end

  test "run survives its starting caller" do
    parent = self()

    {pid, monitor} =
      spawn_monitor(fn ->
        send(parent, {:started, Run.start(:test, %{prompt: "slow"})})
      end)

    assert_receive {:started, {:ok, run_id}}, 1_000
    assert_receive {:DOWN, ^monitor, :process, ^pid, :normal}, 1_000
    assert {:ok, %{status: :completed}} = Run.await(run_id, 5_000)
  end

  test "an abrupt run-worker crash stops its linked ACP task without retrying" do
    assert {:ok, run_id} = Run.start(:test, %{prompt: "wait"})
    [{worker, _value}] = Registry.lookup(Jido.Harness.RunRegistry, run_id)
    %{task: %{pid: acp_task}} = :sys.get_state(worker)
    worker_monitor = Process.monitor(worker)
    task_monitor = Process.monitor(acp_task)

    Process.exit(worker, :kill)

    assert_receive {:DOWN, ^worker_monitor, :process, ^worker, :killed}, 1_000
    assert_receive {:DOWN, ^task_monitor, :process, ^acp_task, :killed}, 1_000
    assert Run.info(run_id) == {:error, :not_found}
  end

  test "an abrupt ACP run-worker crash cancels its owned agent process" do
    assert {:ok, run_id} = Run.start(:owned_cli, %{prompt: "wait"})
    process_id = await_owned_process(run_id)
    [{worker, _value}] = Registry.lookup(Jido.Harness.RunRegistry, run_id)
    Process.exit(worker, :kill)

    assert {:ok, %{state: :cancelled}} = Jido.Harness.Process.await(process_id, 5_000)
    assert Run.info(run_id) == {:error, :not_found}
  end

  test "fallback cancellation closes an active ACP run without transport errors" do
    {run_id, process_id} = start_waiting_run()

    transport = find_transport(&(Map.get(&1, :run_id) == run_id))

    assert is_pid(transport)
    monitor = Process.monitor(transport)

    {reason, log} =
      with_log(fn ->
        assert :ok = Run.cancel(run_id)
        assert {:ok, result} = Run.await(run_id, 5_000)
        assert result.status == :cancelled
        assert Enum.count(result.signals, &Signal.terminal?/1) == 1
        assert Signal.kind(List.last(result.signals)) == :run_cancelled
        assert {:ok, %{state: :cancelled, exit_status: 0}} = Jido.Harness.Process.await(process_id, 5_000)
        assert_receive {:DOWN, ^monitor, :process, ^transport, reason}, 5_000
        reason
      end)

    refute log =~ "ACP transport error"
    assert reason == :normal
  end

  test "an ACP process cancelled while the run is active fails the run" do
    {run_id, process_id} = start_waiting_run()
    assert :ok = Jido.Harness.Process.cancel(process_id)
    assert {:ok, result} = Run.await(run_id, 5_000)
    assert result.status == :failed
    assert Signal.kind(List.last(result.signals)) == :run_failed
  end

  test "fallback cancellation stops the ACP worker and emits one terminal event" do
    assert {:ok, run_id} = Run.start(:test, %{prompt: "wait"})
    assert :ok = Run.cancel(run_id)
    assert {:ok, result} = Run.await(run_id, 5_000)
    assert result.status == :cancelled
    assert Enum.count(result.signals, &Signal.terminal?/1) == 1
    assert Signal.kind(List.last(result.signals)) == :run_cancelled
  end

  test "run-level runtime and idle timeouts cover ACP streams" do
    assert {:ok, runtime_id} =
             Run.start(:test, %{prompt: "wait", runtime_timeout_ms: 30})

    assert {:ok, runtime_result} = Run.await(runtime_id, 5_000)
    stop_transport(runtime_id)
    assert runtime_result.status == :failed
    assert %Jido.Harness.Error{category: :timeout} = runtime_result.error
    assert Signal.kind(List.last(runtime_result.signals)) == :run_failed

    assert {:ok, idle_id} =
             Run.start(:test, %{prompt: "wait", idle_timeout_ms: 30})

    assert {:ok, idle_result} = Run.await(idle_id, 5_000)
    stop_transport(idle_id)
    assert idle_result.status == :failed
    assert %Jido.Harness.Error{category: :timeout} = idle_result.error
  end

  test "adapter failures and crashes become normalized failed results" do
    for prompt <- ["fail", "raise"] do
      assert {:ok, run_id} = Run.start(:test, %{prompt: prompt})
      assert {:ok, result} = Run.await(run_id, 5_000)
      assert result.status == :failed
      assert %Jido.Harness.Error{category: :execution, run_id: ^run_id} = result.error
      assert Enum.count(result.signals, &Signal.terminal?/1) == 1
    end
  end

  test "rejects unsupported normalized and provider-specific options before execution" do
    assert {:error, %Jido.Harness.Error{category: :validation}} =
             Run.start(:test, %{prompt: "ok", provider_options: %{unknown: true}})

    assert {:error, %Jido.Harness.Error{category: :validation, details: %{field: :model}}} =
             Run.start(:limited, %{prompt: "ok", model: "unsupported"})

    # Other tests start runs concurrently; this test's requests carry its tag.
    tag = %{"test" => inspect(make_ref())}

    assert {:error,
            %Jido.Harness.Error{
              category: :validation,
              provider: :amp,
              details: %{field: :model}
            }} = Run.start(:amp, %{prompt: "unsupported", model: "unsupported", metadata: tag})

    assert {:error,
            %Jido.Harness.Error{
              category: :validation,
              provider: :opencode,
              details: %{field: :approval_mode}
            }} = Run.start(:opencode, %{prompt: "unsupported", approval_mode: :auto_edit, metadata: tag})

    refute Enum.any?(Run.list(), &(&1.metadata == tag))
  end

  test "returns validation errors for malformed option lists and await timeouts" do
    assert {:error, %Jido.Harness.Error{message: "options must be a keyword list"}} =
             Run.start(:test, "ok", [:invalid])

    assert {:error, %Jido.Harness.Error{message: "request must be a map or key-value list"}} =
             Run.start(:test, [:invalid])

    assert {:error, %Jido.Harness.Error{message: "await timeout must be :infinity or a non-negative integer"}} =
             Run.await("missing", -1)

    assert {:error, %Jido.Harness.Error{message: "options must be a keyword list"}} =
             Run.replay("missing", %{cursor: 0})
  end

  defp start_waiting_run do
    assert {:ok, run_id} = Run.start(:test, %{prompt: "wait with progress"})
    process_id = await_owned_process(run_id)
    # The fixture reports on stderr that it waits for cancellation.
    assert_receive {:harness_signal, ^process_id, :process_stderr}, 5_000
    {run_id, process_id}
  end

  # A timed-out run can leave its transport running, and the transport logs a
  # crash when its client exits later. Stop it while the test captures logs.
  defp stop_transport(run_id) do
    case find_transport(&(Map.get(&1, :run_id) == run_id)) do
      nil -> :ok
      transport -> DynamicSupervisor.terminate_child(Jido.Harness.SessionTransportSupervisor, transport)
    end
  end

  defp await_owned_process(run_id), do: await_process(&(Map.get(&1.metadata, :run_id) == run_id))

  defp assert_process_failure(result, stderr) do
    assert result.status == :failed
    assert %Jido.Harness.Error{category: :execution, details: %{process: process}} = result.error
    assert process["state"] == "failed"
    assert process["details"]["exit_status"] == 1
    assert process["stderr"] =~ stderr
    assert process["stderr"] =~ "[REDACTED]"
    refute inspect(result) =~ "fixture-private-token"
    assert Enum.map(process["lifecycle"], & &1["type"]) == ["started", "failed"]
    assert Enum.count(result.signals, &Signal.run_terminal?/1) == 1
  end
end
