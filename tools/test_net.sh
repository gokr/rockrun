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

fail=0
check() {
  if [ "$1" -eq 0 ]; then
    echo "  [OK] $2"
  else
    echo "  [FAIL] $2"
    fail=1
  fi
}

# The game advances one fixed tick per frame, so on a loaded machine (or
# slow GPU) it reaches a given tick far later in wall-clock time than on an
# idle one. Wait for readiness and give the clients generous windows: the
# old fixed `sleep 4` + tight timeouts made this suite fail under load for
# no reason at all.
wait_for_log() { # file pattern attempts
  local i=0
  while [ "$i" -lt "${3:-40}" ]; do
    if grep -aq "$2" "$1" 2>/dev/null; then return 0; fi
    sleep 0.5
    i=$((i + 1))
  done
  return 1
}

# Seconds to let a client run a scenario. Generous on purpose.
CLIENT_RUN=${ROCKRUN_TEST_CLIENT_TIMEOUT:-26}

# The host runs a bit longer than the client so the join happens during play.
SHOT_TICK=360
rm -f /tmp/rockrun-grid-host.txt /tmp/rockrun-grid-client.txt \
      /tmp/rockrun-grains-host.txt /tmp/rockrun-grains-client.txt \
      /tmp/rockrun-boulders-host.txt /tmp/rockrun-boulders-client.txt
ROCKRUN_NET_DIAG=1 ROCKRUN_NET_WALK=1 ROCKRUN_NET_SPIN=1 \
  ROCKRUN_NET_DUMP=$SHOT_TICK \
  ./rockrun -c test.ini --no-sound --host "$PORT" > "$HOSTLOG" 2>&1 &
HOST_PID=$!
wait_for_log "$HOSTLOG" "Net: hosting on port" && sleep 1

ROCKRUN_NET_DIAG=1 ROCKRUN_NET_WALK=1 ROCKRUN_NET_DUMP=$SHOT_TICK timeout $CLIENT_RUN \
  ./rockrun -c test.ini --no-sound --connect "127.0.0.1:$PORT" > "$CLIENTLOG" 2>&1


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
  ROCKRUN_NET_CRUSH_LIVES=1 \
  ./rockrun -c test.ini --no-sound --host "$CRUSH_PORT" > "$CRUSHHOST" 2>&1 &
CRUSH_PID=$!
wait_for_log "$CRUSHHOST" "Net: hosting on port" && sleep 1
ROCKRUN_NET_DIAG=1 timeout $CLIENT_RUN \
  ./rockrun -c test.ini --no-sound --connect "127.0.0.1:$CRUSH_PORT" > "$CRUSHCLIENT" 2>&1
kill "$CRUSH_PID" 2>/dev/null
# The victim was forced to its last life (ROCKRUN_NET_CRUSH_LIVES=1), so a
# successful crush leaves it out of lives: "1:nil" in the host diagnostic.
if grep -a "heroLives" "$CRUSHHOST" | tail -1 | grep -q "1:nil"; then
  echo "  [OK] boulder crush killed the client's hero (last life -> out)"
else
  echo "  [FAIL] the client's hero was not crushed"
  grep -a "heroLives" "$CRUSHHOST" | tail -2
  fail=1
fi
# The killed hero was on its last life: the host destroys its object, and
# the client has to drop its sprite too (otherwise a ghost hero stays).
if grep -a "heroObjs=" "$CRUSHCLIENT" | tail -1 | grep -q "1=nil"; then
  echo "  [OK] client removed the out-of-lives hero (no ghost sprite)"
else
  echo "  [FAIL] client kept a ghost sprite for the dead hero"
  fail=1
fi
rm -f "$CRUSHHOST" "$CRUSHCLIENT"

# Leaving must be immediate and harmless: a client that quits sends Bye, so
# the host drops the slot within a tick and keeps hosting. It used to stop
# the whole session on a client Bye, and before that waited for the ENet
# timeout and left a ghost hero.
QUIT_PORT=$((PORT + 2))
QUITHOST=$(mktemp)
QUITCLIENT=$(mktemp)
ROCKRUN_NET_DIAG=1 ./rockrun -c test.ini --no-sound --host "$QUIT_PORT" > "$QUITHOST" 2>&1 &
QUIT_PID=$!
wait_for_log "$QUITHOST" "Net: hosting on port" && sleep 1
ROCKRUN_NET_DIAG=1 ROCKRUN_NET_QUIT=150 timeout $CLIENT_RUN \
  ./rockrun -c test.ini --no-sound --connect "127.0.0.1:$QUIT_PORT" > "$QUITCLIENT" 2>&1
