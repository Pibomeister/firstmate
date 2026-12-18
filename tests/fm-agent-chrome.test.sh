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
printf 'testtoken' > "$AGENT/.fm-agent-chrome"
echo keep > "$PERSONAL/sentinel"
# A Chrome stand-in: a sleep whose ps arguments read exactly like a browser
# launched as "<program> <args>", so the program path is a real executable.
# shellcheck disable=SC2016 # the stand-in expands $0 and $* when it runs
printf '#!/bin/bash\nexec -a "$0 $*" /bin/sleep 300\n' > "$APP/Google Chrome"
# shellcheck disable=SC2016 # as above
printf '#!/bin/bash\nexec -a "$0 $*" /bin/sleep 300\n' > "$TMP_ROOT/not-a-browser"
# A helper stand-in, and a browser stand-in that starts two children first:
# a helper naming the root and a default-profile Chrome naming nothing.
# shellcheck disable=SC2016 # as above
printf '#!/bin/bash\nexec -a "$0 $*" /bin/sleep 300\n' > "$APP/Google Chrome Helper Long"
# shellcheck disable=SC2016 # as above
printf '#!/bin/bash\n"${0%%/*}/Google Chrome Helper Long" --type=renderer "$1" &\necho $! > "$CHILDREN"\n"${0%%/*}/Google Chrome" --no-first-run &\necho $! >> "$CHILDREN"\nexec -a "$0 $*" /bin/sleep 300\n' > "$APP/Google Chrome Parent"
chmod +x "$APP/Google Chrome" "$TMP_ROOT/not-a-browser" "$APP/Google Chrome Helper Long" "$APP/Google Chrome Parent"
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

tok() { cat "$AGENT/.fm-agent-chrome"; }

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
  local agent parent helper child personal_explicit personal_default bare wrong_token alias renamed other_browser url_arg old
  old=$(tok)
  agent=$(start_proc "$APP/Google Chrome" "--user-data-dir=$AGENT" "--fm-agent-chrome=$old" --remote-debugging-port=1)
  parent=$(CHILDREN="$TMP_ROOT/children" start_proc "$APP/Google Chrome Parent" "--user-data-dir=$AGENT" "--fm-agent-chrome=$old")
  personal_explicit=$(start_proc "$APP/Google Chrome" "--user-data-dir=$PERSONAL")
  personal_default=$(start_proc "$APP/Google Chrome" --no-first-run)
  # A Chrome with no arguments at all, as the user's own Chrome runs: its ps
  # arguments are exactly its program path. cat on a FIFO keeps it waiting.
  ln -sf /bin/cat "$APP/Google Chrome Bare"
  [ -p "$TMP_ROOT/fifo" ] || mkfifo "$TMP_ROOT/fifo"
  "$APP/Google Chrome Bare" <>"$TMP_ROOT/fifo" >/dev/null 2>&1 &
  bare=$!
  # Each of these names the agent root in its ps arguments but is not an
  # agent browser, so reset never signals it and never wipes while it runs.
  wrong_token=$(start_proc "$APP/Google Chrome" "--user-data-dir=$AGENT" --fm-agent-chrome=wrong)
  alias=$(start_proc "$APP/Google Chrome" "--user-data-dir=$AGENT/../Chrome" "--fm-agent-chrome=$old")
  renamed=$(start_proc "$APP/Google Chrome" "--user-data-dir=$AGENT other" --no-first-run)
  other_browser=$(start_proc "$TMP_ROOT/not-a-browser" "--user-data-dir=$AGENT" "--fm-agent-chrome=$old")
  url_arg=$(start_proc "$APP/Google Chrome" "https://x/Chrome --user-data-dir=$AGENT --fm-agent-chrome=$old")
  sleep 0.5
  helper=$(sed -n 1p "$TMP_ROOT/children")
  child=$(sed -n 2p "$TMP_ROOT/children")
  : > "$AGENT/Local State"
  : > "$PERSONAL/Local State"

  run reset --dry-run
  assert_equals 0 "$RC" "dry-run exits 0"
  assert_contains "$OUT" "would quit pid $agent" "dry-run names the agent browser"
  assert_contains "$OUT" "would quit pid $parent" "dry-run names a second agent browser"
  assert_contains "$OUT" "would quit pid $helper" "dry-run names an agent browser's helper"
  local p
  for p in "$child" "$personal_explicit" "$personal_default" "$bare" "$wrong_token" "$alias" "$renamed" "$other_browser" "$url_arg"; do
    assert_not_contains "$OUT" "pid $p:" "dry-run never names non-agent pid $p"
  done
  assert_contains "$OUT" "would wipe $AGENT" "dry-run names the wipe"
  alive "$agent" || fail "dry-run left the agent Chrome running"
  assert_present "$AGENT/Local State" "dry-run leaves the agent root intact"

  run reset
  assert_equals 1 "$RC" "reset refuses to wipe while another process names the root"
  assert_contains "$OUT" "still names" "the refusal says why"
  assert_present "$AGENT/Local State" "a refused wipe leaves the root intact"
  sleep 0.3
  for p in "$agent" "$parent" "$helper"; do
    alive "$p" && fail "reset quit agent pid $p"
  done
  for p in "$child" "$personal_explicit" "$personal_default" "$bare" "$wrong_token" "$alias" "$renamed" "$other_browser" "$url_arg"; do
    alive "$p" || fail "reset left non-agent pid $p running"
  done
  stop_all "$wrong_token" "$alias" "$renamed" "$other_browser" "$url_arg"

  run reset
  assert_equals 0 "$RC" "reset wipes once nothing else names the root"
  assert_absent "$AGENT/Local State" "reset wiped the agent root"
  assert_not_equals "$old" "$(tok)" "reset gave the recreated root a new token"
  assert_present "$PERSONAL/Local State" "reset never touched the personal profile"
  for p in "$child" "$personal_explicit" "$personal_default" "$bare"; do
    alive "$p" || fail "the wipe left non-agent pid $p running"
  done
  stop_all "$agent" "$parent" "$helper" "$child" "$personal_explicit" "$personal_default" "$bare"
  pass "reset quits only start-launched agent browsers and their helpers"
}

