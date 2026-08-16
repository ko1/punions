# Punicorn

<p align="center"><img src="../imgs/punicorn.png" alt="Punicorn" width="420"></p>

A Rack server that gives **every connection its own Ractor**.

```text
PuMaNy                                  Punicorn

accept ──▶ Thread.new per connection    accept ──▶ Ractor.new per connection
             │                                       │
        one shared GVL                        one GVL each
             │                                       │
     ~1 core of Ruby per process          all cores, in one process
```

PuMaNy answered whether Ruby's M:N scheduler lets a server drop its thread pool.
It does — but a process still serves about one core's worth of Ruby, because
every thread shares one GVL. Across five workloads, PuMaNy, Puma and falcon all
converged on ~1100 req/s of CPU-bound work for exactly that reason.

A Ractor has its own GVL. Punicorn asks whether the same one-per-connection
shape then scales across cores. It does — one process reaches eight cores with
no worker forks. **But that is not an advantage, because forking reaches them
too**, and the honest comparison is against a forked Puma, not a single-process
one.

Eight pinned cores, 64 connections, `MALLOC_ARENA_MAX=2`:

| CPU-bound | req/s | peak RSS | KB retained/req |
|---|---|---|---|
| Punicorn | 4466 | 1512 MB | 34.7 |
| falcon c=8 | 4465 | 283 MB | 6.5 |
| puma -w 8 -t 8:8 | 4418 | 719 MB | 16.6 |
| puma -w 8 -t 1:1 (unicorn-shaped) | 4402 | 725 MB | 16.8 |
| puma -w 16 -t 1:1 | 4384 | 1343 MB | 31.3 |

**Every design lands within 2% of every other.** Once processes are allowed, the
GVL is not the constraint, and one-Ractor-per-connection buys nothing here.

| Minimal app (`/`) | req/s | p50 | peak RSS |
|---|---|---|---|
| **Punicorn** | **72584** | **880 µs** | 2369 MB |
| falcon c=8 | 62251 | 1.03 ms | 283 MB |
| puma -w 8 -t 1:1 | 55016 | 1.16 ms | 766 MB |
| puma -w 8 -t 8:8 | 50395 | 1.27 ms | 741 MB |

**This is where Punicorn actually wins**: 17% over falcon, 32% over the closest
Puma, and the best p50. With the application doing nothing, what is left is the
server, and a Ractor per connection is the fastest arrangement of it measured
here.

> **On the numbers above and below.** The CPU-bound table was taken with wrk
> driven from a second host; this table and the allocation table were
> re-measured locally with h2load (`benchmark/compare.rb`). Rows within a table
> are comparable; rows across the two methods are not, and none has been
> carried over from the other.
>
> The CPU-bound table predates the rackup-loader fix described below and was
> long marked provisional for that reason. **It is no longer provisional**: the
> whole matrix was re-measured on 2026-08-16 with remote wrk, three passes, and
> `/cpu` came out a tie within 3% (punicorn 4456/4315/4204 against puma w8t8
> 4338/4220/4130) — the same conclusion the provisional table reached. See
> `benchmark/results/20260816-rerun/`. That run also drops `MALLOC_ARENA_MAX=2`,
> which the production evaluation found harmful once the socket read-buffer fix
> was in, so its memory column is not comparable to the one above.

### And on allocation it ties

`bin/punicorn` must load `config.ru` with the real `Rack::Builder`, falling back
to Puma's vendored one only when the rack gem is missing — which is what Puma
itself does (`puma/lib/puma/configuration.rb:465`). The two evaluate the rackup
file differently:

| builder | how it evaluates config.ru |
|---|---|
| `Rack::Builder` | `eval(builder_script, binding, path)` — unmodified |
| `Puma::Rack::Builder` | `eval "Puma::Rack::Builder.new {\n" + builder_script + …` |

The vendored one prepends a line, which pushes `# frozen_string_literal: true`
off line 1 — where it stops being a magic comment. The application then runs with
*chilled* string literals: every literal evaluation allocates a fresh String and
takes a slow path checking an instance variable (`string.c:2035`).
`/alloc?n=2000` evaluates `%w[a b c]` six thousand times per request, so getting
this wrong costs 28% of its throughput. The example app answers `/lit` with
whether its own literals are frozen.

