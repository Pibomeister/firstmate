#!/usr/bin/env bash
# Behavioral coverage for per-home summary publication through the real
# producer, writer, watcher-carried status trigger, and snapshot ledger consumer.
# Optional arguments select the test functions below.
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

WRITER="$ROOT/bin/fm-home-summary-refresh.sh"
SNAPSHOT="$ROOT/bin/fm-fleet-snapshot.sh"
WATCH="$ROOT/bin/fm-watch.sh"
TMP_ROOT=$(fm_test_tmproot fm-home-summary-refresh)
HOME_DIR="$TMP_ROOT/mate-home"
CADENCE_HOME="$TMP_ROOT/cadence-home"
PARENT_HOME="$TMP_ROOT/parent-home"
LARGE_HOME="$TMP_ROOT/large-home"
STATELESS_HOME="$TMP_ROOT/stateless-home"
LARGE_CHILD_HOME="$TMP_ROOT/large-child-home"
LARGE_PARENT_HOME="$TMP_ROOT/large-parent-home"
# Parent consumers reject child homes beneath their declared code root. Keep
# that root beside the fixture homes, including when TMPDIR is in the worktree.
PARENT_CODE_ROOT="$TMP_ROOT/parent-code-root"
mkdir -p "$PARENT_CODE_ROOT"
FAKEBIN=$(fm_fakebin "$TMP_ROOT")
WATCH_PID=
SLOW_WRITER_PID=
SLOW_WORKER_PGID=
SLOW_NM_PID=
SLOW_VALIDATOR_PID=
LOCK_HOLDER_PID=

cleanup() {
  local pid
  case "$SLOW_WORKER_PGID" in
    ''|*[!0-9]*) ;;
    *) kill -KILL -- "-$SLOW_WORKER_PGID" >/dev/null 2>&1 || true ;;
  esac
  for pid in "$WATCH_PID" "$SLOW_WRITER_PID" "$SLOW_NM_PID" "$SLOW_VALIDATOR_PID" "$LOCK_HOLDER_PID"; do
    [ -n "$pid" ] || continue
    kill -KILL "$pid" >/dev/null 2>&1 || true
  done
  fm_test_cleanup
}
trap cleanup EXIT
trap 'cleanup; exit 130' INT
trap 'cleanup; exit 143' TERM

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }

# Resolve delegates before PATH interposition; command-cache warmth can mask self-delegation.
REAL_JQ=$(command -v jq)
REAL_TAIL=$(command -v tail)

if [ "${1:-}" != --backoff ]; then

cat > "$FAKEBIN/tmux" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  display-message) printf '%%1\n' ;;
  capture-pane) printf 'fixture pane\n> \n' ;;
esac
exit 0
SH
cat > "$FAKEBIN/no-mistakes" <<'SH'
#!/usr/bin/env bash
if [ -n "${FM_TEST_NM_MARKER:-}" ]; then
  printf '%s\n' "$$" > "$FM_TEST_NM_MARKER"
  sleep "${FM_TEST_NM_SLEEP:-30}"
fi
exit 0
SH
chmod +x "$FAKEBIN/tmux" "$FAKEBIN/no-mistakes"

set_summary_clock() {
  printf '%s\n' "$2" > "$1/clock.next"
  mv "$1/clock.next" "$1/clock"
}

# 0 once the watcher <pid> records <count> more completed polls in
# <home>/state/.watcher-cycle while it stays alive, 1 otherwise. A completed
# poll has run both summary launch sites, the loop-top idle check and the
# status-signal pass. Stage entries also refresh .last-watcher-beat inside one
# poll, so counting beacon changes cannot mark a poll boundary.
wait_summary_cycles() {  # <home> <pid> <count> [limit-ticks]
  local cycle_file=$1/state/.watcher-cycle pid=$2 need=$3 limit=${4:-600} start now n=0 i=0
  while [ "$n" -lt "$need" ]; do
    start=$(cat "$cycle_file" 2>/dev/null || true)
    case "$start" in ''|*[!0-9]*) start=0 ;; esac
    now=$start
    while [ "$now" -le "$start" ]; do
      kill -0 "$pid" 2>/dev/null || return 1
      [ "$i" -lt "$limit" ] || return 1
      sleep 0.1
      i=$((i + 1))
      now=$(cat "$cycle_file" 2>/dev/null || true)
      case "$now" in ''|*[!0-9]*) now=0 ;; esac
    done
    n=$((n + 1))
  done
}

assert_summary_idle_launches() {  # <jitter|failure|busy|busy-paced|busy-inherit|loaded-idle|loaded-status>
  local mode=$1 home runs hook interval jitter wanted i=0 first_beat last_beat gaps epoch busy_launches=0
  home=$TMP_ROOT/scheduler-$mode
  runs=$home/refresh-starts
  hook=$home/refresh-boundary.sh
  mkdir -p "$home/state" "$home/data" "$home/config" "$home/projects"
  printf '# Seeded Firstmate home\n' > "$home/AGENTS.md"
  printf 'scheduler\n' > "$home/.fm-secondmate-home"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"
  PATH="$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" "$WRITER" \
    || fail "could not seed the scheduler's valid summary"
  mv "$home/state/home-summary.json" "$home/seed-summary.json"
  : > "$runs"
  # Interpose only the public refresh command boundary. Successful calls
  # publish a valid seeded document quickly; failures return nonzero without
  # publication, so producer runtime cannot hide a broken launch schedule.
  cat > "$hook" <<'SH'
fm_test_refresh_boundary() {
  trap - DEBUG
  case "$0" in
    */fm-watch.sh)
      case "$FM_TEST_SUMMARY_MODE" in
        loaded-*|busy-inherit|busy-paced)
          export FM_WATCH_NOW
          read -r FM_WATCH_NOW < "$FM_HOME/clock"
          trap 'read -r FM_WATCH_NOW < "$FM_HOME/clock"' DEBUG
          ;;
      esac
      ;;
    */fm-home-summary-refresh.sh)
      if [ "${1:-}" = --best-effort ]; then
        epoch=${FM_WATCH_NOW:-$(date +%s)}
        printf '%s\n' "$epoch" >> "$FM_TEST_SUMMARY_RUNS"
        [ "$FM_TEST_SUMMARY_MODE" != failure ] || exit 1
        case "$FM_TEST_SUMMARY_MODE" in
          busy|busy-paced|busy-inherit) [ ! -e "$FM_HOME/busy" ] || exit 75 ;;
        esac
        jq --argjson epoch "$epoch" '.generated_epoch=$epoch' \
          "$FM_HOME/seed-summary.json" > "$FM_HOME/state/home-summary.next" || exit 1
        mv "$FM_HOME/state/home-summary.next" "$FM_HOME/state/home-summary.json"
        python3 - "$FM_HOME/state/home-summary.json" "$epoch" <<'PY'
import os
import sys
os.utime(sys.argv[1], (int(sys.argv[2]), int(sys.argv[2])))
PY
        exit 0
      fi
      ;;
  esac
}
# BASH_ENV loads before script arguments are installed; the first command's
# DEBUG boundary has the public script name and arguments, then disables itself.
trap 'fm_test_refresh_boundary "$@"' DEBUG
SH
  interval=30 jitter=25 wanted=2
  [ "$mode" != failure ] || { interval=6; jitter=0; wanted=3; }
  [ "$mode" != busy ] || { interval=999; jitter=0; wanted=4; : > "$home/busy"; }
  [ "$mode" != busy-paced ] || { interval=8; jitter=0; wanted=4; : > "$home/busy"; }
  if [ "$mode" = busy-inherit ]; then
    interval=60 jitter=0 wanted=1
    : > "$home/busy"
  fi
  epoch=$(date +%s)
  set_summary_clock "$home" "$epoch"
  # A previous watcher generation recorded its sixth consecutive busy exit at
  # the controlled clock's epoch: the next retry is owed only after 16 seconds
  # (one poll doubled four times, under the 60-second interval). The clock
  # stays frozen until the test moves it, so slow polls cannot end the hold.
  [ "$mode" != busy-inherit ] || printf '6 %s\n' "$epoch" > "$home/state/.home-summary-busy"
  printf '10 0.00 0.00\n' > "$home/load"
  case "$mode" in
    loaded-*)
      interval=3 jitter=0 wanted=2
      printf '300 0.00 0.00\n' > "$home/load"
      # The watcher compares this mtime with the controlled clock. A real-time
      # startup touch can be in its future and make the open-work wake due.
      fm_touch_epoch "$epoch" "$home/state/.last-heartbeat"
      ;;
  esac
  cat > "$home/crew-state.sh" <<'SH'
#!/usr/bin/env bash
printf 'state: working · source: run-step · validating (running)\n'
SH
  chmod +x "$home/crew-state.sh"
  if [ "$mode" = loaded-status ]; then
    printf 'window=fmtest:fm-summary\nkind=ship\nharness=claude\n' > "$home/state/summary.meta"
  fi
  fm_test_track_watcher_state "$home/state"
  PATH="$FAKEBIN:$PATH" BASH_ENV="$hook" \
    FM_TEST_SUMMARY_RUNS="$runs" FM_TEST_SUMMARY_MODE="$mode" \
    FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" FM_POLL=1 FM_SIGNAL_GRACE=0 \
    FM_HOME_SUMMARY_INTERVAL="$interval" FM_HOME_SUMMARY_JITTER="$jitter" \
    FM_TEST_SEAM=1 FM_WATCH_RANDOM_SEED=42 FM_HEARTBEAT_BIN=/usr/bin/true \
    FM_LOAD_FILE="$home/load" FM_CREW_STATE_BIN="$home/crew-state.sh" \
    FM_CHECK_INTERVAL=9999999 FM_HEARTBEAT=9999999 \
    "$WATCH" > "$home/watch.out" 2> "$home/watch.err" &
  WATCH_PID=$!
  while [ ! -e "$home/state/.last-watcher-beat" ] && [ "$i" -lt 300 ]; do
    sleep 0.1
    i=$((i + 1))
  done
  [ -e "$home/state/.last-watcher-beat" ] || fail "the summary scheduler watcher never polled"
  first_beat=$(python3 -c 'import os,sys; print(os.stat(sys.argv[1]).st_mtime_ns)' "$home/state/.last-watcher-beat")
  case "$mode" in
    loaded-*)
      i=0
      while [ "$(wc -l < "$runs" | tr -d ' ')" -lt 1 ] && [ "$i" -lt 600 ]; do
        kill -0 "$WATCH_PID" 2>/dev/null || break
        sleep 0.1
        i=$((i + 1))
      done
      [ -s "$runs" ] || fail "the loaded summary never made its first launch"
      set_summary_clock "$home" "$((epoch + 11))"
      [ "$mode" != loaded-status ] || printf 'working: loaded summary refresh\n' >> "$home/state/summary.status"
      # The poll in progress may have started before the clock moved, so wait
      # for it and then one whole poll that ran both launch sites at epoch+11.
      wait_summary_cycles "$home" "$WATCH_PID" 2 \
        || fail "the loaded summary watcher stopped completing polls (stdout: $(cat "$home/watch.out"); stderr: $(cat "$home/watch.err"))"
      assert_equals 1 "$(wc -l < "$runs" | tr -d ' ')" \
        "$mode refreshed before the 12-second throttled gap"
      set_summary_clock "$home" "$((epoch + 12))"
      i=0
      while [ "$(wc -l < "$runs" | tr -d ' ')" -lt 2 ] && [ "$i" -lt 600 ]; do
        kill -0 "$WATCH_PID" 2>/dev/null || break
        sleep 0.1
        i=$((i + 1))
      done
      [ "$(wc -l < "$runs" | tr -d ' ')" -ge 2 ] || fail "the loaded summary never refreshed at its due"
      # Let the poll that made the second launch finish its status pass, so
      # the calm line below arrives as a new signal and is not coalesced into
      # the signal set that already launched.
      wait_summary_cycles "$home" "$WATCH_PID" 1 \
        || fail "the loaded summary watcher stopped completing polls after its due refresh"
      printf '10 0.00 0.00\n' > "$home/load"
      if [ "$mode" = loaded-status ]; then
        set_summary_clock "$home" "$((epoch + 13))"
        printf 'working: calm summary refresh\n' >> "$home/state/summary.status"
      else
        set_summary_clock "$home" "$((epoch + 15))"
      fi
      i=0
      while [ "$(wc -l < "$runs" | tr -d ' ')" -lt 3 ] && [ "$i" -lt 600 ]; do
        kill -0 "$WATCH_PID" 2>/dev/null || break
        sleep 0.1
        i=$((i + 1))
      done
      [ "$(wc -l < "$runs" | tr -d ' ')" -ge 3 ] || fail "calm summary refreshes never resumed"
      ;;
    busy)
      i=0
      while [ "$(wc -l < "$runs" | tr -d ' ')" -lt 3 ] && [ "$i" -lt 300 ]; do
        kill -0 "$WATCH_PID" 2>/dev/null || break
        sleep 0.1
        i=$((i + 1))
      done
      [ "$(wc -l < "$runs" | tr -d ' ')" -ge 3 ] \
        || fail "a busy summary launch waited for the 999-second idle gap instead of retrying at the next poll"
      rm -f "$home/busy"
      i=0
      while [ ! -e "$home/state/home-summary.json" ] && [ "$i" -lt 300 ]; do
        kill -0 "$WATCH_PID" 2>/dev/null || break
        sleep 0.1
        i=$((i + 1))
      done
      [ -e "$home/state/home-summary.json" ] || fail "the summary never published once the other snapshot finished"
      ;;
    busy-inherit)
      wait_summary_cycles "$home" "$WATCH_PID" 6 \
        || fail "the inheriting busy watcher stopped completing polls"
      busy_launches=$(wc -l < "$runs" | tr -d ' ')
      [ "$busy_launches" -eq 0 ] \
        || fail "a watcher that inherited a busy streak launched at once: $busy_launches launches in 6 polls"
      rm -f "$home/busy"
      set_summary_clock "$home" "$((epoch + 15))"
      wait_summary_cycles "$home" "$WATCH_PID" 2 \
        || fail "the inheriting busy watcher stopped completing polls before its owed retry"
      assert_equals 0 "$(wc -l < "$runs" | tr -d ' ')" \
        "the inherited busy hold ended before its 16-second retry"
      set_summary_clock "$home" "$((epoch + 16))"
      i=0
      while [ ! -e "$home/state/home-summary.json" ] && [ "$i" -lt 400 ]; do
        kill -0 "$WATCH_PID" 2>/dev/null || break
        sleep 0.1
        i=$((i + 1))
      done
      [ -e "$home/state/home-summary.json" ] \
        || fail "the inherited busy retry never published once the other snapshot finished"
      i=0
      while [ -e "$home/state/.home-summary-busy" ] && [ "$i" -lt 100 ]; do
        sleep 0.1
        i=$((i + 1))
      done
      [ ! -e "$home/state/.home-summary-busy" ] \
        || fail "a published summary did not end the recorded busy streak"
      ;;
    busy-paced)
      i=0
      while [ ! -s "$runs" ] && [ "$i" -lt 300 ]; do
        kill -0 "$WATCH_PID" 2>/dev/null || break
        sleep 0.1
        i=$((i + 1))
      done
      [ -s "$runs" ] || fail "the paced busy summary never made its first launch"
      # Every launch in these polls exits 75, as when another collection holds
      # the home for a long time. The controlled clock moves one second per
      # completed poll, so slow fixture polls on a loaded host cannot let the
      # paced waits expire early.
      for i in 1 2 3 4 5 6 7 8 9 10 11 12; do
        wait_summary_cycles "$home" "$WATCH_PID" 1 \
          || fail "the paced busy summary watcher stopped completing polls"
        set_summary_clock "$home" "$((epoch + i))"
      done
      busy_launches=$(wc -l < "$runs" | tr -d ' ')
      rm -f "$home/busy"
      # A busy launch still in flight is reaped at this time and holds the
      # next retry for at most the 8-second interval; then move past that hold.
      set_summary_clock "$home" "$((epoch + 30))"
      wait_summary_cycles "$home" "$WATCH_PID" 2 \
        || fail "the paced busy summary watcher stopped completing polls once the other snapshot finished"
      set_summary_clock "$home" "$((epoch + 60))"
      i=0
      while [ ! -e "$home/state/home-summary.json" ] && [ "$i" -lt 300 ]; do
        kill -0 "$WATCH_PID" 2>/dev/null || break
        sleep 0.1
        i=$((i + 1))
      done
      [ -e "$home/state/home-summary.json" ] \
        || fail "a paced busy summary did not publish within the summary interval once the other snapshot finished"
      ;;
    *)
      i=0
      while [ "$(wc -l < "$runs" | tr -d ' ')" -lt "$wanted" ] && [ "$i" -lt 700 ]; do
        kill -0 "$WATCH_PID" 2>/dev/null || break
        sleep 0.1
        i=$((i + 1))
      done
      ;;
  esac
  last_beat=$(python3 -c 'import os,sys; print(os.stat(sys.argv[1]).st_mtime_ns)' "$home/state/.last-watcher-beat")
  kill "$WATCH_PID" >/dev/null 2>&1 || true
  wait "$WATCH_PID" >/dev/null 2>&1 || true
  WATCH_PID=
  [ "$(wc -l < "$runs" | tr -d ' ')" -ge "$wanted" ] || fail "only $(cat "$runs") summary launches were observed"
  [ "$last_beat" -gt "$first_beat" ] || fail "summary scheduling stopped the watcher liveness beat"
  gaps=$(awk 'NR>1 { print $1-prev } { prev=$1 }' "$runs")
  if [ "$mode" = failure ]; then
    [ ! -e "$home/state/home-summary.json" ] || fail "a failed summary refresh published a ledger"
    [ -z "$(awk 'NR>1 && $1-prev < 5 { print $1-prev } { prev=$1 }' "$runs")" ] \
      || fail "failed refreshes retried before the six-second idle gap: $gaps"
  elif [ "$mode" = busy-paced ]; then
    # Retrying at every poll would launch about 13 times in these 12 polls;
    # the paced retries (the next poll, then waits of 1, 2, 4 ... seconds,
    # capped at the 8-second interval) launch about 5 times.
    [ "$busy_launches" -ge 3 ] && [ "$busy_launches" -le 8 ] \
      || fail "consecutive busy summary exits were not paced: $busy_launches launches in 12 polls ($gaps)"
  elif [ "$mode" = jitter ]; then
    # Seed 42 shortens the first 30-second interval. The minimum allows one
    # clock-boundary second; a per-poll launch or absent jitter fails here.
    [ -z "$(awk 'NR==2 && ($1-prev < 4 || $1-prev >= 30) { print $1-prev } { prev=$1 }' "$runs")" ] \
      || fail "the seeded summary idle gap was not bounded and shortened: $gaps"
  fi
}

test_summary_jitter_shortens_idle_launches() {
  assert_summary_idle_launches jitter
  pass "summary idle jitter shortens a bounded launch gap while watcher beats continue"
}

test_failed_summary_refresh_waits_for_idle() {
  assert_summary_idle_launches failure
  pass "persistent summary refresh failures retry once per idle gap while watcher beats continue"
}

test_locked_deadlines_record_backoff() {
  local code home stalls operation attempts expected lib actual
  code="$TMP_ROOT/locked-deadline-code"
  stalls="$TMP_ROOT/locked-deadline-hooks.sh"
  mkdir -p "$code/bin"
  ln -s "$WRITER" "$code/bin/fm-home-summary-refresh.sh"
  for lib in fm-timeout-lib.sh fm-clock-lib.sh fm-wake-lib.sh fm-bash-compat-lib.sh fm-path-lib.sh; do
    ln -s "$ROOT/bin/$lib" "$code/bin/$lib"
  done
  cat > "$code/bin/fm-fleet-snapshot.sh" <<'SH'
#!/usr/bin/env bash
printf 'attempt\n' >> "$FM_TEST_ATTEMPTS"
[ "$FM_TEST_STALL_AT" != log ] || exit 7
cat "$FM_TEST_SUMMARY"
SH
  chmod +x "$code/bin/fm-fleet-snapshot.sh"
  cat > "$stalls" <<'SH'
fm_test_stall() {
  [ "${HOME_SUMMARY_LOCK_HELD:-0}" -eq 1 ] || return 0
  [ ! -e "$FM_TEST_STALLED" ] || return 0
  case "$FM_TEST_STALL_AT:$1" in
    mkdir:mkdir|chmod:chmod) ;;
    # The diagnostic file's removal after the producer, not a temporary's creation.
    rm:rm) [ -n "${HOME_SUMMARY_ERR_TMP:-}" ] || return 0 ;;
    temps:rm) case " $* " in *"/.home-summary.json.tmp "*) ;; *) return 0 ;; esac ;;
    replace:mv) case "${@: -1}" in */home-summary.json) ;; *) return 0 ;; esac ;;
    stage:printf) [ "${3:-}" = producer ] || return 0 ;;
    log:printf) [ -n "${HOME_SUMMARY_ERROR:-}" ] || return 0 ;;
    *) return 0 ;;
  esac
  builtin printf 'operation=%s worker=%s seconds=%s\n' "$1" "$$" "$SECONDS" > "$FM_TEST_STALLED"
  sleep 60
}
mkdir() { fm_test_stall mkdir "$@"; command mkdir "$@"; }
mktemp() { fm_test_stall mktemp "$@"; command mktemp "$@"; }
rm() { fm_test_stall rm "$@"; command rm "$@"; }
chmod() { fm_test_stall chmod "$@"; command chmod "$@"; }
mv() { fm_test_stall mv "$@"; command mv "$@"; }
printf() { fm_test_stall printf "$@"; builtin printf "$@"; }
SH
  . "$ROOT/bin/fm-timeout-lib.sh"
  for operation in stage mkdir temps rm chmod replace log; do
    home="$TMP_ROOT/locked-deadline-$operation"
    attempts="$home/attempts"
    mkdir -p "$home/state" "$home/data" "$home/config" "$home/projects"
    : > "$attempts"
    jq -n --arg home "$home" '{
      schema:"fm-secondmate-home-summary.v1", hold_classifier_schema:"fm-captain-hold-buckets.v1",
      home:$home, generated:"2026-08-28T10:00:00Z", generated_epoch:1787911200,
      valid:true, state:"no_active_work", invalidity:{}, active_children:[], decisions_open:[],
      holds:[], queued:[], landed:[], endpoints:[], counts:{}, omitted:[]
    }' > "$home/summary.json"
    BASH_ENV="$stalls" FM_TEST_STALL_AT="$operation" FM_TEST_STALLED="$home/stalled" \
      FM_TEST_ATTEMPTS="$attempts" FM_TEST_SUMMARY="$home/summary.json" \
      FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" FM_HOME_SUMMARY_TIMEOUT=8 \
      FM_TEST_SEAM=1 FM_NOW=1000 \
      fm_run_timed 30 "$code/bin/fm-home-summary-refresh.sh" --best-effort \
      2> "$home/refresh.err" || {
        cat "$home/refresh.err" >&2
        fail "$operation deadline escaped its bound or changed the caller result"
      }
    [ -e "$home/stalled" ] || fail "$operation fixture never reached its lock-held stall"
    actual=$(cat "$home/state/.home-summary-refresh.backoff" 2>/dev/null)
    if [ "$actual" != "$(printf 'failures=1\nnext=1030')" ]; then
      printf 'backoff after %s deadline: <%s>\n' "$operation" "$actual" >&2
      cat "$home/stalled" "$home/refresh.err" "$home/state/.home-summary-refresh.log" >&2
      ls -la "$home/state" >&2
      fail "$operation deadline did not record exactly one failure before unlock"
    fi
    expected=$(wc -l < "$attempts" | tr -d ' ')
    FM_TEST_STALL_AT=none FM_TEST_ATTEMPTS="$attempts" FM_TEST_SUMMARY="$home/summary.json" \
      FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" FM_TEST_SEAM=1 FM_NOW=1001 \
      "$code/bin/fm-home-summary-refresh.sh" --best-effort \
      || fail "$operation retry changed the caller result"
    [ "$(wc -l < "$attempts" | tr -d ' ')" -eq "$expected" ] \
      || fail "$operation deadline allowed an immediate producer retry"
    FM_TEST_STALL_AT=none FM_TEST_ATTEMPTS="$attempts" FM_TEST_SUMMARY="$home/summary.json" \
      FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" \
      "$code/bin/fm-home-summary-refresh.sh" \
      || fail "$operation recovery did not publish"
    cmp -s "$home/summary.json" "$home/state/home-summary.json" \
      || fail "$operation recovery did not publish the complete document"
    [ ! -e "$home/state/.home-summary-refresh.backoff" ] || fail "$operation recovery did not reset backoff"
  done
  FM_TEST_STALL_AT=log FM_TEST_ATTEMPTS="$attempts" FM_TEST_SUMMARY="$home/summary.json" \
    FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" FM_TEST_SEAM=1 FM_NOW=2000 \
    "$code/bin/fm-home-summary-refresh.sh" --best-effort \
    || fail "an ordinary producer failure changed the best-effort result"
  [ "$(cat "$home/state/.home-summary-refresh.backoff")" = "$(printf 'failures=1\nnext=2030')" ] \
    || fail "an ordinary best-effort failure was not recorded exactly once"
  if FM_TEST_STALL_AT=log FM_TEST_ATTEMPTS="$attempts" FM_TEST_SUMMARY="$home/summary.json" \
      FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" FM_TEST_SEAM=1 FM_NOW=2030 \
      "$code/bin/fm-home-summary-refresh.sh"; then
    fail "a direct producer failure returned success"
  fi
  [ "$(cat "$home/state/.home-summary-refresh.backoff")" = "$(printf 'failures=2\nnext=2090')" ] \
    || fail "a direct failure did not advance backoff exactly once"
  pass "every lock-held deadline records bounded backoff before admission resumes"
}

# A worker whose stop outlasts the timer's grace (its failure record stalls,
# as on a heavily loaded host) is KILLed before it records its backoff. The
# parent records it instead, so the next trigger does not start another full
# attempt at once, and a worker that did record is never counted twice.
test_killed_deadline_records_backoff() {
  local code home lib attempts hook expected actual stall want
  . "$ROOT/bin/fm-timeout-lib.sh"
  code="$TMP_ROOT/killed-deadline-code"
  hook="$TMP_ROOT/killed-deadline-hook.sh"
  mkdir -p "$code/bin"
  ln -s "$WRITER" "$code/bin/fm-home-summary-refresh.sh"
  for lib in fm-timeout-lib.sh fm-clock-lib.sh fm-wake-lib.sh fm-bash-compat-lib.sh fm-path-lib.sh; do
    ln -s "$ROOT/bin/$lib" "$code/bin/$lib"
  done
  cat > "$code/bin/fm-fleet-snapshot.sh" <<'SH'
#!/usr/bin/env bash
printf 'attempt\n' >> "$FM_TEST_ATTEMPTS"
exec sleep 120
SH
  chmod +x "$code/bin/fm-fleet-snapshot.sh"
  cat > "$hook" <<'SH'
mv() {
  if [ "${HOME_SUMMARY_MODE:-}" = worker ] && [ -n "${FM_TEST_STALL_BACKOFF:-}" ]; then
    case "${@: -1}" in */.home-summary-refresh.backoff) : > "$FM_TEST_STALL_BACKOFF"; sleep 60 ;; esac
  fi
  command mv "$@"
}
SH
  # expired: the worker stalls as in stalled, and the previous backoff fell due
  # in the very second this attempt started, so its KILLed deadline is a second
  # failure in the streak.
  for stall in stalled clean expired; do
    home="$TMP_ROOT/killed-deadline-$stall"
    attempts="$home/attempts"
    mkdir -p "$home/state" "$home/data" "$home/config" "$home/projects"
    : > "$attempts"
    want=$(printf 'failures=1\nnext=1030')
    if [ "$stall" = expired ]; then
      printf 'failures=1\nnext=1000\n' > "$home/state/.home-summary-refresh.backoff"
      want=$(printf 'failures=2\nnext=1060')
    fi
    set --
    [ "$stall" = clean ] || set -- "$home/backoff-stalled"
    BASH_ENV="$hook" FM_TEST_STALL_BACKOFF="${1:-}" FM_TEST_ATTEMPTS="$attempts" \
      FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" FM_HOME_SUMMARY_TIMEOUT=3 \
      FM_TEST_SEAM=1 FM_NOW=1000 \
      fm_run_timed 30 "$code/bin/fm-home-summary-refresh.sh" --best-effort \
      2> "$home/refresh.err" || fail "a $stall deadline changed the best-effort caller result"
    [ "$stall" = clean ] || [ -e "$home/backoff-stalled" ] \
      || fail "the stalled worker never reached its backoff record"
    actual=$(cat "$home/state/.home-summary-refresh.backoff" 2>/dev/null)
    if [ "$actual" != "$want" ]; then
      printf 'backoff after a %s deadline: <%s>\n' "$stall" "$actual" >&2
      cat "$home/refresh.err" "$home/state/.home-summary-refresh.log" >&2
      fail "a $stall deadline did not record exactly one more failure"
    fi
    expected=$(wc -l < "$attempts" | tr -d ' ')
    FM_TEST_ATTEMPTS="$attempts" FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" \
      FM_HOME_SUMMARY_TIMEOUT=3 FM_TEST_SEAM=1 FM_NOW=1001 \
      "$code/bin/fm-home-summary-refresh.sh" --best-effort \
      || fail "the retry after a $stall deadline changed the caller result"
    [ "$(wc -l < "$attempts" | tr -d ' ')" -eq "$expected" ] \
      || fail "a $stall deadline let the next trigger restart the producer at once"
  done
  pass "a refresh KILLed at its deadline still backs off, and is never counted twice"
}

test_refresh_without_external_timer() {
  local home no_timer_env
  home="$TMP_ROOT/no-external-timer-home"
  no_timer_env="$TMP_ROOT/no-external-timer.sh"
  mkdir -p "$home/state" "$home/data" "$home/config" "$home/projects"
  home=$(cd "$home" && pwd -P)
  printf '# Seeded Firstmate home\n' > "$home/AGENTS.md"
  printf 'fallback\n' > "$home/.fm-secondmate-home"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"
  cat > "$no_timer_env" <<'SH'
command() {
  case "${1:-}:${2:-}" in -v:perl) return 1 ;; esac
  builtin command "$@"
}
type() {
  case "${1:-}:${2:-}" in -P:timeout|-P:gtimeout) return 1 ;; esac
  builtin type "$@"
}
SH
  BASH_ENV="$no_timer_env" PATH="$FAKEBIN:$PATH" \
    FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" "$WRITER" \
    || fail "refresh failed without Perl or an external timeout"
  jq -e --arg home "$home" '
    .schema == "fm-secondmate-home-summary.v1" and .home == $home and .valid == true
  ' "$home/state/home-summary.json" >/dev/null \
    || fail "the bounded Bash fallback did not publish a complete summary"
  [ ! -d "$home/state/.home-summary-refresh.lock" ] \
    || fail "the bounded Bash fallback retained the publication lock"
  pass "refresh publishes through the bounded Bash fallback without an external timer"
}