test_reset_kills_a_chrome_that_ignores_term() {
  local stubborn
  # shellcheck disable=SC2016 # the stand-in expands $0 and $* when it runs
  printf '#!/bin/bash\ntrap "" TERM\nexec -a "$0 $*" /bin/sleep 300\n' > "$APP/Google Chrome Stubborn"
  chmod +x "$APP/Google Chrome Stubborn"
  stubborn=$(start_proc "$APP/Google Chrome Stubborn" "--user-data-dir=$AGENT" "--fm-agent-chrome=$(tok)")
  sleep 0.3
  run reset
  assert_equals 0 "$RC" "reset exits 0 after escalating"
  sleep 0.3
  alive "$stubborn" && fail "reset escalated to KILL"
  stop_all "$stubborn"
  pass "reset escalates to KILL after the wait"
}

test_reset_waits_for_orphaned_helpers() {
  local helper
  # shellcheck disable=SC2016 # the stand-in expands $0 and $* when it runs
  printf '#!/bin/bash\nexec -a "$0 $*" /bin/sleep 2\n' > "$APP/Google Chrome Helper"
  chmod +x "$APP/Google Chrome Helper"
  helper=$(start_proc "$APP/Google Chrome Helper" --type=renderer "--user-data-dir=$AGENT")
  : > "$AGENT/Local State"
  sleep 0.3
  run reset
  assert_equals 0 "$RC" "reset wipes once the orphaned helper exits"
  assert_not_contains "$OUT" "pid $helper" "reset never signals an orphaned helper"
  alive "$helper" && fail "the helper had exited before the wipe"
  assert_absent "$AGENT/Local State" "reset wiped after the wait"
  stop_all "$helper"
  pass "reset waits, without signalling, for orphaned helpers"
}

# refuse_home <home> <what>: reset under that HOME refuses and touches nothing.
refuse_home() {
  RC=0
  OUT=$(HOME="$1" "$SCRIPT" reset 2>&1) || RC=$?
  assert_equals 1 "$RC" "reset refuses when $2"
  assert_contains "$OUT" "refusing" "the refusal names itself when $2"
  RC=0
  OUT=$(HOME="$1" FM_AGENT_CHROME_BIN="$TMP_ROOT/must-not-run" "$SCRIPT" start 2>&1) || RC=$?
  assert_equals 1 "$RC" "start refuses when $2"
}