`/cpu` deliberately allocates nothing — 20 000 integer multiplies, three objects
per hundred requests. That makes it a clean test of the GVL and a poor model of
real Ruby work, which is mostly building objects. `/alloc` does the same order of
CPU time by constructing 14 000 objects instead:

| Allocation-heavy (`/alloc?n=2000`) | req/s | p50 | peak RSS |
|---|---|---|---|
| **Punicorn** | **6306** | 10.14 ms | 415 MB |
| puma -w 8 -t 1:1 | 5837 | 10.95 ms | 236 MB |
| puma -w 8 -t 8:8 | 5697 | 11.23 ms | 234 MB |
| falcon c=8 | 5445 | 11.74 ms | 287 MB |

**8% ahead of the closest Puma**, and 16% ahead of falcon. Punicorn leads when
the application does nothing and leads when it allocates. It does not lose on
speed anywhere measured. It loses on memory everywhere, and by a widening margin
— see *Memory is the real cost* below.

7.4% of that came from deleting per-connection work rather than from the Ractors:
`Processor.new` was allocated **per request** to stand in for the pool thread
Puma passes, and each connection built its own `Puma::LogWriter`. Both are
stateless or process-wide, so both are now shared — a frozen constant and a
logger Ractor respectively. Everything else a connection Ractor builds
(`Puma::Client`, the socket) Puma builds per connection too.

Isolating from concurrency — one connection, a warmed heap, 600 sequential
requests, so a single heap doing a known amount of work:

| | req/s | GC runs | GC time | heap pages |
|---|---|---|---|---|
| **punicorn** | **1424** | 75 | 42 ms | 84 |
| puma -w 1 -t 1 | 1321 | 75 | 56 ms | 137 |

A connection Ractor collects exactly as often as a Puma worker for the same work,
and each collection is cheaper because its heap is a third the size.

Two GC knobs, measured and not worth using: a 400 000-object ballast raises the
live set and lowers the collection count but costs more than it saves, and
`RUBY_GC_HEAP_FREE_SLOTS_MIN_RATIO=0.9` buys a few percent. A Ractor's objspace
ignores `RUBY_GC_HEAP_INIT_SLOTS` entirely — its page count does not move.

### Was the parallel GC not supposed to win?

A Ractor collects its own heap, so garbage collection parallelises instead of
stopping the world — which should be an advantage on allocation-heavy work. It
is, but **not against the comparison above**: eight Puma processes already have
eight independent heaps collecting in parallel. Ractors' independent heaps are
an advantage over *threads sharing one*, and against that the data does show it:

```
/alloc, 64 connections
punicorn (64 Ractors, 64 heaps)                  6306 rps
pumany, one process (64 threads, one heap)       1471 rps
```

That 4.3x also contains the GVL, and the two cannot be separated here — every
Ruby thread arrangement that shares a heap also shares a GVL.

## What this cost, and who can pay it

A Ractor may not see another Ractor's mutable objects. That single rule decides
everything about this server, and it lands hardest on the Rack application:
**the app has to be deeply immutable**, built with `Ractor.shareable_lambda` or
frozen throughout.

A lambda over frozen data qualifies. **Rails does not**, and no arrangement on
the server's side changes that. Punicorn is an experiment about the concurrency
model; it is not a server you can point at an existing application.

Everything else that would normally be shared has to be rebuilt per connection
instead — which is why `Punicorn::Connection` carries the state that Puma keeps
once on its `Server`.

## What made it buildable: Puma is already Ractor-clean

This was expected to be the blocker and turned out not to be. Verified on
ruby 4.1.0dev:

| | result |
|---|---|
| `Puma::HttpParser` (C extension) in a Ractor | **works** — puma declares `rb_ext_ractor_safe(true)` at `puma_http11.c:469` |
| `Puma::Client` (parsing, chunked bodies, Tempfile) in a Ractor | **works** |
| `Puma::Response` mixed into a per-Ractor host | **works** |
| Handing an accepted socket over as an fd Integer | **works** |
| Several Ractors accepting on one listening fd | **works** |
| `require` inside a Ractor | **works** |
| Non-shareable constants in the whole of Puma | **seven**, four of which freeze |