test_worker_termination_status() {
  local mode home marker release prior worker expected rc i
  for mode in direct best-effort; do
    home="$TMP_ROOT/worker-termination-$mode"
    marker="$home/validator.pid"
    release="$home/release"
    prior="$home/prior.json"
    mkdir -p "$home/state" "$home/data" "$home/config" "$home/projects" "$home/bin"
    home=$(cd "$home" && pwd -P)
    printf '## In flight\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"
    FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" "$WRITER" \
      || fail "could not seed the worker-termination ledger"
    cp "$home/state/home-summary.json" "$prior"
    cat > "$home/bin/jq" <<'SH'
#!/usr/bin/env bash
last=
for arg in "$@"; do last=$arg; done
case "$last" in
  "$FM_HOME/state/.home-summary.json."*)
    "$FM_TEST_REAL_JQ" "$@" || exit "$?"
    printf '%s\n' "$$" > "$FM_TEST_CANCEL_MARKER"
    while [ ! -f "$FM_TEST_CANCEL_RELEASE" ]; do sleep 0.05; done
    exit 0 ;;
esac
exec "$FM_TEST_REAL_JQ" "$@"
SH
    chmod +x "$home/bin/jq"
    set --
    [ "$mode" != best-effort ] || set -- --best-effort
    PATH="$home/bin:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" \
      FM_TIMEOUT_MECHANISM_OVERRIDE=bash FM_TEST_REAL_JQ="$REAL_JQ" \
      FM_TEST_CANCEL_MARKER="$marker" FM_TEST_CANCEL_RELEASE="$release" \
      "$WRITER" "$@" > "$home/writer.out" 2> "$home/writer.err" &
    SLOW_WRITER_PID=$!
    i=0
    while [ ! -s "$marker" ] && [ "$i" -lt 400 ]; do
      kill -0 "$SLOW_WRITER_PID" 2>/dev/null || break
      sleep 0.05
      i=$((i + 1))
    done
    [ -s "$marker" ] || fail "$mode worker never reached real validation"
    SLOW_VALIDATOR_PID=$(cat "$marker")
    worker=$(cat "$home/state/.home-summary-refresh.lock/pid")
    kill -TERM "$worker" || fail "could not terminate the lock-owning worker"
    : > "$release"
    if wait "$SLOW_WRITER_PID"; then rc=0; else rc=$?; fi
    SLOW_WRITER_PID=
    expected=143
    [ "$mode" != best-effort ] || expected=0
    [ "$rc" -eq "$expected" ] || fail "$mode worker TERM returned $rc instead of $expected"
    if [ "$mode" = best-effort ]; then
      grep -F 'refresh worker failed with exit 143' "$home/state/.home-summary-refresh.log" >/dev/null \
        || fail "real worker TERM was not logged at the public parent boundary"
    fi
    ! kill -0 "$SLOW_VALIDATOR_PID" 2>/dev/null || fail "terminated worker retained its validator"
    SLOW_VALIDATOR_PID=
    cmp -s "$prior" "$home/state/home-summary.json" || fail "terminated worker replaced the prior ledger"
    [ ! -d "$home/state/.home-summary-refresh.lock" ] || fail "terminated worker retained its lock"
    ls "$home/state"/.home-summary-stage.* >/dev/null 2>&1 \
      && fail "terminated worker leaked its stage file"
  done
  pass "real Bash worker TERM preserves direct status and best-effort diagnostics"
}

# A worker that never runs its EXIT trap (KILLed after the timer's grace, or by
# a supervisor's tree stop) must not strand one more pair of publication
# temporaries in state/ per attempt: the next attempt reuses them, and a
# publication leaves none behind.
test_killed_worker_temporaries_stay_bounded() {
  local code home lib attempt worker i leaked
  code="$TMP_ROOT/killed-worker-code"
  home="$TMP_ROOT/killed-worker-home"
  mkdir -p "$code/bin" "$home/state" "$home/data" "$home/config" "$home/projects"
  ln -s "$WRITER" "$code/bin/fm-home-summary-refresh.sh"
  for lib in fm-timeout-lib.sh fm-clock-lib.sh fm-wake-lib.sh fm-bash-compat-lib.sh fm-path-lib.sh; do
    ln -s "$ROOT/bin/$lib" "$code/bin/$lib"
  done
  cat > "$code/bin/fm-fleet-snapshot.sh" <<'SH'
#!/usr/bin/env bash
if [ "${FM_TEST_PRODUCER:-}" = hang ]; then
  printf '%s\n' "$$" > "$FM_TEST_PRODUCER_MARKER"
  exec sleep 120
fi
cat "$FM_TEST_SUMMARY"
SH
  chmod +x "$code/bin/fm-fleet-snapshot.sh"
  jq -n --arg home "$home" '{
    schema:"fm-secondmate-home-summary.v1", hold_classifier_schema:"fm-captain-hold-buckets.v1",
    home:$home, generated:"2026-08-28T10:00:00Z", generated_epoch:1787911200,
    valid:true, state:"no_active_work", invalidity:{}, active_children:[], decisions_open:[],
    holds:[], queued:[], landed:[], endpoints:[], counts:{}, omitted:[]
  }' > "$home/summary.json"
  for attempt in 1 2 3; do
    rm -f "$home/producer.pid"
    FM_TEST_PRODUCER=hang FM_TEST_PRODUCER_MARKER="$home/producer.pid" \
      FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" FM_HOME_SUMMARY_TIMEOUT=60 \
      "$code/bin/fm-home-summary-refresh.sh" >/dev/null 2>&1 &
    SLOW_WRITER_PID=$!
    i=0
    while [ ! -s "$home/producer.pid" ] && [ "$i" -lt 400 ]; do
      kill -0 "$SLOW_WRITER_PID" 2>/dev/null || break
      sleep 0.05
      i=$((i + 1))
    done
    [ -s "$home/producer.pid" ] || fail "killed-worker attempt $attempt never reached its producer"
    SLOW_NM_PID=$(cat "$home/producer.pid")
    worker=$(cat "$home/state/.home-summary-refresh.lock/pid")
    kill -KILL "$worker" || fail "could not KILL the lock-owning worker"
    wait "$SLOW_WRITER_PID" >/dev/null 2>&1 || true
    SLOW_WRITER_PID=
    kill -KILL "$SLOW_NM_PID" >/dev/null 2>&1 || true
    SLOW_NM_PID=
  done
  leaked=$(find "$home/state" -maxdepth 1 \( -name '.home-summary.json.*' -o -name '.home-summary-error.*' \) | wc -l | tr -d ' ')
  if [ "$leaked" -gt 2 ]; then
    ls -A "$home/state" >&2
    fail "three KILLed refresh workers left $leaked publication temporaries in state/"
  fi
  FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" FM_TEST_SUMMARY="$home/summary.json" \
    "$code/bin/fm-home-summary-refresh.sh" || fail "a refresh after KILLed workers did not publish"
  cmp -s "$home/summary.json" "$home/state/home-summary.json" \
    || fail "a refresh after KILLed workers published an incomplete document"
  [ "$(stat -c %a "$home/state/home-summary.json" 2>/dev/null || stat -f %Lp "$home/state/home-summary.json")" = 600 ] \
    || fail "a refresh after KILLed workers published a ledger that is not mode 0600"
  leaked=$(find "$home/state" -maxdepth 1 \( -name '.home-summary.json.*' -o -name '.home-summary-error.*' \) | wc -l | tr -d ' ')
  if [ "$leaked" -ne 0 ]; then
    ls -A "$home/state" >&2
    fail "a publication after KILLed workers left $leaked publication temporaries in state/"
  fi
  pass "KILLed refresh workers leave a bounded set of temporaries that the next publication clears"
}

# The temporaries have fixed names, so a worker may only remove them while it
# holds the refresh lock: after release they can already be the next holder's.
# A busy producer (exit 75) is the path that releases the lock early.
test_busy_worker_removes_temporaries_under_lock() {
  local code home lib hook
  code="$TMP_ROOT/busy-temps-code"
  home="$TMP_ROOT/busy-temps-home"
  hook="$TMP_ROOT/busy-temps-hook.sh"
  mkdir -p "$code/bin" "$home/state" "$home/data" "$home/config" "$home/projects"
  ln -s "$WRITER" "$code/bin/fm-home-summary-refresh.sh"
  for lib in fm-timeout-lib.sh fm-clock-lib.sh fm-wake-lib.sh fm-bash-compat-lib.sh fm-path-lib.sh; do
    ln -s "$ROOT/bin/$lib" "$code/bin/$lib"
  done
  printf '#!/usr/bin/env bash\nexit 75\n' > "$code/bin/fm-fleet-snapshot.sh"
  chmod +x "$code/bin/fm-fleet-snapshot.sh"
  cat > "$hook" <<'SH'
rm() {
  if [ "${HOME_SUMMARY_MODE:-}" = worker ]; then
    case " $* " in
      *"/.home-summary.json.tmp "*|*"/.home-summary-error.tmp "*)
        if [ "$(cat "$FM_HOME/state/.home-summary-refresh.lock/pid" 2>/dev/null)" = "$$" ]; then
          builtin printf 'held\n' >> "$FM_TEST_REMOVALS"
        else
          builtin printf 'released\n' >> "$FM_TEST_REMOVALS"
        fi ;;
    esac
  fi
  command rm "$@"
}
SH
  : > "$home/removals"
  BASH_ENV="$hook" FM_TEST_REMOVALS="$home/removals" FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" \
    "$code/bin/fm-home-summary-refresh.sh" --best-effort \
    || fail "a busy producer changed the best-effort caller result"
  grep -q held "$home/removals" || fail "a busy worker never removed its temporaries under the lock"
  if grep -q released "$home/removals"; then
    fail "a busy worker removed the fixed temporaries after releasing the refresh lock"
  fi
  [ -z "$(find "$home/state" -maxdepth 1 \( -name '.home-summary.json.*' -o -name '.home-summary-error.*' \))" ] \
    || fail "a busy worker left its temporaries behind"
  pass "a busy worker removes its fixed temporaries before it releases the refresh lock"
}

test_parent_cancellation() {
  local mechanism signal home cancel_bin marker release prior expected i validator real_ps
  real_ps=$(command -v ps)
  for mechanism in default bash; do
    for signal in TERM HUP; do
      home="$TMP_ROOT/cancel-$mechanism-$signal"
      cancel_bin="$home/bin"
      marker="$home/validator.pid"
      release="$home/release"
      prior="$home/prior.json"
      mkdir -p "$home/state" "$home/data" "$home/config" "$home/projects" "$cancel_bin"
      home=$(cd "$home" && pwd -P)
      printf '## In flight\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"
      FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" FM_SNAPSHOT_NOW_EPOCH=1000 \
        "$WRITER" || fail "could not seed the cancellation ledger"
      cp "$home/state/home-summary.json" "$prior"
      cat > "$cancel_bin/jq" <<'SH'
#!/usr/bin/env bash
last=
for arg in "$@"; do last=$arg; done
case "$last" in
  "$FM_HOME/state/.home-summary.json."*)
    "$FM_TEST_REAL_JQ" "$@" || exit "$?"
    printf '%s\n' "$$" > "$FM_TEST_CANCEL_MARKER"
    while [ ! -f "$FM_TEST_CANCEL_RELEASE" ]; do sleep 0.05; done
    exit 0 ;;
esac
exec "$FM_TEST_REAL_JQ" "$@"
SH
      # A slow descendant snapshot must not leave independently timed work
      # alive after the parent's bounded cleanup helper expires.
      cat > "$cancel_bin/ps" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = -A ] && [ -s "$FM_TEST_CANCEL_MARKER" ]; then sleep 5; fi
exec "$FM_TEST_REAL_PS" "$@"
SH
      chmod +x "$cancel_bin/jq" "$cancel_bin/ps"
      PATH="$cancel_bin:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" \
        FM_SNAPSHOT_NOW_EPOCH=2000 FM_TIMEOUT_MECHANISM_OVERRIDE="$mechanism" \
        FM_TEST_REAL_JQ="$REAL_JQ" FM_TEST_REAL_PS="$real_ps" FM_TEST_CANCEL_MARKER="$marker" \
        FM_TEST_CANCEL_RELEASE="$release" "$WRITER" --best-effort >/dev/null 2>&1 &
      SLOW_WRITER_PID=$!
      i=0
      while [ ! -s "$marker" ] && [ "$i" -lt 400 ]; do
        kill -0 "$SLOW_WRITER_PID" 2>/dev/null || break
        sleep 0.05
        i=$((i + 1))
      done
      [ -s "$marker" ] || fail "$mechanism cancellation did not reach real validation"
      validator=$(cat "$marker")
      SLOW_VALIDATOR_PID=$validator
      kill -"$signal" "$SLOW_WRITER_PID" || fail "could not cancel the public refresh"
      i=0
      while kill -0 "$SLOW_WRITER_PID" 2>/dev/null && [ "$i" -lt 100 ]; do
        sleep 0.05
        i=$((i + 1))
      done
      ! kill -0 "$SLOW_WRITER_PID" 2>/dev/null \
        || fail "$mechanism $signal cancellation waited for the refresh deadline"
      expected=143
      [ "$signal" != HUP ] || expected=129
      if wait "$SLOW_WRITER_PID"; then i=0; else i=$?; fi
      SLOW_WRITER_PID=
      [ "$i" -eq "$expected" ] || fail "$signal cancellation returned $i instead of $expected"
      i=0
      while { kill -0 "$validator" 2>/dev/null || [ -d "$home/state/.home-summary-refresh.lock" ]; } \
          && [ "$i" -lt 400 ]; do
        sleep 0.05
        i=$((i + 1))
      done
      ! kill -0 "$validator" 2>/dev/null || fail "$mechanism cancellation retained its validator"
      SLOW_VALIDATOR_PID=
      [ ! -d "$home/state/.home-summary-refresh.lock" ] || fail "$mechanism $signal cancellation retained the publication lock"
      : > "$release"
      sleep 0.2
      cmp -s "$prior" "$home/state/home-summary.json" || fail "a cancelled refresh published late"
      ls "$home/state"/.home-summary-stage.* >/dev/null 2>&1 \
        && fail "cancellation leaked the attempt stage file"
    done
  done
  pass "TERM and HUP promptly cancel owned refresh work without late publication on exec and Bash timers"
}

test_unreadable_stage_diagnostic() {
  local home="$TMP_ROOT/unreadable-stage" dep_bin real_mkdir
  dep_bin="$home/bin"
  real_mkdir=$(command -v mkdir)
  mkdir -p "$home/state" "$home/data" "$home/config" "$home/projects" "$dep_bin"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"
  FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" "$WRITER" \
    || fail "could not seed the unreadable-stage ledger"
  cp "$home/state/home-summary.json" "$home/prior.json"
  cat > "$dep_bin/jq" <<'SH'
#!/usr/bin/env bash
for arg in "$@"; do
  case "$arg" in */.home-summary.json.*) sleep 120 ;; esac
done
exec "$FM_TEST_REAL_JQ" "$@"
SH
  cat > "$dep_bin/tail" <<'SH'
#!/usr/bin/env bash
for arg in "$@"; do
  case "$arg" in */.home-summary-stage.*) echo 'tail: read error' >&2; exit 1 ;; esac
done
exec "$FM_TEST_REAL_TAIL" "$@"
SH
  # The existing state directory can be written even when redundant directory
  # initialization stalls. Logging must reach its append within its own bound.
  cat > "$dep_bin/mkdir" <<'SH'
#!/usr/bin/env bash
[ -z "${FM_HOME_SUMMARY_PARENT_ERROR:-}" ] || sleep 5
exec "$FM_TEST_REAL_MKDIR" "$@"
SH
  chmod +x "$dep_bin/jq" "$dep_bin/tail" "$dep_bin/mkdir"
  PATH="$dep_bin:$FAKEBIN:$PATH" FM_TEST_REAL_JQ="$REAL_JQ" FM_TEST_REAL_TAIL="$REAL_TAIL" \
    FM_TEST_REAL_MKDIR="$real_mkdir" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" \
    FM_HOME_SUMMARY_TIMEOUT=3 "$WRITER" --best-effort \
    || fail "an unreadable stage file changed the best-effort caller result"
  grep -F 'refresh exceeded its 3-second deadline (stage unreadable)' "$home/state/.home-summary-refresh.log" >/dev/null \
    || fail "an immediately failing stage read was not reported as unreadable"
  if grep -F 'before its first stage' "$home/state/.home-summary-refresh.log" >/dev/null; then
    fail "an immediately failing stage read was reported as a deadline before the first stage"
  fi
  cmp -s "$home/prior.json" "$home/state/home-summary.json" \
    || fail "an unreadable-stage failure replaced the prior ledger"
  pass "an unreadable stage file is reported as unreadable"
}

test_busy_summary_refresh_retries_next_poll() {
  assert_summary_idle_launches busy
  pass "a summary launch skipped behind another snapshot retries at the next poll"
}

test_busy_summary_retries_are_paced() {
  assert_summary_idle_launches busy-paced
  pass "consecutive busy summary launches back off up to the summary interval and publish once free"
}

test_busy_summary_pacing_survives_watcher_relaunch() {
  assert_summary_idle_launches busy-inherit
  pass "a relaunched watcher keeps its predecessor's busy summary pacing and clears it on publication"
}

test_summary_idle_pacing_follows_load() {
  assert_summary_idle_launches loaded-idle
  pass "summary idle refreshes slow above load 200 and resume ordinary pacing below it"
}

test_summary_status_pacing_follows_load() {
  assert_summary_idle_launches loaded-status
  pass "status signals respect the loaded summary gap and refresh promptly when calm"
}

test_snapshot_preserves_absent_state() {
  local mode schema
  mkdir -p "$STATELESS_HOME/data" "$STATELESS_HOME/config" \
    "$STATELESS_HOME/projects"
  printf '%s\n' '## In flight' '' '## Queued' '' '## Done' \
    > "$STATELESS_HOME/data/backlog.md"
  # Read-only output must preserve an absent state directory. Loading a
  # mutating library merely to collect a snapshot must fail this contract.
  for mode in json secondmate-home-summary; do
    case "$mode" in
      json) schema=fm-fleet-snapshot.v1 ;;
      secondmate-home-summary) schema=fm-secondmate-home-summary.v1 ;;
    esac
    PATH="$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$STATELESS_HOME" \
      "$SNAPSHOT" "--$mode" > "$TMP_ROOT/stateless-snapshot.json" \
      || fail "fleet snapshot $mode mode failed without a state directory"
    jq -e --arg schema "$schema" '.schema == $schema and
      ((if $schema == "fm-fleet-snapshot.v1" then .tasks else .active_children end) == [])' \
      "$TMP_ROOT/stateless-snapshot.json" >/dev/null \
      || fail "stateless fleet snapshot $mode output was not valid"
    [ ! -e "$STATELESS_HOME/state" ] \
      || fail "fleet snapshot $mode created operational state"
  done
  pass "fleet snapshot transport does not require or mutate operational state"
}

test_home_summary_skips_stale_records_and_discloses_count() {
  local home parent fakebin spy_log now_iso now_epoch old_epoch young_epoch
  local id wt out bash_mirror stub_code lib
  home="$TMP_ROOT/stale-skip-home"
  parent="$TMP_ROOT/stale-skip-parent"
  fakebin="$home/fakebin"
  spy_log="$home/nm-spy.log"
  now_iso="2026-12-15T12:00:00Z"
  now_epoch=1797336000
  old_epoch=$((now_epoch - 5 * 86400))
  young_epoch=$((now_epoch - 2 * 86400))

  mkdir -p "$home/state" "$home/data" "$home/config" "$home/projects" "$home/bin" "$fakebin"
  home=$(cd "$home" && pwd -P)
  printf '# Seeded Firstmate home\n' > "$home/AGENTS.md"
  printf 'stale-child\n' > "$home/.fm-secondmate-home"
  : > "$spy_log"

  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  list-panes)
    printf 'fmtest\037@1\0371\037%%1\0370\037fm-live-alive\n'
    exit 0
    ;;
  display-message)
    case "$*" in
      *fm-live-alive*) printf '%%1\n'; exit 0 ;;
      *) exit 1 ;;
    esac
    ;;
  capture-pane) printf 'working...\n'; exit 0 ;;
esac
exit 0
SH
  cat > "$fakebin/no-mistakes" <<'SH'
#!/usr/bin/env bash
if [ -n "${FM_TEST_STALE_SPY:-}" ]; then
  printf '%s\n' "$(basename "$PWD")" >> "$FM_TEST_STALE_SPY"
fi
if [ "$*" = "axi status" ]; then
  printf 'current_branch: %s\nruns_on_current_branch: 0\n' "$(git symbolic-ref --short HEAD)"
fi
exit 0
SH
  chmod +x "$fakebin/tmux" "$fakebin/no-mistakes"

  for id in live-alive old-with-meta-pr old-with-done-pr young-dead \
            stale-dead-done stale-unknown-no-window stale-dead-in-flight; do
    wt="$home/projects/$id"
    fm_git_init_commit "$wt"
    git -C "$wt" checkout -q -b "fm/$id"
  done

  cat > "$home/data/backlog.md" <<'EOF'
## In flight
- [ ] live-alive - Live old task (repo: firstmate) (kind: ship) (since 2026-12-10)
- [ ] old-with-meta-pr - Old dead task with meta PR (repo: firstmate) (kind: ship) (since 2026-12-10)
- [ ] old-with-done-pr - Old dead task with done PR (repo: firstmate) (kind: ship) (since 2026-12-10)
- [ ] young-dead - Recent dead task (repo: firstmate) (kind: ship) (since 2026-12-13)
- [ ] stale-dead-in-flight - Stale task still in flight (repo: firstmate) (kind: ship) (since 2026-12-10)
- [ ] real-orphan - True orphan with no metadata (repo: firstmate) (kind: ship) (since 2026-12-15)

## Queued

