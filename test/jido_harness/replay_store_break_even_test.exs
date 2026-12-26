Code.require_file("../../bench/replay_store_break_even.exs", __DIR__)

defmodule Jido.Harness.ReplayStoreBreakEvenTest do
  use ExUnit.Case, async: true
  alias ReplayStoreBench.BreakEven

  @queue %{
    resources: 1,
    records: 100,
    reads: 1_000,
    retained_signals: 1_000,
    append_us: [110, 100, 105],
    read_us: [5_100, 5_000, 5_050]
  }
  @indexed %{@queue | retained_signals: 980, append_us: [300, 310, 305], read_us: [60, 50, 55]}

  test "divides extra append time per record by read time saved per read" do
    # Medians: (305 - 105) / 100 = 2.0 µs extra per append; (5,050 - 55) / 1,000 = 4.995 µs saved per read.
    assert {:ok, value} = BreakEven.reads_per_1000_appends(@queue, @indexed)
    assert_in_delta value, 2.0 / 4.995 * 1_000, 1.0e-9
  end

  test "rejects measurements where the ratio has no meaning" do
    cases = [
      {:not_single_owner, @queue, %{@indexed | resources: 32}},
      {:workload_mismatch, @queue, %{@indexed | records: 200}},
      {:workload_mismatch, @queue, %{@indexed | reads: 500}},
      {:invalid_measurement, @queue, %{@indexed | append_us: []}},
      {:invalid_measurement, %{@queue | records: 0}, @indexed},
      {:retention_mismatch, @queue, %{@indexed | retained_signals: 940}},
      {:retention_mismatch, %{@queue | retained_signals: 0}, %{@indexed | retained_signals: 0}},
      {:no_append_penalty, @queue, %{@indexed | append_us: [90, 95, 99]}},
      {:unresolved_append, @queue, %{@indexed | append_us: [108, 200, 300]}},
      {:no_read_saving, @queue, %{@indexed | read_us: [5_200, 5_300, 5_101]}},
      {:unresolved_read, @queue, %{@indexed | read_us: [50, 5_000, 60]}}
    ]

    for {reason, baseline, candidate} <- cases do
      assert BreakEven.reads_per_1000_appends(baseline, candidate) == {:error, reason}
    end
  end

  test "uses the median of odd and even run counts" do
    assert BreakEven.median([9, 1, 5]) == 5.0
    assert BreakEven.median([4, 1, 3, 2]) == 2.5
  end
end
