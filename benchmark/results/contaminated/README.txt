Quarantined: taken while another session was running a malloc-interposer
experiment (LD_PRELOAD=malloc_spy.so) against the same source tree on the same
pinned cores. Load average reached 8.2 during this window; it was 0.2-0.3 when
the campaign's other measurements were taken.

The throughput columns are the obvious casualty -- glibc ranged 39k-57k req/s
across levels that should have been comparable. The memory columns are less
sensitive to CPU contention but were taken in the same window and are not
trusted either.

NOT re-measured. An earlier version of this file said the clean runs were in
../allocator-swap.txt and ../plateau-vs-concurrency.txt; no such files were
ever produced, and the sentence was wrong when it was written. The
re-measurement on a quiet machine is still outstanding.

Kept here because the retraction is part of the result. Nothing in this
directory may be cited as a measured fact.
