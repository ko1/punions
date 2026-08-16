#!/bin/bash
set -u
O=/home/ko1/ruby/src/trials/punicorn-2026-08/results/production-20260815
H=$O/harness.sh
log() { echo "[$(date +%H:%M:%S)] $*" | tee -a $O/run.log; }

log "S2a: p99 崩壊と thread 数の確認 (c=64,128,256,512 hello)"
for c in 64 128 256 512; do
  for srv in punicorn puma8x8; do
    $H $srv mn hello $c 10 >> $O/s2_conc.jsonl 2>>$O/s2.err
  done
done
log "S2b: RUBY_MAX_CPU sweep (punicorn hello c=64)"
for mc in 4 8 16; do
  sed -i "s/ENVV=(RUBY_MAX_CPU=[0-9]*)/ENVV=(RUBY_MAX_CPU=$mc)/" $H
  $H punicorn mn hello 64 10 | sed "s/^{/{\"max_cpu\":$mc,/" >> $O/s2_maxcpu.jsonl 2>>$O/s2.err
done
sed -i "s/ENVV=(RUBY_MAX_CPU=[0-9]*)/ENVV=(RUBY_MAX_CPU=8)/" $H
log "S2c: arena 効果の再確認 (punicorn hello c=64, unset vs 2, 2回ずつ)"
for i in 1 2; do
  $H punicorn mn hello 64 10       >> $O/s2_arena.jsonl 2>>$O/s2.err
  $H punicorn mn hello 64 10 2     >> $O/s2_arena.jsonl 2>>$O/s2.err
done
log "S2 DONE"
