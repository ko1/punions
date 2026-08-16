# benchmark/results/

One directory per run of the harnesses in `../`, named by date. Nothing loose at
this level.

| | |
|---|---|
| `20260816-rerun/` | the documented procedure executed end to end: remote wrk, 64 connections, cores 0-7, three passes with the spread reported. Also the run that found five harnesses broken by the monorepo move |

## What goes in a run directory

A directory here is a claim that these numbers came out of these harnesses, and
that running them again would produce something comparable. So it needs:

- a `README.md` stating conditions before it states results — host and load
  average at the start, which ruby, core pinning, load generator and where it
  ran, connections, duration, repeats, and any environment variable that moves
  memory (`MALLOC_ARENA_MAX` above all);
- the raw output the harnesses printed, not a summary of it;
- the spread across repeats. A single pass is not a result;
- what was *not* run, named. A directory that lists only what succeeded reads
  as complete coverage.

Check the machine before measuring — it is shared, and one round of this
campaign's results was lost to a neighbouring job on the same pinned cores.
Never `pkill -f` a server by name: the pattern matches the shell that runs it.

## Everything before 2026-08-16

The campaign that produced these servers ran for two days before this directory
existed, under a different repo layout, a different ruby, and a good deal of
one-off scripting. Those measurements are real and are cited throughout
`punicorn/README.md` — but they are **not reproducible by running the harnesses
in `../`**, so keeping them here would have implied a guarantee that does not
hold.

They live in the campaign directory instead, with the prose that interprets
them: `~/ruby/src/trials/punicorn-2026-08/results/`, indexed by session in its
`INDEX.md`. That includes the memory investigation, the shutdown and
shared-state measurements, the `IO.select` finding, the production
"is Ractorising worth it" evaluation, the cable and WebSocket work, and the
quarantined `contaminated/` runs.
