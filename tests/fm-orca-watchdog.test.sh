#!/usr/bin/env bash
# Behavior tests for bin/fm-orca-watchdog.sh and bin/fm-leash-fallback-needed.sh.
# A fake orca CLI, a fake clock, a recording app-control stand-in and a
# recording notifier stand in for the real world, so no test restarts Orca,
# posts an alert or loads a LaunchAgent.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

WD="$ROOT/bin/fm-orca-watchdog.sh"
FB="$ROOT/bin/fm-leash-fallback-needed.sh"
T0=1796140000

setup() {
  W=$(fm_test_tmproot fm-orca-wd) || fail "tmproot"
  mkdir -p "$W/bin" "$W/state"
  printf 'AUTOMATIONS=auto-a auto-b\nORCA_BIN=%s\n' "$W/bin/orca" > "$W/state/config"
  # Fake orca: the mode file picks the answer for every automation.
  cat > "$W/bin/orca" <<'SH'
#!/usr/bin/env bash
mode=$(cat "$FAKE_DIR/orca-mode")
printf '%s\n' "$*" >> "$FAKE_DIR/orca-calls"
case "$mode" in
  hang) exec sleep 20 ;;
  error) exit 1 ;;
  json) id=; while [ "$#" -gt 0 ]; do [ "$1" = --id ] && id=$2; shift; done
        f="$FAKE_DIR/runs-$id.json"; [ -f "$f" ] || f="$FAKE_DIR/runs.json"; cat "$f" ;;
esac
SH
  # Fake app control: records verbs; "alive" follows the alive file.
  cat > "$W/bin/appctl" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE_DIR/appctl-calls"
case "$1" in
  pid) [ -f "$FAKE_DIR/main-running" ] && printf '4242 Tue_Dec__1_09:30:34_2026\n'; exit 0 ;;
  quit) [ -f "$FAKE_DIR/quit-works" ] && rm -f "$FAKE_DIR/main-running"; exit 0 ;;
  term) [ -f "$FAKE_DIR/term-works" ] && rm -f "$FAKE_DIR/main-running"; exit 0 ;;
  kill) rm -f "$FAKE_DIR/main-running"; exit 0 ;;
  alive) [ -f "$FAKE_DIR/main-running" ] ;;
  open) printf 'opened\n' >> "$FAKE_DIR/opened"; exit 0 ;;
esac
SH
  cat > "$W/bin/notify" <<'SH'
#!/usr/bin/env bash
printf '%s | %s\n' "$1" "$2" >> "$FAKE_DIR/alerts"
SH
  chmod +x "$W/bin/orca" "$W/bin/appctl" "$W/bin/notify"
  : > "$W/alerts"
  : > "$W/appctl-calls"
  touch "$W/main-running"
  export FAKE_DIR="$W" FM_ORCA_WD_STATE_DIR="$W/state" FM_ORCA_WD_LOG="$W/wd.log" \
    FM_ORCA_WD_SNAPSHOT_DIR="$W/snapshots" \
    FM_ORCA_WD_APPCTL="$W/bin/appctl" FM_ORCA_WD_NOTIFY="$W/bin/notify" FM_ORCA_WD_TIMEOUT=1 \
    FM_ORCA_WD_QUIT_GRACE=0 FM_ORCA_WD_TERM_GRACE=0
  unset FM_ORCA_WD_KILL_SWITCH
}

# runs_json <file> <status> <capturedAt-epoch-or-empty> [<status> <epoch>]...
runs_json() {
  local file=$1 sep="" status at
  shift
  {
    printf '{"ok":true,"result":{"runs":['
    while [ "$#" -gt 0 ]; do
      status=$1 at=$2
      shift 2
      if [ -n "$at" ]; then
        printf '%s{"status":"%s","scheduledFor":%s000,"launchedAt":%s000,"outputSnapshot":{"capturedAt":%s000},"error":null}' "$sep" "$status" "$at" "$at" "$at"
      else
        printf '%s{"status":"%s","scheduledFor":%s000,"launchedAt":null,"outputSnapshot":null,"error":"Orca stopped before this run could launch."}' "$sep" "$status" "$T0"
      fi
      sep=,
    done
    printf ']}}\n'
  } > "$file"
}

tick_at() {  # <epoch> [--dry-run]
  local at=$1
  shift
  FM_ORCA_WD_NOW=$at bash "$WD" tick "$@" || fail "tick exited non-zero at $at"
}

count_lines() {  # <file> <fixed-string>
  grep -cF -- "$2" "$1" 2>/dev/null || true
}

test_healthy_round_is_quiet() {
  setup
  printf json > "$W/orca-mode"
  runs_json "$W/runs.json" completed $((T0 - 600)) dispatch_failed ""
  tick_at "$T0"
  assert_grep "decision=healthy cli=ok last-round=600s-ago" "$W/wd.log" "healthy decision not logged"
  [ ! -s "$W/alerts" ] || fail "healthy tick alerted: $(cat "$W/alerts")"
  assert_no_grep quit "$W/appctl-calls" "healthy tick touched the app"
  pass "a round finished 10 minutes ago is healthy and silent"
}

test_newest_round_across_automations_counts() {
  setup
  printf json > "$W/orca-mode"
  runs_json "$W/runs-auto-a.json" completed $((T0 - 4000))
  runs_json "$W/runs-auto-b.json" completed $((T0 - 300)) skipped_precheck ""
  tick_at "$T0"
  assert_grep "decision=healthy cli=ok last-round=300s-ago" "$W/wd.log" "the fallback automation's round was not counted"
  pass "a round from either automation counts as healthy"
}

