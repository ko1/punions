# punions

Rack servers built on Puma's parts, to find out what Ruby's concurrency
primitives are actually worth. Two servers, one WebSocket/Action Cable layer
shared between them, and twelve demo games that run unmodified on all three
backends — including stock Puma.

<p align="center">
  <a href="pumany/README.md"><img src="imgs/pumany.png" alt="PuMaNy" width="370"></a>
  <a href="punicorn/README.md"><img src="imgs/punicorn.png" alt="Punicorn" width="370"></a>
</p>

Both logos draw their server's design, which saves a paragraph each. PuMaNy's
many fine thread-lines converge into three bold arrows: that is M:N, many Ruby
threads riding few native ones. Punicorn's satellites each carry their own ®,
one Ractor per connection, each with its own GVL.

```text
Puma                          PuMaNy                        Punicorn

accept ─▶ ThreadPool(N)       accept ─▶ Thread per conn     accept ─▶ Ractor per conn
            │                            │                            │
            ├─ Reactor (nio4r)      blocks on its own          one GVL each
            │                       socket, M:N schedules      │
            └─ app.call             a few native threads   all cores, one process
```

Each server deletes something from the one before it and measures what that
cost. PuMaNy deletes the thread pool and the reactor, betting that the M:N
scheduler makes a Thread cheap enough to spend on *waiting*. Punicorn then
swaps Thread for Ractor, asking whether the same shape scales past one GVL.

The short answer to both: **yes, and it matters less than you would think.**
Once processes are allowed, `puma -w 8` reaches eight cores too, and every
design lands within 2% on CPU-bound work. Where the one-per-connection shape
does win is where the application does nothing and what remains is the server
(Punicorn: 72584 req/s, 32% over the closest Puma), and where connections are
*held* rather than served — which is what the cable layer is for.

## The layout

| | |
|---|---|
| `puma/` | upstream Puma, a submodule at b8341dc9. Not modified. |
| `pumany/` | thread-per-connection server. 595 lines; the rest is Puma's. |
| `punicorn/` | Ractor-per-connection server. 1810 lines. Does not depend on pumany. |
| `cable/` | WebSocket + Action Cable protocol. 857 lines, no server in it. |
| `shim/` | `ractor_shim.rb` (Ractor API → Thread+Queue) and `puma_cable.rb` (the cable layer on stock Puma). 202 lines. |
| `ws-mask/` | the one C extension: RFC 6455 unmasking, 80 lines, `rb_ext_ractor_safe`. |
| `examples/ws/` | twelve games + MiniDB, backend-agnostic. |
| `examples/config.ru` | the plain-HTTP benchmark app the servers are compared on. |
| `benchmark/` | 23 harnesses, and `benchmark/results/` with their recorded output. |
| `deploy/` | two-stage Dockerfile + Caddy, for putting the playground on the internet. |
| `tools/` | per-ABI extension builds. |
| `imgs/` | the two logos. |

Each server has its own README with the design discussion and the full tables:
[`punicorn/README.md`](punicorn/README.md), [`pumany/README.md`](pumany/README.md).

## What the monorepo is for

The examples are written once, against the Ractor API, and run on three
backends. Nothing in `examples/ws/` or `cable/` knows which one it is on — the
shim supplies `Ractor.new`, `Ractor::Port`, `shareable_lambda` and friends
where there are no Ractors.

That makes the three backends directly comparable, and they separate cleanly
on two axes.

**How many connections may exist at once.** Hold N WebSocket connections open,
then ask the server for an ordinary HTTP page (`benchmark/pool_exhaustion.rb`,
puma at its default `-t 5`):

```text
stock puma -t 5        1:OK  3:OK  5:STALL  6:HANDSHAKE-STALL  8:STALL
pumany (thread/conn)   1:OK  3:OK  5:OK     8:OK
punicorn (ractor/conn) 1:OK  3:OK  5:OK     8:OK
```

Puma hands a pool thread a connection and takes it back when the response is
written. A WebSocket never writes a last response, so the thread is held for
the whole session: five connections exhaust the pool, plain HTTP stops being
served, and the sixth handshake never completes. Raising `-t` moves the cliff,
it does not remove it. This is exactly why Action Cable hijacks the socket out
of Rack and runs its own nio4r loop — the other two backends need no such
machinery, because a parked connection costs them a green thread or a Ractor.

**How much CPU those connections can use.** `/fractal`, a Julia set rendered
server-side, 6 concurrent clients:

```text
                 solo    6 concurrent clients        aggregate
Ractor backend    5.4    3.3 4.0 3.3 3.4 3.9 3.3      21.2 fps
Thread backend    5.1    1.0 1.0 0.9 1.0 1.0 0.9       5.8 fps
```

