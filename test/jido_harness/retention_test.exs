defmodule Jido.Harness.RetentionTest do
  # A sweep prunes every finished resource in the VM, so no other test may run.
  use ExUnit.Case, async: false

  alias Jido.Harness.{Retention, Run, Session}

  setup do
    original = Application.get_env(:jido_harness, :process_manager)
    on_exit(fn -> Application.put_env(:jido_harness, :process_manager, original) end)
  end

  defp sweep(settings) do
    Application.put_env(
      :jido_harness,
      :process_manager,
      Map.merge(Map.new(Application.get_env(:jido_harness, :process_manager)), settings)
    )

    assert {:noreply, :state} = Retention.handle_info(:sweep, :state)
  end

  test "a sweep prunes only finished resources older than the terminal TTL" do
    assert {:ok, finished} = Jido.Harness.Process.start(executable: "/bin/sh", argv: ["-c", "exit 0"])
    assert {:ok, %{state: :exited}} = Jido.Harness.Process.await(finished, 5_000)
    assert {:ok, running} = Jido.Harness.Process.start(executable: "/bin/cat", stdin: true)
    assert {:ok, run_id} = Run.start(:test, %{prompt: "ok"})
    assert {:ok, %{status: :completed}} = Run.await(run_id, 5_000)
    assert {:ok, session_id} = Session.start(:test)
    assert :ok = Session.close(session_id)
    assert {:ok, %{finished_at: finished_at}} = Session.info(session_id)
    assert is_binary(finished_at)

    # The default 24-hour TTL keeps recently finished resources.
    sweep(%{retention_sweep_ms: 1})
    assert_receive :sweep, 1_000
    assert {:ok, _info} = Jido.Harness.Process.info(finished)
    assert {:ok, _info} = Run.info(run_id)
    assert {:ok, _info} = Session.info(session_id)

    sweep(%{terminal_ttl_ms: 0, retention_sweep_ms: 1})
    assert_receive :sweep, 1_000

    process_ids = Enum.map(Jido.Harness.Process.list(), & &1.process_id)
    refute finished in process_ids
    assert running in process_ids
    refute run_id in Enum.map(Run.list(), & &1.run_id)
    refute session_id in Enum.map(Session.list(), & &1.session_id)
    assert {:ok, %{state: :running, finished_at: nil}} = Jido.Harness.Process.info(running)
    assert :ok = Jido.Harness.Process.cancel(running)
  end
end
