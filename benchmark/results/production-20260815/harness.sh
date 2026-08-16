#!/bin/bash
# payoff harness: 箱あたり rps と PSS を同一負荷点で採る
# usage: harness.sh <server> <ruby> <workload> <conns> <dur> [arena]
set -u
ROOT=/home/ko1/ruby/src/trials/punicorn-2026-08/src/punicorn
PUMANY=/home/ko1/app/pumany
MN=/home/ko1/ruby/install/mnfixrel      # mnmaster build (installed: 65443ec2a4)
R40=/home/ko1/.rbenv/versions/4.0.2/bin/ruby
SSH="ssh -o BatchMode=yes -o ConnectTimeout=5 -i /home/ko1/.ssh/cc_bench 192.168.2.78"
ME=192.168.2.76
srv=$1; rbtag=$2; wl=$3; conns=$4; dur=$5; arena=${6:-unset}
PORT=$((41000 + RANDOM % 900))

if [ "$rbtag" = mn ]; then RB=$MN/bin/ruby; RL=""; else RB=$R40; RL=""; fi
ABI=$(env RUBYLIB="$RL" $RB -rrbconfig -e 'print RUBY_ENGINE + "-" + RbConfig::CONFIG["ruby_version"]' 2>/dev/null)
RL="$PUMANY/build/$ABI:$PUMANY/puma/lib"

case $srv in
  punicorn) CMD=($RB $ROOT/bin/punicorn -q -p $PORT $ROOT/examples/config.ru); DIR=$ROOT ;;
  puma8x8)  CMD=($RB $PUMANY/puma/bin/puma -q -w 8 -t 8:8 -e production -b tcp://0.0.0.0:$PORT $ROOT/examples/config.ru); DIR=$PUMANY ;;
  puma8x1)  CMD=($RB $PUMANY/puma/bin/puma -q -w 8 -t 1:1 -e production -b tcp://0.0.0.0:$PORT $ROOT/examples/config.ru); DIR=$PUMANY ;;
  pumany8)  CMD=($RB $PUMANY/bin/pumany -q -w 8 -e production -b tcp://0.0.0.0:$PORT $ROOT/examples/config.ru); DIR=$PUMANY ;;
  falcon8)  CMD=($(dirname $RB)/falcon serve --bind http://0.0.0.0:$PORT --count 8 --config $ROOT/examples/config.ru); DIR=$ROOT ;;
esac
case $wl in
  hello)  PATHQ="/" ;;
  json)   PATHQ="/bytes?n=1024" ;;
  io)     PATHQ="/sleep?s=0.1" ;;
  cpu)    PATHQ="/cpu?n=20000" ;;
  big)    PATHQ="/bytes?n=65536" ;;
esac

ENVV=(RUBY_MAX_CPU=8)
[ "$arena" = 2 ] && ENVV+=(MALLOC_ARENA_MAX=2)
[ "$srv" = pumany8 ] && ENVV+=(RUBY_MN_THREADS=1)

cd $DIR || exit 1
env RUBYLIB="$RL" "${ENVV[@]}" setsid taskset -c 0-7 "${CMD[@]}" >/tmp/claude-1000/harness-$PORT.log 2>&1 &
SW=$!
up=0
for j in $(seq 1 300); do (exec 3<>/dev/tcp/127.0.0.1/$PORT) 2>/dev/null && { exec 3>&-; up=1; break; }; sleep 0.2; done
if [ $up = 0 ]; then echo "{\"srv\":\"$srv\",\"ruby\":\"$rbtag\",\"wl\":\"$wl\",\"c\":$conns,\"error\":\"boot\"}"; kill -9 -- -$SW 2>/dev/null; exit 0; fi
MAIN=$(ss -tlnp 2>/dev/null | awk -v p=":$PORT" '$4 ~ p {match($0,/pid=([0-9]+)/,m); print m[1]; exit}')
PGID=$(ps -o pgid= -p "$MAIN" 2>/dev/null | tr -d ' ')

# 他人の負荷を検出(自分のサーバ/wrk/ssh 以外で CPU 30% 超のプロセス)。静穏まで最大 120 秒待つ
quiet_check() {
  ps -eo pcpu,pid,pgid,comm --sort=-pcpu --no-headers 2>/dev/null | awk -v pg="$PGID" -v self=$$ '
    $1 > 30 && $3 != pg && $2 != self && $4 !~ /^(ps|awk|sh|bash|ssh|sshd|kworker)$/ {n++} END {print n+0}'
}
FOREIGN_BEFORE=$(quiet_check)
for w in $(seq 1 24); do [ "$(quiet_check)" = 0 ] && break; sleep 5; done
$SSH "/tmp/wrk -t8 -c$conns -d3s --timeout 30s http://$ME:$PORT$PATHQ" >/dev/null 2>&1   # warmup
OUT=$($SSH "/tmp/wrk -t8 -c$conns -d${dur}s --timeout 30s --latency http://$ME:$PORT$PATHQ" 2>/dev/null)
RPS=$(echo "$OUT" | awk '/Requests\/sec/{print $2}')
P50=$(echo "$OUT" | awk '/^ *50%/{print $2}')
P99=$(echo "$OUT" | awk '/^ *99%/{print $2}')
ERR=$(echo "$OUT" | awk '/Socket errors/{print $0}' | tr -d '\n')
NON2=$(echo "$OUT" | awk '/Non-2xx/{print $NF}')
# 箱あたり PSS/RSS: プロセスグループ全体
PSS=0; RSS=0; NPROC=0; NT=0
for pid in $(ps -o pid= -g "$PGID" 2>/dev/null); do
  p=$(awk '/^Pss:/{s+=$2} END{print s+0}' /proc/$pid/smaps_rollup 2>/dev/null)
  r=$(awk '/VmRSS/{print $2}' /proc/$pid/status 2>/dev/null)
  t=$(ls /proc/$pid/task 2>/dev/null | wc -l)
  PSS=$((PSS + ${p:-0})); RSS=$((RSS + ${r:-0})); NT=$((NT + t)); NPROC=$((NPROC+1))
done
FOREIGN_AFTER=$(quiet_check)
echo "{\"foreign\":$((FOREIGN_BEFORE + FOREIGN_AFTER)),\"srv\":\"$srv\",\"ruby\":\"$rbtag\",\"wl\":\"$wl\",\"c\":$conns,\"arena\":\"$arena\",\"rps\":${RPS:-0},\"p50\":\"$P50\",\"p99\":\"$P99\",\"non2xx\":\"${NON2:-0}\",\"errs\":\"$ERR\",\"pss_mb\":$((PSS/1024)),\"rss_mb\":$((RSS/1024)),\"procs\":$NPROC,\"threads\":$NT}"
kill -TERM -- -"$PGID" 2>/dev/null; kill -TERM -- -"$SW" 2>/dev/null
sleep 1; kill -9 -- -"$PGID" 2>/dev/null; wait $SW 2>/dev/null
