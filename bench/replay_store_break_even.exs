# Loaded by bench/replay_store.exs and its test. Defines no side effects.
defmodule ReplayStoreBench.BreakEven do
  @moduledoc """
  Reads per 1,000 appends at which a candidate store's read savings repay its
  extra append time against a baseline store.

  Each measurement is a map with `:resources`, `:records`, `:reads`,
  `:retained_signals`, and lists of per-run microseconds in `:append_us` and
  `:read_us`. The result is:

      (extra append µs per record / saved read µs per read) * 1,000

  computed from medians. The ratio is only reported when it is meaningful;
  otherwise an `{:error, reason}` names why:

    * `:not_single_owner` - concurrent owners share schedulers, so summed
      worker time is not the cost of one append or read.
    * `:workload_mismatch` - records or reads per owner differ.
    * `:invalid_measurement` - a count is not positive or a run list is empty.
    * `:retention_mismatch` - retained counts differ by more than the tolerance
      (default 5%). Queue reads scan the retained prefix, so their cost scales
      with the retained count and the saving would be biased by the difference.
    * `:no_append_penalty` - every candidate append run is faster than every
      baseline run. The candidate wins at any read rate; there is no break-even.
    * `:no_read_saving` - every candidate read run is slower than every
      baseline run. More reads never repay the appends.
    * `:unresolved_append` / `:unresolved_read` - the run ranges overlap, so
      the measured difference is within run-to-run variation.
  """

  @tolerance 0.05

  @type measurement :: %{
          resources: pos_integer(),
          records: pos_integer(),
          reads: pos_integer(),
          retained_signals: non_neg_integer(),
          append_us: [number()],
          read_us: [number()]
        }

  @spec reads_per_1000_appends(measurement(), measurement(), number()) :: {:ok, float()} | {:error, atom()}
  def reads_per_1000_appends(baseline, candidate, tolerance \\ @tolerance) do
    with :ok <- valid(baseline),
         :ok <- valid(candidate),
         :ok <- single_owner(baseline, candidate),
         :ok <- same_workload(baseline, candidate),
         :ok <- comparable_retention(baseline, candidate, tolerance),
         :ok <- separated(baseline.append_us, candidate.append_us, :no_append_penalty, :unresolved_append),
         :ok <- separated(candidate.read_us, baseline.read_us, :no_read_saving, :unresolved_read) do
      extra = (median(candidate.append_us) - median(baseline.append_us)) / candidate.records
      saved = (median(baseline.read_us) - median(candidate.read_us)) / candidate.reads
      {:ok, extra / saved * 1_000}
    end
  end

  @spec median([number()]) :: float()
  def median(values) do
    sorted = Enum.sort(values)
    count = length(sorted)
    middle = div(count, 2)

    if rem(count, 2) == 1,
      do: Enum.at(sorted, middle) / 1,
      else: (Enum.at(sorted, middle - 1) + Enum.at(sorted, middle)) / 2
  end

  defp valid(%{resources: owners, records: records, reads: reads, retained_signals: retained} = m)
       when is_integer(owners) and owners > 0 and is_integer(records) and records > 0 and is_integer(reads) and
              reads > 0 and is_integer(retained) and retained >= 0 do
    if runs?(m[:append_us]) and runs?(m[:read_us]), do: :ok, else: {:error, :invalid_measurement}
  end

  defp valid(_measurement), do: {:error, :invalid_measurement}

  defp runs?([_ | _] = runs), do: Enum.all?(runs, &(is_number(&1) and &1 >= 0))
  defp runs?(_runs), do: false

  defp single_owner(%{resources: 1}, %{resources: 1}), do: :ok
  defp single_owner(_baseline, _candidate), do: {:error, :not_single_owner}

  defp same_workload(%{records: records, reads: reads}, %{records: records, reads: reads}), do: :ok
  defp same_workload(_baseline, _candidate), do: {:error, :workload_mismatch}

  defp comparable_retention(%{retained_signals: a}, %{retained_signals: b}, tolerance) do
    larger = max(a, b)
    if larger > 0 and abs(a - b) / larger <= tolerance, do: :ok, else: {:error, :retention_mismatch}
  end

  # `lower` must be entirely below `higher`. If `higher` is entirely below
  # `lower`, the expected direction is reversed; otherwise the ranges overlap.
  defp separated(lower, higher, reversed, overlap) do
    cond do
      Enum.max(lower) < Enum.min(higher) -> :ok
      Enum.max(higher) < Enum.min(lower) -> {:error, reversed}
      true -> {:error, overlap}
    end
  end
end
