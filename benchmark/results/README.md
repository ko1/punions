# benchmark/results/

Raw output from the harnesses in `../`. This is where results are kept: in git,
versioned alongside the code that produced them, so a number can always be
traced to the tree it came from.

Every file states its own conditions in its first lines — server, endpoint,
concurrency, core pinning, `MALLOC_ARENA_MAX`, which ruby. Read those before
reading the numbers; rows are comparable within a file and generally *not*
across files, because the campaign changed method partway through (wrk from a
second host early on, h2load locally later).

The campaign's prose — the investigation, what was believed and when it was
withdrawn — lives in `~/ruby/src/trials/punicorn-2026-08/`, which also keeps a
snapshot of the source. These files are the evidence; that directory is the
argument.

## Status flags

Three things here must not be cited as measured fact:

| | |
|---|---|
| `contaminated/` | taken while another job ran a malloc-interposer experiment on the same pinned cores (load 8.2 against the usual 0.2). **Not re-measured** — the clean runs were never produced. Kept because the retraction is part of the result. |
| `MALLOC_ARENA_MAX=2` | set for most of the 2026-08-15 files and earlier. The production run found it *harmful* once the socket read-buffer fix landed (PSS 395 → 2900 MB), so memory columns from before and after that finding are not comparable. |
| `compare.out`, `falcon.out`, `pumany.out` | fragments of a single `compare.rb` run, kept as the raw form of `compare-results.json`. Use the json. |

## What is here

`20260816-rerun/` is the most recent full pass and the one to read first: the
documented procedure run end to end, three repeats, with the spread reported.
It also re-measures what was previously marked provisional, and records the five
harnesses the monorepo move had silently broken.

### The headline comparison

| file | harness | what it says |
|---|---|---|
| `compare-results.json` | `compare.rb` | the two tables in `punicorn/README.md`, re-measured after the rackup-loader fix. Accumulates across runs; a figure from the older wrk method is never merged in |
| `production-20260815/` | `harness.sh`, `final_run.sh` | the full "is Ractorising worth it" evaluation, PSS across the process tree. See below |
| `three-backends.txt` | `pool_exhaustion.rb` | puma stalls at `-t 5` held WebSockets and stops serving HTTP; pumany and punicorn do not |
| `thread-backend-comparison.txt` | `fclient.rb` | the same 12 games on a thread backend via the shim. Fractal, 6 clients: 21.2 fps aggregate on Ractors, 5.8 on threads |
| `20260816-rerun/` | most of the above | the documented procedure, executed. `/` 1.6–1.7× puma; `/alloc` and `/cpu` ties within 3–5%; five broken harnesses found and fixed |

### Where the memory goes

This was the campaign's long pole. The answer arrives across five files, in
order:

| file | harness | what it says |
|---|---|---|
| `heap-census.txt` | `heap_census.rb` | asks each connection's own Ractor for its page count: **82 pages ≈ 5 MB per connection, flat**. RSS ≈ 26 MB + 6.0 MB × connections; Ruby heap is 79% of loaded RSS |
| `heap-occupancy.txt` | `/gcstat` | those 82 pages are 83–89% occupied, so they are in use, not slack. A trivial connection uses 8 pages; it is the work that grows the heap |
| `main-ractor-heap.txt` | SIGUSR2 → `GC.stat` in main | terminating connection Ractors do **not** dump their objspace into main: main goes 78 → 93 pages while RSS goes 25 MB → 1906 MB. So the churn memory is not Ruby's |
| `rss-breakdown.txt` | `/proc/PID/smaps` | and here it is: after 30 s of churn, 1282 MB in `[heap]` (glibc main arena) + 900 MB in secondary arenas, against 94 MB of Ruby GC pages |
| `malloc-tuning.txt` | — | pinning glibc's adaptive thresholds does not recover it (2297 → 1871 MB at best). `malloc_trim(0)` takes 2120 MB → 155 MB, which identifies it as free-list retention |
| `soak-punicorn.txt` | `soak.rb` | 600 s at 64 connections: RSS rises to ~2060 MB and **flattens**. Retention bends and stops; a leak would not |
| `rss-audit.txt` | `rss_audit.rb` | audits the harness itself — full process tree vs the one-level sum `compare.rb` uses. They agree, so no server's workers were being missed |
| `malloc-info-after-churn.xml`, `malloc_spy.c` | — | the `malloc_info(3)` dump and the interposer used to read it |
| `io-read-buffer-shrink.patch` | — | the ruby-side fix (`ext/socket` buffer-less reads) that removed most of it |

