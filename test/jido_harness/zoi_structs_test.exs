defmodule Jido.Harness.ZoiStructsTest do
  use ExUnit.Case, async: true

  alias Jido.Harness.{
    ACPAgentSpec,
    AdapterSpec,
    ApprovalResponse,
    Buffer,
    Capabilities,
    Error,
    Journal,
    ProcessInfo,
    ProcessSpec,
    ProviderStatus,
    RunInfo,
    RunRequest,
    RunResult,
    SessionCapabilities,
    SessionInfo,
    SessionRequest,
    StructuredOutput,
    TextTail,
    TurnRequest,
    TurnResult
  }

  alias Jido.Harness.Adapter.Message
  alias Jido.Harness.Process.DriverMessage
  alias Jido.Harness.SignalFactory

  @struct_modules [
    AdapterSpec,
    ACPAgentSpec,
    ApprovalResponse,
    Buffer,
    Capabilities,
    Error,
    SessionCapabilities,
    Journal,
    ProcessInfo,
    ProcessSpec,
    ProviderStatus,
    RunInfo,
    RunRequest,
    RunResult,
    SessionInfo,
    SessionRequest,
    StructuredOutput,
    TextTail,
    TurnRequest,
    TurnResult
  ]

  test "every package struct is backed by an exported Zoi struct schema" do
    Enum.each(@struct_modules, fn module ->
      assert Code.ensure_loaded?(module), "#{inspect(module)} is not loadable"
      assert function_exported?(module, :schema, 0), "#{inspect(module)} does not export schema/0"
      assert module.schema().__struct__ == Zoi.Types.Struct
    end)
  end

  test "public result and information structs validate through their schemas" do
    timestamp = DateTime.utc_now() |> DateTime.to_iso8601()
    signal = SignalFactory.fact(:run_completed)

    assert {:ok, %ProcessInfo{}} =
             ProcessInfo.new(process_id: "process_1", state: :running, started_at: timestamp)

    assert {:ok, %ProviderStatus{}} = ProviderStatus.new(provider: :test)
    assert {:ok, %RunInfo{}} = RunInfo.new(run_id: "run_1", provider: :test, state: :running, started_at: timestamp)

    assert {:ok, %RunResult{}} =
             RunResult.new(run_id: "run_1", provider: :test, status: :completed, signals: [signal])

    assert {:ok, %SessionInfo{}} =
             SessionInfo.new(session_id: "session_1", provider: :test, state: :idle, started_at: timestamp)

    assert {:ok, %TurnResult{}} =
             TurnResult.new(session_id: "session_1", turn_id: "turn_1", provider: :test, status: :completed)
  end

  test "adapter metadata validates one ACP agent declaration" do
    capabilities = SessionCapabilities.new!(load_session: true, multimodal: true)

    acp_agent =
      ACPAgentSpec.native("test", ["acp"], %{auth_method: "test_login", capabilities: capabilities})

    assert acp_agent.auth_method == "test_login"

    assert {:ok, %AdapterSpec{acp_agent: ^acp_agent}} =
             AdapterSpec.new(
               provider: :test,
               name: "Test",
               executable: "test",
               capabilities: %Capabilities{},
               acp_agent: acp_agent
             )
  end

  test "ACP adapter declarations require an exact package and unique options" do
    assert {:error, %Error{message: "ACP adapter source requires an exact package"}} =
             ACPAgentSpec.new(executable: "test-acp", source: :adapter, package: "test-acp")

    assert {:error, %Error{message: "ACP option names must be unique", details: %{field: :turn_options}}} =
             ACPAgentSpec.new(
               executable: "test-acp",
               source: :adapter,
               package: "test-acp@1.0.0",
               turn_options: [:attachments, :attachments]
             )
  end

  test "ACP declarations reject malformed fields and a package on a native agent" do
    assert {:error, %Error{category: :validation, message: "invalid ACP agent specification"}} =
             ACPAgentSpec.new(executable: "test-acp", source: :remote)

    assert {:error, %Error{message: "native ACP source cannot declare an adapter package"}} =
             ACPAgentSpec.new(executable: "test-acp", source: :native, package: "test-acp@1.0.0")

    assert {:error, %Error{message: "ACP adapter source requires an exact package"}} =
             ACPAgentSpec.new(executable: "test-acp", source: :adapter)

    assert_raise Error, "ACP adapter source requires an exact package", fn ->
      ACPAgentSpec.new!(executable: "test-acp", source: :adapter, package: "test-acp@latest/extra")
    end

    assert %ACPAgentSpec{source: :adapter, package: "test-acp@2.0.0", argv: [], session_options: options} =
             ACPAgentSpec.adapter("test-acp", "test-acp@2.0.0")

    assert options == [:provider_session_id, :mcp_config]
  end

  test "adapter metadata rejects malformed fields and ambiguous option names" do
    base = [provider: :test, name: "Test", executable: "test"]

    assert {:error, %Error{category: :validation, message: "invalid adapter specification"}} =
             AdapterSpec.new(Keyword.put(base, :normalized_options, "model"))

    assert {:error, %Error{message: "normalized option names must be unique"}} =
             AdapterSpec.new(Keyword.put(base, :normalized_options, [:model, :model]))

    assert {:error, %Error{message: "provider option names must be unique"}} =
             AdapterSpec.new(Keyword.put(base, :provider_options, [:mode, :mode]))

    assert {:error, %Error{message: "provider options cannot shadow normalized options", details: %{options: [:model]}}} =
             AdapterSpec.new(base ++ [normalized_options: [:model], provider_options: [:model, :mode]])

    assert %AdapterSpec{provider: :test, normalized_options: [:model]} =
             AdapterSpec.new!(Keyword.put(base, :normalized_options, [:model]))

    assert_raise Error, "normalized option names must be unique", fn ->
      AdapterSpec.new!(Keyword.put(base, :normalized_options, [:model, :model]))
    end
  end

  test "capabilities and provider status validate their fields and raise from new!/1" do
    assert {:ok, %Capabilities{resume?: true, streaming?: true}} = Capabilities.new(%{resume?: true})
    assert %Capabilities{usage?: true} = Capabilities.new!(usage?: true)

    assert {:error, %Error{category: :validation, message: "invalid adapter capabilities"}} =
             Capabilities.new(resume?: "sometimes")

    assert_raise Error, "invalid adapter capabilities", fn -> Capabilities.new!(resume?: "sometimes") end

    assert %ProviderStatus{provider: :test, authenticated: :unknown, installed: false} =
             ProviderStatus.new!(provider: :test)

    assert {:error, %Error{category: :validation, message: "invalid provider status"}} =
             ProviderStatus.new(provider: :test, authenticated: :maybe)

    assert_raise Error, "invalid provider status", fn -> ProviderStatus.new!(provider: "test") end
  end

  test "snapshot and result structs reject invalid fields and raise from new!/1" do
    timestamp = DateTime.utc_now() |> DateTime.to_iso8601()

    cases = [
      {ProcessInfo, [process_id: "process_1", state: :running, started_at: timestamp], [state: :paused],
       "invalid process info"},
      {RunInfo, [run_id: "run_1", provider: :test, state: :running, started_at: timestamp], [state: :paused],
       "invalid run info"},
      {RunResult, [run_id: "run_1", provider: :test, status: :completed], [status: :paused], "invalid run result"},
      {SessionInfo, [session_id: "session_1", provider: :test, state: :idle, started_at: timestamp], [state: :paused],
       "invalid session info"},
      {TurnResult, [session_id: "session_1", turn_id: "turn_1", provider: :test, status: :completed], [status: :paused],
       "invalid turn result"}
    ]

    for {module, valid, invalid, message} <- cases do
      assert %{__struct__: ^module} = struct = module.new!(valid)
      assert Map.take(struct, Keyword.keys(valid)) == Map.new(valid)

      assert {:error, %Error{category: :validation, message: ^message, details: %{reason: _reason}}} =
               module.new(Keyword.merge(valid, invalid))

      assert_raise Error, message, fn -> module.new!(Keyword.merge(valid, invalid)) end
    end
  end

  test "process driver messages default their timestamp and reject unknown types" do
    assert {:ok, %DriverMessage{type: :stdout, stream: :stdout, data: "out", timestamp: timestamp, metadata: %{}}} =
             DriverMessage.new(type: :stdout, stream: :stdout, data: "out")

    assert {:ok, _datetime, 0} = DateTime.from_iso8601(timestamp)

    assert %DriverMessage{type: :exited, timestamp: "2026-01-01T00:00:00Z"} =
             DriverMessage.new!(%{type: :exited, timestamp: "2026-01-01T00:00:00Z"})

    assert {:error, %Error{category: :validation, message: "invalid process driver message"}} =
             DriverMessage.new(type: :stdin)

    assert_raise Error, "invalid process driver message", fn -> DriverMessage.new!(type: :stdout, stream: :tty) end
  end

  test "adapter messages stringify nested payload keys and reject unknown types" do
    assert %Message{type: :tool_call, payload: payload} =
             Message.new!(type: :tool_call, payload: %{name: "read", input: [%{path: "a"}], count: 1})

    assert payload == %{"name" => "read", "input" => [%{"path" => "a"}], "count" => 1}

    assert {:ok, %Message{payload: %{}}} = Message.new(%{type: :usage})

    assert {:error, %Error{category: :validation, message: "invalid adapter message"}} =
             Message.new(type: :unknown_kind)

    assert_raise Error, "invalid adapter message", fn -> Message.new!(type: :usage, payload: "text") end
  end
end
