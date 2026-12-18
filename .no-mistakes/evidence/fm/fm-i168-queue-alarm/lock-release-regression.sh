#!/usr/bin/env bash
set -u

QUEUE=${1:?queue script path required}
TMP=$(mktemp -d "${TMPDIR:-/tmp}/fm-queue-lock-regression.XXXXXX") || exit 2
HOLDER=""
RELEASE="$TMP/release"

cleanup_driver() {
  if [ -n "$HOLDER" ] && kill -0 "$HOLDER" 2>/dev/null; then
    : > "$RELEASE"
    for _ in 1 2 3 4 5 6 7 8 9 10; do
      kill -0 "$HOLDER" 2>/dev/null || break
      sleep 0.1
    done
    kill -TERM "$HOLDER" 2>/dev/null || true
    wait "$HOLDER" 2>/dev/null || true
  fi
  rm -rf "$TMP"
}
trap cleanup_driver EXIT

export FM_TEST_QUEUE_DIR="$TMP/spool"
export FM_TEST_QUEUE_LOAD_FILE="$TMP/load"
export FM_TEST_QUEUE_POLL=0.05
export FM_TEST_QUEUE_REMOTE_DISABLE=1
export FM_TEST_SEAM=1
mkdir -p "$FM_TEST_QUEUE_DIR"
printf 'slots=1\n' > "$FM_TEST_QUEUE_DIR/config"
printf '1\n' > "$FM_TEST_QUEUE_LOAD_FILE"

bash "$QUEUE" run --label lock-regression -- sh -c '
  : > "$1/started"
  while [ ! -e "$1/release" ]; do sleep 0.05; done
' _ "$TMP" >"$TMP/holder.out" 2>"$TMP/holder.err" &
HOLDER=$!

for _ in $(seq 1 150); do
  [ -f "$TMP/started" ] && [ -f "$FM_TEST_QUEUE_DIR/tickets/0000000001" ] && break
  sleep 0.1
done
if [ ! -f "$TMP/started" ]; then
  printf 'RESULT: ERROR holder did not start\n'
  exit 2
fi

TICKET="$FM_TEST_QUEUE_DIR/tickets/0000000001"
NOW=$(date +%s)
SERVED=$((NOW - 2701))
TMP_TICKET="$TICKET.backdate"
awk -v served="$SERVED" '
  BEGIN { done = 0 }
  /^served=/ { print "served=" served; done = 1; next }
  { print }
  END { if (!done) print "served=" served }
' "$TICKET" > "$TMP_TICKET" && mv "$TMP_TICKET" "$TICKET"

STATUS=$(bash "$QUEUE" status 2>"$TMP/status.err") || {
  printf 'RESULT: ERROR status failed\n'
  exit 2
}
printf '%s\n' "$STATUS" | grep -F 'fm-test-queue: alarm long-holder ticket=1 ' >/dev/null || {
  printf 'RESULT: ERROR long-holder alarm was not emitted\n'
  exit 2
}
printf 'OBSERVED: %s\n' "$STATUS" | grep -F 'fm-test-queue: alarm long-holder ticket=1 '

: > "$RELEASE"
wait "$HOLDER"
RC=$?
HOLDER=""
printf 'OBSERVED: holder exit=%s\n' "$RC"
[ "$RC" -eq 0 ] || {
  printf 'RESULT: ERROR holder failed\n'
  exit 2
}

if [ -d "$FM_TEST_QUEUE_DIR/lock" ]; then
  printf 'RESULT: FAIL lock-left owner=%s\n' "$(tr '\n' ' ' < "$FM_TEST_QUEUE_DIR/lock/owner" 2>/dev/null)"
  exit 1
fi
printf 'OBSERVED: lock directory absent immediately after cleanup\n'

[ ! -e "$TICKET" ] || {
  printf 'RESULT: ERROR ticket remained after cleanup\n'
  exit 2
}
printf 'OBSERVED: finished ticket removed\n'
if [ -s "$FM_TEST_QUEUE_DIR/alarms" ]; then
  printf 'RESULT: ERROR finished alarm remained\n'
  exit 2
fi
printf 'OBSERVED: finished alarm pruned\n'

bash "$QUEUE" run --label next-run -- true >"$TMP/next.out" 2>"$TMP/next.err" || {
  printf 'RESULT: ERROR next run failed\n'
  exit 2
}
[ ! -d "$FM_TEST_QUEUE_DIR/lock" ] || {
  printf 'RESULT: ERROR next run left the lock\n'
  exit 2
}
printf 'OBSERVED: next run completed and released its lock\n'
printf 'RESULT: PASS cleanup released lock after alarm pruning\n'