test_stale_round_alerts_once_then_recovers() {
  setup
  printf json > "$W/orca-mode"
  runs_json "$W/runs.json" completed $((T0 - 3000)) dispatch_failed ""
  tick_at "$T0"
  assert_grep "decision=unhealthy cli=ok last-round=3000s-ago action=alert" "$W/wd.log" "stale round not judged unhealthy"
  assert_grep "last: 50 min ago" "$W/alerts" "stale alert did not say how long ago the round finished"
  assert_no_grep "$((T0 - 3000))" "$W/alerts" "stale alert appended the raw epoch"
  [ "$(count_lines "$W/alerts" "Orca supervision is down")" = 1 ] || fail "expected one alert, got: $(cat "$W/alerts")"
  tick_at $((T0 + 300))
  [ "$(count_lines "$W/alerts" "Orca supervision is down")" = 1 ] || fail "alert repeated within the hour"
  assert_grep "alert-suppressed" "$W/wd.log" "suppression not logged"
  tick_at $((T0 + 3700))
  [ "$(count_lines "$W/alerts" "Orca supervision is down")" = 2 ] || fail "alert did not repeat after an hour"
  runs_json "$W/runs.json" completed $((T0 + 3800))
  tick_at $((T0 + 3900))
  [ "$(count_lines "$W/alerts" "Orca supervision recovered")" = 1 ] || fail "no recovery notice"
  assert_no_grep quit "$W/appctl-calls" "a stale round with a live CLI must not restart Orca"
  pass "a stale round alerts once per hour and sends one recovery notice"
}

test_single_timeout_alerts_without_restart() {
  setup
  printf hang > "$W/orca-mode"
  tick_at "$T0"
  assert_grep "decision=cli-timeout streak=1 bound=1s action=alert" "$W/wd.log" "first timeout not logged"
  [ "$(count_lines "$W/alerts" "did not answer")" = 1 ] || fail "first timeout did not alert"
  assert_no_grep open "$W/appctl-calls" "a single timeout restarted Orca"
  pass "one CLI timeout alerts but does not restart"
}

test_two_timeouts_restart_gracefully() {
  setup
  printf hang > "$W/orca-mode"
  touch "$W/quit-works"
  tick_at "$T0"
  tick_at $((T0 + 300))
  assert_grep "decision=hung streak=2 action=restart" "$W/wd.log" "second timeout did not decide restart"
  assert_grep "restart-begin reason=cli-timeout-x2 main=4242 Tue_Dec__1_09:30:34_2026" "$W/wd.log" "restart-begin not logged"
  assert_grep "restart-done reopened=yes" "$W/wd.log" "reopen not logged"
  assert_grep quit "$W/appctl-calls" "graceful quit not attempted"
  assert_no_grep term "$W/appctl-calls" "TERM sent after a graceful quit succeeded"
  assert_grep opened "$W/opened" "Orca not reopened"
  assert_grep "last_restart=$((T0 + 300))" "$W/state/state" "restart time not recorded"
  pass "two timeouts five minutes apart quit and reopen Orca"
}

test_restart_escalates_to_term_then_kill() {
  setup
  printf hang > "$W/orca-mode"
  tick_at "$T0"
  tick_at $((T0 + 300))
  assert_grep "restart-quit-timeout grace=0s action=term" "$W/wd.log" "no TERM after the quit grace"
  assert_grep "restart-term-timeout grace=0s action=kill" "$W/wd.log" "no KILL after the TERM grace"
  assert_grep "kill 4242 Tue_Dec__1_09:30:34_2026" "$W/appctl-calls" "KILL not sent to the recorded identity"
  assert_grep opened "$W/opened" "Orca not reopened after KILL"
  pass "a stuck quit escalates to TERM, then KILL, then reopen"
}

test_close_timeouts_do_not_count_as_two() {
  setup
  printf hang > "$W/orca-mode"
  tick_at "$T0"
  tick_at $((T0 + 60))
  assert_no_grep "action=restart" "$W/wd.log" "two timeouts one minute apart restarted Orca"
  assert_grep "timeout_streak=1" "$W/state/state" "streak advanced on a close repeat"
  pass "timeouts closer than the hang gap do not count as two in a row"
}

test_success_between_timeouts_resets_streak() {
  setup
  printf hang > "$W/orca-mode"
  tick_at "$T0"
  printf json > "$W/orca-mode"
  runs_json "$W/runs.json" completed $((T0 - 3000))
  tick_at $((T0 + 300))
  printf hang > "$W/orca-mode"
  tick_at $((T0 + 600))
  assert_no_grep "action=restart" "$W/wd.log" "a timeout after an answer restarted Orca"
  pass "an answer between timeouts resets the hang streak"
}

test_restart_rate_limited_to_two_hours() {
  setup
  printf hang > "$W/orca-mode"
  touch "$W/quit-works"
  tick_at "$T0"
  tick_at $((T0 + 300))
  touch "$W/main-running"
  tick_at $((T0 + 600))
  tick_at $((T0 + 900))
  assert_grep "decision=hung streak=2 action=alert restart-blocked=restarted-600s-ago" "$W/wd.log" "second restart within 2h not blocked"
  [ "$(count_lines "$W/opened" opened)" = 1 ] || fail "Orca reopened twice within two hours"
  tick_at $((T0 + 7500))
  [ "$(count_lines "$W/opened" opened)" = 2 ] || fail "restart not allowed again after two hours"
  pass "at most one restart per two hours"
}

test_recent_round_blocks_restart() {
  setup
  printf json > "$W/orca-mode"
  runs_json "$W/runs.json" completed $((T0 - 100))
  tick_at "$T0"
  printf hang > "$W/orca-mode"
  tick_at $((T0 + 300))
  tick_at $((T0 + 600))
  assert_grep "restart-blocked=round-finished-700s-ago" "$W/wd.log" "recent round did not block the restart"
  assert_no_grep open "$W/appctl-calls" "Orca restarted although a round finished recently"
  pass "no restart when a round finished in the last 45 minutes"
}

test_kill_switch_blocks_restart() {
  setup
  printf hang > "$W/orca-mode"
  touch "$W/state/no-restart"
  tick_at "$T0"
  tick_at $((T0 + 300))
  assert_grep "restart-blocked=kill-switch" "$W/wd.log" "kill switch ignored"
  assert_no_grep open "$W/appctl-calls" "Orca restarted with the kill switch present"
  pass "the kill switch file disables restarts"
}

test_dry_run_acts_on_nothing() {
  setup
  printf hang > "$W/orca-mode"
  tick_at "$T0" --dry-run
  tick_at $((T0 + 300)) --dry-run
  assert_grep "[dry-run] decision=cli-timeout streak=1" "$W/wd.log" "dry-run decision not logged"
  assert_grep "[dry-run] decision=hung streak=2 action=alert restart-blocked=dry-run" "$W/wd.log" "dry-run hung decision not logged"
  [ ! -s "$W/alerts" ] || fail "dry-run sent an alert"
  assert_no_grep quit "$W/appctl-calls" "dry-run quit Orca"
  assert_no_grep open "$W/appctl-calls" "dry-run opened Orca"
  assert_absent "$W/state/state" "dry-run wrote the live state"
  pass "a dry-run tick logs its decisions and acts on nothing"
}

