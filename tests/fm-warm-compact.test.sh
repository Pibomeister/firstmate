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
WAIT_LIMIT=1500

mv() {
  local arg pid
  command mv "$@" || return $?
  [ -n "${FM_WARM_COMPACT_MV_GATE:-}" ] || return 0
  for arg in "$@"; do
    case "$arg" in
      *.warm-compact-act.lock.stale.*)
        pid=$(cat "$arg/pid" 2>/dev/null || true)
        case "$pid" in
          '' | *[!0-9]*) continue ;;
        esac
        kill -0 "$pid" 2>/dev/null || continue
        mkdir -p "$FM_WARM_COMPACT_MV_GATE"
        : > "$FM_WARM_COMPACT_MV_GATE/moved.${BASHPID:-$$}"
        while [ ! -e "$FM_WARM_COMPACT_MV_GATE/go" ]; do
          sleep 0.02
        done
        return 0
        ;;
    esac
  done
  return 0
}
fm_backend_busy_state() { printf '%s' "$BUSY"; }
fm_backend_composer_state() { printf '%s' "$COMPOSER"; }
fm_backend_send_text_submit() {
  if [ -n "${FM_WARM_COMPACT_SUBMIT_GATE:-}" ]; then
    mkdir -p "$FM_WARM_COMPACT_SUBMIT_GATE"
    : > "$FM_WARM_COMPACT_SUBMIT_GATE/inside.${BASHPID:-$$}"
    while [ ! -e "$FM_WARM_COMPACT_SUBMIT_GATE/go" ]; do
      sleep 0.02
    done
  fi
  printf 'submit %s %s\n' "$1 $2" "$3" >> "$CALLS"
  printf '%s' "$SUBMIT_VERDICT"
}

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
  unset CLAUDE_CONFIG_DIR FM_WARM_COMPACT_LOCK_HARNESS FM_WARM_COMPACT_AUTHORIZED
  unset FM_WARM_COMPACT_IDLE_SECONDS FM_WARM_COMPACT_ACT_LOCK_GATE FM_WARM_COMPACT_NOW FM_TEST_SEAM
  unset FM_WARM_COMPACT_SUBMIT_GATE FM_WARM_COMPACT_MV_GATE
  rm -f "$CONFIG/claude-account" "$STATE/dispatch-log.tsv" "$STATE/.warm-compact-episode" "$STATE/.lock"
  rm -f "$FM_HOME/.fm-secondmate-home"
  rm -rf "$STATE/.warm-compact-act.lock" "$STATE/.warm-compact-act.lock.takeover"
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

decide() {  # enabled idle tokens compacted idle_min deadline tokens_min busy composer dispatches auto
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
  assert_equals $'not-due\tstale' "$(decide 1 '' 200000 0 3240 3480 200000 idle empty 0 on)" 'empty idle is stale'
  assert_equals $'not-due\tstale' "$(decide 1 abc 200000 0 3240 3480 200000 idle empty 0 on)" 'non-numeric idle is stale'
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
  assert_equals $'blocked\tbusy' "$(decide 1 3240 200000 0 3240 3480 200000 busy empty 0 on)" 'a busy agent is blocked'
  assert_equals $'blocked\tbusy' "$(decide 1 3240 200000 0 3240 3480 200000 unknown empty 0 on)" 'an unknown agent state is blocked'
  pass 'busy and unknown agent'
}

test_queued_composer_is_blocked() {
  reset
  for composer in pending pending-unproven unknown; do
    assert_equals $'blocked\tcomposer' "$(decide 1 3240 200000 0 3240 3480 200000 idle "$composer" 0 on)" "composer $composer is blocked"
  done
  pass 'queued composer is blocked'
}

test_worker_pin_does_not_block_park_compact() {
  reset
  printf '%s\n' "$TMP_ROOT/other-acct" > "$CONFIG/claude-account"
  assert_equals sent "$(primary 2700 0)" 'a worker pin on a different account still compact on the park path'
  assert_equals 'submit herdr sess:pane /compact' "$(cat "$CALLS")" 'the park path types /compact despite the worker pin'
  pass 'worker pin does not block Stop-park compact'
}

