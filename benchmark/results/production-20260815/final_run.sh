#!/bin/bash
set -u
O=/home/ko1/ruby/src/trials/punicorn-2026-08/results/production-20260815
H=$O/harness.sh
log() { echo "[$(date +%H:%M:%S)] $*" | tee -a $O/final.log; }
log "start uptime: $(uptime)"
for rep in 1 2 3 4; do
  for cell in "hello 64" "hello 256" "hello 512" "json 64" "json 256" "cpu 64" "io 256"; do
    set -- $cell
    for srv in punicorn puma8x8 pumany8; do
      $H $srv mn $1 $2 10 >> $O/final.jsonl 2>>$O/final.err
    done
  done
  log "rep$rep done ($(uptime | sed 's/.*average//'))"
done
log "overload c=4096 x2"
for rep in 1 2; do for srv in punicorn puma8x8 pumany8; do $H $srv mn hello 4096 15 >> $O/final.jsonl 2>>$O/final.err; done; done
log "arena=2 x2 と ruby4.0 canary"
for rep in 1 2; do $H punicorn mn hello 64 10 2 >> $O/final.jsonl 2>>$O/final.err; done
$H punicorn 40 hello 64 10 >> $O/final.jsonl 2>>$O/final.err
log "DONE uptime: $(uptime)"