test_dry_run_leaves_live_alert_state() {
  setup
  printf hang > "$W/orca-mode"
  tick_at "$T0"
  cp "$W/state/state" "$W/live-before"
  printf json > "$W/orca-mode"
  runs_json "$W/runs.json" completed "$T0"
  tick_at $((T0 + 300)) --dry-run
  cmp -s "$W/state/state" "$W/live-before" || fail "dry-run changed the live state"
  tick_at $((T0 + 600))
  [ "$(count_lines "$W/alerts" "Orca supervision recovered")" = 1 ] || fail "live recovery notice lost after a dry run"
  pass "a dry run does not change the live agent's alert state"
}

test_cli_error_with_orca_running_only_alerts() {
  setup
  printf hang > "$W/orca-mode"
  tick_at "$T0"
  printf error > "$W/orca-mode"
  FM_ORCA_WD_ALERT_REPEAT=1 tick_at $((T0 + 300))
  assert_grep "decision=cli-error main=running action=alert" "$W/wd.log" "CLI error not logged"
  assert_grep "while Orca is running" "$W/alerts" "the alert did not say Orca is running"
  assert_no_grep open "$W/appctl-calls" "a CLI error with Orca running opened Orca"
  printf hang > "$W/orca-mode"
  tick_at $((T0 + 600))
  assert_no_grep "action=restart" "$W/wd.log" "a CLI error while Orca runs did not reset the hang streak"
  pass "a CLI error while Orca runs alerts without restarting and resets the streak"
}

test_absent_orca_with_failing_cli_only_alerts() {
  setup
  printf hang > "$W/orca-mode"
  tick_at "$T0"
  printf error > "$W/orca-mode"
  rm -f "$W/main-running"
  FM_ORCA_WD_ALERT_REPEAT=1 tick_at $((T0 + 300))
  assert_grep "decision=cli-error main=absent action=alert" "$W/wd.log" "an absent Orca did not alert"
  assert_grep "main process is not running" "$W/alerts" "the alert did not say the main process is absent"
  tick_at $((T0 + 600))
  assert_no_grep open "$W/appctl-calls" "an absent Orca was opened"
  assert_no_grep "action=reopen" "$W/wd.log" "an absent Orca was reopened"
  assert_no_grep "action=restart" "$W/wd.log" "an absent Orca was restarted"
  printf hang > "$W/orca-mode"
  tick_at $((T0 + 900))
  assert_no_grep "action=restart" "$W/wd.log" "a CLI failure while Orca was absent did not reset the hang streak"
  assert_grep "timeout_streak=1" "$W/state/state" "the timeout after an absent CLI failure was not a first timeout"
  pass "an absent Orca with a failing CLI alerts and never opens Orca"
}

test_fresh_round_survives_other_cli_failure() {
  setup
  cat > "$W/bin/orca" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE_DIR/orca-calls"
id=
while [ "$#" -gt 0 ]; do
  [ "$1" = --id ] && id=$2
  shift
done
mode=$(cat "$FAKE_DIR/mode-$id")
case "$mode" in
  hang) exec sleep 20 ;;
  error) exit 1 ;;
  json) cat "$FAKE_DIR/runs-$id.json" ;;
esac
SH
  chmod +x "$W/bin/orca"
  runs_json "$W/runs-auto-a.json" completed $((T0 - 300))
  runs_json "$W/runs-auto-b.json" completed $((T0 - 300))
  printf hang > "$W/mode-auto-a"
  printf json > "$W/mode-auto-b"
  tick_at "$T0"
  tick_at $((T0 + 300))
  assert_grep "decision=healthy cli=ok last-round=300s-ago" "$W/wd.log" "a later fresh round was lost when an earlier call timed out"
  assert_grep "last_round=$((T0 - 300))" "$W/state/state" "the fresh round was not recorded"
  assert_no_grep open "$W/appctl-calls" "Orca restarted even though another automation finished 5 minutes ago"
  : > "$W/wd.log"
  : > "$W/appctl-calls"
  printf json > "$W/mode-auto-a"
  printf hang > "$W/mode-auto-b"
  tick_at "$T0"
  assert_grep "decision=healthy cli=ok last-round=300s-ago" "$W/wd.log" "a fresh round was lost when a later call timed out"
  assert_no_grep open "$W/appctl-calls" "Orca restarted after a later call timed out"
  : > "$W/wd.log"
  printf error > "$W/mode-auto-b"
  tick_at $((T0 + 60))
  assert_grep "decision=healthy" "$W/wd.log" "a fresh round was lost when another call failed"
  assert_no_grep "decision=cli-error" "$W/wd.log" "a fresh round was reported as a CLI error"
  : > "$W/wd.log"
  : > "$W/appctl-calls"
  rm -f "$W/state/state"
  printf error > "$W/mode-auto-a"
  printf json > "$W/mode-auto-b"
  tick_at "$T0"
  assert_grep "decision=healthy" "$W/wd.log" "a later fresh round was lost when an earlier call failed"
  assert_no_grep "decision=cli-error" "$W/wd.log" "an earlier CLI error hid a fresh round"
  : > "$W/wd.log"
  rm -f "$W/state/state"
  runs_json "$W/runs-auto-b.json" completed $((T0 - 3000))
  printf hang > "$W/mode-auto-a"
  printf json > "$W/mode-auto-b"
  tick_at "$T0"
  assert_grep "decision=cli-timeout streak=1" "$W/wd.log" "a stale round plus a timeout was not a timeout"
  assert_grep "last_round=$((T0 - 3000))" "$W/state/state" "the newest round seen was not recorded when another call timed out"
  assert_no_grep "action=restart" "$W/wd.log" "one mixed timeout restarted Orca"
  pass "one fresh round keeps the fleet healthy, and a stale round is still recorded"
}

