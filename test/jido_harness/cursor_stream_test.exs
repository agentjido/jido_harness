defmodule Jido.Harness.CursorStreamTest do
  use ExUnit.Case, async: true

  alias Jido.Harness.CursorStream

  test "replays once more after observing terminal state" do
    replay = fn _cursor, _limit ->
      count = Process.get(:terminal_replay_count, 0)
      Process.put(:terminal_replay_count, count + 1)

      case count do
        0 ->
          {:ok, []}

        1 ->
          {:ok, [%{sequence: 1, value: :trailing}]}

        _ ->
          {:ok, []}
      end
    end

    stream = CursorStream.build(replay, fn -> {:ok, :terminal} end, &(&1 == :terminal))

    assert Enum.to_list(stream) == [%{sequence: 1, value: :trailing}]
    assert Process.get(:terminal_replay_count) == 4
  end

  test "halts after terminal state when the final replay is empty" do
    replay = fn _cursor, _limit ->
      Process.put(:empty_terminal_replay_count, Process.get(:empty_terminal_replay_count, 0) + 1)
      {:ok, []}
    end

    stream = CursorStream.build(replay, fn -> {:ok, :terminal} end, &(&1 == :terminal))

    assert Enum.to_list(stream) == []
    assert Process.get(:empty_terminal_replay_count) == 2
  end

  test "advances the cursor, polls while not terminal, and stops on a replay error" do
    test_pid = self()

    replay = fn cursor, limit ->
      send(test_pid, {:replay, cursor, limit})

      case cursor do
        0 -> {:ok, [%{sequence: 1}, %{sequence: 3}]}
        3 -> if Process.put(:polled, true), do: {:error, :gone}, else: {:ok, []}
      end
    end

    info = fn ->
      send(test_pid, :info)
      {:ok, :running}
    end

    stream = CursorStream.build(replay, info, &(&1 == :terminal), cursor: 0, limit: 2, poll_interval_ms: 1)

    assert Enum.to_list(stream) == [%{sequence: 1}, %{sequence: 3}]
    assert_received {:replay, 0, 2}
    assert_received {:replay, 3, 2}
    assert_received :info
    assert_received {:replay, 3, 2}
    refute_received {:replay, _cursor, _limit}
  end

  test "stops when resource info cannot be read" do
    stream = CursorStream.build(fn 5, 100 -> {:ok, []} end, fn -> {:error, :not_found} end, fn _ -> true end, cursor: 5)
    assert Enum.to_list(stream) == []
  end

  test "stops when the replay after terminal state fails" do
    replay = fn _cursor, _limit ->
      if Process.put(:terminal_error, true), do: {:error, :gone}, else: {:ok, []}
    end

    stream = CursorStream.build(replay, fn -> {:ok, :terminal} end, &(&1 == :terminal))
    assert Enum.to_list(stream) == []
    assert Process.get(:terminal_error)
  end
end