## Done
- [x] stale-dead-done - Old dead done task without PR (repo: firstmate) (kind: ship) (done 2026-12-10)
EOF

  fm_write_meta "$home/state/live-alive.meta" \
    "window=fmtest:fm-live-alive" "worktree=$home/projects/live-alive" \
    "project=firstmate" "harness=claude" "kind=ship" "mode=no-mistakes" \
    "branch=fm/live-alive" "spawn_gen=s${old_epoch}.live"
  printf 'working [at=%s]: active\n' "$now_epoch" > "$home/state/live-alive.status"

  fm_write_meta "$home/state/old-with-meta-pr.meta" \
    "window=fmtest:fm-old-with-meta-pr" "worktree=$home/projects/old-with-meta-pr" \
    "project=firstmate" "harness=claude" "kind=ship" "mode=no-mistakes" \
    "branch=fm/old-with-meta-pr" "spawn_gen=s${old_epoch}.mpr" \
    "pr=https://github.com/org/repo/pull/10"
  printf 'working [at=%s]: waiting on review\n' "$old_epoch" > "$home/state/old-with-meta-pr.status"

  fm_write_meta "$home/state/old-with-done-pr.meta" \
    "window=fmtest:fm-old-with-done-pr" "worktree=$home/projects/old-with-done-pr" \
    "project=firstmate" "harness=claude" "kind=ship" "mode=no-mistakes" \
    "branch=fm/old-with-done-pr" "spawn_gen=s${old_epoch}.dpr"
  printf 'done [at=%s]: PR https://gitlab.example/org/repo/-/merge_requests/42 checks green\n' "$old_epoch" \
    > "$home/state/old-with-done-pr.status"

  fm_write_meta "$home/state/young-dead.meta" \
    "window=fmtest:fm-young-dead" "worktree=$home/projects/young-dead" \
    "project=firstmate" "harness=claude" "kind=ship" "mode=no-mistakes" \
    "branch=fm/young-dead" "spawn_gen=s${young_epoch}.young"
  printf 'working [at=%s]: recent\n' "$young_epoch" > "$home/state/young-dead.status"

  fm_write_meta "$home/state/old-secondmate.meta" \
    "window=fmtest:fm-old-secondmate" "worktree=$home/projects/live-alive" \
    "project=firstmate" "harness=claude" "kind=secondmate" "mode=secondmate" \
    "home=$home" "spawn_gen=s${old_epoch}.sm"
  printf 'working [at=%s]: supervising\n' "$old_epoch" > "$home/state/old-secondmate.status"

  fm_write_meta "$home/state/old-remote.meta" \
    "window=remote:old-remote" "worktree=/remote/home/never-present" \
    "project=firstmate" "harness=claude" "kind=ship" "mode=no-mistakes" \
    "remote_host=remote-mac" "remote_root=/remote/root" "remote_backend=tmux" \
    "remote_target=fm:old-remote" "spawn_gen=s${old_epoch}.rem"

  fm_write_meta "$home/state/stale-dead-done.meta" \
    "window=fmtest:fm-stale-dead-done" "worktree=$home/projects/stale-dead-done" \
    "project=firstmate" "harness=claude" "kind=ship" "mode=no-mistakes" \
    "branch=fm/stale-dead-done" "spawn_gen=s${old_epoch}.sdd"
  printf 'working [at=%s]: saw https://github.com/org/repo/pull/999\ndone [at=%s]: completed locally\n' \
    "$old_epoch" "$old_epoch" > "$home/state/stale-dead-done.status"

  fm_write_meta "$home/state/stale-unknown-no-window.meta" \
    "worktree=$home/projects/stale-unknown-no-window" \
    "project=firstmate" "harness=claude" "kind=ship" "mode=no-mistakes" \
    "branch=fm/stale-unknown-no-window" "spawn_gen=s${old_epoch}.sunw"

  fm_write_meta "$home/state/stale-dead-in-flight.meta" \
    "window=fmtest:fm-stale-dead-in-flight" "worktree=$home/projects/stale-dead-in-flight" \
    "project=firstmate" "harness=claude" "kind=ship" "mode=no-mistakes" \
    "branch=fm/stale-dead-in-flight" "spawn_gen=s${old_epoch}.sdif"
  printf 'working [at=%s]: abandoned\n' "$old_epoch" > "$home/state/stale-dead-in-flight.status"

  local NM_HOME="$home/nm"
  export NM_HOME
  PATH="$fakebin:$PATH" FM_TEST_STALE_SPY="$spy_log" \
    FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" \
    FM_SNAPSHOT_NOW="$now_iso" FM_SNAPSHOT_NOW_EPOCH="$now_epoch" \
    "$WRITER" || fail "home-summary refresh failed on stale-skip fixture"

  jq -e '
    .schema == "fm-secondmate-home-summary.v1"
    and .counts.skipped_stale == 3
    and .counts.endpoints == 6
    and any(.omitted[]; .surface == "stale_tasks" and .count == 3)
    and (([.endpoints[].id] | sort) == [
      "live-alive",
      "old-remote",
      "old-secondmate",
      "old-with-done-pr",
      "old-with-meta-pr",
      "young-dead"
    ])
    and .invalidity.kind == "orphan_in_flight"
    and .invalidity.ids == ["real-orphan"]
  ' "$home/state/home-summary.json" >/dev/null \
    || fail "home summary did not skip exactly the 3 stale records and disclose them: $(cat "$home/state/home-summary.json")"

  for id in stale-dead-done stale-unknown-no-window stale-dead-in-flight; do
    [ "$(grep -Fxc "$id" "$spy_log")" -eq 1 ] \
      || fail "expected exactly one run check before omitting $id"
  done

  # Full --json snapshot must keep every task record untouched.
  out=$(PATH="$fakebin:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" \
    FM_SNAPSHOT_NOW="$now_iso" FM_SNAPSHOT_NOW_EPOCH="$now_epoch" \
    "$SNAPSHOT" --json) || fail "full --json snapshot failed on stale-skip fixture"
  printf '%s' "$out" | jq -e '(.tasks | length) == 9' >/dev/null \
    || fail "full --json snapshot dropped stale records: $(printf '%s' "$out" | jq -c '[.tasks[].id]')"

  # Parent bearings must surface the child home's skipped-stale disclosure.
  mkdir -p "$parent/state" "$parent/data" "$parent/config" "$parent/projects"
  printf -- '- stale-child - fixture domain (home: %s; scope: fixture; projects: firstmate; added 2026-12-01)\n' \
    "$home" > "$parent/data/secondmates.md"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$parent/data/backlog.md"
  fm_write_secondmate_meta "$parent/state/stale-child.meta" "$home" \
    "fmtest:fm-stale-child" firstmate claude
  out=$(PATH="$fakebin:$PATH" FM_ROOT_OVERRIDE="$PARENT_CODE_ROOT" FM_HOME="$parent" \
    FM_SNAPSHOT_NOW="$now_iso" FM_SNAPSHOT_NOW_EPOCH="$now_epoch" \
    "$ROOT/bin/fm-bearings-snapshot.sh" --json) \
    || fail "parent bearings failed on stale-skipped child summary"
  printf '%s' "$out" | jq -e '
    any(.omitted[]; .surface == "secondmate stale-child stale task record(s) skipped: 3")
  ' >/dev/null \
    || fail "parent bearings did not disclose child stale_tasks omission: $(printf '%s' "$out" | jq -c '.omitted')"

  jq '.counts.skipped_stale = 0' "$home/state/home-summary.json" > "$home/state/contradiction"
  mv "$home/state/contradiction" "$home/state/home-summary.json"
  out=$(PATH="$fakebin:$PATH" FM_ROOT_OVERRIDE="$PARENT_CODE_ROOT" FM_HOME="$parent" \
    FM_SNAPSHOT_NOW="$now_iso" FM_SNAPSHOT_NOW_EPOCH="$now_epoch" \
    "$SNAPSHOT" --json) || fail "parent could not handle a malformed child summary"
  jq -e 'any(.secondmate_current.records[]; .id == "stale-child" and .provenance.selected != "structured-home")' \
    <<< "$out" >/dev/null || fail "parent trusted contradictory stale counts"

  # Pure-Bash prescreen fallback (no fm-cpu-helper.py) must match Python parity.
  bash_mirror="$TMP_ROOT/stale-bash-mirror"
  mkdir -p "$bash_mirror/bin"
  for lib in "$ROOT"/bin/*.sh; do
    ln -s "$lib" "$bash_mirror/bin/$(basename "$lib")"
  done
  ln -s "$ROOT/bin/backends" "$bash_mirror/bin/backends"
  ln -s "$ROOT/bin/fm-contributions.jq" "$bash_mirror/bin/fm-contributions.jq"
  out=$(PATH="$fakebin:$PATH" FM_ROOT_OVERRIDE="$bash_mirror" FM_HOME="$home" \
    FM_SNAPSHOT_NOW="$now_iso" FM_SNAPSHOT_NOW_EPOCH="$now_epoch" \
    "$bash_mirror/bin/fm-fleet-snapshot.sh" --secondmate-home-summary) \
    || fail "pure-Bash stale-prescreen fallback failed"
  printf '%s' "$out" | jq -e '
    .counts.skipped_stale == 3
    and .counts.endpoints == 6
    and any(.omitted[]; .surface == "stale_tasks" and .count == 3)
    and (([.endpoints[].id] | sort) == [
      "live-alive",
      "old-remote",
      "old-secondmate",
      "old-with-done-pr",
      "old-with-meta-pr",
      "young-dead"
    ])
  ' >/dev/null \
    || fail "pure-Bash fallback disagreed with Python stale-prescreen: $out"

  # Refresh validator must reject a partial summary whose skipped_stale is not disclosed in omitted[].
  stub_code="$TMP_ROOT/undisclosed-stale-code"
  mkdir -p "$stub_code/bin"
  ln -s "$WRITER" "$stub_code/bin/fm-home-summary-refresh.sh"
  for lib in fm-timeout-lib.sh fm-clock-lib.sh fm-wake-lib.sh fm-bash-compat-lib.sh fm-path-lib.sh; do
    ln -s "$ROOT/bin/$lib" "$stub_code/bin/$lib"
  done
  cat > "$stub_code/bin/fm-fleet-snapshot.sh" <<'SH'
#!/usr/bin/env bash
jq -n --arg home "$FM_HOME" '{
  schema:"fm-secondmate-home-summary.v1", hold_classifier_schema:"fm-captain-hold-buckets.v1",
  home:$home, generated:"2026-12-15T12:00:00Z", generated_epoch:1797336000,
  valid:true, state:"no_active_work", invalidity:{}, active_children:[], decisions_open:[],
  holds:[], queued:[], landed:[], endpoints:[], counts:{skipped_stale:2}, omitted:[]
} + (env.BAD_DISCLOSURE | fromjson)'
SH
  chmod +x "$stub_code/bin/fm-fleet-snapshot.sh"
  local bad
  for bad in '{}' '{"counts":{"skipped_stale":false}}' '{"counts":{"skipped_stale":null}}' \
      '{"counts":{},"omitted":[{"surface":"stale_tasks","count":2}]}' \
      '{"counts":{"skipped_stale":0},"omitted":[{"surface":"stale_tasks","count":3}]}' \
      '{"omitted":[{"surface":"stale_tasks","count":2},{"surface":"stale_tasks","count":2}]}'; do
    if BAD_DISCLOSURE="$bad" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" "$stub_code/bin/fm-home-summary-refresh.sh" \
        >/dev/null 2>"$home/undisclosed.err"; then
      fail "validator accepted inconsistent disclosure $bad"
    fi
    grep -F 'malformed ledger document' "$home/undisclosed.err" >/dev/null \
      || fail "unexpected failure for $bad: $(cat "$home/undisclosed.err")"
  done

  pass "home summary skips stale records, discloses the count, preserves non-stale records, and rejects undisclosed skips"
}

test_home_summary_stale_probe_error_never_skips() {
  local home fakebin now_iso now_epoch old_epoch out
  home="$TMP_ROOT/stale-probe-error-home"
  local NM_HOME="$home/nm"
  export NM_HOME
  fakebin="$home/fakebin"
  now_iso="2026-12-15T12:00:00Z"
  now_epoch=1797336000
  old_epoch=$((now_epoch - 5 * 86400))

  mkdir -p "$home/state" "$home/data" "$home/config" "$home/projects/probe-err" "$fakebin"
  home=$(cd "$home" && pwd -P)
  printf '# Seeded Firstmate home\n' > "$home/AGENTS.md"
  printf 'probe-err\n' > "$home/.fm-secondmate-home"
  fm_git_init_commit "$home/projects/probe-err"
  git -C "$home/projects/probe-err" checkout -q -b fm/probe-err
  printf '## In flight\n- [ ] probe-err - Slow endpoint probe (repo: firstmate) (kind: ship) (since 2026-12-10)\n\n## Queued\n\n## Done\n' \
    > "$home/data/backlog.md"
  fm_write_meta "$home/state/probe-err.meta" \
    "window=fmtest:fm-probe-err" "worktree=$home/projects/probe-err" \
    "project=firstmate" "harness=claude" "kind=ship" "mode=no-mistakes" \
    "branch=fm/probe-err" "spawn_gen=s${old_epoch}.pe"
  printf 'working [at=%s]: running\n' "$old_epoch" > "$home/state/probe-err.status"

  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
sleep 5
exit 0
SH
  cat > "$fakebin/no-mistakes" <<'SH'
#!/usr/bin/env bash
case "$*" in
  axi) printf 'count: 1 of 1 total\nruns[1]{id,branch,status,head,pr}:\n  01RUN,fm/probe-err,running,%s,\n' "$(git rev-parse HEAD)"; exit 0 ;;
  "axi status") printf 'read\n' >> "$FM_HOME/status-reads" ;;
  "axi status --run 01RUN") ;;
  *) exit 0 ;;
esac
case "${RUN_EVIDENCE:-}" in
  changed)
    printf 'blocked [key=late]: waiting for access\n' >> "$FM_HOME/state/probe-err.status"
    printf 'needs-decision [key=approval]: review\n' > "$FM_HOME/state/no-target.status"
    printf 'current_branch: fm/probe-err\nruns_on_current_branch: 0\n' ;;
  unreadable) exit 1 ;;
  parked)
    printf 'run:\n  id: "01RUN"\n  branch: fm/probe-err\n  status: awaiting_approval\n  head: "%s"\ngate: review\n' "$(git rev-parse HEAD)" ;;
  *) printf 'current_branch: fm/probe-err\nruns_on_current_branch: 0\n' ;;
esac
SH
  chmod +x "$fakebin/tmux" "$fakebin/no-mistakes"

  out=$(PATH="$fakebin:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" \
    FM_SNAPSHOT_NOW="$now_iso" FM_SNAPSHOT_NOW_EPOCH="$now_epoch" \
    FM_SNAPSHOT_ENDPOINT_TIMEOUT=1 FM_CREW_STATE_PANE_TIMEOUT=1 \
    "$SNAPSHOT" --secondmate-home-summary) \
    || fail "home summary failed when stale endpoint probe timed out"
  printf '%s' "$out" | jq -e '
    .counts.skipped_stale == 0
    and .counts.endpoints == 1
    and (.endpoints | map(.id)) == ["probe-err"]
    and (any(.omitted[]; .surface == "stale_tasks") | not)
  ' >/dev/null \
    || fail "an endpoint probe timeout misclassified the task as stale: $out"
  pass "an endpoint probe timeout (error) never skips a task record as stale"

  printf '#!/usr/bin/env bash\nexit 1\n' > "$fakebin/tmux"
  out=$(PATH="$fakebin:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" \
    FM_SNAPSHOT_NOW="$now_iso" FM_SNAPSHOT_NOW_EPOCH="$now_epoch" \
    "$SNAPSHOT" --secondmate-home-summary) || fail "inventory failure prevented summary"
  jq -e '.counts.skipped_stale == 0 and [.endpoints[].id] == ["probe-err"]' <<< "$out" >/dev/null \
    || fail "inventory failure hid a potentially live task: $out"

  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
echo "no server running on /tmp/test-socket" >&2
exit 1
SH
  cat > "$fakebin/orca" <<'SH'
#!/usr/bin/env bash
[ "$*" = "terminal list --json --limit 5000" ] || exit 1
printf '{"ok":true,"result":{"terminals":[],"truncated":false}}\n'
SH
  chmod +x "$fakebin/orca"
  fm_write_meta "$home/state/orca-gone.meta" "kind=scout" "backend=orca" "terminal=term-22" "spawn_gen=s${old_epoch}.orca"
  out=$(PATH="$fakebin:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" \
    FM_ORCA_CLI_CACHE=1 FM_ORCA_CLI_CACHE_DIR="$home/cache" \
    FM_SNAPSHOT_ENDPOINT_TIMEOUT=5 \
    FM_SNAPSHOT_NOW="$now_iso" FM_SNAPSHOT_NOW_EPOCH="$now_epoch" \
    "$SNAPSHOT" --secondmate-home-summary) || fail "confirmed endpoint absence prevented summary"
  jq -e '.counts.skipped_stale == 2 and .endpoints == []' <<< "$out" >/dev/null \
    || fail "absent Orca terminal or tmux server retained: $out"
  rm "$home/state/orca-gone.meta"

  fm_write_meta "$home/state/other-socket.meta" "kind=scout" "backend=tmux" \
    "window=fmtest:fm-other-socket" "tmux_socket=$home/private-tmux.sock" "spawn_gen=s${old_epoch}.sock"
  out=$(PATH="$fakebin:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" \
    FM_SNAPSHOT_NOW="$now_iso" FM_SNAPSHOT_NOW_EPOCH="$now_epoch" \
    "$SNAPSHOT" --secondmate-home-summary) || fail "recorded socket mismatch prevented summary"
  jq -e '.counts.skipped_stale == 1 and [.endpoints[].id] == ["other-socket"]' <<< "$out" >/dev/null \
    || fail "default-server absence hid a task on its recorded non-default socket: $out"
  rm "$home/state/other-socket.meta"

  local evidence
  for evidence in parked unreadable; do
    : > "$home/status-reads"
    out=$(PATH="$fakebin:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" RUN_EVIDENCE="$evidence" \
      FM_SNAPSHOT_NOW="$now_iso" FM_SNAPSHOT_NOW_EPOCH="$now_epoch" \
      "$SNAPSHOT" --secondmate-home-summary) || fail "run check failed for $evidence"
    jq -e '.counts.skipped_stale == 0 and [.endpoints[].id] == ["probe-err"]' <<< "$out" >/dev/null \
      || fail "dead endpoint hid $evidence run evidence: $out"
    [ "$(wc -l < "$home/status-reads")" -eq 1 ] || fail "expected one primary status read for $evidence"
    if [ "$evidence" = parked ]; then
      jq -e 'any(.holds[]; .id == "probe-err" and .source == "child-state")' <<< "$out" >/dev/null \
        || fail "parked review missing from holds: $out"
    fi
  done
  fm_write_meta "$home/state/no-target.meta" "kind=scout" "spawn_gen=s${old_epoch}.nt"
  out=$(PATH="$fakebin:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" RUN_EVIDENCE=changed \
    FM_SNAPSHOT_NOW="$now_iso" FM_SNAPSHOT_NOW_EPOCH="$now_epoch" \
    "$SNAPSHOT" --secondmate-home-summary) || fail "status race prevented summary"
  jq -e '.counts.skipped_stale == 0
    and any(.decisions_open[]; .id == "probe-err" and .key == "late")
    and any(.decisions_open[]; .id == "no-target" and .key == "approval")' <<< "$out" >/dev/null \
    || fail "late status creation or append was omitted: $out"
  printf 'needs-decision [key=cost-gate]: approve cost\nworking: waiting\n' > "$home/state/probe-err.status"
  printf 'blocked [key=access]: missing access\n' > "$home/state/no-target.status"
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
[ "$1" = list-panes ] || exit 1
printf 'fmtest\037@1\0371\037%%1\0370\037other\n'
if [ -n "${RELAUNCH_DIR:-}" ]; then
  for id in probe-err no-target; do
    printf 'window=fmtest:other\nspawn_gen=s1797336000.new\n' > "$RELAUNCH_DIR/$id.new"
    mv "$RELAUNCH_DIR/$id.new" "$RELAUNCH_DIR/$id.meta"
  done
fi
SH
  out=$(PATH="$fakebin:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" \
    FM_SNAPSHOT_NOW="$now_iso" FM_SNAPSHOT_NOW_EPOCH="$now_epoch" \
    "$SNAPSHOT" --secondmate-home-summary) || fail "open decisions prevented summary"
  jq -e '.counts.skipped_stale == 0
    and any(.decisions_open[]; .id == "probe-err" and .key == "cost-gate")
    and any(.decisions_open[]; .id == "no-target" and .verb == "blocked")' <<< "$out" >/dev/null \
    || fail "endpoint loss hid an unresolved decision or blocker: $out"

  : > "$home/state/probe-err.status"
  : > "$home/state/no-target.status"
  out=$(PATH="$fakebin:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" RELAUNCH_DIR="$home/state" \
    FM_SNAPSHOT_NOW="$now_iso" FM_SNAPSHOT_NOW_EPOCH="$now_epoch" \
    "$SNAPSHOT" --secondmate-home-summary) || fail "relaunch prevented summary"
  jq -e '.counts.skipped_stale == 0 and ([.endpoints[].id] | sort) == ["no-target","probe-err"]' \
    <<< "$out" >/dev/null || fail "stale observations hid a replacement generation: $out"

  fm_write_meta "$home/state/bad-status.meta" "kind=ship" "spawn_gen=s${old_epoch}.bad"
  mkdir "$home/state/bad-status.status"
  if PATH="$fakebin:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" \
      FM_SNAPSHOT_NOW="$now_iso" FM_SNAPSHOT_NOW_EPOCH="$now_epoch" \
      "$SNAPSHOT" --secondmate-home-summary > "$home/bad-summary.json" 2>/dev/null; then
    fail "published a summary despite an unreadable status record"
  fi
  pass "inventory errors, unresolved decisions, relaunches and unreadable records prevent stale omission"
}

test_home_summary_report_no_runs_bypasses_cached_zero_snapshot() {
  local home fakebin now_iso now_epoch old_epoch head_sha out
  home="$TMP_ROOT/stale-cached-zero-home"
  local NM_HOME="$home/nm"
  export NM_HOME
  fakebin="$home/fakebin"
  now_iso="2026-12-15T12:00:00Z"
  now_epoch=1797336000
  old_epoch=$((now_epoch - 5 * 86400))

  mkdir -p "$home/state" "$home/data" "$home/config" "$home/projects/fresh-ship" "$fakebin" "$NM_HOME"
  home=$(cd "$home" && pwd -P)
  NM_HOME="$home/nm"
  printf '# Seeded Firstmate home\n' > "$home/AGENTS.md"
  printf 'cached-zero\n' > "$home/.fm-secondmate-home"
  fm_git_init_commit "$home/projects/fresh-ship"
  git -C "$home/projects/fresh-ship" checkout -q -b fm/fresh-ship
  head_sha=$(git -C "$home/projects/fresh-ship" rev-parse HEAD)
  printf '## In flight\n- [ ] fresh-ship - Ship whose run starts within TTL (repo: firstmate) (kind: ship) (since 2026-12-10)\n\n## Queued\n\n## Done\n' \
    > "$home/data/backlog.md"
  fm_write_meta "$home/state/fresh-ship.meta" \
    "window=fmtest:fm-fresh-ship" "worktree=$home/projects/fresh-ship" \
    "project=firstmate" "harness=claude" "kind=ship" "mode=no-mistakes" \
    "branch=fm/fresh-ship" "spawn_gen=s${old_epoch}.fs"
  printf 'working [at=%s]: awaiting validation\n' "$old_epoch" > "$home/state/fresh-ship.status"

  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
echo "no server running on /tmp/test-socket" >&2
exit 1
SH
  cat > "$fakebin/no-mistakes" <<'SH'
#!/usr/bin/env bash
exit 1
SH
  chmod +x "$fakebin/tmux" "$fakebin/no-mistakes"

  python3 - "$NM_HOME/state.sqlite" "$home/projects/fresh-ship" <<'PY'
import sqlite3, sys
db_path, repo_path = sys.argv[1:3]
with sqlite3.connect(db_path) as db:
    db.executescript("""
        CREATE TABLE repos (
            id TEXT PRIMARY KEY,
            working_path TEXT NOT NULL,
            default_branch TEXT,
            created_at INTEGER
        );
        CREATE TABLE runs (
            id TEXT PRIMARY KEY,
            repo_id TEXT NOT NULL,
            branch TEXT NOT NULL,
            head_sha TEXT NOT NULL,
            status TEXT NOT NULL,
            pr_url TEXT,
            gates_json TEXT,
            error TEXT,
            awaiting_agent_since INTEGER,
            created_at INTEGER
        );
        CREATE TABLE step_results (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            run_id TEXT NOT NULL,
            step_name TEXT NOT NULL,
            step_order INTEGER NOT NULL,
            status TEXT NOT NULL,
            exit_code INTEGER,
            duration_ms INTEGER,
            log_path TEXT,
            findings_json TEXT,
            error TEXT,
            started_at INTEGER,
            round_started_at INTEGER,
            completed_at INTEGER,
            last_activity_at INTEGER,
            last_activity TEXT,
            agent_pid INTEGER,
            auto_fix_limit INTEGER,
            ci_fix_attempts INTEGER,
            override_reason TEXT,
            skip_reason TEXT,
            approval_reason TEXT
        );
    """)
    db.execute("INSERT INTO repos (id, working_path, default_branch, created_at) VALUES ('repo-1', ?, 'main', 1775000000)", (repo_path,))
PY

  # Warm the zero-run no-mistakes status snapshot cache within FM_NM_SNAPSHOT_TTL.
  PATH="$fakebin:$PATH" FM_HOST_CACHE=off FM_NM_SNAPSHOT_TTL=60 \
    FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" \
    FM_SNAPSHOT_NOW="$now_iso" FM_SNAPSHOT_NOW_EPOCH="$now_epoch" \
    "$SNAPSHOT" --json >/dev/null || fail "failed to warm zero-run status snapshot cache"
  [ -f "$home/state/.nm-status-snapshot.json" ] \
    || fail "zero-run status snapshot cache file was not written"

  # A no-mistakes run starts within TTL for the stale-candidate ship.
  python3 - "$NM_HOME/state.sqlite" "$head_sha" <<'PY'
import sqlite3, sys
db_path, head_sha = sys.argv[1:3]
with sqlite3.connect(db_path) as db:
    db.execute(
        "INSERT INTO runs (id, repo_id, branch, head_sha, status, pr_url, gates_json, error, awaiting_agent_since, created_at) "
        "VALUES ('01M7HOMERUN000000000000001', 'repo-1', 'fm/fresh-ship', ?, 'running', '', '', '', 0, 1797335995)",
        (head_sha,),
    )
    db.execute(
        "INSERT INTO step_results (run_id, step_name, step_order, status, duration_ms, findings_json, log_path, last_activity_at, last_activity, override_reason, skip_reason) "
        "VALUES ('01M7HOMERUN000000000000001', 'review', 1, 'running', 0, '', '', 1797335998, 'reviewing', '', '')"
    )
PY

  out=$(PATH="$fakebin:$PATH" FM_HOST_CACHE=off FM_NM_SNAPSHOT_TTL=60 \
    FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" \
    FM_SNAPSHOT_NOW="$now_iso" FM_SNAPSHOT_NOW_EPOCH="$now_epoch" \
    "$SNAPSHOT" --secondmate-home-summary) \
    || fail "home summary failed when verifying candidate against fresh run"
  jq -e '
    .counts.skipped_stale == 0
    and ([.endpoints[].id] == ["fresh-ship"])
    and any(.active_children[]; .id == "fresh-ship" and .state == "working" and .source == "run-step")
    and (any(.omitted[]; .surface == "stale_tasks") | not)
  ' <<< "$out" >/dev/null \
    || fail "home summary omitted active ship using stale cached zero-run snapshot: $out"
  pass "home summary bypasses cached zero-run snapshot and retains active ship started within TTL"
}

test_home_summary_dangling_metadata_symlink_fails_closed() {
  local home now_iso now_epoch err_out
  home="$TMP_ROOT/dangling-meta-symlink-home"
  now_iso="2026-12-15T12:00:00Z"
  now_epoch=1797336000

  mkdir -p "$home/state" "$home/data" "$home/config" "$home/projects"
  home=$(cd "$home" && pwd -P)
  printf '# Seeded Firstmate home\n' > "$home/AGENTS.md"
  printf 'dangling\n' > "$home/.fm-secondmate-home"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"
  ln -s "$home/state/missing-target.meta" "$home/state/dangling.meta"

  if PATH="$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" \
      FM_SNAPSHOT_NOW="$now_iso" FM_SNAPSHOT_NOW_EPOCH="$now_epoch" \
      "$SNAPSHOT" --secondmate-home-summary > "$home/dangling-summary.json" 2>"$home/dangling-summary.err"; then
    fail "home summary silently dropped dangling metadata symlink instead of failing closed: $(cat "$home/dangling-summary.json")"
  fi
  err_out=$(cat "$home/dangling-summary.err")
  case "$err_out" in
    *dangling.meta*|*symlink*|*invalid*|*"task capture failed"*) ;;
    *) fail "dangling metadata symlink failure lacked disclosure on stderr: $err_out" ;;
  esac

  if PATH="$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" \
      FM_SNAPSHOT_NOW="$now_iso" FM_SNAPSHOT_NOW_EPOCH="$now_epoch" \
      "$WRITER" > /dev/null 2>"$home/dangling-writer.err"; then
    fail "home-summary writer published a ledger despite a dangling metadata symlink"
  fi
  [ ! -e "$home/state/home-summary.json" ] \
    || fail "home-summary writer wrote home-summary.json despite a dangling metadata symlink"

  if PATH="$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" \
      FM_SNAPSHOT_NOW="$now_iso" FM_SNAPSHOT_NOW_EPOCH="$now_epoch" \
      "$SNAPSHOT" --json > "$home/dangling-full.json" 2>"$home/dangling-full.err"; then
    fail "full --json snapshot silently dropped dangling metadata symlink: $(cat "$home/dangling-full.json")"
  fi

  if PATH="$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" \
      FM_SNAPSHOT_NOW="$now_iso" FM_SNAPSHOT_NOW_EPOCH="$now_epoch" \
      "$SNAPSHOT" --contribution-input > "$home/dangling-input.json" 2>"$home/dangling-input.err"; then
    fail "contribution input silently dropped dangling metadata symlink"
  fi
  grep -Fq 'dangling.meta' "$home/dangling-input.err" \
    || fail "contribution input did not identify the dangling record on stderr"

  rm -f "$home/state/dangling.meta"
  PATH="$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" \
    FM_SNAPSHOT_NOW="$now_iso" FM_SNAPSHOT_NOW_EPOCH="$now_epoch" \
    "$SNAPSHOT" --secondmate-home-summary > "$home/clean-summary.json" \
    || fail "home summary failed after removing dangling metadata symlink"
  jq -e '.valid == true and .counts.endpoints == 0' "$home/clean-summary.json" >/dev/null \
    || fail "home summary did not recover to valid empty inventory after removing dangling symlink: $(cat "$home/clean-summary.json")"
  pass "dangling metadata symlink is caught and disclosed rather than silently dropped with valid=true"
}

test_home_summary_stale_tmux_identity_and_live_server_retained() {
  local home fakebin now_iso now_epoch old_epoch self_ident recycled_ident out
  home="$TMP_ROOT/stale-tmux-identity-home"
  fakebin="$home/fakebin"
  now_iso="2026-12-15T12:00:00Z"
  now_epoch=1797336000
  old_epoch=$((now_epoch - 5 * 86400))

  mkdir -p "$home/state" "$home/data" "$home/config" "$home/projects/renamed-ship" "$fakebin"
  home=$(cd "$home" && pwd -P)
  printf '# Seeded Firstmate home\n' > "$home/AGENTS.md"
  printf 'tmux-id\n' > "$home/.fm-secondmate-home"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"
  fm_git_init_commit "$home/projects/renamed-ship"
  git -C "$home/projects/renamed-ship" checkout -q -b fm/renamed-ship

  self_ident=$(bash -c '. "$1"; id=$(fm_pid_identity "$2") && printf "%s" "$id" | tr "\t\n" "  "' _ "$ROOT/bin/fm-wake-lib.sh" "$$")
  [ -n "$self_ident" ] || fail "could not read current shell pid identity"
  # The recycled-server fixture must carry a well-formed identity in this
  # host's own family (proc starttime on Linux, ps lstart elsewhere): free
  # placeholder text is not comparable to a proc-family identity and would
  # stay retained on Linux instead of proving replacement.
  recycled_ident=$(bash -c '. "$1"; id=$(fm_pid_identity 1) && printf "%s" "$id" | tr "\t\n" "  "' _ "$ROOT/bin/fm-wake-lib.sh")
  [ -n "$recycled_ident" ] && [ "$recycled_ident" != "$self_ident" ] \
    || fail "could not read a distinct earlier-process pid identity"

  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  list-panes)
    if [ "${TMUX_MODE:-live}" = absent ]; then
      echo "no server running on /tmp/test-socket" >&2
      exit 1
    fi
    printf 'other-sess\037@42\0371\037%%42\0370\037renamed-scout-win\037%s\n' "${TMUX_LIVE_PID:-999999}"
    printf 'fmtest\037@43\0372\037%%43\0370\037renamed-ship-win\037%s\n' "${TMUX_LIVE_PID:-999999}"
    printf 'other-sess\037@44\0373\037%%44\0370\037wid-only-win\037%s\n' "${TMUX_LIVE_PID:-999999}"
    ;;
  display-message)
    if [ "${TMUX_MODE:-live}" = absent ]; then
      echo "no server running on /tmp/test-socket" >&2
      exit 1
    fi
    printf '%s\n' "${TMUX_LIVE_PID:-999999}"
    ;;
  *) exit 1 ;;
esac
SH
  cat > "$fakebin/no-mistakes" <<'SH'
#!/usr/bin/env bash
printf 'current_branch: fm/renamed-ship\nruns_on_current_branch: 0\n'
SH
  chmod +x "$fakebin/tmux" "$fakebin/no-mistakes"

  # 1. Renamed/moved scout (@42), zero-run renamed ship (@43), targetless wid-only (@44),
  #    malformed wid, incomplete server identity, live replacement-server conflict, and truly gone (@99).
  fm_write_meta "$home/state/renamed-scout.meta" \
    "kind=scout" "backend=tmux" "window=fmtest:old-scout-name" "tmux_window_id=@42" \
    "spawn_gen=s${old_epoch}.rs"
  fm_write_meta "$home/state/renamed-ship.meta" \
    "kind=ship" "backend=tmux" "window=fmtest:old-ship-name" "tmux_window_id=@43" \
    "worktree=$home/projects/renamed-ship" "branch=fm/renamed-ship" "mode=no-mistakes" \
    "spawn_gen=s${old_epoch}.rsh"
  fm_write_meta "$home/state/wid-only.meta" \
    "kind=scout" "backend=tmux" "tmux_window_id=@44" "spawn_gen=s${old_epoch}.wo"
  fm_write_meta "$home/state/bad-wid.meta" \
    "kind=scout" "backend=tmux" "window=fmtest:gone-bad-wid" "tmux_window_id=not-a-wid" \
    "spawn_gen=s${old_epoch}.bw"
  fm_write_meta "$home/state/partial-srv.meta" \
    "kind=scout" "backend=tmux" "window=fmtest:gone-partial" "tmux_server_pid=12345" \
    "spawn_gen=s${old_epoch}.ps"
  fm_write_meta "$home/state/other-live-srv.meta" \
    "kind=scout" "backend=tmux" "window=fmtest:gone-other-srv" "tmux_window_id=@77" \
    "tmux_server_pid=$$" "tmux_server_identity=$self_ident" "spawn_gen=s${old_epoch}.ols"
  fm_write_meta "$home/state/truly-gone.meta" \
    "kind=scout" "backend=tmux" "window=fmtest:truly-gone" "tmux_window_id=@99" \
    "tmux_server_pid=999999" "tmux_server_identity=same-server" "spawn_gen=s${old_epoch}.tg"

  out=$(PATH="$fakebin:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" \
    TMUX_MODE=live TMUX_LIVE_PID=999999 \
    FM_SNAPSHOT_NOW="$now_iso" FM_SNAPSHOT_NOW_EPOCH="$now_epoch" \
    "$SNAPSHOT" --secondmate-home-summary) \
    || fail "home summary failed on tmux identity checks"
  jq -e '
    .counts.skipped_stale == 1
    and ([.endpoints[].id] | sort) == ["bad-wid","other-live-srv","partial-srv","renamed-scout","renamed-ship","wid-only"]
  ' <<< "$out" >/dev/null \
    || fail "renamed/moved/live-server tmux tasks were falsely skipped: $out"

  # 2. Socket absent ("no server running"): live recorded server PID+identity must stay retained,
  #    while a recycled/mismatched server identity is skipped.
  rm -f "$home/state"/*.meta
  fm_write_meta "$home/state/unlinked-live.meta" \
    "kind=scout" "backend=tmux" "window=fmtest:unlinked-live" "tmux_window_id=@50" \
    "tmux_server_pid=$$" "tmux_server_identity=$self_ident" "spawn_gen=s${old_epoch}.ul"
  fm_write_meta "$home/state/recycled-srv.meta" \
    "kind=scout" "backend=tmux" "window=fmtest:recycled-srv" "tmux_window_id=@51" \
    "tmux_server_pid=$$" "tmux_server_identity=$recycled_ident" "spawn_gen=s${old_epoch}.rc"
  out=$(PATH="$fakebin:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" \
    TMUX_MODE=absent \
    FM_SNAPSHOT_NOW="$now_iso" FM_SNAPSHOT_NOW_EPOCH="$now_epoch" \
    "$SNAPSHOT" --secondmate-home-summary) \
    || fail "home summary failed on unlinked tmux server check"
  jq -e '
    .counts.skipped_stale == 1
    and ([.endpoints[].id]) == ["unlinked-live"]
  ' <<< "$out" >/dev/null \
    || fail "unlinked live tmux server was skipped or recycled server was not skipped: $out"

  pass "tmux_window_id and live recorded tmux server identity prevent false stale omission"
}

test_home_summary_stale_orca_requires_fresh_consistent_list() {
  local home fakebin now_iso now_epoch old_epoch out payload
  home="$TMP_ROOT/stale-orca-list-home"
  fakebin="$home/fakebin"
  now_iso="2026-12-15T12:00:00Z"
  now_epoch=1797336000
  old_epoch=$((now_epoch - 5 * 86400))

  mkdir -p "$home/state" "$home/data" "$home/config" "$home/projects" "$home/cache" "$fakebin"
  home=$(cd "$home" && pwd -P)
  printf '# Seeded Firstmate home\n' > "$home/AGENTS.md"
  printf 'orca-list\n' > "$home/.fm-secondmate-home"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"

  cat > "$fakebin/orca" <<'SH'
#!/usr/bin/env bash
[ "$*" = "terminal list --json --limit 5000" ] || exit 1
cat "${FM_ORCA_LIST_FILE:?}"
SH
  chmod +x "$fakebin/orca"

  fm_write_meta "$home/state/orca-live.meta" \
    "kind=scout" "backend=orca" "terminal=term-live" "spawn_gen=s${old_epoch}.ol"

  for payload in \
    '{"ok":true,"result":{"terminals":[],"truncated":false,"totalCount":1}}' \
    '{"ok":true,"result":{"terminals":[{"title":"missing-id"}],"truncated":false,"totalCount":1}}' \
    '{"ok":true,"result":{"terminals":[{"handle":"term-other"},{"handle":"term-other"}],"truncated":false,"totalCount":2}}'; do
    printf '%s\n' "$payload" > "$home/list.json"
    out=$(PATH="$fakebin:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" \
      FM_ORCA_CLI_CACHE=1 FM_ORCA_CLI_CACHE_TTL=60 FM_ORCA_CLI_CACHE_DIR="$home/cache" \
      FM_ORCA_LIST_FILE="$home/list.json" \
      FM_SNAPSHOT_NOW="$now_iso" FM_SNAPSHOT_NOW_EPOCH="$now_epoch" \
      "$SNAPSHOT" --secondmate-home-summary) \
      || fail "home summary failed on untrusted Orca list: $payload"
    jq -e '.counts.skipped_stale == 0 and [.endpoints[].id] == ["orca-live"]' <<< "$out" >/dev/null \
      || fail "untrusted Orca list falsely skipped orca-live ($payload): $out"
  done

  # Warm a stale cached empty Orca list, then publish term-live in the live list.
  printf '%s\n' '{"ok":true,"result":{"terminals":[],"truncated":false,"totalCount":0}}' > "$home/list.json"
  PATH="$fakebin:$PATH" FM_ORCA_CLI_CACHE=1 FM_ORCA_CLI_CACHE_TTL=60 \
    FM_ORCA_CLI_CACHE_DIR="$home/cache" FM_ORCA_LIST_FILE="$home/list.json" \
    bash -c '. "$1"; fm_orca_terminal_exists term-live' _ "$ROOT/bin/fm-orca-cli-cache.sh" >/dev/null 2>&1 || true
  printf '%s\n' '{"ok":true,"result":{"terminals":[{"handle":"term-live"}],"truncated":false,"totalCount":1}}' > "$home/list.json"
  out=$(PATH="$fakebin:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" \
    FM_ORCA_CLI_CACHE=1 FM_ORCA_CLI_CACHE_TTL=60 FM_ORCA_CLI_CACHE_DIR="$home/cache" \
    FM_ORCA_LIST_FILE="$home/list.json" \
    FM_SNAPSHOT_NOW="$now_iso" FM_SNAPSHOT_NOW_EPOCH="$now_epoch" \
    "$SNAPSHOT" --secondmate-home-summary) \
    || fail "home summary failed when bypassing stale cached Orca list"
  jq -e '.counts.skipped_stale == 0 and [.endpoints[].id] == ["orca-live"]' <<< "$out" >/dev/null \
    || fail "home summary trusted stale cached empty Orca list and skipped term-live: $out"

  # Fresh consistent list omitting term-live does skip the stale record.
  printf '%s\n' '{"ok":true,"result":{"terminals":[{"handle":"term-other"}],"truncated":false,"totalCount":1}}' > "$home/list.json"
  out=$(PATH="$fakebin:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" \
    FM_ORCA_CLI_CACHE=1 FM_ORCA_CLI_CACHE_TTL=60 FM_ORCA_CLI_CACHE_DIR="$home/cache" \
    FM_ORCA_LIST_FILE="$home/list.json" \
    FM_SNAPSHOT_NOW="$now_iso" FM_SNAPSHOT_NOW_EPOCH="$now_epoch" \
    "$SNAPSHOT" --secondmate-home-summary) \
    || fail "home summary failed on fresh consistent Orca list"
  jq -e '.counts.skipped_stale == 1 and .endpoints == []' <<< "$out" >/dev/null \
    || fail "fresh consistent Orca list did not skip confirmed-absent stale task: $out"

  pass "Orca stale screening requires fresh, count-consistent lists with valid unique identities"
}

test_home_summary_stale_same_gen_meta_edit_reloads_status() {
  local home fakebin now_iso now_epoch old_epoch out
  home="$TMP_ROOT/stale-same-gen-reload-home"
  fakebin="$home/fakebin"
  now_iso="2026-12-15T12:00:00Z"
  now_epoch=1797336000
  old_epoch=$((now_epoch - 5 * 86400))

  mkdir -p "$home/state" "$home/data" "$home/config" "$home/projects/trigger-ship" "$fakebin"
  home=$(cd "$home" && pwd -P)
  printf '# Seeded Firstmate home\n' > "$home/AGENTS.md"
  printf 'same-gen\n' > "$home/.fm-secondmate-home"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"
  fm_git_init_commit "$home/projects/trigger-ship"
  git -C "$home/projects/trigger-ship" checkout -q -b fm/trigger-ship

  fm_write_meta "$home/state/trigger-ship.meta" \
    "kind=ship" "backend=tmux" "window=fmtest:fm-trigger-ship" \
    "worktree=$home/projects/trigger-ship" "branch=fm/trigger-ship" "mode=no-mistakes" \
    "spawn_gen=s${old_epoch}.ts"
  fm_write_meta "$home/state/edited-scout.meta" \
    "kind=scout" "backend=tmux" "window=fmtest:fm-edited-scout" \
    "spawn_gen=s${old_epoch}.es"

  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
echo "no server running on /tmp/test-socket" >&2
exit 1
SH
  # During the ship run check (after initial capture, before snapshot_filter_stale_metas),
  # perform a same-generation metadata edit AND append a new keyed blocker to edited-scout.
  cat > "$fakebin/no-mistakes" <<'SH'
#!/usr/bin/env bash
if [ ! -f "$FM_HOME/mutated" ]; then
  : > "$FM_HOME/mutated"
  printf 'note=same-gen-edit\n' >> "$FM_HOME/state/edited-scout.meta"
  printf 'blocked [key=same-gen-blocker]: waiting on approval\n' >> "$FM_HOME/state/edited-scout.status"
fi
printf 'current_branch: fm/trigger-ship\nruns_on_current_branch: 0\n'
SH
  chmod +x "$fakebin/tmux" "$fakebin/no-mistakes"

  out=$(PATH="$fakebin:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" \
    FM_SNAPSHOT_NOW="$now_iso" FM_SNAPSHOT_NOW_EPOCH="$now_epoch" \
    "$SNAPSHOT" --secondmate-home-summary) \
    || fail "home summary failed after same-generation meta and status edit"
  jq -e '
    .counts.skipped_stale == 1
    and [.endpoints[].id] == ["edited-scout"]
    and any(.decisions_open[]; .id == "edited-scout" and .key == "same-gen-blocker" and .verb == "blocked")
  ' <<< "$out" >/dev/null \
    || fail "same-generation metadata edit dropped newly appended keyed blocker: $out"
  pass "same-generation metadata edit still reloads changed status and surfaces open decisions"
}

test_home_summary_stale_prescreen_unstamps_colon_at_handoffs() {
  local home fakebin now_iso now_epoch old_epoch out
  home="$TMP_ROOT/stale-colon-at-home"
  fakebin="$home/fakebin"
  now_iso="2026-12-15T12:00:00Z"
  now_epoch=1797336000
  old_epoch=$((now_epoch - 5 * 86400))

  mkdir -p "$home/state" "$home/data" "$home/config" "$home/projects" "$fakebin"
  home=$(cd "$home" && pwd -P)
  printf '# Seeded Firstmate home\n' > "$home/AGENTS.md"
  printf 'colon-at\n' > "$home/.fm-secondmate-home"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"

  fm_write_meta "$home/state/gitlab-done.meta" "kind=scout" "backend=tmux" "spawn_gen=s${old_epoch}.gl"
  printf 'done [at=10:30]: PR https://gitlab.example/o/r/-/merge_requests/42 checks green\n' \
    > "$home/state/gitlab-done.status"
  fm_write_meta "$home/state/forgejo-done.meta" "kind=scout" "backend=tmux" "spawn_gen=s${old_epoch}.fj"
  printf 'done [at=10:30]: PR https://forgejo.example/o/r/pulls/42 checks green\n' \
    > "$home/state/forgejo-done.status"
  fm_write_meta "$home/state/gerrit-done.meta" "kind=scout" "backend=tmux" "spawn_gen=s${old_epoch}.gr"
  printf 'done [at=10:30]: PR https://gerrit.example/c/project/+/42 published for review\n' \
    > "$home/state/gerrit-done.status"

  out=$(PATH="$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" \
    FM_SNAPSHOT_NOW="$now_iso" FM_SNAPSHOT_NOW_EPOCH="$now_epoch" \
    "$SNAPSHOT" --secondmate-home-summary) \
    || fail "home summary failed on colon-stamped PR handoffs"
  jq -e '
    .counts.skipped_stale == 0
    and ([.endpoints[].id] | sort) == ["forgejo-done","gerrit-done","gitlab-done"]
  ' <<< "$out" >/dev/null \
    || fail "colon-stamped GitLab/Forgejo/Gerrit done handoffs were falsely skipped: $out"
  pass "stale prescreen unstamps [at=HH:MM] before parsing explicit PR handoffs"
}

test_home_summary_stale_check_has_no_timed_wrapper() {
  local home fakebin now_iso now_epoch old_epoch real_sleep out
  home="$TMP_ROOT/stale-no-timed-wrapper-home"
  fakebin="$home/fakebin"
  now_iso="2026-12-15T12:00:00Z"
  now_epoch=1797336000
  old_epoch=$((now_epoch - 5 * 86400))
  real_sleep=$(command -v sleep)

  mkdir -p "$home/state" "$home/data" "$home/config" "$home/projects" "$home/cache" "$fakebin"
  home=$(cd "$home" && pwd -P)
  printf '# Seeded Firstmate home\n' > "$home/AGENTS.md"
  printf 'no-wrap\n' > "$home/.fm-secondmate-home"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"

  fm_write_meta "$home/state/orca-old.meta" \
    "kind=scout" "backend=orca" "terminal=term-gone" "spawn_gen=s${old_epoch}.ow"

  cat > "$fakebin/orca" <<'SH'
#!/usr/bin/env bash
[ "$*" = "terminal list --json --limit 5000" ] || exit 1
printf '{"ok":true,"result":{"terminals":[{"handle":"term-other"}],"truncated":false,"totalCount":1}}\n'
SH
  cat > "$fakebin/sleep" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${FM_SLEEP_LOG:?}"
exec "${FM_REAL_SLEEP:?}" "$@"
SH
  chmod +x "$fakebin/orca" "$fakebin/sleep"
  : > "$home/sleep.log"

  out=$(PATH="$fakebin:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" \
    FM_ORCA_CLI_CACHE=1 FM_ORCA_CLI_CACHE_DIR="$home/cache" \
    FM_SNAPSHOT_ENDPOINT_TIMEOUT=42 \
    FM_SLEEP_LOG="$home/sleep.log" FM_REAL_SLEEP="$real_sleep" \
    FM_SNAPSHOT_NOW="$now_iso" FM_SNAPSHOT_NOW_EPOCH="$now_epoch" \
    "$SNAPSHOT" --secondmate-home-summary) \
    || fail "home summary failed on Orca stale check without timed wrapper"
  jq -e '.counts.skipped_stale == 1 and .endpoints == []' <<< "$out" >/dev/null \
    || fail "stale Orca scout was not skipped: $out"
  if grep -Fqx '42' "$home/sleep.log"; then
    fail "stale endpoint screening spawned a timeout watchdog (sleep 42): $(cat "$home/sleep.log")"
  fi
  pass "stale endpoint screening completes without spawning a timeout watchdog"
}

test_home_summary_stale_orca_grep_error_retains_task() {
  local home fakebin now_iso now_epoch old_epoch real_grep out
  home="$TMP_ROOT/stale-orca-grep-err-home"
  fakebin="$home/fakebin"
  now_iso="2026-12-15T12:00:00Z"
  now_epoch=1797336000
  old_epoch=$((now_epoch - 5 * 86400))
  real_grep=$(command -v grep)

  mkdir -p "$home/state" "$home/data" "$home/config" "$home/projects" "$home/cache" "$fakebin"
  home=$(cd "$home" && pwd -P)
  printf '# Seeded Firstmate home\n' > "$home/AGENTS.md"
  printf 'orca-grep-err\n' > "$home/.fm-secondmate-home"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"

  fm_write_meta "$home/state/live-tty.meta" \
    "kind=scout" "backend=orca" "terminal=term-live" "spawn_gen=s${old_epoch}.lt"

  cat > "$fakebin/orca" <<'SH'
#!/usr/bin/env bash
[ "$*" = "terminal list --json --limit 5000" ] || exit 1
printf '{"ok":true,"result":{"terminals":[{"handle":"term-live","id":"unique"}],"truncated":false,"totalCount":1}}\n'
SH
  cat > "$fakebin/grep" <<'SH'
#!/usr/bin/env bash
for arg in "$@"; do
  case "$arg" in
    */orca-terminals.list)
      cp "$arg" "${FM_GREP_EVIDENCE:?}" 2>/dev/null || true
      exit 2
      ;;
  esac