Solo is identical within noise — the shim costs nothing measurable. Under
concurrency the thread backend's aggregate equals its solo rate, because six
clients are splitting one GVL. Ractors give each client its own core.

**The asymmetry worth naming**: porting the Ractor code *down* to threads took
one 140-line file and six minutes, because message-passing discipline is a
strict subset of what threads permit. The reverse direction is the one that
costs — see the constant-freezing work in `punicorn/lib/punicorn.rb`.

## Running it

Needs a ruby with Ractors (this was developed against a custom `mnfixrel`
build) and Puma's C parser built for its ABI.

```sh
git submodule update --init                  # puma/
tools/build_exts.sh /path/to/ruby            # puma_http11 + ws_mask, once per ABI
gem install rack ractor-tvar                 # rack: real Rack::Builder; tvar: optional
```

Then pick a backend — all three serve the same menu at `/`:

```sh
/path/to/ruby punicorn/bin/punicorn --cable -p 9292 examples/ws/demos.ru
PUMANY_CABLE=1 /path/to/ruby pumany/bin/pumany -b tcp://0.0.0.0:9294 examples/ws/demos.ru
PUNIONS_CABLE=1 /path/to/ruby -Ishim/lib -rpunions/puma_cable puma/bin/puma -p 9295 examples/ws/demos.ru
```

`build/` holds the per-ABI `.so` files and is gitignored; `tools/build_exts.sh`
regenerates it. Both extensions are optional at runtime — without `ws_mask` the
frame layer falls back to pure Ruby, six times slower and still correct
(`PUNICORN_NO_NATIVE_WS=1` forces that path so the fallback stays testable).

## The games

Each one exists to demonstrate a different concurrency shape, not to be a good
game. The menu at `/` says which is which.

| | demonstrates |
|---|---|
| 花火 Fireworks | pure broadcast fan-out, per-connection rate limits |
| Pong | dynamic rooms — each match spawns its own Ractor |
| Shooter | fast-tick shared world with entities |
| もぐらたたき Mole | actor ordering as fair arbitration |
| 早押し Reflex | first-claim-wins + persistent records |
| 連打レース Race | round state machine, server-side rate belief |
| Fractal | per-connection CPU parallelism |
| Arena | shared state as an actor, broadcast fan-out |
| Place | shared document, snapshot + diff |
| Life | server-side shared simulation |
| Polls | MiniDB — persistence, atomic incr, setnx + TTL |
| Chat | dynamic streams, history replay |

`examples/ws/mini_db.rb` is a small key-value store that *is* a Ractor: queries
are messages, so no lock is needed and `incr`/`setnx` are atomic by
construction. It is in-process by design and does not span processes — which
is a consequence of the model, not an oversight: punicorn reaches every core
in one process, so an in-process actor is a legitimate shared store where
`puma -w 8` would need Redis.

## Measurements

Recorded output is in [`benchmark/results/`](benchmark/results/), indexed by
what each file answers; [`benchmark/README.md`](benchmark/README.md) says what
is evaluated and how. The campaign's prose — what was believed, and when it was
withdrawn — is in `~/ruby/src/trials/punicorn-2026-08/`.

Two entries are worth reading for the method rather than the numbers:

- the campaign **`README.md`** — the ~20% allocation gap that turned out not to
  be a Ractor cost at all. Punicorn was compiling the application differently from Puma
  (`Puma::Rack::Builder` prepends a line; the real `Rack::Builder` does not),
  so its string literals were chilled and Puma's were not.
- the campaign's **`results/ws-mask-native.txt`** — the C extension takes unmasking from 61%
  of the per-message path to below `JSON.parse`. Includes a correction: an
  earlier run reported the pure-Ruby numbers while believing the extension was
  loaded, because a `%w[]` on `$LOAD_PATH` never interpolated the build
  directory and the `require` silently fell back.

Benchmarks here assume a shared host. Check the load before running anything,
and never `pkill -f` a server by name — the pattern matches your own shell.

## Known gaps

- No `Ractor#kill`, so shutdown works by `shutdown(2)` on each registered
  socket and a monitor port that counts survivors. Described in
  `punicorn/README.md`; it is the part most likely to want a Ruby-side fix.
- Ractor warnings are still experimental and are filtered out of benchmark
  output, not silenced.
- `compare.rb` and `soak.rb` had a path repaired for the monorepo move but
  have not been run since; treat their next run as a smoke test.
- MiniDB is single-process (above).
- The 20k-connection ceiling has not been measured.
