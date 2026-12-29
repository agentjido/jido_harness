defmodule Jido.Harness.ACPSteeringTimeoutTest do
  # The steering timeout is read from application env, which every session in
  # the VM shares.
  use ExUnit.Case, async: false

  import Jido.Harness.TestHelpers, only: [subscribe_signals: 1]

  alias Jido.Harness.Session

  setup :subscribe_signals

  setup do
    Application.put_env(:jido_harness, :acp_steer_timeout_ms, 100)
    on_exit(fn -> Application.delete_env(:jido_harness, :acp_steer_timeout_ms) end)
  end

  @tag :capture_log
  test "a steering timeout fails the session before a late reply can start an untracked turn" do
    assert {:ok, session_id} =
             Session.start(:claude, %{
               env: %{"HARNESS_FIXTURE_STEERING" => "1", "HARNESS_FIXTURE_STEERING_NEW_TURN" => "1"}
             })

    assert_receive {:harness_signal, ^session_id, :session_ready}, 5_000
    process = Enum.find(Jido.Harness.Process.list(), &(&1.metadata[:session_id] == session_id))
    assert %{state: :running} = process
    assert {:ok, turn_id} = Session.send_message(session_id, "wait")
    steering = Task.async(fn -> Session.steer(session_id, "continue") end)

    # The fixture holds the reply until another configuration request. Once
    # it times out, the provider must stop before it can send startedNewTurn.
    assert {:ok, %{status: :completed}} = Session.await(session_id, turn_id, 2_000)
    assert {:error, {:steering_failed, :timeout}} = Task.await(steering, 5_000)
    assert_receive {:harness_signal, ^session_id, :session_failed}, 5_000
    assert {:ok, %{state: :failed, active_turn_id: nil}} = Session.info(session_id)
    assert {:ok, %{state: state}} = Jido.Harness.Process.await(process.process_id, 2_000)
    assert state in [:cancelled, :exited]
    assert {:error, :closed} = Session.send_message(session_id, "next")
  end
end