test_install_and_uninstall() {
  setup
  local agents="$W/agents" fakebin plist snapshot
  local state_dir="$W/custom state & <dir>" log="$W/custom log & <file>"
  local snapshots="$W/custom snapshots & <dir>" kill_switch="$W/custom switch & <file>"
  export FM_ORCA_WD_STATE_DIR="$state_dir" FM_ORCA_WD_LOG="$log" \
    FM_ORCA_WD_SNAPSHOT_DIR="$snapshots" FM_ORCA_WD_KILL_SWITCH="$kill_switch"
  fakebin=$(fm_fakebin "$W")
  cat > "$fakebin/launchctl" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE_DIR/launchctl-calls"
SH
  cp "$W/bin/orca" "$fakebin/orca"
  chmod +x "$fakebin/launchctl" "$fakebin/orca"
  PATH="$fakebin:$PATH" FM_ORCA_WD_AGENTS_DIR="$agents" FM_ORCA_WD_LAUNCHCTL="$fakebin/launchctl" \
    bash "$WD" install --automation auto-a --automation auto-b > "$W/install.out" 2>&1 || fail "install failed: $(cat "$W/install.out")"
  plist="$agents/com.firstmate.orca-watchdog.plist"
  assert_present "$plist" "plist not written"
  if command -v plutil >/dev/null 2>&1; then
    plutil -lint "$plist" >/dev/null || fail "plist does not lint"
    [ "$(plutil -extract StartInterval raw "$plist")" = 300 ] || fail "StartInterval is not 300 seconds"
    [ "$(plutil -extract ProgramArguments.0 raw "$plist")" = /bin/bash ] || fail "agent does not run under bash"
    [ "$(plutil -extract ProgramArguments.1 raw "$plist")" = "$state_dir/bin/fm-orca-watchdog.sh" ] || fail "agent does not run the installed copy"
    [ "$(plutil -extract ProgramArguments.2 raw "$plist")" = tick ] || fail "agent does not run tick"
  fi
  assert_present "$state_dir/bin/fm-timeout-lib.sh" "timeout library not installed"
  assert_present "$state_dir/bin/fm-bash-compat-lib.sh" "compat library not installed"
  assert_grep "AUTOMATIONS=auto-a auto-b" "$state_dir/config" "automations not recorded"
  assert_grep "bootstrap gui/" "$W/launchctl-calls" "agent not bootstrapped"
  printf json > "$W/orca-mode"
  runs_json "$W/runs.json" completed $((T0 - 60))
  snapshot_fakes ok
  (
    unset FM_ORCA_WD_STATE_DIR FM_ORCA_WD_LOG FM_ORCA_WD_SNAPSHOT_DIR FM_ORCA_WD_KILL_SWITCH
    FM_ORCA_WD_NOW=$T0 python3 -I - "$plist" "$state_dir" "$log" "$snapshots" "$kill_switch" <<'PY'
import os
import pathlib
import plistlib
import subprocess
import sys

with open(sys.argv[1], "rb") as stream:
    agent = plistlib.load(stream)
keys = ("FM_ORCA_WD_STATE_DIR", "FM_ORCA_WD_LOG",
        "FM_ORCA_WD_SNAPSHOT_DIR", "FM_ORCA_WD_KILL_SWITCH")
for key, expected in zip(keys, sys.argv[2:]):
    assert key not in os.environ, f"{key} leaked from the caller"
    assert agent["EnvironmentVariables"].get(key) == expected, f"{key} not preserved"
env = dict(os.environ, **agent["EnvironmentVariables"])
fixture = pathlib.Path(env["FAKE_DIR"])
env["PATH"] = str(fixture / "snapbin") + ":" + env["PATH"]
subprocess.run(agent["ProgramArguments"], env=env, check=True)
pathlib.Path(sys.argv[5]).touch()
(fixture / "orca-mode").write_text("hang")
for offset in (3000, 3300):
    env["FM_ORCA_WD_NOW"] = str(int(os.environ["FM_ORCA_WD_NOW"]) + offset)
    subprocess.run(agent["ProgramArguments"], env=env, check=True)
PY
  ) || fail "installed agent failed with only the plist's path environment"
  assert_grep "decision=healthy" "$log" "installed copy did not decide"
  assert_grep "restart-blocked=kill-switch" "$log" "installed copy ignored the configured kill switch"
  assert_no_grep open "$W/appctl-calls" "installed copy restarted despite the configured kill switch"
  for snapshot in "$snapshots"/snapshot-*; do break; done
  assert_present "$snapshot" "installed copy did not use the configured snapshot directory"
  assert_snapshot_file "$snapshot"
  FM_ORCA_WD_AGENTS_DIR="$agents" FM_ORCA_WD_LAUNCHCTL="$fakebin/launchctl" bash "$WD" uninstall > /dev/null || fail "uninstall failed"
  assert_absent "$plist" "plist left after uninstall"
  assert_absent "$state_dir/bin/fm-orca-watchdog.sh" "script left after uninstall"
  assert_present "$log" "uninstall removed the log"
  assert_grep "bootout gui/" "$W/launchctl-calls" "agent not booted out"
  pass "install writes a 5-minute agent running an installed copy; uninstall removes it"
}

test_install_refuses_without_automation() {
  setup
  local rc=0
  bash "$WD" install > /dev/null 2>&1 || rc=$?
  expect_code 2 "$rc" "install without --automation"
  pass "install refuses without an automation id"
}

# Stand-ins for the host commands a snapshot runs. "fault" makes uptime hang
# and vm_stat fail; the other commands still answer.
snapshot_fakes() {  # <ok|fault>
  local kind=$1
  mkdir -p "$W/snapbin"
  if [ "$kind" = fault ]; then
    cat > "$W/snapbin/uptime" <<'SH'
#!/bin/sh
sleep 30
SH
    cat > "$W/snapbin/vm_stat" <<'SH'
#!/bin/sh
exit 1
SH
  else
    cat > "$W/snapbin/uptime" <<'SH'
#!/bin/sh
printf '%s\n' 'uptime-sentinel load'
SH
    cat > "$W/snapbin/vm_stat" <<'SH'
#!/bin/sh
printf '%s\n' 'vm-sentinel'
SH
  fi
  cat > "$W/snapbin/memory_pressure" <<'SH'
#!/bin/sh
printf '%s\n' 'pressure-sentinel'
SH
  cat > "$W/snapbin/df" <<'SH'
#!/bin/sh
printf '%s\n' 'disk-sentinel free'
SH
  cat > "$W/snapbin/ps" <<'SH'
#!/bin/sh
case "$*" in
  *-axro*)
    printf '%s\n' 'cpu-sentinel'
    i=0
    while [ "$i" -lt 30 ]; do
      printf 'proc %s\n' "$i"
      i=$((i + 1))
    done
    ;;
  *-axmo*) printf '%s\n' 'mem-sentinel' ;;
  *args=*)
    printf '%s\n' \
      claude \
      '/usr/local/bin/claude --print' \
      agy \
      droid \
      codex \
      no-mistakes \
      '/bin/bash /usr/local/libexec/fm-watch.sh --managed-hold' \
      '/opt/homebrew/bin/node server.js' \
      bun \
      nodejs \
      claude-mem \
      '/Applications/Orca.app/Contents/MacOS/Orca --daemon --token orca-daemon-token-sentinel'
    ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$W/snapbin/uptime" "$W/snapbin/vm_stat" "$W/snapbin/memory_pressure" \
    "$W/snapbin/df" "$W/snapbin/ps"
}

