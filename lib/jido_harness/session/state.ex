defmodule Jido.Harness.Session.State do
  @moduledoc false

  @enforce_keys [
    :id,
    :provider,
    :request,
    :adapter,
    :acp_agent,
    :context,
    :started_at,
    :buffer,
    :signal_log
  ]

  defstruct [
    :id,
    :provider,
    :request,
    :adapter,
    :acp_agent,
    :context,
    :started_at,
    :buffer,
    :signal_log,
    :handle,
    :handle_monitor,
    :finished_at,
    :provider_session_id,
    :terminal_signal,
    :active,
    :error,
    :secrets,
    timers: %{session_idle: nil, turn_runtime: nil, turn_idle: nil},
    timer_tokens: %{session_idle: nil, turn_runtime: nil, turn_idle: nil},
    status: :starting,
    sequence: 0,
    queue: {[], []},
    queued_bytes: 0,
    results: %{},
    result_order: {[], []},
    result_bytes: 0,
    known_turns: MapSet.new(),
    pending_approvals: %{},
    waiters: %{}
  ]

  @type t :: %__MODULE__{}
end
