#!/usr/bin/env bash
# The watcher's heartbeat reads the ak learn scheduled tick's health.json and
# raises one check wake per problem: the tick's own failure alert, a tick that
# stopped, or a missing or unusable record where ak learn is set up. It stays
# silent without ak learn, while healthy, and in a secondmate home.
# Fixtures follow the schema agent-kit's src/learn/memory/health.ts writes.
set -u

# shellcheck source=tests/watch-triage-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/watch-triage-helpers.sh"

TMP_ROOT=$(fm_test_tmproot fm-watch-ak-learn)
# 2026-12-17T15:34:54Z, one minute before NOW.
TICK=2026-12-17T15:34:54Z
NOW=1797521754

new_case() {  # <name>: sets DIR, STATE_DIR, LEARN, OUT
  DIR=$(make_case "$1")
  STATE_DIR=$DIR/state LEARN=$DIR/learn OUT=$DIR/watch.out
  mkdir -p "$LEARN"
}

health() {  # <last_tick_at> <last_status> <failures> <failing_since|null> <alert>
  local since=null reason=null
  [ "$4" = null ] || { since="\"$4\""; reason='"no-source"'; }
  cat > "$LEARN/health.json" <<JSON
{
 "last_tick_at": "$1",
 "last_status": "$2",
 "last_reason": $reason,
 "last_projects": 2,
 "consecutive_failures": $3,
 "failing_since": $since,
 "last_ok_at": "2026-12-17T14:00:00Z",
 "alert": $5,
 "daily": {
  "2026-12-17": {
   "ok": 8
  }
 }
}
JSON
}

# One watcher poll, after the supervisor has handled every earlier wake.
poll_once() {  # [now]
  rm -f "$STATE_DIR/.wake-queue" "$STATE_DIR/.watcher-down"
  PATH="$DIR/fakebin:$PATH" FM_HOME="$DIR" FM_STATE_OVERRIDE="$STATE_DIR" FM_AK_LEARN_DIR="$LEARN" \
    FM_WATCH_NOW="${1:-$NOW}" FM_WATCH_ONCE=1 FM_POLL=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=600 \
    "$WATCH" > "$OUT" 2> "$DIR/watch.err" || fail "watcher failed: $(cat "$DIR/watch.err")"
}

# The same poll with a heartbeat due.
heartbeat() {  # [now]
  touch "$STATE_DIR/.last-heartbeat"
  set_mtime "$((${1:-$NOW} - 901))" "$STATE_DIR/.last-heartbeat"
  rm -f "$STATE_DIR/.heartbeat-streak"
  poll_once "${1:-$NOW}"
}

expect_alarm() {  # <text> <label>
  grep -F "check: ak learn" "$OUT" | grep -F -- "$1" >/dev/null || fail "$2: no alarm naming '$1': $(cat "$OUT")"
  awk -F '\t' '$3 == "check" && $4 == "ak-learn-health" { n++ } END { exit !n }' "$STATE_DIR/.wake-queue" \
    || fail "$2: the alarm was not queued durably"
}

expect_silent() {  # <label>
  [ ! -s "$OUT" ] || fail "$1: unexpected wake: $(cat "$OUT")"
  [ ! -s "$STATE_DIR/.wake-queue" ] || fail "$1: queued a wake"
}

test_alert_is_reported_once_per_episode() {
  new_case alert
  health "$TICK" failed 2 2026-12-17T15:19:54Z true
  heartbeat
  expect_alarm "2 consecutive failed ticks since 2026-12-17T15:19:54Z (last reason: no-source); last ok: 2026-12-17T14:00:00Z" "first alert"
  health "$TICK" failed 3 2026-12-17T15:19:54Z true
  heartbeat
  expect_silent "same episode with one more failure"
  # A repeat from a tick that has also stopped is still the same episode.
  heartbeat $((NOW + 90000))
  expect_silent "same episode after ticks stopped"
  # A different run of failures is a new episode even if no heartbeat saw the recovery.
  health "$TICK" failed 2 2026-12-17T15:30:00Z true
  heartbeat
  expect_alarm "since 2026-12-17T15:30:00Z" "second episode"
  health "$TICK" ok 0 null false
  heartbeat
  expect_silent "recovery"
  pass "an ak learn alert wakes once per failing run and clears on recovery"
}