snap_count() {
  local n=0 f
  [ -d "$W/snapshots" ] || { printf '0\n'; return 0; }
  for f in "$W/snapshots"/snapshot-*; do
    [ -e "$f" ] || continue
    n=$((n + 1))
  done
  printf '%s\n' "$n"
}

assert_snapshot_file() {  # <file>
  local f=$1 h
  for h in \
    "== uptime ==" \
    "== vm_stat ==" \
    "== memory_pressure ==" \
    "== ps-cpu ==" \
    "== ps-mem ==" \
    "== process-counts ==" \
    "== disk =="
  do
    assert_grep "$h" "$f" "snapshot missing section $h"
  done
  assert_grep "uptime-sentinel" "$f" "uptime output missing"
  assert_grep "vm-sentinel" "$f" "vm_stat output missing"
  assert_grep "pressure-sentinel" "$f" "memory_pressure output missing"
  assert_grep "cpu-sentinel" "$f" "CPU list missing"
  assert_grep "mem-sentinel" "$f" "memory list missing"
  assert_grep "disk-sentinel" "$f" "disk output missing"
  assert_grep "proc 24" "$f" "25th CPU process missing"
  assert_no_grep "proc 25" "$f" "CPU list kept more than 25 processes"
  assert_grep "claude 2" "$f" "claude was not counted exactly"
  assert_grep "agy 1" "$f" "agy was not counted exactly"
  assert_grep "droid 1" "$f" "droid was not counted exactly"
  assert_grep "codex 1" "$f" "codex was not counted exactly"
  assert_grep "no-mistakes 1" "$f" "no-mistakes was not counted exactly"
  assert_grep "fm-watch 1" "$f" "fm-watch was not counted exactly"
  assert_grep "node 1" "$f" "node was not counted exactly"
  assert_grep "bun 1" "$f" "bun was not counted exactly"
  assert_no_grep "fm-watch.sh" "$f" "the snapshot wrote a script path instead of a count"
  assert_no_grep "--managed-hold" "$f" "the snapshot wrote process arguments"
  assert_no_grep "--token" "$f" "the snapshot wrote a process argument vector"
  assert_no_grep "orca-daemon-token-sentinel" "$f" "the snapshot wrote a token path"
}

test_snapshot_only_when_an_alert_is_sent() {
  local snap
  setup
  snapshot_fakes ok
  printf json > "$W/orca-mode"
  runs_json "$W/runs.json" completed $((T0 - 600))
  PATH="$W/snapbin:$PATH" tick_at "$T0"
  [ "$(snap_count)" = 0 ] || fail "a healthy tick wrote a snapshot"
  assert_no_grep "snapshot=" "$W/wd.log" "a healthy tick logged a snapshot path"
  assert_no_grep "snapshot-skipped" "$W/wd.log" "a healthy tick logged snapshot-skipped"
  runs_json "$W/runs.json" completed $((T0 - 3000))
  PATH="$W/snapbin:$PATH" tick_at $((T0 + 60)) --dry-run
  [ "$(snap_count)" = 0 ] || fail "a dry-run wrote a snapshot"
  assert_grep "snapshot-skipped" "$W/wd.log" "dry-run did not log snapshot-skipped"
  [ ! -s "$W/alerts" ] || fail "dry-run sent an alert"
  PATH="$W/snapbin:$PATH" tick_at $((T0 + 120))
  [ "$(snap_count)" = 1 ] || fail "an unhealthy tick did not write one snapshot"
  snap=$(snap_list_one)
  assert_snapshot_file "$snap"
  assert_grep "decision=unhealthy cli=ok last-round=3120s-ago action=alert snapshot=$snap" "$W/wd.log" \
    "the decision did not record the snapshot path"
  PATH="$W/snapbin:$PATH" tick_at $((T0 + 180))
  [ "$(snap_count)" = 1 ] || fail "a suppressed repeat alert wrote another snapshot"
  assert_grep "alert-suppressed" "$W/wd.log" "the repeat alert was not suppressed"
  [ "$(count_lines "$W/wd.log" "snapshot=")" = 1 ] || fail "a suppressed tick logged another snapshot"
  runs_json "$W/runs.json" completed $((T0 + 200))
  PATH="$W/snapbin:$PATH" tick_at $((T0 + 240))
  [ "$(snap_count)" = 1 ] || fail "a recovery tick wrote a snapshot"
  [ "$(count_lines "$W/alerts" "Orca supervision recovered")" = 1 ] || fail "recovery notice missing"
  pass "a snapshot is written only when an alert is sent, and dry-run skips it"
}

