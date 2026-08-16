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
log() { echo "[$(date +%H:%M:%S)] $*" | tee -a $O/s3s4.log; }

boot() { # srv port -> sets BOOT_PID / BOOT_MS (コマンド置換で呼ばないこと)
  local srv=$1 port=$2 t0 t1
  t0=$(date +%s%N)
  case $srv in
    punicorn) (cd $ROOT && env RUBYLIB=$RL RUBY_MAX_CPU=8 setsid taskset -c 0-7 $RB bin/punicorn -q -p $port examples/config.ru >/tmp/claude-1000/s34-$port.log 2>&1 &) ;;
    puma8x8)  (cd $PUMANY && env RUBYLIB=$RL setsid taskset -c 0-7 $RB puma/bin/puma -q -w 8 -t 8:8 -e production -b tcp://0.0.0.0:$port $ROOT/examples/config.ru >/tmp/claude-1000/s34-$port.log 2>&1 &) ;;
  esac
  for j in $(seq 1 400); do (exec 3<>/dev/tcp/127.0.0.1/$port) 2>/dev/null && { exec 3>&-; break; }; sleep 0.05; done
  t1=$(date +%s%N); BOOT_MS=$(( (t1-t0)/1000000 ))
  BOOT_PID=$(ss -tlnp 2>/dev/null | awk -v p=":$port" '$4 ~ p {match($0,/pid=([0-9]+)/,m); print m[1]; exit}')
}

log "=== S3: boot + graceful SIGTERM under load"
for srv in punicorn puma8x8; do
  PORT=$((43000 + RANDOM % 500))
  boot $srv $PORT; PID=$BOOT_PID; PGID=$(ps -o pgid= -p $PID | tr -d ' ')
  log "$srv boot=${BOOT_MS}ms pid=$PID"
  rm -f /tmp/claude-1000/ensure-marker
  # in-flight な長い要求を 1 本 + 通常負荷
  curl -s -m 30 "http://127.0.0.1:$PORT/ensure?s=5&file=/tmp/claude-1000/ensure-marker" >/tmp/claude-1000/ensure-resp-$srv.txt 2>&1 &
  CURLPID=$!
  $SSH "/tmp/wrk -t4 -c64 -d20s --timeout 30s http://$ME:$PORT/" >/tmp/claude-1000/s34-wrk-$srv.txt 2>&1 &
  WRKPID=$!
  sleep 6
  T0=$(date +%s%N); kill -TERM $PID
  for j in $(seq 1 600); do kill -0 $PID 2>/dev/null || break; sleep 0.1; done
  T1=$(date +%s%N)
  DRAIN=$(( (T1-T0)/1000000 ))
  ALIVE=$(kill -0 $PID 2>/dev/null && echo yes || echo no)
  wait $CURLPID 2>/dev/null
  ENS=$([ -f /tmp/claude-1000/ensure-marker ] && echo ran || echo MISSING)
  wait $WRKPID 2>/dev/null
  ERRS=$(grep -E "Socket errors|Non-2xx" /tmp/claude-1000/s34-wrk-$srv.txt | tr '\n' ' ')
  log "$srv: drain=${DRAIN}ms still_alive=$ALIVE ensure=$ENS in-flight-resp='$(head -c 40 /tmp/claude-1000/ensure-resp-$srv.txt)' wrk[$ERRS]"
  kill -9 -- -$PGID 2>/dev/null; sleep 1
done

log "=== S4a: 過負荷 c=4096 と回復"
for srv in punicorn puma8x8; do
  PORT=$((43600 + RANDOM % 300))
  boot $srv $PORT; PID=$BOOT_PID; PGID=$(ps -o pgid= -p $PID | tr -d ' ')
  OUT=$($SSH "sh -c 'ulimit -n 65536; exec /tmp/wrk -t8 -c4096 -d20s --timeout 30s http://$ME:$PORT/'" 2>&1 | grep -E "Requests/sec|Socket errors|Non-2xx" | tr '\n' ' ')
  sleep 3
  T0=$(date +%s%N); REC=$(curl -s -m 10 -o /dev/null -w "%{http_code}" http://127.0.0.1:$PORT/); T1=$(date +%s%N)
  PSS=$(for p in $(ps -o pid= -g $PGID); do awk '/^Pss:/{s+=$2} END{print s+0}' /proc/$p/smaps_rollup 2>/dev/null; done | awk '{s+=$1} END{print int(s/1024)}')
  THR=$(for p in $(ps -o pid= -g $PGID); do ls /proc/$p/task 2>/dev/null | wc -l; done | awk '{s+=$1} END{print s}')
  FD=$(ls /proc/$PID/fd 2>/dev/null | wc -l)
  log "$srv overload: [$OUT] recover=$REC in $(( (T1-T0)/1000000 ))ms pss=${PSS}MB threads=$THR fds=$FD"
  kill -9 -- -$PGID 2>/dev/null; sleep 1
done

log "=== S4b: stuck 要求 16 本 (RUBY_MAX_CPU=8 の 2 倍) 後の通常応答"
for srv in punicorn puma8x8; do
  PORT=$((43900 + RANDOM % 300))
  boot $srv $PORT; PID=$BOOT_PID; PGID=$(ps -o pgid= -p $PID | tr -d ' ')
  for i in $(seq 1 16); do curl -s -m 60 "http://127.0.0.1:$PORT/ensure?s=45&spin=1&file=/tmp/claude-1000/stuck-$i" >/dev/null 2>&1 & done
  sleep 5
  T0=$(date +%s%N); CODE=$(curl -s -m 15 -o /dev/null -w "%{http_code}" http://127.0.0.1:$PORT/); T1=$(date +%s%N)
  RPS=$($SSH "/tmp/wrk -t2 -c8 -d8s --timeout 20s http://$ME:$PORT/" 2>/dev/null | awk '/Requests\/sec/{print $2}')
  log "$srv stuck16: probe=$CODE in $(( (T1-T0)/1000000 ))ms, rps_under_stuck=${RPS:-0}"
  kill -9 -- -$PGID 2>/dev/null; pkill -f "ensure?s=45" 2>/dev/null; sleep 1
done
log "S3/S4 DONE"
