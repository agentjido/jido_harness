Code.require_file("turn_recovery.exs", __DIR__)

alias Jido.Harness.Examples.TurnRecovery
alias Jido.Harness.Session

# Use the OpenCode profile with the local fake ACP executable.
fixture = Path.expand("../../test/support/fixtures/fake_acp_cli.py", __DIR__)
{:ok, session_id} = Session.start(:opencode, %{acp_path: fixture})

recover = fn ids, action ->
  IO.puts("Session #{ids.session_id} accepted #{ids.turn_id}.")

  case TurnRecovery.await(ids, 10) do
    {:unknown, ^ids, :timeout} ->
      IO.puts("Wait timed out. The caller chose :#{action} for #{ids.turn_id}.")
      TurnRecovery.recover(ids, action, 5_000)

    other ->
      other
  end
end

try do
  {:ok, %{state: :idle}} = Session.info(session_id)

  with {:accepted, first} <- TurnRecovery.submit(session_id, "slow"),
       {:ok, %{status: :completed} = reply} <- recover.(first, :wait),
       {:accepted, second} <- TurnRecovery.submit(session_id, "wait"),
       {:ok, stopped} <- recover.(second, :interrupt) do
    IO.puts("After the second wait, #{reply.turn_id} had status #{inspect(reply.status)}.")
    IO.puts("After the interrupt, #{stopped.turn_id} had status #{inspect(stopped.status)}.")

    for %Jido.Signal{} = signal <- stopped.signals, signal.data["turn_id"] == second.turn_id do
      IO.puts("Signal for #{second.turn_id} was #{signal.type}.")
    end
  else
    {:unknown, ids, reason} -> IO.puts("Outcome unknown for #{inspect(ids)}. Reason was #{inspect(reason)}.")
    {:rejected, reason} -> IO.puts("Harness rejected the submission with #{inspect(reason)}.")
    {:ok, turn} -> IO.puts("Turn #{turn.turn_id} ended with #{inspect(turn.status)}.")
  end
after
  # Only the offline demo owns this disposable session.
  Session.close(session_id)
  Session.prune(session_id)
end
