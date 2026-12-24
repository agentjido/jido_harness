defmodule Jido.Harness.RunAPITest do
  use ExUnit.Case, async: false

  import Jido.Harness.TestHelpers

  alias Jido.Harness.Adapter.Message

  alias Jido.Harness.{
    Buffer,
    Error,
    RequestResolver,
    Run,
    RunRequest,
    RunWorker,
    SessionRequest,
    Signal,
    SignalFactory,
    StructuredOutput,
    TestAdapter,
    TurnRequest
  }

  alias Jido.Harness.Run.ACP

  @moduletag :capture_log

  defmodule NoACPRunAdapter do
    @moduledoc false
    @behaviour Jido.Harness.Adapter

    @impl true
    def spec, do: %Jido.Harness.AdapterSpec{TestAdapter.spec() | provider: :no_acp_run, acp_agent: nil}

    @impl true
    defdelegate status(config), to: TestAdapter
  end

  defmodule SplitOptionsAdapter do
    @moduledoc false
    @behaviour Jido.Harness.Adapter

    alias Jido.Harness.{ACPAgentSpec, AdapterSpec}

    @impl true
    def spec do
      %AdapterSpec{
        TestAdapter.spec()
        | provider: :split_options,
          provider_options: [:session_mode, :turn_mode, :orphan],
          normalized_values: %{model: [nil, "allowed-model"]},
          acp_agent:
            ACPAgentSpec.native("fixture-acp", [], %{
              capabilities: %{load_session: true},
              session_options: [:provider_session_id, :model],
              configuration_options: [:model],
              session_provider_options: [:session_mode],
              turn_provider_options: [:turn_mode]
            })
      }
    end

    @impl true
    defdelegate status(config), to: TestAdapter
  end

  setup context do
    journal_dir = Path.join(System.tmp_dir!(), "jido-harness-run-api-#{System.unique_integer([:positive])}")
    configure_test_provider(Map.put(context, :journal_dir, journal_dir))

    Application.put_env(:jido_harness, :providers, %{
      test: TestAdapter,
      no_acp_run: NoACPRunAdapter,
      split_options: SplitOptionsAdapter
    })

    config = Application.get_env(:jido_harness, :provider_config)

    Application.put_env(
      :jido_harness,
      :provider_config,
      Map.put(config, :split_options, %{
        acp_path: fixture_path("fake_acp_cli.py"),
        retention: %{journal_dir: journal_dir}
      })
    )

    %{journal_dir: journal_dir}
  end

  describe "starting runs" do
    test "requests without a provider use the request provider or the configured default" do
      assert {:error, %Error{category: :configuration, message: "no default provider is configured"}} = Run.start("ok")

      assert {:ok, from_map} = Run.start(%{prompt: "ok", provider: :test})
      assert {:ok, from_strings} = Run.start(%{"prompt" => "ok", "provider" => :test})
      assert {:ok, from_list} = Run.start(prompt: "ok", provider: :test)
      assert {:ok, from_struct} = Run.start(RunRequest.new!(prompt: "ok", provider: :test))

      assert {:ok, from_options} =
               Run.start(RunRequest.new!(prompt: "ok"), provider: :test, metadata: %{"source" => "options"})

      Application.put_env(:jido_harness, :default_provider, :test)
      assert {:ok, from_default} = Run.start("ok", metadata: %{"source" => "default"})

      for run_id <- [from_map, from_strings, from_list, from_struct] do
        assert {:ok, %{status: :completed, provider: :test, text: "fixture-ok"}} = Run.await(run_id, 5_000)
      end

      assert {:ok, %{metadata: %{"source" => "options"}}} = Run.await(from_options, 5_000)
      assert {:ok, %{metadata: %{"source" => "default"}}} = Run.await(from_default, 5_000)
    end

    test "rejects malformed providers, requests, and options" do
      assert {:error, %Error{message: "request must be a prompt, map, or RunRequest"}} = Run.start(42)

      assert {:error, %Error{message: "request must be a prompt, map, or RunRequest", details: %{value: "42"}}} =
               Run.start(:test, 42)

      assert {:error, %Error{message: "provider must be an atom", details: %{provider: ~s("test")}}} =
               Run.start("ok", provider: "test")

      assert {:error, %Error{message: "provider must be an atom"}} = Run.start("test", "ok", [])
      assert {:error, %Error{message: "options must be a keyword list"}} = Run.start(%{prompt: "ok"}, [:bad])

      assert {:error, %Error{message: "options must be a keyword list"}} =
               Run.start(:test, RunRequest.new!(prompt: "ok"), [:bad])

      assert {:error, %Error{category: :validation, message: "provider does not expose an ACP agent"}} =
               Run.start(:no_acp_run, "ok")

      assert Run.list() == []
    end

    test "rejects options an ACP run cannot honour" do
      assert {:error,
              %Error{message: "ACP runs do not support max_turns", details: %{field: :max_turns, protocol: :acp}}} =
               Run.start(:test, %{prompt: "ok", max_turns: 2})

      assert {:error, %Error{message: "unknown ACP provider option", details: %{key: :orphan, protocol: :acp}}} =
               Run.start(:split_options, %{prompt: "ok", provider_options: %{orphan: true}})

      assert {:error, %Error{message: "provider does not support normalized option value"} = error} =
               Run.start(:split_options, %{prompt: "ok", model: "other-model"})

      assert error.details == %{field: :model, value: "other-model"}
      assert Run.list() == []
    end

    test "provider options are routed to the session or the turn they belong to" do
      assert {:ok, run_id} =
               Run.start(:split_options, %{
                 prompt: "ok",
                 model: "allowed-model",
                 provider_options: %{"session_mode" => "a", "turn_mode" => "b"}
               })

      assert {:ok, %{status: :completed, text: "fixture-ok"}} = Run.await(run_id, 5_000)
    end

    test "preparing an ACP run maps structured output and rejects unnamed option keys" do
      spec = TestAdapter.spec()
      output = %StructuredOutput{schema_id: "answer", schema: %{"type" => "object"}}
      request = %{RunRequest.new!(prompt: "ok") | structured_output: output}

      assert {:ok, %SessionRequest{}, %TurnRequest{prompt: "ok", output_schema: %{"type" => "object"}}} =
               ACP.prepare(request, spec, spec.acp_agent)

      request = %{RunRequest.new!(prompt: "ok") | provider_options: %{1 => true}}

      assert {:error, %Error{message: "unknown ACP provider option", details: %{key: 1}}} =
               ACP.prepare(request, spec, spec.acp_agent)

      assert {:error, %Error{message: "unknown provider option", details: %{key: 1}}} =
               RequestResolver.resolve(:test, request)

      assert {:ok, %RunRequest{provider: :test}} = RequestResolver.resolve(:test, RunRequest.new!(prompt: "ok"))
    end
  end

  describe "run lifecycle" do
    test "missing runs are reported as not found" do
      assert {:error, :not_found} = Run.info("run_missing")
      assert {:error, :not_found} = Run.cancel("run_missing")
      assert {:error, :not_found} = Run.prune("run_missing")
      assert {:error, :not_found} = Run.await("run_missing", 10)
      assert {:error, :not_found} = Run.stream("run_missing")
      assert {:error, :not_found} = Run.replay_page("run_missing")
    end

    test "an active run cannot be pruned and an await without time does not wait" do
      assert {:ok, run_id} = Run.start(:test, %{prompt: "wait"})
      assert {:error, :timeout} = Run.await(run_id, 0)
      assert {:error, :running} = Run.prune(run_id)
      assert [%{run_id: ^run_id}] = Run.list(providers: [:test], states: [:running])
      assert Run.list(providers: [:split_options]) == []

      assert :ok = Run.cancel(run_id)
      assert {:ok, %{status: :cancelled}} = Run.await(run_id, 2_000)
      assert :ok = Run.cancel(run_id)
      assert {:ok, %{state: :cancelled}} = Run.info(run_id)
      assert :ok = Run.prune(run_id)
      assert {:error, :not_found} = Run.info(run_id)
    end

    test "replay pages and streams follow the retained signals" do
      assert {:ok, run_id} = Run.start(:test, %{prompt: "ok"})
      assert {:ok, %{status: :completed} = result} = Run.await(run_id, 5_000)

      assert {:ok, page} = Run.replay_page(run_id, limit: 2)
      assert length(page.records) == 2
      assert page.next_cursor == 2
      assert {:ok, rest} = Run.replay_page(run_id, cursor: page.next_cursor, limit: 1_000)
      assert length(page.records) + length(rest.records) == length(result.signals)

      assert {:error, %Error{message: "invalid replay cursor, limit, or max_bytes"}} =
               Run.replay_page(run_id, limit: 0)

      assert {:error, %Error{message: "options must be a keyword list"}} = Run.stream(run_id, %{})

      assert {:ok, stream} = Run.stream(run_id, cursor: 2, poll_interval_ms: 1)
      assert Enum.map(Enum.to_list(stream), &Signal.sequence/1) == Enum.to_list(3..length(result.signals))
    end
  end

  describe "run worker results" do
    setup %{journal_dir: journal_dir} do
      {:ok, state, {:continue, :start}} =
        RunWorker.init(
          {"run_unit_#{System.unique_integer([:positive])}", :test, RunRequest.new!(prompt: "ok"), TestAdapter,
           TestAdapter.spec().acp_agent, SessionRequest.new!(%{}), TurnRequest.new!("ok"),
           %{retention: %{journal_dir: journal_dir}}}
        )

      on_exit(fn -> RunWorker.terminate(:normal, state) end)
      %{state: %{state | status: :running}}
    end

    test "accumulates final text, structured output, usage, and provider identity", %{state: state} do
      state =
        deliver(state, [
          message(:run_started, %{"agent" => "fixture"}, provider_session_id: "provider-1"),
          message(:output_text_delta, %{"text" => "partial "}),
          message(:output_text_delta, %{"text" => 7}),
          message(:output_text_final, %{"text" => "final answer"}),
          message(:output_text_final, %{}),
          message(:structured_output, %{"schema_id" => "answer", "value" => %{"answer" => 42}, "raw" => "{}"}),
          message(:usage, %{"used" => 1}),
          message(:usage, %{"size" => 9})
        ])

      started = Enum.find(Buffer.signals(state.buffer), &(Signal.kind(&1) == :provider_message))
      assert SignalFactory.payload(started) == %{"agent" => "fixture", "kind" => "provider_run_started"}

      result = finish(state, :ok).result
      assert result.status == :completed
      assert result.text == "final answer"
      assert result.structured_output == %{"schema_id" => "answer", "value" => %{"answer" => 42}}
      assert result.usage == %{"used" => 1, "size" => 9}
      assert result.provider_session_id == "provider-1"
    end

    test "a provider cancellation decides the result and later messages are ignored", %{state: state} do
      state = deliver(state, [message(:run_cancelled, %{}), message(:output_text_delta, %{"text" => "late"})])
      state = finish(state, :ok)

      assert %{status: :cancelled, text: ""} = state.result
      assert Enum.count(state.result.signals, &Signal.run_terminal?/1) == 1
    end

    test "a provider failure keeps its message and diagnostics", %{state: state} do
      process = %{"state" => "failed"}
      payload = %{"error" => "agent failed", "failure_kind" => "auth", "process" => process}
      state = state |> deliver([message(:run_failed, payload)]) |> finish({:error, :ignored})

      assert %{status: :failed, error: %Error{category: :execution, message: "agent failed"} = error} = state.result
      assert error.details == %{failure_kind: "auth", process: process}
      assert error.run_id == state.id
    end

    test "a provider failure without a message gets a generic one", %{state: state} do
      state = state |> deliver([message(:run_failed, %{"error" => ""})]) |> finish(:ok)
      assert %{status: :failed, error: %Error{message: "provider reported failure", details: %{}}} = state.result
    end

    test "cancel and timeouts after a provider terminal keep the provider outcome", %{state: state} do
      completed = deliver(state, [message(:run_completed, %{})])
      assert {:reply, :ok, cancelled} = RunWorker.handle_call(:cancel, nil, completed)
      assert cancelled.result.status == :completed
      assert {:reply, :ok, ^cancelled} = RunWorker.handle_call(:cancel, nil, cancelled)
      assert {:reply, {:ok, result}, _state} = RunWorker.handle_call({:await, make_ref()}, nil, cancelled)
      assert result == cancelled.result

      token = make_ref()
      timed_out = %{completed | runtime_token: token}
      assert {:noreply, timed_out} = RunWorker.handle_info({:run_timeout, :runtime, token}, timed_out)
      assert timed_out.result.status == :completed
      assert {:noreply, ^timed_out} = RunWorker.handle_info({:run_timeout, :runtime, token}, timed_out)

      provider_cancelled = deliver(state, [message(:run_cancelled, %{})])
      assert {:reply, :ok, %{result: %{status: :cancelled}}} = RunWorker.handle_call(:cancel, nil, provider_cancelled)

      provider_failed = deliver(state, [message(:run_failed, %{"error" => "agent failed"})])

      assert {:reply, :ok, %{result: %{status: :failed, error: %Error{message: "agent failed"}}}} =
               RunWorker.handle_call(:cancel, nil, provider_failed)
    end

    test "a crashed adapter task fails the run", %{state: state} do
      ref = make_ref()
      state = %{state | task: %{ref: ref}}
      assert {:noreply, ^state} = RunWorker.handle_info({:DOWN, make_ref(), :process, self(), :normal}, state)
      assert {:noreply, state} = RunWorker.handle_info({:DOWN, ref, :process, self(), :killed}, state)

      assert %{status: :failed, error: %Error{category: :execution, message: "provider run failed", cause: :killed}} =
               state.result

      assert Signal.kind(List.last(state.result.signals)) == :run_failed
    end
  end

  defp message(type, payload, options \\ []) do
    Message.new!(type: type, payload: payload, provider_session_id: Keyword.get(options, :provider_session_id))
  end

  defp deliver(state, messages) do
    Enum.reduce(messages, state, fn message, state ->
      {:noreply, state} = RunWorker.handle_info({:adapter_message, message}, state)
      state
    end)
  end

  defp finish(state, result) do
    ref = make_ref()
    {:noreply, state} = RunWorker.handle_info({ref, result}, %{state | task: %{ref: ref}})
    state
  end
end