The three that will not freeze are two log queues and a `LogWriter` holding
STDOUT. Nothing on the connection path reads them — each connection builds its
own `LogWriter`, which Ruby's per-Ractor stdio supports. Two more are
`private_constant` and so invisible to `Module#constants`; they are named
explicitly in `lib/punicorn.rb`.

Ractors are always M:N scheduled, so **none of this needs `RUBY_MN_THREADS`**.
4000 Ractors cost 0.3 s to create and ran on 18 native threads.

## Measured costs

| | Ractor | Thread (PuMaNy) |
|---|---|---|
| creation | 76 µs | 59 µs |
| memory each, idle | ~96 KB | ~31 KB |
| 4000 of them | 0.3 s, 411 MB, 18 native threads | — |

Creation is the accept loop's bottleneck: 76 µs per connection caps new
connections at roughly 13k/s. It does not matter for keep-alive traffic and does
for connection churn.

### Memory is the real cost

Punicorn is last on memory in every table above, and the reason is two separate
things that a single peak-RSS number hides. **An earlier version of this section
gave `RSS ≈ 26 MB + 6.0 MB × connections` as a law; it is a fit to one workload
at one request count and does not survive a second workload.**

**One: a Ractor's heap.** One Ractor per connection is one Ruby heap per
connection. Asking every connection for its own Ractor's page count
(`bench/heap_census.rb`, 64 KB pages) shows this is not a fixed floor — it is
whatever that connection's work needs:

| what the connection did | its heap |
|---|---|
| one trivial request | 8 pages, 0.5 MB |
| 500 × `/` | 18 pages, 1.1 MB |
| 300 × `/alloc?n=200` | 79 pages, 4.9 MB |
| 300 × `/alloc?n=2000` | 80 pages, 5.0 MB |

Two things follow. The heap saturates: ten times the allocation per request
(`n=200` vs `n=2000`) produces the same heap, because its size is set by GC
pacing rather than by the live set. And it is **not fragmentation** — after the
allocation work 89% of available slots hold live objects, and a Ractor that has
done nothing holds half a megabyte.

**Two: everything that is not the Ruby heap.** Which of the two dominates depends
entirely on the workload, and for the cheap one it is not close:

| 64 connections | Ractor heaps | rest of RSS | heaps as share |
|---|---|---|---|
| `/alloc?n=2000`, 60 req each | 328 MB | 86 MB | 79% |
| `/`, 400 req each | 56 MB | 1064 MB | **5%** |

That second term tracks cumulative requests, not connections. It is what makes
Punicorn expensive on trivial work, and it is why the old per-connection formula
was wrong.

**It does not grow without bound.** Under sustained load (`bench/soak.rb`, 64
connections, 73k req/s on `/`) resident memory rises steeply for about 45 seconds
and then stops:

```
t(s)     0     15     30     45     60     75     90    105    120  …
RSS   1861   2011   2063   2072   2060   2060   2061   2061   2060  MB
```

Over the full ten minutes and 40 million requests: min 1861 MB, max 2072 MB,
**first half +92 MB, second half −18 MB**. Flat and then slightly declining, with
the Ractor count steady at 67 throughout — dead connection Ractors are reclaimed,
they do not accumulate. The plateau is the steady state of creating and
discarding ~67 Ractors a second: high, but a ceiling rather than a leak.

`puma -w 8` holds 234 MB whatever the connection count, because eight processes
is eight heaps no matter how many sockets they multiplex. Punicorn is above that
in every configuration measured: 1.8x on `/alloc` at 64 connections, and ~9x on
`/` under churn.

`bench/rss_audit.rb` walks each server's full process tree and prints every
member, because a cross-server memory claim is easy to get wrong by counting the
wrong processes. Puma is a master plus 8 workers at ~26 MB each; falcon a
supervisor plus 8 at ~31 MB; Punicorn one process. None has grandchildren, so the
totals above are complete.

**Under connection churn the plateau is glibc holding freed memory.**
`malloc_info(3)`, read from the main Ractor via SIGUSR2 after 30 s of load:
2012 MB obtained from the OS, **1991 MB of it in free lists**, about 21 MB
actually in use. `malloc_trim(0)` through the same handler takes RSS from 2120 MB
to 155 MB, with the server still serving. Pinning glibc's adaptive mmap and trim
thresholds does not recover it, so this is not the dynamic mmap threshold.

