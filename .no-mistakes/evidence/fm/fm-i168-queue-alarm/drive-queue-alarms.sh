#!/usr/bin/env bash
set -u
ROOT=${ROOT:?set ROOT to the run worktree}
QUEUE="$ROOT/bin/fm-test-queue.sh"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/fm-i168-live.XXXXXXXX") || exit 1
PIDS=""
CURRENT_CASE=""

cleanup_all() {
  local d r p ticket child
  for d in "$TMP"/*; do
    [ -d "$d" ] || continue
    for r in "$d"/release-*; do
      [ -e "$r" ] || : > "$r"
    done
  done
  sleep 0.3
  for p in $PIDS; do
    kill -KILL "$p" 2>/dev/null || true
  done
  for ticket in "$TMP"/*/spool/tickets/[0-9]*; do
    [ -f "$ticket" ] || continue
    child=$(awk -F= '$1 == "child_pid" { print $2 }' "$ticket")
    case "$child" in ''|*[!0-9]*) ;; *) kill -KILL "$child" 2>/dev/null || true ;; esac
  done
  rm -rf "$TMP"
}
trap cleanup_all EXIT

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

new_case() {
  CURRENT_CASE=$1
  CASE="$TMP/$1"
  mkdir -p "$CASE/spool"
  echo 1 > "$CASE/load"
  export FM_TEST_QUEUE_DIR="$CASE/spool"
  export FM_TEST_QUEUE_LOAD_FILE="$CASE/load"
  export FM_TEST_QUEUE_POLL=0.1
  export FM_TEST_SEAM=1
  export FM_TEST_QUEUE_REMOTE_DISABLE=1
  unset FM_TEST_QUEUE_HELD
  printf '\n===== %s =====\n' "$1"
}

q() { bash "$QUEUE" "$@"; }

start_held() {
  local label=$1
  bash "$QUEUE" run --label "$label" -- sh -c ': > "$1/started-$2"; while [ ! -e "$1/release-$2" ]; do sleep 0.05; done; printf "%s\n" "$2" >> "$1/order"' _ "$CASE" "$label" 2>>"$CASE/stderr" &
  HELD_PID=$!
  PIDS="$PIDS $HELD_PID"
}

release() { : > "$CASE/release-$1"; }

wait_until() {
  local what=$1 i=0
  shift
  while ! "$@"; do
    i=$((i + 1))
    [ "$i" -lt 200 ] || fail "timed out waiting for $what"
    sleep 0.05
  done
}

file_exists() { [ -e "$1" ]; }
alarm_has() { [ -f "$FM_TEST_QUEUE_DIR/alarms" ] && grep -q "$1" "$FM_TEST_QUEUE_DIR/alarms"; }
alarm_count() {
  if [ -f "$FM_TEST_QUEUE_DIR/alarms" ]; then grep -c "$1" "$FM_TEST_QUEUE_DIR/alarms" || true; else echo 0; fi
}
ticket_served() { grep -Eq '^served=[0-9]+$' "$FM_TEST_QUEUE_DIR/tickets/$(printf '%010d' "$1")" 2>/dev/null; }
child_recorded() { grep -Eq '^child_pid=[0-9]+$' "$FM_TEST_QUEUE_DIR/tickets/$(printf '%010d' "$1")" 2>/dev/null; }
label_waiting() {
  local f
  for f in "$FM_TEST_QUEUE_DIR/tickets"/[0-9]*; do
    [ -f "$f" ] || continue
    grep -qx "label=$1" "$f" && grep -qx 'served=' "$f" && return 0
  done
  return 1
}

backdate_served() {
  local n=$1 age=$2 f="$FM_TEST_QUEUE_DIR/tickets/$(printf '%010d' "$1")" now tmp
  now=$(date +%s)
  tmp="$f.live-backdate.$$"
  awk -v s=$((now - age)) 'BEGIN { done=0 } /^served=/ { print "served=" s; done=1; next } { print } END { if (!done) print "served=" s }' "$f" > "$tmp" && mv -f "$tmp" "$f" || fail "could not backdate ticket $n"
}

show_alarm_state() {
  if [ -s "$FM_TEST_QUEUE_DIR/alarms" ]; then
    cat "$FM_TEST_QUEUE_DIR/alarms"
  else
    echo '<no open alarms>'
  fi
}

