#!/usr/bin/env bash
# Behavior tests for warm-cache compaction (bin/fm-warm-compact-lib.sh,
# docs/configuration.md "Warm-cache compaction"). The backend primitives are
# stubs that record every call, so each guard is proven by the absence of a
# /compact submit; the engine case runs the real engine-turn argument
# construction against a stub claude.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

command -v jq >/dev/null 2>&1 || { printf 'skip: jq absent\n'; exit 0; }

# shellcheck source=bin/fm-wake-lib.sh
. "$ROOT/bin/fm-wake-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$ROOT/bin/fm-timeout-lib.sh"
# shellcheck source=bin/fm-supervision-engine-lib.sh
. "$ROOT/bin/fm-supervision-engine-lib.sh"
# shellcheck source=bin/fm-warm-compact-lib.sh
. "$ROOT/bin/fm-warm-compact-lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-warm-compact)
CONFIG="$TMP_ROOT/config"
STATE="$TMP_ROOT/state"
FM_ROOT="$TMP_ROOT/root"
FM_HOME="$TMP_ROOT/home"
mkdir -p "$CONFIG" "$STATE" "$FM_ROOT" "$FM_HOME"

CALLS="$TMP_ROOT/calls"
BUSY=idle
COMPOSER=empty
SUBMIT_VERDICT=empty
fm_backend_busy_state() { printf '%s' "$BUSY"; }
fm_backend_composer_state() { printf '%s' "$COMPOSER"; }
fm_backend_send_text_submit() { printf 'submit %s %s\n' "$1 $2" "$3" >> "$CALLS"; printf '%s' "$SUBMIT_VERDICT"; }

transcript() {  # <file> <input> <cache_read> <cache_creation> [timestamp]
  local ts=${5:-}
  {
    printf '{"type":"user","message":{"content":"hi"}}\n'
    printf '{"type":"assistant","message":{"usage":{"input_tokens":1,"cache_read_input_tokens":1,"cache_creation_input_tokens":1}}}\n'
    if [ -n "$ts" ]; then
      printf '{"type":"assistant","timestamp":"%s","message":{"usage":{"input_tokens":%s,"cache_read_input_tokens":%s,"cache_creation_input_tokens":%s}}}\n' "$ts" "$2" "$3" "$4"
    else
      printf '{"type":"assistant","message":{"usage":{"input_tokens":%s,"cache_read_input_tokens":%s,"cache_creation_input_tokens":%s}}}\n' "$2" "$3" "$4"
    fi
    printf '{"type":"system"}\n'
  } > "$1"
}

reset() {
  : > "$CALLS"
  BUSY=idle
  COMPOSER=empty
  SUBMIT_VERDICT=empty
  unset CLAUDE_CONFIG_DIR
  rm -f "$CONFIG/claude-account" "$STATE/dispatch-log.tsv" "$STATE/.warm-compact-episode" "$STATE/.lock" "$STATE/.order-handoff"
  rm -rf "$FM_HOME/data/handoffs"
  mkdir -p "$FM_HOME/data/handoffs"
  printf 'idle-seconds=2700\nmin-context-tokens=80000\ndeadline-seconds=99999\n' > "$CONFIG/warm-compact"
  transcript "$TMP_ROOT/t.jsonl" 10 90000 5000
}

primary() {  # <idle> <compacted>
  fm_warm_compact_primary "$CONFIG" herdr sess:pane "$1" "$TMP_ROOT/t.jsonl" "$2"
}

submits() { wc -l < "$CALLS" | tr -d ' '; }

test_context_size_is_the_last_request() {
  reset
  assert_equals 95010 "$(fm_warm_compact_context_tokens "$TMP_ROOT/t.jsonl")" 'context is input + cache_read + cache_creation of the last request'
  printf '{"type":"system","subtype":"compact_boundary"}\n' >> "$TMP_ROOT/t.jsonl"
  assert_equals '' "$(fm_warm_compact_context_tokens "$TMP_ROOT/t.jsonl")" 'a compaction voids the last request until the next one'
  pass 'context size comes from the last request since any compaction'
}