Why neither arena trims itself when both are ~99% free is unresolved, and
settling it needs instrumentation inside Ruby — what Ractor creation and teardown
allocates and frees, and what is stranded above the free space. Handed off in
`~/ruby/src/trials/punicorn-2026-08/ractor-churn-memory.md`, which also carries
two provisional leads (the plateau scaling with concurrent connections rather
than churn rate, and jemalloc halving but not removing it) that were measured
while the machine was busy and need re-running before they are relied on.

`MALLOC_ARENA_MAX=2` is set throughout.

## Running it

Needs a ruby with Ractors and the puma C extension built for its ABI. The
extension comes from the sibling checkout:

```sh
../tools/build_puma_ext.sh /path/to/ruby     # once per ruby ABI
gem install ractor-tvar                             # optional, see below
/path/to/ruby bin/punicorn -p 9292 examples/config.ru
```

`ractor-tvar` is optional. With it the per-request shutdown check is a shared
read (~0.6 µs); without it the same answer comes from a zero-timeout (so
non-blocking, so still M:N-safe) select on a pipe, at ~7.8 µs. Nothing else
changes.

`examples/config.ru` mirrors pumany's benchmark app so the two are comparable,
with the one difference that it is built as a shareable lambda:

| endpoint | what it isolates |
|---|---|
| `/` | the server itself: app time is ~0, so what is left is parsing, env building, response writing |
| `/cpu?n=20000` | pure interpreter throughput — 20 000 integer multiplies, ~0.75 ms, **three objects per hundred requests** |
| `/alloc?n=2000` | the same order of CPU time spent building 14 000 objects instead, so it goes through the GC |
| `/sleep?s=0.1` | a request that is nearly all I/O wait |
| `/bytes?n=N` | the response write path |
| `/stream` / `/echo` | chunked responses; request bodies including the Tempfile path |
| `/stats`, `/gcstat` | Ractor and native thread counts; the calling Ractor's own GC statistics |

`/cpu` and `/alloc` are a pair and neither is sufficient alone. `/cpu` isolates
the GVL perfectly and models real Ruby work badly, since applications spend
their CPU building objects; `/alloc` is the one that reaches the garbage
collector, which is where a heap-per-Ractor differs from a shared one.
`/alloc?n=2000&ballast=1` additionally gives the Ractor a large live set.

## Tests

```sh
ruby test/http_smoke.rb 9292     # needs a server already listening on 9292
ruby test/shutdown_test.rb       # starts and stops its own
```

The same 16-check HTTP/1.1 conformance suite that PuMaNy, Puma and falcon pass:
keep-alive reuse, pipelining, chunked request and response bodies, slow body
sends, bodies over `MAX_BODY` (Tempfile), HEAD, HTTP/1.0, malformed requests,
100 concurrent connections, idle connections held open. **All 16 pass.**

That the Tempfile and chunked paths work is worth noting: they are the parts of
Puma's request handling most likely to have hidden shared state, and they do not.

`shutdown_test.rb` covers the three things SIGTERM has to get right, all passing:
a request in flight is answered rather than truncated (before this the client got
**zero bytes**), an idle keep-alive connection is released in ~0.5 s instead of
waiting out `persistent_timeout`, and the process exits once its connections are
done. A fourth check guards the invariant the shutdown work nearly cost: 200
parked connections must not consume native threads.

## How it is put together

- `lib/punicorn.rb` — loads Puma eagerly and freezes the constants a connection
  touches. The eager load is for the freeze pass, not because a connection could
  not require: `require` and `autoload` both work in a non-main Ractor
  (`Ractor._require` delegates to main). But the pass can only freeze what exists
  when it runs, so a file loaded later would bring in constants nobody froze
- `lib/punicorn/server.rb` — binds, accepts, and hands each connection to a
  Ractor as a bare fd
- `lib/punicorn/connection.rb` — everything that runs inside the Ractor: a
  `Puma::Client` to parse, `Puma::Response` to write, and the keep-alive loop

- `lib/punicorn/logger.rb` — one Ractor owns the log streams; connections send
  it formatted strings

The connection loop is PuMaNy's, including the pipelining branch that is a
correctness requirement rather than an optimisation (`Client#try_to_finish`
reads the socket before its own buffer, so a buffered request must be parsed
from there or the server blocks until timeout).