test_open_dispatch_is_blocked() {
  reset
  assert_equals $'blocked\tdispatches' "$(decide 1 3240 200000 0 3240 3480 200000 idle empty 1 on)" 'an open dispatch is blocked'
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
  : > "$err"
  fm_warm_compact_config "$CONFIG" >"$TMP_ROOT/window.out" 2>"$err" || fail 'inverted window still parses as opt-in'
  [ ! -s "$err" ] || fail "config printed on stderr: $(cat "$err")"
  : > "$err"
  assert_equals window "$(fm_warm_compact_verdict "$CONFIG" 3300 200000 0 2>"$err")" 'an inverted window is not due'
  [ ! -s "$err" ] || fail "verdict printed on stderr: $(cat "$err")"
  : > "$err"
  assert_equals window "$(primary 3300 0 2>"$err")" 'the park path is not due on an inverted window'
  [ ! -s "$err" ] || fail "park path printed on stderr: $(cat "$err")"
  assert_equals 0 "$(submits)" 'an inverted window types nothing'
  assert_equals $'not-due\twindow' "$(decide 1 3300 200000 0 3480 3240 200000 idle empty 0 on)" 'decide does not clamp an inverted window'
  transcript "$TMP_ROOT/t.jsonl" 100000 100000 0
  out=$(cli --dry-run --host captain --harness claude 2>"$err")
  grep -q 'idle-seconds=3480' "$err" || fail "CLI warn did not name idle-seconds: $(cat "$err")"
  grep -q 'deadline-seconds=3240' "$err" || fail "CLI warn did not name deadline-seconds: $(cat "$err")"
  assert_equals 'warm-compact host=captain decision=not-due reason=window action=none' "$out" \
    'CLI --dry-run names the inverted window'
  : > "$err"
  out=$(cli --host captain --harness claude 2>"$err")
  grep -q 'idle-seconds=3480' "$err" || fail "live CLI warn did not name idle-seconds: $(cat "$err")"
  pass 'inverted idle/deadline window'
}

test_oversized_numeric_config_is_not_due() {
  reset
  huge=99999999999999999999999
  transcript "$TMP_ROOT/t.jsonl" 100000 150000 0
  printf 'min-context-tokens=%s\nidle-seconds=60\ndeadline-seconds=99999\n' "$huge" > "$CONFIG/warm-compact"
  assert_equals config "$(primary 3300 0)" 'an oversized min-context-tokens does not send'
  assert_equals 0 "$(submits)" 'an oversized min-context-tokens types nothing'
  printf 'idle-seconds=%s\nmin-context-tokens=1000\ndeadline-seconds=99999\n' "$huge" > "$CONFIG/warm-compact"
  assert_equals config "$(primary 3300 0)" 'an oversized idle-seconds does not send'
  assert_equals 0 "$(submits)" 'an oversized idle-seconds types nothing'
  printf 'deadline-seconds=%s\nidle-seconds=60\nmin-context-tokens=1000\n' "$huge" > "$CONFIG/warm-compact"
  assert_equals config "$(primary 3300 0)" 'an oversized deadline-seconds does not send'
  assert_equals 0 "$(submits)" 'an oversized deadline-seconds types nothing'
  printf 'min-context-tokens=%s\nauto-compact=on\nidle-seconds=60\ndeadline-seconds=99999\n' "$huge" > "$CONFIG/warm-compact"
  assert_equals config "$(primary 3300 0)" 'a later auto-compact=on does not reopen an oversized numeric gate'
  pass 'oversized numeric config is not due'
}

test_disabled_auto_compact_is_blocked() {
  reset
  assert_equals $'blocked\tdisabled' "$(decide 1 3240 200000 0 3240 3480 200000 idle empty 0 off)" 'auto-compact off is blocked'
  printf 'auto-compact=off\nidle-seconds=60\nmin-context-tokens=1000\ndeadline-seconds=99999\n' > "$CONFIG/warm-compact"
  transcript "$TMP_ROOT/t.jsonl" 1 1000 0
  assert_equals disabled "$(primary 60 0)" 'the primary does not type when auto-compact is off'
  assert_equals 0 "$(submits)" 'nothing typed when auto-compact is off'
  pass 'disabled auto-compact'
}

test_opt_in_absent_decide_is_not_due() {
  reset
  assert_equals $'not-due\toff' "$(decide 0 99999 999999 0 1 99999 1 idle empty 0 on)" 'disabled gate is not due'
  pass 'disabled gate'
}

cli() {  # extra args
  FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_CONFIG_OVERRIDE="$CONFIG" \
    FM_TEST_SEAM=1 FM_WARM_COMPACT_AUTHORIZED="${FM_WARM_COMPACT_AUTHORIZED:-1}" \
    FM_WARM_COMPACT_TRANSCRIPT="${FM_WARM_COMPACT_TRANSCRIPT:-$TMP_ROOT/t.jsonl}" \
    FM_WARM_COMPACT_IDLE_SECONDS=3300 FM_WARM_COMPACT_BUSY=idle FM_WARM_COMPACT_COMPOSER=empty \
    "$ROOT/bin/fm-warm-compact.sh" "$@"
}

cli_from_transcript() {  # <now>
  env -u FM_WARM_COMPACT_IDLE_SECONDS \
    FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_CONFIG_OVERRIDE="$CONFIG" \
    FM_TEST_SEAM=1 FM_WARM_COMPACT_AUTHORIZED="${FM_WARM_COMPACT_AUTHORIZED:-1}" \
    FM_WARM_COMPACT_TRANSCRIPT="${FM_WARM_COMPACT_TRANSCRIPT:-$TMP_ROOT/t.jsonl}" \
    FM_WARM_COMPACT_BUSY=idle FM_WARM_COMPACT_COMPOSER=empty \
    FM_WARM_COMPACT_NOW="$1" \
    "$ROOT/bin/fm-warm-compact.sh" --dry-run --host captain --harness claude
}

