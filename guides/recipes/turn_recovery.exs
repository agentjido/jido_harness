defmodule Jido.Harness.Examples.TurnRecovery do
  @moduledoc """
  Submit once. Keep the Harness IDs so a later caller can recover the turn.
  """

  alias Jido.Harness.Session

  def submit(session_id, prompt) do
    case Session.send_message(session_id, prompt) do
      {:ok, turn_id} -> {:accepted, %{session_id: session_id, turn_id: turn_id}}
      {:error, :busy} -> {:rejected, :busy}
      {:error, reason} -> {:unknown, %{session_id: session_id, turn_id: nil}, reason}
    end
  end

  def await(ids, timeout) do
    case Session.await(ids.session_id, ids.turn_id, timeout) do
      {:ok, turn} -> {:ok, turn}
      {:error, reason} -> {:unknown, ids, reason}
    end
  end

  def recover(%{session_id: session_id, turn_id: turn_id} = ids, action, timeout)
      when action in [:wait, :interrupt] do
    case Session.info(session_id) do
      {:ok, %{active_turn_id: ^turn_id}} when action == :interrupt ->
        interrupt(ids, timeout)

      {:ok, _info} ->
        # The result can still be available after a different turn starts.
        await(ids, timeout)

      {:error, reason} ->
        {:unknown, ids, reason}
    end
  end

  defp interrupt(ids, timeout) do
    case Session.interrupt(ids.session_id, ids.turn_id) do
      :ok -> await(ids, timeout)
      # The turn can finish between info and interrupt.
      {:error, reason} when reason in [:no_active_turn, :not_active] -> await(ids, timeout)
      {:error, reason} -> {:unknown, ids, {:interrupt_failed, reason}}
    end
  end
end