test_due_primary_gets_one_compact_through_the_backend_primitive() {
  reset
  assert_equals sent "$(primary 2700 0)" 'a due idle primary is compacted'
  assert_equals 'submit herdr sess:pane /compact' "$(cat "$CALLS")" 'one /compact through the backend submit primitive'
  pass 'due primary is compacted once'
}

test_opt_in_absent_does_nothing() {
  reset
  rm -f "$CONFIG/warm-compact"
  assert_equals off "$(primary 99999 0)" 'no opt-in file means off'
  assert_equals 0 "$(submits)" 'nothing typed without the opt-in'
  pass 'opt-in absent guard'
}

test_busy_agent_is_never_typed_into() {
  reset
  BUSY=busy
  assert_equals busy "$(primary 2700 0)" 'a busy agent is held back'
  BUSY=unknown
  assert_equals busy "$(primary 2700 0)" 'an unproven agent state is held back'
  assert_equals 0 "$(submits)" 'nothing typed into a busy agent'
  pass 'busy agent guard'
}

test_non_empty_composer_is_never_typed_into() {
  reset
  for COMPOSER in pending pending-unproven unknown; do
    assert_equals composer "$(primary 2700 0)" "composer $COMPOSER is held back"
  done
  assert_equals 0 "$(submits)" 'nothing typed over a composer that is not provably empty'
  pass 'composer guard'
}

test_small_context_is_not_compacted() {
  reset
  transcript "$TMP_ROOT/t.jsonl" 10 40000 5000
  assert_equals small "$(primary 2700 0)" 'a context below the threshold is held back'
  assert_equals small "$(fm_warm_compact_verdict "$CONFIG" 2700 '' 0)" 'an unreadable context is held back'
  assert_equals 0 "$(submits)" 'nothing typed below the threshold'
  pass 'threshold guard'
}

test_young_session_is_not_compacted() {
  reset
  assert_equals young "$(primary 2699 0)" 'a session idle for less than the window is held back'
  assert_equals 0 "$(submits)" 'nothing typed before the idle window'
  pass 'idle window guard'
}

test_one_compaction_per_idle_episode() {
  reset
  assert_equals episode "$(primary 99999 1)" 'a session already compacted this episode is held back'
  assert_equals 0 "$(submits)" 'nothing typed twice in one episode'
  pass 'episode guard'
}

test_failed_submit_is_reported() {
  reset
  SUBMIT_VERDICT=send-failed
  assert_equals failed "$(primary 2700 0)" 'an unconfirmed submit is a failure the caller marks'
  pass 'failed submit'
}

test_config_tunables() {
  reset
  printf '# tuned\nidle-seconds=60\nmin-context-tokens=1000\nbad=line\nidle-seconds=abc\n' > "$CONFIG/warm-compact"
  transcript "$TMP_ROOT/t.jsonl" 1 1000 0
  assert_equals sent "$(primary 60 0)" 'the home tunables apply'
  assert_equals young "$(primary 59 0)" 'the tuned window applies'
  pass 'config tunables'
}

decide() {  # enabled idle tokens compacted idle_min deadline tokens_min busy composer account dispatches auto
  fm_warm_compact_decide "$@"
}

test_empty_opt_in_uses_cache_ttl_defaults() {
  reset
  printf '' > "$CONFIG/warm-compact"
  assert_equals young "$(fm_warm_compact_verdict "$CONFIG" 3239 200000 0)" 'idle below 90 percent of a 1h cache is not due'
  assert_equals due "$(fm_warm_compact_verdict "$CONFIG" 3240 200000 0)" 'idle at 90 percent of a 1h cache is due'
  assert_equals due "$(fm_warm_compact_verdict "$CONFIG" 3480 200000 0)" 'idle at 58 minutes of a 1h cache is due'
  assert_equals deadline "$(fm_warm_compact_verdict "$CONFIG" 3481 200000 0)" 'idle past 58 minutes of a 1h cache is not due'
  assert_equals small "$(fm_warm_compact_verdict "$CONFIG" 3240 199999 0)" 'context below 200000 is not due'
  assert_equals due "$(fm_warm_compact_verdict "$CONFIG" 3240 200000 0)" 'context at 200000 is due'
  pass 'empty opt-in file uses prompt-cache ttl defaults'
}

