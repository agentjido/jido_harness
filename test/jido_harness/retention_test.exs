defmodule Jido.Harness.RetentionTest do
  use ExUnit.Case, async: false

  import Jido.Harness.TestHelpers

  alias Jido.Harness.{Retention, Run}

  setup context do
    journal_dir = Path.join(System.tmp_dir!(), "jido-harness-retention-test-#{System.unique_integer([:positive])}")
    original = Application.get_env(:jido_harness, :process_manager)

    on_exit(fn ->
      if original,
        do: Application.put_env(:jido_harness, :process_manager, original),
        else: Application.delete_env(:jido_harness, :process_manager)
    end)

    configure_test_provider(Map.put(context, :journal_dir, journal_dir))
    {:ok, journal_dir: journal_dir}
  end

  defp sweep(journal_dir, settings) do
    Application.put_env(:jido_harness, :process_manager, Map.put(settings, :journal_dir, journal_dir))
    assert {:noreply, :state} = Retention.handle_info(:sweep, :state)
  end

  test "a sweep prunes only finished resources older than the terminal TTL", %{journal_dir: journal_dir} do
    Application.put_env(:jido_harness, :process_manager, %{journal_dir: journal_dir})

    assert {:ok, finished} = Jido.Harness.Process.start(executable: "/bin/sh", argv: ["-c", "exit 0"])
    assert {:ok, %{state: :exited}} = Jido.Harness.Process.await(finished, 5_000)
    assert {:ok, running} = Jido.Harness.Process.start(executable: "/bin/cat", stdin: true)
    assert {:ok, run_id} = Run.start(:test, %{prompt: "ok"})
    assert {:ok, %{status: :completed}} = Run.await(run_id, 5_000)

    # The default 24-hour TTL keeps recently finished resources.
    sweep(journal_dir, %{retention_sweep_ms: 1})
    assert_receive :sweep, 1_000
    assert {:ok, _info} = Jido.Harness.Process.info(finished)
    assert {:ok, _info} = Run.info(run_id)

    sweep(journal_dir, %{terminal_ttl_ms: 0, retention_sweep_ms: 1})
    assert_receive :sweep, 1_000

    process_ids = Enum.map(Jido.Harness.Process.list(), & &1.process_id)
    refute finished in process_ids
    assert running in process_ids
    refute run_id in Enum.map(Run.list(), & &1.run_id)
    assert {:ok, %{state: :running, finished_at: nil}} = Jido.Harness.Process.info(running)
  end
end