iso_epoch() {  # <iso-z>
  local s=$1
  s=${s%%.*}
  s=${s%Z}Z
  date -u -d "$s" +%s 2>/dev/null || date -u -j -f '%Y-%m-%dT%H:%M:%SZ' "$s" +%s
}

test_dry_run_prints_due_and_does_not_act() {
  reset
  printf '' > "$CONFIG/warm-compact"
  transcript "$TMP_ROOT/t.jsonl" 100000 100000 0
  out=$(cli --dry-run --host captain --harness claude)
  assert_equals 'warm-compact host=captain decision=due reason=idle-window action=compact result=dry-run' "$out" 'dry-run names due compact'
  assert_equals 0 "$(submits)" 'dry-run does not type /compact'
  [ ! -e "$STATE/.warm-compact-episode" ] || fail 'dry-run marked the episode'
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

test_unknown_harness_is_blocked() {
  reset
  printf '' > "$CONFIG/warm-compact"
  transcript "$TMP_ROOT/t.jsonl" 100000 100000 0
  out=$(cli --host captain)
  assert_equals 'warm-compact host=captain decision=blocked reason=harness-unknown action=none' "$out" 'a missing lock is blocked'
  [ ! -e "$STATE/.warm-compact-episode" ] || fail 'a missing lock marked the episode'
  sleep 30 &
  sleeper=$!
  printf '%s\n' "$sleeper" > "$STATE/.lock"
  out=$(cli --host captain)
  kill "$sleeper" 2>/dev/null || true
  wait "$sleeper" 2>/dev/null || true
  assert_equals 'warm-compact host=captain decision=blocked reason=harness-unknown action=none' "$out" 'a non-harness lock pid is blocked'
  [ ! -e "$STATE/.warm-compact-episode" ] || fail 'a non-harness lock marked the episode'
  pass 'unknown harness is blocked'
}

test_second_run_in_the_same_episode_is_a_noop() {
  reset
  printf '' > "$CONFIG/warm-compact"
  transcript "$TMP_ROOT/t.jsonl" 100000 100000 0 2026-01-01T00:00:00Z
  out=$(cli --host captain --harness claude)
  assert_equals 'warm-compact host=captain decision=due reason=idle-window action=compact result=failed' "$out" 'the first CLI run attempts compact'
  [ -f "$STATE/.warm-compact-episode" ] || fail 'the first run did not mark the episode'
  out=$(cli --host captain --harness claude)
  assert_equals 'warm-compact host=captain decision=not-due reason=episode action=none' "$out" 'the second run in the same episode is a no-op'
  pass 'one compact attempt per idle episode'
}

test_unauthorized_caller_does_not_type_or_mark() {
  reset
  printf '' > "$CONFIG/warm-compact"
  transcript "$TMP_ROOT/t.jsonl" 100000 100000 0
  out=$(FM_WARM_COMPACT_AUTHORIZED=0 cli --host captain --harness claude)
  assert_equals 'warm-compact host=captain decision=blocked reason=unauthorized action=none' "$out" 'an unauthorized caller is blocked'
  assert_equals 0 "$(submits)" 'an unauthorized caller types nothing'
  [ ! -e "$STATE/.warm-compact-episode" ] || fail 'an unauthorized caller marked the episode'
  pass 'unauthorized caller types nothing and does not mark'
}

test_host_secondmate_is_refused_outside_a_mate_home() {
  reset
  printf '' > "$CONFIG/warm-compact"
  transcript "$TMP_ROOT/t.jsonl" 100000 100000 0
  rc=0
  out=$(cli --host secondmate --harness claude --dry-run 2>"$TMP_ROOT/err") || rc=$?
  assert_equals 2 "$rc" '--host secondmate in a captain home exits 2'
  [ -z "$out" ] || fail "captain home wrote a decision for --host secondmate: $out"
  [ ! -e "$STATE/.warm-compact-episode" ] || fail '--host secondmate in a captain home marked the episode'
  pass '--host secondmate is refused outside a second-mate home'
}

test_secondmate_home_compacts_when_authorized() {
  reset
  printf '' > "$CONFIG/warm-compact"
  transcript "$TMP_ROOT/t.jsonl" 100000 100000 0
  printf 'mate-1\n' > "$FM_HOME/.fm-secondmate-home"
  out=$(cli --host secondmate --harness claude --dry-run)
  assert_equals 'warm-compact host=secondmate decision=due reason=idle-window action=compact result=dry-run' "$out" \
    'a marked second-mate home may compact'
  out=$(FM_WARM_COMPACT_AUTHORIZED=0 cli --host secondmate --harness claude)
  assert_equals 'warm-compact host=secondmate decision=blocked reason=unauthorized action=none' "$out" \
    'an unauthorized caller in a second-mate home is blocked'
  [ ! -e "$STATE/.warm-compact-episode" ] || fail 'an unauthorized second-mate caller marked the episode'
  pass 'second-mate host is authorized the same way'
}

test_harness_flag_fills_in_only_when_unknown() {
  reset
  printf '' > "$CONFIG/warm-compact"
  transcript "$TMP_ROOT/t.jsonl" 100000 100000 0
  out=$(FM_WARM_COMPACT_LOCK_HARNESS=unknown cli --dry-run --host captain --harness claude)
  assert_equals 'warm-compact host=captain decision=due reason=idle-window action=compact result=dry-run' "$out" \
    '--harness fills in when lock detection is unknown'
  out=$(FM_WARM_COMPACT_LOCK_HARNESS=claude cli --dry-run --host captain --harness claude)
  assert_equals 'warm-compact host=captain decision=due reason=idle-window action=compact result=dry-run' "$out" \
    'a matching --harness is accepted'
  out=$(FM_WARM_COMPACT_LOCK_HARNESS=claude cli --host captain --harness codex)
  assert_equals 'warm-compact host=captain decision=blocked reason=harness-mismatch action=none' "$out" \
    'a disagreeing --harness is blocked'
  [ ! -e "$STATE/.warm-compact-episode" ] || fail 'harness-mismatch marked the episode'
  pass '--harness fills in only when detection is unknown'
}

test_act_lock_rechecks_episode_and_ages_empty_pid() {
  reset
  transcript "$TMP_ROOT/t.jsonl" 10 90000 5000 2026-01-01T00:00:00Z
  stamp=$(fm_warm_compact_last_stamp "$TMP_ROOT/t.jsonl")
  fm_warm_compact_episode_mark "$STATE" "$stamp"
  assert_equals episode "$(fm_warm_compact_run_compact herdr sess:pane "$STATE" "$stamp")" \
    'after the lock, a marked episode does not type'
  assert_equals 0 "$(submits)" 'a post-lock episode recheck types nothing'
  rm -f "$STATE/.warm-compact-episode"
  mkdir "$STATE/.warm-compact-act.lock"
  assert_equals episode "$(primary 2700 0)" 'a fresh empty-pid lock is not taken over'
  assert_equals 0 "$(submits)" 'a young empty-pid lock types nothing'
  python3 -c 'import os,sys,time; p=sys.argv[1]; t=time.time()-10; os.utime(p,(t,t))' \
    "$STATE/.warm-compact-act.lock"
  assert_equals sent "$(primary 2700 0)" 'an old empty-pid lock is taken over'
  assert_equals 'submit herdr sess:pane /compact' "$(cat "$CALLS")" 'takeover of an old empty-pid lock types /compact'
  : > "$CALLS"
  rm -rf "$STATE/.warm-compact-act.lock" "$STATE/.warm-compact-episode"
  mkdir "$STATE/.warm-compact-act.lock"
  dead=65535
  while kill -0 "$dead" 2>/dev/null; do
    dead=$((dead - 1))
    [ "$dead" -gt 2 ] || fail 'could not find a dead pid for lock takeover'
  done
  printf '%s\n' "$dead" > "$STATE/.warm-compact-act.lock/pid"
  assert_equals sent "$(primary 2700 0)" 'a dead-pid lock is taken over at once'
  pass 'act lock rechecks episode and ages an empty pid'
}

test_live_pid_lock_is_not_taken_over() {
  reset
  mkdir "$STATE/.warm-compact-act.lock"
  sleep 60 &
  live=$!
  printf '%s\n' "$live" > "$STATE/.warm-compact-act.lock/pid"
  assert_equals locked "$(fm_warm_compact_run_compact herdr sess:pane "$STATE" 2026-01-01T00:00:00Z)" \
    'a live-pid lock is not taken over'
  assert_equals 0 "$(submits)" 'a live-pid lock types nothing'
  kill "$live" 2>/dev/null || true
  wait "$live" 2>/dev/null || true
  pass 'live-pid lock is not taken over'
}

dead_lock_pid() {
  local dead=65535
  while kill -0 "$dead" 2>/dev/null; do
    dead=$((dead - 1))
    [ "$dead" -gt 2 ] || fail 'could not find a dead pid'
  done
  printf '%s\n' "$dead"
}

wait_named() {  # <dir> <glob> <n> <msg>
  local dir=$1 glob=$2 n=$3 i=0
  mkdir -p "$dir"
  while [ "$(find "$dir" -maxdepth 1 -name "$glob" 2>/dev/null | wc -l | tr -d ' ')" -lt "$n" ]; do
    sleep 0.02
    i=$((i + 1))
    [ "$i" -lt "$WAIT_LIMIT" ] || fail "$4"
  done
}

wait_live_lock() {  # <dead-pid>
  local dead=$1 i=0 pid
  while :; do
    pid=$(cat "$STATE/.warm-compact-act.lock/pid" 2>/dev/null || true)
    case "$pid" in
      '' | *[!0-9]*) ;;
      *)
        if [ "$pid" != "$dead" ] && kill -0 "$pid" 2>/dev/null; then
          return 0
        fi
        ;;
    esac
    sleep 0.02
    i=$((i + 1))
    [ "$i" -lt "$WAIT_LIMIT" ] || fail 'the first racer did not take the lock'
  done
}

