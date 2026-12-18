#!/usr/bin/env bash
# Behavioral coverage for bin/fm-agent-chrome.sh: the daily reset quits only
# Chrome processes on the agent user-data-dir and never one on the personal
# profile or any other directory, the root guards refuse every path that could
# reach the personal profile, the launchd plist uses absolute /bin paths at
# 04:00, and start reuses a live agent Chrome.
# Every process here is real: a fixture "Google Chrome" script that sleeps, so a
# test proves by liveness, not by a fake ps, which processes the reset left
# running. HOME points at the temp root, so the personal-profile path the guards
# protect is a fixture too.
# Optional arguments select test functions; no arguments run the full suite.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-agentprofile)
SCRIPT="$ROOT/bin/fm-agent-chrome.sh"
H="$TMP_ROOT/home"
GOOGLE="$H/Library/Application Support/Google"
PERSONAL="$GOOGLE/Chrome"
AGENT="$GOOGLE/Chrome-Agents"
APP="$TMP_ROOT/Fake Chrome.app/Contents/MacOS"
mkdir -p "$PERSONAL" "$AGENT" "$APP"
# A Chrome stand-in: loops until signalled, keeping its args visible to ps.
printf '#!/bin/bash\nwhile :; do /bin/sleep 1; done\n' > "$APP/Google Chrome"
printf '#!/bin/bash\nwhile :; do /bin/sleep 1; done\n' > "$TMP_ROOT/not-a-browser"
chmod +x "$APP/Google Chrome" "$TMP_ROOT/not-a-browser"
OUT=
RC=0

run() {
  RC=0
  OUT=$(HOME="$H" FM_AGENT_CHROME_WAIT=3 "$SCRIPT" "$@" 2>&1) || RC=$?
}

# start_proc <program> <args...>: run in the background, print its pid.
start_proc() {
  "$@" >/dev/null 2>&1 &
  printf '%s\n' "$!"
}

alive() { kill -0 "$1" 2>/dev/null; }

stop_all() {
  local p
  for p in "$@"; do kill -KILL "$p" 2>/dev/null; wait "$p" 2>/dev/null; done
  return 0
}

test_help_and_usage() {
  run --help
  assert_equals 0 "$RC" "--help exits 0"
  assert_contains "$OUT" "fm-agent-chrome.sh reset [--dry-run]" "--help prints the usage"
  run bogus
  assert_equals 2 "$RC" "an unknown command exits 2"
  pass "help and usage"
}

test_reset_quits_only_agent_chrome() {
  local agent sub personal_explicit personal_default sibling other_browser
  agent=$(start_proc "$APP/Google Chrome" "--user-data-dir=$AGENT" --remote-debugging-port=1)
  sub=$(start_proc "$APP/Google Chrome" "--user-data-dir=$AGENT/run-2")
  personal_explicit=$(start_proc "$APP/Google Chrome" "--user-data-dir=$PERSONAL")
  personal_default=$(start_proc "$APP/Google Chrome" --no-first-run)
  sibling=$(start_proc "$APP/Google Chrome" "--user-data-dir=$AGENT-other")
  other_browser=$(start_proc "$TMP_ROOT/not-a-browser" "--user-data-dir=$AGENT")
  sleep 0.5
  : > "$AGENT/Local State"
  : > "$PERSONAL/Local State"

  run reset --dry-run
  assert_equals 0 "$RC" "dry-run exits 0"
  assert_contains "$OUT" "would quit pid $agent" "dry-run names the agent Chrome"
  assert_contains "$OUT" "would quit pid $sub" "dry-run names a Chrome under the agent root"
  assert_not_contains "$OUT" "pid $personal_explicit" "dry-run never names the personal profile"
  assert_not_contains "$OUT" "pid $personal_default" "dry-run never names a default-profile Chrome"
  assert_not_contains "$OUT" "pid $sibling" "dry-run never names a sibling directory"
  assert_not_contains "$OUT" "pid $other_browser" "dry-run never names a non-Chrome process"
  assert_contains "$OUT" "would wipe $AGENT" "dry-run names the wipe"
  alive "$agent" || fail "dry-run left the agent Chrome running"
  assert_present "$AGENT/Local State" "dry-run leaves the agent root intact"

  run reset
  assert_equals 0 "$RC" "reset exits 0"
  sleep 0.3
  alive "$agent" && fail "reset quit the agent Chrome"
  alive "$sub" && fail "reset quit the Chrome under the agent root"
  alive "$personal_explicit" || fail "reset left the personal-profile Chrome running"
  alive "$personal_default" || fail "reset left the default-profile Chrome running"
  alive "$sibling" || fail "reset left the sibling-directory Chrome running"
  alive "$other_browser" || fail "reset left the non-Chrome process running"
  [ -d "$AGENT" ] || fail "reset recreated the agent root"
  assert_absent "$AGENT/Local State" "reset wiped the agent root"
  assert_present "$PERSONAL/Local State" "reset never touched the personal profile"
  stop_all "$agent" "$sub" "$personal_explicit" "$personal_default" "$sibling" "$other_browser"
  pass "reset quits only Chrome on the agent root and wipes only that root"
}

