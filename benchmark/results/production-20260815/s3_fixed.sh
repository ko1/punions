#!/bin/bash
set -u
O=/home/ko1/ruby/src/trials/punicorn-2026-08/results/production-20260815
ROOT=/home/ko1/ruby/src/trials/punicorn-2026-08/src/punicorn
PUMANY=/home/ko1/app/pumany
RB=/home/ko1/ruby/install/mnfixrel/bin/ruby
ABI=$($RB -rrbconfig -e 'print RUBY_ENGINE + "-" + RbConfig::CONFIG["ruby_version"]')
RL="$PUMANY/build/$ABI:$PUMANY/puma/lib"
SSH="ssh -o BatchMode=yes -o ConnectTimeout=5 -i /home/ko1/.ssh/cc_bench 192.168.2.78"
ME=192.168.2.76
log() { echo "[$(date +%H:%M:%S)] $*" | tee -a $O/s3_fixed.log; }

for srv in punicorn puma8x8; do
  PORT=$((46000 + RANDOM % 500))
  case $srv in
    punicorn) (cd $ROOT && env RUBYLIB=$RL RUBY_MAX_CPU=8 setsid taskset -c 0-7 $RB bin/punicorn -q -p $PORT examples/config.ru >/tmp/claude-1000/s3f-$PORT.log 2>&1 &) ;;
    puma8x8)  (cd $PUMANY && env RUBYLIB=$RL setsid taskset -c 0-7 $RB puma/bin/puma -q -w 8 -t 8:8 -e production -b tcp://0.0.0.0:$PORT $ROOT/examples/config.ru >/tmp/claude-1000/s3f-$PORT.log 2>&1 &) ;;
  esac
  for j in $(seq 1 400); do (exec 3<>/dev/tcp/127.0.0.1/$PORT) 2>/dev/null && { exec 3>&-; break; }; sleep 0.05; done
  ANY=$(ss -tlnp 2>/dev/null | awk -v p=":$PORT" '$4 ~ p {match($0,/pid=([0-9]+)/,m); print m[1]; exit}')
  PGID=$(ps -o pgid= -p $ANY | tr -d ' ')
  MASTER=$PGID     # setsid したのでセッションリーダ = master
  NPROC=$(ps -o pid= -g $PGID | wc -l)
  log "$srv: master=$MASTER procs=$NPROC"

  rm -f /tmp/claude-1000/ens-$srv
  curl -s -m 30 "http://127.0.0.1:$PORT/ensure?s=4&file=/tmp/claude-1000/ens-$srv" >/tmp/claude-1000/ensresp-$srv.txt 2>&1 &
  CURL=$!
  $SSH "/tmp/wrk -t4 -c64 -d6s --timeout 10s http://$ME:$PORT/" >/tmp/claude-1000/s3f-wrk-$srv.txt 2>&1 &
  WRK=$!
  sleep 2
  T0=$(date +%s%N); kill -TERM $MASTER
  for j in $(seq 1 300); do [ "$(ps -o pid= -g $PGID 2>/dev/null | wc -l)" = 0 ] && break; sleep 0.1; done
  T1=$(date +%s%N)
  REMAIN=$(ps -o pid= -g $PGID 2>/dev/null | wc -l)
  wait $CURL 2>/dev/null; wait $WRK 2>/dev/null
  RESP=$(head -c 30 /tmp/claude-1000/ensresp-$srv.txt)
  ENS=$([ -f /tmp/claude-1000/ens-$srv ] && echo ran || echo MISSING)
  WRKSUM=$(grep -E "requests in|Socket errors|Non-2xx" /tmp/claude-1000/s3f-wrk-$srv.txt | tr '\n' ' ')
  log "$srv: 全プロセス終了まで $(( (T1-T0)/1000000 ))ms 残=$REMAIN / 長い要求='$RESP' ensure=$ENS / wrk[$WRKSUM]"
  kill -9 -- -$PGID 2>/dev/null; sleep 1
done

log "=== stuck 8 本(=コア数)後の応答"
for srv in punicorn puma8x8; do
  PORT=$((46600 + RANDOM % 300))
  case $srv in
    punicorn) (cd $ROOT && env RUBYLIB=$RL RUBY_MAX_CPU=8 setsid taskset -c 0-7 $RB bin/punicorn -q -p $PORT examples/config.ru >/dev/null 2>&1 &) ;;
    puma8x8)  (cd $PUMANY && env RUBYLIB=$RL setsid taskset -c 0-7 $RB puma/bin/puma -q -w 8 -t 8:8 -e production -b tcp://0.0.0.0:$PORT $ROOT/examples/config.ru >/dev/null 2>&1 &) ;;
  esac
  for j in $(seq 1 400); do (exec 3<>/dev/tcp/127.0.0.1/$PORT) 2>/dev/null && { exec 3>&-; break; }; sleep 0.05; done
  ANY=$(ss -tlnp 2>/dev/null | awk -v p=":$PORT" '$4 ~ p {match($0,/pid=([0-9]+)/,m); print m[1]; exit}'); PGID=$(ps -o pgid= -p $ANY | tr -d ' ')
  for i in $(seq 1 8); do curl -s -m 40 "http://127.0.0.1:$PORT/ensure?s=25&spin=1&file=/tmp/claude-1000/sf-$i" >/dev/null 2>&1 & done
  sleep 5
  T0=$(date +%s%N); CODE=$(curl -s -m 12 -o /dev/null -w "%{http_code}" http://127.0.0.1:$PORT/); T1=$(date +%s%N)
  log "$srv stuck8: probe=$CODE in $(( (T1-T0)/1000000 ))ms"
  kill -9 -- -$PGID 2>/dev/null; pkill -f "ensure?s=25" 2>/dev/null; sleep 1
done
log "DONE"