wait_moved_or_exit() {  # <pid> <mv-gate>
  local pid=$1 gate=$2 i=0
  mkdir -p "$gate"
  while kill -0 "$pid" 2>/dev/null; do
    if [ "$(find "$gate" -maxdepth 1 -name 'moved.*' 2>/dev/null | wc -l | tr -d ' ')" -ge 1 ]; then
      return 0
    fi
    sleep 0.02
    i=$((i + 1))
    [ "$i" -lt "$WAIT_LIMIT" ] || fail 'racer C did not finish or move the lock'
  done
  return 1
}

start_stale_racer() {  # <lock-gate> <submit-gate-or-empty> <outfile>
  local lock_gate=$1 submit_gate=$2 out=$3
  mkdir -p "$lock_gate"
  if [ -n "$submit_gate" ]; then
    mkdir -p "$submit_gate"
    FM_TEST_SEAM=1 FM_WARM_COMPACT_ACT_LOCK_GATE=$lock_gate \
      FM_WARM_COMPACT_SUBMIT_GATE=$submit_gate \
      fm_warm_compact_run_compact herdr sess:pane "$STATE" 2026-01-01T00:00:00Z >"$out" &
  else
    FM_TEST_SEAM=1 FM_WARM_COMPACT_ACT_LOCK_GATE=$lock_gate \
      fm_warm_compact_run_compact herdr sess:pane "$STATE" 2026-01-01T00:00:00Z >"$out" &
  fi
}