test_unreadable_idle_is_not_due() {
  reset
  assert_equals $'not-due\tstale' "$(decide 1 '' 200000 0 3240 3480 200000 idle empty match 0 on)" 'empty idle is stale'
  assert_equals $'not-due\tstale' "$(decide 1 abc 200000 0 3240 3480 200000 idle empty match 0 on)" 'non-numeric idle is stale'
  assert_equals stale "$(fm_warm_compact_verdict "$CONFIG" '' 95010 0)" 'the verdict word for unreadable idle is stale'
  pass 'unreadable idle is not due'
}

test_deadline_window_is_not_due() {
  reset
  printf '' > "$CONFIG/warm-compact"
  transcript "$TMP_ROOT/t.jsonl" 100000 100000 0
  assert_equals deadline "$(fm_warm_compact_verdict "$CONFIG" 3481 200000 0)" 'idle past the deadline is not due'
  assert_equals due "$(fm_warm_compact_verdict "$CONFIG" 3240 200000 0)" 'idle at 90 percent of ttl is due'
  assert_equals due "$(fm_warm_compact_verdict "$CONFIG" 3480 200000 0)" 'idle at the deadline is still due'
  pass 'deadline window'
}

test_busy_and_unknown_agent_are_blocked() {
  reset
  assert_equals $'blocked\tbusy' "$(decide 1 3240 200000 0 3240 3480 200000 busy empty match 0 on)" 'a busy agent is blocked'
  assert_equals $'blocked\tbusy' "$(decide 1 3240 200000 0 3240 3480 200000 unknown empty match 0 on)" 'an unknown agent state is blocked'
  pass 'busy and unknown agent'
}

test_queued_composer_is_blocked() {
  reset
  for composer in pending pending-unproven unknown; do
    assert_equals $'blocked\tcomposer' "$(decide 1 3240 200000 0 3240 3480 200000 idle "$composer" match 0 on)" "composer $composer is blocked"
  done
  pass 'queued composer is blocked'
}

test_account_mismatch_and_unreadable_pin_are_blocked() {
  reset
  assert_equals $'blocked\taccount' "$(decide 1 3240 200000 0 3240 3480 200000 idle empty mismatch 0 on)" 'a mismatched account is blocked'
  assert_equals $'blocked\taccount' "$(decide 1 3240 200000 0 3240 3480 200000 idle empty unreadable 0 on)" 'an unreadable pin is blocked'
  assert_equals $'blocked\taccount-unknown' "$(decide 1 3240 200000 0 3240 3480 200000 idle empty unknown 0 on)" 'an unknown launched account is blocked'
  acct=$TMP_ROOT/acct
  mkdir -p "$acct/projects/p"
  transcript "$acct/projects/p/s.jsonl" 100000 100000 0
  printf '%s\n' "$acct" > "$CONFIG/claude-account"
  CLAUDE_CONFIG_DIR=/tmp/cron-wrong
  assert_equals match "$(fm_warm_compact_account_match "$CONFIG" claude "$acct/projects/p/s.jsonl")" 'the launched transcript root matches the pin'
  printf '%s\n' "$TMP_ROOT/other-acct" > "$CONFIG/claude-account"
  assert_equals mismatch "$(fm_warm_compact_account_match "$CONFIG" claude "$acct/projects/p/s.jsonl")" 'a different launched root is a mismatch'
  assert_equals match "$(fm_warm_compact_account_match "$CONFIG" codex "$acct/projects/p/s.jsonl")" 'a non-Claude harness skips the pin'
  assert_equals unknown "$(fm_warm_compact_account_match "$CONFIG" claude "$TMP_ROOT/t.jsonl")" 'a transcript with no Claude root is unknown'
  rm -f "$CONFIG/claude-account"
  mkdir "$CONFIG/claude-account"
  assert_equals unreadable "$(fm_warm_compact_account_match "$CONFIG" claude "$acct/projects/p/s.jsonl")" 'a pin that is not a file is unreadable'
  rmdir "$CONFIG/claude-account"
  unset CLAUDE_CONFIG_DIR
  pass 'account match'
}