done
exec "${FM_REAL_GREP:?}" "$@"
SH
  chmod +x "$fakebin/orca" "$fakebin/grep"

  out=$(PATH="$fakebin:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" \
    FM_ORCA_CLI_CACHE=1 FM_ORCA_CLI_CACHE_DIR="$home/cache" \
    FM_REAL_GREP="$real_grep" FM_GREP_EVIDENCE="$home/seen-list.txt" \
    FM_SNAPSHOT_NOW="$now_iso" FM_SNAPSHOT_NOW_EPOCH="$now_epoch" \
    "$SNAPSHOT" --secondmate-home-summary) \
    || fail "home summary failed when Orca list grep returned read error 2"
  [ -s "$home/seen-list.txt" ] || fail "grep shim never observed orca-terminals.list"
  jq -e '.counts.skipped_stale == 0 and [.endpoints[].id] == ["live-tty"]' <<< "$out" >/dev/null \
    || fail "Orca grep exit 2 was treated as terminal absence: $out"
  pass "Orca list grep read error (exit 2) retains task instead of treating it as absent"
}

test_home_summary_stale_ps_error_retains_live_tmux_server() {
  local home fakebin now_iso now_epoch old_epoch real_ps self_ident out mode ps_mode
  home="$TMP_ROOT/stale-ps-err-home"
  fakebin="$home/fakebin"
  now_iso="2026-12-15T12:00:00Z"
  now_epoch=1797336000
  old_epoch=$((now_epoch - 5 * 86400))
  real_ps=$(command -v ps)

  mkdir -p "$home/state" "$home/data" "$home/config" "$home/projects" "$fakebin"
  home=$(cd "$home" && pwd -P)
  printf '# Seeded Firstmate home\n' > "$home/AGENTS.md"
  printf 'ps-err\n' > "$home/.fm-secondmate-home"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"

  self_ident=$(bash -c '. "$1"; id=$(fm_pid_identity "$2") && printf "%s" "$id" | tr "\t\n" "  "' _ "$ROOT/bin/fm-wake-lib.sh" "$$")
  [ -n "$self_ident" ] || fail "could not read current shell pid identity"

  fm_write_meta "$home/state/live-server.meta" \
    "kind=scout" "backend=tmux" "window=fmtest:fm-live-server" "tmux_window_id=@60" \
    "tmux_server_pid=$$" "tmux_server_identity=$self_ident" "spawn_gen=s${old_epoch}.ls"

  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  list-panes)
    if [ "${TMUX_MODE:-absent}" = absent ]; then
      echo "no server running on /tmp/test-socket" >&2
      exit 1
    fi
    printf 'fmtest\037@1\0371\037%%1\0370\037other\n'
    ;;
  display-message)
    [ "${TMUX_MODE:-absent}" = live ] || exit 1
    printf '88888\n'
    ;;
  *) exit 1 ;;
esac
SH
  cat > "$fakebin/ps" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = -p ] && [ "${3:-}" = -o ] && [ "${4:-}" = pid= ]; then
  case ",${2:-}," in
    *",${FM_TARGET_PID:?},"*)
      case "${FM_PS_MODE:?}" in
        err2) exit 2 ;;
        err1-stderr) echo "ps: temporary failure" >&2; exit 1 ;;
        missing-self) exit 0 ;;
        only-self)
          self_pid=${2%%,*}
          printf '%s\n' "$self_pid"
          exit 0
          ;;
      esac
      ;;
  esac
fi
exec "${FM_REAL_PS:?}" "$@"
SH
  chmod +x "$fakebin/tmux" "$fakebin/ps"

  # Every indeterminate ps failure must retain live-server under both absent-socket and replacement-server inventories.
  for mode in absent live; do
    for ps_mode in err2 err1-stderr missing-self; do
      out=$(PATH="$fakebin:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" \
        FM_PROC_ROOT_OVERRIDE="$home/no-proc" \
        TMUX_MODE="$mode" FM_REAL_PS="$real_ps" FM_TARGET_PID="$$" FM_PS_MODE="$ps_mode" \
        FM_SNAPSHOT_NOW="$now_iso" FM_SNAPSHOT_NOW_EPOCH="$now_epoch" \
        "$SNAPSHOT" --secondmate-home-summary) \
        || fail "home summary failed on indeterminate ps ($mode/$ps_mode)"
      jq -e '.counts.skipped_stale == 0 and [.endpoints[].id] == ["live-server"]' <<< "$out" >/dev/null \
        || fail "indeterminate ps ($mode/$ps_mode) hid live recorded tmux server: $out"
    done
  done

  # Affirmative ps proof (exit 0, empty stderr, sees $$ and omits spid) skips the absent server record.
  out=$(PATH="$fakebin:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" \
    FM_PROC_ROOT_OVERRIDE="$home/no-proc" \
    TMUX_MODE=absent FM_REAL_PS="$real_ps" FM_TARGET_PID="$$" FM_PS_MODE=only-self \
    FM_SNAPSHOT_NOW="$now_iso" FM_SNAPSHOT_NOW_EPOCH="$now_epoch" \
    "$SNAPSHOT" --secondmate-home-summary) \
    || fail "home summary failed on affirmative missing-PID ps proof"
  jq -e '.counts.skipped_stale == 1 and .endpoints == []' <<< "$out" >/dev/null \
    || fail "affirmative missing-PID ps proof did not skip stale record: $out"

  pass "indeterminate ps reads retain live tmux server while affirmative missing-PID proof skips"
}

test_stale_decision_fold_three_states() {
  local home="$TMP_ROOT/stale-fold-states" probe
  mkdir -p "$home/dir.status"
  printf 'blocked [key=access]: missing access\n' > "$home/open.status"
  printf 'working: running\ndone: PR https://github.com/o/r/pull/7 ready\n' > "$home/done.status"
  ln -s "$home/open.status" "$home/link.status"

  fold_probe() {
    bash -c '. "$1"; v=UNSET; status_open_decisions_into v "$2" scout; printf "%s|%s" "$?" "$v"' \
      _ "$ROOT/bin/fm-classify-lib.sh" "$1"
  }
  done_probe() {
    bash -c '. "$1"; v=UNSET; status_latest_done_pr_into v "$2"; printf "%s|%s" "$?" "$v"' \
      _ "$ROOT/bin/fm-classify-lib.sh" "$1"
  }

  probe=$(fold_probe "$home/open.status")
  case "$probe" in
    '0|'*access*) ;;
    *) fail "a complete fold did not prove its open decision: $probe" ;;
  esac
  probe=$(fold_probe "$home/absent.status")
  [ "$probe" = '0|' ] || fail "an absent status file did not prove an empty fold: $probe"
  probe=$(fold_probe "$home/dir.status")
  [ "$probe" = '1|' ] || fail "a non-regular status record was folded as empty: $probe"
  probe=$(fold_probe "$home/link.status")
  [ "$probe" = '1|' ] || fail "a symlinked status record was folded as empty: $probe"

  probe=$(done_probe "$home/done.status")
  [ "$probe" = '0|https://github.com/o/r/pull/7' ] \
    || fail "a complete status read did not prove its done PR: $probe"
  probe=$(done_probe "$home/absent.status")
  [ "$probe" = '0|' ] || fail "an absent status file did not prove no done PR: $probe"
  probe=$(done_probe "$home/dir.status")
  [ "$probe" = '1|' ] || fail "a non-regular status record proved no done PR: $probe"

  if [ "$(id -u)" -ne 0 ]; then
    mkdir -p "$home/sealed"
    cp "$home/open.status" "$home/sealed/task.status"
    chmod 0444 "$home/sealed"
    probe=$(fold_probe "$home/sealed/task.status")
    chmod 0755 "$home/sealed"
    [ "$probe" = '1|' ] || fail "an unsearchable parent directory proved an empty fold: $probe"
    probe=$(done_probe "$home/sealed/task.status")
    case "$probe" in
      '1|'*) fail "a searchable again status record stayed unknown: $probe" ;;
    esac
  fi

  pass "decision fold and done-PR reads answer present, absent, or unknown without folding a failed read as empty"
}

test_home_summary_stale_unlistable_state_fails_closed() {
  local home fakebin now_iso now_epoch old_epoch out rc
  home="$TMP_ROOT/stale-unlistable-home"
  fakebin="$home/fakebin"
  now_iso="2026-12-15T12:00:00Z"
  now_epoch=1797336000
  old_epoch=$((now_epoch - 5 * 86400))
  if [ "$(id -u)" -eq 0 ]; then
    pass "unlistable state refusal is not exercisable as root"
    return 0
  fi

  mkdir -p "$home/state" "$home/data" "$home/config" "$home/projects" "$home/cache" "$fakebin"
  home=$(cd "$home" && pwd -P)
  printf '# Seeded Firstmate home\n' > "$home/AGENTS.md"
  printf 'unlistable\n' > "$home/.fm-secondmate-home"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"
  fm_write_meta "$home/state/hidden-scout.meta" \
    "kind=scout" "backend=orca" "terminal=term-gone" "spawn_gen=s${old_epoch}.hs"
  cat > "$fakebin/orca" <<'SH'
#!/usr/bin/env bash
[ "$*" = "terminal list --json --limit 5000" ] || exit 1
printf '{"ok":true,"result":{"terminals":[],"truncated":false,"totalCount":0}}\n'
SH
  chmod +x "$fakebin/orca"

  chmod 0111 "$home/state"
  rc=0
  out=$(PATH="$fakebin:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" \
    FM_ORCA_CLI_CACHE=1 FM_ORCA_CLI_CACHE_DIR="$home/cache" \
    FM_SNAPSHOT_NOW="$now_iso" FM_SNAPSHOT_NOW_EPOCH="$now_epoch" \
    "$SNAPSHOT" --secondmate-home-summary 2>"$home/snapshot.err") || rc=$?
  chmod 0755 "$home/state"
  [ "$rc" -ne 0 ] || fail "an unlistable state directory published a summary: $out"
  grep -Fq 'not listable' "$home/snapshot.err" \
    || fail "an unlistable state directory was not the refusal reason: $(cat "$home/snapshot.err")"

  out=$(PATH="$fakebin:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" \
    FM_ORCA_CLI_CACHE=1 FM_ORCA_CLI_CACHE_DIR="$home/cache" \
    FM_SNAPSHOT_NOW="$now_iso" FM_SNAPSHOT_NOW_EPOCH="$now_epoch" \
    "$SNAPSHOT" --secondmate-home-summary) \
    || fail "home summary failed once the state directory was listable again"
  jq -e '.counts.skipped_stale == 1 and .endpoints == []' <<< "$out" >/dev/null \
    || fail "a listable state directory did not resume proven stale omission: $out"

  pass "an unlistable state directory refuses the summary instead of reading as zero tasks"
}

test_home_summary_stale_unreadable_records_fail_closed() {
  local home fakebin now_iso now_epoch old_epoch out rc
  home="$TMP_ROOT/stale-unreadable-home"
  fakebin="$home/fakebin"
  now_iso="2026-12-15T12:00:00Z"
  now_epoch=1797336000
  old_epoch=$((now_epoch - 5 * 86400))
  if [ "$(id -u)" -eq 0 ]; then
    pass "unreadable record refusal is not exercisable as root"
    return 0
  fi

  mkdir -p "$home/state" "$home/data" "$home/config" "$home/projects" "$home/cache" "$fakebin"
  home=$(cd "$home" && pwd -P)
  printf '# Seeded Firstmate home\n' > "$home/AGENTS.md"
  printf 'unreadable\n' > "$home/.fm-secondmate-home"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"
  fm_write_meta "$home/state/locked-scout.meta" \
    "kind=scout" "backend=orca" "terminal=term-gone" "spawn_gen=s${old_epoch}.ls"
  printf 'working: running\n' > "$home/state/locked-scout.status"
  cat > "$fakebin/orca" <<'SH'
#!/usr/bin/env bash
[ "$*" = "terminal list --json --limit 5000" ] || exit 1
printf '{"ok":true,"result":{"terminals":[],"truncated":false,"totalCount":0}}\n'
SH
  chmod +x "$fakebin/orca"

  chmod 0000 "$home/state/locked-scout.meta"
  rc=0
  out=$(PATH="$fakebin:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" \
    FM_ORCA_CLI_CACHE=1 FM_ORCA_CLI_CACHE_DIR="$home/cache" \
    FM_SNAPSHOT_NOW="$now_iso" FM_SNAPSHOT_NOW_EPOCH="$now_epoch" \
    "$SNAPSHOT" --secondmate-home-summary 2>/dev/null) || rc=$?
  chmod 0644 "$home/state/locked-scout.meta"
  [ "$rc" -ne 0 ] || fail "an unreadable metadata record published a summary: $out"

  chmod 0000 "$home/state/locked-scout.status"
  rc=0
  out=$(PATH="$fakebin:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" \
    FM_ORCA_CLI_CACHE=1 FM_ORCA_CLI_CACHE_DIR="$home/cache" \
    FM_SNAPSHOT_NOW="$now_iso" FM_SNAPSHOT_NOW_EPOCH="$now_epoch" \
    "$SNAPSHOT" --secondmate-home-summary 2>/dev/null) || rc=$?
  chmod 0644 "$home/state/locked-scout.status"
  [ "$rc" -ne 0 ] || fail "an unreadable status record published a summary: $out"

  pass "unreadable metadata or status records refuse the summary instead of reading as absent"
}

test_home_summary_stale_partial_tmux_inventory_retains() {
  local home fakebin now_iso now_epoch old_epoch out mode
  home="$TMP_ROOT/stale-partial-tmux-home"
  fakebin="$home/fakebin"
  now_iso="2026-12-15T12:00:00Z"
  now_epoch=1797336000
  old_epoch=$((now_epoch - 5 * 86400))

  mkdir -p "$home/state" "$home/data" "$home/config" "$home/projects" "$fakebin"
  home=$(cd "$home" && pwd -P)
  printf '# Seeded Firstmate home\n' > "$home/AGENTS.md"
  printf 'partial-tmux\n' > "$home/.fm-secondmate-home"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"
  fm_write_meta "$home/state/gone-scout.meta" \
    "kind=scout" "backend=tmux" "window=fmtest:gone-scout" "tmux_window_id=@99" \
    "spawn_gen=s${old_epoch}.gs"

  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  list-panes)
    case "${TMUX_PARTIAL_MODE:?}" in
      complete)
        printf 'fmtest\037@1\0371\037%%1\0370\037other\n'
        ;;
      truncated)
        printf 'fmtest\037@1\0371\037%%1\0370\037other\n'
        printf 'fmtest\037@9\0371'
        ;;
      diag)
        printf 'fmtest\037@1\0371\037%%1\0370\037other\n'
        echo "tmux: partial inventory" >&2
        ;;
      malformed)
        printf 'fmtest\037BADID\0371\037%%9\0370\037other\n'
        ;;
      *) exit 1 ;;
    esac
    ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$fakebin/tmux"

  for mode in truncated diag malformed; do
    out=$(PATH="$fakebin:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" \
      TMUX_PARTIAL_MODE="$mode" \
      FM_SNAPSHOT_NOW="$now_iso" FM_SNAPSHOT_NOW_EPOCH="$now_epoch" \
      "$SNAPSHOT" --secondmate-home-summary) \
      || fail "home summary failed on partial tmux inventory ($mode)"
    jq -e '.counts.skipped_stale == 0 and [.endpoints[].id] == ["gone-scout"]' <<< "$out" >/dev/null \
      || fail "a partial tmux inventory ($mode) proved endpoint absence: $out"
  done

  out=$(PATH="$fakebin:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" \
    TMUX_PARTIAL_MODE=complete \
    FM_SNAPSHOT_NOW="$now_iso" FM_SNAPSHOT_NOW_EPOCH="$now_epoch" \
    "$SNAPSHOT" --secondmate-home-summary) \
    || fail "home summary failed on a complete tmux inventory"
  jq -e '.counts.skipped_stale == 1 and .endpoints == []' <<< "$out" >/dev/null \
    || fail "a complete tmux inventory did not prove endpoint absence: $out"

  pass "only a complete, cleanly read tmux inventory can prove endpoint absence"
}

test_home_summary_stale_uncomparable_identity_retains() {
  local home fakebin now_iso now_epoch old_epoch real_ps self_ident out mode
  home="$TMP_ROOT/stale-identity-shape-home"
  fakebin="$home/fakebin"
  now_iso="2026-12-15T12:00:00Z"
  now_epoch=1797336000
  old_epoch=$((now_epoch - 5 * 86400))
  real_ps=$(command -v ps)

  mkdir -p "$home/state" "$home/data" "$home/config" "$home/projects" "$home/no-proc" "$fakebin"
  home=$(cd "$home" && pwd -P)
  printf '# Seeded Firstmate home\n' > "$home/AGENTS.md"
  printf 'identity-shape\n' > "$home/.fm-secondmate-home"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"
  self_ident=$(bash -c '. "$1"; id=$(fm_pid_identity "$2") && printf "%s" "$id" | tr "\t\n" "  "' _ "$ROOT/bin/fm-wake-lib.sh" "$$")
  [ -n "$self_ident" ] || fail "could not read current shell pid identity"
  fm_write_meta "$home/state/live-server.meta" \
    "kind=scout" "backend=tmux" "window=fmtest:fm-live-server" "tmux_window_id=@60" \
    "tmux_server_pid=$$" "tmux_server_identity=$self_ident" "spawn_gen=s${old_epoch}.ls"

  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  list-panes) printf 'fmtest\037@1\0371\037%%1\0370\037other\n' ;;
  *) exit 1 ;;
esac
SH
  cat > "$fakebin/ps" <<'SH'
#!/usr/bin/env bash
case "$*" in
  *" -o pid="*)
    printf '%s\n' "${2%%,*}"
    case "${FM_PS_SHAPE_MODE:?}" in
      question) printf '%s\n' "${2#*,}" ;;
      unexpected) printf '%s\n' 424242 ;;
    esac
    exit 0
    ;;
  *lstart*)
    printf '?\n'
    exit 0
    ;;