sleep 2
if grep -aq "Rockrun stopped" "$QUITCLIENT"; then
  echo "  [OK] client quit cleanly (Bye path)"
else
  echo "  [FAIL] client did not run its shutdown path"
  fail=1
fi
if grep -a "peers=" "$QUITHOST" | tail -1 | grep -q "peers=0"; then
  echo "  [OK] host dropped the quit client's slot at once"
else
  echo "  [FAIL] host never dropped the quit client"
  tail -3 "$QUITHOST"
  fail=1
fi
if kill -0 "$QUIT_PID" 2>/dev/null; then
  echo "  [OK] host survived the client quitting"
else
  echo "  [FAIL] host exited when the client quit"
  fail=1
fi
kill "$QUIT_PID" 2>/dev/null
rm -f "$QUITHOST" "$QUITCLIENT"

# A client pressing Pause (or Restart) must not act locally: it used to
# re-enable the physics simulation it disables on purpose and reload the
# cave from the local level definition, undoing dug cells for good.
KEYPORT=$((PORT + 3))
KEYHOST=$(mktemp)
KEYCLIENT=$(mktemp)
ROCKRUN_NET_DIAG=1 ROCKRUN_NET_WALK=1 ./rockrun -c test.ini --no-sound --host "$KEYPORT" > "$KEYHOST" 2>&1 &
KEY_PID=$!
wait_for_log "$KEYHOST" "Net: hosting on port" && sleep 1
ROCKRUN_NET_DIAG=1 ROCKRUN_NET_CLIENT_KEY=400 timeout $CLIENT_RUN \
  ./rockrun -c test.ini --no-sound --connect "127.0.0.1:$KEYPORT" > "$KEYCLIENT" 2>&1
kill "$KEY_PID" 2>/dev/null
# The client must stay in phase 3 (playing) and keep following the host's
# terrain after the key press.
after=$(grep -a "client snapshots=" "$KEYCLIENT" | sed -n 's/.*tick=\([0-9]*\) phase=\([0-9]*\).*/\1 \2/p' | awk '$1 > 400')
if echo "$after" | grep -q " 3$"; then
  echo "  [OK] client Pause/Restart does not act locally (stays in play)"
else
  echo "  [FAIL] client Pause/Restart changed its own state"
  echo "$after" | tail -3
  fail=1
fi
# Terrain must still be in step after the key press: compare the sand and
# terrain-hash at the SAME tick (both sides print every 60 ticks, but the
# two runs end at different times, so the last lines are not comparable).
client_tick=$(grep -a "client snapshots=" "$KEYCLIENT" | tail -1 |
  sed -n 's/.*tick=\([0-9]*\).*/\1/p')
host_line=$(grep -a "NETDIAG host" "$KEYHOST" |
  awk -v t="$client_tick" '{ for (i = 1; i <= NF; i++) if ($i == "tick=" t) print; }' | tail -1)
client_sand=$(grep -a "client snapshots=" "$KEYCLIENT" | tail -1 |
  sed -n 's/.*sand=\([0-9]*\).*/\1/p')
client_hash=$(grep -a "client snapshots=" "$KEYCLIENT" | tail -1 |
  sed -n 's/.*thash=\([0-9A-F]*\).*/\1/p')
host_sand=$(echo "$host_line" | sed -n 's/.*sand=\([0-9]*\).*/\1/p')
host_hash=$(echo "$host_line" | sed -n 's/.*thash=\([0-9A-F]*\).*/\1/p')
if [ -n "$client_hash" ] && [ -n "$host_hash" ] && \
    [ "$client_hash" = "$host_hash" ]; then
  echo "  [OK] client terrain still tracks the host after the key (tick $client_tick, sand=$client_sand)"
else
  echo "  [FAIL] client terrain diverged after the key (tick $client_tick: host sand=$host_sand hash=$host_hash, client sand=$client_sand hash=$client_hash)"
  fail=1
fi
rm -f "$KEYHOST" "$KEYCLIENT"