test_open_dispatch_is_blocked() {
  reset
  assert_equals $'blocked\tdispatches' "$(decide 1 3240 200000 0 3240 3480 200000 idle empty match 1 on)" 'an open dispatch is blocked'
  printf '2026-01-01T00:00:00Z\t1\treceived\tgoal-1\tsummary=ask\n' > "$STATE/dispatch-log.tsv"
  assert_equals 1 "$(fm_warm_compact_dispatches_open "$STATE")" 'a received goal is open'
  printf '2026-01-01T00:01:00Z\t2\tdispatched\tgoal-1\ttask=fm-1\n' >> "$STATE/dispatch-log.tsv"
  assert_equals 0 "$(fm_warm_compact_dispatches_open "$STATE")" 'a dispatched goal is not open'
  mkdir -p "$STATE/ship-1"
  printf 'id=ship-1\n' > "$STATE/ship-1.meta"
  assert_equals 0 "$(fm_warm_compact_dispatches_open "$STATE")" 'an in-flight task record is not an open dispatch'
  pass 'open dispatch-log goals block, in-flight tasks do not'
}

test_inverted_window_is_not_due() {
  reset
  printf 'idle-seconds=3480\ndeadline-seconds=3240\nmin-context-tokens=1000\n' > "$CONFIG/warm-compact"
  err=$TMP_ROOT/window.err
  fm_warm_compact_config "$CONFIG" >"$TMP_ROOT/window.out" 2>"$err" || fail 'inverted window still parses as opt-in'
  grep -q 'idle-seconds=3480' "$err" || fail "warn did not name idle-seconds: $(cat "$err")"
  grep -q 'deadline-seconds=3240' "$err" || fail "warn did not name deadline-seconds: $(cat "$err")"
  assert_equals window "$(fm_warm_compact_verdict "$CONFIG" 3300 200000 0 2>"$err")" 'an inverted window is not due'
  assert_equals $'not-due\twindow' "$(decide 1 3300 200000 0 3480 3240 200000 idle empty match 0 on)" 'decide does not clamp an inverted window'
  pass 'inverted idle/deadline window'
}

test_disabled_auto_compact_is_blocked() {
  reset
  assert_equals $'blocked\tdisabled' "$(decide 1 3240 200000 0 3240 3480 200000 idle empty match 0 off)" 'auto-compact off is blocked'
  printf 'auto-compact=off\nidle-seconds=60\nmin-context-tokens=1000\ndeadline-seconds=99999\n' > "$CONFIG/warm-compact"
  transcript "$TMP_ROOT/t.jsonl" 1 1000 0
  assert_equals disabled "$(primary 60 0)" 'the primary does not type when auto-compact is off'
  assert_equals 0 "$(submits)" 'nothing typed when auto-compact is off'
  pass 'disabled auto-compact'
}

test_opt_in_absent_decide_is_not_due() {
  reset
  assert_equals $'not-due\toff' "$(decide 0 99999 999999 0 1 99999 1 idle empty match 0 on)" 'disabled gate is not due'
  pass 'disabled gate'
}

cli() {  # extra args
  FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_CONFIG_OVERRIDE="$CONFIG" \
    FM_TEST_SEAM=1 FM_WARM_COMPACT_AUTHORIZED=1 FM_WARM_COMPACT_TRANSCRIPT="$TMP_ROOT/t.jsonl" \
    FM_WARM_COMPACT_IDLE_SECONDS=3300 FM_WARM_COMPACT_BUSY=idle FM_WARM_COMPACT_COMPOSER=empty \
    FM_WARM_COMPACT_LEDGER="$TMP_ROOT/fakebin/fm-ledger.sh" \
    FM_WARM_COMPACT_LAUNCH="$TMP_ROOT/fakebin/fm-handoff-launch.sh" \
    FM_WARM_COMPACT_RELAUNCH="$TMP_ROOT/fakebin/fm-handoff-relaunch.sh" \
    "$ROOT/bin/fm-warm-compact.sh" "$@"
}

