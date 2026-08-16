# 2026-08-16 — the documented procedure, run end to end

Everything in `benchmark/README.md` executed as written, on the monorepo, to
find out whether the documented procedure still works and whether the campaign's
conclusions reproduce. Both questions have answers, and they are different
answers.

## Conditions

| | |
|---|---|
| host | 16 cores, load average 0.07 before starting; nothing else running |
| server ruby | `/home/ko1/ruby/install/mnfixrel/bin/ruby` (4.1.0dev), `RUBY_MN_THREADS=1` |
| server cores | `taskset -c 0-7` |
| load | remote — `wrk` on 192.168.2.78 over the LAN, driving 192.168.2.76. The documented preferred mode |
| load shape | 64 connections, 8 s measured after a warmup, per cell |
| repeats | 3 full passes of the load matrix, reported below with all three values |
| app | `examples/config.ru` |
| extensions | `puma_http11` and `ws_mask` both built for this ABI |

`MALLOC_ARENA_MAX` was **not** set. The 2026-08-15 production run found it
actively harmful (PSS 395 → 2900 MB) once the socket read-buffer fix was in, so
the earlier results that set it are not comparable to these.

## What the procedure exposed

Running it end to end was worth doing on its own account: **five of the
harnesses were broken by the monorepo move and had been silently wrong or
silently partial.**

1. `PUMANY = File.expand_path('../pumany', ROOT)` in `compare.rb`,
   `rss_audit.rb` and `soak.rb` pointed at `/home/ko1/app/pumany`, deleted
   earlier that day. `rss_audit.rb` therefore *ran and reported* — but only its
   punicorn row; the puma and falcon rows failed to spawn and produced no
   output and no error. A harness that silently drops two of its three subjects
   is worse than one that crashes.
2. `bin/pumany` and `bin/punicorn` were still repo-root paths in nine files.
3. `bench.rb` did not support `--server punicorn` at all — the flagship harness
   could not run the flagship server. Added, and it refuses `--workers` rather
   than ignoring it, since punicorn is single-process by design.
4. `ws_share.rb` printed `word32 0.14us` for a row that calls
   `Frame.unmask`, which dispatches to the C extension when it is loaded. The
   label named the Ruby fallback while the number measured C. Fixed to print
   the strategy that actually ran.

All are fixed in this commit. The numbers below are from after the fixes.

## Load matrix — 3 repeats

Three passes, ~7 minutes apart. Values are pass 1 / 2 / 3.

### `/` — the server itself, app time ≈ 0

| | req/s | p50 | p99 | CPU% | peak RSS | NT |
|---|---|---|---|---|---|---|
| punicorn | 91019 / 86239 / 82638 | 675 / 697 / 735 µs | 1.58 / 1.72 / 1.50 ms | ~676 | ~344 MB | 14–18 |
| pumany w=8 | 70377 / 66936 / 64922 | 825 / 880 / 930 µs | ~3.5 ms | ~720 | ~246 MB | 34 |
| puma w8 t8:8 | 54085 / 52296 / 51590 | 0.93 / 0.98 / 1.02 ms | ~11 ms | ~573 | ~281 MB | 35–37 |

**punicorn is 1.6–1.7× puma and 1.27–1.29× pumany**, with the best p50 and p99.
The ordering is stable across all three passes.

### `/alloc?n=2000` — the same CPU time spent building 14 000 objects

| | req/s | p50 | p99 | peak RSS |
|---|---|---|---|---|
| punicorn | 5899 / 5671 / 5542 | ~10.4 ms | ~18.4 ms | ~390 MB |
| pumany w=8 | 5825 / 5652 / 5423 | ~11.3 ms | ~17.7 ms | ~227 MB |
| puma w8 t8:8 | 5622 / 5501 / 5369 | ~11.5 ms | ~20.4 ms | ~242 MB |

**A tie — spread 3–5%, smaller than the drift between passes.** This is the
result the campaign's central correction predicted: the "22% allocation
penalty" was never a Ractor cost, it was punicorn compiling the application
through `Puma::Rack::Builder` and getting chilled string literals where Puma got
frozen ones. With that fixed, allocation-heavy work does not distinguish the
three designs.

### `/cpu?n=20000` — interpreter throughput, almost no allocation

| | req/s | p50 | p99 |
|---|---|---|---|
| punicorn | 4456 / 4315 / 4204 | ~14.1 ms | ~21.7 ms |
| pumany w=8 | 4383 / 4248 / 4112 | ~15.0 ms | ~18.1 ms |
| puma w8 t8:8 | 4338 / 4220 / 4130 | ~15.0 ms | ~25.0 ms |

**Also a tie, within 3%.** This re-measures the table marked *provisional* in
`punicorn/README.md` — it predated the rackup-loader fix and had never been
re-run. It can now be read as measured: once processes are allowed, the GVL is
not the constraint, and a Ractor per connection buys nothing on CPU-bound work.

