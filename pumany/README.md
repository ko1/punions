# PuMaNy

<p align="center"><img src="../imgs/pumany.png" alt="PuMaNy" width="420"></p>

A Rack server with **no worker thread pool and no Reactor**, built to find out how
far Ruby's M:N thread scheduler lets a server's concurrency architecture be
simplified — and whether the simple version is fast enough to be worth having.

```text
Puma                                    PuMaNy

accept ──▶ ThreadPool (N threads)       accept ──▶ Thread.new  (one per connection)
             │                                       │
             ├─ not ready? ──▶ Reactor               ├─ blocks on its own socket
             │                (nio4r, 1 thread)      │
             └─ app.call                             └─ app.call
                                                     │
                                             Ruby M:N scheduler
                                                     │
                                          a few native threads
```

Both the ThreadPool and the Reactor exist for one reason: a Ruby Thread is too
expensive to spend on *waiting*. The M:N scheduler is a bet that it no longer
is. PuMaNy takes that bet, deletes both, and reuses everything else from Puma so
that the two can be measured against each other with nothing else changed.

## What is deleted, what is reused

| Deleted | Reused from Puma, unmodified |
|---|---|
| `Puma::ThreadPool` (529 lines) | `Puma::HttpParser` (the Ragel C extension) |
| `Puma::Reactor` (131 lines) + the nio4r dependency | `Puma::Client` — parser state machine, chunked decoding, PROXY protocol, `Expect: 100-continue`, body buffering |
| the Reactor hand-off and pool re-enqueue in `process_client` | `Puma::ClientEnv` — Rack env generation |
| the keep-alive fairness check (`@thread_pool.waiting > 0`) | `Puma::Response` — header assembly, `fast_write_*`, hijack, chunked responses |
| pool growth / trim / reap | `Puma::Binder`, `Const`, `IOBuffer`, `MiniSSL`, `LogWriter`, `Events` |
| accept-loop backpressure and the cluster accept delay | `Puma::Configuration` / DSL / CLI / `Launcher` / `Cluster` — signals, cluster mode, phased restart, control app |

The whole of PuMaNy is `lib/pumany/server.rb` (a `Puma::Server` subclass) and
`lib/pumany/null_pool.rb` (a `Puma::ThreadPool`-compatible object that pools
nothing) — 298 lines of code, 508 with comments.

`Puma::Runner#start_server` is the single seam where both `Puma::Single` and
`Puma::Cluster` build their server, so swapping the class there is enough to run
the entire Puma CLI on top of PuMaNy.

## Requires ruby/ruby#18328

Under M:N, `IO#wait_readable(timeout)` did **not** ride the scheduler: only
timeout-less fd waits did (`thread.c`, `thread_io_wait`). Every idle keep-alive
connection therefore pinned a native thread — the exact thing PuMaNy exists to
avoid, and `Puma::Client#finish` uses precisely that call.