### Shutdown, and why it looks different from Puma's

Puma stops with three things: a self-pipe that `syswrite`s one byte so the
accept loop's `IO.select` wakes (async-signal-safe, so it works from a trap), the
shared `@status = :stop` that every thread reads through `shutting_down?`, and
`ThreadPool#shutdown`, which joins the worker threads with a timeout.

The flag is the interesting one. `@status` is an ordinary instance variable on
the one `Puma::Server` object, and every pool thread reads it because every pool
thread is literally running that object's methods — `ThreadPool.new { |p, c|
process_client(p, c) }` closes over `self`, and `Server` includes `Response`, so
`handle_request` is a Server method. Punicorn has no such object: each connection
Ractor builds its own `Connection`, and a mutable object cannot be shared anyway.

**`Ractor::TVar` is exactly that missing piece** — a mutable value several
Ractors may read — and it is cheaper than the alternative: ~0.6 µs per read
against ~7.8 µs for a zero-timeout `IO.select` on a pipe, on a path that runs
once per request. Punicorn uses it when the `ractor-tvar` gem is present and
falls back to the pipe when it is not.

Waking a parked connection is the other half, and both obvious answers are wrong.

A keep-alive connection spends most of its life in one place: `wait_readable` on
its own socket, waiting for the peer's next request. What that wait costs decides
whether the whole design works, and **`IO.select` does not ride the M:N
scheduler**. With 100 Ractors each parked on one descriptor, `IO#wait_readable`
uses 18 native threads and `IO.select` uses 106 — one per parked Ractor. In the
server: 256 idle connections took 274 native threads.

Waking periodically to re-read the flag keeps M:N but is not free either. Each
re-arm is an O(n) insert into the timer's waiter list, so at 1024 idle
connections a 0.5 s poll costs 12% of a core doing nothing:

| poll interval | CPU at 1024 idle connections |
|---|---|
| 0.5 s | 12.0% of a core |
| 2 s | 3.7% |
| 5 s | 1.0% |
| none | 0.1% |

So the connection does not watch for shutdown at all. **The server calls
`shutdown(2)` on the socket**, which makes it readable; the wait returns like any
other wakeup, and a parked connection costs nothing until then — 1024 idle
connections measure 0.000 CPU-seconds and 20 native threads.

That inverts who owns the descriptor. The server keeps every accepted socket and
does the closing; the connection Ractor borrows the number, half-closes when it
is done, and hands the number back on a `Ractor::Port`. The order matters: until
the server closes it, that descriptor number cannot be recycled, so the server
can never `shutdown` a number that now belongs to a different connection.

## Cable: WebSocket / Action Cable support

`--cable` teaches the server the Action Cable wire protocol
(`actioncable-v1-json`), with the one-Ractor-per-connection model extended to
the connection's whole lifetime:

```
TCP connection = connection Ractor = WebSocket connection = Cable connection
```

An HTTP request to the cable path (default `/cable`) that asks for a WebSocket
upgrade is taken over by the same Ractor that accepted the socket -- no new
Ractor, no hijack, no shared event loop, no worker pool. Handlers are plain
Ruby, not Rails:

```ruby
class ChatChannel < Punicorn::Cable::Channel
  def subscribed = stream_from("chat:#{params['room']}")
  def speak(data) = broadcast("chat:#{params['room']}", { 'body' => data['body'] })
end
```

```sh
bin/punicorn --cable examples/ws/cable.ru     # demo chat at /, endpoint at /cable
ruby test/websocket_test.rb                # RFC 6455 frame layer, no server
ruby test/cable_test.rb                    # wire protocol end to end
```

Design points, each carrying a lesson from earlier in this README:

- **Two threads per cable connection.** The connection waits on its socket
  (client frames) and its `Ractor::Port` (broadcasts) at once; Ruby has no
  single wait covering both, so a push thread runs `port.receive` -- legal from
  any thread of the owning Ractor -- while the main thread runs the socket.
  Both write frames under one lock, and the server never fragments, so a locked
  write is an atomic frame. (`IO#monitor_readable(port)`, if it existed, would
  fold this back to one thread.)
- **The broker is the logger pattern with a registry.** One Ractor owns
  stream -> subscriber-port routing; a broadcast is serialized once, frozen,
  and the same String fans out by reference. Channel objects never leave their
  connection Ractor. A send to a dead connection's closed port drops that
  registration -- the broker heals itself.