### Drift

Every configuration loses 3–9% from pass 1 to pass 3, together and in the same
proportion, so the ordering is unaffected. Not diagnosed; the likely candidate
is thermal. Single-pass numbers from this matrix should not be quoted without
the spread.

### Single-process, for contrast

Run before the matrix, `--workers 1`:

| | req/s | CPU% |
|---|---|---|
| punicorn | 91909 | 675 |
| pumany | 18298 | 107 |
| puma t8:8 | 15678 | 90 |

pumany and puma sit at one saturated core, which is what one GVL costs and why
the single-process comparison flatters punicorn by 5–6×. The forked matrix
above is the honest one.

## Memory

`heap_census.rb`, 64 connections × 60 requests:

```
Ractor heaps: 5242 pages total (min 81, median 82, max 82) = 328 MB
process RSS:  27 MB at idle, 383 MB under load (+356 MB)
=> Ruby heap pages account for 86% of the loaded RSS; 55 MB is everything else
```

82 pages ≈ 5 MB per connection, flat across connections — the same figure the
campaign measured, and still the structural cost of one heap per Ractor. What
has changed is what surrounds it: 86% of loaded RSS is now Ruby heap, against
79% before, because the allocator retention that used to dominate is gone
(socket read-buffer fix, default arenas).

`rss_audit.rb` for all three servers — the audit of the harness itself, now that
puma and falcon actually run:

| | processes | tree HWM | one-level (what `compare.rb` sums) |
|---|---|---|---|
| punicorn | 1 (12 threads) | 394 MB | 394 MB |
| puma -w 8 -t 1:1 | 9 (~25.5 MB each) | 229 MB | 229 MB |
| falcon c=8 | 9 (~31 MB each) | 290 MB | 290 MB |

Tree and one-level agree for all three, so `compare.rb`'s peak-RSS column is not
undercounting anyone's workers. Punicorn costs 1.7× puma and 1.4× falcon in
memory for the throughput advantage above.

## Held connections

`pool_exhaustion.rb`, three consecutive runs, byte-identical each time:

```
stock puma -t 5        1:OK  3:OK  5:STALL  6:HANDSHAKE-STALL  7:HANDSHAKE-STALL  8:HANDSHAKE-STALL  8:STALL
pumany (thread/conn)   1:OK  3:OK  5:OK  8:OK
punicorn (ractor/conn) 1:OK  3:OK  5:OK  8:OK
```

Deterministic, not statistical: the fifth held WebSocket takes Puma's last pool
thread, and from there the server answers nothing at all — not the sixth
handshake, not an ordinary HTTP page.

## Frame layer

`unmask_bench.rb` — four pure-Ruby strategies, verified to agree, at 16 KB:

```
m_bytes     9 MB/s      m_setbyte  16 MB/s
m_bignum   29 MB/s      m_word32   43 MB/s   <- the shipped fallback
```

`ws_bench.rb`, 143-byte Cable message:

| | extension | fallback |
|---|---|---|
| frame parse+unmask | 1.09 µs | 6.15 µs |
| JSON.parse (+nested) | 1.25 µs | 1.30 µs |
| server frame encode | 0.44 µs | 0.39 µs |
| unmask @ 16 KB | 13462 MB/s | 41 MB/s |

`ws_share.rb`, full per-message path: **3.24 µs with the extension, 9.08 µs
without** (2.8×).

Reproduces the finding that matters more than the ratio: with the extension
loaded, unmasking (1.09 µs) no longer dominates — `JSON.parse` of the message
body (1.25 µs) is the larger half. Further work on the frame layer would be
optimizing the smaller half.

## Files

| | |
|---|---|
| `load-matrix.txt` | the 3 × 3 × 3 load matrix, raw |
| `heap-census.txt` | per-Ractor page census vs RSS |
| `rss-audit.txt` | full process trees for punicorn, puma, falcon |
| `pool-exhaustion.txt` | three runs of the WebSocket pool test |
| `frame-layer.txt` | `unmask_bench`, `ws_bench` (both paths), `ws_share` (both paths) |

## Not run

`matrix.rb`, `compare.rb`, `memory.rb`, `memory_curve.rb`, `concurrency_ceiling.rb`,
`plateau.rb`, `soak.rb`, `gc_cost.rb`, `gcseq.rb`, `rampup.rb`, `seqload.rb`,
`sse_bench.rb`. They are hours of wall-clock between them, and the questions
they answer were not the ones this pass was checking. `compare.rb` and `soak.rb`
have had their `PUMANY` path repaired but have **not** been re-run since, so
they are untested at the time of writing — treat their first run as a smoke
test.

The re-measurement of `results/contaminated/` is still outstanding.