test_healthy_and_below_threshold_are_silent() {
  new_case healthy
  health "$TICK" ok 0 null false
  heartbeat; expect_silent "healthy tick"
  health "$TICK" failed 1 2026-12-17T15:34:54Z false
  heartbeat; expect_silent "one failure below ak learn's own threshold"
  pass "a healthy tick or a failure below the alert threshold is silent"
}

test_stale_tick_is_reported_once() {
  new_case stale
  health "$TICK" ok 0 null false
  heartbeat $((NOW - 60 + 3599)); expect_silent "just inside the limit"
  heartbeat $((NOW - 60 + 3600)); expect_alarm "stopped ticking: last tick $TICK" "at the limit"
  heartbeat $((NOW + 9000)); expect_silent "same stopped episode"
  # Two hours before a leap day's end, to exercise the timestamp conversion.
  health 2028-02-29T22:00:00Z ok 0 null false
  heartbeat 1835477999; expect_silent "leap day inside the limit"
  heartbeat 1835478000; expect_alarm "last tick 2028-02-29T22:00:00Z" "leap day at the limit"
  pass "a stopped tick wakes once at the limit"
}

test_missing_and_unreadable_records() {
  new_case missing
  heartbeat; expect_silent "ak learn absent"
  rm -rf "$LEARN"
  heartbeat; expect_silent "no runtime directory"
  mkdir -p "$LEARN"; printf '{}\n' > "$LEARN/projects.json"
  set_mtime "$((NOW - 60))" "$LEARN/projects.json"
  heartbeat; expect_silent "set up a minute ago"
  set_mtime "$((NOW - 7200))" "$LEARN/projects.json"
  heartbeat; expect_alarm "health record is missing" "missing record"
  heartbeat; expect_silent "still missing"
  health "$TICK" ok 0 null false
  heartbeat; expect_silent "record back"
  rm -f "$LEARN/health.json"
  heartbeat; expect_alarm "health record is missing" "missing again after a recovery"
  printf '{ "last_tick' > "$LEARN/health.json"
  set_mtime "$NOW" "$LEARN/health.json"
  heartbeat; expect_silent "write in progress"
  set_mtime "$((NOW - 7200))" "$LEARN/health.json"
  heartbeat; expect_alarm "health record is unreadable" "unreadable record"
  pass "a missing or unreadable record wakes only where ak learn is set up"
}

test_secondmate_home_is_silent() {
  new_case secondmate
  touch "$DIR/.fm-secondmate-parent"
  health "$TICK" failed 2 2026-12-17T15:19:54Z true
  heartbeat; expect_silent "secondmate home"
  pass "a secondmate home leaves the alarm to its primary"
}

test_alarm_does_not_swallow_the_heartbeat() {
  new_case due
  printf 'done: PR https://example.test/pr/1 checks green\n' > "$STATE_DIR/ship.status"
  printf '%s' "$(seen_sig "$STATE_DIR/ship.status")" > "$STATE_DIR/.seen-ship_status"
  health "$TICK" failed 2 2026-12-17T15:19:54Z true
  heartbeat; expect_alarm "consecutive failed ticks" "alarm first"
  poll_once
  grep -Fx heartbeat "$OUT" >/dev/null || fail "the alarm swallowed the due fleet scan: $(cat "$OUT")"
  pass "the heartbeat's fleet scan still runs after an alarm"
}

test_alert_is_reported_once_per_episode
test_healthy_and_below_threshold_are_silent
test_stale_tick_is_reported_once
test_missing_and_unreadable_records
test_secondmate_home_is_silent
test_alarm_does_not_swallow_the_heartbeat
echo "# all fm-watch-ak-learn tests passed"
