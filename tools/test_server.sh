#!/bin/bash
# Dedicated (headless) party server smoke test.
#
# Needs the headless build in build/server/rockrun (nimble build_server).
# Starts a party server, checks it waits with no heroes and a generated
# 4-character token, joins with a wrong token (must be refused), joins with
# the right token (must get slot 0 and see the cave), then leaves and
# checks the server went back to waiting with a fresh token.
#
# Usage: tools/test_server.sh [PORT]
set -u

PORT="${1:-19800}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 1

SERVER_DIR="$ROOT/build/server"
if [ ! -x "$SERVER_DIR/rockrun" ]; then
  echo "No headless server build at $SERVER_DIR/rockrun"
  echo "Build it first: nimble build_server"
  exit 1
fi

SRVLOG=$(mktemp)
CLILOG=$(mktemp)
BADLOG=$(mktemp)
cleanup() {
  kill "$SRV_PID" 2>/dev/null
  rm -f "$SRVLOG" "$CLILOG" "$BADLOG"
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

# A headless server must not need a display at all.
(cd "$SERVER_DIR" && unset DISPLAY WAYLAND_DISPLAY && \
  ROCKRUN_NET_DIAG=1 ./rockrun -c test.ini --no-sound --server "$PORT" > "$SRVLOG" 2>&1) &
SRV_PID=$!
sleep 4

grep -aq "dedicated server on port $PORT" "$SRVLOG"; check $? "server started without a display"
if grep -aqE "dedicated server on port $PORT token [A-Z0-9]{4}" "$SRVLOG"; then
  echo "  [OK] server generated a 4-character party token"
else
  echo "  [FAIL] no 4-character party token in the server log"
  fail=1
fi

# While waiting the cave must hold no heroes.
if grep -aq "heroes=0" "$SRVLOG"; then
  echo "  [OK] server waits with no heroes until someone joins"
else
  echo "  [FAIL] server spawned heroes before anyone joined"
  fail=1
fi

TOKEN=$(grep -a "dedicated server on port $PORT token" "$SRVLOG" | head -1 |
  sed 's/.*token //' | tr -d '\r')

# A wrong token must be refused.
timeout 8 ./rockrun -c test.ini --no-sound --connect "127.0.0.1:$PORT" --token ZZZZ \
  > "$BADLOG" 2>&1
if grep -aq "rejected join with wrong token" "$SRVLOG"; then
  echo "  [OK] wrong token refused"
else
  echo "  [FAIL] server did not refuse a wrong token"
  fail=1
fi

# The right token must get in, as slot 0 (the server has no local player).
ROCKRUN_NET_DIAG=1 ROCKRUN_NET_QUIT=300 timeout 14 \
  ./rockrun -c test.ini --no-sound --connect "127.0.0.1:$PORT" --token "$TOKEN" \
  > "$CLILOG" 2>&1
grep -aq "client snapshots=" "$CLILOG"; check $? "client with the token received snapshots"
grep -aq "slot=0" "$CLILOG"; check $? "first client gets slot 0 (no local player on the server)"
grep -aq "heroObjs=0=obj" "$CLILOG"; check $? "the client's hero exists in the cave"

# After the client quit the server must go back to waiting, with a new token.
sleep 3
if grep -aq "party over" "$SRVLOG"; then
  echo "  [OK] server resets for the next party"
else
  echo "  [FAIL] server did not reset after the last client left"
  fail=1
fi
NEWTOKEN=$(grep -a "party over" "$SRVLOG" | head -1 | sed 's/.*token //')
if [ -n "$NEWTOKEN" ] && [ "$NEWTOKEN" != "$TOKEN" ]; then
  echo "  [OK] next party gets a fresh token ($TOKEN -> $NEWTOKEN)"
else
  echo "  [FAIL] the token did not change after the party ended"
  fail=1
fi
if grep -a "NETDIAG host" "$SRVLOG" | tail -1 | grep -q "heroes=0"; then
  echo "  [OK] server is empty again after the party"
else
  echo "  [FAIL] server still has heroes after the party"
  fail=1
fi

if [ "$fail" -ne 0 ]; then
  echo
  echo "--- server log tail"
  tail -12 "$SRVLOG"
  echo "--- client log tail"
  tail -8 "$CLILOG"
  exit 1
fi
echo "Dedicated server checks passed"