[ruby/ruby#18328](https://github.com/ruby/ruby/pull/18328) ("let timed fd waits
ride the M:N scheduler") fixes it. Measured with 200 threads parked on sockets:

| operation | ruby 4.0.2 | with #18328 |
|---|---|---|
| `wait_readable` (no timeout) | 4 native threads | 4 |
| `wait_readable(30)` | **203** | **4** |
| `readpartial` / `read` / `gets` | 3 | 3 |

So: run PuMaNy on a ruby with that patch, with `RUBY_MN_THREADS=1`. It works
without it, but every parked connection costs a native thread and the numbers
mean nothing.

## Setup

The Puma checkout in `puma/` is used directly rather than through RubyGems, so
its C extension has to be built for whichever ruby is under test:

```sh
tools/build_puma_ext.sh                     # default ruby
tools/build_puma_ext.sh /path/to/mn/ruby    # the ruby with #18328
```

Then:

```sh
RUBY_MN_THREADS=1 ruby bin/pumany -p 9292 examples/config.ru
```

`bin/pumany` is Puma's CLI, so `-p`, `-t`, `-w`, `-C config.rb`, `pumactl` and
the config DSL all work as usual. `-t` is accepted and ignored: there is no pool
to size.

`examples/config.ru` serves the benchmark endpoints (`/`, `/sleep`, `/cpu`,
`/bytes`, `/stream`, `/echo`, `/stats`).

## Tests

```sh
ruby test/http_smoke.rb 9292                                    # against a running server
ruby test/shutdown_test.rb ruby bin/pumany examples/config.ru
```

`http_smoke.rb` speaks HTTP/1.1 over raw sockets — keep-alive reuse, pipelining,
chunked request and response bodies, slow body sends, HEAD, HTTP/1.0, malformed
requests, 100 concurrent connections, and idle connections that must still
answer after sitting silent. It passes identically against stock Puma, which is
the point: it is a conformance baseline, not a PuMaNy test.

`shutdown_test.rb` checks that SIGTERM releases parked keep-alive connections
promptly *and* still drains an in-flight request. Getting this wrong hangs the
server for `persistent_timeout` (65s) on every restart and never shows up in a
throughput benchmark.

## Benchmarks

Load should come from **another machine**, so the load generator never competes
with the server for CPU:

```sh
# one run
ruby bench/bench.rb --server pumany --mn 1 --taskset 0-7 \
     --load-host 192.168.2.78 --self-ip 192.168.2.76 --conns 64 --idle-conns 5000

# the whole grid: {pumany, puma, falcon} x {ruby 4.0, master} x {M:N on, off}
ruby bench/matrix.rb --remote --grid single      # one process each
ruby bench/matrix.rb --remote --grid workers     # eight processes each
ruby bench/matrix.rb --render tmp/matrix-*.jsonl # re-print, no re-run
```

Remote mode needs passwordless ssh to the load host and `wrk` at `/tmp/wrk`
there; it reports percentiles. Without `--load-host` the harness falls back to
`h2load` on this machine, which is fine for a smoke check but compresses the
numbers and gives no percentiles. `bench.rb --help` describes every flag.

Note that MRI has one GVL per process, so a single-process server uses about one
core for Ruby code no matter which architecture it uses. The `single` grid is
therefore a comparison of *architectures*; the `workers` grid is the
production-shaped one.

### Active vs idle connections

Two kinds of connection, and the distinction is the whole experiment:

- **active** (`--conns`) — h2load holds these open and pushes requests through
  them back to back. This is the load.
- **idle** (`--idle-conns`) — opened, one request completed, then left open and
  **silent** for the entire run. They generate no load at all. They exist to
  measure what it costs the server merely to *hold* a connection.

Measured at 10 000 idle connections, one costs **9.2 KB in Puma** (a client in
the Reactor's selector), **31 KB in PuMaNy** (a Ruby Thread parked in
`wait_readable`) and **35.9 KB in falcon** (a fibre). Real servers facing
browsers hold thousands of these, which is exactly why Puma has a Reactor.
Sweeping `--idle-conns` from 0 to 10000 is the headline measurement — see
`bench/memory.rb`.

### What the endpoints isolate

Both servers run the same `examples/config.ru`, so any difference is the
server's. Each path strips the problem down to one variable:

| `--path` | isolates |
|---|---|
| `/` | the server itself — app time is ~0, so what is left is parsing, env building, response writing and the concurrency machinery |
| `/sleep?s=0.1` | requests that are nearly all I/O wait. Puma caps them at `max_threads`; PuMaNy does not. The case M:N should win |
| `/cpu?n=10000` | CPU-bound work, serialised by the GVL. More threads cannot help and may hurt. The case M:N should lose |
| `/bytes?n=N` | the response write path across sizes (Puma changes strategy at 256KB) |
| `/stream?n=N` | chunked transfer-encoding |
| `/echo` (POST) | request body buffering — StringIO under 112KB, Tempfile above |

### Reading the report

```
pumany: 64 active + 5000 idle connections, /, RUBY_MN_THREADS="1", 10.0s

  throughput      12670.3 req/s   50681 ok, 0 failed
  latency         mean 2.52ms     min 272us, max 42.59ms, sd 596us
  server CPU      106.0 %         100% = one core saturated
  server memory   116.4 MB        resident set size
  ruby threads    203             Thread.list inside the server
  native threads  205             OS threads -- M:N should keep this small
  ctxt switches   101533 vol      kernel-visible switches
  peak connections 232
```

- **native threads** is the number to watch. Under M:N with the patched ruby it
  should stay near `RUBY_MAX_CPU` however many Ruby Threads exist. If it tracks
  the connection count instead, something has fallen back to a blocking path.
- **context switches**: *voluntary* means a thread blocked itself (I/O, a lock);
  *involuntary* means the kernel preempted it. M:N's point is that switching
  between Ruby Threads becomes a userland operation and stops appearing here at
  all, so a drop is evidence it is working.
- **server CPU** is a percentage of one core, so 1600% is the ceiling on this
  16-core box. The GVL usually pins single-mode MRI near 100%.

Caveats:

- RSS is summed over the process tree, which double counts pages shared
  copy-on-write between a supervisor and its workers. It also includes glibc
  retention, which on this ruby is tens of MB and unrelated to the server (see
  `~/ruby/src/trials/mnbench-2026-08`).
- Context switch counters are per-thread, summed over `/proc/<pid>/task`, so
  threads created or destroyed inside the measured window are counted
  imprecisely. With a fixed set of keep-alive connections the thread set is
  stable and the delta is meaningful.
- `h2load` (local mode) reports no percentiles; `wrk` (remote mode) does.

## Two implementation details that are not optional

**Pipelining.** `Puma::Client#try_to_finish` reads the socket *before* it looks
at its own buffer. A pipelined request that is already buffered must therefore be
parsed with `#process_back_to_back_requests`; going straight to `#finish` blocks
on a peer that has nothing left to send, until the timeout. Puma's version of
this branch is a correctness requirement, not an optimization.

**Idle connections at shutdown.** The Reactor was also the registry of parked
connections, which is how `Reactor#shutdown` could release them. `NullPool` keeps
that registry, and `ReactorStub#shutdown` — invoked at exactly the same point in
Puma's shutdown sequence — closes the idle sockets, which is what unblocks the
threads sitting in `wait_readable`.

## Known gaps

- **No admission control by default.** Connection count *is* concurrency. Set
  `PUMANY_MAX_CONCURRENT=n` to put a semaphore around `app.call` plus the
  response write — the same span that occupies a Puma pool thread — and measure
  whether the ceiling is needed at all (for a DB connection pool, for memory, or
  against GVL thrash). That question is one of the things this repo exists to
  answer. Note that turning it on also reinstates Puma's slow-client exposure:
  a permit is held while the response is written.
- `min_threads` / `max_threads` are ignored.
- `out_of_band` hooks are not run; they are defined as "all pool threads idle",
  which has no meaning here.
- `max_io_threads` and `env["puma.mark_as_io_bound"]` are accepted and ignored —
  every connection already has its own thread and no ceiling to escape.
- `Server#requests_count` is incremented without a lock, as in Puma, so it can
  lose updates. With far more threads here, it loses more of them.
- Memory is the confirmed weak spot: at 10 000 idle connections PuMaNy holds
  328 MB against Puma's 115 MB — 31 KB per connection versus 9.2 KB. The Reactor
  is 3.4x more efficient at exactly the job it exists for.
- Tail latency under CPU saturation is the other one: unbounded concurrency puts
  p99 at ~1 s where a bounded pool holds it near 110 ms. `PUMANY_MAX_CONCURRENT`
  exists for this.