# Scenario 1: status observes the 45-minute threshold once and never stops the job.
new_case long-holder
printf 'slots=1\n' > "$FM_TEST_QUEUE_DIR/config"
start_held sleeper
HOLDER=$HELD_PID
wait_until 'sleeper served' ticket_served 1
wait_until 'sleeper child recorded' child_recorded 1
backdate_served 1 2600
q status > "$CASE/below.out" 2> "$CASE/below.err" || fail 'status below threshold'
if alarm_has 'long-holder'; then fail 'holder below 45 minutes alarmed'; fi
backdate_served 1 2701
q status > "$CASE/first.out" 2> "$CASE/first.err" || fail 'first threshold status'
[ "$(alarm_count 'long-holder')" = 1 ] || fail 'first status did not persist exactly one long-holder alarm'
awk 'NR == 1 && $1 == "test-queue:" { next } NR == 2 && /^serving / { next } NR == 3 && /^fm-test-queue: alarm long-holder / { ok=1 } END { exit !ok }' "$CASE/first.out" || fail 'status output order was not summary, ticket, alarm'
ln "$FM_TEST_QUEUE_DIR/alarms" "$CASE/alarm-inode"
q status > "$CASE/second.out" 2> "$CASE/second.err" || fail 'second threshold status'
[ "$CASE/alarm-inode" -ef "$FM_TEST_QUEUE_DIR/alarms" ] || fail 'unchanged alarm file was replaced'
[ "$(alarm_count 'long-holder')" = 1 ] || fail 'second status duplicated the alarm'
[ ! -s "$CASE/second.err" ] || fail 'second status announced the same incident again'
kill -0 "$HOLDER" 2>/dev/null || fail 'long-holder alarm killed the wrapper'
ticket_served 1 || fail 'long holder did not remain served'
MODE=$(stat -c %a "$FM_TEST_QUEUE_DIR/alarms" 2>/dev/null || stat -f %Lp "$FM_TEST_QUEUE_DIR/alarms")
[ "$MODE" = 600 ] || fail "alarm mode was $MODE rather than 600"
printf '%s\n' '-- below-threshold status --'; cat "$CASE/below.out"
printf '%s\n' '-- first threshold status (stdout) --'; cat "$CASE/first.out"
printf '%s\n' '-- first threshold announcement (stderr) --'; cat "$CASE/first.err"
printf '%s\n' '-- persisted alarm after repeated status --'; show_alarm_state
printf 'unchanged alarm inode preserved: yes; mode: %s; second stderr bytes: %s\n' "$MODE" "$(wc -c < "$CASE/second.err" | tr -d ' ')"
ps -p "$HOLDER" -o pid=,stat=,etime=,command= || fail 'holder process missing after alarm'
release sleeper
wait "$HOLDER" || fail 'holder exited nonzero after release'
q status > "$CASE/finished.out" 2> "$CASE/finished.err" || fail 'status after holder completion'
[ "$(alarm_count 'long-holder')" = 0 ] || fail 'completed holder retained an alarm'
printf '%s\n' '-- status after holder completion --'; cat "$CASE/finished.out"
printf '%s\n' '-- alarms after holder completion --'; show_alarm_state

# Scenario 2: admission, without an intervening status call, announces the old holder.
new_case admission-long-holder
printf 'slots=1\n' > "$FM_TEST_QUEUE_DIR/config"
start_held holder
HOLDER=$HELD_PID
wait_until 'holder served' ticket_served 1
wait_until 'holder child recorded' child_recorded 1
backdate_served 1 2701
rm -f "$FM_TEST_QUEUE_DIR/alarms" "$CASE/stderr"
start_held waiter
WAITER=$HELD_PID
wait_until 'admission long-holder alarm' alarm_has 'long-holder ticket=1'
sleep 0.4
[ "$(alarm_count 'long-holder')" = 1 ] || fail 'admission duplicated long-holder alarm'
[ "$(grep -c 'long-holder ticket=1' "$CASE/stderr")" = 1 ] || fail 'waiter did not announce exactly one long-holder alarm'
kill -0 "$HOLDER" 2>/dev/null || fail 'admission alarm killed the holder'
printf '%s\n' '-- waiter stderr from admission observation --'; cat "$CASE/stderr"
printf '%s\n' '-- alarm spool from admission observation --'; show_alarm_state
ps -p "$HOLDER" -o pid=,stat=,etime=,command= || fail 'holder missing after admission alarm'
release holder
wait "$HOLDER" || fail 'admission holder failed'
wait_until 'waiter served after holder release' ticket_served 2
release waiter
wait "$WAITER" || fail 'admission waiter failed'