# Amoeba "too big" -> boulders: a colony that grows to the limit turns into
# boulders, which can push a cave past 255 rocks. The snapshot entity counts
# used to be uint8, so the client truncated the list, desynchronised and
# read the rest of the stream as garbage gems/creatures ("turns into empty
# space") and then churned objects every tick until it hung.
AMOEBA_PORT=$((PORT + 4))
AMOEBAHOST=$(mktemp)
AMOEBACLIENT=$(mktemp)
ROCKRUN_NET_DIAG=1 ROCKRUN_NET_AMOEBA_GROW=200 ROCKRUN_NET_AMOEBA=240 \
  ./rockrun -c test.ini --no-sound --host "$AMOEBA_PORT" > "$AMOEBAHOST" 2>&1 &
AMOEBA_PID=$!
wait_for_log "$AMOEBAHOST" "Net: hosting on port" && sleep 1
ROCKRUN_NET_DIAG=1 timeout $CLIENT_RUN \
  ./rockrun -c test.ini --no-sound --connect "127.0.0.1:$AMOEBA_PORT" > "$AMOEBACLIENT" 2>&1
kill "$AMOEBA_PID" 2>/dev/null
host_b=$(grep -a "NETDIAG host" "$AMOEBAHOST" | tail -1 | sed -n 's/.*boulders=\([0-9]*\).*/\1/p')
client_b=$(grep -a "client snapshots=" "$AMOEBACLIENT" | tail -1 | sed -n 's/.*boulders=\([0-9]*\).*/\1/p')
if [ -n "$host_b" ] && [ -n "$client_b" ] && [ "$host_b" = "$client_b" ] && \
    [ "$host_b" -gt 255 ]; then
  echo "  [OK] amoeba->boulder overshoot replicated ($client_b boulders)"
else
  echo "  [FAIL] amoeba->boulder overshoot lost track (host=$host_b client=$client_b)"
  tail -3 "$AMOEBACLIENT"
  fail=1
fi
if grep -aqi "exception" "$AMOEBACLIENT"; then
  echo "  [FAIL] client raised an exception during the amoeba conversion"
  fail=1
else
  echo "  [OK] client survived the amoeba conversion (no hang, no exception)"
fi
rm -f "$AMOEBAHOST" "$AMOEBACLIENT"

# Client-side prediction must keep the local hero in step with the host
# even under latency: no hard snaps and a small residual error. With
# ROCKRUN_NET_LAG the input and snapshot streams are each delayed, so any
# drift shows up as corrections.
PRED_PORT=$((PORT + 5))
PREDHOST=$(mktemp)
PREDCLIENT=$(mktemp)
ROCKRUN_NET_WALK=1 ROCKRUN_NET_LAG=6 ./rockrun -c test.ini --no-sound --host "$PRED_PORT" > "$PREDHOST" 2>&1 &
PRED_PID=$!
wait_for_log "$PREDHOST" "Net: hosting on port" && sleep 1
ROCKRUN_NET_DIAG=1 ROCKRUN_NET_LAG=6 timeout $CLIENT_RUN \
  ./rockrun -c test.ini --no-sound --connect "127.0.0.1:$PRED_PORT" > "$PREDCLIENT" 2>&1
kill "$PRED_PID" 2>/dev/null
pred_snap=$(grep -a "client snapshots=" "$PREDCLIENT" | sed -n 's/.*predSnap=\([0-9]*\).*/\1/p' | tail -1)
pred_err=$(grep -a "client snapshots=" "$PREDCLIENT" | sed -n 's/.*predMaxErr=\([0-9]*\).*/\1/p' | tail -1)
pred_corr=$(grep -a "client snapshots=" "$PREDCLIENT" | sed -n 's/.*predCorr=\([0-9]*\).*/\1/p' | tail -1)
if [ -n "$pred_snap" ] && [ "$pred_snap" -eq 0 ] && [ -n "$pred_err" ] && \
    [ "$pred_err" -lt 16 ]; then
  echo "  [OK] prediction held under 12-tick latency (snaps=$pred_snap, maxErr=$pred_err, corrections=$pred_corr)"
else
  echo "  [FAIL] prediction drifted under latency (snaps=$pred_snap maxErr=$pred_err)"
  tail -3 "$PREDCLIENT"
  fail=1
fi
rm -f "$PREDHOST" "$PREDCLIENT"

if [ "$fail" -ne 0 ]; then
  echo
  echo "--- host log tail"
  tail -20 "$HOSTLOG"
  echo "--- client log tail"
  tail -20 "$CLIENTLOG"
  exit 1
fi
echo "Network loopback checks passed"