install_handoff_stubs() {
  mkdir -p "$TMP_ROOT/fakebin" "$FM_HOME/data/handoffs"
  cat > "$TMP_ROOT/fakebin/fm-ledger.sh" <<'SH'
#!/usr/bin/env bash
printf 'ledger %s\n' "$*" >> "$FM_WARM_COMPACT_STUB_LOG"
doc=
while [ $# -gt 0 ]; do
  case "$1" in
    --doc) doc=$2; shift 2 ;;
    *) shift ;;
  esac
done
[ -n "$doc" ] || exit 1
printf 'handoff\n' > "$doc"
exit 0
SH
  cat > "$TMP_ROOT/fakebin/fm-handoff-launch.sh" <<'SH'
#!/usr/bin/env bash
printf 'launch %s\n' "$*" >> "$FM_WARM_COMPACT_STUB_LOG"
exit 0
SH
  cat > "$TMP_ROOT/fakebin/fm-handoff-relaunch.sh" <<'SH'
#!/usr/bin/env bash
printf 'relaunch %s\n' "$*" >> "$FM_WARM_COMPACT_STUB_LOG"
exit 0
SH
  chmod +x "$TMP_ROOT/fakebin"/fm-ledger.sh "$TMP_ROOT/fakebin"/fm-handoff-launch.sh "$TMP_ROOT/fakebin"/fm-handoff-relaunch.sh
}

test_dry_run_prints_due_and_does_not_act() {
  reset
  printf '' > "$CONFIG/warm-compact"
  transcript "$TMP_ROOT/t.jsonl" 100000 100000 0
  install_handoff_stubs
  : > "$TMP_ROOT/stub.log"
  out=$(FM_WARM_COMPACT_STUB_LOG="$TMP_ROOT/stub.log" cli --dry-run --host captain --harness claude)
  assert_equals 'warm-compact host=captain decision=due reason=idle-window action=compact result=dry-run' "$out" 'dry-run names due compact'
  assert_equals 0 "$(submits)" 'dry-run does not type /compact'
  [ ! -s "$TMP_ROOT/stub.log" ] || fail "dry-run wrote a handoff: $(cat "$TMP_ROOT/stub.log")"
  pass 'dry-run prints the decision and does not act'
}

test_dry_run_off_prints_not_due() {
  reset
  rm -f "$CONFIG/warm-compact"
  out=$(cli --dry-run --host captain --harness claude)
  assert_equals 'warm-compact host=captain decision=not-due reason=off action=none' "$out" 'absent config is not due'
  assert_equals 0 "$(submits)" 'absent config types nothing'
  pass 'dry-run off'
}

test_non_native_harness_writes_handoff_and_launches() {
  reset
  printf '' > "$CONFIG/warm-compact"
  transcript "$TMP_ROOT/t.jsonl" 100000 100000 0
  install_handoff_stubs
  : > "$TMP_ROOT/stub.log"
  out=$(FM_WARM_COMPACT_STUB_LOG="$TMP_ROOT/stub.log" FM_HOME="$FM_HOME" cli --host captain --harness codex)
  assert_equals 'warm-compact host=captain decision=due reason=idle-window action=handoff result=launched' "$out" 'codex falls back to handoff'
  grep -q 'handoff --doc' "$TMP_ROOT/stub.log" || fail "ledger was not asked to write a handoff: $(cat "$TMP_ROOT/stub.log")"
  grep -q 'launch --reason idle-compact' "$TMP_ROOT/stub.log" || fail "successor was not launched: $(cat "$TMP_ROOT/stub.log")"
  assert_equals 0 "$(submits)" 'a non-native harness does not type /compact'
  pass 'non-native harness handoff plus launch'
}

