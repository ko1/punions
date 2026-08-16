# benchmark/

Twenty-three harnesses. They exist because the servers in this repo make claims
that are only interesting if measured, and most of them turned out to be wrong
the first time.

Raw output goes to [`results/`](results/) — in git, versioned alongside the
harness that produced it, never to `/tmp` and never left in a scrollback. The
campaign's prose, the investigation and what was withdrawn when, lives in
`~/ruby/src/trials/punicorn-2026-08/`. These files are the evidence; that
directory is the argument. Nothing here writes its own conclusions: a harness
prints numbers, a human decides what they mean and records that separately.

## What is being evaluated

Four questions, in the order the experiment asked them.

**1. Does a thread per connection work?** — the PuMaNy bet. Puma's thread pool
and reactor both exist because a Ruby Thread is too expensive to spend on
*waiting*; the M:N scheduler is a claim that it no longer is. So: what does an
idle connection cost, and how many can there be?

**2. Does a Ractor per connection buy anything?** — the Punicorn question. A
Ractor has its own GVL, so one process should reach every core. It does. The
harder half is whether that is worth anything once `puma -w 8` is allowed to
fork, and what the per-Ractor heap costs in memory.

**3. Where does the memory go?** — the question that consumed most of the
campaign. Resident memory rises with *cumulative* requests, not concurrent
connections, and settles at a plateau far above what is live. That shape is a
leak and is also an allocator that has not reached steady state, and only time
separates them.

**4. What does holding a connection cost?** — streaming and WebSockets, where a
connection is occupied for its whole life rather than for milliseconds. This is
the axis where the three backends actually differ.

## How it is evaluated

**Remote load, when it matters.** A load generator on the same box competes with
the server for the cores being measured, which compresses every number. The
preferred mode drives `wrk` over ssh from a second host (`--load-host`), with
the server pinned by `--taskset`; local mode uses `h2load` and is a quick check
only. Numbers from the two modes are never put in the same table.

**Both sides of every run.** A throughput figure alone cannot distinguish "fast"
from "the client was the bottleneck". Every run reports the client side
(req/s, p50/p99) *and* the server process tree — native threads, RSS, context
switches, CPU — sampled by `sampler.rb`. A tree, not a process, because falcon
always supervises workers and puma forks them.

**One variable at a time, named in the label.** `matrix.rb` sweeps server ×
ruby × `RUBY_MN_THREADS` because those three interact; nothing else is varied
inside a table. Where a row cannot be made comparable it goes in its own table
with the method stated, not into a footnote.

**The endpoint is chosen to isolate one thing.** `examples/config.ru` is the app
under test, and each path exists to remove a variable:

| path | isolates |
|---|---|
| `/` | the server itself — app time ≈ 0, so what remains is parsing, env, response write |
| `/cpu?n=` | interpreter throughput: 20 000 integer multiplies, ~3 objects per 100 requests |
| `/alloc?n=` | the same CPU time spent building 14 000 objects, so it reaches the GC |
| `/sleep?s=` | a request that is nearly all I/O wait |
| `/bytes?n=` | the response write path |
| `/stream`, `/echo` | chunked responses; request bodies including the Tempfile path |
| `/stats`, `/gcstat` | Ractor and native-thread counts; the calling Ractor's own GC stats |

`/cpu` and `/alloc` are a pair and neither is sufficient alone: `/cpu` isolates
the GVL perfectly and models real Ruby badly, since applications spend their CPU
building objects. `/alloc` is the one that reaches the collector, which is where
a heap-per-Ractor differs from a shared one.

**Ask the server, don't infer from the profile.** Where a statistic can be read
directly out of the process, it is. `/gcstat` returns the calling Ractor's own
`GC.stat`; `heap_census.rb` asks each connection for its Ractor's page count and
compares the sum against RSS; `plateau.rb` reads `malloc_info(3)`. Every one of
these replaced an earlier inference from a profile that had been wrong.

## The harnesses

**Load drivers**