esac
exec "${FM_REAL_PS:?}" "$@"
SH
  chmod +x "$fakebin/tmux" "$fakebin/ps"

  for mode in question unexpected; do
    out=$(PATH="$fakebin:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" \
      FM_PROC_ROOT_OVERRIDE="$home/no-proc" \
      FM_REAL_PS="$real_ps" FM_PS_SHAPE_MODE="$mode" \
      FM_SNAPSHOT_NOW="$now_iso" FM_SNAPSHOT_NOW_EPOCH="$now_epoch" \
      "$SNAPSHOT" --secondmate-home-summary) \
      || fail "home summary failed on uncomparable process evidence ($mode)"
    jq -e '.counts.skipped_stale == 0 and [.endpoints[].id] == ["live-server"]' <<< "$out" >/dev/null \
      || fail "uncomparable process evidence ($mode) proved server replacement: $out"
  done

  pass "placeholder identities and unexpected process rows never prove tmux server replacement"
}

test_home_summary_stale_inventories_read_once_and_bounded() {
  local home fakebin now_iso now_epoch old_epoch out
  home="$TMP_ROOT/stale-read-once-home"
  fakebin="$home/fakebin"
  now_iso="2026-12-15T12:00:00Z"
  now_epoch=1797336000
  old_epoch=$((now_epoch - 5 * 86400))

  mkdir -p "$home/state" "$home/data" "$home/config" "$home/projects" "$home/cache" "$fakebin"
  home=$(cd "$home" && pwd -P)
  printf '# Seeded Firstmate home\n' > "$home/AGENTS.md"
  printf 'read-once\n' > "$home/.fm-secondmate-home"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"
  fm_write_meta "$home/state/tmux-gone-a.meta" \
    "kind=scout" "backend=tmux" "window=fmtest:gone-a" "tmux_window_id=@91" "spawn_gen=s${old_epoch}.ta"
  fm_write_meta "$home/state/tmux-gone-b.meta" \
    "kind=scout" "backend=tmux" "window=fmtest:gone-b" "tmux_window_id=@92" "spawn_gen=s${old_epoch}.tb"
  fm_write_meta "$home/state/orca-gone-a.meta" \
    "kind=scout" "backend=orca" "terminal=term-gone-a" "spawn_gen=s${old_epoch}.oa"
  fm_write_meta "$home/state/orca-gone-b.meta" \
    "kind=scout" "backend=orca" "terminal=term-gone-b" "spawn_gen=s${old_epoch}.ob"
  : > "$home/tmux-calls"
  : > "$home/orca-calls"
  printf '0\n' > "$home/tmux-count"
  printf '0\n' > "$home/orca-count"

  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${FM_TMUX_CALLS:?}"
case "${1:-}" in
  list-panes)
    n=$(cat "${FM_TMUX_COUNT:?}")
    n=$((n + 1))
    printf '%s\n' "$n" > "$FM_TMUX_COUNT"
    [ "$n" -eq 1 ] || { echo "tmux: second inventory read" >&2; exit 1; }
    printf 'fmtest\037@1\0371\037%%1\0370\037other\n'
    ;;
  *) exit 1 ;;
esac
SH
  cat > "$fakebin/orca" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${FM_ORCA_CALLS:?}"
[ "$*" = "terminal list --json --limit 5000" ] || exit 1
if [ -n "${FM_ORCA_SLEEP:-}" ]; then
  sleep "$FM_ORCA_SLEEP"
  : > "${FM_ORCA_DONE:?}"
fi
n=$(cat "${FM_ORCA_COUNT:?}")
n=$((n + 1))
printf '%s\n' "$n" > "$FM_ORCA_COUNT"
[ "$n" -eq 1 ] || exit 1
printf '{"ok":true,"result":{"terminals":[],"truncated":false,"totalCount":0}}\n'
SH
  chmod +x "$fakebin/tmux" "$fakebin/orca"

  out=$(PATH="$fakebin:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" \
    FM_ORCA_CLI_CACHE=1 FM_ORCA_CLI_CACHE_DIR="$home/cache" \
    FM_TMUX_CALLS="$home/tmux-calls" FM_TMUX_COUNT="$home/tmux-count" \
    FM_ORCA_CALLS="$home/orca-calls" FM_ORCA_COUNT="$home/orca-count" \
    FM_SNAPSHOT_NOW="$now_iso" FM_SNAPSHOT_NOW_EPOCH="$now_epoch" \
    "$SNAPSHOT" --secondmate-home-summary) \
    || fail "home summary failed on single-read inventories"
  jq -e '.counts.skipped_stale == 4 and .endpoints == []' <<< "$out" >/dev/null \
    || fail "one inventory read per backend did not answer every stale task: $out"
  if grep -Fq 'display-message' "$home/tmux-calls"; then
    fail "stale screening read the tmux server pid outside the panes inventory: $(cat "$home/tmux-calls")"
  fi

  rm -f "$home/state/tmux-gone-a.meta" "$home/state/tmux-gone-b.meta" \
    "$home/state/orca-gone-a.meta" "$home/state/orca-gone-b.meta"
  fm_write_meta "$home/state/orca-slow.meta" \
    "kind=scout" "backend=orca" "terminal=term-slow" "spawn_gen=s${old_epoch}.os"
  rm -f "$home/orca-done"
  out=$(PATH="$fakebin:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" \
    FM_ORCA_CLI_CACHE=1 FM_ORCA_CLI_CACHE_DIR="$home/cache" \
    FM_TMUX_CALLS="$home/tmux-calls" FM_TMUX_COUNT="$home/tmux-count" \
    FM_ORCA_CALLS="$home/orca-calls" FM_ORCA_COUNT="$home/orca-count" \
    FM_ORCA_SLEEP=30 FM_ORCA_DONE="$home/orca-done" \
    FM_SNAPSHOT_ENDPOINT_TIMEOUT=1 \
    FM_SNAPSHOT_NOW="$now_iso" FM_SNAPSHOT_NOW_EPOCH="$now_epoch" \
    "$SNAPSHOT" --secondmate-home-summary) \
    || fail "home summary failed while the Orca inventory read hung"
  jq -e '.counts.skipped_stale == 0 and [.endpoints[].id] == ["orca-slow"]' <<< "$out" >/dev/null \
    || fail "a hung Orca inventory read proved terminal absence: $out"
  [ ! -e "$home/orca-done" ] \
    || fail "the summary waited for the hung Orca inventory read instead of bounding its wait"

  pass "tmux and Orca inventories are read once per pass and a hung read stays unknown within its wait bound"
}

test_home_summary_stale_colon_window_name_retained() {
  local home fakebin now_iso now_epoch old_epoch out
  home="$TMP_ROOT/stale-colon-window-home"
  fakebin="$home/fakebin"
  now_iso="2026-12-15T12:00:00Z"
  now_epoch=1797336000
  old_epoch=$((now_epoch - 5 * 86400))

  mkdir -p "$home/state" "$home/data" "$home/config" "$home/projects" "$fakebin"
  home=$(cd "$home" && pwd -P)
  printf '# Seeded Firstmate home\n' > "$home/AGENTS.md"
  printf 'colon-window\n' > "$home/.fm-secondmate-home"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"
  fm_write_meta "$home/state/colon-scout.meta" \
    "kind=scout" "backend=tmux" "window=fmtest:fix:123" "spawn_gen=s${old_epoch}.cs"

  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  list-panes) printf 'fmtest\037@7\0371\037%%7\0370\037fix:123\n' ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$fakebin/tmux"

  out=$(PATH="$fakebin:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" \
    FM_SNAPSHOT_NOW="$now_iso" FM_SNAPSHOT_NOW_EPOCH="$now_epoch" \
    "$SNAPSHOT" --secondmate-home-summary) \
    || fail "home summary failed on a colon window name"
  jq -e '.counts.skipped_stale == 0 and [.endpoints[].id] == ["colon-scout"]' <<< "$out" >/dev/null \
    || fail "a live window whose name contains a colon was omitted as stale: $out"

  pass "a tmux window name containing a colon is never proven absent by the preload lookup"
}

test_home_summary_stale_real_tmux_preload_parses() {
  local home now_iso now_epoch old_epoch out tmux_tmp
  command -v tmux >/dev/null 2>&1 || { pass "skip: tmux absent; the real-tmux preload parse needs it"; return; }
  home="$TMP_ROOT/stale-real-tmux-home"
  tmux_tmp="$home/tmux-tmp"
  now_iso="2026-12-15T12:00:00Z"
  now_epoch=1797336000
  old_epoch=$((now_epoch - 5 * 86400))

  mkdir -p "$home/state" "$home/data" "$home/config" "$home/projects"
  home=$(cd "$home" && pwd -P)
  # Unix socket paths are length-capped, so the isolated tmux dir must stay
  # on a short path instead of under the long suite tmp root.
  tmux_tmp=$(mktemp -d /tmp/fm-realtmux.XXXXXX) || fail "could not create the isolated tmux dir"
  printf '# Seeded Firstmate home\n' > "$home/AGENTS.md"
  printf 'real-tmux\n' > "$home/.fm-secondmate-home"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"
  fm_write_meta "$home/state/gone-scout.meta" \
    "kind=scout" "backend=tmux" "window=fmtest:gone-scout" "tmux_window_id=@99" \
    "spawn_gen=s${old_epoch}.gs"

  # Self-exiting isolated server: the session ends when sleep does, so the
  # test never stops a tmux process itself.
  mkdir -p "$tmux_tmp/tmux-$(id -u)" && chmod 0700 "$tmux_tmp/tmux-$(id -u)"
  env -u TMUX tmux -S "$tmux_tmp/tmux-$(id -u)/default" new-session -d -s fmtest -n keepalive 'exec sleep 60' \
    || fail "could not start an isolated real tmux server"

  out=$(env -u TMUX LC_ALL=C FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" \
    TMUX_TMPDIR="$tmux_tmp" \
    FM_SNAPSHOT_ENDPOINT_TIMEOUT=15 \
    FM_SNAPSHOT_NOW="$now_iso" FM_SNAPSHOT_NOW_EPOCH="$now_epoch" \
    "$SNAPSHOT" --secondmate-home-summary) \
    || fail "home summary failed against a real tmux server"
  jq -e '.counts.skipped_stale == 1 and .endpoints == []' <<< "$out" >/dev/null \
    || fail "pane rows from real tmux did not parse into a proven absence: $out"

  pass "pane rows from real tmux parse through the snapshot preload under a C-locale caller"
}

if [ "$#" -gt 0 ]; then
  fm_test_run "$@"
  exit
fi

mkdir -p "$HOME_DIR/state" "$HOME_DIR/data" "$HOME_DIR/config" \
  "$HOME_DIR/projects/task" "$HOME_DIR/bin"
HOME_DIR=$(cd "$HOME_DIR" && pwd -P)
printf '# Seeded Firstmate home\n' > "$HOME_DIR/AGENTS.md"
printf 'mate\n' > "$HOME_DIR/.fm-secondmate-home"
fm_git_init_commit "$HOME_DIR/projects/task"
git -C "$HOME_DIR/projects/task" checkout -q -b fm/ledger-task
cat > "$HOME_DIR/data/backlog.md" <<'EOF'
## In flight
- [ ] ledger-task - Publish the home ledger (repo: firstmate) (kind: ship) (since 2026-08-28)

## Queued

## Done
EOF
fm_write_meta "$HOME_DIR/state/ledger-task.meta" \
  "window=fmtest:fm-ledger-task" \
  "worktree=$HOME_DIR/projects/task" \
  "project=firstmate" \
  "harness=claude" \
  "kind=ship" \
  "mode=no-mistakes" \
  "spawn_gen=fm.ledger123456"
busy_gen=$("$ROOT/bin/fm-busy-event.sh" arm "$HOME_DIR/state" ledger-task)
"$ROOT/bin/fm-busy-event.sh" apply "$HOME_DIR/state" ledger-task idle \
  --gen "$busy_gen" --source claude-hook --event stop

NOW_ONE=2026-08-28T10:00:00Z
EPOCH_ONE=1787911200
NOW_TWO=2026-08-28T10:01:00Z
EPOCH_TWO=1787911260
NOW_THREE=2026-08-28T10:02:00Z
EPOCH_THREE=1787911320

run_writer() {  # <now> <epoch> [writer args...]
  local now=$1 epoch=$2
  shift 2
  PATH="$FAKEBIN:$PATH" \
    FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$HOME_DIR" \
    FM_SNAPSHOT_NOW="$now" FM_SNAPSHOT_NOW_EPOCH="$epoch" \
    "$WRITER" "$@"
}

run_producer() {  # <now> <epoch>
  PATH="$FAKEBIN:$PATH" \
    FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$HOME_DIR" \
    FM_SNAPSHOT_NOW="$1" FM_SNAPSHOT_NOW_EPOCH="$2" \
    "$SNAPSHOT" --secondmate-home-summary
}

wait_for_ledger_generation() {  # <generated> [tenths]
  local want=$1 attempts=${2:-150} i=0 got
  while [ "$i" -lt "$attempts" ]; do
    got=$(jq -r '.generated // ""' "$HOME_DIR/state/home-summary.json" 2>/dev/null || true)
    [ "$got" = "$want" ] && return 0
    sleep 0.1
    i=$((i + 1))
  done
  return 1
}

run_writer "$NOW_ONE" "$EPOCH_ONE" || fail "initial home-summary publication failed"
jq -e --arg home "$HOME_DIR" --arg now "$NOW_ONE" --argjson epoch "$EPOCH_ONE" '
  .schema == "fm-secondmate-home-summary.v1"
  and .home == $home
  and .generated == $now
  and .generated_epoch == $epoch
' "$HOME_DIR/state/home-summary.json" >/dev/null \
  || fail "initial ledger did not expose the extended producer schema"

PATH="$FAKEBIN:$PATH" \
  FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$HOME_DIR" \
  FM_SNAPSHOT_NOW="$NOW_TWO" FM_SNAPSHOT_NOW_EPOCH="$EPOCH_TWO" \
  FM_POLL=1 FM_SIGNAL_GRACE=0 FM_CHECK_INTERVAL=9999999 FM_HEARTBEAT=9999999 \
  "$WATCH" > "$TMP_ROOT/watch.out" 2> "$TMP_ROOT/watch.err" &
WATCH_PID=$!
i=0
while [ ! -e "$HOME_DIR/state/.last-watcher-beat" ] && [ "$i" -lt 100 ]; do
  kill -0 "$WATCH_PID" 2>/dev/null || break
  sleep 0.05
  i=$((i + 1))
done
[ -e "$HOME_DIR/state/.last-watcher-beat" ] \
  || fail "the real watcher did not begin polling: $(cat "$TMP_ROOT/watch.err" 2>/dev/null)"
printf 'blocked [key=fixture-dependency]: waiting for the fixture dependency\n' \
  >> "$HOME_DIR/state/ledger-task.status"
wait_for_ledger_generation "$NOW_TWO" \
  || fail "a status append did not refresh the ledger within the watcher cadence"
# The ledger check passed. Stop this fixture the way the other watcher waits
# in this file do, and bound that wait: a watcher that ignores the stop fails
# here, inside 10s, instead of holding the script.
kill "$WATCH_PID" >/dev/null 2>&1 || true
i=0
while [ "$i" -lt 100 ]; do
  kill -0 "$WATCH_PID" 2>/dev/null || break
  case "$(ps -p "$WATCH_PID" -o stat= 2>/dev/null || true)" in
    Z*) break ;;
  esac
  sleep 0.1
  i=$((i + 1))
done
if kill -0 "$WATCH_PID" 2>/dev/null; then
  case "$(ps -p "$WATCH_PID" -o stat= 2>/dev/null || true)" in
    Z*) ;;
    *) fail "the fixture watcher ignored the stop after the ledger refresh" ;;
  esac
fi
wait "$WATCH_PID" >/dev/null 2>&1 || true
WATCH_PID=

run_producer "$NOW_TWO" "$EPOCH_TWO" > "$TMP_ROOT/fresh-summary.json" \
  || fail "fresh secondmate-home-summary production failed"
jq -S 'del(.generated, .generated_epoch)' "$HOME_DIR/state/home-summary.json" \
  > "$TMP_ROOT/published-normalized.json"
jq -S 'del(.generated, .generated_epoch)' "$TMP_ROOT/fresh-summary.json" \
  > "$TMP_ROOT/fresh-normalized.json"
cmp -s "$TMP_ROOT/published-normalized.json" "$TMP_ROOT/fresh-normalized.json" \
  || fail "the status-triggered ledger differed from the real fresh producer"
pass "watcher-carried status append publishes the real home summary"

# A structured in-flight inventory above Linux MAX_ARG_STRLEN must remain
# publishable through every fleet snapshot mode and the real home-summary writer.
mkdir -p "$LARGE_HOME/state" "$LARGE_HOME/data" "$LARGE_HOME/config" \
  "$LARGE_HOME/projects"
printf '# Seeded Firstmate home\n' > "$LARGE_HOME/AGENTS.md"
printf 'large\n' > "$LARGE_HOME/.fm-secondmate-home"
large_id_suffix=$(printf 'i%.0s' $(seq 1 110))
{
  printf '%s\n' '## In flight'
  i=1
  while [ "$i" -le 1200 ]; do
    printf '%s\n' "- [ ] orphan-$i-$large_id_suffix - Missing metadata (repo: firstmate) (kind: ship)"
    i=$((i + 1))
  done
  printf '%s\n' '' '## Queued' '' '## Done'
} > "$LARGE_HOME/data/backlog.md"
[ "$(wc -c < "$LARGE_HOME/data/backlog.md")" -gt 131072 ] \
  || fail "large in-flight fixture did not exceed the per-argument limit"
PATH="$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$LARGE_HOME" \
  FM_SNAPSHOT_NOW="$NOW_ONE" FM_SNAPSHOT_NOW_EPOCH="$EPOCH_ONE" \
  "$SNAPSHOT" --json > "$TMP_ROOT/large-snapshot.json" \
  || fail "fleet snapshot json mode failed for a large backlog"
jq -e '.schema == "fm-fleet-snapshot.v1"
  and (.backlog.records | length) == 1200
  and (.main_inventory.orphan_in_flight | length) == 1200' \
  "$TMP_ROOT/large-snapshot.json" >/dev/null \
  || fail "large fleet snapshot did not preserve the orphan inventory"
PATH="$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$LARGE_HOME" \
  FM_SNAPSHOT_NOW="$NOW_ONE" FM_SNAPSHOT_NOW_EPOCH="$EPOCH_ONE" \
  "$SNAPSHOT" --secondmate-home-summary > "$TMP_ROOT/large-summary.json" \
  || fail "secondmate home-summary mode failed for a large backlog"
jq -e '.schema == "fm-secondmate-home-summary.v1"' "$TMP_ROOT/large-summary.json" \
  >/dev/null || fail "large secondmate home-summary output was not valid"
PATH="$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$LARGE_HOME" \
  FM_SNAPSHOT_NOW="$NOW_ONE" FM_SNAPSHOT_NOW_EPOCH="$EPOCH_ONE" \
  "$SNAPSHOT" --contribution-input > "$TMP_ROOT/large-contribution-input.json" \
  || fail "contribution-input mode failed for a large backlog"
jq -e '(.backlog.records | length) == 1200 and (.tasks | type) == "array"' \
  "$TMP_ROOT/large-contribution-input.json" >/dev/null \
  || fail "large contribution input did not preserve the backlog records"
PATH="$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$LARGE_HOME" \
  FM_SNAPSHOT_NOW="$NOW_ONE" FM_SNAPSHOT_NOW_EPOCH="$EPOCH_ONE" \
  "$WRITER" || fail "home-summary writer failed for a large backlog"
jq -e '.schema == "fm-secondmate-home-summary.v1"' \
  "$LARGE_HOME/state/home-summary.json" >/dev/null \
  || fail "large secondmate home-summary was not published"
pass "large backlog snapshots and home-summary publication stay within exec limits"

test_snapshot_preserves_absent_state

mkdir -p "$LARGE_CHILD_HOME/state" "$LARGE_CHILD_HOME/data" \
  "$LARGE_CHILD_HOME/config" "$LARGE_CHILD_HOME/projects" "$LARGE_CHILD_HOME/bin"
printf '# Seeded Firstmate home\n' > "$LARGE_CHILD_HOME/AGENTS.md"
printf 'large-child\n' > "$LARGE_CHILD_HOME/.fm-secondmate-home"
{
  printf '%s\n' '## In flight'
  i=1
  while [ "$i" -le 600 ]; do
    printf '%s\n' "- [ ] orphan-$i-$large_id_suffix - Missing metadata (repo: firstmate) (kind: ship)"
    i=$((i + 1))
  done
  printf '%s\n' '' '## Queued' '' '## Done'
} > "$LARGE_CHILD_HOME/data/backlog.md"
PATH="$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$LARGE_CHILD_HOME" \
  FM_SNAPSHOT_NOW="$NOW_ONE" FM_SNAPSHOT_NOW_EPOCH="$EPOCH_ONE" \
  "$WRITER" || fail "large child home-summary publication failed"
large_child_bytes=$(wc -c < "$LARGE_CHILD_HOME/state/home-summary.json")
[ "$large_child_bytes" -gt 131072 ] && [ "$large_child_bytes" -le 262144 ] \
  || fail "large child ledger did not cross only the per-argument limit: $large_child_bytes"
mkdir -p "$LARGE_PARENT_HOME/state" "$LARGE_PARENT_HOME/data" \
  "$LARGE_PARENT_HOME/config" "$LARGE_PARENT_HOME/projects"
printf -- '- large-child - fixture domain (home: %s; scope: fixture work; projects: firstmate; added 2026-08-28)\n' \
  "$LARGE_CHILD_HOME" > "$LARGE_PARENT_HOME/data/secondmates.md"
printf '%s\n' '## In flight' '' '## Queued' '' '## Done' \
  > "$LARGE_PARENT_HOME/data/backlog.md"
fm_write_secondmate_meta "$LARGE_PARENT_HOME/state/large-child.meta" \
  "$LARGE_CHILD_HOME" "fmtest:fm-large-child" firstmate claude
PATH="$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$PARENT_CODE_ROOT" FM_HOME="$LARGE_PARENT_HOME" \
  FM_SNAPSHOT_NOW="$NOW_ONE" FM_SNAPSHOT_NOW_EPOCH="$EPOCH_ONE" \
  "$SNAPSHOT" --json > "$TMP_ROOT/large-parent-snapshot.json" \
  || fail "parent fleet snapshot failed for a large child ledger"
jq -e '.secondmate_current.records[0]
  | .provenance.summary_source == "local-ledger"
    and .invalidity.kind == "orphan_in_flight"
    and (.invalidity.ids | length) == 600' \
  "$TMP_ROOT/large-parent-snapshot.json" >/dev/null \
  || fail "parent fleet snapshot did not preserve the large child invalidity"
pass "parent snapshot consumes large child ledgers without argument transport"

mkdir -p "$CADENCE_HOME/state" "$CADENCE_HOME/data" "$CADENCE_HOME/config" \
  "$CADENCE_HOME/projects"
printf '# Seeded Firstmate home\n' > "$CADENCE_HOME/AGENTS.md"
printf 'cadence\n' > "$CADENCE_HOME/.fm-secondmate-home"
cat > "$CADENCE_HOME/data/backlog.md" <<'EOF'
## In flight

## Queued

## Done
EOF
PATH="$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$CADENCE_HOME" \
  FM_SNAPSHOT_NOW="$NOW_TWO" FM_SNAPSHOT_NOW_EPOCH="$EPOCH_TWO" \
  "$WRITER" || fail "could not seed the cadence ledger"
touch -t 203801010000 "$CADENCE_HOME/state/home-summary.json"
PATH="$FAKEBIN:$PATH" \
  FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$CADENCE_HOME" \
  FM_SNAPSHOT_NOW="$NOW_THREE" FM_SNAPSHOT_NOW_EPOCH="$EPOCH_THREE" \
  FM_POLL=1 FM_HOME_SUMMARY_INTERVAL=1 FM_SIGNAL_GRACE=0 \
  FM_CHECK_INTERVAL=9999999 FM_HEARTBEAT=9999999 \
  "$WATCH" > "$TMP_ROOT/cadence-watch.out" 2> "$TMP_ROOT/cadence-watch.err" &
WATCH_PID=$!
i=0
while [ ! -e "$CADENCE_HOME/state/.last-watcher-beat" ] && [ "$i" -lt 100 ]; do
  kill -0 "$WATCH_PID" 2>/dev/null || break
  sleep 0.05
  i=$((i + 1))
done
[ -e "$CADENCE_HOME/state/.last-watcher-beat" ] \
  || fail "the cadence watcher did not complete its initial cycle"
python3 - "$CADENCE_HOME/data/backlog.md" <<'PY'
from pathlib import Path
import sys
path = Path(sys.argv[1])
text = path.read_text()
path.write_text(text.replace("## Queued\n\n## Done", "## Queued\n- [ ] cadence-task - Publish without a status signal (repo: firstmate) (kind: ship)\n\n## Done"))
PY
i=0
while ! jq -e 'any(.queued[]; .id == "cadence-task")' \
  "$CADENCE_HOME/state/home-summary.json" >/dev/null 2>&1; do
  kill -0 "$WATCH_PID" 2>/dev/null \
    || fail "the cadence watcher exited before publishing the backlog-only change"
  [ "$i" -lt 80 ] \
    || fail "a backlog-only change did not refresh within the configured watcher cadence"
  sleep 0.1
  i=$((i + 1))
done
kill "$WATCH_PID" >/dev/null 2>&1 || true
wait "$WATCH_PID" >/dev/null 2>&1 || true
WATCH_PID=
pass "live watcher cadence bounds publication staleness without signals"

test_summary_jitter_shortens_idle_launches
test_failed_summary_refresh_waits_for_idle
test_locked_deadlines_record_backoff
test_killed_deadline_records_backoff
test_refresh_without_external_timer
test_parent_cancellation
test_worker_termination_status
test_killed_worker_temporaries_stay_bounded
test_busy_worker_removes_temporaries_under_lock
test_summary_idle_pacing_follows_load
test_summary_status_pacing_follows_load
test_busy_summary_refresh_retries_next_poll
test_busy_summary_retries_are_paced
test_busy_summary_pacing_survives_watcher_relaunch
test_home_summary_skips_stale_records_and_discloses_count
test_home_summary_stale_probe_error_never_skips
test_home_summary_report_no_runs_bypasses_cached_zero_snapshot
test_home_summary_dangling_metadata_symlink_fails_closed
test_home_summary_stale_tmux_identity_and_live_server_retained
test_home_summary_stale_orca_requires_fresh_consistent_list
test_home_summary_stale_same_gen_meta_edit_reloads_status
test_home_summary_stale_prescreen_unstamps_colon_at_handoffs
test_home_summary_stale_check_has_no_timed_wrapper
test_home_summary_stale_orca_grep_error_retains_task
test_home_summary_stale_ps_error_retains_live_tmux_server
test_stale_decision_fold_three_states
test_home_summary_stale_unlistable_state_fails_closed
test_home_summary_stale_unreadable_records_fail_closed
test_home_summary_stale_partial_tmux_inventory_retains
test_home_summary_stale_uncomparable_identity_retains
test_home_summary_stale_inventories_read_once_and_bounded
test_home_summary_stale_colon_window_name_retained
test_home_summary_stale_real_tmux_preload_parses

# Consumer boundary: first serialize behind any watcher-started publication,
# then replace the ledger with a structurally complete but semantically false
# state. The default parent snapshot must consume that publication rather than
# silently recomputing a different view of the owning home.
run_writer "$NOW_TWO" "$EPOCH_TWO" || fail "could not settle the ledger before the consumer check"
jq '.state = "no_active_work" | .active_children = [] | .holds = []
    | .counts.active_children = 0 | .counts.holds = 0' \
  "$HOME_DIR/state/home-summary.json" > "$HOME_DIR/state/home-summary.poisoned"
mv -f "$HOME_DIR/state/home-summary.poisoned" "$HOME_DIR/state/home-summary.json"
mkdir -p "$PARENT_HOME/state" "$PARENT_HOME/data" "$PARENT_HOME/config" "$PARENT_HOME/projects"
printf -- '- mate - fixture domain (home: %s; scope: fixture work; projects: firstmate; added 2026-08-28)\n' \
  "$HOME_DIR" > "$PARENT_HOME/data/secondmates.md"
cat > "$PARENT_HOME/data/backlog.md" <<'EOF'
## In flight

## Queued

## Done
EOF
fm_write_secondmate_meta "$PARENT_HOME/state/mate.meta" "$HOME_DIR" \
  "fmtest:fm-mate" firstmate claude
PATH="$FAKEBIN:$PATH" \
  FM_ROOT_OVERRIDE="$PARENT_CODE_ROOT" FM_HOME="$PARENT_HOME" \
  FM_SNAPSHOT_NOW="$NOW_TWO" FM_SNAPSHOT_NOW_EPOCH="$EPOCH_TWO" \
  "$SNAPSHOT" --json > "$TMP_ROOT/parent-snapshot.json" \
  || fail "parent fleet snapshot failed"
jq -e '
  .secondmate_current.records[0].provenance.selected == "structured-home"
  and .secondmate_current.records[0].provenance.summary_source == "local-ledger"
  and .secondmate_current.records[0].current.state == "no_active_work"
  and (.secondmate_current.records[0].active_children | length) == 0
  and (.secondmate_current.records[0].holds | length) == 0
' "$TMP_ROOT/parent-snapshot.json" >/dev/null \
  || fail "fleet snapshot did not consume the published local ledger: $(jq -c '.secondmate_current.records[0]' "$TMP_ROOT/parent-snapshot.json")"
pass "fleet snapshot consumes the published local ledger by default"

# Stop the writer after real validation accepts the old document.
# The prior ledger must stay complete, and replacement publication must survive
# the old attempt finishing after its lock owner is killed.
run_writer "$NOW_TWO" "$EPOCH_TWO" || fail "could not restore the real ledger"
printf 'working: replacement summary is being computed\n' \
  >> "$HOME_DIR/state/ledger-task.status"
cp "$HOME_DIR/state/home-summary.json" "$TMP_ROOT/prior-ledger.json"
SLOW_MARKER="$TMP_ROOT/slow-validator.pid"
VALIDATION_RELEASE="$TMP_ROOT/validation-release"
VALIDATION_BIN="$TMP_ROOT/validation-bin"
mkdir -p "$VALIDATION_BIN"
cat > "$VALIDATION_BIN/jq" <<'SH'
#!/usr/bin/env bash
jq_rc=0
"$FM_TEST_REAL_JQ" "$@" || jq_rc=$?
for arg in "$@"; do
  case "$arg" in
    */.home-summary.json.*)
      [ "$jq_rc" -eq 0 ] || exit "$jq_rc"
      printf '%s\n' "$$" > "$FM_TEST_VALIDATOR_MARKER"
      while [ ! -e "$FM_TEST_VALIDATION_RELEASE" ]; do sleep 0.1; done
      ;;
  esac