test_secondmate_requests_relaunch() {
  reset
  printf '' > "$CONFIG/warm-compact"
  transcript "$TMP_ROOT/t.jsonl" 100000 100000 0
  install_handoff_stubs
  : > "$TMP_ROOT/stub.log"
  out=$(FM_WARM_COMPACT_STUB_LOG="$TMP_ROOT/stub.log" FM_HOME="$FM_HOME" cli --host secondmate --harness codex)
  assert_equals 'warm-compact host=secondmate decision=due reason=idle-window action=handoff result=requested' "$out" 'a second mate without native compact requests relaunch'
  grep -q 'relaunch request' "$TMP_ROOT/stub.log" || fail "relaunch was not requested: $(cat "$TMP_ROOT/stub.log")"
  grep -q 'launch --reason' "$TMP_ROOT/stub.log" && fail "a second mate must not launch its own successor: $(cat "$TMP_ROOT/stub.log")"
  pass 'second mate handoff plus relaunch request'
}

test_dry_run_handoff_does_not_write() {
  reset
  printf '' > "$CONFIG/warm-compact"
  transcript "$TMP_ROOT/t.jsonl" 100000 100000 0
  install_handoff_stubs
  : > "$TMP_ROOT/stub.log"
  out=$(FM_WARM_COMPACT_STUB_LOG="$TMP_ROOT/stub.log" cli --dry-run --host captain --harness codex)
  assert_equals 'warm-compact host=captain decision=due reason=idle-window action=handoff result=dry-run' "$out" 'dry-run names due handoff'
  [ ! -s "$TMP_ROOT/stub.log" ] || fail "dry-run handoff wrote: $(cat "$TMP_ROOT/stub.log")"
  pass 'dry-run handoff does not write'
}

test_unknown_harness_does_not_handoff() {
  reset
  printf '' > "$CONFIG/warm-compact"
  transcript "$TMP_ROOT/t.jsonl" 100000 100000 0
  install_handoff_stubs
  : > "$TMP_ROOT/stub.log"
  out=$(FM_WARM_COMPACT_STUB_LOG="$TMP_ROOT/stub.log" cli --host captain)
  assert_equals 'warm-compact host=captain decision=blocked reason=harness-unknown action=none' "$out" 'a missing lock is blocked'
  [ ! -s "$TMP_ROOT/stub.log" ] || fail "a missing lock wrote a handoff: $(cat "$TMP_ROOT/stub.log")"
  sleep 30 &
  sleeper=$!
  printf '%s\n' "$sleeper" > "$STATE/.lock"
  : > "$TMP_ROOT/stub.log"
  out=$(FM_WARM_COMPACT_STUB_LOG="$TMP_ROOT/stub.log" cli --host captain)
  kill "$sleeper" 2>/dev/null || true
  wait "$sleeper" 2>/dev/null || true
  assert_equals 'warm-compact host=captain decision=blocked reason=harness-unknown action=none' "$out" 'a non-harness lock pid is blocked'
  [ ! -s "$TMP_ROOT/stub.log" ] || fail "a non-harness lock wrote a handoff: $(cat "$TMP_ROOT/stub.log")"
  pass 'unknown harness does not hand off'
}

test_second_run_in_the_same_episode_is_a_noop() {
  reset
  printf '' > "$CONFIG/warm-compact"
  transcript "$TMP_ROOT/t.jsonl" 100000 100000 0 2026-01-01T00:00:00Z
  install_handoff_stubs
  : > "$TMP_ROOT/stub.log"
  out=$(FM_WARM_COMPACT_STUB_LOG="$TMP_ROOT/stub.log" cli --host captain --harness codex)
  assert_equals 'warm-compact host=captain decision=due reason=idle-window action=handoff result=launched' "$out" 'the first run hands off'
  out=$(FM_WARM_COMPACT_STUB_LOG="$TMP_ROOT/stub.log" cli --host captain --harness codex)
  assert_equals 'warm-compact host=captain decision=not-due reason=episode action=none' "$out" 'the second run in the same episode is a no-op'
  assert_equals 1 "$(grep -c '^ledger ' "$TMP_ROOT/stub.log" || true)" 'one handoff document'
  assert_equals 1 "$(grep -c '^launch ' "$TMP_ROOT/stub.log" || true)" 'one successor launch'
  pass 'one handoff per idle episode'
}

