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
SHOT_TICK=360
rm -f /tmp/rockrun-grid-host.txt /tmp/rockrun-grid-client.txt \
      /tmp/rockrun-grains-host.txt /tmp/rockrun-grains-client.txt \
      /tmp/rockrun-boulders-host.txt /tmp/rockrun-boulders-client.txt
ROCKRUN_NET_DIAG=1 ROCKRUN_NET_WALK=1 ROCKRUN_NET_SPIN=1 \
  ROCKRUN_NET_DUMP=$SHOT_TICK \
  ./rockrun -c test.ini --host "$PORT" > "$HOSTLOG" 2>&1 &
HOST_PID=$!
sleep 4

ROCKRUN_NET_DIAG=1 ROCKRUN_NET_WALK=1 ROCKRUN_NET_DUMP=$SHOT_TICK timeout 12 \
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

# Digging must replicate: the host hero walks and digs (ROCKRUN_NET_WALK),
# so the sand-cell count must shrink on the host AND on the client's
# terrain (the host sends per-cell terrain diffs).
sand_line() {
  grep -a "$2" "$1" | sed -n 's/.*sand=\([0-9]*\).*/\1/p'
}
host_sand=$(sand_line "$HOSTLOG" "NETDIAG host" | awk 'NR==1{first=$1} {last=$1} END{print first, last}')
client_sand=$(sand_line "$CLIENTLOG" "client snapshots=" | awk 'NR==1{first=$1} {last=$1} END{print first, last}')
set -- $host_sand; h_first=$1; h_last=$2
set -- $client_sand; c_first=$1; c_last=$2
if [ -n "$h_last" ] && [ "$h_last" -lt "$h_first" ]; then
  echo "  [OK] host terrain changed (sand cells $h_first -> $h_last)"
else
  echo "  [FAIL] host terrain did not change (sand cells $h_first -> $h_last)"
  fail=1
fi
if [ -n "$c_last" ] && [ "$c_last" -lt "$c_first" ]; then
  echo "  [OK] client saw the host's digging (sand cells $c_first -> $c_last)"
else
  echo "  [FAIL] client did not see terrain change (sand cells $c_first -> $c_last)"
  fail=1
fi

# Terrain must match cell for cell, including the per-cell fine-grain
# masks: a partial dig has to remove the same grains on both sides, or the
# client shows dirt vanishing in the wrong order (smeared/upwards).
if [ -s /tmp/rockrun-grid-host.txt ] && [ -s /tmp/rockrun-grid-client.txt ]; then
  if cmp -s /tmp/rockrun-grid-host.txt /tmp/rockrun-grid-client.txt; then
    echo "  [OK] terrain grids identical at tick $SHOT_TICK (incl. grain masks)"
  else
    echo "  [FAIL] terrain grids differ at tick $SHOT_TICK"
    fail=1
  fi
else
  echo "  [FAIL] terrain grid dump missing at tick $SHOT_TICK"
  fail=1
fi

# The live grain objects must match one for one, not just the grid: a
# marker bit that collides with a grain slot makes the grid self-consistent
# while a grain goes missing on the client.
if cmp -s /tmp/rockrun-grains-host.txt /tmp/rockrun-grains-client.txt; then
  echo "  [OK] fine grains match on both sides ($(head -1 /tmp/rockrun-grains-host.txt))"
else
  echo "  [FAIL] fine grain objects differ"
  diff /tmp/rockrun-grains-host.txt /tmp/rockrun-grains-client.txt | head -5
  fail=1
fi

# Boulder rotation must replicate (ROCKRUN_NET_SPIN makes one roll).
if cmp -s /tmp/rockrun-boulders-host.txt /tmp/rockrun-boulders-client.txt; then
  if grep -q "a=[1-9]" /tmp/rockrun-boulders-host.txt; then
    echo "  [OK] boulder rotation matches ($(grep -m1 -o 'a=[0-9]*' /tmp/rockrun-boulders-host.txt))"
  else
    echo "  [FAIL] no boulder rotated on the host - test proves nothing"
    fail=1
  fi
else
  echo "  [FAIL] boulder positions/rotations differ"
  diff /tmp/rockrun-boulders-host.txt /tmp/rockrun-boulders-client.txt | head -5
  fail=1
fi

# The host's particle bursts must reach the client.
fx=$(grep -a "client snapshots=" "$CLIENTLOG" | sed -n 's/.*fxRecv=\([0-9]*\).*/\1/p' | tail -1)
if [ -n "$fx" ] && [ "$fx" -gt 0 ]; then
  echo "  [OK] client received host particle bursts (fxRecv=$fx)"
else
  echo "  [FAIL] client received no particle bursts (fxRecv=$fx)"
  fail=1
fi

# Crush: a boulder dropped onto the client's hero must kill it. The crush
# rule reads speeds from before the physics step; when it read the live
# speeds (already zeroed by the solver) the hero was quietly invincible.
# Run without ROCKRUN_NET_WALK - a walked hero sits under a brick ceiling
# and the boulder lands on that instead.
CRUSH_PORT=$((PORT + 1))
CRUSHHOST=$(mktemp)
CRUSHCLIENT=$(mktemp)
ROCKRUN_NET_DIAG=1 ROCKRUN_NET_CRUSH=240 ROCKRUN_NET_CRUSH_SLOT=1 \
  ./rockrun -c test.ini --host "$CRUSH_PORT" > "$CRUSHHOST" 2>&1 &
CRUSH_PID=$!
sleep 4
ROCKRUN_NET_DIAG=1 timeout 12 \
  ./rockrun -c test.ini --connect "127.0.0.1:$CRUSH_PORT" > "$CRUSHCLIENT" 2>&1
kill "$CRUSH_PID" 2>/dev/null
died=$(grep -a "heroLives" "$CRUSHHOST" |
  sed -n 's/.*heroLives=.*1:\([0-9]*\):.*/\1/p' | tail -1)
if [ -n "$died" ] && [ "$died" -lt 3 ]; then
  echo "  [OK] boulder crush killed the client's hero (lives 3 -> $died)"
else
  echo "  [FAIL] the client's hero was not crushed (lives=$died)"
  tail -5 "$CRUSHHOST"
  fail=1
fi
rm -f "$CRUSHHOST" "$CRUSHCLIENT"

if [ "$fail" -ne 0 ]; then
  echo
  echo "--- host log tail"
  tail -20 "$HOSTLOG"
  echo "--- client log tail"
  tail -20 "$CLIENTLOG"
  exit 1
fi
echo "Network loopback checks passed"
