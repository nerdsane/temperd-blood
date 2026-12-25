#!/usr/bin/env bash
# Kill a node with `kill -9` while it holds an actor and a pending timer, and watch another process take
# the actor over with everything the first one acknowledged. Exits 1 if anything is not as it should be.
#
#   blood build pkg/node --release -o /tmp/temperd-blood
#   bash scripts/demo_failover.sh [binary]
set -euo pipefail

BIN=${1:-/tmp/temperd-blood}
DIR=/tmp/w4-demo
N1=http://127.0.0.1:17001
N2=http://127.0.0.1:17002
PID1= PID2=

stop() {
  for pid in $PID1 $PID2; do
    kill -9 "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
  done
}
trap stop EXIT

fail() {
  echo "FAILED: $*" >&2
  for log in "$DIR"/*.log; do echo "--- $log" >&2; cat "$log" >&2; done
  exit 1
}

# Send a request, print it with its answer, and leave the status in CODE and the body in BODY.
CODE= BODY=
call() {
  local method=$1 url=$2 data=${3:-} out
  if [ -n "$data" ]; then out=$(curl -sS -m 15 -w '\n%{http_code}' -X "$method" -d "$data" "$url")
  else out=$(curl -sS -m 15 -w '\n%{http_code}' -X "$method" "$url"); fi
  CODE=${out##*$'\n'}
  BODY=${out%$'\n'*}
  echo "$method $url $data"
  echo "  $CODE $BODY"
}

# expect <status> [text the body must have]...
expect() {
  local want=$1 text
  shift
  [ "$CODE" = "$want" ] || fail "expected status $want, got $CODE"
  for text in "$@"; do [[ $BODY == *"$text"* ]] || fail "expected $text in the answer"; done
}

epoch() { sed -E 's/.*"epoch":([0-9]+).*/\1/' <<<"$BODY"; }

start() { # name port
  "$BIN" serve --node "$1" --port "$2" --store "$DIR/store" --data "$DIR/$1" --lease-ms 1500 2>"$DIR/$1.log" &
}

ready() { # name url pid
  for _ in $(seq 100); do
    # A node that could not take its port has exited, and something else may be answering there.
    kill -0 "$3" 2>/dev/null || fail "$1 did not start"
    if curl -sf -m 1 "$2/health" 2>/dev/null | grep -q "\"node\":\"$1\""; then return; fi
    sleep 0.05
  done
  fail "$1 did not answer"
}

rm -rf "$DIR"
mkdir -p "$DIR"

echo "== Two processes, one store"
start n1 17001; PID1=$!
start n2 17002; PID2=$!
ready n1 $N1 $PID1
ready n2 $N2 $PID2
call GET $N1/health; expect 200 '"node":"n1"'
call GET $N2/health; expect 200 '"node":"n2"'

echo; echo "== n1 takes acct-1, and stores a balance, a value and a timer"
call POST $N1/actors/acct-1/deposit '{"amount":100,"req_id":"r1"}'; expect 200 '"balance":100'
call POST $N1/actors/acct-1/kv '{"key":"mode","value":"blood","req_id":"r2"}'; expect 200
call POST $N1/actors/acct-1/schedule '{"amount":25,"delay_ms":2500,"req_id":"r3"}'; expect 200 '"pending_timers":1'
call GET $N1/actors/acct-1; expect 200 '"balance":100' '"mode":"blood"' '"pending_timers":1'
EPOCH1=$(epoch)

echo; echo "== n2 does not answer for it while n1 lives"
call GET $N2/actors/acct-1; expect 503 '"retryable":true' 'node n1 holds'
call POST $N2/actors/acct-1/deposit '{"amount":100,"req_id":"r1"}'; expect 503 '"retryable":true'

echo; echo "== kill -9 n1 (process $PID1)"
kill -9 "$PID1"
wait "$PID1" 2>/dev/null || true
PID1=

echo; echo "== n2 waits out the lease, takes the actor and fires the timer. Only its health is asked for"
for _ in $(seq 150); do
  if curl -sf -m 5 $N2/health | grep -q '"actors":1'; then break; fi
  sleep 0.1
done
call GET $N2/health; expect 200 '"actors":1'
for _ in $(seq 100); do
  [ -n "$(find "$DIR/store/wake" -name '1-*')" ] || break
  sleep 0.1
done

call GET $N2/actors/acct-1
expect 200 '"node":"n2"' '"balance":125' '"mode":"blood"' '"pending_timers":0' '"timers_fired":1'
[ "$(epoch)" = 2 ] && [ "$EPOCH1" = 1 ] || fail "expected epoch 1 and then 2, got $EPOCH1 and $(epoch)"

echo; echo "== The first deposit, sent again to n2, changes nothing"
call POST $N2/actors/acct-1/deposit '{"amount":100,"req_id":"r1"}'; expect 200 '"balance":125' '"duplicate":true'

stop
PID2=
if pgrep -f "$BIN serve .*$DIR/store" >/dev/null; then fail "a node is still running"; fi
echo; echo "PASSED: nothing acknowledged was lost, and no process is left"