test_root_guards() {
  local g="$TMP_ROOT/guards"
  mkdir -p "$g/rel" "$g/link-google/Library/Application Support" "$g/link-agents/Library/Application Support/Google" \
    "$g/link-library" "$g/unmarked/Library/Application Support/Google/Chrome-Agents"
  ln -s "$PERSONAL" "$g/link-google/Library/Application Support/Google"
  ln -s "$PERSONAL" "$g/link-agents/Library/Application Support/Google/Chrome-Agents"
  ln -s "$PERSONAL" "$g/link-library/Library"
  echo mine > "$g/unmarked/Library/Application Support/Google/Chrome-Agents/file"
  mkdir -p "$g/elsewhere/Library"
  ln -s "$g/elsewhere" "$g/homelink"
  refuse_home "relative/home" "HOME is relative"
  refuse_home "$H/../home" "HOME has a .. component"
  refuse_home "$g/link-google" "the root's parent is a symlink into the personal profile"
  refuse_home "$g/link-agents" "the root itself is a symlink to the personal profile"
  refuse_home "$g/link-library" "a symlink sits above a missing parent"
  refuse_home "$g/homelink" "a symlink sits above the nearest existing directory"
  refuse_home "$g/unmarked" "the root is an unmarked non-empty directory"
  assert_present "$PERSONAL/sentinel" "a refused root never removed the personal profile"
  assert_equals 2 "$(find "$PERSONAL" -mindepth 1 | wc -l | tr -d ' ')" "a refused root never created anything in the personal profile"
  assert_present "$g/unmarked/Library/Application Support/Google/Chrome-Agents/file" "a refused root never removed an unmarked directory"
  pass "root guards refuse every path that can reach another directory"
}

test_reset_stops_when_ps_fails() {
  local agent
  printf '#!/bin/bash\necho "ps: Operation not permitted" >&2\nexit 1\n' > "$TMP_ROOT/ps-fail"
  chmod +x "$TMP_ROOT/ps-fail"
  : > "$AGENT/keep"
  agent=$(start_proc "$APP/Google Chrome" "--user-data-dir=$AGENT")
  RC=0
  OUT=$(HOME="$H" FM_AGENT_CHROME_PS="$TMP_ROOT/ps-fail" "$SCRIPT" reset 2>&1) || RC=$?
  assert_equals 1 "$RC" "reset stops when the process table cannot be read"
  assert_contains "$OUT" "could not read the process table" "the stop names the cause"
  assert_present "$AGENT/keep" "a failed process read never wipes the root"
  alive "$agent" || fail "a failed process read signals nothing"
  stop_all "$agent"
  rm -f "$AGENT/keep"
  pass "reset stops when the process table cannot be read"
}

test_reset_skips_a_pid_whose_arguments_changed() {
  local other
  other=$(start_proc "$APP/Google Chrome" --no-first-run)
  sleep 0.3
  # The table read selects the pid as an agent browser; the per-pid re-read
  # shows its real, different arguments, as after pid reuse.
  # shellcheck disable=SC2016 # the fake expands its variables when it runs
  printf '#!/bin/bash\ncase "$*" in *-p*) exec /bin/ps "$@" ;; esac\nprintf "%%s 1 %%s\\n" "$FAKE_PID" "$FAKE_ARGS"\n' > "$TMP_ROOT/ps-stale"
  chmod +x "$TMP_ROOT/ps-stale"
  RC=0
  OUT=$(HOME="$H" FM_AGENT_CHROME_WAIT=1 FM_AGENT_CHROME_PS="$TMP_ROOT/ps-stale" FAKE_PID="$other" \
    FAKE_ARGS="$APP/Google Chrome --user-data-dir=$AGENT --fm-agent-chrome=$(tok)" "$SCRIPT" reset 2>&1) || RC=$?
  alive "$other" || fail "reset never signals a pid whose arguments changed"
  assert_equals 1 "$RC" "reset refuses to wipe while the stale entry remains"
  stop_all "$other"
  pass "reset skips a pid whose arguments changed since selection"
}

test_plist() {
  run plist
  assert_equals 0 "$RC" "plist exits 0"
  assert_contains "$OUT" "<string>/bin/bash</string>" "plist runs /bin/bash"
  assert_contains "$OUT" "<string>$ROOT/bin/fm-agent-chrome.sh</string>" "plist names the script by absolute path"
  assert_contains "$OUT" "<string>reset</string>" "plist runs reset"
  assert_contains "$OUT" "<key>Hour</key>"$'\n'"		<integer>4</integer>" "plist runs at 04"
  assert_contains "$OUT" "<key>Minute</key>"$'\n'"		<integer>0</integer>" "plist runs on the hour"
  assert_contains "$OUT" "<string>/usr/bin:/bin:/usr/sbin:/sbin</string>" "plist pins a system PATH"
  assert_not_contains "$OUT" "RunAtLoad" "plist never runs at load"
  if command -v plutil >/dev/null 2>&1; then
    printf '%s\n' "$OUT" > "$TMP_ROOT/job.plist"
    plutil -lint "$TMP_ROOT/job.plist" >/dev/null || fail "plist is valid"
  fi
  pass "plist is a valid 04:00 job with absolute /bin paths"
}