done
exit "$jq_rc"
SH
chmod +x "$VALIDATION_BIN/jq"
PATH="$VALIDATION_BIN:$FAKEBIN:$PATH" \
  FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$HOME_DIR" \
  FM_SNAPSHOT_NOW="$NOW_ONE" FM_SNAPSHOT_NOW_EPOCH="$EPOCH_ONE" \
  FM_TEST_REAL_JQ="$REAL_JQ" FM_TEST_VALIDATOR_MARKER="$SLOW_MARKER" \
  FM_TEST_VALIDATION_RELEASE="$VALIDATION_RELEASE" FM_HOME_SUMMARY_TIMEOUT=120 \
  "$WRITER" > "$TMP_ROOT/killed-writer.out" 2> "$TMP_ROOT/killed-writer.err" &
SLOW_WRITER_PID=$!
i=0
while [ ! -s "$SLOW_MARKER" ] && [ "$i" -lt 100 ]; do
  kill -0 "$SLOW_WRITER_PID" 2>/dev/null || break
  sleep 0.05
  i=$((i + 1))
done
[ -s "$SLOW_MARKER" ] || fail "the writer did not reach controlled validation of a valid document"
SLOW_VALIDATOR_PID=$(cat "$SLOW_MARKER")
writer_pgid=$(ps -o pgid= -p "$SLOW_WRITER_PID" 2>/dev/null | tr -d '[:space:]')
ancestor=$SLOW_VALIDATOR_PID
slow_ancestors=
# The lock owner is the process whose death this regression exercises. Async
# runner subshells can share the caller's group, so do not infer the bounded
# group from a fixed number of layers above the validator.
lock_owner=$(cat "$HOME_DIR/state/.home-summary-refresh.lock/pid")
lock_owner_seen=0
worker_pgid=$(ps -o pgid= -p "$lock_owner" 2>/dev/null | tr -d '[:space:]')
i=0
while [ "$i" -lt 20 ]; do
  slow_ancestors="${slow_ancestors:+$slow_ancestors,}$ancestor"
  [ "$ancestor" != "$lock_owner" ] || lock_owner_seen=1
  parent=$(ps -o ppid= -p "$ancestor" 2>/dev/null | tr -d '[:space:]')
  if [ "$parent" = "$SLOW_WRITER_PID" ]; then
    break
  fi
  ancestor=$parent
  i=$((i + 1))
done
[ "$parent" = "$SLOW_WRITER_PID" ] && [ "$lock_owner_seen" -eq 1 ] \
  || fail "the lock owner was not in the public writer's validator ancestry"
case "$worker_pgid" in
  ''|*[!0-9]*) fail "the bounded writer did not expose its worker process group" ;;
esac
[ "$worker_pgid" != "$writer_pgid" ] \
  || fail "the bounded worker did not have an isolated process group"
SLOW_WORKER_PGID=$worker_pgid
kill -KILL -- "-$SLOW_WORKER_PGID" >/dev/null 2>&1 \
  || fail "the bounded writer process group could not be terminated"
wait "$SLOW_WRITER_PID" >/dev/null 2>&1 || true
SLOW_WRITER_PID=
SLOW_WORKER_PGID=
jq -e . "$HOME_DIR/state/home-summary.json" >/dev/null \
  || fail "killing the writer exposed invalid JSON at the ledger path"
cmp -s "$TMP_ROOT/prior-ledger.json" "$HOME_DIR/state/home-summary.json" \
  || fail "killing the writer replaced the prior complete ledger"

# Observe the ledger continuously through one successful replacement. Every read
# must parse, and the final document must be the newly computed complete summary.
READER_FAILURE="$TMP_ROOT/reader-failure"
SUCCESS_MARKER="$TMP_ROOT/success-no-mistakes.pid"
PATH="$FAKEBIN:$PATH" \
  FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$HOME_DIR" \
  FM_SNAPSHOT_NOW="$NOW_THREE" FM_SNAPSHOT_NOW_EPOCH="$EPOCH_THREE" \
  FM_TEST_NM_MARKER="$SUCCESS_MARKER" FM_TEST_NM_SLEEP=1 \
  "$WRITER" > "$TMP_ROOT/success-writer.out" 2> "$TMP_ROOT/success-writer.err" &
SLOW_WRITER_PID=$!
while kill -0 "$SLOW_WRITER_PID" 2>/dev/null; do
  if ! jq -e . "$HOME_DIR/state/home-summary.json" >/dev/null 2>&1; then
    : > "$READER_FAILURE"
    break
  fi
done
if ! wait "$SLOW_WRITER_PID"; then
  SLOW_WRITER_PID=
  fail "successful atomic replacement failed: $(cat "$TMP_ROOT/success-writer.err" 2>/dev/null)"
fi
SLOW_WRITER_PID=
[ ! -e "$READER_FAILURE" ] || fail "a reader observed torn JSON during atomic replacement"
jq -e --arg now "$NOW_THREE" --argjson epoch "$EPOCH_THREE" '
  .generated == $now and .generated_epoch == $epoch
' "$HOME_DIR/state/home-summary.json" >/dev/null \
  || fail "the successful replacement did not publish the new complete document"
: > "$VALIDATION_RELEASE"
i=0
while ps -p "$slow_ancestors" -o stat= 2>/dev/null \
    | awk '$1 !~ /^Z/ { alive=1 } END { exit !alive }'; do
  [ "$i" -lt 600 ] || fail "the interrupted attempt did not finish within its controlled delay"
  sleep 0.1
  i=$((i + 1))
done
SLOW_VALIDATOR_PID=
jq -e --arg now "$NOW_THREE" --argjson epoch "$EPOCH_THREE" '
  .generated == $now and .generated_epoch == $epoch
' "$HOME_DIR/state/home-summary.json" >/dev/null \
  || fail "an interrupted attempt overwrote the newer replacement ledger"
pass "writer interruption cannot overwrite a later atomic replacement"

# Best-effort mode is the contract used by every lifecycle trigger. A failed
# producer records the failure and returns success without touching the ledger.
FAILBIN="$TMP_ROOT/failbin"
mkdir -p "$FAILBIN"
cat > "$FAILBIN/jq" <<'SH'
#!/usr/bin/env bash
exit 7
SH
chmod +x "$FAILBIN/jq"
cp "$HOME_DIR/state/home-summary.json" "$TMP_ROOT/before-best-effort.json"
PATH="$FAILBIN:$FAKEBIN:$PATH" \
  FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$HOME_DIR" \
  "$WRITER" --best-effort \
  || fail "best-effort refresh propagated its producer failure"
cmp -s "$TMP_ROOT/before-best-effort.json" "$HOME_DIR/state/home-summary.json" \
  || fail "failed best-effort refresh changed the prior ledger"
grep -F 'summary producer failed' "$HOME_DIR/state/.home-summary-refresh.log" >/dev/null \
  || fail "best-effort refresh did not log its failure"
pass "best-effort publication logs and continues"

LOCK_MARKER="$TMP_ROOT/lock-held"
rm -f "$HOME_DIR/state/.home-summary-refresh.log" \
  "$HOME_DIR/state/.home-summary-refresh.backoff"
FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$HOME_DIR" bash -c '
  . "$1/bin/fm-wake-lib.sh"
  fm_lock_acquire_wait "$2/state/.home-summary-refresh.lock"
  : > "$3"
  # Held until killed below: on a loaded host the timed steps that need the
  # lock busy can together outlast any short fixed hold.
  exec sleep 600
' _ "$ROOT" "$HOME_DIR" "$LOCK_MARKER" &
LOCK_HOLDER_PID=$!
i=0
while [ ! -e "$LOCK_MARKER" ] && [ "$i" -lt 100 ]; do
  kill -0 "$LOCK_HOLDER_PID" 2>/dev/null || break
  sleep 0.05
  i=$((i + 1))
done
[ -e "$LOCK_MARKER" ] || fail "could not hold the publication lock for timeout coverage"
started=$(date +%s)
PATH="$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$HOME_DIR" \
  FM_HOME_SUMMARY_TIMEOUT=1 "$WRITER" --best-effort \
  || fail "lock timeout changed the best-effort caller result"
elapsed=$(( $(date +%s) - started ))
[ "$elapsed" -lt 4 ] || fail "best-effort refresh waited $elapsed seconds on its lock"
rm -f "$HOME_DIR/state/.home-summary-refresh.backoff"
PATH="$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$HOME_DIR" \
  FM_HOME_SUMMARY_TIMEOUT=1 "$WRITER" --best-effort \
  || fail "repeated lock timeout changed the best-effort caller result"
[ "$(grep -c 'refresh exceeded its 1-second deadline' "$HOME_DIR/state/.home-summary-refresh.log" 2>/dev/null || true)" -ge 2 ] \
  || fail "repeated publication lock timeouts vanished from failure reporting"
# A deadline hit while queued behind another refresh must name the lock wait.
: > "$HOME_DIR/state/.home-summary-refresh.log"
rm -f "$HOME_DIR/state/.home-summary-refresh.backoff"
PATH="$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$HOME_DIR" \
  FM_HOME_SUMMARY_TIMEOUT=3 "$WRITER" --best-effort \
  || fail "a lock-wait timeout changed the best-effort caller result"
grep -F 'refresh exceeded its 3-second deadline in stage lock-wait' \
  "$HOME_DIR/state/.home-summary-refresh.log" >/dev/null \
  || fail "the lock wait was not named in the failure log: $(cat "$HOME_DIR/state/.home-summary-refresh.log")"
[ ! -e "$HOME_DIR/state/.home-summary-refresh.backoff" ] \
  || fail "a lock-wait timeout changed another owner's backoff"
printf 'failures=2\nnext=0\n' > "$HOME_DIR/state/.home-summary-refresh.backoff"
PATH="$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$HOME_DIR" \
  FM_HOME_SUMMARY_IF_IDLE=1 FM_HOME_SUMMARY_TIMEOUT=30 "$WRITER" \
  || fail "an if-idle refresh behind a held lock did not skip cleanly"
[ -f "$HOME_DIR/state/.home-summary-refresh.backoff" ] \
  || fail "an if-idle refresh that skipped a held lock cleared the backoff"
kill "$LOCK_HOLDER_PID" >/dev/null 2>&1 || true
wait "$LOCK_HOLDER_PID" >/dev/null 2>&1 || true
LOCK_HOLDER_PID=
pass "best-effort refresh bounds publication lock acquisition"

# A refresh that blows its deadline inside a slow stage must name that stage in
# the failure log, and must leave the last good summary untouched so it keeps its
# own generated timestamp rather than the time of the failed attempt.
STAGE_MARKER="$TMP_ROOT/stage-no-mistakes.pid"
rm -f "$STAGE_MARKER"
run_writer "$NOW_TWO" "$EPOCH_TWO" || fail "could not settle a good ledger before the slow-stage check"
cp "$HOME_DIR/state/home-summary.json" "$TMP_ROOT/stage-prior-ledger.json"
: > "$HOME_DIR/state/.home-summary-refresh.log"
printf 'working: a status change forces a recompute\n' >> "$HOME_DIR/state/ledger-task.status"
PATH="$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$HOME_DIR" \
  FM_SNAPSHOT_NOW="$NOW_THREE" FM_SNAPSHOT_NOW_EPOCH="$EPOCH_THREE" \
  FM_TEST_NM_MARKER="$STAGE_MARKER" FM_TEST_NM_SLEEP=30 \
  FM_HOME_SUMMARY_TIMEOUT=3 "$WRITER" --best-effort \
  || fail "a slow-stage timeout changed the best-effort caller result"
stage_nm_pid=$(cat "$STAGE_MARKER" 2>/dev/null || true)
[ -z "$stage_nm_pid" ] || kill -KILL "$stage_nm_pid" >/dev/null 2>&1 || true
grep -F 'refresh exceeded its 3-second deadline in stage task-observation' \
  "$HOME_DIR/state/.home-summary-refresh.log" >/dev/null \
  || fail "the slow stage was not named in the failure log: $(cat "$HOME_DIR/state/.home-summary-refresh.log")"
grep -E 'stages: lock-wait@[0-9]+ producer@[0-9]+ backlog@[0-9]+ task-observation@[0-9]+' \
  "$HOME_DIR/state/.home-summary-refresh.log" >/dev/null \
  || fail "the failure log did not list the stage offsets: $(cat "$HOME_DIR/state/.home-summary-refresh.log")"
cmp -s "$TMP_ROOT/stage-prior-ledger.json" "$HOME_DIR/state/home-summary.json" \
  || fail "a failed refresh replaced the last good ledger"
[ "$(jq -r '.generated' "$HOME_DIR/state/home-summary.json")" = "$NOW_TWO" ] \
  || fail "the last good ledger lost its true generated timestamp"
[ "$(jq -r '.generated_epoch' "$HOME_DIR/state/home-summary.json")" = "$EPOCH_TWO" ] \
  || fail "the last good ledger lost its true generated epoch"
ls "$HOME_DIR/state"/.home-summary-stage.* >/dev/null 2>&1 \
  && fail "the failed refresh leaked its stage file"
pass "a deadline failure names the slow stage and keeps the last good summary"

# Signalling the parent while its worker is still running must not leak the
# per-attempt stage file in state/.
SIGNAL_MARKER="$TMP_ROOT/signal-no-mistakes.pid"
rm -f "$SIGNAL_MARKER" "$HOME_DIR/state/.home-summary-refresh.backoff"
printf 'working: a status change forces a recompute\n' >> "$HOME_DIR/state/ledger-task.status"
PATH="$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$HOME_DIR" \
  FM_SNAPSHOT_NOW="$NOW_THREE" FM_SNAPSHOT_NOW_EPOCH="$EPOCH_THREE" \
  FM_TEST_NM_MARKER="$SIGNAL_MARKER" FM_TEST_NM_SLEEP=30 \
  "$WRITER" --best-effort > /dev/null 2>&1 &
SLOW_WRITER_PID=$!
i=0
while [ ! -s "$SIGNAL_MARKER" ] && [ "$i" -lt 200 ]; do
  kill -0 "$SLOW_WRITER_PID" 2>/dev/null || break
  sleep 0.05
  i=$((i + 1))
done
[ -s "$SIGNAL_MARKER" ] || fail "the signalled-parent refresh never reached its slow worker"
ls "$HOME_DIR/state"/.home-summary-stage.* >/dev/null 2>&1 \
  || fail "the parent did not create a stage file to clean up"
kill -TERM "$SLOW_WRITER_PID" >/dev/null 2>&1 || true
wait "$SLOW_WRITER_PID" >/dev/null 2>&1 || true
SLOW_WRITER_PID=
signal_nm_pid=$(cat "$SIGNAL_MARKER" 2>/dev/null || true)
[ -z "$signal_nm_pid" ] || kill -KILL "$signal_nm_pid" >/dev/null 2>&1 || true
ls "$HOME_DIR/state"/.home-summary-stage.* >/dev/null 2>&1 \
  && fail "a signalled parent leaked its stage file"
pass "a signalled parent removes its stage file"

# The producer reports stages only through a descriptor its caller opened, never
# by path: a stage file the caller already removed (a signalled parent cleaned it
# up) is not recreated, and a descriptor that is not open is ignored.
GONE_LOG="$TMP_ROOT/gone-stage.log"
: > "$GONE_LOG"
exec 9>>"$GONE_LOG"
rm -f "$GONE_LOG"
PATH="$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$HOME_DIR" \
  FM_SNAPSHOT_NOW="$NOW_THREE" FM_SNAPSHOT_NOW_EPOCH="$EPOCH_THREE" \
  FM_SNAPSHOT_STAGE_FD=9 "$SNAPSHOT" --secondmate-home-summary >/dev/null 2>&1 \
  || fail "the producer failed with a removed stage file"
exec 9>&-
[ ! -e "$GONE_LOG" ] || fail "the producer recreated a removed stage file"
LIVE_LOG="$TMP_ROOT/live-stage.log"
: > "$LIVE_LOG"
exec 9>>"$LIVE_LOG"
PATH="$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$HOME_DIR" \
  FM_SNAPSHOT_NOW="$NOW_THREE" FM_SNAPSHOT_NOW_EPOCH="$EPOCH_THREE" \
  FM_SNAPSHOT_STAGE_FD=9 "$SNAPSHOT" --secondmate-home-summary >/dev/null 2>&1 \
  || fail "the producer failed with a live stage descriptor"
exec 9>&-
grep -E '^summary	[0-9]+$' "$LIVE_LOG" >/dev/null \
  || fail "the producer did not report its stages to the open descriptor"
PATH="$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$HOME_DIR" \
  FM_SNAPSHOT_NOW="$NOW_THREE" FM_SNAPSHOT_NOW_EPOCH="$EPOCH_THREE" \
  FM_SNAPSHOT_STAGE_FD=7 "$SNAPSHOT" --secondmate-home-summary >/dev/null 2>&1 \
  || fail "the producer failed with a stage descriptor that is not open"
pass "the producer never recreates a deleted stage log"

# Opening the stage file is bounded by the refresh deadline: the worker, not the
# parent, creates and opens it. A stage path that blocks on open (a named pipe
# with no reader) stands in for a stalled filesystem, and only a refresh whose
# parent never touches that path inside its own process returns in time.
STALL_PATH="$HOME_DIR/state/.home-summary-stage.stalled"
# Cancellation above records a failure; this case must attempt a refresh.
rm -f "$STALL_PATH" "$HOME_DIR/state/.home-summary-refresh.backoff"
mkfifo "$STALL_PATH"
: > "$HOME_DIR/state/.home-summary-refresh.log"
started=$(date +%s)
PATH="$FAKEBIN:$PATH" FM_HOME_SUMMARY_STAGE_PATH="$STALL_PATH" \
  FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$HOME_DIR" FM_HOME_SUMMARY_TIMEOUT=2 \
  "$WRITER" --best-effort \
  || fail "a stalled stage-file open changed the best-effort caller result"
elapsed=$(( $(date +%s) - started ))
[ "$elapsed" -lt 20 ] || fail "a stalled stage-file open held the refresh for $elapsed seconds"
grep -F 'refresh exceeded its 2-second deadline before its first stage' \
  "$HOME_DIR/state/.home-summary-refresh.log" >/dev/null \
  || fail "a stalled stage-file open was not logged: $(cat "$HOME_DIR/state/.home-summary-refresh.log")"
[ ! -e "$STALL_PATH" ] || fail "a stalled stage-file open left its stage path behind"
pass "stage-file open is bounded by the refresh deadline"

HANGBIN="$TMP_ROOT/hangbin"
mkdir -p "$HANGBIN"
cat > "$HANGBIN/jq" <<'SH'
#!/usr/bin/env bash
for arg in "$@"; do
  case "$arg" in
    */.home-summary.json.*) sleep 120 ;;
  esac
done
exec "$FM_TEST_REAL_JQ" "$@"
SH
chmod +x "$HANGBIN/jq"
rm -f "$HOME_DIR/state/.home-summary-refresh.backoff"
started=$(date +%s)
PATH="$HANGBIN:$FAKEBIN:$PATH" FM_TEST_REAL_JQ="$REAL_JQ" \
  FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$HOME_DIR" FM_HOME_SUMMARY_TIMEOUT=1 \
  "$WRITER" --best-effort \
  || fail "validation timeout changed the best-effort caller result"
elapsed=$(( $(date +%s) - started ))
[ "$elapsed" -lt 4 ] || fail "best-effort refresh waited $elapsed seconds on validation"
grep -F 'refresh exceeded its 1-second deadline' \
  "$HOME_DIR/state/.home-summary-refresh.log" >/dev/null \
  || fail "publication validation timeout was not logged"
pass "best-effort refresh bounds validation and publication"

# A worker killed at the deadline right after it created the stage file must not
# leave that file behind: the parent removes the name it handed out.
# Use the normal 60-second collection budget here. A short budget can expire
# during task observation on a loaded host, before the blocked validation this
# case needs to exercise. Keep validation blocked beyond that whole budget.
ORPHAN_PATH="$HOME_DIR/state/.home-summary-stage.orphan"
rm -f "$ORPHAN_PATH" "$HOME_DIR/state/.home-summary-refresh.backoff"
: > "$HOME_DIR/state/.home-summary-refresh.log"
PATH="$HANGBIN:$FAKEBIN:$PATH" FM_TEST_REAL_JQ="$REAL_JQ" \
  FM_HOME_SUMMARY_STAGE_PATH="$ORPHAN_PATH" \
  FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$HOME_DIR" FM_HOME_SUMMARY_TIMEOUT=60 \
  "$WRITER" --best-effort \
  || fail "a deadline hit after stage-file creation changed the best-effort caller result"
grep -F 'refresh exceeded its 60-second deadline in stage validate' \
  "$HOME_DIR/state/.home-summary-refresh.log" >/dev/null \
  || fail "the worker did not write to the stage file the parent named: $(cat "$HOME_DIR/state/.home-summary-refresh.log")"
[ ! -e "$ORPHAN_PATH" ] || fail "a worker killed after creating the stage file left it behind"
pass "a stage file created before a deadline kill is removed"

# After the worker ends, the parent reads the stage file and removes it under its
# own short limit, so a state filesystem that stalls on those operations cannot
# hold the caller past the deadline. The shims stall tail and rm on the stage
# path only; a FIFO could not show this, because stat and unlink never block on one.
STALLFS="$TMP_ROOT/stall-fs-bin"
REAL_RM=$(command -v rm)
mkdir -p "$STALLFS"
for shim in tail rm; do
  real=$(command -v "$shim")
  cat > "$STALLFS/$shim" <<SH
#!/usr/bin/env bash
for arg in "\$@"; do
  case "\$arg" in
    */.home-summary-stage.*) sleep 30 ;;
  esac
done
exec "$real" "\$@"
SH
  chmod +x "$STALLFS/$shim"
done
: > "$HOME_DIR/state/.home-summary-refresh.log"; rm -f "$HOME_DIR/state/.home-summary-refresh.backoff"
started=$(date +%s)
PATH="$STALLFS:$HANGBIN:$FAKEBIN:$PATH" FM_TEST_REAL_JQ="$REAL_JQ" \
  FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$HOME_DIR" FM_HOME_SUMMARY_TIMEOUT=3 \
  "$WRITER" --best-effort \
  || fail "a stalled stage-file read changed the best-effort caller result"
elapsed=$(( $(date +%s) - started ))
[ "$elapsed" -lt 20 ] || fail "stalled parent-side stage-file operations held the refresh for $elapsed seconds"
grep -F 'refresh exceeded its 3-second deadline' "$HOME_DIR/state/.home-summary-refresh.log" >/dev/null \
  || fail "the deadline was not logged when parent-side stage operations stalled: $(cat "$HOME_DIR/state/.home-summary-refresh.log")"
grep -F 'refresh exceeded its 3-second deadline (stage unreadable)' "$HOME_DIR/state/.home-summary-refresh.log" >/dev/null \
  || fail "an unreadable stage file was not reported as unreadable: $(cat "$HOME_DIR/state/.home-summary-refresh.log")"
if grep -F 'before its first stage' "$HOME_DIR/state/.home-summary-refresh.log" >/dev/null; then
  fail "an unreadable stage file was reported as a deadline before the first stage"
fi
"$REAL_RM" -f "$HOME_DIR/state"/.home-summary-stage.*
pass "parent-side stage-file reads and removals are bounded"

# A failed read must still be diagnosed when unrelated setup would stall.
test_unreadable_stage_diagnostic

# Kill the parent before the worker opens its stage file. The timeout runner may
# cancel the worker before that open, or the worker may finish and clean up its
# own stage file. Neither path may leave a running worker or a stage file behind.
SLOWBIN="$TMP_ROOT/slow-orphan-bin"
REAL_MKDIR=$(command -v mkdir)
mkdir -p "$SLOWBIN"
cat > "$SLOWBIN/mkdir" <<'SH'
#!/usr/bin/env bash
if [ -n "${FM_HOME_SUMMARY_STAGE_FILE:-}" ] && [ -n "${FM_TEST_MKDIR_MARK:-}" ] \
    && [ ! -e "$FM_TEST_MKDIR_MARK" ]; then
  printf '%s\n' "$PPID" > "$FM_TEST_MKDIR_MARK"
  sleep 3
fi
exec "$FM_TEST_REAL_MKDIR" "$@"
SH
chmod +x "$SLOWBIN/mkdir"
ORPHAN_MARK="$TMP_ROOT/orphan-mkdir.mark"
rm -f "$ORPHAN_MARK" "$HOME_DIR/state"/.home-summary-stage.* "$HOME_DIR/state/.home-summary-refresh.backoff"
printf 'working: a status change forces a recompute\n' >> "$HOME_DIR/state/ledger-task.status"
PATH="$SLOWBIN:$FAKEBIN:$PATH" FM_TEST_REAL_MKDIR="$REAL_MKDIR" FM_TEST_REAL_JQ="$REAL_JQ" \
  FM_TEST_MKDIR_MARK="$ORPHAN_MARK" \
  FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$HOME_DIR" \
  "$WRITER" --best-effort > /dev/null 2>&1 &
ORPHAN_PARENT=$!
i=0
while [ ! -e "$ORPHAN_MARK" ] && [ "$i" -lt 200 ]; do sleep 0.05; i=$((i + 1)); done
[ -e "$ORPHAN_MARK" ] || fail "the worker never reached its state-directory step"
ORPHAN_WORKER_PID=$(cat "$ORPHAN_MARK")
SLOW_WORKER_PGID=$(ps -o pgid= -p "$ORPHAN_WORKER_PID" 2>/dev/null | tr -d '[:space:]')
test_pgid=$(ps -o pgid= -p "$$" 2>/dev/null | tr -d '[:space:]')
case "$SLOW_WORKER_PGID" in
  ''|*[!0-9]*) fail "the orphan fixture did not record its worker process group" ;;
esac
[ "$SLOW_WORKER_PGID" != "$test_pgid" ] \
  || fail "the orphan fixture worker did not have an isolated process group"
kill -KILL "$ORPHAN_PARENT" >/dev/null 2>&1 || true
wait "$ORPHAN_PARENT" >/dev/null 2>&1 || true
i=0
while ps -p "$ORPHAN_WORKER_PID" -o stat= 2>/dev/null \
    | awk '$1 !~ /^Z/ { alive=1 } END { exit !alive }'; do
  [ "$i" -lt 900 ] || fail "a refresh worker outlived its parent's death and refresh deadline"
  sleep 0.1
  i=$((i + 1))
done
SLOW_WORKER_PGID=
if ls "$HOME_DIR/state"/.home-summary-stage.* >/dev/null 2>&1; then
  fail "a worker whose parent is gone left its stage file behind"
fi
pass "parent loss leaves no running refresh worker or stage file"

# A fresh home has no state directory when the refresh starts. The wake library
# creates it in the worker before the stage file is opened, so a deadline hit on a
# first refresh still names its stage rather than claiming it never started.
FRESH_HOME="$TMP_ROOT/fresh-home"
rm -rf "${FRESH_HOME:?}"
cp -R "$HOME_DIR" "$FRESH_HOME"
rm -rf "${FRESH_HOME:?}/state"
PATH="$HANGBIN:$FAKEBIN:$PATH" FM_TEST_REAL_JQ="$REAL_JQ" \
  FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$FRESH_HOME" FM_HOME_SUMMARY_TIMEOUT=60 \
  "$WRITER" --best-effort \
  || fail "a first refresh on a home without a state directory changed the best-effort caller result"
grep -F 'refresh exceeded its 60-second deadline in stage validate' \
  "$FRESH_HOME/state/.home-summary-refresh.log" >/dev/null \
  || fail "a first refresh with no state directory did not name its stage: $(cat "$FRESH_HOME/state/.home-summary-refresh.log" 2>&1)"
pass "a first refresh on a home without a state directory names its stage"

# The stage path override is honored only for a path under the state directory
# named like the default. A stray value pointing elsewhere must not make the
# refresh append to or delete an unrelated file.
DECOY="$TMP_ROOT/decoy-not-a-stage-file"
printf 'keep me\n' > "$DECOY"
PATH="$FAKEBIN:$PATH" FM_HOME_SUMMARY_STAGE_PATH="$DECOY" \
  FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$HOME_DIR" \
  "$WRITER" || fail "a stray stage path override broke a normal refresh"
[ "$(cat "$DECOY")" = "keep me" ] || fail "a stray stage path override let the refresh modify or delete an unrelated file"
printf 'working: status change\n' >> "$HOME_DIR/state/ledger-task.status"
PATH="$HANGBIN:$FAKEBIN:$PATH" FM_TEST_REAL_JQ="$REAL_JQ" FM_HOME_SUMMARY_STAGE_PATH="$DECOY" \
  FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$HOME_DIR" FM_HOME_SUMMARY_TIMEOUT=3 \
  "$WRITER" --best-effort || fail "a stray stage path override changed a failing best-effort refresh"
[ "$(cat "$DECOY")" = "keep me" ] || fail "a failing refresh touched an unrelated file named by a stray override"
pass "a stray stage path override never touches an unrelated file"

# A deadline hit while validating, or while publishing, must name that stage
# rather than blaming the producer's last stage, and the offsets must share one
# timeline that includes the worker's own stages.
# As above, allow the normal collection budget before requiring a late stage.
: > "$HOME_DIR/state/.home-summary-refresh.log"; rm -f "$HOME_DIR/state/.home-summary-refresh.backoff"
PATH="$HANGBIN:$FAKEBIN:$PATH" FM_TEST_REAL_JQ="$REAL_JQ" \
  FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$HOME_DIR" FM_HOME_SUMMARY_TIMEOUT=60 \
  "$WRITER" --best-effort \
  || fail "a validation stage timeout changed the best-effort caller result"
grep -F 'refresh exceeded its 60-second deadline in stage validate' \
  "$HOME_DIR/state/.home-summary-refresh.log" >/dev/null \
  || fail "the validate stage was not named in the failure log: $(cat "$HOME_DIR/state/.home-summary-refresh.log")"
grep -E 'stages: lock-wait@[0-9]+ producer@[0-9]+ backlog@[0-9]+ .*summary@[0-9]+ validate@[0-9]+' \
  "$HOME_DIR/state/.home-summary-refresh.log" >/dev/null \
  || fail "the stage list did not run lock-wait, producer, the producer's stages, then validate: $(cat "$HOME_DIR/state/.home-summary-refresh.log")"
PUBBIN="$TMP_ROOT/pub-hangbin"
REAL_MV=$(command -v mv)
mkdir -p "$PUBBIN"
cat > "$PUBBIN/mv" <<'SH'
#!/usr/bin/env bash
for arg in "$@"; do
  case "$arg" in
    */home-summary.json) sleep 120 ;;
  esac
done
exec "$FM_TEST_REAL_MV" "$@"
SH
chmod +x "$PUBBIN/mv"
: > "$HOME_DIR/state/.home-summary-refresh.log"; rm -f "$HOME_DIR/state/.home-summary-refresh.backoff"
PATH="$PUBBIN:$FAKEBIN:$PATH" FM_TEST_REAL_MV="$REAL_MV" \
  FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$HOME_DIR" FM_HOME_SUMMARY_TIMEOUT=60 \
  "$WRITER" --best-effort \
  || fail "a publish stage timeout changed the best-effort caller result"