test_unauthorized_caller_writes_no_handoff() {
  reset
  printf '' > "$CONFIG/warm-compact"
  transcript "$TMP_ROOT/t.jsonl" 100000 100000 0
  mkdir -p "$FM_HOME/data/handoffs" "$FM_HOME/data/orders" "$STATE"
  : > "$TMP_ROOT/stub.log"
  out=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_CONFIG_OVERRIDE="$CONFIG" \
    FM_TEST_SEAM=1 FM_WARM_COMPACT_AUTHORIZED=0 FM_WARM_COMPACT_TRANSCRIPT="$TMP_ROOT/t.jsonl" \
    FM_WARM_COMPACT_IDLE_SECONDS=3300 FM_WARM_COMPACT_BUSY=idle FM_WARM_COMPACT_COMPOSER=empty \
    "$ROOT/bin/fm-warm-compact.sh" --host captain --harness codex)
  assert_equals 'warm-compact host=captain decision=blocked reason=unauthorized action=none' "$out" 'an unauthorized caller is blocked'
  docs=$(find "$FM_HOME/data/handoffs" -type f ! -name '.*' 2>/dev/null | wc -l | tr -d ' ')
  [ "$docs" = 0 ] || fail "unauthorized caller wrote a handoff document: $(ls "$FM_HOME/data/handoffs")"
  [ ! -e "$STATE/.order-handoff" ] || fail 'unauthorized caller wrote an order handoff record'
  pass 'unauthorized caller writes no handoff'
}

test_cron_env_does_not_decide_account_match() {
  reset
  acct=$TMP_ROOT/cron-acct
  mkdir -p "$acct/projects/p"
  printf '' > "$CONFIG/warm-compact"
  transcript "$acct/projects/p/s.jsonl" 100000 100000 0
  printf '%s\n' "$acct" > "$CONFIG/claude-account"
  install_handoff_stubs
  : > "$TMP_ROOT/stub.log"
  out=$(CLAUDE_CONFIG_DIR=/tmp/cron-wrong FM_WARM_COMPACT_STUB_LOG="$TMP_ROOT/stub.log" \
    FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_CONFIG_OVERRIDE="$CONFIG" \
    FM_TEST_SEAM=1 FM_WARM_COMPACT_AUTHORIZED=1 FM_WARM_COMPACT_TRANSCRIPT="$acct/projects/p/s.jsonl" \
    FM_WARM_COMPACT_IDLE_SECONDS=3300 FM_WARM_COMPACT_BUSY=idle FM_WARM_COMPACT_COMPOSER=empty \
    FM_WARM_COMPACT_LEDGER="$TMP_ROOT/fakebin/fm-ledger.sh" \
    FM_WARM_COMPACT_LAUNCH="$TMP_ROOT/fakebin/fm-handoff-launch.sh" \
    FM_WARM_COMPACT_RELAUNCH="$TMP_ROOT/fakebin/fm-handoff-relaunch.sh" \
    "$ROOT/bin/fm-warm-compact.sh" --host captain --harness claude --dry-run)
  assert_equals 'warm-compact host=captain decision=due reason=idle-window action=compact result=dry-run' "$out" \
    'a cron CLAUDE_CONFIG_DIR does not mismatch a matching launched account'
  pass 'cron env does not decide account match'
}

