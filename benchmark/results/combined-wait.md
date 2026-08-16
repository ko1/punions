# The one primitive this server wanted and Ruby does not have

Waiting on an IO *and* a Ractor-level event at the same time, without leaving the
M:N scheduler.

A keep-alive connection Ractor spends most of its life parked on its own socket
waiting for the peer's next request. To shut down, the server has to reach it
there. Both halves of that wait are already M:N-scheduled -- 100 Ractors parked,
native threads counted from /proc/self/status:

  baseline                                2 native threads
  100 Ractors in IO#wait_readable        18
  100 Ractors in Ractor.receive          18

But nothing waits on both:

  Ractor.select(io)         -> ArgumentError: should be Ractor::Port or Ractor
  Ractor.select(port, io)   -> ArgumentError: should be Ractor::Port or Ractor
  Ractor.select(ractor)     -> [#<Ractor terminated>, :finished]
  IO.select([io])           -> works, but 100 parked Ractors cost 106 native
                               threads: it does not ride the M:N scheduler

So the event sources are integrated with the scheduler individually and cannot be
combined. Ractor.select is the natural place -- it already takes Ractor::Port and
Ractor and would need to take IO.

## What the absence costs

Three implementations were built and measured (results/mn-scheduling.txt):

  select on socket + a shutdown pipe   one native thread per idle connection
  wait_readable + poll the flag        12% of a core at 1024 idle connections
  wait_readable + server shutdown(2)   0.0% of a core, 20 native threads

The third is what Punicorn ships. It works by converting the Ractor-level event
into an IO event the existing wait can see -- the self-pipe trick one level up.
The price is an inverted ownership of the descriptor: the server must keep every
accepted socket open (so it still has something valid to call shutdown(2) on),
the connection Ractor borrows the number and must not close it, and it hands the
number back on a Ractor::Port when it is finished so the server can close it and
know the number is free. None of that would be needed if the connection could
simply wait on its socket and a port together.