test_snapshot_counts_fm_watch_script() {
  local snap
  setup
  snapshot_fakes ok
  cat > "$W/snapbin/ps" <<'SH'
#!/bin/sh
case "$*" in
  *-axro*) printf '%s\n' 'cpu-sentinel' ;;
  *-axmo*) printf '%s\n' 'mem-sentinel' ;;
  *args=*)
    printf '%s\n' \
      '/usr/local/bin/claude' \
      'agy' \
      '/opt/homebrew/bin/node /tmp/server.js' \
      '/opt/homebrew/bin/node /tmp/fm-watch.sh' \
      '/bin/bash /usr/local/bin/fm-watch.sh --managed-hold' \
      '/bin/sh /usr/libexec/fm-watch.sh' \
      '/bin/zsh -f /opt/libexec/fm-watch' \
      '/bin/bash -x /usr/local/bin/fm-watch.sh' \
      '/opt/homebrew/bin/fm-watch.sh' \
      '/bin/bash /usr/local/bin/fm-watch-arm.sh' \
      '/bin/sh /usr/local/bin/fm-watchdog.sh run' \
      '/bin/bash /usr/bin/true' \
      '/Applications/Orca.app/Contents/MacOS/Orca --daemon --token orca-daemon-token-sentinel'
    ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$W/snapbin/ps"
  printf error > "$W/orca-mode"
  PATH="$W/snapbin:$PATH" tick_at "$T0"
  snap=$(snap_list_one)
  assert_grep "claude 1" "$snap" "claude was not counted from its command path"
  assert_grep "agy 1" "$snap" "agy was not counted"
  assert_grep "droid 0" "$snap" "an absent tool was counted"
  assert_grep "codex 0" "$snap" "an absent tool was counted"
  assert_grep "no-mistakes 0" "$snap" "an absent tool was counted"
  assert_grep "fm-watch 5" "$snap" "bash, sh, or zsh running fm-watch was not counted"
  assert_grep "node 2" "$snap" "node was not counted from its command path"
  assert_grep "bun 0" "$snap" "an absent tool was counted"
  assert_no_grep "fm-watch.sh" "$snap" "the snapshot wrote a script path"
  assert_no_grep "fm-watch-arm" "$snap" "fm-watch-arm was recorded as fm-watch"
  assert_no_grep "fm-watchdog" "$snap" "fm-watchdog was recorded as fm-watch"
  assert_no_grep "--managed-hold" "$snap" "the snapshot wrote process arguments"
  assert_no_grep "--token" "$snap" "the snapshot wrote a process argument vector"
  assert_no_grep "orca-daemon-token-sentinel" "$snap" "the snapshot wrote a token path"
  pass "fm-watch.sh under bash, sh, or zsh counts, and arguments stay out of the snapshot"
}

snap_list_one() {
  local f found=
  for f in "$W/snapshots"/snapshot-*; do
    [ -e "$f" ] || continue
    [ -z "$found" ] || fail "expected one snapshot, also found $f"
    found=$f
  done
  [ -n "$found" ] || fail "no snapshot file"
  printf '%s\n' "$found"
}

test_snapshot_continues_after_a_failed_command() {
  local snap
  setup
  snapshot_fakes fault
  printf error > "$W/orca-mode"
  PATH="$W/snapbin:$PATH" tick_at "$T0"
  snap=$(snap_list_one)
  assert_grep "== uptime ==" "$snap" "uptime section missing after a timeout"
  assert_grep "FAILED timed-out" "$snap" "a timed-out command left no marker"
  assert_grep "== vm_stat ==" "$snap" "vm_stat section missing after a failure"
  assert_grep "FAILED exit=1" "$snap" "a failed command left no marker"
  assert_grep "pressure-sentinel" "$snap" "snapshot stopped after a failed command"
  assert_grep "cpu-sentinel" "$snap" "CPU list missing after a failed command"
  assert_grep "proc 24" "$snap" "CPU list was not kept after a failed command"
  assert_no_grep "proc 25" "$snap" "CPU list grew past 25 after a failed command"
  assert_grep "mem-sentinel" "$snap" "memory list missing after a failed command"
  assert_grep "claude 2" "$snap" "process counts missing after a failed command"
  assert_grep "node 1" "$snap" "node count missing after a failed command"
  assert_grep "disk-sentinel" "$snap" "disk section missing after a failed command"
  [ "$(count_lines "$snap" "FAILED timed-out")" = 1 ] || fail "timeout marker repeated"
  [ "$(count_lines "$snap" "FAILED exit=1")" = 1 ] || fail "failure marker repeated"
  pass "a timed-out or failed snapshot command leaves a marker and the rest continues"
}

test_snapshot_retention_keeps_last_20() {
  local i
  setup
  snapshot_fakes ok
  printf error > "$W/orca-mode"
  i=0
  while [ "$i" -lt 25 ]; do
    PATH="$W/snapbin:$PATH" FM_ORCA_WD_ALERT_REPEAT=1 tick_at $((T0 + i))
    i=$((i + 1))
  done
  [ "$(snap_count)" = 20 ] || fail "expected 20 snapshots, found $(snap_count)"
  [ -f "$W/snapshots/snapshot-$(printf '%010d' $((T0 + 24)))" ] || fail "newest snapshot was deleted"
  [ -f "$W/snapshots/snapshot-$(printf '%010d' $((T0 + 5)))" ] || fail "the 20th-newest snapshot was deleted"
  [ ! -e "$W/snapshots/snapshot-$(printf '%010d' "$T0")" ] || fail "the oldest snapshot was kept"
  [ ! -e "$W/snapshots/snapshot-$(printf '%010d' $((T0 + 4)))" ] || fail "a snapshot older than the last 20 was kept"
  [ "$(count_lines "$W/alerts" "Orca supervision is down")" = 25 ] || fail "not every retention tick sent an alert"
  pass "twenty snapshots remain after twenty-five alerts"
}

test_restart_snapshots_when_the_alert_is_suppressed() {
  local path
  setup
  snapshot_fakes ok
  printf hang > "$W/orca-mode"
  touch "$W/quit-works"
  PATH="$W/snapbin:$PATH" tick_at "$T0"
  PATH="$W/snapbin:$PATH" tick_at $((T0 + 300))
  [ "$(snap_count)" = 2 ] || fail "the restart tick did not write its own snapshot"
  path=$(sed -n 's/.*action=restart snapshot=//p' "$W/wd.log")
  [ -n "$path" ] && [ -f "$path" ] || fail "restart decision did not record a snapshot path"
  assert_snapshot_file "$path"
  assert_grep "alert-suppressed" "$W/wd.log" "the restart tick did not suppress the repeat alert"
  assert_grep "restart-done reopened=yes" "$W/wd.log" "restart did not finish"
  [ "$(count_lines "$W/alerts" "did not answer")" = 1 ] || fail "the first timeout did not alert once"
  pass "a restart writes a snapshot even when its alert is suppressed"
}

# --- fallback precheck ---

fb_setup() {
  setup
  cat > "$W/bin/quota" <<'SH'
#!/usr/bin/env bash
exit "$(cat "$FAKE_DIR/quota-code")"
SH
  chmod +x "$W/bin/quota"
  printf json > "$W/orca-mode"
  export FM_LEASH_ORCA_BIN="$W/bin/orca"
}

