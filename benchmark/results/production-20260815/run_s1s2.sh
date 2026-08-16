#!/bin/bash
set -u
O=/home/ko1/ruby/src/trials/punicorn-2026-08/results/production-20260815
H=$O/harness.sh
log() { echo "[$(date +%H:%M:%S)] $*" | tee -a $O/run.log; }
log "S1/S2 start; uptime: $(uptime)"
for rep in 1 2 3; do
  for wl in hello json io cpu big; do
    for c in 64 256; do
      for srv in punicorn puma8x8 pumany8; do
        $H $srv mn $wl $c 10 >> $O/s1.jsonl 2>>$O/s1.err
      done
    done
  done
  log "rep$rep done"
done
log "S1 core done; puma8x1 diagnostic + arena=2 + falcon"
for rep in 1 2; do
  for wl in hello io; do
    $H puma8x1 mn $wl 64 10 >> $O/s1.jsonl 2>>$O/s1.err
    $H falcon8 mn $wl 64 10 >> $O/s1.jsonl 2>>$O/s1.err
  done
  $H punicorn mn hello 64 10 2 >> $O/s1.jsonl 2>>$O/s1.err
  $H puma8x8  mn hello 64 10 2 >> $O/s1.jsonl 2>>$O/s1.err
done
log "canary: ruby 4.0.2"
$H punicorn 40 hello 64 10 >> $O/s1.jsonl 2>>$O/s1.err
$H punicorn 40 io    64 10 >> $O/s1.jsonl 2>>$O/s1.err
log "ALL S1 DONE; uptime: $(uptime)"
