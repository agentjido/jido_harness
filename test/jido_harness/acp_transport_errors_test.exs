defmodule Jido.Harness.ACPTransportErrorsTest do
  use ExUnit.Case, async: false

  @moduletag :capture_log

  import Jido.Harness.TestHelpers

  alias Jido.Harness.Adapter.Message

  alias Jido.Harness.{
    ApprovalResponse,
    Error,
    ProcessInfo,
    Session,
    SessionRequest,
    SignalFactory,
    TestAdapter,
    TurnRequest
  }

  alias Jido.Harness.SessionAdapters.ACP.ArborACPTransport
  alias Jido.Harness.SessionAdapters.ACP.ArborACPTransport.Bridge
  alias Jido.Harness.SessionAdapters.ACPTransport

  defmodule ScriptedProcessManager do
    def start_owned_process(%{fail: reason}, _owner), do: {:error, reason}
    def start_owned_process(_spec, owner), do: {:ok, owner}

    def send_input(owner, data) do
      send(owner, {:sent_input, data})
      :ok
    end

    def cancel_process(_owner), do: :ok

    def stream_process(owner) do
      {:ok,
       Stream.resource(
         fn ->
           send(owner, {:process_reader, self()})
           :open
         end,
         fn state ->
           receive do
             {:process_events, events} -> {events, state}
             :end_stream -> {:halt, state}
             {:crash, reason} -> exit(reason)
           end
         end,
         fn _state -> :ok end
       )}
    end
  end

  defmodule EnvFailAdapter do
    @moduledoc false
    @behaviour Jido.Harness.Adapter

    alias Jido.Harness.{AdapterSpec, Error}

    @impl true
    def spec, do: %AdapterSpec{TestAdapter.spec() | provider: :env_fail}

    @impl true
    defdelegate status(config), to: TestAdapter

    @impl true
    def acp_env(_request, _config), do: {:error, Error.new(:configuration, "fixture credentials are missing")}
  end

  defmodule CapabilityRejectAdapter do
    @moduledoc false
    @behaviour Jido.Harness.Adapter

    alias Jido.Harness.{AdapterSpec, Error}

    @impl true
    def spec, do: %AdapterSpec{TestAdapter.spec() | provider: :caps_reject}

    @impl true
    defdelegate status(config), to: TestAdapter

    @impl true
    def acp_validate_capabilities(_request, %{"loadSession" => true}),
      do: {:error, Error.validation("fixture agent lacks isolation")}
  end

  defmodule AuthAdapter do
    @moduledoc false
    @behaviour Jido.Harness.Adapter

    alias Jido.Harness.{ACPAgentSpec, AdapterSpec}

    @impl true
    def spec do
      %AdapterSpec{
        TestAdapter.spec()
        | provider: :auth_fixture,
          acp_agent: ACPAgentSpec.native("fixture-acp", [], %{auth_method: "fixture-login"})
      }
    end

    @impl true
    defdelegate status(config), to: TestAdapter
  end

  defmodule RichInputAdapter do
    @moduledoc false
    @behaviour Jido.Harness.Adapter

    alias Jido.Harness.{ACPAgentSpec, AdapterSpec}

    @impl true
    def spec do
      %AdapterSpec{
        TestAdapter.spec()
        | provider: :rich_input,
          acp_agent:
            ACPAgentSpec.native("fixture-acp", [], %{
              capabilities: %{multimodal: true},
              turn_options: [:attachments, :content]
            })
      }
    end

    @impl true
    defdelegate status(config), to: TestAdapter
  end

  describe "ACP transport state machine" do
    setup do
      context = %{
        owner: self(),
        provider: :test,
        adapter: TestAdapter,
        acp_agent: TestAdapter.spec().acp_agent,
        config: %{},
        process_manager: ScriptedProcessManager,
        session_id: "session-transport-unit"
      }

      transport = start_supervised!({ACPTransport, {SessionRequest.new!(%{}), context}})
      %{transport: transport}
    end

    test "maps every ACP update kind to a normalized message", %{transport: transport} do
      cases = [
        {%{"sessionUpdate" => "agent_thought_chunk", "content" => %{"text" => "thinking"}}, :thinking_delta,
         %{"text" => "thinking"}},
        {%{"sessionUpdate" => "agent_message_chunk", "text" => "bare"}, :output_text_delta, %{"text" => "bare"}},
        {%{"sessionUpdate" => "tool_call", "toolCallId" => "t1"}, :tool_call,
         %{"sessionUpdate" => "tool_call", "toolCallId" => "t1"}},
        {%{"sessionUpdate" => "tool_call_update", "toolCallId" => "t1"}, :tool_result,
         %{"sessionUpdate" => "tool_call_update", "toolCallId" => "t1"}},
        {%{"sessionUpdate" => "plan", "entries" => []}, :plan_updated, %{"sessionUpdate" => "plan", "entries" => []}},
        {%{"sessionUpdate" => "usage", "used" => 1}, :usage, %{"used" => 1}},
        {%{"sessionUpdate" => "agent_message_chunk", "content" => %{"type" => "image"}}, :provider_message,
         %{"sessionUpdate" => "agent_message_chunk", "content" => %{"type" => "image"}}},
        {%{"sessionUpdate" => "available_commands_update"}, :provider_message,
         %{"kind" => "acp_update", "update" => %{"sessionUpdate" => "available_commands_update"}}},
        {%{"unexpected" => true}, :provider_message, %{"kind" => "acp_update", "update" => %{"unexpected" => true}}}
      ]

      for {update, type, payload} <- cases do
        send(transport, {:acp_session_update, "provider-session", update, %{"raw" => update}})

        assert_receive {:session_adapter_message,
                        %Message{type: ^type, payload: ^payload, provider_session_id: "provider-session"} = message}

        assert message.raw == %{"raw" => update}
      end
    end

    test "update markers keep their turn until the bounded marker queue drops them", %{transport: transport} do
      kept = %{"sessionUpdate" => "agent_message_chunk", "text" => "kept"}
      set_active_turn(transport, "turn-a")
      send(transport, {:acp_session_update, "s", kept})
      set_active_turn(transport, "turn-b")
      send(transport, {:acp_session_update, "s", kept, %{}})
      assert_receive {:session_adapter_message, %Message{type: :output_text_delta, turn_id: "turn-a"}}

      dropped = %{"sessionUpdate" => "agent_message_chunk", "text" => "dropped"}
      set_active_turn(transport, "turn-old")
      send(transport, {:acp_session_update, "s", dropped})
      set_active_turn(transport, "turn-new")

      for index <- 1..32 do
        send(transport, {:acp_session_update, "s", %{"sessionUpdate" => "plan", "index" => index}})
      end

      assert :queue.len(:sys.get_state(transport).pending_updates) == 32
      send(transport, {:acp_session_update, "s", dropped, %{}})

      assert_receive {:session_adapter_message,
                      %Message{type: :output_text_delta, turn_id: "turn-new", payload: %{"text" => "dropped"}}}
    end

    test "approval decisions select the matching ACP permission option", %{transport: transport} do
      cases = [
        {[option("once", "allow_once"), option("always", "allow_always")], %{decision: :approve, scope: :session},
         %{"outcome" => "selected", "optionId" => "always"}},
        {[option("once", "reject_once"), option("always", "reject_always")], %{decision: :deny, scope: :session},
         %{"outcome" => "selected", "optionId" => "always"}},
        {[%{"optionId" => "named", "name" => "Allow"}], %{decision: :approve},
         %{"outcome" => "selected", "optionId" => "named"}},
        {[%{"option_id" => "legacy", "kind" => "reject_once"}], %{decision: :deny},
         %{"outcome" => "selected", "optionId" => "legacy"}},
        {[option("reject", "reject_once")], %{decision: :approve}, %{"outcome" => "cancelled"}}
      ]

      for {options, response, outcome} <- cases do
        {request_id, ref} = request_permission(transport, options)
        response = ApprovalResponse.new!(response)
        assert :ok = GenServer.call(transport, {:respond_approval, {request_id, response}})
        assert_receive {:jido_harness_approval_response, ^ref, ^outcome}
        assert {:error, :unknown_request} = GenServer.call(transport, {:respond_approval, {request_id, response}})
      end
    end

    test "closing denies approvals that are still pending", %{transport: transport} do
      {_request_id, ref} = request_permission(transport, [option("once", "allow_once")])
      assert :ok = GenServer.call(transport, :close)
      assert_receive {:jido_harness_approval_response, ^ref, %{"outcome" => "cancelled"}}
    end

    test "steering results become caller replies", %{transport: transport} do
      cases = [
        {{:ok, %{"outcome" => "injected"}}, :ok},
        {{:ok, %{"outcome" => "promptRequired"}}, {:error, :no_active_turn}},
        {{:ok, %{"outcome" => "queued"}}, {:error, {:steering_failed, %{"outcome" => "queued"}}}},
        {{:error, :closed}, {:error, {:steering_failed, :closed}}}
      ]

      for {result, reply} <- cases do
        tag = make_ref()
        send(transport, {:acp_steer_result, {self(), tag}, result})
        assert_receive {^tag, ^reply}
      end

      assert Process.alive?(transport)
    end

    test "turn calls are refused when the transport is not in the expected turn", %{transport: transport} do
      turn = TurnRequest.new!("hello")
      assert {:error, :unsupported} = GenServer.call(transport, {:steer, turn, "turn-a"})
      assert {:error, :not_active} = GenServer.call(transport, {:interrupt, "turn-a"})
      assert {:error, :not_active} = GenServer.call(transport, {:interrupt, :active})

      :sys.replace_state(transport, &%{&1 | steering: self()})
      assert {:error, :not_active} = GenServer.call(transport, {:steer, turn, "turn-a"})

      set_active_turn(transport, "turn-a")
      assert {:error, :busy} = GenServer.call(transport, {:send, turn, "turn-b"})
      assert {:error, :not_active} = GenServer.call(transport, {:steer, turn, "turn-b"})
      assert {:error, :not_active} = GenServer.call(transport, {:interrupt, "turn-b"})
    end

    test "prompt results finish the active turn with the provider outcome", %{transport: transport} do
      process = %{"state" => "failed", "stderr" => "boom"}

      cases = [
        {{:ok, %{"stopReason" => "cancelled"}}, :turn_interrupted, %{"stop_reason" => "cancelled"}},
        {{:ok, %{"stopReason" => "end_turn"}}, :turn_completed, %{"stop_reason" => "end_turn"}},
        {{:error, %{"code" => -32_000, "message" => "agent refused"}}, :turn_failed, %{"error" => "agent refused"}},
        {{:error, Error.execution("structured failure")}, :turn_failed, %{"error" => "structured failure"}},
        {{:error, :unexpected}, :turn_failed, %{"error" => ":unexpected"}},
        {{:error, {:transport_error, {:process_stopped, :failed, process}}}, :turn_failed,
         %{"error" => "ACP process failed", "process" => process}}
      ]

      for {result, type, payload} <- cases do
        ref = make_ref()
        :sys.replace_state(transport, &%{&1 | active_turn_id: "turn-r", prompt_task: %{ref: ref}})
        send(transport, {ref, result})
        assert_receive {:session_adapter_message, %Message{type: ^type, turn_id: "turn-r", payload: ^payload}}
        assert %{active_turn_id: nil, prompt_task: nil} = :sys.get_state(transport)
      end
    end

    test "a handler flush timeout completes the turn and drops its update markers", %{transport: transport} do
      set_active_turn(transport, "turn-f")
      send(transport, {:acp_session_update, "s", %{"sessionUpdate" => "plan"}})
      token = make_ref()
      timer = Process.send_after(self(), :unused_flush_timer, 60_000)

      :sys.replace_state(transport, fn state ->
        %{
          state
          | pending_prompt_result: {"turn-f", {:ok, %{"stopReason" => "end_turn"}}},
            handler_flush_timer: {token, timer}
        }
      end)

      send(transport, {:acp_handler_flush_timeout, make_ref()})
      refute_receive {:session_adapter_message, %Message{type: :turn_completed}}, 20

      send(transport, {:acp_handler_flush_timeout, token})

      assert_receive {:session_adapter_message,
                      %Message{type: :turn_completed, turn_id: "turn-f", payload: %{"stop_reason" => "end_turn"}}}

      state = :sys.get_state(transport)
      assert :queue.is_empty(state.pending_updates)
      assert %{active_turn_id: nil, pending_prompt_result: nil, handler_flush_timer: nil} = state
    end

    test "a crashed prompt worker fails the active turn and frees the transport", %{transport: transport} do
      ref = make_ref()
      :sys.replace_state(transport, &%{&1 | active_turn_id: "turn-d", prompt_task: %{ref: ref}})
      send(transport, {:DOWN, ref, :process, self(), :boom})

      assert_receive {:session_adapter_message,
                      %Message{
                        type: :turn_failed,
                        turn_id: "turn-d",
                        payload: %{"error" => "ACP prompt worker exited: :boom"}
                      }}

      assert %{active_turn_id: nil, prompt_task: nil} = :sys.get_state(transport)
    end

    test "process stops while closing, foreign exits, and unknown messages leave the transport running", %{
      transport: transport
    } do
      send(transport, {:EXIT, spawn(fn -> :ok end), :boom})
      send(transport, :unexpected_message)
      :sys.replace_state(transport, &%{&1 | closing?: true, active_turn_id: "turn-c"})
      send(transport, {:acp_process_stopped, :failed, %{}})

      assert %{active_turn_id: "turn-c"} = :sys.get_state(transport)
      refute_received {:session_adapter_message, %Message{type: :turn_failed}}
    end
  end

  describe "Arbor ACP bridge" do
    setup do
      options = [
        process_manager: ScriptedProcessManager,
        process_owner: self(),
        process_spec: %{env: %{}},
        listener: self()
      ]

      bridge = start_supervised!(Supervisor.child_spec({Bridge, options}, restart: :temporary))
      assert_receive {:process_reader, reader}

      %{bridge: bridge, reader: reader, transport: %ArborACPTransport{bridge: bridge}}
    end

    test "input is written while open and refused once the process stops", %{
      bridge: bridge,
      reader: reader,
      transport: transport
    } do
      assert :ok = Bridge.send_message(bridge, "first")
      assert_receive {:sent_input, "first\n"}
      assert {:ok, ^transport} = ArborACPTransport.send_message("second", transport)
      assert_receive {:sent_input, "second\n"}
      assert ArborACPTransport.connected?(transport)

      send(reader, {:process_events, [event(:failed, %{"exit_status" => 1}), event(:stdout, "late\n")]})
      await(fn -> not ArborACPTransport.connected?(transport) end)

      assert {:error, :closed} = Bridge.send_message(bridge, "third")
      assert {:error, :closed} = ArborACPTransport.send_message("fourth", transport)
      assert {:error, :closed} = Bridge.extension_request(bridge, "_x/y", %{}, 1_000)
      assert {:error, {:process_stopped, :failed, _diagnostics}} = ArborACPTransport.receive_message(transport)
      refute_received {:sent_input, _}
    end

    test "a stream that ends stops the protocol", %{bridge: bridge, reader: reader} do
      send(reader, :end_stream)
      assert {:error, {:process_stopped, :stream_ended, nil}} = Bridge.receive_message(bridge)
      assert_receive {:acp_process_stopped, :stream_ended, nil}
    end

    @tag :capture_log
    test "a crashed reader stops the protocol with its reason", %{bridge: bridge, reader: reader} do
      send(reader, {:crash, :reader_boom})
      assert {:error, {:process_stopped, :reader_exit, :reader_boom}} = Bridge.receive_message(bridge)
    end

    test "only one receiver may wait for a frame", %{bridge: bridge, reader: reader, transport: transport} do
      receiver = Task.async(fn -> ArborACPTransport.receive_message(transport) end)
      await(fn -> match?(%{waiter: {_, _}}, :sys.get_state(bridge)) end)
      assert {:error, :receiver_busy} = Bridge.receive_message(bridge)

      send(reader, {:process_events, [event(:stdout, "frame\n")]})
      assert {:ok, "frame", ^transport} = Task.await(receiver)
    end

    test "base64 output is decoded before framing", %{bridge: bridge, reader: reader} do
      data = %{"encoding" => "base64", "data" => Base.encode64("encoded\n")}
      send(reader, {:process_events, [event(:stdout, data)]})
      assert {:ok, "encoded"} = Bridge.receive_message(bridge)
    end

    test "extension responses resolve their request and never reach the client", %{
      bridge: bridge,
      reader: reader
    } do
      request = Task.async(fn -> Bridge.extension_request(bridge, "_fixture/ext", %{"value" => 1}, 2_000) end)
      assert_receive {:sent_input, line}
      assert %{"id" => id, "method" => "_fixture/ext", "params" => %{"value" => 1}} = Jason.decode!(line)

      unknown = Jason.encode!(%{"jsonrpc" => "2.0", "id" => id <> "0", "result" => %{}})
      response = Jason.encode!(%{"jsonrpc" => "2.0", "id" => id, "result" => %{"ok" => true}})
      send(reader, {:process_events, [event(:stdout, unknown <> "\n" <> response <> "\nnext\n")]})

      assert {:ok, %{"ok" => true}} = Task.await(request)
      assert {:ok, ^unknown} = Bridge.receive_message(bridge)
      assert {:ok, "next"} = Bridge.receive_message(bridge)

      failing = Task.async(fn -> Bridge.extension_request(bridge, "_fixture/ext", %{}, 2_000) end)
      assert_receive {:sent_input, line}
      %{"id" => id} = Jason.decode!(line)
      error = %{"code" => -32_601, "message" => "unknown extension"}
      send(reader, {:process_events, [event(:stdout, Jason.encode!(%{"id" => id, "error" => error}) <> "\n")]})
      assert {:error, ^error} = Task.await(failing)
    end

    test "an unanswered extension request times out and its late response reaches the client", %{
      bridge: bridge,
      reader: reader
    } do
      assert {:error, :timeout} = Bridge.extension_request(bridge, "_fixture/slow", %{}, 20)
      assert_receive {:sent_input, line}
      %{"id" => id} = Jason.decode!(line)
      send(bridge, {:extension_timeout, id})

      late = Jason.encode!(%{"id" => id, "result" => %{}})
      send(reader, {:process_events, [event(:stdout, late <> "\n")]})
      assert {:ok, ^late} = Bridge.receive_message(bridge)
    end

    test "pending extension requests fail when the process stops", %{bridge: bridge, reader: reader} do
      request = Task.async(fn -> Bridge.extension_request(bridge, "_fixture/ext", %{}, 5_000) end)
      assert_receive {:sent_input, _line}
      send(reader, {:process_events, [event(:exited, %{"exit_status" => 0})]})
      assert {:error, :closed} = Task.await(request)
    end

    test "only the first initialize result reports agent metadata", %{bridge: bridge, reader: reader} do
      notice = Jason.encode!(%{"method" => "note", "params" => %{"protocolVersion" => 1}})
      plain = Jason.encode!(%{"id" => 0, "result" => %{"protocolVersion" => 1}})
      with_meta = Jason.encode!(%{"id" => 1, "result" => %{"protocolVersion" => 1, "_meta" => %{"x" => 1}}})

      send(reader, {:process_events, [event(:stdout, notice <> "\n")]})
      assert {:ok, ^notice} = Bridge.receive_message(bridge)
      refute_received {:acp_agent_meta, _, _}

      send(reader, {:process_events, [event(:stdout, plain <> "\n" <> with_meta <> "\n")]})
      assert {:ok, ^plain} = Bridge.receive_message(bridge)
      assert {:ok, ^with_meta} = Bridge.receive_message(bridge)
      assert_received {:acp_agent_meta, ^bridge, meta} when meta == %{}
      refute_received {:acp_agent_meta, _, _}
    end

    test "a closed bridge reports itself disconnected and closes idempotently", %{bridge: bridge} do
      assert :ok = Bridge.close(bridge)
      refute Process.alive?(bridge)
      refute Bridge.connected?(bridge)
      assert :ok = Bridge.close(bridge)
      assert {:error, {:transport_exit, _reason}} = Bridge.extension_request(bridge, "_x/y", %{}, 10)
    end
  end

  describe "Arbor ACP bridge buffer limits" do
    setup do
      frame = Application.get_env(:jido_harness, :acp_max_frame_bytes)
      buffer = Application.get_env(:jido_harness, :acp_max_buffer_bytes)
      Application.put_env(:jido_harness, :acp_max_frame_bytes, 64)
      Application.put_env(:jido_harness, :acp_max_buffer_bytes, 256)

      on_exit(fn ->
        restore(:acp_max_frame_bytes, frame)
        restore(:acp_max_buffer_bytes, buffer)
      end)

      options = [
        process_manager: ScriptedProcessManager,
        process_owner: self(),
        process_spec: %{env: %{}},
        listener: self()
      ]

      bridge = start_supervised!(Supervisor.child_spec({Bridge, options}, restart: :temporary))
      assert_receive {:process_reader, reader}
      %{bridge: bridge, reader: reader}
    end

    test "the reader pauses at half the buffer and resumes at a quarter", %{bridge: bridge, reader: reader} do
      send(reader, {:process_events, [event(:stdout, "first-1\nsecond2\n")]})
      await(fn -> :sys.get_state(bridge).reader_ack != nil end)
      send(reader, {:process_events, [event(:stdout, "third-3\n")]})

      assert {:ok, "first-1"} = Bridge.receive_message(bridge)
      assert :sys.get_state(bridge).reader_ack != nil
      assert {:ok, "second2"} = Bridge.receive_message(bridge)
      assert :sys.get_state(bridge).reader_ack == nil
      assert {:ok, "third-3"} = Bridge.receive_message(bridge)
    end

    test "output larger than one read chunk is split and reassembled into frames", %{
      bridge: bridge,
      reader: reader
    } do
      first = String.duplicate("a", 39)
      second = String.duplicate("b", 39)
      send(reader, {:process_events, [event(:stdout, first <> "\n" <> second <> "\n")]})
      send(bridge, :unexpected_message)

      assert {:ok, ^first} = Bridge.receive_message(bridge)
      assert {:ok, ^second} = Bridge.receive_message(bridge)
      assert Bridge.connected?(bridge)
    end

    test "invalid limit configuration falls back to the defaults" do
      Application.put_env(:jido_harness, :acp_max_frame_bytes, 0)
      Application.put_env(:jido_harness, :acp_max_buffer_bytes, "large")
      assert ArborACPTransport.max_frame_bytes() == 1_048_576
      assert ArborACPTransport.max_buffer_bytes() == 4_194_304

      Application.put_env(:jido_harness, :acp_max_frame_bytes, 2_000_000)
      Application.put_env(:jido_harness, :acp_max_buffer_bytes, 4_194_304)
      assert ArborACPTransport.max_buffer_bytes() == 8_000_000
    end

    test "frames beyond the buffer limit fail the protocol", %{bridge: bridge, reader: reader} do
      send(reader, {:process_events, [event(:stdout, "a\nb\nc\nd\ne\n")]})
      await(fn -> not Bridge.connected?(bridge) end)
      assert {:error, {:process_stopped, :failed, :frame_buffer_full}} = Bridge.receive_message(bridge)
    end
  end

  test "a process manager that cannot start the agent fails the bridge" do
    Process.flag(:trap_exit, true)

    options = [
      process_manager: ScriptedProcessManager,
      process_owner: self(),
      process_spec: %{env: %{}, fail: :spawn_failed},
      listener: self()
    ]

    assert {:error, :spawn_failed} = Bridge.start_link(options)
  end

  describe "ACP session startup and turns" do
    setup context do
      journal_dir = Path.join(System.tmp_dir!(), "jido-harness-acp-errors-#{System.unique_integer([:positive])}")
      configure_test_provider(Map.put(context, :journal_dir, journal_dir))
      fixture = fixture_path("fake_acp_cli.py")

      Application.put_env(:jido_harness, :providers, %{
        test: TestAdapter,
        env_fail: EnvFailAdapter,
        caps_reject: CapabilityRejectAdapter,
        auth_fixture: AuthAdapter,
        rich_input: RichInputAdapter
      })

      config = Application.get_env(:jido_harness, :provider_config)

      Application.put_env(
        :jido_harness,
        :provider_config,
        Enum.reduce([:env_fail, :caps_reject, :auth_fixture, :rich_input], config, fn provider, config ->
          Map.put(config, provider, %{acp_path: fixture, retention: %{journal_dir: journal_dir}})
        end)
      )

      :ok
    end

    test "a provider environment error fails the session before the agent starts" do
      assert {:ok, session_id} = Session.start(:env_fail)

      assert {:ok,
              %{state: :failed, error: %Error{category: :configuration, message: "fixture credentials are missing"}}} =
               await_state(session_id, :failed)

      refute Enum.any?(Jido.Harness.Process.list(), &(&1.metadata[:session_id] == session_id))
    end

    test "rejected agent capabilities fail the session and stop the agent" do
      assert {:ok, session_id} = Session.start(:caps_reject)

      assert {:ok, %{state: :failed, error: %Error{category: :validation, message: "fixture agent lacks isolation"}}} =
               await_state(session_id, :failed)

      assert eventually(fn ->
               Jido.Harness.Process.list()
               |> Enum.filter(&(&1.metadata[:session_id] == session_id))
               |> Enum.all?(&ProcessInfo.terminal?/1)
             end)
    end

    test "an ACP agent that requires authentication is authenticated with the declared method" do
      assert {:ok, session_id} =
               Session.start(:auth_fixture, %{env: %{"HARNESS_FIXTURE_REQUIRE_AUTH_METHOD" => "fixture-login"}})

      assert eventually(fn ->
               match?({:ok, %{provider_session_id: "acp-fixture-session"}}, Session.info(session_id))
             end)

      assert {:ok, turn_id} = Session.send_message(session_id, "hello")
      assert {:ok, %{status: :completed, text: "fixture-ok"}} = Session.await(session_id, turn_id, 2_000)
    end

    test "a refused authentication fails the session with the agent error" do
      assert {:ok, session_id} =
               Session.start(:auth_fixture, %{env: %{"HARNESS_FIXTURE_REQUIRE_AUTH_METHOD" => "other-login"}})

      assert {:ok, %{state: :failed, error: %Error{category: :execution} = error}} = await_state(session_id, :failed)
      assert inspect(error.cause) =~ "fixture authentication failed"
    end

    test "an executable that cannot be started fails the session" do
      missing = Path.join(System.tmp_dir!(), "missing-acp-#{System.unique_integer([:positive])}")
      assert {:ok, session_id} = Session.start(:test, %{acp_path: missing})
      assert {:ok, %{state: :failed, error: %Error{}}} = await_state(session_id, :failed)
      assert {:error, :closed} = Session.send_message(session_id, "hello")
    end

    test "an agent exit during a turn fails the turn and the session" do
      assert {:ok, session_id} = Session.start(:test)
      assert {:ok, _info} = await_state(session_id, :idle)
      assert {:ok, turn_id} = Session.send_message(session_id, "exit-with-stderr")

      assert {:ok, %{status: :failed, error: %Error{}}} = Session.await(session_id, turn_id, 5_000)
      assert {:ok, %{state: :failed, active_turn_id: nil}} = await_state(session_id, :failed)
    end

    test "a configuration the agent rejects is returned and the session stays usable" do
      assert {:ok, session_id} =
               Session.start(:test, %{
                 mcp_config: [%{"name" => "fixture"}],
                 env: %{"HARNESS_FIXTURE_CONFIGURATION_PROTOCOL" => "invalid"}
               })

      assert eventually(fn ->
               match?({:ok, %{state: :idle, provider_session_id: "acp-" <> _}}, Session.info(session_id))
             end)

      assert {:error, %{"code" => -32_602, "message" => "Invalid model"}} = Session.configure(session_id, %{model: "x"})
      assert {:ok, turn_id} = Session.send_message(session_id, "after")
      assert {:ok, %{status: :completed}} = Session.await(session_id, turn_id, 2_000)
    end

    test "content blocks with atom keys and attachments are sent as ACP prompt blocks" do
      dir = Path.join(System.tmp_dir!(), "jido-harness-attach-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf!(dir) end)
      File.write!(Path.join(dir, "notes.txt"), "notes")

      assert {:ok, session_id} = Session.start(:rich_input, %{cwd: dir, mcp_config: %{"fixture" => %{"name" => "x"}}})
      assert {:ok, _info} = await_state(session_id, :idle)

      assert {:ok, turn_id} =
               Session.send_message(session_id, %{
                 content: [%{type: "text", text: "harness-live-soak- echoed", annotations: %{audience: [:user]}}],
                 attachments: ["notes.txt"]
               })

      assert {:ok, %{status: :completed, text: "echoed"}} = Session.await(session_id, turn_id, 2_000)
    end
  end

  defp option(id, kind), do: %{"optionId" => id, "name" => id, "kind" => kind}

  defp request_permission(transport, options) do
    ref = make_ref()
    send(transport, {:acp_permission_request, self(), ref, "s", %{"title" => "tool"}, options, %{"id" => 1}})

    assert_receive {:session_adapter_message,
                    %Message{type: :approval_requested, request_id: request_id, payload: %{"options" => ^options}}}

    {request_id, ref}
  end

  defp set_active_turn(transport, turn_id), do: :sys.replace_state(transport, &%{&1 | active_turn_id: turn_id})

  defp event(type, data), do: SignalFactory.process(type, data)

  defp await_state(session_id, state, attempts \\ 200)
  defp await_state(session_id, _state, 0), do: Session.info(session_id)

  defp await_state(session_id, state, attempts) do
    case Session.info(session_id) do
      {:ok, %{state: ^state}} = result ->
        result

      _ ->
        Process.sleep(10)
        await_state(session_id, state, attempts - 1)
    end
  end

  defp await(condition, attempts \\ 100)
  defp await(_condition, 0), do: flunk("bridge did not reach the expected state")

  defp await(condition, attempts) do
    unless condition.() do
      Process.sleep(10)
      await(condition, attempts - 1)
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

  defp restore(key, nil), do: Application.delete_env(:jido_harness, key)
  defp restore(key, value), do: Application.put_env(:jido_harness, key, value)
end