assert_winner_lock() {  # <pid>
  [ -d "$STATE/.warm-compact-act.lock" ] || fail 'the winner lock directory is gone'
  assert_equals "$1" "$(cat "$STATE/.warm-compact-act.lock/pid" 2>/dev/null || true)" \
    'the winner pid did not survive'
}

test_stale_takeover_second_racer_locked_during_submit() {
  reset
  mkdir "$STATE/.warm-compact-act.lock"
  dead=$(dead_lock_pid)
  printf '%s\n' "$dead" > "$STATE/.warm-compact-act.lock/pid"
  gate_a=$TMP_ROOT/act-lock-a
  gate_b=$TMP_ROOT/act-lock-b
  submit_a=$TMP_ROOT/submit-a
  rm -rf "$gate_a" "$gate_b" "$submit_a"
  start_stale_racer "$gate_a" "$submit_a" "$TMP_ROOT/lock-a.out"
  a=$!
  start_stale_racer "$gate_b" '' "$TMP_ROOT/lock-b.out"
  b=$!
  wait_named "$gate_a" 'ready.*' 1 'racer A did not reach its lock gate'
  wait_named "$gate_b" 'ready.*' 1 'racer B did not reach its lock gate'
  : > "$gate_a/go"
  wait_named "$submit_a" 'inside.*' 1 'racer A did not enter submit'
  winner=$(cat "$STATE/.warm-compact-act.lock/pid" 2>/dev/null || true)
  [ -n "$winner" ] || fail 'racer A did not write a lock pid before submit'
  : > "$gate_b/go"
  wait "$b" 2>/dev/null || true
  assert_equals locked "$(cat "$TMP_ROOT/lock-b.out")" 'the second racer is locked during submit'
  assert_equals 0 "$(submits)" 'the second racer typed nothing while the first was inside submit'
  assert_winner_lock "$winner"
  : > "$submit_a/go"
  wait "$a" 2>/dev/null || true
  assert_equals sent "$(cat "$TMP_ROOT/lock-a.out")" 'the first racer sent /compact'
  assert_equals 1 "$(submits)" 'two stale takeovers type /compact once when the second is released during submit'
  pass 'stale takeover second racer is locked during submit'
}

test_stale_takeover_second_racer_locked_after_mkdir() {
  reset
  mkdir "$STATE/.warm-compact-act.lock"
  dead=$(dead_lock_pid)
  printf '%s\n' "$dead" > "$STATE/.warm-compact-act.lock/pid"
  gate_a=$TMP_ROOT/act-lock-a
  gate_b=$TMP_ROOT/act-lock-b
  submit_a=$TMP_ROOT/submit-a
  rm -rf "$gate_a" "$gate_b" "$submit_a"
  start_stale_racer "$gate_a" "$submit_a" "$TMP_ROOT/lock-a.out"
  a=$!
  start_stale_racer "$gate_b" '' "$TMP_ROOT/lock-b.out"
  b=$!
  wait_named "$gate_a" 'ready.*' 1 'racer A did not reach its lock gate'
  wait_named "$gate_b" 'ready.*' 1 'racer B did not reach its lock gate'
  : > "$gate_a/go"
  wait_live_lock "$dead"
  winner=$(cat "$STATE/.warm-compact-act.lock/pid" 2>/dev/null || true)
  [ -n "$winner" ] || fail 'racer A did not write a lock pid after mkdir'
  : > "$gate_b/go"
  wait "$b" 2>/dev/null || true
  assert_equals locked "$(cat "$TMP_ROOT/lock-b.out")" 'the second racer is locked after mkdir'
  assert_equals 0 "$(submits)" 'the second racer typed nothing after the first mkdir'
  assert_winner_lock "$winner"
  : > "$submit_a/go"
  wait "$a" 2>/dev/null || true
  assert_equals sent "$(cat "$TMP_ROOT/lock-a.out")" 'the first racer sent /compact'
  assert_equals 1 "$(submits)" 'two stale takeovers type /compact once when the second is released after mkdir'
  pass 'stale takeover second racer is locked after mkdir'
}

