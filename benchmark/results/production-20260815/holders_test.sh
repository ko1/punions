#!/bin/bash
# 長寿命接続(WebSocket/h2 想定)を N 本抱えながら、別接続の要求を捌けるか
set -u
O=/home/ko1/ruby/src/trials/punicorn-2026-08/results/production-20260815
ROOT=/home/ko1/ruby/src/trials/punicorn-2026-08/src/punicorn
PUMANY=/home/ko1/app/pumany
RB=/home/ko1/ruby/install/mnfixrel/bin/ruby
ABI=$($RB -rrbconfig -e 'print RUBY_ENGINE + "-" + RbConfig::CONFIG["ruby_version"]')
RL="$PUMANY/build/$ABI:$PUMANY/puma/lib"
SSH="ssh -o BatchMode=yes -o ConnectTimeout=5 -i /home/ko1/.ssh/cc_bench 192.168.2.78"
ME=192.168.2.76
log() { echo "[$(date +%H:%M:%S)] $*" | tee -a $O/holders.log; }
ulimit -n 1048576
for N in 10000 20000 30000; do
  for srv in punicorn pumany8 puma8x8; do
    PORT=$(python3 -c "import socket;s=socket.socket();s.bind(('',0));print(s.getsockname()[1]);s.close()")
    case $srv in
      punicorn) (cd $ROOT && env RUBYLIB=$RL RUBY_MAX_CPU=8 setsid taskset -c 0-7 $RB bin/punicorn -q -p $PORT examples/config.ru >/tmp/claude-1000/h-$PORT.log 2>&1 &) ;;
      pumany8)  (cd $PUMANY && env RUBYLIB=$RL RUBY_MN_THREADS=1 RUBY_MAX_CPU=8 setsid taskset -c 0-7 $RB bin/pumany -q -w 8 -e production -b tcp://0.0.0.0:$PORT $ROOT/examples/config.ru >/tmp/claude-1000/h-$PORT.log 2>&1 &) ;;
      puma8x8)  (cd $PUMANY && env RUBYLIB=$RL setsid taskset -c 0-7 $RB puma/bin/puma -q -w 8 -t 8:8 -e production -b tcp://0.0.0.0:$PORT $ROOT/examples/config.ru >/tmp/claude-1000/h-$PORT.log 2>&1 &) ;;
    esac
    for j in $(seq 1 400); do (exec 3<>/dev/tcp/127.0.0.1/$PORT) 2>/dev/null && { exec 3>&-; break; }; sleep 0.1; done
    ANY=$(ss -tlnp 2>/dev/null | awk -v p=":$PORT" '$4 ~ p {match($0,/pid=([0-9]+)/,m); print m[1]; exit}')
    if [ -z "$ANY" ]; then log "$srv N=$N BOOT FAIL"; continue; fi
    PG=$(ps -o pgid= -p $ANY | tr -d ' ')
    BASE=$(for p in $(ps -o pid= -g $PG); do awk '/^Pss:/{s+=$2} END{print s+0}' /proc/$p/smaps_rollup 2>/dev/null; done | awk '{s+=$1} END{print int(s/1024)}')

    HF=/tmp/claude-1000/holder-$PORT.out
    ( ulimit -n 1048576; timeout 200 $RB /tmp/claude-1000/mnbench/holder.rb 127.0.0.1 $PORT $N 150 >$HF 2>&1 ) &
    HOLDER=$!
    for j in $(seq 1 300); do grep -q "^held=" $HF 2>/dev/null && break; sleep 1; done
    sleep 2
    EST=$(ss -tn state established "( sport = :$PORT )" 2>/dev/null | tail -n +2 | wc -l)
    PSS=$(for p in $(ps -o pid= -g $PG 2>/dev/null); do awk '/^Pss:/{s+=$2} END{print s+0}' /proc/$p/smaps_rollup 2>/dev/null; done | awk '{s+=$1} END{print int(s/1024)}')
    NT=$(for p in $(ps -o pid= -g $PG 2>/dev/null); do ls /proc/$p/task 2>/dev/null | wc -l; done | awk '{s+=$1} END{print s}')
    OUT=$($SSH "/tmp/wrk -t2 -c8 -d8s --timeout 20s --latency http://$ME:$PORT/" 2>/dev/null)
    RPS=$(echo "$OUT" | awk '/Requests\/sec/{print $2}'); P99=$(echo "$OUT" | awk '/^ *99%/{print $2}')
    log "$srv N=$N held=$EST probe=${RPS:-0}rps p99=${P99:-?} pss=${PSS}MB(base ${BASE}MB) nt=$NT $(head -1 $HF | grep -v held || true)"
    kill -9 $HOLDER 2>/dev/null; pkill -f "holder.rb 127.0.0.1 $PORT" 2>/dev/null
    kill -9 -- -$PG 2>/dev/null; sleep 3
  done
done
log DONE