test_reset_kills_a_chrome_that_ignores_term() {
  local stubborn
  printf '#!/bin/bash\ntrap "" TERM\nwhile :; do /bin/sleep 1; done\n' > "$APP/Google Chrome Stubborn"
  chmod +x "$APP/Google Chrome Stubborn"
  stubborn=$(start_proc "$APP/Google Chrome Stubborn" "--user-data-dir=$AGENT")
  sleep 0.3
  run reset
  assert_equals 0 "$RC" "reset exits 0 after escalating"
  sleep 0.3
  alive "$stubborn" && fail "reset escalated to KILL"
  stop_all "$stubborn"
  pass "reset escalates to KILL after the wait"
}

test_root_guards() {
  local bad
  for bad in "" "relative/dir" "/" "$H" "$PERSONAL" "$PERSONAL/Default" "$GOOGLE" "$AGENT/../Chrome"; do
    RC=0
    OUT=$(HOME="$H" FM_AGENT_CHROME_ROOT="$bad" "$SCRIPT" reset 2>&1) || RC=$?
    assert_equals 1 "$RC" "reset refuses root '$bad'"
    assert_contains "$OUT" "refusing" "the refusal names itself for '$bad'"
  done
  [ -d "$PERSONAL" ] || fail "a refused root never removed the personal profile"
  pass "root guards refuse every path that reaches the personal profile"
}

test_plist() {
  run plist
  assert_equals 0 "$RC" "plist exits 0"
  assert_contains "$OUT" "<string>/bin/bash</string>" "plist runs /bin/bash"
  assert_contains "$OUT" "<string>$ROOT/bin/fm-agent-chrome.sh</string>" "plist names the script by absolute path"
  assert_contains "$OUT" "<string>reset</string>" "plist runs reset"
  assert_contains "$OUT" "<key>Hour</key>"$'\n'"		<integer>4</integer>" "plist runs at 04"
  assert_contains "$OUT" "<key>Minute</key>"$'\n'"		<integer>0</integer>" "plist runs on the hour"
  assert_contains "$OUT" "<string>$AGENT</string>" "plist pins the agent root"
  assert_not_contains "$OUT" "RunAtLoad" "plist never runs at load"
  if command -v plutil >/dev/null 2>&1; then
    printf '%s\n' "$OUT" > "$TMP_ROOT/job.plist"
    plutil -lint "$TMP_ROOT/job.plist" >/dev/null || fail "plist is valid"
  fi
  pass "plist is a valid 04:00 job with absolute /bin paths"
}

test_start_reuses_live_agent_chrome() {
  local fake_curl agent
  fake_curl="$TMP_ROOT/curl-ok"
  printf '#!/bin/bash\necho "{\\"Browser\\": \\"Chrome/1\\"}"\n' > "$fake_curl"
  chmod +x "$fake_curl"
  # A listener that is not on the agent root is never handed to an agent.
  RC=0
  OUT=$(HOME="$H" FM_AGENT_CHROME_PORT=9399 FM_AGENT_CHROME_CURL="$fake_curl" \
    FM_AGENT_CHROME_BIN="$TMP_ROOT/must-not-run" "$SCRIPT" start 2>&1) || RC=$?
  assert_equals 1 "$RC" "start refuses a port held by a browser off the agent root"
  assert_contains "$OUT" "not an agent Chrome" "the refusal says why"
  agent=$(start_proc "$APP/Google Chrome" "--user-data-dir=$AGENT" --remote-debugging-port=9399)
  sleep 0.3
  RC=0
  OUT=$(HOME="$H" FM_AGENT_CHROME_PORT=9399 FM_AGENT_CHROME_CURL="$fake_curl" \
    FM_AGENT_CHROME_BIN="$TMP_ROOT/must-not-run" "$SCRIPT" start 2>&1) || RC=$?
  assert_equals 0 "$RC" "start reuses a listening agent Chrome"
  assert_equals "http://127.0.0.1:9399" "$OUT" "start prints the CDP URL"
  stop_all "$agent"
  pass "start reuses only a live agent Chrome"
}

if [ "$#" -gt 0 ]; then
  fm_test_run "$@"
  exit 0
fi

fm_test_run \
  test_help_and_usage \
  test_reset_quits_only_agent_chrome \
  test_reset_kills_a_chrome_that_ignores_term \
  test_root_guards \
  test_plist \
  test_start_reuses_live_agent_chrome