test_loser_unlock_leaves_winner_lock() {
  reset
  mkdir "$STATE/.warm-compact-act.lock"
  dead=$(dead_lock_pid)
  printf '%s\n' "$dead" > "$STATE/.warm-compact-act.lock/pid"
  gate_a=$TMP_ROOT/act-lock-a
  gate_b=$TMP_ROOT/act-lock-b
  submit_a=$TMP_ROOT/submit-a
  rm -rf "$gate_a" "$gate_b" "$submit_a"
  start_stale_racer "$gate_a" "$submit_a" "$TMP_ROOT/lock-a.out"
  a=$!
  start_stale_racer "$gate_b" '' "$TMP_ROOT/lock-b.out"
  b=$!
  wait_named "$gate_a" 'ready.*' 1 'racer A did not reach its lock gate'
  wait_named "$gate_b" 'ready.*' 1 'racer B did not reach its lock gate'
  : > "$gate_a/go"
  wait_named "$submit_a" 'inside.*' 1 'racer A did not enter submit'
  winner=$(cat "$STATE/.warm-compact-act.lock/pid" 2>/dev/null || true)
  [ -n "$winner" ] || fail 'the winner lock was gone before the loser unlocked'
  : > "$gate_b/go"
  wait "$b" 2>/dev/null || true
  assert_equals locked "$(cat "$TMP_ROOT/lock-b.out")" 'the second racer is locked before a non-holder unlock'
  fm_warm_compact_act_unlock "$STATE"
  assert_winner_lock "$winner"
  : > "$submit_a/go"
  wait "$a" 2>/dev/null || true
  assert_equals sent "$(cat "$TMP_ROOT/lock-a.out")" 'the first racer still sent after a non-holder unlock'
  assert_equals 1 "$(submits)" 'a non-holder unlock did not let a second /compact through'
  pass 'loser unlock leaves the winner lock'
}

test_three_racer_stale_takeover_one_holder() {
  reset
  mkdir "$STATE/.warm-compact-act.lock"
  dead=$(dead_lock_pid)
  printf '%s\n' "$dead" > "$STATE/.warm-compact-act.lock/pid"
  gate_b=$TMP_ROOT/act-lock-b
  gate_c=$TMP_ROOT/act-lock-c
  submit_b=$TMP_ROOT/submit-b
  mv_gate=$TMP_ROOT/mv-gate
  rm -rf "$gate_b" "$gate_c" "$submit_b" "$mv_gate"
  export FM_WARM_COMPACT_MV_GATE=$mv_gate
  start_stale_racer "$gate_b" "$submit_b" "$TMP_ROOT/lock-b.out"
  b=$!
  start_stale_racer "$gate_c" '' "$TMP_ROOT/lock-c.out"
  c=$!
  wait_named "$gate_b" 'ready.*' 1 'racer B did not reach its lock gate'
  wait_named "$gate_c" 'ready.*' 1 'racer C did not reach its lock gate'
  : > "$gate_b/go"
  wait_named "$submit_b" 'inside.*' 1 'racer B did not enter submit'
  winner=$(cat "$STATE/.warm-compact-act.lock/pid" 2>/dev/null || true)
  [ -n "$winner" ] || fail 'racer B did not write a lock pid'
  export FM_WARM_COMPACT_MV_GATE=$mv_gate
  : > "$gate_c/go"
  if wait_moved_or_exit "$c" "$mv_gate"; then
    fm_warm_compact_run_compact herdr sess:pane "$STATE" 2026-01-01T00:00:00Z >"$TMP_ROOT/lock-e.out"
    : > "$mv_gate/go"
    wait "$c" 2>/dev/null || true
  else
    fm_warm_compact_run_compact herdr sess:pane "$STATE" 2026-01-01T00:00:00Z >"$TMP_ROOT/lock-e.out"
  fi
  unset FM_WARM_COMPACT_MV_GATE
  assert_equals locked "$(cat "$TMP_ROOT/lock-c.out")" 'racer C is locked'
  assert_equals locked "$(cat "$TMP_ROOT/lock-e.out")" 'racer E is locked'
  assert_equals 0 "$(submits)" 'neither C nor E typed while B was inside submit'
  assert_winner_lock "$winner"
  : > "$submit_b/go"
  wait "$b" 2>/dev/null || true
  assert_equals sent "$(cat "$TMP_ROOT/lock-b.out")" 'racer B sent /compact'
  assert_equals 1 "$(submits)" 'three racers type /compact once'
  pass 'three-racer stale takeover has one holder and one submit'
}

