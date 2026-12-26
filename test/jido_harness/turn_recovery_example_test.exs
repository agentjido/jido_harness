Code.require_file("../../guides/recipes/turn_recovery.exs", __DIR__)

defmodule Jido.Harness.TurnRecoveryExampleTest do
  use ExUnit.Case, async: false

  alias Jido.Harness.Examples.TurnRecovery
  alias Jido.Harness.Session
  alias Jido.Harness.TestHelpers

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    TestHelpers.configure_test_provider(%{journal_dir: dir})
    receipts = Path.join(dir, "receipts")
    {:ok, session_id} = Session.start(:test, %{env: %{"HARNESS_FIXTURE_PROMPT_LOG" => receipts}})
    assert {:ok, %{state: :idle}} = Session.info(session_id)
    %{session_id: session_id, receipts: receipts}
  end

  test "a second wait gets the delayed reply to the only submission", %{session_id: session_id, receipts: receipts} do
    assert {:accepted, %{session_id: ^session_id, turn_id: turn_id} = ids} = TurnRecovery.submit(session_id, "slow")
    assert {:unknown, ^ids, :timeout} = TurnRecovery.await(ids, 10)

    assert {:ok, %{session_id: ^session_id, turn_id: ^turn_id, status: :completed, text: "fixture-ok"}} =
             TurnRecovery.recover(ids, :wait, 5_000)

    assert :ok = Session.close(session_id)
    assert Enum.count(File.stream!(receipts)) == 1
  end

  test "an explicit interrupt ends the only submission and leaves the session idle", %{
    session_id: session_id,
    receipts: receipts
  } do
    assert {:accepted, %{session_id: ^session_id, turn_id: turn_id} = ids} = TurnRecovery.submit(session_id, "wait")
    assert {:unknown, ^ids, :timeout} = TurnRecovery.await(ids, 10)
    assert {:ok, %{state: :running, active_turn_id: ^turn_id}} = Session.info(session_id)

    assert {:ok, %{session_id: ^session_id, turn_id: ^turn_id, status: :interrupted}} =
             TurnRecovery.recover(ids, :interrupt, 5_000)

    assert {:ok, signals} = Session.replay(session_id, cursor: 0)

    assert Enum.count(signals, fn signal ->
             signal.data["turn_id"] == turn_id and signal.type == "jido.harness.turn.interrupted"
           end) == 1

    assert {:ok, %{state: :idle}} = Session.info(session_id)
    assert :ok = Session.close(session_id)
    assert Enum.count(File.stream!(receipts)) == 1
  end

  test "a second timeout and a missing session preserve both IDs", %{session_id: session_id, receipts: receipts} do
    assert {:accepted, ids} = TurnRecovery.submit(session_id, "wait")
    assert {:unknown, ^ids, :timeout} = TurnRecovery.await(ids, 10)
    assert {:unknown, ^ids, :timeout} = TurnRecovery.recover(ids, :wait, 10)
    assert {:rejected, :busy} = TurnRecovery.submit(session_id, "different task")

    assert :ok = Session.close(session_id)
    assert :ok = Session.prune(session_id)
    assert {:unknown, ^ids, :not_found} = TurnRecovery.recover(ids, :interrupt, 10)
    assert Enum.count(File.stream!(receipts)) == 1
  end

  test "a late interrupt reads the original result and leaves the next turn running", %{session_id: session_id} do
    assert {:accepted, first} = TurnRecovery.submit(session_id, "slow")
    assert {:unknown, ^first, :timeout} = TurnRecovery.await(first, 10)
    assert {:ok, result} = Session.await(session_id, first.turn_id, 5_000)
    assert {:accepted, %{turn_id: second_id}} = TurnRecovery.submit(session_id, "wait")

    assert {:ok, ^result} = TurnRecovery.recover(first, :interrupt, 5_000)
    assert {:ok, %{state: :running, active_turn_id: ^second_id}} = Session.info(session_id)
  end

  test "a provider failure after acceptance is a terminal result", %{session_id: session_id, receipts: receipts} do
    assert {:accepted, %{turn_id: turn_id} = ids} = TurnRecovery.submit(session_id, "fail")
    assert {:ok, %{status: :failed, turn_id: ^turn_id}} = TurnRecovery.await(ids, 5_000)
    assert :ok = Session.close(session_id)
    assert Enum.count(File.stream!(receipts)) == 1
  end
end
