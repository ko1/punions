#!/bin/bash
set -u
O=/home/ko1/ruby/src/trials/punicorn-2026-08/results/production-20260815
ROOT=/home/ko1/ruby/src/trials/punicorn-2026-08/src/punicorn
PUMANY=/home/ko1/app/pumany
SSH="ssh -o BatchMode=yes -o ConnectTimeout=5 -i /home/ko1/.ssh/cc_bench 192.168.2.78"
ME=192.168.2.76
log() { echo "[$(date +%H:%M:%S)] $*" | tee -a $O/page16.log; }
ulimit -n 1048576
# 他セッションの負荷(btest 等)が乗ると latency が桁で狂うので、静かになるまで待つ
quiet_check() {
  ps -eo pcpu,pid,pgid,comm --sort=-pcpu --no-headers 2>/dev/null | awk -v pg="$1" -v self=$$ '
    $1 > 30 && $3 != pg && $2 != self && $4 !~ /^(ps|awk|sh|bash|ssh|sshd|kworker)$/ {n++} END {print n+0}'
}
wait_quiet() { for w in $(seq 1 60); do [ "$(quiet_check "$1")" = 0 ] && break; sleep 5; done; quiet_check "$1"; }
run() { # tag rubybin N
  local tag=$1 RB=$2 N=$3
  local ABI=$($RB -rrbconfig -e 'print RUBY_ENGINE + "-" + RbConfig::CONFIG["ruby_version"]')
  local RL="$PUMANY/build/$ABI:$PUMANY/puma/lib"
  local PORT=$(python3 -c "import socket;s=socket.socket();s.bind(('',0));print(s.getsockname()[1]);s.close()")
  (cd $ROOT && env RUBYLIB=$RL RUBY_MAX_CPU=8 setsid taskset -c 0-7 $RB bin/punicorn -q -p $PORT examples/config.ru >/tmp/claude-1000/p16-$PORT.log 2>&1 &)
  for j in $(seq 1 400); do (exec 3<>/dev/tcp/127.0.0.1/$PORT) 2>/dev/null && { exec 3>&-; break; }; sleep 0.1; done
  local P=$(ss -tlnp 2>/dev/null | awk -v p=":$PORT" '$4 ~ p {match($0,/pid=([0-9]+)/,m); print m[1]; exit}')
  if [ -z "$P" ]; then log "$tag N=$N BOOT FAIL: $(head -2 /tmp/claude-1000/p16-$PORT.log)"; return; fi
  local PG=$(ps -o pgid= -p $P | tr -d ' ')
  if [ "$N" = 0 ]; then
    local FGN=$(wait_quiet "$PG")
    local OUT=$($SSH "/tmp/wrk -t8 -c64 -d10s --latency http://$ME:$PORT/" 2>/dev/null)
    log "$tag 保持なし: $(echo "$OUT" | awk '/Requests\/sec/{print $2}')rps p99=$(echo "$OUT" | awk '/^ *99%/{print $2}') pss=$(awk '/^Pss:/{s+=$2} END{print int(s/1024)}' /proc/$P/smaps_rollup)MB foreign=$FGN"
  else
    local HF=/tmp/claude-1000/h16-$PORT.out
    ( ulimit -n 1048576; timeout 200 $RB /tmp/claude-1000/mnbench/holder.rb 127.0.0.1 $PORT $N 120 >$HF 2>&1 ) & local H=$!
    for j in $(seq 1 240); do grep -q "^held=" $HF 2>/dev/null && break; sleep 1; done
    sleep 5
    local EST=$(ss -tn state established "( sport = :$PORT )" 2>/dev/null | tail -n +2 | wc -l)
    local PSS=$(awk '/^Pss:/{s+=$2} END{print int(s/1024)}' /proc/$P/smaps_rollup)
    local FGN=$(wait_quiet "$PG")
    local OUT=$($SSH "/tmp/wrk -t2 -c8 -d8s --latency http://$ME:$PORT/" 2>/dev/null)
    log "$tag N=$N held=$EST probe=$(echo "$OUT" | awk '/Requests\/sec/{print $2}')rps p99=$(echo "$OUT" | awk '/^ *99%/{print $2}') pss=${PSS}MB foreign=$FGN"
    kill -9 $H 2>/dev/null; pkill -f "holder.rb 127.0.0.1 $PORT" 2>/dev/null
  fi
  kill -9 $P 2>/dev/null; sleep 2
}
for rep in 1 2 3; do
  for N in 0 500 2000 5000; do
    run "64KB" /home/ko1/ruby/install/mnfixrel/bin/ruby $N
    run "16KB" /home/ko1/ruby/install/page16/bin/ruby $N
  done
done
log DONE
