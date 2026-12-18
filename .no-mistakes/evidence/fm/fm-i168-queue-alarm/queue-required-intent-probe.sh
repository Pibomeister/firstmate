#!/usr/bin/env bash
set -u
ROOT='{run-worktree}'
QUEUE="$ROOT/bin/fm-test-queue.sh"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/fm-queue-intent.XXXXXX") || exit 1
wrapper='' child='' wrapper_start='' child_start=''
pid_start() { TZ=UTC LC_ALL=C ps -p "$1" -o lstart= 2>/dev/null | sed 's/^[[:space:]]*//; s/[[:space:]]*$//'; }
kill_verified() {
  local pid=${1:-} start=${2:-} now
  [ -n "$pid" ] || return 0
  now=$(pid_start "$pid")
  [ -n "$now" ] && [ "$now" = "$start" ] && kill -KILL "$pid" 2>/dev/null || :
}
cleanup() {
  kill_verified "$wrapper" "$wrapper_start"
  kill_verified "$child" "$child_start"
  [ -z "$wrapper" ] || wait "$wrapper" 2>/dev/null || :
  rm -rf "$TMP"
}
trap cleanup EXIT
new_case() {
  kill_verified "$wrapper" "$wrapper_start"
  kill_verified "$child" "$child_start"
  [ -z "$wrapper" ] || wait "$wrapper" 2>/dev/null || :
  wrapper='' child='' wrapper_start='' child_start=''
  CASE="$TMP/$1"
  mkdir -p "$CASE/spool"
  echo 1 > "$CASE/load"
  export FM_TEST_QUEUE_DIR="$CASE/spool"
  export FM_TEST_QUEUE_LOAD_FILE="$CASE/load"
  export FM_TEST_QUEUE_POLL=0.1
  export FM_TEST_SEAM=1
  export FM_TEST_QUEUE_REMOTE_DISABLE=1
  unset FM_TEST_QUEUE_HELD
}
wait_file() {
  local f=$1 i=0
  while [ ! -s "$f" ]; do
    i=$((i + 1))
    [ "$i" -lt 200 ] || return 1
    sleep 0.05
  done
}
start_sleep() {
  bash "$QUEUE" run --label "$1" -- sleep 30 >"$CASE/$1.out" 2>"$CASE/$1.err" &
  wrapper=$!
  wrapper_start=$(pid_start "$wrapper")
  wait_file "$FM_TEST_QUEUE_DIR/tickets/0000000001" || return 1
  local i=0
  while ! grep -Eq '^child_pid=[0-9]+$' "$FM_TEST_QUEUE_DIR/tickets/0000000001"; do
    i=$((i + 1))
    [ "$i" -lt 200 ] || return 1
    sleep 0.05
  done
  child=$(awk -F= '$1 == "child_pid" { print $2 }' "$FM_TEST_QUEUE_DIR/tickets/0000000001")
  child_start=$(pid_start "$child")
}
wait_gone() {
  local pid=$1 start=$2 i=0
  while [ "$(pid_start "$pid")" = "$start" ] && [ -n "$start" ]; do
    i=$((i + 1))
    [ "$i" -lt 200 ] || return 1
    sleep 0.05
  done
}

printf '%s\n' '=== required short lease: serve_ttl_secs=2, grace=1 ==='
new_case lease
printf 'slots=1\nload_ceiling=100000\nserve_ttl_secs=2\nserve_ttl_grace_secs=1\n' > "$FM_TEST_QUEUE_DIR/config"
bash "$QUEUE" run --label lease -- sleep 8 >"$CASE/lease.out" 2>"$CASE/lease.err"
rc=$?
printf 'exit=%s\nstderr:\n' "$rc"
cat "$CASE/lease.err"
if [ "$rc" -ne 125 ] && ! grep -Fq 'unknown key' "$CASE/lease.err"; then
  printf '%s\n' 'OBSERVED: lease configuration was accepted and the served command returned.'
else
  printf '%s\n' 'FAIL: the required lease configuration was rejected before the command ran.'
fi

printf '%s\n' '=== required status reclaim of a dead served holder ==='
new_case dead-status
start_sleep dead-holder || printf '%s\n' 'setup failed: served holder did not start'
kill_verified "$wrapper" "$wrapper_start"
wait "$wrapper" 2>/dev/null || :
kill_verified "$child" "$child_start"
wait_gone "$child" "$child_start" || printf '%s\n' 'setup warning: child identity remains visible'
status=$(bash "$QUEUE" status 2>"$CASE/status.err")
rc=$?
printf 'status exit=%s\n%s\n' "$rc" "$status"
if [ ! -e "$FM_TEST_QUEUE_DIR/tickets/0000000001" ]; then
  printf '%s\n' 'OBSERVED: status reclaimed the dead ticket without another run.'
else
  printf '%s\n' 'FAIL: status left the dead ticket in the private spool.'
fi

printf '%s\n' '=== required stale-live report, without signalling the surviving child ==='
new_case stale-live
start_sleep stale-holder || printf '%s\n' 'setup failed: served holder did not start'
kill_verified "$wrapper" "$wrapper_start"
wait "$wrapper" 2>/dev/null || :
now=$(date +%s)
ticket="$FM_TEST_QUEUE_DIR/tickets/0000000001"
awk -v s=$((now - 14401)) 'BEGIN { done=0 } /^served=/ { print "served=" s; done=1; next } { print } END { if (!done) print "served=" s }' "$ticket" > "$ticket.backdate"
mv "$ticket.backdate" "$ticket"
status=$(bash "$QUEUE" status 2>"$CASE/status.err")
rc=$?
printf 'status exit=%s\n%s\n' "$rc" "$status"
if kill -0 "$child" 2>/dev/null; then
  printf '%s\n' 'OBSERVED: the surviving child was not signalled.'
else
  printf '%s\n' 'FAIL: the surviving child is gone.'
fi
if printf '%s\n' "$status" | grep -Eq '(^|[[:space:]=])stale-live([[:space:]]|$)'; then
  printf '%s\n' 'OBSERVED: status reported stale-live.'
else
  printf '%s\n' 'FAIL: status did not report the past-lease survivor as stale-live.'
fi
kill_verified "$child" "$child_start"
child='' child_start=''
printf '%s\n' '=== probes complete ==='
