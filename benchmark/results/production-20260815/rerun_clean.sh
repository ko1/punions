#!/bin/bash
# 全サーバを同一窓・交互・3rep で取り直す(punicorn は IO.select 撤去後)
set -u
O=/home/ko1/ruby/src/trials/punicorn-2026-08/results/production-20260815
H=$O/harness.sh
log() { echo "[$(date +%H:%M:%S)] $*" | tee -a $O/rerun.log; }
log "start; uptime: $(uptime)"
for rep in 1 2 3; do
  for cell in "hello 64" "hello 256" "hello 512" "json 256" "cpu 64" "io 256"; do
    set -- $cell
    for srv in punicorn puma8x8 pumany8; do
      $H $srv mn $1 $2 10 >> $O/clean.jsonl 2>>$O/clean.err
    done
  done
  log "rep$rep done"
done
log "overload c=4096 (各1回)"
for srv in punicorn puma8x8 pumany8; do $H $srv mn hello 4096 15 >> $O/clean.jsonl 2>>$O/clean.err; done
log "arena=2 (punicorn 新版) と ruby 4.0 canary"
$H punicorn mn hello 64 10 2 >> $O/clean.jsonl 2>>$O/clean.err
$H punicorn 40 hello 64 10  >> $O/clean.jsonl 2>>$O/clean.err
log "DONE; uptime: $(uptime)"
