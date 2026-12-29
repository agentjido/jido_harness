defmodule Jido.Harness.ACPSessionTest do
  use ExUnit.Case, async: true

  # Failure scenarios stop transports, which log the stop.
  @moduletag :capture_log

  import Jido.Harness.TestHelpers, only: [subscribe_signals: 1, await_server_state: 2, find_transport: 1]

  alias Jido.Harness.Adapter.Message
  alias Jido.Harness.Session
  alias Jido.Harness.SessionAdapters.ACP.ArborACPTransport
  alias Jido.Harness.{Signal, SignalFactory}

  setup :subscribe_signals

  test "Arbor ACP correlates fragmented responses while Harness owns process and event identity" do
    assert {:ok, session_id} = Session.start(:kimi, %{})
    assert {:ok, %{provider_session_id: "acp-fixture-session"}} = await_ready(session_id)

    process =
      Enum.find(Jido.Harness.Process.list(), fn process ->
        process.metadata[:session_id] == session_id and process.metadata[:protocol] == :acp
      end)

    assert %{state: :running, metadata: %{provider: :kimi}} = process

    assert {:ok, first_id} = Session.send_message(session_id, "first")

    assert {:ok, %{status: :completed, text: "fixture-ok"} = first_result} =
             Session.await(session_id, first_id, 2_000)

    assert {:ok, second_id} = Session.send_message(session_id, "invalid frame")

    assert {:ok, %{status: :completed, text: "fixture-ok"} = second_result} =
             Session.await(session_id, second_id, 2_000)

    assert {:ok, signals} = Session.replay(session_id, limit: 1_000)
    assert Enum.map(signals, &Signal.sequence/1) == Enum.to_list(1..length(signals))
    refute Enum.any?(signals, &(SignalFactory.payload(&1)["kind"] == "decode_error"))

    output =
      Enum.filter(first_result.signals ++ second_result.signals, &(Signal.kind(&1) == :output_text_delta))

    assert Enum.map(output, & &1.data["turn_id"]) == [first_id, second_id]
    assert Enum.all?(output, &(SignalFactory.payload(&1) == %{"text" => "fixture-ok"}))

    assert {:ok, %{journal_dir: journal_dir}} = Session.info(session_id)
    journal_files = Path.wildcard(Path.join([journal_dir, "**", "*.jsonl"]))
    assert journal_files != []
    journal = Enum.map_join(journal_files, "\n", &File.read!/1)
    refute journal =~ "raw-only-secret"
    assert :ok = Session.close(session_id)
    assert {:ok, %{state: state}} = Jido.Harness.Process.await(process.process_id, 2_000)
    assert state in [:cancelled, :exited]
  end

  @tag :tmp_dir
  test "a slow initialize handshake does not block another session", %{tmp_dir: dir} do
    # The fixture holds the handshake until the test opens this named pipe.
    gate = Path.join(dir, "initialize-gate")
    assert {_output, 0} = System.cmd("mkfifo", [gate])

    assert {:ok, slow} = Session.start(:kimi, %{env: %{"HARNESS_FIXTURE_INITIALIZE_GATE" => gate}})
    assert {:ok, fast} = Session.start(:kimi, %{})
    assert {:ok, _info} = await_ready(fast)

    transport = find_transport(&(Map.get(&1, :session_id) == slow))
    assert :sys.get_state(transport).initialize_from != nil

    File.write!(gate, "release")
    assert :ok = Session.close(slow)
    assert {:ok, _info} = Session.info(fast)
  end

  test "ACP loads an existing provider session through Arbor ACP" do
    assert {:ok, session_id} =
             Session.start(:kimi, %{provider_session_id: "saved-provider-session"})

    assert {:ok, %{provider_session_id: "saved-provider-session"}} = await_ready(session_id)
    assert {:ok, turn_id} = Session.send_message(session_id, "loaded")

    assert {:ok, %{status: :completed, text: "fixture-ok"}} =
             Session.await(session_id, turn_id, 2_000)
  end

  test "ACP forks an existing provider session into a new one through Arbor ACP" do
    assert {:ok, session_id} =
             Session.start(:kimi, %{fork_session_id: "saved-provider-session"})

    assert {:ok, %{provider_session_id: "fork-of-saved-provider-session"}} = await_ready(session_id)
    assert {:ok, turn_id} = Session.send_message(session_id, "forked")

    assert {:ok, %{status: :completed, text: "fixture-ok"}} =
             Session.await(session_id, turn_id, 2_000)
  end

  test "a fork fails to open when the ACP agent does not advertise forking" do
    assert {:ok, session_id} =
             Session.start(:kimi, %{
               fork_session_id: "saved-provider-session",
               env: %{"HARNESS_FIXTURE_NO_FORK" => "1"}
             })

    assert {:ok, %{state: :failed}} = await_state(session_id, :failed)
  end

  test "input steers the running turn of an agent that advertises steering" do
    assert {:ok, session_id} =
             Session.start(:kimi, %{env: %{"HARNESS_FIXTURE_STEERING" => "1"}})

    assert {:ok, _info} = await_state(session_id, :idle)
    assert {:ok, turn_id} = Session.send_message(session_id, "wait")
    assert_receive {:harness_signal, ^session_id, :turn_started}, 5_000

    assert {:ok, ^turn_id} = Session.steer(session_id, "use the other file")

    assert {:ok, %{status: :completed, text: "steered: use the other file"}} =
             Session.await(session_id, turn_id, 2_000)

    # Once the turn has ended there is nothing to steer, and the agent starts no turn of its own
    assert {:error, :no_active_turn} = Session.steer(session_id, "late")
    assert {:ok, %{state: :idle}} = Session.info(session_id)
  end

  test "steering that starts an untracked turn fails the session and stops the provider" do
    assert {:ok, session_id} =
             Session.start(:claude, %{
               env: %{"HARNESS_FIXTURE_STEERING" => "1", "HARNESS_FIXTURE_STEERING_NEW_TURN" => "1"}
             })

    assert {:ok, _info} = await_state(session_id, :idle)

    process = Enum.find(Jido.Harness.Process.list(), &(&1.metadata[:session_id] == session_id))
    assert %{state: :running} = process
    assert {:ok, turn_id} = Session.send_message(session_id, "wait")
    steering = Task.async(fn -> Session.steer(session_id, "continue") end)

    assert {:ok, %{status: :completed, text: "original turn finished"}} =
             Session.await(session_id, turn_id, 2_000)

    assert :ok = Session.configure(session_id, %{model: "start-untracked-turn"})
    assert {:error, {:steering_failed, :unexpected_new_turn}} = Task.await(steering, 2_000)
    assert {:ok, %{state: :failed, active_turn_id: nil}} = await_state(session_id, :failed)
    assert {:ok, %{state: state}} = Jido.Harness.Process.await(process.process_id, 2_000)
    assert state in [:cancelled, :exited]
    assert {:error, :closed} = Session.send_message(session_id, "next")
  end

  test "steering input that cannot be sent is refused and the session goes on" do
    assert {:ok, session_id} =
             Session.start(:kimi, %{env: %{"HARNESS_FIXTURE_STEERING" => "1"}})

    assert {:ok, _info} = await_state(session_id, :idle)
    assert {:ok, turn_id} = Session.send_message(session_id, "wait")
    assert_receive {:harness_signal, ^session_id, :turn_started}, 5_000

    # Not UTF-8: it cannot be written as JSON
    assert {:error, {:steering_failed, {:invalid_request, _message}}} =
             Session.steer(session_id, <<0xFF, "x">>)

    # An attachment is checked as for any turn
    assert {:error, %Jido.Harness.Error{details: %{path: _path}}} =
             Session.steer(session_id, %{prompt: "hi", attachments: ["/nope/missing"]})

    assert {:ok, ^turn_id} = Session.steer(session_id, "use the other file")

    assert {:ok, %{status: :completed, text: "steered: use the other file"}} =
             Session.await(session_id, turn_id, 2_000)

    assert {:ok, next} = Session.send_message(session_id, "again")
    assert {:ok, %{status: :completed}} = Session.await(session_id, next, 2_000)
  end

  test "steering over the frame limit is refused before dispatch and the turn remains usable" do
    assert {:ok, session_id} =
             Session.start(:kimi, %{env: %{"HARNESS_FIXTURE_STEERING" => "1"}})

    assert {:ok, _info} = await_state(session_id, :idle)
    assert {:ok, turn_id} = Session.send_message(session_id, "wait")
    limit = ArborACPTransport.max_frame_bytes()

    assert {:error, {:steering_failed, :frame_too_large}} =
             Session.steer(session_id, String.duplicate("x", limit))

    assert {:ok, ^turn_id} = Session.steer(session_id, "small input")

    assert {:ok, %{status: :completed, text: "steered: small input"}} =
             Session.await(session_id, turn_id, 2_000)
  end

  test "invalid optional steering metadata leaves the agent usable without steering" do
    for metadata <- [true, "unsupported", [], nil, %{"supported" => "true"}] do
      assert {:ok, session_id} =
               Session.start(:kimi, %{
                 env: %{"HARNESS_FIXTURE_STEERING_META" => Jason.encode!(metadata)}
               })

      assert {:ok, _info} = await_ready(session_id)
      assert {:ok, turn_id} = Session.send_message(session_id, "wait")

      assert {:error, %Jido.Harness.Error{details: %{capability: :steer}}} =
               Session.steer(session_id, "unsupported")

      assert :ok = Session.interrupt(session_id)
      assert {:ok, %{status: :interrupted}} = Session.await(session_id, turn_id, 2_000)
      assert :ok = Session.close(session_id)
    end
  end

  test "an agent that does not advertise steering refuses it" do
    assert {:ok, session_id} = Session.start(:kimi, %{})
    assert {:ok, _info} = await_state(session_id, :idle)
    assert {:ok, turn_id} = Session.send_message(session_id, "wait")
    assert_receive {:harness_signal, ^session_id, :turn_started}, 5_000

    assert {:error, %Jido.Harness.Error{details: %{capability: :steer}}} =
             Session.steer(session_id, "x")

    assert :ok = Session.interrupt(session_id)
    assert {:ok, %{status: :interrupted}} = Session.await(session_id, turn_id, 2_000)
  end

  test "a request cannot both resume and fork a session" do
    assert {:error, %Jido.Harness.Error{}} =
             Session.start(:kimi, %{
               provider_session_id: "saved-provider-session",
               fork_session_id: "saved-provider-session"
             })
  end

  test "turn completion waits for queued Arbor ACP update callbacks" do
    assert {:ok, session_id} = Session.start(:kimi, %{})
    assert {:ok, _info} = await_ready(session_id)

    [{worker, _value}] = Registry.lookup(Jido.Harness.SessionRegistry, session_id)
    transport = :sys.get_state(worker).handle
    client = :sys.get_state(transport).client
    handler = :sys.get_state(client).handler_pid
    assert :ok = :sys.suspend(handler)

    on_exit(fn ->
      if Process.alive?(handler), do: :sys.resume(handler)
    end)

    assert {:ok, turn_id} = Session.send_message(session_id, "fixture")

    await_server_state(transport, &match?(%{pending_prompt_result: {^turn_id, _result}}, &1))

    assert :ok = :sys.resume(handler)

    assert {:ok, result} = Session.await(session_id, turn_id, 2_000)
    assert result.status == :completed
    assert result.text == "fixture-ok"
    assert result.usage == %{"size" => 10, "used" => 3}
  end

  test "ACP translates permission requests and rejects stale responses" do
    assert {:ok, session_id} = Session.start(:kimi, %{})
    assert {:ok, _info} = await_ready(session_id)
    assert {:ok, turn_id} = Session.send_message(session_id, "request approval")
    assert {:ok, %{pending_approvals: 1}} = await_approval(session_id)

    assert {:ok, signals} = Session.replay(session_id, limit: 1_000)
    approval = Enum.find(signals, &(Signal.kind(&1) == :approval_requested))
    request_id = approval.data["request_id"]
    assert approval.data["turn_id"] == turn_id
    assert String.starts_with?(request_id, "request_")
    refute request_id == "99"
    assert :ok = Session.respond_approval(session_id, request_id, :approve)
    assert {:error, :not_found} = Session.respond_approval(session_id, request_id, :deny)

    assert {:ok, %{status: :completed, text: "approved"} = result} =
             Session.await(session_id, turn_id, 2_000)

    approval = Enum.find(result.signals, &(Signal.kind(&1) == :approval_requested))
    assert approval.data["request_id"] == request_id
    assert SignalFactory.payload(approval)["tool_call"]["title"] == "Fixture tool"
  end

  test "a native background permission between turns reaches host policy and returns to idle" do
    assert {:ok, session_id} = Session.start(:claude, %{env: %{"HARNESS_FIXTURE_IDLE_PERMISSION" => "1"}})
    assert {:ok, _info} = await_ready(session_id)
    assert :ok = Session.configure(session_id, %{model: "background-approval"})
    assert {:ok, %{pending_approvals: 1}} = await_approval(session_id)
    assert {:ok, signals} = Session.replay(session_id)
    approval = Enum.find(signals, &(Signal.kind(&1) == :approval_requested))
    assert is_nil(approval.data["turn_id"])
    refute Enum.any?(signals, &(SignalFactory.payload(&1)["kind"] == "stale_approval_denied"))
    assert :ok = Session.respond_approval(session_id, approval.data["request_id"], :approve)
    assert {:ok, %{state: :idle, pending_approvals: 0}} = Session.info(session_id)
    assert {:ok, turn_id} = Session.send_message(session_id, "continue")
    assert {:ok, %{status: :completed}} = Session.await(session_id, turn_id, 2_000)
  end

  test "a background approval timeout settles back to idle" do
    assert {:ok, session_id} =
             Session.start(:claude, %{
               approval_timeout_ms: 100,
               env: %{"HARNESS_FIXTURE_IDLE_PERMISSION" => "1"}
             })

    assert {:ok, _info} = await_ready(session_id)
    assert :ok = Session.configure(session_id, %{model: "background-approval"})

    assert_receive {:harness_signal, ^session_id, :approval_resolved}, 5_000
    assert {:ok, signals} = Session.replay(session_id)

    assert Enum.any?(signals, fn signal ->
             Signal.kind(signal) == :approval_resolved and SignalFactory.payload(signal)["reason"] == "timeout"
           end)

    assert {:ok, %{state: :idle, pending_approvals: 0}} = Session.info(session_id)
  end

  test "closing an idle session denies its pending background permission" do
    assert {:ok, session_id} = Session.start(:claude, %{env: %{"HARNESS_FIXTURE_IDLE_PERMISSION" => "1"}})
    assert {:ok, _info} = await_ready(session_id)
    assert :ok = Session.configure(session_id, %{model: "background-approval"})
    assert {:ok, %{pending_approvals: 1}} = await_approval(session_id)
    assert :ok = Session.close(session_id)
    assert {:ok, %{state: :closed, pending_approvals: 0}} = Session.info(session_id)
    assert {:ok, signals} = Session.replay(session_id)

    assert Enum.any?(signals, fn signal ->
             Signal.kind(signal) == :approval_resolved and SignalFactory.payload(signal)["decision"] == "deny"
           end)
  end

  test "an approval explicitly tied to a completed turn is still denied" do
    assert {:ok, session_id} = Session.start(:kimi)
    assert {:ok, _info} = await_ready(session_id)
    assert {:ok, turn_id} = Session.send_message(session_id, "done")
    assert {:ok, %{status: :completed}} = Session.await(session_id, turn_id, 2_000)
    [{worker, _}] = Registry.lookup(Jido.Harness.SessionRegistry, session_id)

    send(
      worker,
      {:session_adapter_message,
       Message.new!(
         type: :approval_requested,
         turn_id: turn_id,
         request_id: "stale-request",
         payload: %{}
       )}
    )

    assert {:ok, %{state: :idle, pending_approvals: 0}} = Session.info(session_id)
    assert {:ok, signals} = Session.replay(session_id)
    assert Enum.any?(signals, &(SignalFactory.payload(&1)["kind"] == "stale_approval_denied"))
  end

  test "approval timeouts deny the provider request without closing the session" do
    assert {:ok, session_id} = Session.start(:kimi, %{approval_timeout_ms: 25})
    assert {:ok, _info} = await_ready(session_id)
    assert {:ok, turn_id} = Session.send_message(session_id, "request approval")
    assert {:ok, %{status: :completed, text: "denied"}} = Session.await(session_id, turn_id, 2_000)
    assert {:ok, %{state: :idle, pending_approvals: 0}} = Session.info(session_id)

    assert {:ok, signals} = Session.replay(session_id, limit: 1_000)

    assert Enum.any?(signals, fn signal ->
             Signal.kind(signal) == :approval_resolved and SignalFactory.payload(signal)["reason"] == "timeout"
           end)
  end

  test "ACP cancellation keeps turn and approval lifecycle in Harness" do
    assert {:ok, session_id} = Session.start(:kimi, %{})
    assert {:ok, _info} = await_ready(session_id)
    assert {:ok, turn_id} = Session.send_message(session_id, "request approval")
    assert {:ok, %{pending_approvals: 1}} = await_approval(session_id)

    assert :ok = Session.interrupt(session_id, turn_id)
    assert {:ok, %{status: :interrupted}} = Session.await(session_id, turn_id, 2_000)
    assert {:ok, %{state: :idle, pending_approvals: 0}} = Session.info(session_id)
  end

  test "Arbor ACP rejects a duplicate provider request ID before Harness creates a second approval" do
    assert {:ok, session_id} = Session.start(:kimi, %{approval_timeout_ms: 500})
    assert {:ok, _info} = await_ready(session_id)
    assert {:ok, turn_id} = Session.send_message(session_id, "duplicate approval")
    assert {:ok, %{pending_approvals: 1}} = await_approval(session_id)

    assert {:ok, signals} = Session.replay(session_id, limit: 1_000)
    approvals = Enum.filter(signals, &(Signal.kind(&1) == :approval_requested))
    assert length(approvals) == 1

    assert :ok = Session.respond_approval(session_id, hd(approvals).data["request_id"], :approve)
    assert {:ok, %{status: :completed, text: "denied"}} = Session.await(session_id, turn_id, 2_000)

    assert {:ok, signals} = Session.replay(session_id, limit: 1_000)
    approvals = Enum.filter(signals, &(Signal.kind(&1) == :approval_requested))
    assert length(approvals) == 1
    assert {:ok, %{state: :idle, pending_approvals: 0}} = Session.info(session_id)
  end

  test "ACP accepts launch configuration and rejects unsupported turn options" do
    assert {:ok, configured_id} = Session.start(:kimi, %{model: "fixture-model"})
    assert {:ok, _info} = await_ready(configured_id)

    assert {:error, %Jido.Harness.Error{message: "unknown provider option"}} =
             Session.start(:kimi, %{provider_options: %{extra_args: ["--unsafe"]}})

    assert {:ok, session_id} = Session.start(:kimi)
    assert {:ok, _info} = await_ready(session_id)

    assert {:error, %Jido.Harness.Error{details: %{field: :reasoning_effort}}} =
             Session.send_message(session_id, %{prompt: "hello", reasoning_effort: :high})
  end

  defp await_ready(session_id) do
    assert_receive {:harness_signal, ^session_id, :session_ready}, 5_000
    assert {:ok, %{state: :idle, provider_session_id: id}} = result = Session.info(session_id)
    assert is_binary(id)
    result
  end

  defp await_state(session_id, :idle), do: await_ready(session_id)

  defp await_state(session_id, :failed) do
    assert_receive {:harness_signal, ^session_id, :session_failed}, 5_000
    Session.info(session_id)
  end

  defp await_approval(session_id) do
    assert_receive {:harness_signal, ^session_id, :approval_requested}, 5_000
    Session.info(session_id)
  end
end
