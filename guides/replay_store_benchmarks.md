# Replay store benchmark results

Indexed reads repay indexed appends after only 2–4 reads per 1,000 appends
when owners retain thousands of small records, but need 290–420 reads per
1,000 appends with 4 KiB records. Retained history sets the queue's read cost
and payload size sets the indexed append cost, so the break-even point moves
about 100 times across these workloads. The default file store remains the
default.

This page records one synthetic run on 2026-12-26 and explains how to read it.
The numbers describe this host and are not regression thresholds. No provider
process is used.

## Environment and method

| Item | Value |
| --- | --- |
| Benchmark revision | `427849d` |
| OTP / Elixir | 29 / 1.20.2 |
| Schedulers online | 4 |
| VM word size | 8 bytes |
| Runs per scenario | 1 warm-up, 3 measured; tables show medians |

Reproduce with:

```bash
mix run bench/replay_store.exs
HARNESS_STORE_RECORDS=1000 mix run bench/replay_store.exs
```

The benchmark covers every store current code can select and one historical
control. `ReplayStore.File` is the default for process, run, and session
replay. `ReplayStore.Memory` is the opt-in worker tree and also every
resource's sanitized fallback. `ReplayStore.ETS` is opt-in. The internal queue
buffer is the control: it is the original replay path, still used for the live
Signal buffer, and its reads filter the whole retained queue.

Each owner process appends records with a 4 MiB logical budget, then performs
1,000 one-record tail reads near the end of history and 1,000 caught-up reads
at the latest cursor. The file store uses 128 KiB segments, the same 32
segments per budget as its defaults. A barrier starts each phase in every
owner at once, so the script reports elapsed wall time and summed per-owner
time separately.

## One owner: indexed stores remove the scan

Each owner appends 16,000 records. Times are milliseconds per phase: 16,000
appends or 1,000 reads, as median (minimum–maximum).

| Payload | Store | Retained | Append ms | Tail reads ms | Caught-up reads ms | Heap + ETS bytes | Disk bytes | Cleanup ms |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 256 B | Queue | 13,189 | 5.52 (4.06–6.33) | 841.55 (794.91–1,372.38) | 808.50 | 2,546,336 | 0 | 0 |
| 256 B | Memory | 13,732 | 55.15 (41.32–62.60) | 0.77 (0.55–0.91) | 0.40 | 4,119,544 | 0 | 0 |
| 256 B | ETS | 13,732 | 34.92 (34.58–45.91) | 1.72 (1.70–1.82) | 0.51 | 4,068,608 | 0 | 2.08 |
| 256 B | File | 13,429 | 1,413.68 (1,324.82–1,505.56) | 155.10 (153.74–169.92) | 0.76 | 142,792 | 4,115,315 | 1.98 |
| 4 KiB | Queue | 1,008 | 3.64 (3.37–5.40) | 55.85 (54.16–56.22) | 53.80 | 230,360 | 0 | 0 |
| 4 KiB | Memory | 1,011 | 274.67 (271.72–274.85) | 0.47 (0.47–0.54) | 0.24 | 230,360 | 0 | 0 |
| 4 KiB | ETS | 1,011 | 357.00 (333.37–361.63) | 2.16 (1.91–2.24) | 0.51 | 303,192 | 0 | 0.15 |
| 4 KiB | File | 996 | 2,074.45 (2,060.35–2,172.29) | 270.98 (259.64–279.28) | 1.10 | 109,304 | 4,130,452 | 2.32 |

With one owner, elapsed time matched summed worker time within 0.05 ms. After
cleanup, every store left zero bytes in owned ETS tables and zero bytes on disk,
and worker memory fell to 2,704–2,816 bytes.

## Break-even reads per 1,000 appends

For each single-owner case, the benchmark divides the extra append time per
record by the read time saved per read and multiplies by 1,000, using medians
against the queue. For example, 256-byte Memory adds (55.15 − 5.52) ms / 16,000
= 3.10 µs per append and saves (841.55 − 0.77) ms / 1,000 = 840.78 µs per tail
read, so it pays off above 3.7 reads per 1,000 appends.

| Appended | Payload | Retained (queue / indexed) | Memory tail | Memory caught-up | ETS tail | ETS caught-up | File tail | File caught-up |
| ---: | --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 16,000 | 256 B | 13,189 / 13,732 | 3.7 | 3.8 | 2.2 | 2.3 | 128.2 | 109.0 |
| 16,000 | 4 KiB | 1,008 / 1,011 | 305.9 | 316.3 | 411.3 | 414.4 | invalid: no read saving | 2,455.9 |
| 1,000 | 256 B | 1,000 / 1,000 | 54.0 | 56.1 | 32.0 | 32.9 | invalid: no read saving | 5,331.9 |
| 1,000 | 4 KiB | 1,000 / 1,000 | 319.9 | 335.4 | 290.8 | 302.5 | invalid: no read saving | 2,567.0 |

Retention drives the 256-byte result. With 13,000 retained records each queue
read costs about 0.8 ms; with 1,000 it costs about 0.08 ms, and the break-even
rises from 2–4 to 32–56 reads. At 4 KiB the budget keeps about 1,000 records
either way, and the break-even stays near 290–420 reads.

Payload size drives the indexed append cost. Indexed stores add 2–4 µs per
256-byte append and 17–22 µs per 4 KiB append. Most of that is JSON encoding
for byte accounting: encoding 16,000 records alone took 51–61 ms at 256 B and
490–572 ms at 4 KiB in a separate process, the same order as the whole indexed
append phase. This attribution is an inference from that separate measurement,
not a profile of the append phase.

Comparing Memory or ETS against File gives no break-even: both memory stores
were faster at appends and at reads in every case (`no_append_penalty`).

