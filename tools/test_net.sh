#!/bin/bash
# Loopback network smoke test: starts a host, connects a client that walks
# right, and checks that the client's input reaches the host and that the
# host's state snapshots come back (hero position changes on the client).
#
# Usage: tools/test_net.sh [PORT]
set -u

PORT="${1:-17999}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 1

HOSTLOG=$(mktemp)
CLIENTLOG=$(mktemp)
cleanup() {
  kill "$HOST_PID" 2>/dev/null
  rm -f "$HOSTLOG" "$CLIENTLOG"
}
trap cleanup EXIT

# The host runs a bit longer than the client so the join happens during play.
ROCKRUN_NET_DIAG=1 ./rockrun -c test.ini --host "$PORT" > "$HOSTLOG" 2>&1 &
HOST_PID=$!
sleep 4

ROCKRUN_NET_DIAG=1 ROCKRUN_NET_WALK=1 timeout 12 \
  ./rockrun -c test.ini --connect "127.0.0.1:$PORT" > "$CLIENTLOG" 2>&1

fail=0
check() {
  if [ "$1" -eq 0 ]; then
    echo "  [OK] $2"
  else
    echo "  [FAIL] $2"
    fail=1
  fi
}

grep -q "Net: hosting on port $PORT" "$HOSTLOG"; check $? "host started"
grep -q "Net: connecting to 127.0.0.1:$PORT" "$CLIENTLOG"; check $? "client connected"

# The host must see a join (a peer and a second hero in its snapshots).
grep -aq "peers=1" "$HOSTLOG"; check $? "host accepted the client"
grep -aq "heroes=2" "$HOSTLOG"; check $? "host spawned the joining hero"

# The client must receive snapshots and replicate the dynamic entities.
grep -aq "client snapshots=" "$CLIENTLOG"; check $? "client received snapshots"

# The client's input must move its hero: compare the first and last
# reported slot-1 x position.
positions=$(grep -a "client snapshots=" "$CLIENTLOG" |
  sed -n 's/.*\[1\]=\(-\{0,1\}[0-9]*\),.*/\1/p' | awk 'NR==1{first=$1} {last=$1} END{if (NR>0) print first, last, NR}')
if [ -n "$positions" ]; then
  set -- $positions
  first=$1; last=$2; count=$3
else
  first=0; last=0; count=0
fi
if [ "$count" -gt 0 ] && [ "$last" != "$first" ]; then
  echo "  [OK] client input moved its hero (x $first -> $last over $count samples)"
else
  echo "  [FAIL] client input did not move its hero (x $first -> $last over $count samples)"
  fail=1
fi

if [ "$fail" -ne 0 ]; then
  echo
  echo "--- host log tail"
  tail -20 "$HOSTLOG"
  echo "--- client log tail"
  tail -20 "$CLIENTLOG"
  exit 1
fi
echo "Network loopback checks passed"