test_engine_without_dry_run_is_check_only() {
  reset
  printf '' > "$CONFIG/warm-compact"
  transcript "$TMP_ROOT/t.jsonl" 100000 100000 0
  printf 'session=sess-1\nended=1\n' > "$STATE/.supervision-host-engine"
  out=$(FM_WARM_COMPACT_NOW=3301 cli --host engine)
  assert_equals 'warm-compact host=engine decision=due reason=idle-window action=none' "$out" \
    'engine without --dry-run does not claim a dry-run compact'
  assert_equals 0 "$(submits)" 'engine CLI types nothing'
  pass 'engine CLI is check-only'
}

STUB="$TMP_ROOT/claude-stub"
cat > "$STUB" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$FM_TEST_ENGINE_ARGS"
printf '{"type":"result","subtype":"success","is_error":false,"total_cost_usd":0.01,"num_turns":0,"usage":{"input_tokens":0,"cache_read_input_tokens":0,"cache_creation_input_tokens":0,"output_tokens":0}}'
SH
chmod +x "$STUB"

engine() {  # <idle> <compacted>
  FM_SUPERVISION_ENGINE_CLAUDE_BIN=$STUB FM_TEST_ENGINE_ARGS="$TMP_ROOT/engine-args" CLAUDE_CONFIG_DIR="$TMP_ROOT/claude" \
    fm_warm_compact_engine "$CONFIG" "$1" sess-1 claude sonnet "$TMP_ROOT/prompt" "$2"
}

test_engine_conversation_is_compacted_by_resume() {
  reset
  mkdir -p "$TMP_ROOT/claude/projects/p"
  : > "$TMP_ROOT/prompt"
  transcript "$TMP_ROOT/claude/projects/p/sess-1.jsonl" 10 90000 5000
  rm -f "$TMP_ROOT/engine-args"
  assert_equals compacted "$(engine 2700 0)" 'a due engine conversation is compacted'
  assert_contains "$(cat "$TMP_ROOT/engine-args")" '/compact' 'the engine turn carries /compact'
  assert_contains "$(cat "$TMP_ROOT/engine-args")" 'sess-1' 'the engine turn resumes the recorded conversation'
  for verdict in "episode:2700:1" "young:100:0"; do
    rm -f "$TMP_ROOT/engine-args"
    IFS=: read -r want idle was_done <<< "$verdict"
    assert_equals "$want" "$(engine "$idle" "$was_done")" "engine guard $want"
    assert_absent "$TMP_ROOT/engine-args" "no engine turn for guard $want"
  done
  rm -f "$CONFIG/warm-compact" "$TMP_ROOT/engine-args"
  assert_equals off "$(engine 99999 0)" 'engine compaction needs the opt-in'
  assert_absent "$TMP_ROOT/engine-args" 'no engine turn without the opt-in'
  pass 'engine conversation compaction'
}

test_context_size_is_the_last_request
test_due_primary_gets_one_compact_through_the_backend_primitive
test_opt_in_absent_does_nothing
test_busy_agent_is_never_typed_into
test_non_empty_composer_is_never_typed_into
test_small_context_is_not_compacted
test_young_session_is_not_compacted
test_one_compaction_per_idle_episode
test_failed_submit_is_reported
test_config_tunables
test_empty_opt_in_uses_cache_ttl_defaults
test_unreadable_idle_is_not_due
test_deadline_window_is_not_due
test_busy_and_unknown_agent_are_blocked
test_queued_composer_is_blocked
test_account_mismatch_and_unreadable_pin_are_blocked
test_open_dispatch_is_blocked
test_disabled_auto_compact_is_blocked
test_opt_in_absent_decide_is_not_due
test_dry_run_prints_due_and_does_not_act
test_dry_run_off_prints_not_due
test_non_native_harness_writes_handoff_and_launches
test_secondmate_requests_relaunch
test_dry_run_handoff_does_not_write
test_unknown_harness_does_not_handoff
test_second_run_in_the_same_episode_is_a_noop
test_unauthorized_caller_writes_no_handoff
test_cron_env_does_not_decide_account_match
test_inverted_window_is_not_due
test_engine_without_dry_run_is_check_only
test_engine_conversation_is_compacted_by_resume