grep -F 'refresh exceeded its 60-second deadline in stage publish' \
  "$HOME_DIR/state/.home-summary-refresh.log" >/dev/null \
  || fail "the publish stage was not named in the failure log: $(cat "$HOME_DIR/state/.home-summary-refresh.log")"
pass "a deadline names the lock-wait, validate and publish stages"

# A failure the worker handles itself, with no deadline involved, must name its
# stage too: a malformed document in validate, a refused replacement in publish.
JQFAILBIN="$TMP_ROOT/jq-fail-bin"
mkdir -p "$JQFAILBIN"
cat > "$JQFAILBIN/jq" <<'SH'
#!/usr/bin/env bash
for arg in "$@"; do
  case "$arg" in
    */.home-summary.json.*) exit 1 ;;
  esac
done
exec "$FM_TEST_REAL_JQ" "$@"
SH
chmod +x "$JQFAILBIN/jq"
: > "$HOME_DIR/state/.home-summary-refresh.log"; rm -f "$HOME_DIR/state/.home-summary-refresh.backoff"
PATH="$JQFAILBIN:$FAKEBIN:$PATH" FM_TEST_REAL_JQ="$REAL_JQ" \
  FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$HOME_DIR" \
  "$WRITER" --best-effort \
  || fail "a worker-handled validation failure changed the best-effort caller result"
grep -F 'summary producer returned a malformed ledger document in stage validate (stages: lock-wait@' \
  "$HOME_DIR/state/.home-summary-refresh.log" >/dev/null \
  || fail "a worker-handled validation failure did not name its stage: $(cat "$HOME_DIR/state/.home-summary-refresh.log")"
MVFAILBIN="$TMP_ROOT/mv-fail-bin"
mkdir -p "$MVFAILBIN"
cat > "$MVFAILBIN/mv" <<'SH'
#!/usr/bin/env bash
for arg in "$@"; do
  case "$arg" in
    */home-summary.json) exit 1 ;;
  esac
done
exec "$FM_TEST_REAL_MV" "$@"
SH
chmod +x "$MVFAILBIN/mv"
: > "$HOME_DIR/state/.home-summary-refresh.log"; rm -f "$HOME_DIR/state/.home-summary-refresh.backoff"
PATH="$MVFAILBIN:$FAKEBIN:$PATH" FM_TEST_REAL_MV="$REAL_MV" \
  FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$HOME_DIR" \
  "$WRITER" --best-effort \
  || fail "a worker-handled publish failure changed the best-effort caller result"
grep -F 'atomic ledger replacement failed' "$HOME_DIR/state/.home-summary-refresh.log" \
  | grep -F ' in stage publish (stages: lock-wait@' >/dev/null \
  || fail "a worker-handled publish failure did not name its stage: $(cat "$HOME_DIR/state/.home-summary-refresh.log")"
# Without --best-effort the direct caller sees the same stage on stderr.
PATH="$MVFAILBIN:$FAKEBIN:$PATH" FM_TEST_REAL_MV="$REAL_MV" \
  FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$HOME_DIR" \
  "$WRITER" 2> "$TMP_ROOT/direct-failure.err" \
  && fail "a refused replacement did not fail the direct caller"
grep -F ' in stage publish (stages: ' "$TMP_ROOT/direct-failure.err" >/dev/null \
  || fail "the direct caller did not see the failing stage: $(cat "$TMP_ROOT/direct-failure.err")"
pass "a failure the worker handles itself names its stage"

# The producer reads current state for every task through a sliding window, not
# in barriers. Five tasks run behind two slots: the first task's read cannot end
# until the other four have, so it only finishes if the window refills a slot the
# moment a fast task ends. A barrier, or serial reads, strand that read until the
# fake gives up, and the event order below fails. The assertion counts reads and
# their overlap, never elapsed time. Give the intentionally blocked read enough
# budget for all four peer reads, rather than the production per-read timeout.
# Endpoint observations must also finish before comparing windows. Short liveness
# deadlines can expire under host load and change otherwise identical task rows.
SLIDE_HOME="$TMP_ROOT/slide-home"
mkdir -p "$SLIDE_HOME/state" "$SLIDE_HOME/data" "$SLIDE_HOME/config" "$SLIDE_HOME/projects"
SLIDE_HOME=$(cd "$SLIDE_HOME" && pwd -P)
printf '# Seeded Firstmate home\n' > "$SLIDE_HOME/AGENTS.md"
printf 'mate\n' > "$SLIDE_HOME/.fm-secondmate-home"
{
  printf '## In flight\n'
  n=1
  while [ "$n" -le 5 ]; do
    printf -- '- [ ] slide-%s - Window task %s (repo: firstmate) (kind: ship) (since 2026-08-28)\n' "$n" "$n"
    fm_git_init_commit "$SLIDE_HOME/projects/slide-$n"
    git -C "$SLIDE_HOME/projects/slide-$n" checkout -q -b "fm/slide-$n"
    fm_write_meta "$SLIDE_HOME/state/slide-$n.meta" \
      "window=fmtest:fm-slide-$n" "worktree=$SLIDE_HOME/projects/slide-$n" \
      "project=firstmate" "harness=claude" "kind=ship" "mode=no-mistakes" \
      "spawn_gen=fm.slide$n"
    printf 'working: window fixture\n' > "$SLIDE_HOME/state/slide-$n.status"
    n=$((n + 1))
  done
  printf '\n## Queued\n\n## Done\n'
} > "$SLIDE_HOME/data/backlog.md"
SLIDEBIN="$TMP_ROOT/slide-bin"
mkdir -p "$SLIDEBIN"
cat > "$SLIDEBIN/no-mistakes" <<'SH'
#!/usr/bin/env bash
[ -n "${FM_TEST_SLIDE_LOG:-}" ] && [ "$*" = "axi status" ] || exit 0
id=$(basename "$PWD")
case "$id" in slide-*) ;; *) exit 0 ;; esac
printf 'start %s\n' "$id" >> "$FM_TEST_SLIDE_LOG"
if [ "$id" = slide-1 ]; then
  n=0
  while [ "$(grep -c '^end ' "$FM_TEST_SLIDE_LOG")" -lt 4 ] && [ "$n" -lt 600 ]; do
    sleep 0.05
    n=$((n + 1))
  done
fi
printf 'end %s\n' "$id" >> "$FM_TEST_SLIDE_LOG"
exit 0
SH
chmod +x "$SLIDEBIN/no-mistakes"
run_slide() {  # <concurrency> [log]
  PATH="$SLIDEBIN:$FAKEBIN:$PATH" FM_TEST_SLIDE_LOG="${2:-}" \
    FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$SLIDE_HOME" \
    FM_SNAPSHOT_NOW="$NOW_ONE" FM_SNAPSHOT_NOW_EPOCH="$EPOCH_ONE" \
    FM_SNAPSHOT_LOCAL_READ_CONCURRENCY="$1" \
    FM_SNAPSHOT_ENDPOINT_TIMEOUT=90 FM_CREW_STATE_PANE_TIMEOUT=90 \
    FM_SNAPSHOT_CREW_STATE_TIMEOUT=120 FM_CREW_STATE_NM_TIMEOUT=90 \
    "$SNAPSHOT" --secondmate-home-summary
}
SLIDE_LOG="$TMP_ROOT/slide-events.log"
: > "$SLIDE_LOG"
run_slide 2 "$SLIDE_LOG" > "$TMP_ROOT/slide-window.json" \
  || fail "the sliding-window producer run failed"
[ "$(grep -c '^start ' "$SLIDE_LOG")" -eq 5 ] \
  || fail "the window did not read all five tasks once: $(tr '\n' ' ' < "$SLIDE_LOG")"
[ "$(tail -n 1 "$SLIDE_LOG")" = "end slide-1" ] \
  || fail "a free slot was not refilled while the slow read ran (barrier or serial reads): $(tr '\n' ' ' < "$SLIDE_LOG")"
max_inflight=$(awk '/^start /{n++; if (n>m) m=n} /^end /{n--} END{print m+0}' "$SLIDE_LOG")
[ "$max_inflight" -eq 2 ] \
  || fail "the window ran $max_inflight reads at once instead of its limit of 2: $(tr '\n' ' ' < "$SLIDE_LOG")"
# The composed summary must not depend on how many reads overlapped.
run_slide 1 > "$TMP_ROOT/slide-serial.json" || fail "the serial producer run failed"
run_slide 16 > "$TMP_ROOT/slide-wide.json" || fail "the wide producer run failed"
jq -S . "$TMP_ROOT/slide-serial.json" > "$TMP_ROOT/slide-serial.norm"
jq -S . "$TMP_ROOT/slide-window.json" > "$TMP_ROOT/slide-window.norm"
jq -S . "$TMP_ROOT/slide-wide.json" > "$TMP_ROOT/slide-wide.norm"
cmp -s "$TMP_ROOT/slide-serial.norm" "$TMP_ROOT/slide-window.norm" \
  || fail "overlapping reads changed the summary: $(diff "$TMP_ROOT/slide-serial.norm" "$TMP_ROOT/slide-window.norm" | head -5)"
cmp -s "$TMP_ROOT/slide-serial.norm" "$TMP_ROOT/slide-wide.norm" \
  || fail "a wide window changed the summary"
jq -e '(.invalidity.ids | sort) == ["slide-1","slide-2","slide-3","slide-4","slide-5"] and .counts.endpoints == 5' \
  "$TMP_ROOT/slide-window.json" >/dev/null \
  || fail "the window summary lost a task row: $(jq -c '[.invalidity, .counts]' "$TMP_ROOT/slide-window.json")"
pass "current-state reads refill a free slot and never change the summary"

# Row composition goes through the same window. The fake jq stands in for the
# row builder's final compose step (the only jq call that carries both the task
# id and the observation time): slide-1's compose cannot end until the other four
# composes have, so a serial row builder strands it and the event order fails.
# Reads here are instant, so only row composition can overlap. The comparison is
# on complete task rows from --json, because the summary projection drops fields.
ROWBIN="$TMP_ROOT/row-bin"
mkdir -p "$ROWBIN"
cat > "$ROWBIN/jq" <<'SH'
#!/usr/bin/env bash
id=
saw_observed=0
prev=
for arg in "$@"; do
  [ "$prev" = id ] && [ -z "$id" ] && id=$arg
  [ "$arg" = observed_at ] && saw_observed=1
  prev=$arg
done
case "$id" in slide-*) ;; *) id= ;; esac
if [ -n "${FM_TEST_ROW_LOG:-}" ] && [ -n "$id" ] && [ "$saw_observed" -eq 1 ]; then
  printf 'start %s\n' "$id" >> "$FM_TEST_ROW_LOG"
  if [ "$id" = slide-1 ]; then
    n=0
    while [ "$(grep -c '^end ' "$FM_TEST_ROW_LOG")" -lt 4 ] && [ "$n" -lt 600 ]; do
      sleep 0.05
      n=$((n + 1))
    done
  fi
  "$FM_TEST_REAL_JQ" "$@"
  rc=$?
  printf 'end %s\n' "$id" >> "$FM_TEST_ROW_LOG"
  exit "$rc"
fi
exec "$FM_TEST_REAL_JQ" "$@"
SH
chmod +x "$ROWBIN/jq"
run_rows() {  # <concurrency> [log]
  PATH="$ROWBIN:$SLIDEBIN:$FAKEBIN:$PATH" FM_TEST_REAL_JQ="$REAL_JQ" FM_TEST_ROW_LOG="${2:-}" \
    FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$SLIDE_HOME" \
    FM_SNAPSHOT_NOW="$NOW_ONE" FM_SNAPSHOT_NOW_EPOCH="$EPOCH_ONE" \
    FM_SNAPSHOT_LOCAL_READ_CONCURRENCY="$1" \
    FM_SNAPSHOT_ENDPOINT_TIMEOUT=90 FM_CREW_STATE_PANE_TIMEOUT=90 \
    FM_SNAPSHOT_CREW_STATE_TIMEOUT=120 FM_CREW_STATE_NM_TIMEOUT=90 \
    "$SNAPSHOT" --json
}
ROW_LOG="$TMP_ROOT/row-events.log"
: > "$ROW_LOG"
run_rows 2 "$ROW_LOG" > "$TMP_ROOT/rows-window.json" \
  || fail "the windowed row-composition run failed"
[ "$(grep -c '^start ' "$ROW_LOG")" -eq 5 ] \
  || fail "row composition did not run once per task: $(tr '\n' ' ' < "$ROW_LOG")"
[ "$(tail -n 1 "$ROW_LOG")" = "end slide-1" ] \
  || fail "row composition did not overlap behind the window (serial rows): $(tr '\n' ' ' < "$ROW_LOG")"
max_rows=$(awk '/^start /{n++; if (n>m) m=n} /^end /{n--} END{print m+0}' "$ROW_LOG")
[ "$max_rows" -eq 2 ] \
  || fail "row composition ran $max_rows at once instead of the window limit of 2: $(tr '\n' ' ' < "$ROW_LOG")"
run_rows 1 > "$TMP_ROOT/rows-serial.json" || fail "the serial row run failed"
run_rows 16 > "$TMP_ROOT/rows-wide.json" || fail "the wide row run failed"
jq -S '.tasks' "$TMP_ROOT/rows-serial.json" > "$TMP_ROOT/rows-serial.norm"
jq -S '.tasks' "$TMP_ROOT/rows-window.json" > "$TMP_ROOT/rows-window.norm"
jq -S '.tasks' "$TMP_ROOT/rows-wide.json" > "$TMP_ROOT/rows-wide.norm"
# The fake tmux inventory has no windows. A timed-out probe is not an equivalent
# observation, even if every run happened to time out in the same way.
for row_run in serial window wide; do
  jq -e '(.tasks | length) == 5 and all(.tasks[];
    .endpoint.exists == false and .endpoint.status == "absent")' \
    "$TMP_ROOT/rows-$row_run.json" >/dev/null \
    || fail "the $row_run run did not observe all five absent fixture endpoints"
done
cmp -s "$TMP_ROOT/rows-serial.norm" "$TMP_ROOT/rows-window.norm" \
  || fail "overlapping row composition changed a task row: $(diff "$TMP_ROOT/rows-serial.norm" "$TMP_ROOT/rows-window.norm" | head -5)"
cmp -s "$TMP_ROOT/rows-serial.norm" "$TMP_ROOT/rows-wide.norm" \
  || fail "a wide window changed a task row: $(diff -u "$TMP_ROOT/rows-serial.norm" "$TMP_ROOT/rows-wide.norm" | head -40)"
pass "row composition overlaps behind the window and keeps every task row identical"

# Task ids may contain dots, so a task named like another task's row file ("ship"
# and "ship.row") must not share files with it: both rows survive the snapshot.
DOT_HOME="$TMP_ROOT/dot-home"
mkdir -p "$DOT_HOME/state" "$DOT_HOME/data" "$DOT_HOME/config" "$DOT_HOME/projects"
DOT_HOME=$(cd "$DOT_HOME" && pwd -P)
printf '# Seeded Firstmate home\n' > "$DOT_HOME/AGENTS.md"
printf 'mate\n' > "$DOT_HOME/.fm-secondmate-home"
{
  printf '## In flight\n'
  for dot_id in ship ship.row; do
    printf -- '- [ ] %s - Dotted task %s (repo: firstmate) (kind: ship) (since 2026-08-28)\n' "$dot_id" "$dot_id"
    fm_git_init_commit "$DOT_HOME/projects/$dot_id"
    git -C "$DOT_HOME/projects/$dot_id" checkout -q -b "fm/$dot_id"
    fm_write_meta "$DOT_HOME/state/$dot_id.meta" \
      "window=fmtest:fm-$dot_id" "worktree=$DOT_HOME/projects/$dot_id" \
      "project=firstmate" "harness=claude" "kind=ship" "mode=no-mistakes" \
      "spawn_gen=fm.dot$dot_id"
    printf 'working: dotted fixture\n' > "$DOT_HOME/state/$dot_id.status"
  done
  printf '\n## Queued\n\n## Done\n'
} > "$DOT_HOME/data/backlog.md"
for dot_conc in 1 16; do
  PATH="$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$DOT_HOME" \
    FM_SNAPSHOT_NOW="$NOW_ONE" FM_SNAPSHOT_NOW_EPOCH="$EPOCH_ONE" \
    FM_SNAPSHOT_LOCAL_READ_CONCURRENCY="$dot_conc" \
    "$SNAPSHOT" --json > "$TMP_ROOT/dot-snapshot-$dot_conc.json" 2> "$TMP_ROOT/dot-snapshot-$dot_conc.err" \
    || fail "a snapshot of tasks named ship and ship.row failed at concurrency $dot_conc: $(cat "$TMP_ROOT/dot-snapshot-$dot_conc.err")"
  jq -e '([.tasks[].id] | sort) == ["ship","ship.row"]' "$TMP_ROOT/dot-snapshot-$dot_conc.json" >/dev/null \
    || fail "a dotted task id lost or swapped its row at concurrency $dot_conc: $(jq -c '[.tasks[].id]' "$TMP_ROOT/dot-snapshot-$dot_conc.json")"
done
pass "task ids that extend another task's row file name keep separate rows"

MKBIN="$TMP_ROOT/mkdir-hangbin"
REAL_MKDIR=$(command -v mkdir)
mkdir -p "$MKBIN"
cat > "$MKBIN/mkdir" <<'SH'
#!/usr/bin/env bash
for arg in "$@"; do
  if [ "$arg" = "$FM_TEST_STALLED_STATE" ]; then
    sleep 30
  fi
done
exec "$FM_TEST_REAL_MKDIR" "$@"
SH
chmod +x "$MKBIN/mkdir"
rm -f "$HOME_DIR/state/.home-summary-refresh.backoff"
started=$(date +%s)
PATH="$MKBIN:$FAKEBIN:$PATH" FM_TEST_REAL_MKDIR="$REAL_MKDIR" \
  FM_TEST_STALLED_STATE="$HOME_DIR/state" FM_ROOT_OVERRIDE="$ROOT" \
  FM_HOME="$HOME_DIR" FM_HOME_SUMMARY_TIMEOUT=1 \
  "$WRITER" --best-effort >/dev/null 2>"$TMP_ROOT/stalled-state.err" \
  || fail "state initialization timeout changed the best-effort caller result"
elapsed=$(( $(date +%s) - started ))
[ "$elapsed" -lt 6 ] \
  || fail "best-effort refresh waited $elapsed seconds before bounded state initialization"
pass "best-effort refresh bounds state initialization"

SIGNALBIN="$TMP_ROOT/signalbin"
SIGNAL_MARKER="$TMP_ROOT/worker-signaled"
REAL_ENV=$(command -v env)
mkdir -p "$SIGNALBIN"
cat > "$SIGNALBIN/env" <<'SH'
#!/usr/bin/env bash
if [ ! -e "$FM_TEST_SIGNAL_MARKER" ]; then
  : > "$FM_TEST_SIGNAL_MARKER"
  exit 143
fi
exec "$FM_TEST_REAL_ENV" "$@"
SH
chmod +x "$SIGNALBIN/env"
rm -f "$HOME_DIR/state/.home-summary-refresh.log" \
  "$HOME_DIR/state/.home-summary-refresh.backoff"
PATH="$SIGNALBIN:$FAKEBIN:$PATH" FM_TEST_REAL_ENV="$REAL_ENV" \
  FM_TEST_SIGNAL_MARKER="$SIGNAL_MARKER" FM_TIMEOUT_MECHANISM_OVERRIDE=bash \
  FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$HOME_DIR" "$WRITER" --best-effort \
  || fail "worker termination changed the best-effort caller result"
grep -F 'refresh worker failed with exit 143' \
  "$HOME_DIR/state/.home-summary-refresh.log" >/dev/null \
  || fail "worker termination was not logged at the parent boundary"
pass "best-effort refresh logs worker termination"

rm -f "$SIGNAL_MARKER" "$HOME_DIR/state/.home-summary-refresh.log" \
  "$HOME_DIR/state/.home-summary-refresh.backoff"
mkdir "$HOME_DIR/state/.home-summary-refresh.log"
if ! PATH="$SIGNALBIN:$FAKEBIN:$PATH" FM_TEST_REAL_ENV="$REAL_ENV" \
  FM_TEST_SIGNAL_MARKER="$SIGNAL_MARKER" FM_TIMEOUT_MECHANISM_OVERRIDE=bash \
  FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$HOME_DIR" WRITER="$WRITER" python3 - <<'PY'
import os
import subprocess
import time

read_fd, write_fd = os.pipe()
os.set_blocking(write_fd, False)
try:
    while True:
        os.write(write_fd, b"x" * 4096)
except BlockingIOError:
    pass
os.set_blocking(write_fd, True)
started = time.monotonic()
try:
    result = subprocess.run(
        [os.environ["WRITER"], "--best-effort"],
        stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL,
        stderr=write_fd,
        env=os.environ,
        timeout=7,
    )
finally:
    os.close(write_fd)
    os.close(read_fd)
elapsed = time.monotonic() - started
if result.returncode != 0:
    raise SystemExit(f"blocked failure logger changed caller result: {result.returncode}")
if elapsed >= 6:
    raise SystemExit(f"blocked failure logger exceeded its bound: {elapsed:.2f}s")
PY
then
  fail "best-effort failure reporting was not fully bounded"
fi
pass "best-effort refresh bounds failure reporting fallback"

PATH="$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$HOME_DIR" \
  FM_SNAPSHOT_NOW="$NOW_ONE" FM_SNAPSHOT_NOW_EPOCH="$EPOCH_ONE" \
  "$WRITER" || fail "an unavailable failure record blocked valid publication"
jq -e --arg now "$NOW_ONE" '.generated == $now' \
  "$HOME_DIR/state/home-summary.json" >/dev/null \
  || fail "valid publication did not replace the ledger with an unavailable failure record"
rmdir "$HOME_DIR/state/.home-summary-refresh.log"
pass "valid publication ignores an unavailable failure record"

# --- publication cost, beacon isolation, and failure discoverability ---------
#
# The three regressions below all came from one live incident: in a real home
# whose tasks had accumulated ordinary status history, the producer needed
# minutes, so publication burned its whole deadline on every attempt, never
# published, starved the watcher's liveness beacon while it did, and said
# nothing about any of it because --best-effort is deliberately non-fatal.

# Publication cost must scale with what a home actually accumulates. Status
# history is append-only and unbounded, and the producer folds every task's
# whole stream, so an ordinary long-lived home is the real input - not the
# one-line log a freshly seeded fixture has. This home carries a status log of
# realistic width and depth and must still publish inside a deadline well under
# the default one.
COST_HOME="$TMP_ROOT/cost-home"
mkdir -p "$COST_HOME/state" "$COST_HOME/data" "$COST_HOME/config" \
  "$COST_HOME/projects/task"
printf '# Seeded Firstmate home\n' > "$COST_HOME/AGENTS.md"
printf 'cost\n' > "$COST_HOME/.fm-secondmate-home"
fm_git_init_commit "$COST_HOME/projects/task"
cat > "$COST_HOME/data/backlog.md" <<'EOF'
## In flight
- [ ] cost-task - Publish from an accumulated home (repo: firstmate) (kind: ship) (since 2026-08-28)

## Queued

## Done
EOF
fm_write_meta "$COST_HOME/state/cost-task.meta" \
  "window=fmtest:fm-cost-task" \
  "worktree=$COST_HOME/projects/task" \
  "project=firstmate" \
  "harness=claude" \
  "kind=ship" \
  "mode=no-mistakes" \
  "spawn_gen=fm.cost123456"
cost_busy_gen=$("$ROOT/bin/fm-busy-event.sh" arm "$COST_HOME/state" cost-task)
"$ROOT/bin/fm-busy-event.sh" apply "$COST_HOME/state" cost-task idle \
  --gen "$cost_busy_gen" --source claude-hook --event stop
python3 - "$COST_HOME/state/cost-task.status" <<'PY'
import sys
note = ("the crewmate ran validation and reported checks on the branch "
        "after review ") * 25
with open(sys.argv[1], "w") as handle:
    for i in range(300):
        handle.write(f"working: {note}({i})\n")
    handle.write("needs-decision [key=cost-gate]: which base to rebuild from\n")
PY
PATH="$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$COST_HOME" \
  FM_SNAPSHOT_NOW="$NOW_ONE" FM_SNAPSHOT_NOW_EPOCH="$EPOCH_ONE" \
  FM_HOME_SUMMARY_TIMEOUT=30 "$WRITER" --best-effort \
  || fail "accumulated-home publication changed the best-effort caller result"
[ -f "$COST_HOME/state/home-summary.json" ] \
  || fail "an accumulated home did not publish within a 30-second deadline: $(cat "$COST_HOME/state/.home-summary-refresh.log" 2>/dev/null)"
jq -e --arg home "$COST_HOME" '
  .schema == "fm-secondmate-home-summary.v1"
  and .home == $home
  and any(.decisions_open[]; .key == "cost-gate")
' "$COST_HOME/state/home-summary.json" >/dev/null \
  || fail "the accumulated home published a ledger missing its open decision"
pass "publication completes on a home carrying accumulated status history"

# One unreachable home must not extend publication without limit. A remote
# secondmate's current state is read over ssh, and ssh's own dead-peer detection
# deliberately never kills a slow-but-alive remote command, so nothing under the
# producer bounds that read on its own. Point the transport at a stub that never
# answers and require the producer to return anyway, reporting that home as
# unknown rather than waiting on it.
REMOTE_HOME="$TMP_ROOT/remote-home"
mkdir -p "$REMOTE_HOME/state" "$REMOTE_HOME/data" "$REMOTE_HOME/config" \
  "$REMOTE_HOME/projects" "$TMP_ROOT/sshbin"
printf '# Seeded Firstmate home\n' > "$REMOTE_HOME/AGENTS.md"
printf 'remote\n' > "$REMOTE_HOME/.fm-secondmate-home"
cat > "$REMOTE_HOME/data/backlog.md" <<'EOF'
## In flight
- [ ] rsm - Read remote current state (repo: firstmate) (kind: ship) (since 2026-08-28)

## Queued

## Done
EOF
cat > "$REMOTE_HOME/data/secondmates.md" <<'EOF'
- rsm - remote test domain (host: remote-mac; root: /remote/root; home: /remote/home; scope: remote testing; projects: alpha; added 2026-08-02)
EOF
fm_write_meta "$REMOTE_HOME/state/rsm.meta" \
  "window=remote:rsm" \
  "endpoint_task_id=rsm" \
  "worktree=/remote/home/never-locally-present" \
  "harness=claude" \
  "kind=secondmate" \
  "mode=secondmate" \
  "home=/remote/home" \
  "remote_host=remote-mac" \
  "remote_root=/remote/root" \
  "remote_backend=herdr" \
  "remote_herdr_session=fm-remote" \
  "remote_target=fm-remote:w1:p1"
cat > "$TMP_ROOT/sshbin/stalled-ssh" <<'SH'
#!/usr/bin/env bash
: > "$FM_TEST_SSH_CALLED"
cat > /dev/null
sleep 60
SH
chmod +x "$TMP_ROOT/sshbin/stalled-ssh"
started=$(date +%s)
PATH="$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$REMOTE_HOME" \
  FM_SSH_BIN="$TMP_ROOT/sshbin/stalled-ssh" FM_TEST_SSH_CALLED="$TMP_ROOT/stalled-ssh.called" \
  FM_SNAPSHOT_NOW="$NOW_TWO" FM_SNAPSHOT_NOW_EPOCH="$EPOCH_TWO" \
  FM_SNAPSHOT_CREW_STATE_TIMEOUT=2 \
  "$SNAPSHOT" --secondmate-home-summary > "$TMP_ROOT/stalled-summary.json" \
  || fail "an unreachable remote home failed the whole producer"
elapsed=$(( $(date +%s) - started ))
[ "$elapsed" -lt 40 ] \
  || fail "the producer waited $elapsed seconds despite skipping remote endpoint state"
[ ! -e "$TMP_ROOT/stalled-ssh.called" ] \
  || fail "the producer issued a remote per-task state probe"
jq -e '
  .schema == "fm-secondmate-home-summary.v1"
  and .valid == false
  and .state == "unknown"
  and .invalidity.kind == "child_current_unavailable"
  and (.invalidity.ids == ["rsm"])
  and any(.endpoints[]; .id == "rsm" and .state == "unknown")
' "$TMP_ROOT/stalled-summary.json" >/dev/null \
  || fail "an unreachable remote task was not reported as unknown"
pass "producer skips remote per-task state probes"

# The watcher's beacon is what the rest of supervision reads as proof it is
# alive. Publication is side-band, so no matter how long it takes, the beacon
# must keep advancing. Hold the publication lock for the whole observation
# window, then require the beacon to keep ticking anyway.
BEAT_HOME="$TMP_ROOT/beat-home"
mkdir -p "$BEAT_HOME/state" "$BEAT_HOME/data" "$BEAT_HOME/config" \
  "$BEAT_HOME/projects"
printf '# Seeded Firstmate home\n' > "$BEAT_HOME/AGENTS.md"
printf 'beat\n' > "$BEAT_HOME/.fm-secondmate-home"
cat > "$BEAT_HOME/data/backlog.md" <<'EOF'
## In flight

## Queued

## Done
EOF
BEAT_LOCK_MARKER="$TMP_ROOT/beat-lock-held"
FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$BEAT_HOME" bash -c '
  . "$1/bin/fm-wake-lib.sh"
  fm_lock_acquire_wait "$2/state/.home-summary-refresh.lock"
  : > "$3"
  sleep 120
' _ "$ROOT" "$BEAT_HOME" "$BEAT_LOCK_MARKER" &
LOCK_HOLDER_PID=$!
i=0
while [ ! -e "$BEAT_LOCK_MARKER" ] && [ "$i" -lt 100 ]; do
  kill -0 "$LOCK_HOLDER_PID" 2>/dev/null || break
  sleep 0.05
  i=$((i + 1))
done
[ -e "$BEAT_LOCK_MARKER" ] || fail "could not stall publication for beacon coverage"
PATH="$FAKEBIN:$PATH" \
  FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$BEAT_HOME" \
  FM_SNAPSHOT_NOW="$NOW_THREE" FM_SNAPSHOT_NOW_EPOCH="$EPOCH_THREE" \
  FM_POLL=1 FM_HOME_SUMMARY_INTERVAL=1 FM_HOME_SUMMARY_TIMEOUT=90 \
  FM_SIGNAL_GRACE=0 FM_CHECK_INTERVAL=9999999 FM_HEARTBEAT=9999999 \
  "$WATCH" > "$TMP_ROOT/beat-watch.out" 2> "$TMP_ROOT/beat-watch.err" &
WATCH_PID=$!
i=0
while [ ! -e "$BEAT_HOME/state/.last-watcher-beat" ] && [ "$i" -lt 200 ]; do
  kill -0 "$WATCH_PID" 2>/dev/null || break
  sleep 0.05
  i=$((i + 1))