| | question |
|---|---|
| `bench.rb` | the single run everything else is built from: boot a server, optionally park idle connections beside the load, drive it, report both sides |
| `matrix.rb` | sweep server × ruby × scheduler over several scenarios, one table per scenario. `--render` re-prints a past run from its jsonl without re-running |
| `compare.rb` | the two headline tables in `punicorn/README.md`, re-measured after the rackup-loader fix. Accumulates into `compare-results.json`; a figure from the older wrk method is never merged in |

**Concurrency and memory**

| | question |
|---|---|
| `memory.rb` | what does one idle keep-alive connection cost? The question the whole PuMaNy experiment turns on |
| `memory_curve.rb` | memory against concurrency — what a small box actually asks, as opposed to per-connection cost |
| `concurrency_ceiling.rb` | where does each server stop keeping up? Service time is deliberately 2 s so CPU is not the binding constraint |
| `heap_census.rb` | is Punicorn's RSS the N independent heaps, or allocator retention? Sums per-Ractor pages and compares against RSS |
| `plateau.rb` | what sets the height of the memory plateau — does it scale with churn (allocator) or not (fixed process cost)? |
| `soak.rb` | over hours: a leak keeps a straight line, retention bends and flattens |
| `rss_audit.rb` | audits `compare.rb`'s own RSS column, which walks only one level of children and so undercounts grandchildren |

**Where the time goes**

| | question |
|---|---|
| `gc_cost.rb` | does per-request cost grow with live threads, and is the GC where it goes? |
| `gcseq.rb` | N sequential `/alloc` on one connection, then that connection's own GC stats — one heap, known work |
| `rampup.rb` | 900 sequential requests in buckets of 100: is the `/alloc` gap a cold Ractor heap warming up, or flat? |
| `seqload.rb` | sustained load on exactly one connection, so a profile describes one heap doing one request at a time |

**Held connections**

| | question |
|---|---|
| `sse_bench.rb` | how many streaming responses can a server hold, and does it still serve ordinary requests while holding them? |
| `pool_exhaustion.rb` | the same for WebSockets, across all three backends. The one that shows Puma's pool cliff |

**WebSocket frame layer**

| | question |
|---|---|
| `unmask_bench.rb` | is 33 MB/s the language or my implementation? Four pure-Ruby strategies, same input, verified same output |
| `ws_bench.rb` | where does time go when a message arrives — is the frame layer worth a C extension? |
| `ws_share.rb` | the shareable-frame variant of the same path |

**Helpers, not standalone** — `sampler.rb` (process-tree resource sampling,
shared by `bench.rb` and `memory.rb`), `idle_holder.rb` and `sse_holder.rb`
(hold N connections open on the *load* host so they are real network
connections), `fclient.rb` (one fractal client: subscribe, render N frames,
report timings).

## Before you run anything

The box is shared. Check the load and what else is running first — a
neighbouring job on the same cores has already invalidated one round of results
in this campaign (kept, not deleted, in the campaign directory's
`results/contaminated/`).

Never `pkill -f` a server by name: the pattern matches the shell that runs it,
which is you.

Three known limits in what is recorded here, carried forward so they are not
mistaken for measured facts (`results/README.md` repeats them next to the
files):

- memory columns from before and after the socket read-buffer fix are not
  comparable: `MALLOC_ARENA_MAX=2` was set for the earlier ones, and the
  production run later found that setting harmful;
- the plateau and jemalloc results were taken while another job shared the
  cores and are quarantined in the campaign directory, not corrected;
- that quarantine README used to claim clean re-runs existed. They do not. The
  re-measurement is still outstanding.

## Reading a result

A surprising number is a reason to doubt the harness before the subject. The
check is to run the same procedure on a configuration where the effect cannot
occur in principle, and confirm nothing appears. Two of this campaign's
findings dissolved that way — the "22% Ractor allocation penalty" was Punicorn
compiling the application differently from Puma, and a 6x WebSocket ratio was a
`%w[]` that never interpolated the build directory, so the extension was never
loaded at all.

Single runs are not results. Repeat, and report the spread.