fb_run() {
  bash "$FB" --automation auto-a --quota-check "$W/bin/quota" --timeout 1 > "$W/fb.out" 2>&1
}

test_fallback_runs_when_quota_out() {
  fb_setup
  printf 1 > "$W/quota-code"
  runs_json "$W/runs.json" completed "$T0"
  fb_run || fail "quota out did not ask for the fallback: $(cat "$W/fb.out")"
  [ ! -f "$W/orca-calls" ] || fail "quota-out path still queried run history"
  pass "fallback runs when the primary is out of quota"
}

test_fallback_runs_after_two_launch_failures() {
  fb_setup
  local code
  for code in 0 2; do
    printf '%s' "$code" > "$W/quota-code"
    runs_json "$W/runs.json" running "$T0" dispatch_failed "" dispatch_failed "" completed $((T0 - 3600))
    fb_run || fail "two launch failures (quota exit $code) did not ask for the fallback: $(cat "$W/fb.out")"
    assert_grep "last 2 primary runs failed to launch" "$W/fb.out" "reason not printed"
  done
  pass "fallback runs after the primary's last two settled runs failed to launch"
}

test_fallback_skips_when_primary_launches() {
  fb_setup
  printf 0 > "$W/quota-code"
  runs_json "$W/runs.json" dispatch_failed "" completed $((T0 - 1200)) dispatch_failed ""
  if fb_run; then fail "one failure plus a completed run asked for the fallback"; fi
  runs_json "$W/runs.json" skipped_precheck "" dispatch_failed ""
  if fb_run; then fail "a precheck skip counted as a launch failure"; fi
  runs_json "$W/runs.json" dispatch_failed ""
  if fb_run; then fail "a single settled run asked for the fallback"; fi
  pass "fallback stays off unless the last two settled runs failed to launch"
}

test_fallback_skips_when_history_unreadable() {
  fb_setup
  printf 0 > "$W/quota-code"
  printf hang > "$W/orca-mode"
  if fb_run; then fail "a hung CLI asked for the fallback"; fi
  printf error > "$W/orca-mode"
  if fb_run; then fail "a failing CLI asked for the fallback"; fi
  pass "fallback stays off when run history cannot be read"
}

test_fallback_continues_when_quota_check_hangs() {
  local rc=0
  fb_setup
  cat > "$W/bin/quota" <<'SH'
#!/usr/bin/env bash
exec sleep 30
SH
  chmod +x "$W/bin/quota"
  # shellcheck source=bin/fm-timeout-lib.sh
  . "$ROOT/bin/fm-timeout-lib.sh"
  runs_json "$W/runs.json" completed "$T0"
  fm_run_timed 8 bash "$FB" --automation auto-a --quota-check "$W/bin/quota" --timeout 1 > "$W/fb.out" 2>&1 || rc=$?
  if fm_timed_out "$rc"; then fail "the quota check ran past its 1s bound"; fi
  [ "$rc" -eq 1 ] || fail "a hung quota check counted as out of quota (rc=$rc): $(cat "$W/fb.out")"
  runs_json "$W/runs.json" dispatch_failed "" dispatch_failed ""
  rc=0
  fm_run_timed 8 bash "$FB" --automation auto-a --quota-check "$W/bin/quota" --timeout 1 > "$W/fb.out" 2>&1 || rc=$?
  if fm_timed_out "$rc"; then fail "the quota check ran past its 1s bound before history"; fi
  [ "$rc" -eq 0 ] || fail "a hung quota check never reached the history check (rc=$rc): $(cat "$W/fb.out")"
  assert_grep "last 2 primary runs failed to launch" "$W/fb.out" "history result not printed after a hung quota check"
  pass "a hung quota check is not out of quota and the history check still runs"
}

test_fallback_refuses_failures_option() {
  local rc=0
  fb_setup
  printf 0 > "$W/quota-code"
  bash "$FB" --automation auto-a --quota-check "$W/bin/quota" --failures 3 --timeout 1 > "$W/fb.out" 2>&1 || rc=$?
  expect_code 2 "$rc" "--failures is not an option"
  assert_grep "unknown option --failures" "$W/fb.out" "--failures was not refused"
  pass "the launch-failure count is fixed at two"
}

test_close_timeout_does_not_slide_last_timeout_window() {
  setup
  printf hang > "$W/orca-mode"
  touch "$W/quit-works"
  tick_at "$T0"
  tick_at $((T0 + 180))
  assert_no_grep "action=restart" "$W/wd.log" "a close timeout restarted Orca"
  assert_grep "timeout_streak=1" "$W/state/state" "streak advanced on a close repeat"
  assert_grep "last_timeout=$T0" "$W/state/state" "a close timeout slid last_timeout forward"
  tick_at $((T0 + 300))
  assert_grep "decision=hung streak=2 action=restart" "$W/wd.log" "a timeout past HANG_GAP from the first timeout did not restart Orca"
  assert_grep "last_timeout=$((T0 + 300))" "$W/state/state" "advancing the streak did not record the new last_timeout"
  assert_grep opened "$W/opened" "Orca was not reopened after the streak reached two"
  setup
  printf hang > "$W/orca-mode"
  touch "$W/quit-works"
  printf 'timeout_streak=1\n' > "$W/state/state"
  tick_at "$T0"
  assert_no_grep "action=restart" "$W/wd.log" "a timeout with missing last_timeout restarted immediately"
  assert_grep "timeout_streak=1" "$W/state/state" "streak changed when last_timeout was missing"
  assert_grep "last_timeout=$T0" "$W/state/state" "missing last_timeout was not initialized"
  tick_at $((T0 + 300))
  assert_grep "decision=hung streak=2 action=restart" "$W/wd.log" "a later timeout after initializing missing last_timeout did not restart Orca"
  pass "a close timeout keeps the first last_timeout and missing last_timeout initializes cleanly"
}

test_appctl_fails_closed_when_pid_exits_between_ps_calls() {
  setup
  mkdir -p "$W/appbin"
  cat > "$W/appbin/ps" <<'SH'
#!/usr/bin/env bash
case "$*" in
  *-axo*)
    printf '%s\n' '99999999 /Applications/Orca.app/Contents/MacOS/Orca'
    ;;
  *-p*)
    if [ -f "$FAKE_DIR/pid-alive" ]; then
      printf '%s\n' 'Tue Dec  1 09:30:34 2026'
    else
      exit 1
    fi
    ;;
  *) exit 1 ;;