# Scenarios 3 and 4: saturation needs all old slots plus a waiter, successive incidents warn, and cleanup prunes.
new_case saturation
printf 'slots=2\n' > "$FM_TEST_QUEUE_DIR/config"
start_held A; A=$HELD_PID
wait_until 'A served' ticket_served 1
wait_until 'A child recorded' child_recorded 1
start_held B; B=$HELD_PID
wait_until 'B served' ticket_served 2
wait_until 'B child recorded' child_recorded 2
backdate_served 1 1801
backdate_served 2 1801
q status > "$CASE/no-waiter.out" 2> "$CASE/no-waiter.err" || fail 'status without waiter'
if alarm_has 'saturated'; then fail 'saturation alarmed without a waiter'; fi
start_held W; W=$HELD_PID
wait_until 'first saturation alarm' alarm_has 'saturated slots=2'
sleep 0.4
[ "$(alarm_count 'saturated')" = 1 ] || fail 'open saturation incident duplicated'
kill -0 "$A" 2>/dev/null || fail 'saturation alarm killed A'
kill -0 "$B" 2>/dev/null || fail 'saturation alarm killed B'
printf '%s\n' '-- status with two old slots and no waiter --'; cat "$CASE/no-waiter.out"
printf '%s\n' '-- first saturation alarm --'; show_alarm_state
printf '%s\n' '-- waiter stderr --'; cat "$CASE/stderr"
kill -TERM "$W"
wait "$W"; RC=$?
[ "$RC" = 143 ] || fail "terminated waiter returned $RC rather than 143"
[ "$(alarm_count 'saturated')" = 0 ] || fail 'terminated last waiter left saturation open'
printf '%s\n' '-- alarms after last waiter terminated --'; show_alarm_state
q run --max-wait-secs 1 -- sh -c ': > "$1/timeout-ran"' _ "$CASE" > "$CASE/timeout.out" 2> "$CASE/timeout.err"; RC=$?
[ "$RC" = 125 ] || fail "replacement timed-out waiter returned $RC rather than 125"
[ ! -e "$CASE/timeout-ran" ] || fail 'timed-out replacement ran its workload'
[ "$(grep -c '^fm-test-queue: alarm saturated slots=2 waiting=1$' "$CASE/timeout.err")" = 1 ] || fail 'successive saturation incident was not announced exactly once'
[ "$(alarm_count 'saturated')" = 0 ] || fail 'timed-out last waiter left saturation open'
printf '%s\n' '-- successive waiter timeout stderr --'; cat "$CASE/timeout.err"
printf '%s\n' '-- alarms after replacement timeout --'; show_alarm_state
start_held replacement; W=$HELD_PID
wait_until 'third saturation observation' alarm_has 'saturated slots=2'
release A
wait "$A" || fail 'holder A failed'
wait_until 'saturation pruned after slot freed' sh -c '! grep -q saturated "$1/alarms" 2>/dev/null' _ "$FM_TEST_QUEUE_DIR"
kill -0 "$B" 2>/dev/null || fail 'other holder did not survive pruning'
printf '%s\n' '-- alarms after one slot freed --'; show_alarm_state
release B
release replacement
wait "$B" || fail 'holder B failed'
wait "$W" || fail 'replacement waiter failed'

new_case saturation-partial
printf 'slots=3\n' > "$FM_TEST_QUEUE_DIR/config"
start_held A; A=$HELD_PID
wait_until 'partial A served' ticket_served 1
start_held B; B=$HELD_PID
wait_until 'partial B served' ticket_served 2
start_held C; C=$HELD_PID
wait_until 'partial C served' ticket_served 3
backdate_served 1 1801
backdate_served 2 1801
start_held W; W=$HELD_PID
wait_until 'partial waiter present' label_waiting W
sleep 0.4
q status > "$CASE/status.out" 2> "$CASE/status.err" || fail 'partial saturation status'
if alarm_has 'saturated'; then fail 'two old holders in three slots caused saturation'; fi
printf '%s\n' '-- two of three slots old, with waiter --'; cat "$CASE/status.out"
printf '%s\n' '-- partial-slot alarm state --'; show_alarm_state
release A; release B; release C; release W
wait "$A" || fail 'partial A failed'
wait "$B" || fail 'partial B failed'
wait "$C" || fail 'partial C failed'
wait "$W" || fail 'partial waiter failed'

