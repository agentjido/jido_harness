# Recover a turn after a wait timeout

A timeout from `Jido.Harness.Session.await/3` ends the caller's wait. The
provider can still finish the work. If you close the session and send the
prompt in a new session, the provider can do the work twice.

## Run the offline example

Use a source checkout with dependencies installed and Python 3 on the path.
Run the demo from the repository root.

```console
MIX_ENV=test mix run guides/recipes/turn_recovery_demo.exs
```

The [demo](turn_recovery_demo.exs) uses the local fake ACP provider. It needs
no credentials. Both initial waits time out. The first turn returns
`:completed` after a second wait. The second returns `:interrupted` after an
explicit interrupt. Compare each result's turn ID with the ID at acceptance.

## Save the IDs before you wait

The [recipe](turn_recovery.exs) separates submission from recovery.
`TurnRecovery.submit/2` calls `Session.send_message/2` once. As soon as
Harness returns `{:ok, turn_id}`, the recipe returns
`{:accepted, %{session_id: session_id, turn_id: turn_id}}`.

Save both Harness IDs with the application request before the first wait.
For example, an HTTP handler can store the pair in a job record. A later
request for the same job can use the saved pair. The provider's resume
token cannot identify the accepted turn.

## Check the original session

For an accepted turn, choose `:wait` to allow more time. Choose `:interrupt`
only when the caller wants to stop that turn.

```elixir
alias Jido.Harness.Examples.TurnRecovery

case TurnRecovery.await(ids, 1_200) do
  {:unknown, ^ids, :timeout} -> TurnRecovery.recover(ids, :wait, 5_000)
  other -> other
end
```

`recover/3` calls `Session.info/1` with the original session ID. For
`:interrupt`, it checks `active_turn_id` and passes the saved turn ID to
`Session.interrupt/2`. The turn can finish between these calls. Using
`:active` could stop a different turn. In either case, use `Session.await/3`
with the saved IDs to read the actual result.

## Check the retained Signals

Use the saved turn ID to select Signals from the original session.

```elixir
{:ok, signals} = Jido.Harness.Session.replay(ids.session_id, cursor: 0)

for %Jido.Signal{} = signal <- signals, signal.data["turn_id"] == ids.turn_id do
  signal.type
end
```

For example, a successful interrupt produces `jido.harness.turn.interrupted`.
Signal retention and result retention are separate. A missing Signal does
not show that the provider did no work.

## Decide what to report

| Recipe result | Application action |
| --- | --- |
| `{:ok, turn}` | Check `turn.status`. Report `:completed`, `:failed` or `:interrupted`. A failure or interruption can follow a provider action. |
| `{:unknown, ids, reason}` | Return the IDs and reason with an unknown outcome. For example, a second wait can time out or a retained result can expire. Keep the record for later checks. |
| `{:rejected, :busy}` | Harness refused this submission before acceptance. A caller can try it again when the session is idle. |

Allow automatic resubmission only after a confirmed failure before
acceptance. The recipe treats only `:busy` as a confirmed rejection.
If the submission response is lost, keep the session ID and
report that the turn ID is unavailable. Do not assume that the provider
received nothing. Never resubmit an accepted turn automatically.

See [interactive sessions](../interactive_sessions.md) for result retention
and [ownership and timeouts](../ownership_timeouts_and_cancellation.md) for
the separate limits on provider execution.
