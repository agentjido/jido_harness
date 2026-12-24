defmodule Jido.Harness.FileReplayStoreTest do
  use Jido.Harness.ReplayStore.ContractCase, adapter: Jido.Harness.ReplayStore.File

  alias Jido.Harness.ReplayProbe

  test "reopening an empty retained store preserves its sequence watermark", context do
    options = %{journal_dir: context.base, disk_limit_bytes: 100}
    adapter = Jido.Harness.ReplayStore.File
    {:ok, handle} = adapter.open(context.resource, options)

    assert {:error, :record_too_large, handle} =
             adapter.append(handle, %{"sequence" => 8, "payload" => String.duplicate("x", 200)})

    assert :ok = adapter.close(handle)
    assert {:ok, reopened} = adapter.open(context.resource, options)
    assert {:ok, page, _} = adapter.read(reopened, 0, limits())
    assert page.next_cursor == 8
    assert page.gaps == [%{from: 1, to: 8, reason: :unavailable}]
  end

  test "small byte pages stop decoding after one fitting record and lookahead", context do
    adapter = Jido.Harness.ReplayStore.File
    {:ok, handle} = adapter.open(context.resource, %{journal_dir: context.base})
    handle = append(handle, 1..100)
    bytes = Record.bytes(record(1))

    {{:ok, page, _handle}, stats} =
      ReplayProbe.measure(fn -> adapter.read(handle, 0, limits(100, bytes)) end)

    assert page.records == [record(1)]
    assert page.next_cursor == 1
    assert stats.decoded_records == 2
  end

  test "reopen and append preserve valid records after a truncated tail", context do
    adapter = Jido.Harness.ReplayStore.File
    options = %{journal_dir: context.base}
    {:ok, handle} = adapter.open(context.resource, options)
    handle = append(handle, [1])
    File.write!(handle.journal.path, ~s({"sequence":2,"payload":"partial), [:append])
    assert :ok = adapter.close(handle)
    assert {:ok, handle} = adapter.open(context.resource, options)
    handle = append(handle, [3])
    assert {:ok, page, _} = adapter.read(handle, 0, limits())
    assert page.records == [record(1), record(3)]
    assert page.gaps == [%{from: 2, to: 2, reason: :unavailable}]
  end

  test "duplicate and out of order disk records cannot move the cursor back", context do
    adapter = Jido.Harness.ReplayStore.File
    options = %{journal_dir: context.base}
    {:ok, handle} = adapter.open(context.resource, options)
    handle = append(handle, [1, 3])
    File.write!(handle.journal.path, Jason.encode!(record(2)) <> "\n", [:append])
    assert {:ok, handle} = adapter.open(context.resource, options)
    handle = append(handle, [4])
    assert {:ok, page, _} = adapter.read(handle, 0, limits())
    assert page.records == [record(1), record(3), record(4)]
    assert page.next_cursor == 4
    assert page.gaps == [%{from: 2, to: 2, reason: :unavailable}]
  end

  test "rejects resource IDs that are not a single path component and invalid options", context do
    adapter = Jido.Harness.ReplayStore.File

    for id <- ["../escape", "nested/id", ".", "..", "back\\slash"] do
      assert {:error, :invalid_resource_id} =
               adapter.open(%{context.resource | id: id}, %{journal_dir: context.base})
    end

    for options <- [%{journal_dir: ""}, %{segment_bytes: 0}, %{max_signals: "1"}, %{unknown: 1}] do
      assert {:error, :invalid_file_options} = adapter.open(context.resource, options)
    end

    refute File.exists?(Path.join(context.base, "run"))
  end

  test "an unreadable or invalid stored cursor fails open", context do
    adapter = Jido.Harness.ReplayStore.File
    options = %{journal_dir: context.base}
    {:ok, handle} = adapter.open(context.resource, options)
    cursor = Path.join(handle.journal.dir, ".cursor")

    for data <- [
          "not json",
          ~s({"format_version":1,"latest_sequence":3}),
          ~s({"format_version":2,"latest_sequence":-1})
        ] do
      File.write!(cursor, data)
      assert {:error, :invalid_store_cursor} = adapter.open(context.resource, options)
    end

    File.rm!(cursor)
    File.mkdir!(cursor)
    assert {:error, :eisdir} = adapter.open(context.resource, options)
  end

  @tag :capture_log
  test "journal write failures are reported with the attempted sequence", context do
    adapter = Jido.Harness.ReplayStore.File
    {:ok, handle} = adapter.open(context.resource, %{journal_dir: context.base})
    handle = append(handle, [1])
    File.chmod!(handle.journal.path, 0o400)

    assert {:error, :eacces, failed} = adapter.append(handle, record(2))
    assert failed.latest == 2
    assert failed.journal.failed?
    assert {:error, :journal_unavailable, _failed} = adapter.append(failed, record(3))
  end

  @tag :capture_log
  test "a retention failure after a write is reported as retention_failed", context do
    adapter = Jido.Harness.ReplayStore.File
    line = Record.bytes(record(10)) + 1
    options = %{journal_dir: context.base, segment_bytes: 3 * line, disk_limit_bytes: 4 * line}
    {:ok, handle} = adapter.open(context.resource, options)
    handle = append(handle, 10..13)
    assert map_size(handle.journal.segments) == 2

    File.chmod!(handle.journal.dir, 0o500)
    on_exit(fn -> File.chmod(handle.journal.dir, 0o700) end)

    assert {:error, :retention_failed, failed} = adapter.append(handle, record(14))
    assert failed.latest == 14
    assert failed.journal.failed?
  end

  test "a rejected oversized record reports a cursor write failure", context do
    adapter = Jido.Harness.ReplayStore.File
    {:ok, handle} = adapter.open(context.resource, %{journal_dir: context.base, disk_limit_bytes: 100})
    File.chmod!(handle.journal.dir, 0o500)
    on_exit(fn -> File.chmod(handle.journal.dir, 0o700) end)

    oversized = %{"sequence" => 1, "payload" => String.duplicate("x", 200)}
    assert {:error, :eacces, rejected} = adapter.append(handle, oversized)
    assert rejected.latest == 1
    # The cursor written at open still holds the previous watermark.
    assert File.read!(Path.join(handle.journal.dir, ".cursor")) =~ ~s("latest_sequence":0)
  end

  test "a duplicate append cannot be compared while its segment is unreadable", context do
    adapter = Jido.Harness.ReplayStore.File
    {:ok, handle} = adapter.open(context.resource, %{journal_dir: context.base})
    handle = append(handle, [1, 2])
    File.rm!(handle.journal.path)

    assert {:error, :journal_unavailable, failed} = adapter.append(handle, record(1))
    assert failed.journal.read_failed?
    refute failed.journal.failed?
  end

  test "new/1 and new!/1 reject invalid handle state" do
    adapter = Jido.Harness.ReplayStore.File
    assert %Zoi.Types.Struct{} = adapter.schema()
    assert {:error, [_ | _]} = adapter.new(%{latest: "not an integer"})
    assert_raise ArgumentError, "invalid storage state", fn -> adapter.new!(%{latest: "x"}) end
  end
end

defmodule Jido.Harness.MemoryReplayStoreTest do
  use Jido.Harness.ReplayStore.ContractCase, adapter: Jido.Harness.ReplayStore.Memory
end

defmodule Jido.Harness.ETSReplayStoreTest do
  use Jido.Harness.ReplayStore.ContractCase, adapter: Jido.Harness.ReplayStore.ETS

  alias Jido.Harness.ReplayStore.ETS

  test "owner exit removes the private table" do
    parent = self()

    {pid, ref} =
      spawn_monitor(fn ->
        {:ok, handle} = ETS.open(%{kind: :run, id: "owner", format_version: 2}, %{})
        send(parent, {:table, handle.data})

        receive do
          :stop -> :ok
        end
      end)

    assert_receive {:table, table}
    assert :ets.info(table, :owner) == pid
    send(pid, :stop)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}
    assert :ets.info(table) == :undefined
  end
end
