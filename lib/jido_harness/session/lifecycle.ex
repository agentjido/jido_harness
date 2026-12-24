defmodule Jido.Harness.Session.Lifecycle do
  @moduledoc false

  alias Jido.Harness.Adapter.Message
  alias Jido.Harness.{ApprovalResponse, Buffer, Error, ID, TurnResult, Waiters}
  alias Jido.Harness.Session.{ActiveTurn, SignalStore, State, Timers}
  alias Jido.Harness.SessionAdapters.ACP
  alias Jido.Harness.TextTail

  @doc false
  @spec start_turn(State.t(), Jido.Harness.TurnRequest.t(), String.t()) ::
          {:ok, String.t(), State.t()} | {:error, term()}
  def start_turn(state, request, turn_id) do
    active = ActiveTurn.new(turn_id, request, state.buffer.max_bytes)

    state =
      state
      |> Timers.cancel_session_idle()
      |> Map.put(:active, active)
      |> Map.put(:status, :running)
      |> Map.put(:known_turns, MapSet.put(state.known_turns, turn_id))

    case ACP.send(state.handle, request, turn_id) do
      :ok ->
        state =
          state
          |> SignalStore.append(
            Message.new!(
              type: :input_accepted,
              turn_id: turn_id,
              payload: %{"kind" => "message"}
            )
          )
          |> SignalStore.append(Message.new!(type: :turn_started, turn_id: turn_id, payload: %{}))
          |> Timers.schedule_turn_runtime()
          |> Timers.schedule_turn_idle()

        {:ok, turn_id, state}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc false
  @spec finish_turn(State.t(), atom(), map(), term(), Message.t() | nil, boolean()) :: State.t()
  def finish_turn(state, type, payload, error, message \\ nil, continue_session? \\ true)

  def finish_turn(state, type, payload, error, message, continue_session?) do
    state = deny_pending_approvals(state, "turn_finished")

    message =
      message ||
        Message.new!(
          type: type,
          provider_session_id: state.provider_session_id,
          turn_id: state.active.id,
          payload: payload
        )

    state = SignalStore.append(state, message)
    active = state.active

    status =
      case type do
        :turn_completed -> :completed
        :turn_interrupted -> :interrupted
        :turn_failed -> :failed
      end

    text = active.final_text_tail || active.text_tail

    result = %TurnResult{
      session_id: state.id,
      turn_id: active.id,
      provider: state.provider,
      provider_session_id: state.provider_session_id,
      status: status,
      text: TextTail.text(text),
      text_truncated?: text.truncated?,
      usage: active.usage,
      signals: Enum.filter(Buffer.signals(state.buffer), &(&1.data["turn_id"] == active.id)),
      metadata: active.request.metadata,
      error: normalize_turn_error(state, error, payload, status)
    }

    Timers.cancel(state.timers.turn_runtime)
    Timers.cancel(state.timers.turn_idle)
    waiters = Waiters.reply(state.waiters, active.id, {:ok, result})

    state = %{
      state
      | active: nil,
        status: if(continue_session?, do: :idle, else: :closing),
        pending_approvals: %{},
        timers: %{state.timers | turn_runtime: nil, turn_idle: nil},
        waiters: waiters
    }

    state = retain_result(state, result)

    if continue_session? do
      state =
        state
        |> SignalStore.append(Message.new!(type: :session_idle, payload: %{}))
        |> Timers.schedule_session_idle()

      send(self(), :start_next)
      state
    else
      state
    end
  end

  @doc false
  @spec fail_queued_turn(State.t(), String.t(), Jido.Harness.TurnRequest.t(), term()) :: State.t()
  def fail_queued_turn(state, turn_id, request, reason) do
    active = ActiveTurn.new(turn_id, request, state.buffer.max_bytes)

    state
    |> Map.put(:active, active)
    |> Map.put(:status, :running)
    |> finish_turn(:turn_failed, %{"error" => error_message(reason)}, normalize_error(state, reason))
  end

  @doc false
  @spec terminate_session(State.t(), atom(), map()) :: State.t()
  def terminate_session(%{terminal_signal: %Jido.Signal{}} = state, _type, _payload), do: state

  def terminate_session(state, type, payload) do
    state = %{state | status: :closing}
    state = deny_pending_approvals(state, Map.get(payload, "reason", "session_closed"))

    state =
      if state.active do
        _ = ACP.interrupt(state.handle, state.active.id)

        finish_turn(
          state,
          :turn_interrupted,
          %{"reason" => Map.get(payload, "reason", "session_closed")},
          nil,
          nil,
          false
        )
      else
        state
      end

    state = cancel_queued(state, Map.get(payload, "reason", "session_closed"))
    _ = if state.handle, do: ACP.close(state.handle), else: :ok

    message = Message.new!(type: type, provider_session_id: state.provider_session_id, payload: payload)

    state = SignalStore.append(state, message)
    terminal_signal = state.buffer |> Buffer.signals() |> List.last()

    status =
      case type do
        :session_closed -> :closed
        :session_cancelled -> :cancelled
        :session_failed -> :failed
      end

    :telemetry.execute([:jido, :harness, :session, :stop], %{count: 1}, %{
      session_id: state.id,
      provider: state.provider,
      protocol: :acp,
      status: status
    })

    Timers.cancel_all(state)
    %{state | status: status, finished_at: timestamp(), terminal_signal: terminal_signal, handle: nil}
  end

  @doc false
  @spec fail_session(State.t(), term()) :: State.t()
  def fail_session(state, reason) do
    error = normalize_error(state, reason)

    state =
      if state.active,
        do: finish_turn(state, :turn_failed, %{"error" => error.message}, error, nil, false),
        else: state

    state = %{state | error: error}
    terminate_session(state, :session_failed, %{"error" => error.message})
  end

  @doc false
  @spec handle_approval_request(State.t(), Message.t()) :: State.t()
  def handle_approval_request(state, message) do
    request_id = message.request_id || ID.generate("request")
    message = %{message | request_id: request_id}
    stale = stale_approval_request?(state, message)
    full = approval_limit_reached?(state, request_id)

    if stale or full do
      reject_approval_request(state, message, full)
    else
      accept_approval_request(state, message)
    end
  end

  # A native background callback can ask permission between harness turns.
  # Forward that session-level request to the host; a concrete old turn
  # still has no authority to ask after it ended.
  defp stale_approval_request?(state, message) do
    active_turn_id = state.active && state.active.id

    message.turn_id != active_turn_id or stale_turn_message?(state, message) or
      (is_nil(active_turn_id) and state.status not in [:idle, :awaiting_approval])
  end

  defp approval_limit_reached?(state, request_id) do
    not Map.has_key?(state.pending_approvals, request_id) and
      map_size(state.pending_approvals) >= state.request.max_pending_approvals
  end

  defp reject_approval_request(state, message, full) do
    request_id = message.request_id
    _ = deny_approval(state, request_id, if(full, do: "approval limit reached", else: "stale approval request"))

    SignalStore.append(
      state,
      Message.new!(
        type: :provider_message,
        request_id: request_id,
        payload: %{
          "kind" => if(full, do: "approval_limit_reached", else: "stale_approval_denied"),
          "turn_id" => message.turn_id
        }
      )
    )
  end

  defp accept_approval_request(state, message) do
    request_id = message.request_id

    case Map.get(state.pending_approvals, request_id) do
      %{timer: timer} -> Timers.cancel(timer)
      nil -> :ok
    end

    timer = Timers.approval(state.request.approval_timeout_ms, request_id)
    approvals = Map.put(state.pending_approvals, request_id, %{message: message, timer: timer})
    %{SignalStore.append(state, message) | pending_approvals: approvals, status: :awaiting_approval}
  end

  defp cancel_queued(state, reason) do
    case :queue.out(state.queue) do
      {{:value, {turn_id, request}}, queue} ->
        active = ActiveTurn.new(turn_id, request, state.buffer.max_bytes)

        state = %{
          state
          | queue: queue,
            queued_bytes: max(0, state.queued_bytes - :erlang.external_size(request)),
            active: active,
            status: :running
        }

        state = finish_turn(state, :turn_interrupted, %{"reason" => reason}, nil, nil, false)
        cancel_queued(%{state | status: :closing}, reason)

      {:empty, _queue} ->
        %{state | queue: :queue.new(), active: nil}
    end
  end

  defp deny_pending_approvals(state, reason) do
    Enum.reduce(state.pending_approvals, %{state | pending_approvals: %{}}, fn
      {request_id, approval}, state ->
        Timers.cancel(approval.timer)

        response = %ApprovalResponse{
          decision: :deny,
          scope: :once,
          reason: reason,
          provider_options: %{}
        }

        if state.handle, do: ACP.respond_approval(state.handle, request_id, response)

        SignalStore.append(
          state,
          Message.new!(
            type: :approval_resolved,
            turn_id: state.active && state.active.id,
            request_id: request_id,
            payload: %{"decision" => "deny", "scope" => "once", "reason" => reason}
          )
        )
    end)
  end

  defp deny_approval(state, request_id, reason) do
    response = %ApprovalResponse{
      decision: :deny,
      scope: :once,
      reason: reason,
      provider_options: %{}
    }

    if state.handle, do: ACP.respond_approval(state.handle, request_id, response), else: :ok
  end

  defp normalize_turn_error(_state, nil, _payload, status) when status in [:completed, :interrupted], do: nil

  defp normalize_turn_error(state, nil, payload, :failed) do
    details = if is_map(payload["process"]), do: %{process: payload["process"]}, else: %{}
    Error.execution(Map.get(payload, "error", "turn failed"), provider: state.provider, details: details)
  end

  defp normalize_turn_error(state, error, _payload, _status), do: normalize_error(state, error)

  defp normalize_error(state, %Error{} = error), do: %{error | provider: error.provider || state.provider}

  defp normalize_error(state, reason),
    do: Error.execution("interactive session failed", provider: state.provider, cause: reason)

  defp stale_turn_message?(state, %Message{turn_id: turn_id}) when is_binary(turn_id),
    do: is_nil(state.active) or state.active.id != turn_id

  defp stale_turn_message?(_state, _message), do: false

  defp retain_result(state, result) do
    bytes = :erlang.external_size(result)

    trim_results(%{
      state
      | results: Map.put(state.results, result.turn_id, result),
        result_order: :queue.in({result.turn_id, bytes}, state.result_order),
        result_bytes: state.result_bytes + bytes
    })
  end

  defp trim_results(state) do
    if results_over_limit?(state) do
      {{:value, {id, bytes}}, order} = :queue.out(state.result_order)

      trim_results(%{
        state
        | results: Map.delete(state.results, id),
          result_order: order,
          result_bytes: state.result_bytes - bytes,
          known_turns: MapSet.delete(state.known_turns, id)
      })
    else
      state
    end
  end

  defp results_over_limit?(state) do
    map_size(state.results) > state.request.max_retained_turns or
      state.result_bytes > state.request.max_result_bytes
  end

  defp error_message(%Error{message: message}), do: message
  defp error_message(reason), do: inspect(reason)
  defp timestamp, do: DateTime.utc_now() |> DateTime.to_iso8601()
end
