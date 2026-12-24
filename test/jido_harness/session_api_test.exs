defmodule Jido.Harness.SessionAPITest do
  use ExUnit.Case, async: false

  import Jido.Harness.TestHelpers

  alias Jido.Harness.Adapter.Message

  alias Jido.Harness.{
    Buffer,
    Error,
    MemoryHarness,
    Session,
    SessionCapabilities,
    SessionManager,
    SessionRequest,
    SessionWorker,
    Signal,
    SignalFactory,
    TestAdapter,
    TurnRequest,
    Waiters
  }

  alias Jido.Harness.Session.{ActiveTurn, Lifecycle, RequestValidator}

  @moduletag :capture_log

  defmodule NoACPAdapter do
    @moduledoc false
    @behaviour Jido.Harness.Adapter

    @impl true
    def spec, do: %Jido.Harness.AdapterSpec{TestAdapter.spec() | provider: :no_acp, acp_agent: nil}

    @impl true
    defdelegate status(config), to: TestAdapter
  end

  defmodule ConfiguredAdapter do
    @moduledoc false
    @behaviour Jido.Harness.Adapter

    alias Jido.Harness.{ACPAgentSpec, AdapterSpec, Error}

    @impl true
    def spec do
      %AdapterSpec{
        TestAdapter.spec()
        | provider: :configured,
          normalized_values: %{model: [nil, "fixture-model", "other-model"]},
          acp_agent:
            ACPAgentSpec.native("fixture-acp", [], %{
              capabilities: %{dynamic_model: true, mcp: false},
              configuration_options: [:model, :approval_mode],
              session_options: [:mcp_config],
              session_provider_options: :adapter,
              turn_options: :adapter,
              turn_provider_options: :adapter
            })
      }
    end

    @impl true
    defdelegate status(config), to: TestAdapter

    @impl true
    def acp_validate_request(%{metadata: %{"reject" => true}}),
      do: {:error, Error.validation("fixture request rejected")}

    def acp_validate_request(_request), do: :ok
  end

  defmodule FakeHandle do
    @moduledoc false
    def start(reply) do
      spawn(fn -> loop(reply) end)
    end

    defp loop(reply) do
      receive do
        {:"$gen_call", from, _message} ->
          GenServer.reply(from, reply)
          loop(reply)
      end
    end
  end

  setup context do
    journal_dir = Path.join(System.tmp_dir!(), "jido-harness-session-api-#{System.unique_integer([:positive])}")
    configure_test_provider(Map.put(context, :journal_dir, journal_dir))

    Application.put_env(:jido_harness, :providers, %{
      test: TestAdapter,
      limited: Jido.Harness.LimitedTestAdapter,
      no_acp: NoACPAdapter,
      configured: ConfiguredAdapter
    })

    config = Application.get_env(:jido_harness, :provider_config)

    Application.put_env(
      :jido_harness,
      :provider_config,
      Map.put(config, :configured, %{
        acp_path: fixture_path("fake_acp_cli.py"),
        retention: %{journal_dir: journal_dir}
      })
    )

    :ok
  end

  describe "request validation before a session starts" do
    test "rejects malformed providers and requests" do
      assert {:error, %Error{category: :validation, message: "provider must be an atom"}} =
               Session.start("test", %{})

      assert {:error, %Error{category: :validation, message: "session request must be a map"}} =
               Session.start(:test, "not a request")

      assert {:error, %Error{category: :configuration, message: "provider is not registered"}} =
               Session.start(:not_registered)

      assert {:error, %Error{category: :validation, message: "provider does not expose an ACP agent"}} =
               Session.start(:no_acp)
    end

    test "rejects options the ACP agent cannot honour" do
      assert {:error,
              %Error{message: "ACP agent does not support session loading", details: %{capability: :load_session}}} =
               Session.start(:limited, %{provider_session_id: "saved"})

      assert {:error, %Error{message: "ACP agent does not support MCP servers", provider: :configured}} =
               Session.start(:configured, %{mcp_config: %{}})

      assert {:error, %Error{message: "unsupported value for normalized session option"} = error} =
               Session.start(:configured, %{model: "unknown-model"})

      assert error.details == %{field: :model, value: "unknown-model", allowed: [nil, "fixture-model", "other-model"]}

      assert {:error, %Error{message: "unknown provider option", details: %{key: "unknown"}}} =
               Session.start(:test, %{provider_options: %{"unknown" => true}})

      assert {:error, %Error{message: "fixture request rejected"}} =
               Session.start(:configured, %{metadata: %{"reject" => true}})

      assert Session.list(providers: [:configured, :limited]) == []
    end

    test "provider option keys must be atoms or strings" do
      spec = TestAdapter.spec()
      request = %{SessionRequest.new!(%{}) | provider_options: %{1 => true}}

      assert {:error, %Error{message: "unknown provider option", details: %{key: 1}}} =
               SessionManager.validate_request(request, spec, spec.acp_agent)

      request = %{SessionRequest.new!(%{}) | provider_options: %{"fixture_mode" => "fast", fixture_mode: "fast"}}
      assert :ok = SessionManager.validate_request(request, spec, spec.acp_agent)
    end

    test "a SessionRequest struct is merged with call options" do
      request = SessionRequest.new!(%{metadata: %{"source" => "struct"}})
      assert {:ok, session_id} = Session.start(:test, request, metadata: %{"source" => "options"})
      assert {:ok, %{metadata: %{"source" => "options"}, provider: :test}} = Session.info(session_id)

      assert {:error, %Error{message: "options must be a keyword list"}} = Session.start(:test, request, [:bad])
    end
  end

  describe "a running session" do
    setup do
      assert {:ok, session_id} = Session.start(:test)
      assert {:ok, _info} = await_ready(session_id)
      %{session_id: session_id}
    end

    test "turn input forms and options are normalized", %{session_id: session_id} do
      assert {:ok, turn} = Session.send_message(session_id, TurnRequest.new!("plain"))
      assert {:ok, %{status: :completed}} = Session.await(session_id, turn, 2_000)

      assert {:ok, turn} = Session.send_message(session_id, TurnRequest.new!("tagged"), metadata: %{"tag" => "struct"})
      assert {:ok, %{status: :completed, metadata: %{"tag" => "struct"}}} = Session.await(session_id, turn, 2_000)

      assert {:ok, turn} = Session.send_message(session_id, "text", metadata: %{"tag" => "text"})
      assert {:ok, %{metadata: %{"tag" => "text"}}} = Session.await(session_id, turn, 2_000)

      assert {:ok, turn} = Session.send_message(session_id, [prompt: "list"], metadata: %{"tag" => "list"})
      assert {:ok, %{metadata: %{"tag" => "list"}}} = Session.await(session_id, turn, 2_000)

      assert {:error, %Error{message: "turn request must be text or a map"}} = Session.send_message(session_id, 42)

      assert {:error, %Error{message: "turn request must be text or a map", details: %{value: "42"}}} =
               Session.send_message(session_id, 42, metadata: %{})

      assert {:error, %Error{message: "turn request must be a map or key-value list"}} =
               Session.send_message(session_id, [:bad], metadata: %{})

      assert {:error, %Error{message: "unknown turn provider option", details: %{key: "unknown"}}} =
               Session.send_message(session_id, "hi", provider_options: %{"unknown" => true})
    end

    test "replay, pages, streams, and lists expose the session", %{session_id: session_id} do
      assert {:ok, turn} = Session.send_message(session_id, "hello")
      assert {:ok, _result} = Session.await(session_id, turn, 2_000)

      assert {:ok, page} = Session.replay_page(session_id, limit: 2)
      assert length(page.records) == 2
      assert page.next_cursor == 2

      assert {:error, %Error{message: "invalid replay cursor, limit, or max_bytes"}} =
               Session.replay_page(session_id, max_bytes: 0)

      assert {:error, %Error{message: "invalid replay cursor or limit", details: %{cursor: -1}}} =
               Session.replay(session_id, cursor: -1)

      assert {:error, %Error{message: "options must be a keyword list"}} = Session.stream(session_id, :bad)
      assert {:error, :not_found} = Session.stream("session_missing")
      assert {:error, :not_found} = Session.replay_page("session_missing")

      assert :ok = Session.close(session_id)
      assert {:ok, stream} = Session.stream(session_id, poll_interval_ms: 1)
      signals = Enum.to_list(stream)
      assert Signal.kind(List.last(signals)) == :session_closed
      assert Enum.map(signals, &Signal.sequence/1) == Enum.to_list(1..length(signals))

      assert [%{session_id: ^session_id}] = Session.list(providers: [:test], states: [:closed])
      assert Session.list(providers: [:test], states: [:idle]) == []
    end

    test "turn controls report the turn they cannot act on", %{session_id: session_id} do
      assert {:error, :no_active_turn} = Session.interrupt(session_id)
      assert {:error, :no_active_turn} = Session.steer(session_id, "steer")
      assert {:error, :not_found} = Session.await(session_id, "turn_missing", 10)
      assert {:error, :not_found} = Session.respond_approval(session_id, "request_missing", :approve)
      assert {:error, :running} = Session.prune(session_id)

      assert {:ok, turn} = Session.send_message(session_id, "wait")
      assert {:error, :timeout} = Session.await(session_id, turn, 0)
      assert {:error, :not_active} = Session.interrupt(session_id, "turn_other")
      assert {:ok, %{state: :running, active_turn_id: ^turn}} = Session.info(session_id)
      assert :ok = Session.interrupt(session_id, turn)
      assert {:ok, %{status: :interrupted}} = Session.await(session_id, turn, 2_000)
    end

    test "configuration is validated before it reaches the agent", %{session_id: session_id} do
      assert {:error, %Error{message: "session configuration must be a map"}} = Session.configure(session_id, [:model])

      assert {:error, %Error{message: "unsupported session configuration", details: %{field: "temperature"}}} =
               Session.configure(session_id, %{"temperature" => 1})

      assert {:error, %Error{message: "unsupported session configuration", details: %{field: 7}}} =
               Session.configure(session_id, %{7 => 1})

      assert {:error, %Error{message: "unsupported session configuration", provider: :test} = error} =
               Session.configure(session_id, %{approval_mode: :auto_approve})

      assert error.details == %{field: :approval_mode}

      assert {:error, %Error{message: "invalid session request"}} = Session.configure(session_id, %{model: 7})
      assert {:ok, %{state: :idle}} = Session.info(session_id)
    end

    test "kill cancels the session and closed sessions refuse new work", %{session_id: session_id} do
      assert :ok = Session.kill(session_id)
      assert {:ok, %{state: :cancelled}} = Session.info(session_id)
      assert {:error, :closed} = Session.send_message(session_id, "after")
      assert {:error, :closed} = Session.follow_up(session_id, "after")
      assert :ok = Session.close(session_id)

      assert {:ok, signals} = Session.replay(session_id, limit: 1_000)
      assert Enum.count(signals, &Signal.session_terminal?/1) == 1
      assert Signal.kind(List.last(signals)) == :session_cancelled
      assert :ok = Session.prune(session_id)
      assert {:error, :not_found} = Session.close(session_id)
    end

    test "provider session lifecycle messages end the session", %{session_id: session_id} do
      [{worker, _value}] = Registry.lookup(Jido.Harness.SessionRegistry, session_id)
      send(worker, {:session_adapter_message, Message.new!(type: :run_completed, payload: %{})})
      send(worker, {:session_adapter_message, Message.new!(type: :session_closed, payload: %{"reason" => "agent"})})

      assert {:ok, %{state: :closed}} = Session.info(session_id)
      assert {:ok, signals} = Session.replay(session_id, limit: 1_000)
      refute Enum.any?(signals, &(Signal.kind(&1) == :run_completed))
      assert SignalFactory.payload(List.last(signals)) == %{"reason" => "agent"}
    end

    test "an invalid approval response leaves the approval pending", %{session_id: session_id} do
      assert {:ok, turn} = Session.send_message(session_id, "request approval")
      assert eventually(fn -> match?({:ok, %{pending_approvals: 1}}, Session.info(session_id)) end)
      {:ok, signals} = Session.replay(session_id, limit: 1_000)
      request_id = Enum.find(signals, &(Signal.kind(&1) == :approval_requested)).data["request_id"]

      assert {:error, %Error{message: "approval response must be :approve, :deny, or a map"}} =
               Session.respond_approval(session_id, request_id, :maybe)

      assert {:ok, %{state: :awaiting_approval, pending_approvals: 1}} = Session.info(session_id)
      assert :ok = Session.respond_approval(session_id, request_id, %{decision: :approve})
      assert {:ok, %{status: :completed, text: "approved"}} = Session.await(session_id, turn, 2_000)
    end
  end

  describe "turn timeouts" do
    test "a runtime timeout fails the turn and keeps the session" do
      assert {:ok, session_id} = Session.start(:test, %{turn_runtime_timeout_ms: 50})
      assert {:ok, _info} = await_ready(session_id)
      assert {:ok, turn} = Session.send_message(session_id, "wait")

      assert {:ok, %{status: :failed, error: %Error{category: :timeout, message: "turn runtime timeout exceeded"}}} =
               Session.await(session_id, turn, 2_000)

      assert {:ok, %{state: :idle}} = Session.info(session_id)
      assert {:ok, next} = Session.send_message(session_id, "after")
      assert {:ok, %{status: :completed}} = Session.await(session_id, next, 2_000)
    end

    test "an idle timeout fails a silent turn" do
      assert {:ok, session_id} = Session.start(:test, %{turn_idle_timeout_ms: 50})
      assert {:ok, _info} = await_ready(session_id)
      assert {:ok, turn} = Session.send_message(session_id, "wait")

      assert {:ok,
              %{status: :failed, error: %Error{category: :timeout, message: "turn turn_idle timeout exceeded"}} = result} =
               Session.await(session_id, turn, 2_000)

      failed = Enum.find(result.signals, &(Signal.kind(&1) == :turn_failed))
      assert SignalFactory.payload(failed)["timeout"] == "turn_idle"
    end
  end

  describe "session options that reach the ACP agent" do
    test "turn and steering options are checked against the agent declaration" do
      assert {:ok, session_id} = Session.start(:configured, %{model: "fixture-model"})
      assert {:ok, _info} = await_ready(session_id)

      assert {:error, %Error{message: "unsupported value for session configuration"} = error} =
               Session.configure(session_id, %{model: "unknown-model"})

      assert error.details.field == :model
      assert :ok = Session.configure(session_id, %{"model" => "other-model"})

      assert {:error,
              %Error{message: "ACP agent does not support capability", details: %{capability: :dynamic_configuration}}} =
               Session.configure(session_id, %{approval_mode: :auto_approve})

      assert {:ok, turn} = Session.send_message(session_id, "wait", provider_options: %{"fixture_mode" => "fast"})

      for {options, field} <- [
            {[reasoning_effort: :high], :reasoning_effort},
            {[provider_options: %{fixture_mode: "slow"}], :provider_options}
          ] do
        assert {:error, %Error{message: "ACP agent does not support steering option", details: %{field: ^field}}} =
                 Session.steer(session_id, "steer", options)
      end

      assert {:error, %Error{message: "unknown turn provider option", details: %{key: :other}}} =
               Session.steer(session_id, "steer", provider_options: %{other: 1})

      assert :ok = Session.interrupt(session_id, turn)
      assert {:ok, %{status: :interrupted}} = Session.await(session_id, turn, 2_000)
    end
  end

  describe "worker state transitions" do
    test "a queued turn that cannot reach the transport fails without blocking the queue" do
      state = MemoryHarness.state()
      assert {:reply, {:ok, turn_id}, state} = SessionWorker.handle_call({:follow_up, "queued"}, nil, state)
      assert_received :start_next

      state = %{state | handle: dead_handle()}
      assert {:noreply, state} = SessionWorker.handle_info(:start_next, state)

      assert %{status: :failed, error: %Error{category: :execution, message: "interactive session failed"}} =
               state.results[turn_id]

      assert {:transport_exit, _reason} = state.results[turn_id].error.cause
      assert %{status: :idle, active: nil, queued_bytes: 0} = state
      assert {:noreply, ^state} = SessionWorker.handle_info(:start_next, state)
    end

    test "a timed out turn whose interrupt fails fails the session" do
      state = active_state(dead_handle())
      token = make_ref()
      state = %{state | timer_tokens: %{state.timer_tokens | turn_runtime: token}}

      assert {:noreply, ^state} = SessionWorker.handle_info({:session_timeout, :runtime, make_ref()}, state)
      assert {:noreply, ^state} = SessionWorker.handle_info({:session_timeout, :turn_idle, make_ref()}, state)

      assert {:noreply, failed} = SessionWorker.handle_info({:session_timeout, :runtime, token}, state)
      assert failed.status == :failed
      assert {:turn_timeout_interrupt_failed, :runtime, {:transport_exit, _}} = failed.error.cause
      assert failed.results["turn-active"].status == :failed
      assert Signal.kind(List.last(Buffer.signals(failed.buffer))) == :session_failed

      assert Lifecycle.terminate_session(failed, :session_closed, %{}) == failed
    end

    test "approvals settle the status in order and stale timers are ignored" do
      handle = FakeHandle.start(:ok)
      state = active_state(handle)

      state =
        Enum.reduce(["first", "second"], state, fn request_id, state ->
          Lifecycle.handle_approval_request(
            state,
            Message.new!(type: :approval_requested, turn_id: "turn-active", request_id: request_id, payload: %{})
          )
        end)

      assert state.status == :awaiting_approval
      assert {:noreply, ^state} = SessionWorker.handle_info({:approval_timeout, "unknown"}, state)

      assert {:reply, :ok, state} = SessionWorker.handle_call({:respond_approval, "first", :approve}, nil, state)
      assert %{status: :awaiting_approval, pending_approvals: %{"second" => _}} = state

      assert {:reply, :ok, state} =
               SessionWorker.handle_call({:respond_approval, "second", %{decision: :deny, scope: :session}}, nil, state)

      assert %{status: :running, pending_approvals: pending} = state
      assert pending == %{}

      resolved = state.buffer |> Buffer.signals() |> Enum.filter(&(Signal.kind(&1) == :approval_resolved))
      assert Enum.map(resolved, &SignalFactory.payload(&1)["decision"]) == ["approve", "deny"]
      assert SignalFactory.payload(List.last(resolved))["scope"] == "session"
    end

    test "unrelated monitors and messages leave the worker unchanged except for waiters" do
      state = MemoryHarness.state()
      monitor = make_ref()
      state = %{state | waiters: Waiters.add(%{}, make_ref(), {self(), monitor}, "turn")}
      assert {:noreply, ^state} = SessionWorker.handle_info(:unexpected, state)
      assert {:noreply, ^state} = SessionWorker.handle_info({:DOWN, make_ref(), :process, self(), :normal}, state)
    end

    test "an interrupt the transport rejects keeps the turn active" do
      state = active_state(FakeHandle.start({:error, :not_active}))

      assert {:reply, {:error, :not_active}, ^state} =
               SessionWorker.handle_call({:interrupt, "turn-active"}, nil, state)
    end

    test "a queued turn the transport refuses keeps the transport error message" do
      state = %{MemoryHarness.state() | handle: FakeHandle.start({:error, Error.execution("agent is busy")})}
      assert {:reply, {:ok, turn_id}, state} = SessionWorker.handle_call({:follow_up, "queued"}, nil, state)
      assert {:noreply, state} = SessionWorker.handle_info(:start_next, state)

      assert %{status: :failed, error: %Error{message: "agent is busy", provider: :test}} = state.results[turn_id]
      failed = state.buffer |> Buffer.signals() |> Enum.find(&(Signal.kind(&1) == :turn_failed))
      assert SignalFactory.payload(failed) == %{"error" => "agent is busy"}
    end

    test "awaiting a turn answers at once when it is finished or unknown" do
      state = MemoryHarness.finish_turn(MemoryHarness.state(), "turn-done")

      assert {:reply, {:ok, %{turn_id: "turn-done", status: :completed}}, ^state} =
               SessionWorker.handle_call({:await_turn, make_ref(), "turn-done"}, {self(), make_ref()}, state)

      assert {:reply, {:error, :not_found}, ^state} =
               SessionWorker.handle_call({:await_turn, make_ref(), "turn-unknown"}, {self(), make_ref()}, state)
    end

    test "approval responses require the approvals capability" do
      state = active_state(FakeHandle.start(:ok))
      capabilities = SessionCapabilities.new!(%{approvals: false})
      state = %{state | acp_agent: %{state.acp_agent | capabilities: capabilities}}

      state =
        Lifecycle.handle_approval_request(
          state,
          Message.new!(type: :approval_requested, turn_id: "turn-active", request_id: "request", payload: %{})
        )

      assert {:reply, {:error, %Error{message: "ACP agent does not support capability", details: details}}, ^state} =
               SessionWorker.handle_call({:respond_approval, "request", :approve}, nil, state)

      assert details == %{protocol: :acp, capability: :approvals}
    end

    test "turn provider option keys must be atoms or strings" do
      state = %{
        provider: :test,
        adapter: TestAdapter,
        acp_agent: ConfiguredAdapter.spec().acp_agent,
        request: SessionRequest.new!(%{})
      }

      request = %{TurnRequest.new!("hello") | provider_options: %{1 => true}}

      assert {:error, %Error{message: "unknown turn provider option", details: %{key: 1}}} =
               RequestValidator.validate_turn_request(state, request)
    end
  end

  defp active_state(handle) do
    active = ActiveTurn.new("turn-active", TurnRequest.new!("fixture"), 4_096)

    %{
      MemoryHarness.state()
      | handle: handle,
        active: active,
        status: :running,
        known_turns: MapSet.new(["turn-active"])
    }
  end

  defp dead_handle do
    {pid, monitor} = spawn_monitor(fn -> :ok end)
    assert_receive {:DOWN, ^monitor, :process, ^pid, _reason}
    pid
  end

  defp await_ready(session_id, attempts \\ 200)
  defp await_ready(session_id, 0), do: Session.info(session_id)

  defp await_ready(session_id, attempts) do
    case Session.info(session_id) do
      {:ok, %{state: :idle, provider_session_id: id}} = result when is_binary(id) ->
        result

      _ ->
        Process.sleep(10)
        await_ready(session_id, attempts - 1)
    end
  end

  defp eventually(condition, attempts \\ 200)
  defp eventually(_condition, 0), do: false

  defp eventually(condition, attempts) do
    if condition.() do
      true
    else
      Process.sleep(10)
      eventually(condition, attempts - 1)
    end
  end
end