# Scenario 5: status stays readable without a lock; cleanup serializes the first alarm.
new_case busy-lock
start_held sleeper; HOLDER=$HELD_PID
wait_until 'busy-lock sleeper started' file_exists "$CASE/started-sleeper"
wait_until 'busy-lock child recorded' child_recorded 1
backdate_served 1 2701
mkdir "$CASE/fakebin"
printf '#!/bin/sh\nexit 1\n' > "$CASE/fakebin/mktemp"
chmod +x "$CASE/fakebin/mktemp"
PATH="$CASE/fakebin:$PATH" q status > "$CASE/no-lock.out" 2> "$CASE/no-lock.err" || fail 'status failed when lock creation was unavailable'
grep -q '^serving ticket=1 ' "$CASE/no-lock.out" || fail 'status omitted holder when lock creation failed'
[ ! -e "$FM_TEST_QUEUE_DIR/alarms" ] || fail 'status wrote an alarm without lock creation'
mkdir "$FM_TEST_QUEUE_DIR/lock" || fail 'could not create busy lock'
printf '%s %s\n' "$$" "$(TZ=UTC LC_ALL=C ps -p "$$" -o lstart= | sed 's/^ *//;s/ *$//')" > "$FM_TEST_QUEUE_DIR/lock/owner"
q status > "$CASE/busy.out" 2> "$CASE/busy.err" || fail 'status failed with a live busy lock'
grep -q '^serving ticket=1 ' "$CASE/busy.out" || fail 'status omitted holder with busy lock'
[ ! -e "$FM_TEST_QUEUE_DIR/alarms" ] || fail 'status wrote an alarm with busy lock'
printf '%s\n' '-- status when lock creation fails --'; cat "$CASE/no-lock.out"
printf '%s\n' '-- status while another owner holds the lock --'; cat "$CASE/busy.out"
release sleeper
wait_until 'busy-lock workload ended' file_exists "$CASE/order"
sleep 0.5
[ -f "$FM_TEST_QUEUE_DIR/tickets/0000000001" ] || fail 'cleanup removed ticket before it could reconcile alarms'
(umask 077; echo 'fm-test-queue: alarm long-holder ticket=1 age=2701' > "$FM_TEST_QUEUE_DIR/alarms")
printf '%s\n' '-- ticket and first alarm while cleanup waits for lock --'
grep -E '^(pid|served|label)=' "$FM_TEST_QUEUE_DIR/tickets/0000000001"
show_alarm_state
rm -f "$FM_TEST_QUEUE_DIR/lock/owner"
rmdir "$FM_TEST_QUEUE_DIR/lock"
wait "$HOLDER" || fail 'busy-lock holder exited nonzero'
[ ! -e "$FM_TEST_QUEUE_DIR/tickets/0000000001" ] || fail 'cleanup left completed ticket'
[ "$(alarm_count 'long-holder')" = 0 ] || fail 'cleanup left first alarm stale'
printf '%s\n' '-- alarms after cleanup acquired the lock --'; show_alarm_state

# Scenario 6: the final served-time clock read is covered by the admission deadline.
new_case admission-deadline
printf 'slots=1\n' > "$FM_TEST_QUEUE_DIR/config"
REAL_DATE=$(command -v date)
mkdir "$CASE/fakebin"
cat > "$CASE/fakebin/date" <<'SH'
#!/bin/sh
n=$(( $(cat "$DATE_CASE/date-calls" 2>/dev/null || echo 0) + 1 ))
echo "$n" > "$DATE_CASE/date-calls"
if [ "$n" -eq 4 ]; then
  : > "$DATE_CASE/delayed"
  sleep 3
fi
exec "$REAL_DATE" "$@"
SH
chmod +x "$CASE/fakebin/date"
DATE_CASE=$CASE REAL_DATE=$REAL_DATE PATH="$CASE/fakebin:$PATH" q run --label slow-admit --max-wait-secs 1 -- sh -c ': > "$1/slow-admit-ran"' _ "$CASE" > "$CASE/run.out" 2> "$CASE/run.err"; RC=$?
[ "$RC" = 125 ] || fail "slow admission returned $RC rather than 125"
[ -e "$CASE/delayed" ] || fail 'served-time delay was not reached'
[ ! -e "$CASE/slow-admit-ran" ] || fail 'expired admission ran its workload'
grep -q 'waited 1s (--max-wait-secs) without being served' "$CASE/run.err" || fail 'expired admission lacked timeout diagnostic'
q status > "$CASE/status.out" 2> "$CASE/status.err" || fail 'status after slow admission'
grep -q 'serving=0 waiting=0' "$CASE/status.out" || fail 'expired admission left a ticket'
printf '%s\n' '-- delayed served-time admission stderr --'; cat "$CASE/run.err"
printf 'date calls: %s; delay reached: yes; workload marker absent: yes\n' "$(cat "$CASE/date-calls")"
printf '%s\n' '-- queue after expired admission --'; cat "$CASE/status.out"

printf '\nALL LIVE QUEUE-ALARM SCENARIOS PASSED\n'