test_failed_submit_marks_the_episode() {
  reset
  SUBMIT_VERDICT=send-failed
  stamp=2026-01-01T00:00:00Z
  assert_equals failed "$(fm_warm_compact_run_compact herdr sess:pane "$STATE" "$stamp")" \
    'an unconfirmed submit is failed'
  assert_equals 1 "$(submits)" 'the failed submit typed /compact once'
  : > "$CALLS"
  assert_equals episode "$(fm_warm_compact_run_compact herdr sess:pane "$STATE" "$stamp")" \
    'a second run after a failed submit reports episode'
  assert_equals 0 "$(submits)" 'a second run after a failed submit types nothing'
  pass 'failed submit marks the episode'
}

test_unusable_numeric_only_keeps_defaults() {
  reset
  transcript "$TMP_ROOT/t.jsonl" 100000 100000 0
  for bad in 02700 0 08 abc; do
    printf 'idle-seconds=%s\n' "$bad" > "$CONFIG/warm-compact"
    assert_equals young "$(fm_warm_compact_verdict "$CONFIG" 2700 200000 0)" \
      "idle-seconds=$bad does not become due at 2700"
    assert_equals young "$(fm_warm_compact_verdict "$CONFIG" 3239 200000 0)" \
      "idle-seconds=$bad is young at 3239"
    assert_equals due "$(fm_warm_compact_verdict "$CONFIG" 3240 200000 0)" \
      "idle-seconds=$bad is due at 3240"
  done
  pass 'unusable numeric-only idle-seconds keeps the default window'
}

test_cache_ttl_only_derives_idle_and_deadline() {
  reset
  printf 'cache-ttl-seconds=7200\n' > "$CONFIG/warm-compact"
  transcript "$TMP_ROOT/t.jsonl" 100000 100000 0
  assert_equals young "$(fm_warm_compact_verdict "$CONFIG" 6479 200000 0)" 'idle below 90 percent of 7200 is not due'
  assert_equals due "$(fm_warm_compact_verdict "$CONFIG" 6480 200000 0)" 'idle at 90 percent of 7200 is due'
  assert_equals due "$(fm_warm_compact_verdict "$CONFIG" 6960 200000 0)" 'idle at 58 minutes of each 60 of 7200 is due'
  assert_equals deadline "$(fm_warm_compact_verdict "$CONFIG" 6961 200000 0)" 'idle past that deadline is not due'
  pass 'cache-ttl-seconds=7200 derives idle 6480 and deadline 6960'
}

test_cli_dry_run_idle_from_transcript() {
  reset
  printf '' > "$CONFIG/warm-compact"
  ts=2026-01-01T00:00:00Z
  frac=2026-01-01T00:00:00.250Z
  base=$(iso_epoch "$ts")
  due=$((base + 3240))
  young=$((base + 3239))
  transcript "$TMP_ROOT/t.jsonl" 100000 100000 0 "$ts"
  out=$(cli_from_transcript "$due")
  assert_equals 'warm-compact host=captain decision=due reason=idle-window action=compact result=dry-run' "$out" \
    'an ISO timestamp at idle-seconds is due'
  out=$(cli_from_transcript "$young")
  assert_equals 'warm-compact host=captain decision=not-due reason=young action=none' "$out" \
    'an ISO timestamp below idle-seconds is young'
  transcript "$TMP_ROOT/t.jsonl" 100000 100000 0 "$frac"
  out=$(cli_from_transcript "$due")
  assert_equals 'warm-compact host=captain decision=due reason=idle-window action=compact result=dry-run' "$out" \
    'a fractional-seconds timestamp at idle-seconds is due'
  {
    printf '{"type":"user","message":{"content":"hi"}}\n'
    printf '{"type":"assistant","message":{"usage":{"input_tokens":100000,"cache_read_input_tokens":100000,"cache_creation_input_tokens":0}}}\n'
    printf '{"type":"turn_ended","timestamp":"%s"}\n' "$ts"
  } > "$TMP_ROOT/t.jsonl"
  out=$(cli_from_transcript "$due")
  assert_equals 'warm-compact host=captain decision=due reason=idle-window action=compact result=dry-run' "$out" \
    'a turn_ended timestamp at idle-seconds is due'
  transcript "$TMP_ROOT/t.jsonl" 100000 100000 0
  out=$(cli_from_transcript "$due")
  assert_equals 'warm-compact host=captain decision=not-due reason=stale action=none' "$out" \
    'a missing timestamp is not due'
  assert_equals 0 "$(submits)" 'transcript idle dry-run types nothing'
  pass 'CLI --dry-run idle comes from the transcript'
}

