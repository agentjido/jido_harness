defmodule Jido.Harness.SessionTimersTest do
  use ExUnit.Case, async: true

  alias Jido.Harness.Session.{State, Timers}
  alias Jido.Harness.SessionWorker

  test "a cancelled session idle message cannot close the next idle period" do
    first = Timers.schedule_session_idle(state())
    {ref, token} = first.session_idle_timer
    current = Timers.schedule_session_idle(first)
    refute Process.read_timer(ref)
    assert {:noreply, ^current} = SessionWorker.handle_info({:session_timeout, :idle, token}, current)
    assert %{session_idle_timer: nil} = Timers.cancel_session_idle(current)
  end

  test "refreshing the idle timer preserves the runtime deadline and ignores stale messages" do
    first = %{state() | active: %{id: "turn-1"}} |> Timers.schedule_turn_runtime() |> Timers.schedule_turn_idle()
    {idle_ref, token} = first.turn_idle_timer
    {runtime_ref, _} = first.turn_runtime_timer
    current = Timers.schedule_turn_idle(first)
    assert first.turn_runtime_timer == current.turn_runtime_timer
    refute Process.read_timer(idle_ref)
    assert is_integer(Process.read_timer(runtime_ref))
    assert {:noreply, ^current} = SessionWorker.handle_info({:session_timeout, :turn_idle, token}, current)
    assert {:noreply, ^current} = SessionWorker.handle_info({:session_timeout, :runtime, token}, current)
    assert :ok = Timers.cancel_all(current)
    refute Process.read_timer(runtime_ref)
  end

  defp state do
    request = %{session_idle_timeout_ms: 60_000, turn_idle_timeout_ms: 60_000, turn_runtime_timeout_ms: 60_000}
    struct(State, request: request, status: :idle)
  end
end