esac
SH
  cat > "$W/appbin/osascript" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE_DIR/osascript-calls"
case "$*" in
  *quit*) rm -f "$FAKE_DIR/pid-alive" ;;
esac
exit 0
SH
  cat > "$W/appbin/open" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE_DIR/open-calls"
exit 0
SH
  chmod +x "$W/appbin/ps" "$W/appbin/osascript" "$W/appbin/open"
  printf error > "$W/orca-mode"
  PATH="$W/appbin:$PATH" FM_ORCA_WD_APPCTL='' tick_at "$T0"
  assert_grep "decision=cli-error main=absent action=alert" "$W/wd.log" \
    "a PID that exited before lstart lookup was reported as running"
  : > "$W/wd.log"
  printf hang > "$W/orca-mode"
  PATH="$W/appbin:$PATH" FM_ORCA_WD_APPCTL='' tick_at $((T0 + 300))
  PATH="$W/appbin:$PATH" FM_ORCA_WD_APPCTL='' tick_at $((T0 + 600))
  assert_grep "restart-begin reason=cli-timeout-x2 main=absent" "$W/wd.log" \
    "restart treated a PID with empty lstart as running"
  assert_no_grep "restart-quit-timeout" "$W/wd.log" "restart stalled waiting on a dead PID with empty lstart"
  assert_no_grep "restart-term-timeout" "$W/wd.log" "restart escalated to TERM on a dead PID with empty lstart"
  assert_no_grep "restart-kill-failed" "$W/wd.log" "restart failed to wait out a dead PID with empty lstart"
  assert_grep "restart-done reopened=yes" "$W/wd.log" "restart did not reopen Orca"
  assert_grep "-b com.stablyai.orca" "$W/open-calls" "open was not called for Orca"
  : > "$W/wd.log"
  touch "$W/pid-alive"
  PATH="$W/appbin:$PATH" FM_ORCA_WD_APPCTL='' tick_at $((T0 + 8000))
  PATH="$W/appbin:$PATH" FM_ORCA_WD_APPCTL='' tick_at $((T0 + 8300))
  assert_grep "restart-begin reason=cli-timeout-x2 main=99999999 Tue_Dec_1_09:30:34_2026" "$W/wd.log" \
    "built-in appctl pid did not record valid pid and lstart"
  assert_no_grep "restart-quit-timeout" "$W/wd.log" \
    "built-in appctl alive stayed true after the recorded process exited"
  assert_grep "restart-done reopened=yes" "$W/wd.log" "built-in restart did not reopen Orca"
  pass "built-in appctl pid and alive fail closed when lstart is empty or the PID exits"
}

test_restart_aborts_when_state_write_fails_without_temp_leak() {
  local f real_mv
  setup
  printf hang > "$W/orca-mode"
  tick_at "$T0"
  chmod 555 "$W/state"
  tick_at $((T0 + 300))
  chmod 755 "$W/state"
  assert_grep "restart-aborted" "$W/wd.log" "restart did not abort when state dir was read-only"
  assert_no_grep "restart-begin" "$W/wd.log" "restart proceeded despite failing to record last_restart"
  assert_no_grep quit "$W/appctl-calls" "quit ran after state_set last_restart failed"
  assert_no_grep open "$W/appctl-calls" "open ran after state_set last_restart failed"
  for f in "$W/state"/state.tmp.*; do
    [ ! -e "$f" ] || fail "state_set leaked temporary file $f on read-only state dir"
  done
  setup
  printf hang > "$W/orca-mode"
  tick_at "$T0"
  real_mv=$(command -v mv)
  mkdir -p "$W/failmv"
  cat > "$W/failmv/mv" <<SH
#!/usr/bin/env bash
for arg in "\$@"; do
  case "\$arg" in
    */state) exit 1 ;;
  esac
done
exec "$real_mv" "\$@"
SH
  chmod +x "$W/failmv/mv"
  PATH="$W/failmv:$PATH" tick_at $((T0 + 300))
  assert_grep "restart-aborted" "$W/wd.log" "restart did not abort when atomic state rename failed"
  assert_no_grep "restart-begin" "$W/wd.log" "restart proceeded after atomic state rename failed"
  assert_no_grep quit "$W/appctl-calls" "quit ran after atomic state rename failed"
  assert_no_grep open "$W/appctl-calls" "open ran after atomic state rename failed"
  for f in "$W/state"/state.tmp.*; do
    [ ! -e "$f" ] || fail "state_set leaked temporary file $f after write failure"
  done
  pass "restart_orca aborts fail-closed when state_set fails and leaves no temp file"
}

fm_test_run \
  test_healthy_round_is_quiet \
  test_newest_round_across_automations_counts \
  test_stale_round_alerts_once_then_recovers \
  test_single_timeout_alerts_without_restart \
  test_two_timeouts_restart_gracefully \
  test_restart_escalates_to_term_then_kill \
  test_close_timeouts_do_not_count_as_two \
  test_close_timeout_does_not_slide_last_timeout_window \
  test_success_between_timeouts_resets_streak \
  test_restart_rate_limited_to_two_hours \
  test_recent_round_blocks_restart \
  test_kill_switch_blocks_restart \
  test_dry_run_acts_on_nothing \
  test_dry_run_leaves_live_alert_state \
  test_cli_error_with_orca_running_only_alerts \
  test_absent_orca_with_failing_cli_only_alerts \
  test_fresh_round_survives_other_cli_failure \
  test_appctl_fails_closed_when_pid_exits_between_ps_calls \
  test_restart_aborts_when_state_write_fails_without_temp_leak \
  test_install_and_uninstall \
  test_install_refuses_without_automation \
  test_snapshot_only_when_an_alert_is_sent \
  test_snapshot_counts_fm_watch_script \
  test_snapshot_continues_after_a_failed_command \
  test_snapshot_retention_keeps_last_20 \
  test_restart_snapshots_when_the_alert_is_suppressed \
  test_fallback_runs_when_quota_out \
  test_fallback_runs_after_two_launch_failures \
  test_fallback_skips_when_primary_launches \
  test_fallback_skips_when_history_unreadable \
  test_fallback_continues_when_quota_check_hangs \
  test_fallback_refuses_failures_option