## When the ratio is invalid

`ReplayStoreBench.BreakEven` returns a reason instead of a number when the
ratio would mislead:

- **More than one owner.** Summed worker time includes time spent waiting for a
  scheduler, so it is not the cost of one append or read.
- **Retained counts differ by more than 5%.** Queue read cost grows with the
  retained count, so a retention difference biases the saving by about the same
  fraction. Queue byte accounting uses external term size (about 4% larger than
  JSON at 256 B), and the file store counts line separators and removes whole
  segments, so all three retain different counts under one budget. Every
  single-owner comparison above stayed within 4.0%.
- **Different records or reads per owner.**
- **No append penalty.** If every candidate append run is faster than every
  baseline run, the candidate wins at any read rate.
- **No read saving.** If every candidate read run is slower, more reads never
  repay the appends. File tail reads open a segment file per read and cost
  0.16–0.27 ms, slower than a queue scan of about 1,000 records.
- **Overlapping run ranges.** The difference is within run-to-run variation.

A valid ratio still ignores memory, durability, and cleanup. It holds only for
the measured host, payload, and retained history.

## Thirty-two owners: report elapsed time, not summed time

Each of 32 owners appends 500 records, under its budget, so nothing is evicted
and each queue read scans at most 500 records. Times are milliseconds as
summed worker time / elapsed wall time.

| Payload | Store | Append ms | Tail reads ms | Caught-up reads ms | Heap + ETS bytes | Disk bytes | Cleanup ms | After cleanup bytes |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 256 B | Queue | 11.65 / 0.91 | 6,892.17 / 245.24 | 6,670.39 / 240.68 | 2,832,128 | 0 | 0 / 0.33 | 86,528 |
| 256 B | Memory | 261.67 / 11.11 | 117.66 / 4.77 | 49.53 / 2.15 | 4,566,016 | 0 | 0 / 0.26 | 86,528 |
| 256 B | ETS | 223.85 / 9.47 | 287.83 / 12.30 | 68.17 / 2.86 | 4,861,952 | 0 | 2.16 / 0.85 | 90,112 |
| 256 B | File | 18,119.26 / 569.70 | 71,124.43 / 2,290.90 | 149.08 / 5.91 | 342,784 | 4,877,824 | 196.60 / 7.31 | 90,112 |
| 4 KiB | Queue | 11.80 / 1.12 | 7,130.27 / 259.20 | 7,358.83 / 243.93 | 2,832,128 | 0 | 0 / 0.29 | 86,528 |
| 4 KiB | Memory | 1,786.45 / 70.11 | 108.50 / 4.63 | 59.31 / 2.28 | 4,566,016 | 0 | 0 / 0.31 | 86,528 |
| 4 KiB | ETS | 1,855.16 / 71.70 | 541.86 / 20.60 | 87.51 / 3.48 | 4,861,952 | 0 | 3.53 / 1.42 | 90,112 |
| 4 KiB | File | 33,712.31 / 1,060.32 | 131,053.23 / 4,280.75 | 277.23 / 12.86 | 788,736 | 66,317,824 | 1,126.51 / 36.29 | 90,112 |

For phases longer than 2 ms elapsed, summed worker time was 23–32 times
elapsed time, because each owner's clock keeps running while it waits for one
of four schedulers. All stores retained all 16,000 records. File tail reads
were the slowest operation under concurrency: 32,000 reads took 2.3 s elapsed
at 256 B and 4.3 s at 4 KiB.

## Memory and cleanup accounting

Repeated payload binaries are shared and live outside process heaps, so heap
and ETS bytes measure record structure, not payload bytes. The retained logical
bytes were within 2% of the 4 MiB budget for every single-owner store. ETS moves
records out of the worker heap into a table; heap plus table was similar to the
worker tree. File keeps the worker heap small and holds the history on disk.
Explicit delete removed ETS tables and file directories; the queue and Memory
release memory when the handle is dropped.

## Load test

`mix test --no-cover --include load test/jido_harness/replay_store_load_test.exs`
passed on this revision. Memory read work stayed at 83,810 and 88,090
reductions, and ETS at 45,882 and 44,905, for 2,000 and 16,000 retained
records. Indexed read work therefore does not grow with history. The load test
does not cover the file store.

## Recommendations

| Store | Use it when | Evidence |
| --- | --- | --- |
| File (default) | Replay must survive owner exit or reopen, or worker memory must stay small | 0.11–0.14 MB heap with 4.1 MB on disk; 88–130 µs per append over 16,000 records; 0.16–0.27 ms per tail read; under 1.1 µs per caught-up read |
| Memory | History is in memory only and readers poll tail history often, especially with thousands of small retained records | Fastest tail reads in every case; pays off above 4–56 reads per 1,000 appends at 256 B and 306–335 at 4 KiB |
| ETS | Records should live outside the worker heap | No consistent time advantage over Memory: ETS appends were faster in some cases and slower in others, and the order reversed between two full invocations; tail reads were 2–5 times slower; total memory was similar |
| Queue | Not selectable as a replay store; it remains the live Signal buffer | Cheapest appends (under 0.4 µs); read cost grows with retained records |

The evidence does not separate Memory from ETS on append time, and it does not
measure garbage collection pauses from large worker heaps, a likely reason to
prefer ETS. File append time also varied widely on small runs
(83–807 ms for 1,000 256-byte appends), so treat its append figures as host
specific.

## Decision

Keep `ReplayStore.File` as the default. It is the only store that keeps history
after the owner exits, and it keeps worker memory small. Choose Memory for
in-memory replay with frequent tail reads. Measure representative records and
retention before choosing ETS. See
[Testing](testing.md#replay-store-measurements) for configuration and limits.