- **The heartbeat is the read timeout.** The Action Cable client expects an
  application-level ping every few seconds; the wait for client data simply
  never lasts longer than the interval. No timers, no extra threads.
- **Channel classes are frozen into a table at boot**, like Puma's constants
  were: `Channel.inherited` registers, `Server#start_cable` freezes, and the
  table doubles as the action allow-list (public methods below `Channel`), so
  lifecycle and Object methods are never client-invokable.
- **Handler exceptions are reported and survived**, through the logger Ractor
  -- the connection and its other subscriptions continue, as Action Cable does.

The test suite includes the claim this exists to prove: a connection grinding a
CPU-bound action does not delay an echo on another connection (measured at
0.00 s while 30M iterations ran), and 100 concurrent cable connections each get
their own answers. The 20k-connection benchmark is pending a ruby build with the
timer-wheel and Ractor-footprint fixes.

## Known gaps

- **Shutdown cannot escalate selectively.** SIGTERM is handled gracefully —
  in-flight requests are answered, idle keep-alive connections are released, and
  the process leaves (`test/shutdown_test.rb`) — but a connection that outlasts
  `shutdown_timeout` cannot be singled out. Puma's `ThreadPool#shutdown` goes
  `join(timeout)` → `raise ForceShutdown` → grace period → `Thread#kill`, and can
  force one stuck thread while the rest keep serving. Ractors expose no `raise`
  or `kill`, so Punicorn has only the join step.

  What that costs is less than it sounds: the VM kills every Ractor and waits for
  them at process exit, so `ensure` blocks still run. Measured with a 120-second
  handler and `shutdown_timeout` 15 — `ensure` ran at t=15.009 s and the process
  exited at t=15.240 s — and the same holds for a handler spinning on the CPU
  rather than sleeping. So cleanup is not lost; what is missing is the ability to
  end one connection without ending the server.
- **TCP only**, no SSL, no UNIX sockets.
- **No cluster mode** — and it may not need one, which is the interesting part:
  Ractors give parallelism inside a single process.
- **The accept loop is one Ractor.** Several Ractors accepting on the same
  listening fd was verified to work and would remove that bottleneck; not
  implemented.
- `Puma::Configuration::DEFAULTS` cannot be frozen either. Nothing on the
  connection path reads it, but a configuration-aware version would have to.
- **No wait that covers an IO and a Ractor event at once.** Both are M:N-scheduled
  on their own — 100 Ractors parked in `IO#wait_readable` and 100 parked in
  `Ractor.receive` both cost 18 native threads — but nothing waits on both.
  `Ractor.select` takes `Ractor::Port` and `Ractor` and rejects IO
  (`ArgumentError: should be Ractor::Port or Ractor`); `IO.select` takes IOs and
  is not M:N. This is the whole reason shutdown is delivered by calling
  `shutdown(2)` on the connection's socket, and the reason the server has to keep
  owning every accepted descriptor to do it.

- **Ractor-unsafe C extensions.** Fiddle raises `Ractor::UnsafeError` when called
  from a connection Ractor, so anything an app wants from a C extension has to be
  marked Ractor-safe by that extension. Puma's parser declares
  `rb_ext_ractor_safe(true)`, which is what made this server possible; most gems
  do not. (`require` itself is fine — it works in a non-main Ractor.) `/trim` in
  the example app is defeated by exactly this.

## What has not been measured

Two scenarios at 64 connections, single runs. The rest of the previous
campaign's grid — idle connections, I/O-bound concurrency, the concurrency
ceiling, long-running sessions — has not been run here. The harness is next door
in `../benchmark/` and `~/ruby/src/trials/pumany-2026-08/`.

Three questions worth asking first:

1. **Does anything survive at higher concurrency?** Punicorn's lead on the
   minimal app was measured at 64 connections. At 256 it had already fallen back
   to parity with a forked Puma.
2. **Where is the connection ceiling?** PuMaNy collapsed at 8192 connections
   because `timer_thread_register_waiting` is O(n) in waiting threads. Ractors
   use the same path.
3. **Does the I/O-bound case have anything left to win?** PuMaNy already reached
   the theoretical ceiling there, so a per-Ractor GVL has nothing to add.
