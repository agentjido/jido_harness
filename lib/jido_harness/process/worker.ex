defmodule Jido.Harness.ProcessWorker do
  @moduledoc false
  use GenServer, restart: :temporary

  alias Jido.Harness.{Buffer, ProcessInfo, Redaction, Signal, SignalLog, Waiters}
  alias Jido.Harness.Process.DriverMessage
  alias Jido.Harness.ProcessDriver
  alias Jido.Signal.Catalog

  @default_grace_ms 5_000
  @default_output_drain_ms 50
  @maximum_output_drain_ms 1_000
  @output_drain_deadline_factor 4
  @terminal_statuses [:exited, :failed, :cancelled, :timed_out]

  def start_link({id, spec}) do
    GenServer.start_link(__MODULE__, {id, spec}, name: {:via, Registry, {Jido.Harness.ProcessRegistry, id}})
  end

  @impl true
  def init({id, spec}) do
    Process.flag(:trap_exit, true)
    now = timestamp()
    manager_config = Application.get_env(:jido_harness, :process_manager, %{}) |> Map.new()
    memory_bytes = Map.get(spec.retention, :memory_bytes, Map.get(manager_config, :memory_bytes, 1_048_576))
    signal_log = SignalLog.open(:process, id, Map.put_new(spec.retention, :memory_bytes, memory_bytes))

    state = %{
      id: id,
      spec: spec,
      secrets: Redaction.prepare(Redaction.secrets_from_env(spec.env)),
      driver: Application.get_env(:jido_harness, :process_driver) || ProcessDriver.default(),
      exec_pid: nil,
      os_pid: nil,
      status: :starting,
      started_at: now,
      finished_at: nil,
      exit_status: nil,
      error: nil,
      sequence: 0,
      buffer: Buffer.new(memory_bytes),
      signal_log: signal_log,
      runtime_timer: nil,
      runtime_token: nil,
      idle_timer: nil,
      idle_token: nil,
      stop_reason: nil,
      escalation_timer: nil,
      exit_drain_timer: nil,
      exit_drain_token: nil,
      exit_drain_deadline_timer: nil,
      exit_drain_deadline_token: nil,
      exit_reason: nil,
      waiters: %{},
      output_waiter: nil,
      cancel_grace_ms: Map.get(manager_config, :cancel_grace_ms, @default_grace_ms),
      term_grace_ms: Map.get(manager_config, :term_grace_ms, @default_grace_ms),
      output_drain_ms: bounded_output_drain_ms(Map.get(manager_config, :output_drain_ms, @default_output_drain_ms))
    }

    state = Map.put(state, :owner_monitor, monitor_owner(spec.lifecycle_owner))

    {:ok, state, {:continue, :start}}
  end

  @impl true
  def handle_continue(:start, state) do
    case state.driver.start(state.spec, self()) do
      {:ok, exec_pid, os_pid} ->
        state = %{state | exec_pid: exec_pid, os_pid: os_pid, status: :running}
        state = append(state, :started, nil, %{"os_pid" => os_pid})
        state = schedule_runtime(state) |> schedule_idle()
        {:noreply, state}

      {:error, reason} ->
        state = %{state | status: :failed, error: reason, finished_at: timestamp()}
        state = state |> append(:failed, nil, %{"error" => inspect(reason)}) |> notify_waiters()
        {:noreply, state}
    end
  end

  @impl true
  def handle_call(:info, _from, state), do: {:reply, {:ok, info(state)}, state}

  def handle_call({:await, _request_ref}, _from, %{status: status} = state) when status in @terminal_statuses,
    do: {:reply, {:ok, info(state)}, state}

  def handle_call({:await, request_ref}, from, state),
    do: {:noreply, %{state | waiters: Waiters.add(state.waiters, request_ref, from)}}

  def handle_call({:replay, cursor, limit}, _from, state) do
    {signals, state} = replay_records(state, cursor, limit)
    {:reply, {:ok, signals}, state}
  end

  def handle_call({:replay_page, cursor, limits}, _from, state) do
    {page, signal_log} =
      SignalLog.replay(state.signal_log, cursor, limits.max_signals, limits.max_bytes, &record_to_signal(state.id, &1))

    {:reply, {:ok, page}, %{state | signal_log: signal_log}}
  end

  def handle_call({:live_output, _cursor, _limit}, _from, %{output_waiter: waiter} = state)
      when not is_nil(waiter),
      do: {:reply, {:error, :reader_busy}, state}

  def handle_call({:live_output, cursor, limit}, from, state) do
    cond do
      cursor < state.sequence ->
        signals =
          state.buffer
          |> Buffer.signals()
          |> Enum.filter(&(Signal.sequence(&1) > cursor))
          |> Enum.take(limit)

        {:reply, live_output_reply(signals, cursor, state), state}

      state.status in @terminal_statuses ->
        {:reply, :eof, state}

      true ->
        monitor = Process.monitor(elem(from, 0))
        {:noreply, %{state | output_waiter: {from, monitor}}}
    end
  end

  def handle_call({:input, data}, _from, %{status: :running, exit_drain_token: nil} = state) do
    data = if data == :eof and state.spec.pty != false, do: <<4>>, else: data
    {:reply, state.driver.send_input(state.exec_pid || state.os_pid, data), state}
  end

  def handle_call({:input, _data}, _from, state), do: {:reply, {:error, :not_running}, state}

  def handle_call(:cancel, _from, %{exit_drain_token: token} = state) when not is_nil(token),
    do: {:reply, :ok, state}

  def handle_call(:cancel, _from, state) when state.status in [:starting, :running, :stopping] do
    {:reply, :ok, begin_stop(state, :cancelled)}
  end

  def handle_call(:cancel, _from, state), do: {:reply, :ok, state}

  def handle_call(:kill, _from, %{exit_drain_token: token} = state) when not is_nil(token),
    do: {:reply, :ok, state}

  def handle_call(:kill, _from, state) when state.status in [:starting, :running, :stopping] do
    _ = signal(state, :sigkill)
    {:reply, :ok, %{state | status: :stopping, stop_reason: state.stop_reason || :cancelled}}
  end

  def handle_call(:kill, _from, state), do: {:reply, :ok, state}

  def handle_call(:prune, _from, state) when state.status in [:exited, :failed, :cancelled, :timed_out] do
    case SignalLog.remove(state.signal_log) do
      :ok -> {:stop, :normal, :ok, state}
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call(:prune, _from, state), do: {:reply, {:error, :running}, state}

  @impl true
  def handle_cast({:cancel_await, request_ref}, state),
    do: {:noreply, %{state | waiters: Waiters.cancel(state.waiters, request_ref)}}

  @impl true
  def handle_info({:stdout, os_pid, data}, %{os_pid: os_pid, status: status} = state)
      when status not in @terminal_statuses do
    {:noreply, state |> append(:stdout, :stdout, data) |> schedule_after_output()}
  end

  def handle_info({:stderr, os_pid, data}, %{os_pid: os_pid, status: status} = state)
      when status not in @terminal_statuses do
    {:noreply, state |> append(:stderr, :stderr, data) |> schedule_after_output()}
  end

  def handle_info({:DOWN, _monitor, :process, exec_pid, reason}, %{exec_pid: exec_pid} = state) do
    {:noreply, begin_exit_drain(state, reason)}
  end

  def handle_info({:EXIT, exec_pid, reason}, %{exec_pid: exec_pid} = state) do
    {:noreply, begin_exit_drain(state, reason)}
  end

  def handle_info({:finish_exit, token}, %{exit_drain_token: token} = state) when not is_nil(token) do
    {:noreply, finish(state, state.exit_reason)}
  end

  def handle_info({:finish_exit_deadline, token}, %{exit_drain_deadline_token: token} = state)
      when not is_nil(token) do
    {:noreply, finish(state, state.exit_reason)}
  end

  def handle_info({:runtime_timeout, token}, %{runtime_token: token} = state) when not is_nil(token) do
    {:noreply, begin_stop(state, :timed_out)}
  end

  def handle_info({:idle_timeout, token}, %{idle_token: token} = state) when not is_nil(token) do
    {:noreply, begin_stop(state, :timed_out)}
  end

  def handle_info(
        {:DOWN, monitor, :process, _owner, _reason},
        %{owner_monitor: monitor, exit_drain_token: token} = state
      )
      when not is_nil(token) do
    {:noreply, state}
  end

  def handle_info({:DOWN, monitor, :process, _owner, _reason}, %{owner_monitor: monitor} = state) do
    {:noreply, begin_stop(state, :cancelled)}
  end

  def handle_info({:DOWN, monitor, :process, _pid, _reason}, state) do
    state =
      case state.output_waiter do
        {_from, ^monitor} -> %{state | output_waiter: nil}
        _ -> %{state | waiters: Waiters.drop_monitor(state.waiters, monitor)}
      end

    {:noreply, state}
  end

  def handle_info({:escalate, :sigterm}, %{status: :stopping, exit_drain_token: nil} = state) do
    _ = signal(state, :sigterm)
    timer = Process.send_after(self(), {:escalate, :sigkill}, state.term_grace_ms)
    {:noreply, %{state | escalation_timer: timer}}
  end

  def handle_info({:escalate, :sigkill}, %{status: :stopping, exit_drain_token: nil} = state) do
    _ = signal(state, :sigkill)
    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    if state.status in [:starting, :running, :stopping], do: signal(state, :sigkill)
    SignalLog.close(state.signal_log)
  end

  defp append(state, type, stream, data) do
    sequence = state.sequence + 1

    message = %DriverMessage{
      type: type,
      timestamp: timestamp(),
      stream: stream,
      data: data,
      metadata: %{}
    }

    {:ok, signal} = Signal.from_process(message, state.id, sequence)
    {buffer, signal_log} = SignalLog.append(state.buffer, state.signal_log, signal, state.secrets)
    :telemetry.execute([:jido, :harness, :process, type], %{count: 1}, %{process_id: state.id})

    %{state | sequence: sequence, buffer: buffer, signal_log: signal_log}
    |> deliver_output(signal)
  end

  defp deliver_output(%{output_waiter: nil} = state, _signal), do: state

  defp deliver_output(%{output_waiter: {from, monitor}} = state, signal) do
    Process.demonitor(monitor, [:flush])
    GenServer.reply(from, {:ok, [signal]})
    %{state | output_waiter: nil}
  end

  defp live_output_reply([first | _] = signals, cursor, _state) do
    if Signal.sequence(first) == cursor + 1,
      do: {:ok, signals},
      else: {:gap, Signal.sequence(first)}
  end

  defp live_output_reply([], _cursor, state), do: {:gap, state.sequence + 1}

  defp replay_records(state, cursor, limit) do
    {page, signal_log} = SignalLog.replay(state.signal_log, cursor, limit, 1_048_576, &record_to_signal(state.id, &1))
    signals = SignalLog.signals(page, &Function.identity/1, &gap_signal(state.id, &1))
    {signals, %{state | signal_log: signal_log}}
  end

  defp gap_signal(id, gap), do: Signal.replay_gap(:process, id, gap)

  defp record_to_signal(_id, %Jido.Signal{} = signal), do: signal

  defp record_to_signal(_id, %{"format_version" => 2, "signal" => wire}) do
    {:ok, signal} = Catalog.decode(Signal.catalog(), wire)
    signal
  end

  defp begin_stop(state, reason) when state.status in [:starting, :running, :stopping] do
    _ = signal(state, :sigint)
    cancel_timer(state.runtime_timer)
    cancel_timer(state.idle_timer)
    cancel_timer(state.escalation_timer)
    timer = Process.send_after(self(), {:escalate, :sigterm}, state.cancel_grace_ms)
    %{state | status: :stopping, stop_reason: state.stop_reason || reason, escalation_timer: timer}
  end

  defp begin_stop(state, _reason), do: state

  defp finish(%{status: status} = state, _reason) when status in @terminal_statuses, do: state

  defp finish(state, reason) do
    cancel_timer(state.runtime_timer)
    cancel_timer(state.idle_timer)
    cancel_timer(state.escalation_timer)
    cancel_timer(state.exit_drain_timer)
    cancel_timer(state.exit_drain_deadline_timer)
    exit_status = exit_status(reason)

    {status, event_type} =
      case state.stop_reason do
        :cancelled -> {:cancelled, :cancelled}
        :timed_out -> {:timed_out, :timed_out}
        nil when exit_status == 0 -> {:exited, :exited}
        nil -> {:failed, :failed}
      end

    state = %{
      state
      | status: status,
        exit_status: exit_status,
        finished_at: timestamp(),
        error: error_reason(status, exit_status, reason),
        exit_drain_timer: nil,
        exit_drain_token: nil,
        exit_drain_deadline_timer: nil,
        exit_drain_deadline_token: nil,
        exit_reason: nil
    }

    state
    |> append(event_type, nil, %{"exit_status" => exit_status, "reason" => inspect(reason)})
    |> notify_waiters()
  end

  defp schedule_runtime(%{spec: %{runtime_timeout_ms: :infinity}} = state), do: state

  defp schedule_runtime(state) do
    token = make_ref()
    timer = Process.send_after(self(), {:runtime_timeout, token}, state.spec.runtime_timeout_ms)
    %{state | runtime_timer: timer, runtime_token: token}
  end

  defp schedule_idle(%{spec: %{idle_timeout_ms: :infinity}} = state), do: state

  defp schedule_idle(state) do
    cancel_timer(state.idle_timer)
    token = make_ref()
    timer = Process.send_after(self(), {:idle_timeout, token}, state.spec.idle_timeout_ms)
    %{state | idle_timer: timer, idle_token: token}
  end

  defp signal(%{exec_pid: nil, os_pid: nil}, _signal), do: :ok
  defp signal(state, signal), do: state.driver.signal(state.os_pid || state.exec_pid, signal)
  defp cancel_timer(nil), do: :ok
  defp cancel_timer(timer), do: Process.cancel_timer(timer, async: true, info: false)

  defp begin_exit_drain(%{status: status} = state, _reason)
       when status in @terminal_statuses,
       do: state

  defp begin_exit_drain(%{exit_drain_token: token} = state, _reason)
       when not is_nil(token),
       do: state

  defp begin_exit_drain(state, reason) do
    cancel_timer(state.runtime_timer)
    cancel_timer(state.idle_timer)
    cancel_timer(state.escalation_timer)

    token = make_ref()
    timer = Process.send_after(self(), {:finish_exit, token}, state.output_drain_ms)
    deadline_token = make_ref()

    deadline_timer =
      Process.send_after(
        self(),
        {:finish_exit_deadline, deadline_token},
        output_drain_deadline_ms(state.output_drain_ms)
      )

    %{
      state
      | runtime_timer: nil,
        runtime_token: nil,
        idle_timer: nil,
        idle_token: nil,
        escalation_timer: nil,
        exit_drain_timer: timer,
        exit_drain_token: token,
        exit_drain_deadline_timer: deadline_timer,
        exit_drain_deadline_token: deadline_token,
        exit_reason: reason
    }
  end

  defp bounded_output_drain_ms(value)
       when is_integer(value) and value >= 0,
       do: min(value, @maximum_output_drain_ms)

  defp bounded_output_drain_ms(_value), do: @default_output_drain_ms

  defp output_drain_deadline_ms(0), do: 0
  defp output_drain_deadline_ms(value), do: value * @output_drain_deadline_factor

  defp schedule_after_output(%{exit_drain_token: nil} = state),
    do: schedule_idle(state)

  defp schedule_after_output(state) do
    cancel_timer(state.exit_drain_timer)
    token = make_ref()
    timer = Process.send_after(self(), {:finish_exit, token}, state.output_drain_ms)
    %{state | exit_drain_timer: timer, exit_drain_token: token}
  end

  defp info(state) do
    %ProcessInfo{
      process_id: state.id,
      state: state.status,
      started_at: state.started_at,
      finished_at: state.finished_at,
      os_pid: state.os_pid,
      exit_status: state.exit_status,
      error: state.error,
      journal_dir: SignalLog.dir(state.signal_log),
      replay_store: SignalLog.info(state.signal_log),
      output_cursor: state.sequence,
      metadata: state.spec.metadata
    }
  end

  defp notify_waiters(state) do
    %{state | waiters: Waiters.reply_all(state.waiters, {:ok, info(state)})}
  end

  defp exit_status(:normal), do: 0
  defp exit_status({:exit_status, status}) when is_integer(status), do: decode_wait_status(status)
  defp exit_status({:exit_code, code}) when is_integer(code), do: code
  defp exit_status(status) when is_integer(status), do: decode_wait_status(status)
  defp exit_status(_reason), do: nil
  defp error_reason(:failed, exit_status, _reason), do: {:exit_status, exit_status}
  defp error_reason(_status, _exit_status, _reason), do: nil

  defp decode_wait_status(status) do
    case :jido_harness_exec.status(status) do
      {:status, exit_status} -> exit_status
      {:signal, signal, _core?} -> 128 + :jido_harness_exec.signal_to_int(signal)
    end
  rescue
    _error -> status
  end

  defp monitor_owner(owner) when is_pid(owner), do: Process.monitor(owner)
  defp monitor_owner(_owner), do: nil

  defp timestamp, do: DateTime.utc_now() |> DateTime.to_iso8601()
end
