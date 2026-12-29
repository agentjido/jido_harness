defmodule Jido.Harness.SessionAdapters.ACPTransport do
  @moduledoc false
  use GenServer, restart: :temporary

  alias Arbor.ACP.Client
  alias Jido.Harness.Adapter.Message
  alias Jido.Harness.{ApprovalResponse, Error, ID, TurnRequest}
  alias Jido.Harness.SessionAdapter
  alias Jido.Harness.SessionAdapters.ACP.{ArborACPHandler, ArborACPTransport}
  alias Jido.Harness.SessionAdapters.ACP.ArborACPTransport.Bridge

  @startup_timeout 30_000
  @handler_flush_timeout 1_000
  @max_pending_update_markers 32
  @protocol_timeout_margin 5_000
  @maximum_protocol_timeout 4_294_967_295
  @steer_timeout 10_000

  def start_link({request, context}), do: GenServer.start_link(__MODULE__, {request, context})

  @impl true
  def init({request, context}) do
    Process.flag(:trap_exit, true)

    {:ok,
     %{
       request: request,
       context: context,
       owner: context.owner,
       provider: context.provider,
       client: nil,
       client_starter: nil,
       client_starter_monitor: nil,
       initialize_from: nil,
       startup_timer: nil,
       provider_session_id: request.provider_session_id,
       active_turn_id: nil,
       prompt_task: nil,
       pending_updates: :queue.new(),
       pending_prompt_result: nil,
       handler_flush_timer: nil,
       approvals: %{},
       # the transport bridge, when the agent advertised ACP steering
       steering: nil,
       closing?: false
     }}
  end

  @impl true
  def handle_call({:initialize, request}, from, state) do
    with {:ok, process_spec} <- process_spec(request, state.context),
         {:ok, starter} <- start_client(state, process_spec) do
      timer = Process.send_after(self(), :acp_startup_timeout, @startup_timeout)
      monitor = Process.monitor(starter)

      {:noreply,
       %{state | client_starter: starter, client_starter_monitor: monitor, initialize_from: from, startup_timer: timer}}
    else
      {:error, reason} -> {:reply, {:error, process_error(reason, state.provider)}, state}
    end
  end

  def handle_call({:send, _request, _turn_id}, _from, %{active_turn_id: id} = state) when not is_nil(id),
    do: {:reply, {:error, :busy}, state}

  def handle_call({:send, %TurnRequest{} = turn, turn_id}, _from, state) do
    client = state.client
    provider_session_id = state.provider_session_id
    prompt = prompt_blocks(turn, state)

    task =
      Task.Supervisor.async_nolink(Jido.Harness.SessionTaskSupervisor, fn ->
        Client.prompt(client, provider_session_id, prompt, timeout: :infinity)
      end)

    {:reply, :ok, %{state | active_turn_id: turn_id, prompt_task: task}}
  end

  def handle_call({:steer, _request, _turn_id}, _from, %{steering: nil} = state),
    do: {:reply, {:error, :unsupported}, state}

  def handle_call({:steer, %TurnRequest{} = turn, turn_id}, from, %{active_turn_id: turn_id} = state)
      when not is_nil(turn_id) do
    params = %{
      "sessionId" => state.provider_session_id,
      "prompt" => prompt_blocks(turn, state),
      # Never a turn of its own: one that the harness did not start would
      # run unseen. Without a running turn the caller queues the input.
      "_meta" => %{"steering" => %{"idleBehavior" => "promptRequired"}}
    }

    bridge = state.steering
    transport = self()

    # The agent answers once the input is in the turn; meanwhile this process
    # keeps relaying the turn's updates.
    {:ok, _pid} =
      Task.Supervisor.start_child(Jido.Harness.SessionTaskSupervisor, fn ->
        # Tests shorten the timeout; it is not a supported setting.
        timeout = Application.get_env(:jido_harness, :acp_steer_timeout_ms, @steer_timeout)
        result = Bridge.extension_request(bridge, "_session/steering", params, timeout)
        send(transport, {:acp_steer_result, from, result})
      end)

    {:noreply, state}
  end

  def handle_call({:steer, _request, _turn_id}, _from, state), do: {:reply, {:error, :not_active}, state}

  def handle_call({:interrupt, requested}, _from, %{active_turn_id: turn_id} = state)
      when requested in [:active, turn_id] and not is_nil(turn_id) do
    state = state |> deny_pending_approvals() |> cancel_prompt_wait()
    :ok = Client.cancel(state.client, state.provider_session_id)
    stop_prompt_task(state.prompt_task)
    {:reply, :ok, %{state | active_turn_id: nil, prompt_task: nil}}
  end

  def handle_call({:interrupt, _turn_id}, _from, state), do: {:reply, {:error, :not_active}, state}

  def handle_call({:respond_approval, {request_id, %ApprovalResponse{} = response}}, _from, state) do
    case Map.pop(state.approvals, request_id) do
      {nil, _approvals} ->
        {:reply, {:error, :unknown_request}, state}

      {%{handler: handler, ref: ref, options: options}, approvals} ->
        send(handler, {:jido_harness_approval_response, ref, permission_outcome(options, response)})
        {:reply, :ok, %{state | approvals: approvals}}
    end
  end

  def handle_call({:configure, changes}, _from, state) do
    changes = configuration_changes(changes, state.context.adapter)

    case apply_configuration(state.client, state.provider_session_id, changes) do
      :ok -> {:reply, :ok, state}
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call(:close, _from, state) do
    state = %{state | closing?: true} |> deny_pending_approvals() |> cancel_prompt_wait()
    stop_prompt_task(state.prompt_task)
    stop_client(state.client, state.provider_session_id)
    {:stop, :normal, :ok, %{state | client: nil, prompt_task: nil, active_turn_id: nil}}
  end

  @impl true
  def handle_info({:acp_client_starting, client}, %{initialize_from: from} = state) when not is_nil(from),
    do: {:noreply, %{state | client: client}}

  def handle_info({:acp_client_ready, starter, client}, %{client_starter: starter, initialize_from: from} = state)
      when not is_nil(from) do
    Process.cancel_timer(state.startup_timer)
    Process.demonitor(state.client_starter_monitor, [:flush])
    Process.link(client)
    state = %{state | client: client, client_starter_monitor: nil, initialize_from: nil, startup_timer: nil}
    {:reply, result, state} = initialize_session(client, state.request, state)
    GenServer.reply(from, result)
    {:noreply, state}
  end

  def handle_info({:acp_client_failed, starter, reason}, %{client_starter: starter, initialize_from: from} = state)
      when not is_nil(from),
      do: {:noreply, fail_startup(state, reason)}

  def handle_info(
        {:DOWN, monitor, :process, starter, reason},
        %{client_starter_monitor: monitor, client_starter: starter, initialize_from: from} = state
      )
      when not is_nil(from),
      do: {:noreply, fail_startup(state, reason)}

  def handle_info(:acp_startup_timeout, %{initialize_from: from} = state) when not is_nil(from),
    do: {:noreply, fail_startup(state, :init_timeout)}

  def handle_info({:acp_session_update, provider_session_id, update}, state) do
    pending_update = {provider_session_id, update, state.active_turn_id}
    {:noreply, %{state | pending_updates: enqueue_pending_update(state.pending_updates, pending_update)}}
  end

  def handle_info({:acp_session_update, provider_session_id, update, message}, state) do
    {turn_id, pending_updates} =
      take_pending_update(state.pending_updates, provider_session_id, update, state.active_turn_id)

    update
    |> map_update()
    |> Enum.each(fn %Message{} = adapter_message ->
      adapter_message = %Message{
        adapter_message
        | provider_session_id: provider_session_id,
          turn_id: adapter_message.turn_id || turn_id,
          raw: message
      }

      SessionAdapter.emit(state.owner, adapter_message)
    end)

    {:noreply, state |> Map.put(:pending_updates, pending_updates) |> maybe_finish_prompt()}
  end

  def handle_info(
        {:acp_permission_request, handler, ref, _provider_session_id, tool_call, options, message},
        state
      ) do
    request_id = ID.generate("request")

    emit(state, :approval_requested, permission_payload(tool_call, options),
      request_id: request_id,
      turn_id: state.active_turn_id,
      raw: message
    )

    approval = %{handler: handler, ref: ref, options: options}

    {:noreply,
     %{
       state
       | approvals: Map.put(state.approvals, request_id, approval)
     }}
  end

  def handle_info({:acp_steer_result, from, {:ok, %{"outcome" => "startedNewTurn"}}}, state) do
    # The agent ignored promptRequired. Its new turn has no Harness identity
    # or prompt task, so stop the transport and fail the session.
    reason = {:steering_failed, :unexpected_new_turn}
    GenServer.reply(from, {:error, reason})
    {:stop, reason, state}
  end

  def handle_info({:acp_steer_result, from, {:error, :timeout}}, state) do
    # The agent may still act on the input. Stop it before a late reply can
    # start work that has no Harness turn identity.
    reason = {:steering_failed, :timeout}
    GenServer.reply(from, {:error, reason})
    {:stop, reason, state}
  end

  def handle_info({:acp_steer_result, from, result}, state) do
    GenServer.reply(from, steer_outcome(result))
    {:noreply, state}
  end

  def handle_info({:acp_agent_meta, bridge, meta}, state) do
    steering = if match?(%{"steering" => %{"supported" => true}}, meta), do: bridge
    {:noreply, %{state | steering: steering}}
  end

  def handle_info({:acp_process_stderr, data}, state) do
    emit(state, :provider_message, %{"stream" => "stderr", "data" => data, "kind" => "acp_log"})
    {:noreply, state}
  end

  def handle_info({:acp_process_owner_stopped, owner}, %{owner: owner} = state),
    do: {:stop, :normal, state}

  def handle_info({:acp_process_stopped, type, data}, %{initialize_from: from} = state) when not is_nil(from),
    do: {:noreply, fail_startup(state, {:process_stopped, type, data})}

  def handle_info({:acp_process_stopped, type, data}, %{closing?: false} = state) do
    if state.active_turn_id do
      emit(state, :turn_failed, %{"error" => "ACP process #{type}", "process" => data}, turn_id: state.active_turn_id)
    end

    {:stop, {:process_stopped, type}, state}
  end

  def handle_info({:acp_process_stopped, _type, _data}, state), do: {:noreply, state}

  def handle_info({ref, result}, %{prompt_task: %{ref: ref}, active_turn_id: turn_id} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, queue_or_finish_prompt(%{state | prompt_task: nil}, turn_id, result)}
  end

  def handle_info(
        {:acp_handler_flush_timeout, token},
        %{handler_flush_timer: {token, _timer}, pending_prompt_result: {turn_id, result}} = state
      ) do
    pending_updates = drop_pending_updates(state.pending_updates, turn_id)
    {:noreply, complete_prompt(%{state | pending_updates: pending_updates}, turn_id, result)}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{prompt_task: %{ref: ref}, active_turn_id: turn_id} = state) do
    emit(state, :turn_failed, %{"error" => "ACP prompt worker exited: #{inspect(reason)}"}, turn_id: turn_id)
    state = cancel_prompt_wait(state)
    {:noreply, %{state | prompt_task: nil, active_turn_id: nil}}
  end

  def handle_info({:EXIT, client, reason}, %{client: client, closing?: false} = state) when is_pid(client),
    do: {:stop, {:arbor_acp_client_exit, reason}, %{state | client: nil}}

  def handle_info({:EXIT, _pid, _reason}, state), do: {:noreply, state}
  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    state = state |> deny_pending_approvals() |> cancel_prompt_wait()
    stop_prompt_task(state.prompt_task)

    if state.initialize_from do
      stop_starting_client(state)
    else
      stop_client(state.client, state.provider_session_id)
      stop_client_starter(state.client_starter)
    end

    :ok
  rescue
    _exception -> :ok
  end

  defp start_client(state, process_spec) do
    options = [
      transport_mod: ArborACPTransport,
      harness_transport: [
        process_manager: state.context.process_manager,
        process_owner: state.context.owner,
        process_spec: process_spec,
        listener: self()
      ],
      handler: ArborACPHandler,
      handler_opts: [transport: self()],
      client_info: %{
        "name" => "jido_harness",
        "title" => "Jido Harness",
        "version" => Jido.Harness.version()
      },
      capabilities: %{
        "fs" => %{"readTextFile" => false, "writeTextFile" => false},
        "terminal" => false
      },
      event_listener: self(),
      protocol_version: 1,
      max_frame_bytes: ArborACPTransport.max_frame_bytes(),
      initialize_timeout: @startup_timeout,
      pending_request_timeout: protocol_timeout(state.request.turn_runtime_timeout_ms),
      handler_request_timeout: protocol_timeout(state.request.approval_timeout_ms)
    ]

    owner = self()

    Task.Supervisor.start_child(Jido.Harness.SessionTaskSupervisor, fn ->
      owner_monitor = Process.monitor(owner)

      case Client.start_link(options) do
        {:ok, client} ->
          send(owner, {:acp_client_ready, self(), client})

          receive do
            {:DOWN, ^owner_monitor, :process, ^owner, _reason} -> stop_client(client)
          end

        {:error, reason} ->
          send(owner, {:acp_client_failed, self(), reason})
      end
    end)
  end

  defp fail_startup(state, reason) do
    if state.startup_timer, do: Process.cancel_timer(state.startup_timer)
    if state.client_starter_monitor, do: Process.demonitor(state.client_starter_monitor, [:flush])
    stop_starting_client(state)
    GenServer.reply(state.initialize_from, {:error, process_error(reason, state.provider)})
    %{state | client: nil, client_starter: nil, client_starter_monitor: nil, initialize_from: nil, startup_timer: nil}
  end

  defp stop_starting_client(state) do
    if is_pid(state.client), do: Process.exit(state.client, :kill)
    stop_client_starter(state.client_starter)
  end

  defp stop_client_starter(nil), do: :ok
  defp stop_client_starter(starter), do: Process.exit(starter, :kill)

  defp initialize_session(client, request, state) do
    with :ok <- validate_provider_capabilities(client, request, state.context.adapter),
         :ok <- authenticate(client, state.context.acp_agent),
         {:ok, result} <- open_session(client, request),
         {:ok, provider_session_id} <- provider_session_id(result, request),
         :ok <- record_session_configuration(state, provider_session_id, result),
         :ok <- apply_initial_configuration(client, provider_session_id, request, state.context) do
      {:reply, {:ok, provider_session_id}, %{state | client: client, provider_session_id: provider_session_id}}
    else
      {:error, reason} ->
        stop_client(client)
        {:reply, {:error, process_error(reason, state.provider)}, state}
    end
  end

  defp validate_provider_capabilities(client, request, adapter) do
    if function_exported?(adapter, :acp_validate_capabilities, 2) do
      with {:ok, capabilities} <- Client.agent_capabilities(client),
           do: adapter.acp_validate_capabilities(request, capabilities || %{})
    else
      :ok
    end
  end

  defp process_error({:transport_error, reason}, provider), do: process_error(reason, provider)

  defp process_error({:process_stopped, type, details}, provider) do
    Error.execution("ACP process #{type}", provider: provider, details: %{process: details})
  end

  defp process_error(reason, _provider), do: reason

  defp authenticate(_client, %{auth_method: nil}), do: :ok

  defp authenticate(client, %{auth_method: method}) do
    case Client.authenticate(client, method, timeout: @startup_timeout) do
      {:ok, _result} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp record_session_configuration(state, provider_session_id, result) do
    configuration = Map.drop(result, ["sessionId", "session_id"])

    if map_size(configuration) > 0 do
      emit(%{state | provider_session_id: provider_session_id}, :provider_message, %{
        "kind" => "acp_session_configuration",
        "source" => "session_open",
        "configuration" => configuration
      })
    end

    :ok
  end

  defp open_session(client, request) do
    options = [mcp_servers: mcp_servers(request.mcp_config)]

    cond do
      is_binary(request.fork_session_id) ->
        # `session/fork` is still unstable in ACP; the client refuses it for an
        # agent that does not advertise `sessionCapabilities.fork`.
        Client.fork_session(client, request.fork_session_id, request.cwd, options)

      is_binary(request.provider_session_id) ->
        Client.load_session(client, request.provider_session_id, request.cwd, options)

      true ->
        Client.new_session(client, request.cwd, options)
    end
  end

  defp provider_session_id(result, request) do
    case result["sessionId"] || result["session_id"] || request.provider_session_id do
      provider_session_id when is_binary(provider_session_id) -> {:ok, provider_session_id}
      _invalid -> {:error, {:invalid_session_response, result}}
    end
  end

  defp finish_prompt(state, turn_id, {:ok, result}) do
    type = if result["stopReason"] == "cancelled", do: :turn_interrupted, else: :turn_completed
    emit(state, type, %{"stop_reason" => result["stopReason"]}, turn_id: turn_id)
    deny_pending_approvals(state)
  end

  defp finish_prompt(state, turn_id, {:error, reason}) do
    error = process_error(reason, state.provider)
    payload = %{"error" => error_message(error)}

    payload =
      if match?(%Error{details: %{process: _}}, error),
        do: Map.put(payload, "process", error.details.process),
        else: payload

    emit(state, :turn_failed, payload, turn_id: turn_id)
    deny_pending_approvals(state)
  end

  defp queue_or_finish_prompt(state, turn_id, result) do
    if pending_update?(state.pending_updates, turn_id) do
      token = make_ref()
      timer = Process.send_after(self(), {:acp_handler_flush_timeout, token}, @handler_flush_timeout)

      %{
        state
        | pending_prompt_result: {turn_id, result},
          handler_flush_timer: {token, timer}
      }
    else
      complete_prompt(state, turn_id, result)
    end
  end

  defp maybe_finish_prompt(%{pending_prompt_result: nil} = state), do: state

  defp maybe_finish_prompt(%{pending_prompt_result: {turn_id, result}} = state) do
    if pending_update?(state.pending_updates, turn_id) do
      state
    else
      complete_prompt(state, turn_id, result)
    end
  end

  defp complete_prompt(state, turn_id, result) do
    cancel_handler_flush_timer(state.handler_flush_timer)
    state = finish_prompt(state, turn_id, result)

    %{
      state
      | active_turn_id: nil,
        pending_prompt_result: nil,
        handler_flush_timer: nil
    }
  end

  defp take_pending_update(queue, provider_session_id, update, fallback_turn_id) do
    {before, matched_and_after} =
      queue
      |> :queue.to_list()
      |> Enum.split_while(fn {session_id, queued_update, _turn_id} ->
        session_id != provider_session_id or queued_update != update
      end)

    case matched_and_after do
      [{_session_id, _update, turn_id} | after_match] ->
        {turn_id, :queue.from_list(before ++ after_match)}

      [] ->
        {fallback_turn_id, queue}
    end
  end

  defp enqueue_pending_update(queue, pending_update) do
    queue = :queue.in(pending_update, queue)

    if :queue.len(queue) > @max_pending_update_markers do
      {{:value, _oldest}, queue} = :queue.out(queue)
      queue
    else
      queue
    end
  end

  defp pending_update?(queue, turn_id) do
    Enum.any?(:queue.to_list(queue), fn {_session_id, _update, queued_turn_id} ->
      queued_turn_id == turn_id
    end)
  end

  defp drop_pending_updates(queue, turn_id) do
    queue
    |> :queue.to_list()
    |> Enum.reject(fn {_session_id, _update, queued_turn_id} -> queued_turn_id == turn_id end)
    |> :queue.from_list()
  end

  defp cancel_handler_flush_timer(nil), do: :ok

  defp cancel_handler_flush_timer({_token, timer}) do
    Process.cancel_timer(timer, async: true, info: false)
    :ok
  end

  defp cancel_prompt_wait(state) do
    cancel_handler_flush_timer(state.handler_flush_timer)

    pending_updates =
      if state.active_turn_id do
        drop_pending_updates(state.pending_updates, state.active_turn_id)
      else
        state.pending_updates
      end

    %{state | pending_updates: pending_updates, pending_prompt_result: nil, handler_flush_timer: nil}
  end

  defp steer_outcome({:ok, %{"outcome" => "injected"}}), do: :ok
  defp steer_outcome({:ok, %{"outcome" => "promptRequired"}}), do: {:error, :no_active_turn}
  defp steer_outcome({:ok, result}), do: {:error, {:steering_failed, result}}
  defp steer_outcome({:error, reason}), do: {:error, {:steering_failed, reason}}

  defp error_message(%{"message" => message}) when is_binary(message), do: message
  defp error_message(%{message: message}) when is_binary(message), do: message
  defp error_message(reason), do: inspect(reason)

  defp map_update(%{"sessionUpdate" => type} = update) do
    case type do
      "agent_message_chunk" -> text_message(:output_text_delta, update)
      "agent_thought_chunk" -> text_message(:thinking_delta, update)
      "tool_call" -> [message(:tool_call, update)]
      "tool_call_update" -> [message(:tool_result, update)]
      "plan" -> [message(:plan_updated, update)]
      type when type in ["usage", "usage_update"] -> [message(:usage, Map.drop(update, ["sessionUpdate"]))]
      _other -> [message(:provider_message, %{"kind" => "acp_update", "update" => update})]
    end
  end

  defp map_update(update), do: [message(:provider_message, %{"kind" => "acp_update", "update" => update})]

  defp text_message(type, update) do
    content = update["content"] || %{}
    text = content["text"] || update["text"]
    if is_binary(text), do: [message(type, %{"text" => text})], else: [message(:provider_message, update)]
  end

  defp message(type, payload), do: Message.new!(type: type, payload: payload)

  defp emit(state, type, payload, options \\ []) do
    SessionAdapter.emit(
      state.owner,
      Message.new!(
        type: type,
        provider_session_id: state.provider_session_id,
        turn_id: Keyword.get(options, :turn_id),
        request_id: Keyword.get(options, :request_id),
        payload: payload,
        raw: Keyword.get(options, :raw)
      )
    )
  end

  defp permission_payload(tool_call, options), do: %{"tool_call" => tool_call, "options" => options}

  defp permission_outcome(options, response) do
    case select_permission_option(options, response) do
      nil -> %{"outcome" => "cancelled"}
      option -> %{"outcome" => "selected", "optionId" => option["optionId"] || option["option_id"]}
    end
  end

  defp select_permission_option(options, %{decision: :approve, scope: :session}) do
    find_option(options, ["allow_always", "allow_session", "always", "allow_once"])
  end

  defp select_permission_option(options, %{decision: :approve}) do
    find_option(options, ["allow_once", "allow", "approve", "allow_always"])
  end

  defp select_permission_option(options, %{decision: :deny, scope: :session}) do
    find_option(options, ["reject_always", "deny_always", "reject_once", "deny"])
  end

  defp select_permission_option(options, %{decision: :deny}) do
    find_option(options, ["reject_once", "deny", "reject", "reject_always"])
  end

  defp find_option(options, kinds) do
    Enum.find_value(kinds, fn kind ->
      Enum.find(options, fn option ->
        option["kind"] == kind or String.downcase(to_string(option["name"] || "")) == kind
      end)
    end)
  end

  defp deny_pending_approvals(state) do
    Enum.each(state.approvals, fn {_request_id, approval} ->
      send(approval.handler, {
        :jido_harness_approval_response,
        approval.ref,
        %{"outcome" => "cancelled"}
      })
    end)

    %{state | approvals: %{}}
  end

  defp process_spec(request, context) do
    acp_agent = context.acp_agent
    executable = request.acp_path || config_value(context.config, :acp_path) || acp_agent.executable

    with {:ok, env} <- session_env(request, context) do
      {:ok,
       %{
         executable: executable,
         argv: acp_agent.argv,
         cwd: request.cwd,
         env: env,
         env_mode: request.env_mode,
         stdin: true,
         pty: false,
         runtime_timeout_ms: :infinity,
         idle_timeout_ms: :infinity,
         metadata: %{
           session_id: context.session_id,
           run_id: Map.get(context, :run_id),
           provider: context.provider,
           protocol: :acp,
           acp_source: acp_agent.source
         }
       }}
    end
  end

  defp session_env(request, context) do
    base = context.acp_agent.env |> Map.merge(configured_env(context.config)) |> Map.merge(request.env)

    if function_exported?(context.adapter, :acp_env, 2) do
      case context.adapter.acp_env(request, context.config) do
        {:ok, provider_env} -> {:ok, Map.merge(base, provider_env)}
        {:error, _reason} = error -> error
      end
    else
      {:ok, base}
    end
  end

  defp configured_env(config), do: config[:env] || config["env"] || %{}
  defp config_value(config, key), do: Map.get(config, key) || Map.get(config, Atom.to_string(key))
  defp mcp_servers(nil), do: []
  defp mcp_servers(value) when is_list(value), do: value
  defp mcp_servers(value) when is_map(value), do: Map.values(value)
  defp mcp_servers(_value), do: []

  defp prompt_blocks(%TurnRequest{} = request, state) do
    blocks =
      if request.content == [] do
        [%{"type" => "text", "text" => TurnRequest.text(request)}]
      else
        Enum.map(request.content, &stringify_keys/1)
      end

    blocks ++
      Enum.map(request.attachments, fn path ->
        path = Path.expand(path, state.request.cwd)
        uri = file_uri(path)
        name = if state.context.acp_agent.attachment_link_name == :uri, do: uri, else: Path.basename(path)
        %{"type" => "resource_link", "uri" => uri, "name" => name}
      end)
  end

  defp stringify_keys(map) when is_map(map),
    do: Map.new(map, fn {key, value} -> {to_string(key), stringify_keys(value)} end)

  defp stringify_keys(list) when is_list(list), do: Enum.map(list, &stringify_keys/1)
  defp stringify_keys(value), do: value

  @doc false
  @spec file_uri(Path.t()) :: String.t()
  def file_uri(<<drive, ":/", path::binary>>) when drive in ?A..?Z or drive in ?a..?z,
    do: "file:///" <> <<drive>> <> ":/" <> encode_file_path(path)

  def file_uri(path), do: "file://" <> encode_file_path(Path.expand(path))

  defp encode_file_path(path), do: URI.encode(path, &(&1 == ?/ or URI.char_unreserved?(&1)))

  defp protocol_timeout(:infinity), do: @maximum_protocol_timeout

  defp protocol_timeout(timeout) when is_integer(timeout) do
    min(timeout + @protocol_timeout_margin, @maximum_protocol_timeout)
  end

  defp apply_initial_configuration(client, provider_session_id, request, context) do
    changes =
      context.acp_agent.configuration_options
      |> Enum.reduce(%{}, fn field, changes ->
        case Map.get(request, field) do
          value when value in [nil, :default] -> changes
          value -> Map.put(changes, field, value)
        end
      end)

    apply_configuration(client, provider_session_id, configuration_changes(changes, context.adapter))
  end

  defp configuration_changes(changes, adapter) do
    if function_exported?(adapter, :acp_configuration, 1), do: adapter.acp_configuration(changes), else: changes
  end

  defp apply_configuration(_client, _provider_session_id, changes) when changes == %{}, do: :ok

  defp apply_configuration(client, provider_session_id, changes) do
    # The model goes first because the options an agent accepts, such as thinking levels, can depend on it.
    {model, rest} = Map.split(changes, [:model])

    Enum.reduce_while(Enum.to_list(model) ++ Enum.to_list(rest), :ok, fn
      {:model, model}, :ok ->
        continue_configuration(set_model(client, provider_session_id, model))

      {field, value}, :ok ->
        result = Client.set_config_option(client, provider_session_id, Atom.to_string(field), config_value(value))
        continue_configuration(result)
    end)
  end

  defp set_model(client, provider_session_id, model) do
    case Client.set_config_option(client, provider_session_id, "model", model) do
      {:error, %{"code" => -32_601}} -> Client.set_model(client, provider_session_id, model)
      result -> result
    end
  end

  defp continue_configuration({:ok, _result}), do: {:cont, :ok}
  defp continue_configuration({:error, reason}), do: {:halt, {:error, reason}}
  defp config_value(value) when is_atom(value), do: Atom.to_string(value)
  defp config_value(value), do: value

  defp stop_prompt_task(nil), do: :ok
  defp stop_prompt_task(task), do: Task.shutdown(task, 1_000)

  defp stop_client(client), do: stop_client(client, nil)
  defp stop_client(nil, _provider_session_id), do: :ok

  defp stop_client(client, provider_session_id) when is_pid(client) do
    if Process.alive?(client) do
      if is_binary(provider_session_id), do: safe_end_session(client, provider_session_id)
      _ = Client.disconnect(client)
      GenServer.stop(client, :normal, 5_000)
    end

    :ok
  catch
    :exit, _reason -> :ok
  end

  defp safe_end_session(client, provider_session_id) do
    _ = Client.end_session(client, provider_session_id)
    :ok
  catch
    :exit, _reason -> :ok
  end
end