test_non_claude_lock_with_leftover_transcript_is_not_due() {
  reset
  printf '' > "$CONFIG/warm-compact"
  transcript "$TMP_ROOT/t.jsonl" 100000 100000 0
  out=$(FM_WARM_COMPACT_LOCK_HARNESS=codex cli --host captain)
  assert_equals 'warm-compact host=captain decision=not-due reason=harness action=none' "$out" \
    'a non-Claude lock holder with a leftover Claude transcript is not due'
  [ ! -e "$STATE/.warm-compact-episode" ] || fail 'a non-Claude leftover marked the episode'
  pass 'non-Claude lock with leftover transcript is not due'
}

test_invalid_auto_compact_blocks_as_config() {
  reset
  assert_equals $'blocked\tconfig' "$(decide 1 3240 200000 0 3240 3480 200000 idle empty 0 maybe)" \
    'an auto-compact value other than on or off is blocked'
  assert_equals $'blocked\tdisabled' "$(decide 1 3240 200000 0 3240 3480 200000 idle empty 0 ' OFF ')" \
    'a folded auto-compact off is disabled'
  printf ' Auto-Compact = OFF \nidle-seconds=60\nmin-context-tokens=1000\ndeadline-seconds=99999\n' > "$CONFIG/warm-compact"
  transcript "$TMP_ROOT/t.jsonl" 1 1000 0
  assert_equals disabled "$(primary 60 0)" 'folded auto-compact off does not type'
  printf 'auto-compact=yes\nidle-seconds=60\nmin-context-tokens=1000\ndeadline-seconds=99999\n' > "$CONFIG/warm-compact"
  assert_equals config "$(primary 60 0)" 'an invalid auto-compact value does not type'
  assert_equals 0 "$(submits)" 'nothing typed for a config auto-compact error'
  printf ' Idle-Seconds = 60 \nmin-context-tokens=1000\ndeadline-seconds=99999\n' > "$CONFIG/warm-compact"
  assert_equals sent "$(primary 60 0)" 'trimmed numeric keys still apply'
  pass 'auto-compact is trimmed, folded, and on or off only'
}


test_engine_cli_is_check_only_both_ways() {
  reset
  printf '' > "$CONFIG/warm-compact"
  transcript "$TMP_ROOT/t.jsonl" 100000 100000 0
  printf 'session=sess-1\nended=1\n' > "$STATE/.supervision-host-engine"
  want='warm-compact host=engine decision=due reason=idle-window action=none'
  out=$(FM_WARM_COMPACT_NOW=3301 cli --host engine)
  assert_equals "$want" "$out" 'engine without --dry-run is check-only'
  out=$(FM_WARM_COMPACT_NOW=3301 cli --host engine --dry-run)
  assert_equals "$want" "$out" 'engine --dry-run matches the live check'
  blocked='warm-compact host=engine decision=blocked reason=unauthorized action=none'
  out=$(FM_WARM_COMPACT_NOW=3301 FM_WARM_COMPACT_AUTHORIZED=0 cli --host engine)
  assert_equals "$blocked" "$out" 'engine without --dry-run still checks authorization'
  out=$(FM_WARM_COMPACT_NOW=3301 FM_WARM_COMPACT_AUTHORIZED=0 cli --host engine --dry-run)
  assert_equals "$blocked" "$out" 'engine --dry-run checks authorization the same way'
  assert_equals 0 "$(submits)" 'engine CLI types nothing'
  [ ! -e "$STATE/.warm-compact-episode" ] || fail 'engine check-only marked the episode'
  pass 'engine CLI is check-only both ways'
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
test_worker_pin_does_not_block_park_compact
test_open_dispatch_is_blocked
test_disabled_auto_compact_is_blocked
test_opt_in_absent_decide_is_not_due
test_dry_run_prints_due_and_does_not_act
test_dry_run_off_prints_not_due
test_unknown_harness_is_blocked
test_second_run_in_the_same_episode_is_a_noop
test_unauthorized_caller_does_not_type_or_mark
test_host_secondmate_is_refused_outside_a_mate_home
test_secondmate_home_compacts_when_authorized
test_harness_flag_fills_in_only_when_unknown
test_act_lock_rechecks_episode_and_ages_empty_pid
test_live_pid_lock_is_not_taken_over
test_stale_takeover_second_racer_locked_during_submit
test_stale_takeover_second_racer_locked_after_mkdir
test_loser_unlock_leaves_winner_lock
test_three_racer_stale_takeover_one_holder
test_failed_submit_marks_the_episode
test_unusable_numeric_only_keeps_defaults
test_cache_ttl_only_derives_idle_and_deadline
test_cli_dry_run_idle_from_transcript
test_non_claude_lock_with_leftover_transcript_is_not_due
test_invalid_auto_compact_blocks_as_config
test_inverted_window_is_not_due
test_oversized_numeric_config_is_not_due
test_engine_cli_is_check_only_both_ways
test_engine_conversation_is_compacted_by_resume
