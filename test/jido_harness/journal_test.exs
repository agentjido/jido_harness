defmodule Jido.Harness.JournalTest do
  use ExUnit.Case, async: true

  alias Jido.Harness.Journal
  alias Jido.Harness.ReplayProbe

  setup do
    base = Path.join(System.tmp_dir!(), "jido-harness-replay-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(base) end)
    %{base: base}
  end

  test "tail reads have bounded decode work and caught-up polls do no file work", %{base: base} do
    journal = build_journal(base, 4_096)

    {{records, journal}, stats} = ReplayProbe.measure(fn -> Journal.replay(journal, 4_095, 1) end)
    assert [%{"sequence" => 4_096}] = records
    assert stats.calls == 1
    assert stats.decoded_records <= 64
    assert stats.segments_opened == 1

    {{[], _journal}, stats} = ReplayProbe.measure(fn -> Journal.replay(journal, 4_096, 100) end)
    assert stats.calls == 1
    assert stats.decoded_records == 0
    assert stats.read_bytes == 0
    assert stats.segments_opened == 0
  end

  test "independent cursors can seek backward and cross segment boundaries", %{base: base} do
    journal = build_journal(base, 500, %{segment_bytes: 4_096})

    for {cursor, limit} <- [{401, 50}, {0, 1}, {62, 100}, {499, 100}, {150, 17}] do
      {records, updated} = Journal.replay(journal, cursor, limit)
      assert Enum.map(records, & &1["sequence"]) == Enum.to_list((cursor + 1)..min(500, cursor + limit))
      refute updated.read_failed?
    end
  end

  test "large records use byte checkpoints to bound skipped data", %{base: base} do
    journal = build_journal(base, 100, %{segment_bytes: 2_000_000}, 32_768)
    {{records, _journal}, stats} = ReplayProbe.measure(fn -> Journal.replay(journal, 98, 1) end)
    assert [%{"sequence" => 99}] = records
    assert stats.decoded_records <= 3
    assert stats.read_bytes < 100_000
  end

  test "reopening builds the index once and preserves append and retention state", %{base: base} do
    before = build_journal(base, 300, %{segment_bytes: 4_096, disk_limit_bytes: 16_384})
    assert {:ok, journal} = Journal.open("replay", %{journal_dir: base, segment_bytes: 4_096, disk_limit_bytes: 16_384})
    assert journal.total_bytes == before.total_bytes
    assert journal.available_from == before.available_from
    assert journal.latest_sequence == 300
    assert {:ok, journal} = Journal.append(journal, %{sequence: 301, payload: "new"})

    {{records, _journal}, stats} = ReplayProbe.measure(fn -> Journal.replay(journal, 299, 10) end)
    assert Enum.map(records, & &1["sequence"]) == [300, 301]
    assert stats.decoded_records <= 65
  end

  test "tail replay skips unavailable segments before the cursor", %{base: base} do
    journal = build_journal(base, 100, %{segment_bytes: 500})
    {_number, oldest} = Enum.min_by(journal.segments, &elem(&1, 0))
    File.rm!(oldest.path)
    {records, updated} = Journal.replay(journal, 99, 1)
    assert [%{"sequence" => 100}] = records
    refute updated.read_failed?
    refute updated.failed?
  end

  test "read errors permit writes and a later read can recover", %{base: base} do
    journal = build_journal(base, 100, %{segment_bytes: 4_096})
    {_number, oldest} = Enum.min_by(journal.segments, &elem(&1, 0))
    original = File.read!(oldest.path)
    File.rm!(oldest.path)

    assert {[], journal} = Journal.replay(journal, 0, 1)
    assert journal.read_failed?
    refute journal.failed?

    assert {:ok, journal} = Journal.append(journal, %{sequence: 101, payload: "after read error"})
    File.write!(oldest.path, original)
    assert {[%{"sequence" => 1}], journal} = Journal.replay(journal, 0, 1)
    assert {[%{"sequence" => 101}], journal} = Journal.replay(journal, 100, 1)
    refute journal.read_failed?
    refute journal.failed?
  end

  test "invalid sequence values do not damage the index or stop later writes", %{base: base} do
    journal = build_journal(base, 2)

    for sequence <- [nil, "3", 0, 1, 2] do
      assert {:error, :invalid_sequence, ^journal} = Journal.append(journal, %{sequence: sequence})
    end

    assert {:ok, journal} = Journal.append(journal, %{"sequence" => 3})
    assert {[%{"sequence" => 3}], _journal} = Journal.replay(journal, 2, 10)
  end

  test "rotates bounded disk segments and reports a cursor replay gap" do
    base = Path.join(System.tmp_dir!(), "jido-harness-journal-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(base) end)

    assert {:ok, journal} =
             Journal.open("rotation", %{
               journal_dir: base,
               segment_bytes: 180,
               disk_limit_bytes: 420
             })

    journal =
      Enum.reduce(1..20, journal, fn sequence, journal ->
        assert {:ok, journal} =
                 Journal.append(journal, %{
                   sequence: sequence,
                   payload: String.duplicate("x", 80)
                 })

        journal
      end)

    assert journal.total_bytes <= journal.disk_limit_bytes
    assert journal.available_from > 1
    {records, _journal} = Journal.replay(journal, 0, 100)
    assert [%{"sequence" => first} | _] = records
    assert first == journal.available_from
    assert map_size(journal.segments) == length(Path.wildcard(Path.join(journal.dir, "*.jsonl")))
    assert Enum.all?(journal.segments, fn {_number, segment} -> segment.first >= journal.available_from end)
  end

  test "returns an error when the secure journal directory cannot be created" do
    file = Path.join(System.tmp_dir!(), "jido-harness-journal-file-#{System.unique_integer([:positive])}")
    File.write!(file, "not a directory")
    on_exit(fn -> File.rm(file) end)

    assert {:error, _reason} = Journal.open("failure", %{journal_dir: file})
  end

  test "a failed journal rejects appends and returns no replay records", %{base: base} do
    journal = %{build_journal(base, 3) | failed?: true}

    assert {:error, :journal_unavailable, ^journal} = Journal.append(journal, %{sequence: 4})
    assert {:error, :journal_unavailable, ^journal} = Journal.append_prepared(journal, %{"sequence" => 4})
    assert {[], ^journal} = Journal.replay(journal, 0, 10)
  end

  test "append_prepared writes prepared records as-is and rejects stale sequences", %{base: base} do
    journal = build_journal(base, 2)

    for record <- [%{"sequence" => 2}, %{"sequence" => "3"}, %{sequence: 3}, %{}] do
      assert {:error, :invalid_sequence, ^journal} = Journal.append_prepared(journal, record)
    end

    assert {:ok, journal} = Journal.append_prepared(journal, %{"sequence" => 3, "data" => %{"k" => "v"}})
    assert journal.latest_sequence == 3
    assert {[%{"sequence" => 3, "data" => %{"k" => "v"}}], _journal} = Journal.replay(journal, 2, 10)
  end

  test "an unencodable prepared record disables the journal and emits an error event", %{base: base} do
    journal = build_journal(base, 1)
    handler = "journal-error-#{System.unique_integer([:positive])}"
    test_pid = self()

    :telemetry.attach(
      handler,
      [:jido, :harness, :journal, :error],
      fn _event, measurements, metadata, _config -> send(test_pid, {:journal_error, measurements, metadata}) end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, %Protocol.UndefinedError{}, failed} =
                 Journal.append_prepared(journal, %{"sequence" => 2, "value" => {:tuple}})

        send(test_pid, {:failed, failed})
      end)

    assert_received {:failed, failed}
    assert failed.failed?
    assert failed.latest_sequence == 1
    assert log =~ "Jido.Harness journal disabled"
    assert_received {:journal_error, %{count: 1}, %{reason: %Protocol.UndefinedError{}}}
    assert {:error, :journal_unavailable, _failed} = Journal.append(failed, %{sequence: 2})
  end

  test "sanitizes structs, lists, invalid binaries, and non-JSON terms before writing", %{base: base} do
    {:ok, journal} = Journal.open("sanitize", %{journal_dir: base})

    record = %{
      sequence: 1,
      uri: URI.parse("https://example.test/path"),
      items: [:atom, 1.5, nil, true, <<0xFF>>],
      pid: self(),
      tuple: {:ok, 1}
    }

    assert {:ok, journal} = Journal.append(journal, record)
    assert {[stored], _journal} = Journal.replay(journal, 0, 1)

    assert stored["uri"]["host"] == "example.test"
    assert stored["uri"]["path"] == "/path"
    assert stored["items"] == ["atom", 1.5, nil, true, %{"encoding" => "base64", "data" => "/w=="}]
    assert stored["pid"] == inspect(self())
    assert stored["tuple"] == "{:ok, 1}"
  end

  test "rotates when a segment reaches max_signals and prunes old segments", %{base: base} do
    {:ok, journal} = Journal.open("signals", %{journal_dir: base, max_signals: 2})

    journal =
      Enum.reduce(1..5, journal, fn sequence, journal ->
        {:ok, journal} = Journal.append(journal, %{sequence: sequence})
        journal
      end)

    # Pruning removes whole segments, so the window shrinks to the newest segment.
    assert journal.retained_signals == 1
    assert journal.available_from == 5
    assert Enum.map(Journal.replay(journal, 0, 10) |> elem(0), & &1["sequence"]) == [5]
    assert Enum.all?(journal.segments, fn {_number, segment} -> segment.count <= 2 end)
  end

  test "a record larger than the disk limit is dropped and leaves an empty available window", %{base: base} do
    {:ok, journal} = Journal.open("tiny", %{journal_dir: base, disk_limit_bytes: 10})
    assert {:ok, journal} = Journal.append(journal, %{sequence: 1, payload: String.duplicate("x", 32)})

    refute journal.failed?
    assert journal.latest_sequence == 1
    assert journal.retained_signals == 0
    assert journal.total_bytes == 0
    assert journal.available_from == 2
    assert [{_number, %{bytes: 0, count: 0}}] = Map.to_list(journal.segments)
    assert {[], _journal} = Journal.replay(journal, 0, 10)
    assert {:ok, journal} = Journal.append(journal, %{sequence: 2})
    assert {[], _journal} = Journal.replay(journal, 0, 10)
  end

  test "a segment that cannot be pruned disables the journal", %{base: base} do
    payload = String.duplicate("x", 40)
    {:ok, probe} = Journal.open("probe", %{journal_dir: base})
    {:ok, probe} = Journal.append(probe, %{sequence: 10, payload: payload})
    line = probe.total_bytes

    {:ok, journal} =
      Journal.open("locked", %{journal_dir: base, segment_bytes: 3 * line, disk_limit_bytes: 4 * line})

    journal =
      Enum.reduce(10..13, journal, fn sequence, journal ->
        {:ok, journal} = Journal.append(journal, %{sequence: sequence, payload: payload})
        journal
      end)

    assert map_size(journal.segments) == 2
    File.chmod!(journal.dir, 0o500)
    on_exit(fn -> File.chmod(journal.dir, 0o700) end)

    assert {:ok, journal} = Journal.append(journal, %{sequence: 14, payload: payload})
    assert journal.failed?
    assert map_size(journal.segments) == 2
    assert {:error, :journal_unavailable, _journal} = Journal.append(journal, %{sequence: 15})
  end

  test "reopening a directory with a malformed segment name returns an error", %{base: base} do
    dir = Path.join(base, "malformed")
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "not-a-number.jsonl"), ~s({"sequence":1}\n))

    assert {:error, %MatchError{}} = Journal.open("malformed", %{journal_dir: base})
  end

  test "reopening skips corrupt, duplicate, and out-of-order lines", %{base: base} do
    dir = Path.join(base, "corrupt")
    File.mkdir_p!(dir)

    File.write!(Path.join(dir, "00000000.jsonl"), """
    {"sequence":1}
    not json
    {"sequence":1}
    {"sequence":"2"}
    {"sequence":3}
    {"sequence":2}
    {"sequence":4
    """)

    assert {:ok, journal} = Journal.open("corrupt", %{journal_dir: base})
    assert journal.latest_sequence == 3
    assert journal.retained_signals == 2
    assert journal.available_from == 1
    assert journal.segment == 1
    assert {records, _journal} = Journal.replay(journal, 0, 10)
    assert Enum.map(records, & &1["sequence"]) == [1, 3]

    assert {:ok, journal} = Journal.append(journal, %{sequence: 4})
    assert {records, _journal} = Journal.replay(journal, 0, 10)
    assert Enum.map(records, & &1["sequence"]) == [1, 3, 4]
  end

  test "remove deletes the journal and reports filesystem errors", %{base: base} do
    journal = build_journal(base, 1)
    assert :ok = Journal.remove(journal)
    refute File.exists?(journal.dir)

    locked = build_journal(Path.join(base, "locked"), 1)
    File.chmod!(locked.dir, 0o500)
    on_exit(fn -> File.chmod(locked.dir, 0o700) end)

    assert {:error, reason} = Journal.remove(locked)
    assert is_atom(reason)
    assert File.exists?(locked.path)
  end

  defp build_journal(base, count, options \\ %{}, payload_bytes \\ 128) do
    {:ok, journal} = Journal.open("replay", Map.put(options, :journal_dir, base))
    payload = String.duplicate("x", payload_bytes)

    Enum.reduce(1..count, journal, fn sequence, journal ->
      {:ok, journal} = Journal.append(journal, %{sequence: sequence, payload: payload})
      journal
    end)
  end
end