### Scheduling and primitives

| file | what it says |
|---|---|
| `mn-scheduling.txt` | **`IO.select` does not ride the M:N scheduler; `IO#wait_readable` does.** 100 parked Ractors: 18 native threads vs 106. This decides whether one-Ractor-per-connection scales at all |
| `shared-state.txt` | what such a server still wants to share, and what it costs. `Ractor::TVar` read 577 ns vs 7846 ns for a zero-timeout select on a pipe; shared-counter throughput saturates near 1.3M ops/s while per-Ractor locals scale linearly |
| `shutdown.txt` | before/after graceful shutdown: abandoned connections and a truncated response, against in-flight answered and the process exiting in 0.53 s |
| `combined-wait.md` | the one primitive this server wanted and Ruby does not have — waiting on I/O and a cancellation at the same time |

### WebSocket frame layer

| file | harness | what it says |
|---|---|---|
| `websocket-masking.txt` | `unmask_bench.rb` | unmasking is 61% of the per-message path in pure Ruby, and it is the only part that needs C |
| `ws-mask-native.txt` | `ws_bench.rb` | with the extension: parse+unmask 6.24 → 1.01 µs, and unmasking drops **below** `JSON.parse` — the frame layer stops being the bottleneck. Carries a correction: an earlier run reported the fallback numbers while believing the extension was loaded |

## `production-20260815/`

The one evaluation that answers the question the whole repo asks. Ruby was
master + timer wheel (ruby/ruby#18339) + the socket read-buffer shrink; memory
is PSS summed over the process tree so Puma's copy-on-write is counted
correctly. Plan and conclusions: `EXPERIMENT_PLAN_production.md` and `README.md`
in the campaign directory.

**Conclusion: for throughput alone, rewriting for Ractors is not worth it.**
Punicorn reaches 1.8× `puma -w8 -t8:8` on hello/json — but pumany, which
requires *no* application rewrite, already reaches 1.3×, so the rewrite buys
+39% over pumany, and the price is 2.2–6.4× memory, p99 collapse from c=128,
and 550–1319 native threads.

The decisive defect is not a performance number: **when `RUBY_MAX_CPU`
CPU-bound requests pile up, the whole server stops responding** (probe timeout,
0 rps, while Puma continued at 19.8 rps). M:N is cooperative with respect to
CPU-bound work, and a Ractor that only computes never releases its native
thread. Raising `MAX_CPU` moves the cliff. Because it is one process, the blast
radius is every connection.

The rewrite is justified by exactly one requirement: **using all cores inside
one process while sharing state between them.**

Note also `MALLOC_ARENA_MAX=2` is *harmful* here (PSS 395 → 2900 MB, −12% rps).
The old "2 GB resident" figure was that setting combined with 64 KB
throwaway socket buffers; with default arenas and the socket fix, c=64 sits
near 400 MB.

`PAGE16.md` records a separate attempt — rebuilding ruby with 16 KB GC pages
(`HEAP_PAGE_ALIGN_LOG=14`) — since 88% of the 500 KB per connection was GC heap
pages.

> This section was rewritten on 2026-08-16 after the first version was found to
> have three defects: punicorn measured in a different time window from the
> others, an invalid shutdown comparison (SIGTERM went to Puma's worker, not
> its master, so it never stopped), and tail collapse blamed on Ruby when it
> was punicorn's own `IO.select` dependency. Every cell was re-measured in a
> single window, alternating four times, with a guard that aborts if another
> process is using CPU.

## Adding to this directory

Write the conditions at the top of the file, in the same shape as the existing
ones: harness, server, endpoint, concurrency, pinning, environment variables,
which ruby. A file whose first lines do not say what was varied cannot be read
six months later, and will be treated as unusable rather than as evidence.

Check the machine before measuring — it is shared, and one round of results in
`contaminated/` was already lost to a neighbouring job. Repeat runs and report
the spread; a single number is not a result.