test_start_reuses_live_agent_chrome() {
  local fake_curl fake_lsof agent other
  fake_curl="$TMP_ROOT/curl-ok"
  fake_lsof="$TMP_ROOT/lsof-fake"
  printf '#!/bin/bash\necho "{\\"Browser\\": \\"Chrome/1\\"}"\n' > "$fake_curl"
  # shellcheck disable=SC2016 # the fake expands its variable when it runs
  printf '#!/bin/bash\ncat "$FAKE_LSOF_PIDS"\n' > "$fake_lsof"
  chmod +x "$fake_curl" "$fake_lsof"
  agent=$(start_proc "$APP/Google Chrome" "--user-data-dir=$AGENT" "--fm-agent-chrome=$(tok)" --remote-debugging-port=9399)
  other=$(start_proc "$APP/Google Chrome" --remote-debugging-port=9399)
  sleep 0.3
  start_with_listener() {
    printf '%s\n' "$1" > "$TMP_ROOT/lsof-pids"
    RC=0
    OUT=$(HOME="$H" FM_AGENT_CHROME_PORT=9399 FM_AGENT_CHROME_CURL="$fake_curl" \
      FM_AGENT_CHROME_LSOF="$fake_lsof" FAKE_LSOF_PIDS="$TMP_ROOT/lsof-pids" \
      FM_AGENT_CHROME_BIN="$TMP_ROOT/must-not-run" "$SCRIPT" start 2>&1) || RC=$?
  }
  start_with_listener "$other"
  assert_equals 1 "$RC" "start refuses a port served by a browser off the agent root"
  assert_contains "$OUT" "not an agent Chrome" "the refusal says why"
  start_with_listener ""
  assert_equals 1 "$RC" "start refuses a port with no identifiable listener"
  start_with_listener "$agent"
  assert_equals 0 "$RC" "start reuses the agent Chrome serving the port"
  assert_equals "http://127.0.0.1:9399" "$OUT" "start prints the CDP URL"
  stop_all "$agent" "$other"
  pass "start reuses only the agent Chrome that serves the port"
}

test_start_launches_a_tokened_browser() {
  local fake_curl fake_lsof launched
  fake_curl="$TMP_ROOT/curl-second"
  fake_lsof="$TMP_ROOT/lsof-token"
  rm -f "$TMP_ROOT/curl-count"
  # Nothing listens on the first probe; the launched browser answers after.
  # shellcheck disable=SC2016 # the fake expands its variables when it runs
  printf '#!/bin/bash\necho x >> "$FAKE_CURL_COUNT"\n[ "$(wc -l < "$FAKE_CURL_COUNT")" -gt 1 ]\n' > "$fake_curl"
  # The listener is whichever process carries the root's token.
  # shellcheck disable=SC2016 # the fake expands its variables when it runs
  printf '#!/bin/bash\n/bin/ps -axww -o pid= -o args= | grep -F -- "--fm-agent-chrome=$(cat "$FAKE_MARKER")" | grep -v grep | awk "{print \\$1}"\n' > "$fake_lsof"
  chmod +x "$fake_curl" "$fake_lsof"
  RC=0
  OUT=$(HOME="$H" FM_AGENT_CHROME_PORT=9398 FM_AGENT_CHROME_CURL="$fake_curl" FAKE_CURL_COUNT="$TMP_ROOT/curl-count" \
    FM_AGENT_CHROME_LSOF="$fake_lsof" FAKE_MARKER="$AGENT/.fm-agent-chrome" \
    FM_AGENT_CHROME_BIN="$APP/Google Chrome" "$SCRIPT" start 2>&1) || RC=$?
  assert_equals 0 "$RC" "start launches and confirms an agent browser"
  assert_equals "http://127.0.0.1:9398" "$OUT" "start prints the new browser's URL"
  launched=$(/bin/ps -axww -o pid= -o args= | grep -F -- "--fm-agent-chrome=$(tok)" | grep -v grep | awk '{print $1}')
  [ -n "$launched" ] || fail "start launched a browser carrying the root's token"
  run reset --dry-run
  assert_contains "$OUT" "would quit pid $launched" "reset recognizes the browser start launched"
  stop_all "$launched"
  pass "start launches a browser that reset recognizes"
}

if [ "$#" -gt 0 ]; then
  fm_test_run "$@"
  exit 0
fi

fm_test_run \
  test_help_and_usage \
  test_reset_quits_only_agent_chrome \
  test_reset_kills_a_chrome_that_ignores_term \
  test_reset_waits_for_orphaned_helpers \
  test_root_guards \
  test_reset_stops_when_ps_fails \
  test_reset_skips_a_pid_whose_arguments_changed \
  test_plist \
  test_start_reuses_live_agent_chrome \
  test_start_launches_a_tokened_browser