done
[ -e "$BEAT_HOME/state/.last-watcher-beat" ] \
  || fail "the stalled-publication watcher never beat: $(cat "$TMP_ROOT/beat-watch.err" 2>/dev/null)"
beat_mtime() { python3 -c 'import os,sys; print(os.stat(sys.argv[1]).st_mtime)' "$1"; }
seen=0
last=$(beat_mtime "$BEAT_HOME/state/.last-watcher-beat")
i=0
while [ "$seen" -lt 3 ] && [ "$i" -lt 200 ]; do
  kill -0 "$WATCH_PID" 2>/dev/null \
    || fail "the stalled-publication watcher exited: $(cat "$TMP_ROOT/beat-watch.err" 2>/dev/null)"
  sleep 0.1
  now=$(beat_mtime "$BEAT_HOME/state/.last-watcher-beat")
  if [ "$now" != "$last" ]; then
    seen=$((seen + 1))
    last=$now
  fi
  i=$((i + 1))
done
[ "$seen" -ge 3 ] \
  || fail "the beacon advanced only $seen time(s) in 20 seconds while publication was stalled"
kill "$WATCH_PID" >/dev/null 2>&1 || true
wait "$WATCH_PID" >/dev/null 2>&1 || true
WATCH_PID=
kill "$LOCK_HOLDER_PID" >/dev/null 2>&1 || true
wait "$LOCK_HOLDER_PID" >/dev/null 2>&1 || true
LOCK_HOLDER_PID=
pass "a stalled publication does not delay the watcher liveness beacon"

RESTART_HOME="$TMP_ROOT/restart-home"
mkdir -p "$RESTART_HOME/state" "$RESTART_HOME/data" "$RESTART_HOME/config" \
  "$RESTART_HOME/projects/task"
printf '# Seeded Firstmate home\n' > "$RESTART_HOME/AGENTS.md"
printf 'restart\n' > "$RESTART_HOME/.fm-secondmate-home"
fm_git_init_commit "$RESTART_HOME/projects/task"
cat > "$RESTART_HOME/data/backlog.md" <<'EOF'
## In flight
- [ ] restart-task - Preserve publication single flight (repo: firstmate) (kind: ship) (since 2026-08-28)

## Queued

## Done
EOF
fm_write_meta "$RESTART_HOME/state/restart-task.meta" \
  "window=fmtest:fm-restart-task" \
  "worktree=$RESTART_HOME/projects/task" \
  "project=firstmate" \
  "harness=claude" \
  "kind=ship" \
  "mode=no-mistakes" \
  "spawn_gen=fm.restart123456"
RESTART_LOCK_MARKER="$TMP_ROOT/restart-lock-held"
FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$RESTART_HOME" bash -c '
  . "$1/bin/fm-wake-lib.sh"
  fm_lock_acquire_wait "$2/state/.home-summary-refresh.lock"
  : > "$3"
  sleep 30
' _ "$ROOT" "$RESTART_HOME" "$RESTART_LOCK_MARKER" &
LOCK_HOLDER_PID=$!
i=0
while [ ! -e "$RESTART_LOCK_MARKER" ] && [ "$i" -lt 100 ]; do
  kill -0 "$LOCK_HOLDER_PID" 2>/dev/null || break
  sleep 0.05
  i=$((i + 1))
done
[ -e "$RESTART_LOCK_MARKER" ] || fail "could not hold the publication lock for restart coverage"
PATH="$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$RESTART_HOME" \
  FM_POLL=1 FM_HOME_SUMMARY_INTERVAL=999999 FM_HOME_SUMMARY_TIMEOUT=2 \
  FM_SIGNAL_GRACE=0 FM_CHECK_INTERVAL=9999999 FM_HEARTBEAT=9999999 \
  "$WATCH" > "$TMP_ROOT/restart-watch-one.out" 2> "$TMP_ROOT/restart-watch-one.err" &
WATCH_PID=$!
i=0
while [ ! -e "$RESTART_HOME/state/.last-watcher-beat" ] && [ "$i" -lt 100 ]; do
  kill -0 "$WATCH_PID" 2>/dev/null || break
  sleep 0.05
  i=$((i + 1))
done
[ -e "$RESTART_HOME/state/.last-watcher-beat" ] \
  || fail "the first restart watcher did not begin polling"
printf 'needs-decision [key=restart-gate]: restart the watcher\n' \
  > "$RESTART_HOME/state/restart-task.status"
i=0
while kill -0 "$WATCH_PID" 2>/dev/null && [ "$i" -lt 100 ]; do
  sleep 0.05
  i=$((i + 1))
done
kill -0 "$WATCH_PID" 2>/dev/null \
  && fail "the first restart watcher did not surface its actionable signal"
wait "$WATCH_PID" >/dev/null 2>&1 || true
WATCH_PID=
rm -f "$RESTART_HOME/state/.last-watcher-beat"
PATH="$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$RESTART_HOME" \
  FM_POLL=1 FM_HOME_SUMMARY_INTERVAL=999999 FM_HOME_SUMMARY_TIMEOUT=2 \
  FM_SIGNAL_GRACE=0 FM_CHECK_INTERVAL=9999999 FM_HEARTBEAT=9999999 \
  "$WATCH" > "$TMP_ROOT/restart-watch-two.out" 2> "$TMP_ROOT/restart-watch-two.err" &
WATCH_PID=$!
i=0
while [ ! -e "$RESTART_HOME/state/.last-watcher-beat" ] && [ "$i" -lt 100 ]; do
  kill -0 "$WATCH_PID" 2>/dev/null || break
  sleep 0.05
  i=$((i + 1))
done
[ -e "$RESTART_HOME/state/.last-watcher-beat" ] \
  || fail "the replacement restart watcher did not begin polling"
sleep 4
[ ! -s "$RESTART_HOME/state/.home-summary-refresh.log" ] \
  || fail "watcher restart queued refreshes behind a live publication lock: $(cat "$RESTART_HOME/state/.home-summary-refresh.log")"
if ! kill -0 "$WATCH_PID" 2>/dev/null; then
  wait "$WATCH_PID" >/dev/null 2>&1 || true
  rm -f "$RESTART_HOME/state/.last-watcher-beat"
  PATH="$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$RESTART_HOME" \
    FM_POLL=1 FM_HOME_SUMMARY_INTERVAL=999999 FM_HOME_SUMMARY_TIMEOUT=2 \
    FM_SIGNAL_GRACE=0 FM_CHECK_INTERVAL=9999999 FM_HEARTBEAT=9999999 \
    "$WATCH" > "$TMP_ROOT/restart-watch-three.out" 2> "$TMP_ROOT/restart-watch-three.err" &
  WATCH_PID=$!
  i=0
  while [ ! -e "$RESTART_HOME/state/.last-watcher-beat" ] && [ "$i" -lt 100 ]; do
    kill -0 "$WATCH_PID" 2>/dev/null || break
    sleep 0.05
    i=$((i + 1))
  done
  [ -e "$RESTART_HOME/state/.last-watcher-beat" ] \
    || fail "the recovery replacement watcher did not begin polling"
fi
kill -KILL "$LOCK_HOLDER_PID" >/dev/null 2>&1 || true
wait "$LOCK_HOLDER_PID" >/dev/null 2>&1 || true
LOCK_HOLDER_PID=
PATH="$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$RESTART_HOME" \
  FM_HOME_SUMMARY_IF_IDLE=1 "$WRITER" --best-effort \
  || fail "stale-lock recovery changed the best-effort caller result"
i=0
while [ ! -e "$RESTART_HOME/state/home-summary.json" ] && [ "$i" -lt 200 ]; do
  sleep 0.05
  i=$((i + 1))
done
[ -e "$RESTART_HOME/state/home-summary.json" ] \
  || fail "a dead publication lock wedged publication"
kill "$WATCH_PID" >/dev/null 2>&1 || true
wait "$WATCH_PID" >/dev/null 2>&1 || true
WATCH_PID=
pass "publication remains single-flight across watcher restart"

# A publication that keeps failing is deliberately non-fatal to its caller, so
# the only way an operator learns about it is a session start saying so. Seed
# the home-local failure record a real failing home would have, and require the
# check a session start already runs to name it - then go quiet once the ledger
# is published again.
REPORT_HOME="$TMP_ROOT/report-home"
mkdir -p "$REPORT_HOME/state" "$REPORT_HOME/data" "$REPORT_HOME/config" \
  "$REPORT_HOME/projects"
printf '# Seeded Firstmate home\n' > "$REPORT_HOME/AGENTS.md"
printf 'report\n' > "$REPORT_HOME/.fm-secondmate-home"
cat > "$REPORT_HOME/data/backlog.md" <<'EOF'
## In flight

## Queued

## Done
EOF
cat > "$REPORT_HOME/state/.home-summary-refresh.log" <<'EOF'
[2026-08-28T09:58:00Z] refresh exceeded its 60-second deadline
[2026-08-28T09:59:00Z] refresh exceeded its 60-second deadline
EOF
run_bootstrap_detect() {
  local threshold=${2:-2}
  PATH="$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$1" \
    FM_HOME_SUMMARY_FAILURE_REPORT="$threshold" \
    FM_BOOTSTRAP_DETECT_ONLY=1 FM_BOOTSTRAP_NETWORK=skip \
    "$ROOT/bin/fm-bootstrap.sh" 2>/dev/null
}

COMPAT_HOME="$TMP_ROOT/compat-home"
mkdir -p "$COMPAT_HOME/state" "$COMPAT_HOME/data" "$COMPAT_HOME/config" \
  "$COMPAT_HOME/projects"
printf '# Seeded Firstmate home\n' > "$COMPAT_HOME/AGENTS.md"
printf 'compat\n' > "$COMPAT_HOME/.fm-secondmate-home"
cat > "$COMPAT_HOME/data/backlog.md" <<'EOF'
## In flight

## Queued

## Done
EOF
PATH="$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$COMPAT_HOME" \
  FM_SNAPSHOT_NOW="$NOW_ONE" FM_SNAPSHOT_NOW_EPOCH="$EPOCH_ONE" \
  "$WRITER" || fail "could not seed the compatibility ledger"
cat > "$COMPAT_HOME/state/.home-summary-refresh.log" <<'EOF'
[2026-08-28T09:58:00Z] historical failure before publication
[2026-08-28T09:59:00Z] historical failure before publication
[2026-08-28T10:01:00Z] first failure after publication
EOF
compat_out=$(run_bootstrap_detect "$COMPAT_HOME")
case "$compat_out" in
  *HOME_SUMMARY:*)
    fail "historical failures satisfied the current publication threshold: $compat_out"
    ;;
esac
printf '[2026-08-28T10:02:00Z] second failure after publication\n' \
  >> "$COMPAT_HOME/state/.home-summary-refresh.log"
compat_out=$(run_bootstrap_detect "$COMPAT_HOME")
printf '%s\n' "$compat_out" | grep -F '2 failed attempt(s)' >/dev/null \
  || fail "current publication failures did not satisfy the report threshold: $compat_out"
PATH="$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$COMPAT_HOME" \
  FM_SNAPSHOT_NOW="$NOW_THREE" FM_SNAPSHOT_NOW_EPOCH="$EPOCH_THREE" \
  "$WRITER" || fail "could not republish the compatibility ledger"
compat_out=$(run_bootstrap_detect "$COMPAT_HOME")
case "$compat_out" in
  *HOME_SUMMARY:*)
    fail "republishing did not scope retained failure history: $compat_out"
    ;;
esac
pass "bootstrap scopes retained failures to the current publication"

# A timed-out attempt can finish recording after a newer ledger is published.
# Its record must retain the attempt's ordering rather than look like a failure
# of the newer publication and keep the session-start diagnostic active.
ORDER_HOME="$TMP_ROOT/order-home"
ORDER_DATE_BIN="$TMP_ROOT/order-date-bin"
mkdir -p "$ORDER_HOME/state" "$ORDER_HOME/data" "$ORDER_HOME/config" \
  "$ORDER_HOME/projects" "$ORDER_DATE_BIN"
printf '# Seeded Firstmate home\n' > "$ORDER_HOME/AGENTS.md"
printf 'order\n' > "$ORDER_HOME/.fm-secondmate-home"
cat > "$ORDER_HOME/data/backlog.md" <<'EOF'
## In flight

## Queued

## Done
EOF
REAL_DATE=$(command -v date)
cat > "$ORDER_DATE_BIN/date" <<'SH'
#!/usr/bin/env bash
if [ "$#" -eq 2 ] && [ "$1" = -u ] && [ "$2" = +%Y-%m-%dT%H:%M:%SZ ]; then
  python3 - "$FM_TEST_ORDER_START" "$FM_TEST_ORDER_EARLY" "$FM_TEST_ORDER_LATE" <<'PY'
import sys
import time

started = float(sys.argv[1])
print(sys.argv[2] if time.time() - started < 1 else sys.argv[3])
PY
  exit 0
fi
exec "$FM_TEST_REAL_DATE" "$@"
SH
chmod +x "$ORDER_DATE_BIN/date"
ORDER_LOCK_MARKER="$TMP_ROOT/order-lock-held"
FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$ORDER_HOME" bash -c '
  . "$1/bin/fm-wake-lib.sh"
  fm_lock_acquire_wait "$2/state/.home-summary-refresh.lock"
  : > "$3"
  sleep 30
' _ "$ROOT" "$ORDER_HOME" "$ORDER_LOCK_MARKER" &
LOCK_HOLDER_PID=$!
i=0
while [ ! -e "$ORDER_LOCK_MARKER" ] && [ "$i" -lt 100 ]; do
  kill -0 "$LOCK_HOLDER_PID" 2>/dev/null || break
  sleep 0.05
  i=$((i + 1))
done
[ -e "$ORDER_LOCK_MARKER" ] || fail "could not hold the publication lock for ordering coverage"
order_started=$(python3 -c 'import time; print(time.time())')
PATH="$ORDER_DATE_BIN:$FAKEBIN:$PATH" FM_TEST_REAL_DATE="$REAL_DATE" \
  FM_TEST_ORDER_START="$order_started" FM_TEST_ORDER_EARLY="$NOW_ONE" \
  FM_TEST_ORDER_LATE="$NOW_THREE" FM_ROOT_OVERRIDE="$ROOT" \
  FM_HOME="$ORDER_HOME" FM_HOME_SUMMARY_TIMEOUT=2 \
  "$WRITER" --best-effort \
  || fail "ordered timeout changed the best-effort caller result"
kill "$LOCK_HOLDER_PID" >/dev/null 2>&1 || true
wait "$LOCK_HOLDER_PID" >/dev/null 2>&1 || true
LOCK_HOLDER_PID=
PATH="$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$ORDER_HOME" \
  FM_SNAPSHOT_NOW="$NOW_TWO" FM_SNAPSHOT_NOW_EPOCH="$EPOCH_TWO" \
  "$WRITER" || fail "could not publish after the ordered timeout"
order_out=$(run_bootstrap_detect "$ORDER_HOME" 1)
case "$order_out" in
  *HOME_SUMMARY:*)
    fail "a pre-publication attempt was reported after the newer ledger: $order_out"
    ;;
esac
pass "failure records preserve refresh attempt ordering"

report_out=$(run_bootstrap_detect "$REPORT_HOME")
printf '%s\n' "$report_out" \
  | grep -F 'HOME_SUMMARY: this home has never published state/home-summary.json' \
    >/dev/null \
  || fail "a home that never published its ledger was reported as silent: $report_out"
printf '%s\n' "$report_out" \
  | grep -F '2 failed attempt(s)' >/dev/null \
  || fail "the publication report omitted the recorded failure count: $report_out"
printf '%s\n' "$report_out" \
  | grep -F 'refresh exceeded its 60-second deadline' >/dev/null \
  || fail "the publication report omitted the recorded reason: $report_out"

PATH="$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$REPORT_HOME" \
  FM_SNAPSHOT_NOW="$NOW_THREE" FM_SNAPSHOT_NOW_EPOCH="$EPOCH_THREE" \
  "$WRITER" || fail "could not publish the ledger that clears the report"
report_out=$(run_bootstrap_detect "$REPORT_HOME")
case "$report_out" in
  *HOME_SUMMARY:*)
    fail "a published ledger still reported stale publication failures: $report_out"
    ;;
esac
pass "repeated publication failure is reported at session start until it clears"

fi

# A failed refresh must wait longer before the next side-band attempt instead
# of costing a full producer run on every watcher poll. The delay doubles
# after each failure and is capped; a success resets it.
BACKOFF_HOME="$TMP_ROOT/backoff-home"
mkdir -p "$BACKOFF_HOME/state" "$BACKOFF_HOME/data" "$BACKOFF_HOME/config" \
  "$BACKOFF_HOME/projects"
printf '# Seeded Firstmate home\n' > "$BACKOFF_HOME/AGENTS.md"
printf 'backoff\n' > "$BACKOFF_HOME/.fm-secondmate-home"
cat > "$BACKOFF_HOME/data/backlog.md" <<'EOF'
## In flight

## Queued

## Done
EOF
FAILBIN="$TMP_ROOT/backoff-failbin"
mkdir -p "$FAILBIN"
cat > "$FAILBIN/jq" <<'SH'
#!/usr/bin/env bash
exit 7
SH
chmod +x "$FAILBIN/jq"
backoff_failures() {
  grep -c 'summary producer failed' "$BACKOFF_HOME/state/.home-summary-refresh.log" 2>/dev/null || true
}
backoff_attempt() {  # <now-epoch>
  PATH="$FAILBIN:$FAKEBIN:$PATH" \
    FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$BACKOFF_HOME" \
    FM_TEST_SEAM=1 FM_NOW="$1" \
    "$WRITER" --best-effort \
    || fail "backed-off refresh changed the best-effort caller result"
}
backoff_epoch=1000
backoff_count=0
for backoff_delay in 30 60 120 240 480 960 1800 1800; do
  backoff_attempt "$backoff_epoch"
  backoff_count=$((backoff_count + 1))
  [ "$(backoff_failures)" -eq "$backoff_count" ] || fail "an eligible refresh did not retry"
  backoff_epoch=$((backoff_epoch + backoff_delay))
  backoff_attempt "$((backoff_epoch - 1))"
  [ "$(backoff_failures)" -eq "$backoff_count" ] || fail "a refresh retried before its fixed backoff elapsed"
done
PATH="$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$BACKOFF_HOME" \
  FM_TEST_SEAM=1 FM_NOW=1000 \
  "$WRITER" || fail "a direct refresh did not run and clear the backoff"
[ ! -e "$BACKOFF_HOME/state/.home-summary-refresh.backoff" ] || fail "publication did not clear backoff"
backoff_attempt 1001
[ "$(backoff_failures)" -eq 9 ] || fail "a successful refresh did not reset the backoff"
pass "failed refresh backs off from 30 to 1800 seconds and resets on publication"

. "$ROOT/bin/fm-timeout-lib.sh"
QUEUEDBIN="$TMP_ROOT/queued-bin"
mkdir -p "$QUEUEDBIN"
cat > "$QUEUEDBIN/jq" <<'SH'
#!/usr/bin/env bash
printf 'attempt\n' >> "$FM_TEST_ATTEMPTS"
if [ ! -e "$FM_TEST_READY" ]; then
  : > "$FM_TEST_READY"
  read -r _ < "$FM_TEST_RELEASE"
fi
exit 7
SH
chmod +x "$QUEUEDBIN/jq"
rm -f "$BACKOFF_HOME/state/.home-summary-refresh.backoff"
RELEASE="$TMP_ROOT/queued-release"
READY="$TMP_ROOT/queued-ready"
ATTEMPTS="$TMP_ROOT/queued-attempts"
QUEUED_STAGE="$BACKOFF_HOME/state/.home-summary-stage.queued"
mkfifo "$RELEASE"
PATH="$QUEUEDBIN:$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$BACKOFF_HOME" \
  FM_TEST_ATTEMPTS="$ATTEMPTS" FM_TEST_READY="$READY" FM_TEST_RELEASE="$RELEASE" \
  FM_TEST_SEAM=1 FM_NOW=1000 "$WRITER" --best-effort &
SLOW_WRITER_PID=$!
i=0
while [ ! -e "$READY" ] && [ "$i" -lt 600 ]; do sleep 0.05; i=$((i + 1)); done
[ -e "$READY" ] || fail "the first producer did not start"
printf 'failures=2\nnext=900\n' > "$BACKOFF_HOME/state/.home-summary-refresh.backoff"
PATH="$QUEUEDBIN:$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$BACKOFF_HOME" \
  FM_TEST_SEAM=1 FM_NOW=1000 FM_HOME_SUMMARY_IF_IDLE=1 "$WRITER" --best-effort \
  || fail "an if-idle refresh did not skip a busy publication lock"
[ "$(cat "$BACKOFF_HOME/state/.home-summary-refresh.backoff")" = "$(printf 'failures=2\nnext=900')" ] \
  || fail "an if-idle skip changed the existing backoff record"
rm -f "$BACKOFF_HOME/state/.home-summary-refresh.backoff"
PATH="$QUEUEDBIN:$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$BACKOFF_HOME" \
  FM_TEST_ATTEMPTS="$ATTEMPTS" FM_TEST_READY="$READY" FM_TEST_RELEASE="$RELEASE" \
  FM_HOME_SUMMARY_STAGE_PATH="$QUEUED_STAGE" \
  FM_TEST_SEAM=1 FM_NOW=1000 "$WRITER" --best-effort &
SLOW_NM_PID=$!
i=0
until grep -q '^lock-wait' "$QUEUED_STAGE" 2>/dev/null; do
  [ "$i" -lt 600 ] || fail "the second refresh never queued for the publication lock"
  sleep 0.05
  i=$((i + 1))
done
printf 'release\n' > "$RELEASE"
wait "$SLOW_WRITER_PID" || fail "the first best-effort refresh failed"
SLOW_WRITER_PID=
wait "$SLOW_NM_PID" || fail "the queued best-effort refresh failed"
SLOW_NM_PID=
[ "$(wc -l < "$ATTEMPTS" | tr -d ' ')" -eq 1 ] || fail "a queued refresh bypassed the preceding failure's backoff"
PATH="$QUEUEDBIN:$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$BACKOFF_HOME" \
  FM_TEST_ATTEMPTS="$ATTEMPTS" FM_TEST_READY="$READY" FM_TEST_RELEASE="$RELEASE" \
  FM_TEST_SEAM=1 FM_NOW=1030 "$WRITER" --best-effort \
  || fail "an eligible refresh failed after contention"
[ "$(wc -l < "$ATTEMPTS" | tr -d ' ')" -eq 2 ] || fail "the queued skip changed the retry time"
pass "a queued refresh checks backoff after taking the lock"

TIMEOUTBIN="$TMP_ROOT/timeout-backoff-bin"
TIMEOUT_FAILBIN="$TMP_ROOT/timeout-backoff-failbin"
mkdir -p "$TIMEOUTBIN" "$TIMEOUT_FAILBIN"
cat > "$TIMEOUTBIN/jq" <<'SH'
#!/usr/bin/env bash
: > "$FM_TEST_TIMEOUT_READY"
sleep 60
exit 7
SH
cat > "$TIMEOUTBIN/tail" <<'SH'
#!/usr/bin/env bash
for arg in "$@"; do
  case "$arg" in
    */.home-summary-stage.timeout-race)
      # Worker failure reporting reads this path too. Pause only the parent's
      # diagnostics; stopping it twice would strand the test after its resume.
      if [ -z "${FM_HOME_SUMMARY_STAGE_FILE:-}" ]; then
        kill -STOP "$(cat "$FM_TEST_TIMEOUT_PARENT_FILE")"
        : > "$FM_TEST_TIMEOUT_PARENT_STOPPED"
      fi
      ;;
  esac
done
exec "$FM_TEST_REAL_TAIL" "$@"
SH
cat > "$TIMEOUT_FAILBIN/jq" <<'SH'
#!/usr/bin/env bash
: > "$FM_TEST_QUEUED_PRODUCER"
exit 7
SH
chmod +x "$TIMEOUTBIN/jq" "$TIMEOUTBIN/tail" "$TIMEOUT_FAILBIN/jq"
rm -f "$BACKOFF_HOME/state/.home-summary-refresh.backoff"
TIMEOUT_PARENT_FILE="$TMP_ROOT/timeout-parent.pid"
TIMEOUT_PARENT_STOPPED="$TMP_ROOT/timeout-parent-stopped"
TIMEOUT_READY="$TMP_ROOT/timeout-ready"
QUEUED_PRODUCER="$TMP_ROOT/timeout-queued-producer"
TIMEOUT_QUEUED_STAGE="$BACKOFF_HOME/state/.home-summary-stage.timeout-queued"
PATH="$TIMEOUTBIN:$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$BACKOFF_HOME" \
  FM_TEST_TIMEOUT_READY="$TIMEOUT_READY" FM_TEST_TIMEOUT_PARENT_FILE="$TIMEOUT_PARENT_FILE" \
  FM_TEST_TIMEOUT_PARENT_STOPPED="$TIMEOUT_PARENT_STOPPED" FM_TEST_REAL_TAIL="$REAL_TAIL" \
  FM_HOME_SUMMARY_STAGE_PATH="$BACKOFF_HOME/state/.home-summary-stage.timeout-race" \
  FM_HOME_SUMMARY_TIMEOUT=10 FM_TEST_SEAM=1 FM_NOW=1000 "$WRITER" --best-effort &
SLOW_WRITER_PID=$!
printf '%s\n' "$SLOW_WRITER_PID" > "$TIMEOUT_PARENT_FILE"
i=0
while [ ! -e "$TIMEOUT_READY" ] && [ "$i" -lt 600 ]; do sleep 0.05; i=$((i + 1)); done
[ -e "$TIMEOUT_READY" ] || fail "the timeout producer did not start"
PATH="$TIMEOUT_FAILBIN:$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$BACKOFF_HOME" \
  FM_TEST_QUEUED_PRODUCER="$QUEUED_PRODUCER" FM_HOME_SUMMARY_STAGE_PATH="$TIMEOUT_QUEUED_STAGE" \
  FM_HOME_SUMMARY_TIMEOUT=60 FM_TEST_SEAM=1 FM_NOW=1000 "$WRITER" --best-effort &
SLOW_NM_PID=$!
i=0
until grep -q '^lock-wait' "$TIMEOUT_QUEUED_STAGE" 2>/dev/null; do
  [ "$i" -lt 600 ] || fail "the timeout sibling did not queue for the lock"
  sleep 0.05
  i=$((i + 1))
done
i=0
while [ ! -e "$TIMEOUT_PARENT_STOPPED" ] && [ "$i" -lt 600 ]; do sleep 0.05; i=$((i + 1)); done
[ -e "$TIMEOUT_PARENT_STOPPED" ] || fail "the timed-out caller did not reach stage diagnostics"
wait "$SLOW_NM_PID" || fail "the timeout sibling changed its best-effort result"
SLOW_NM_PID=
[ ! -e "$QUEUED_PRODUCER" ] || fail "a queued producer started before timeout backoff was recorded"
[ "$(cat "$BACKOFF_HOME/state/.home-summary-refresh.backoff")" = "$(printf 'failures=1\nnext=1030')" ] \
  || fail "the timeout was not recorded exactly once before the lock was released"
PATH="$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$BACKOFF_HOME" "$WRITER" \
  || fail "direct publication failed while the older caller was finishing diagnostics"
[ ! -e "$BACKOFF_HOME/state/.home-summary-refresh.backoff" ] || fail "direct publication did not reset timeout backoff"
kill -CONT "$SLOW_WRITER_PID"
wait "$SLOW_WRITER_PID" || fail "the timed-out caller changed its best-effort result"
SLOW_WRITER_PID=
[ ! -e "$BACKOFF_HOME/state/.home-summary-refresh.backoff" ] || fail "an older timeout restored backoff after publication"
jq -e '.schema == "fm-secondmate-home-summary.v1"' "$BACKOFF_HOME/state/home-summary.json" >/dev/null \
  || fail "finishing an older timeout changed the newly published ledger"
pass "timeout backoff precedes admission and cannot undo a later publication"

STALLBIN="$TMP_ROOT/backoff-stall-bin"
mkdir -p "$STALLBIN"
REAL_MV=$(command -v mv)
cat > "$STALLBIN/mv" <<'SH'
#!/usr/bin/env bash
for arg in "$@"; do
  case "$arg" in
    */.home-summary-refresh.backoff)
      : > "$FM_TEST_BACKOFF_STALLED"
      sleep 60
      ;;
  esac
done
exec "$FM_TEST_REAL_MV" "$@"
SH
cat > "$STALLBIN/jq" <<'SH'
#!/usr/bin/env bash
: > "$FM_TEST_BACKOFF_PRODUCER_STARTED"
sleep 60
exit 7
SH
chmod +x "$STALLBIN/mv" "$STALLBIN/jq"
rm -f "$BACKOFF_HOME/state/.home-summary-refresh.backoff"
PATH="$STALLBIN:$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$BACKOFF_HOME" \
  FM_TEST_REAL_MV="$REAL_MV" FM_TEST_BACKOFF_STALLED="$TMP_ROOT/backoff-write-stalled" \
  FM_TEST_BACKOFF_PRODUCER_STARTED="$TMP_ROOT/backoff-producer-started" \
  FM_HOME_SUMMARY_TIMEOUT=10 fm_run_timed 30 "$WRITER" --best-effort \
  || fail "stalled backoff publication escaped its bound or changed best-effort status"
[ -e "$TMP_ROOT/backoff-producer-started" ] || fail "the stalled-write fixture never started its producer"
[ -e "$TMP_ROOT/backoff-write-stalled" ] || fail "the lock owner did not attempt to record its timeout"
pass "a stalled timeout backoff write remains bounded while holding the lock"

cat > "$TMP_ROOT/stall-backoff-read.sh" <<'SH'
read() {
  case "${HOME_SUMMARY_MODE:-}" in
    parent|worker)
      : > "$FM_TEST_BACKOFF_STALLED"
      sleep 60
      ;;
  esac
  builtin read "$@"
}
SH
printf 'failures=1\nnext=0\n' > "$BACKOFF_HOME/state/.home-summary-refresh.backoff"
BASH_ENV="$TMP_ROOT/stall-backoff-read.sh" \
  FM_TEST_BACKOFF_STALLED="$TMP_ROOT/backoff-read-stalled" \
  PATH="$FAKEBIN:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$BACKOFF_HOME" \
  FM_HOME_SUMMARY_TIMEOUT=1 fm_run_timed 20 "$WRITER" --best-effort \
  || fail "a stalled backoff read escaped its bound or changed best-effort status"
[ -e "$TMP_ROOT/backoff-read-stalled" ] || fail "the stalled backoff read was not reached"
pass "backoff eligibility and failure reads cannot hold a lifecycle caller"
