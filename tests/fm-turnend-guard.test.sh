#!/usr/bin/env bash
# Behavior tests for the primary turn-end supervision guard (docs/turnend-guard.md).
#
# Two layers:
#   PREDICATE  - bin/fm-supervision-lib.sh, the shared beacon/status computation
#                used by fm-guard.sh and by the hook's banner details.
#   HOOK       - bin/fm-turnend-guard.sh, the shared primary hook predicate that
#                scopes in-flight work to the PRIMARY checkout only and requires
#                a live, identity-matched watcher lock plus a fresh beacon.
# All hermetic over temp dirs; no real agent session is invoked.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# shellcheck source=/dev/null
. "$ROOT/bin/fm-supervision-lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-turnend-guard)
fm_git_identity fmtest fmtest@example.invalid

REQUIRED_REASON='watcher supervision needs Stop-owned automatic recovery; inspect the hook registration and startup status before ending the turn'
AWAY_REQUIRED_REASON='Away mode owns watcher supervision'

# REQUIRED_REASON is the CLAUDE repair line, so the cases asserting it need
# detect_own to answer claude. CLAUDECODE=1 alone no longer pins that - a
# structural ancestor of a different harness outranks a marker - so those
# invocations also blind the ancestry walk. Only per-pid comm/args/ppid queries
# are answered here; watcher liveness still reaches the real ps.
BLIND_BIN=$(fm_fakebin "$TMP_ROOT/blind-ancestry")
fm_fake_blind_ancestry "$BLIND_BIN"

# --- PREDICATE: bin/fm-supervision-lib.sh -----------------------------------

test_predicate_healthy_no_inflight() {
  local state="$TMP_ROOT/pred-empty/state"
  mkdir -p "$state"
  if fm_supervision_unhealthy "$state" 300; then
    fail "predicate reported unhealthy with zero in-flight tasks"
  fi
  [ "$FM_SUP_IN_FLIGHT" -eq 0 ] || fail "expected zero in-flight, got $FM_SUP_IN_FLIGHT"
  pass "fm_supervision_unhealthy: false with no state/*.meta at all"
}

test_predicate_unhealthy_no_beacon() {
  local state="$TMP_ROOT/pred-nobeat/state"
  mkdir -p "$state"
  : > "$state/task1.meta"
  fm_supervision_unhealthy "$state" 300 || fail "predicate did not fire: in-flight task, beacon never seen"
  [ "$FM_SUP_IN_FLIGHT" -eq 1 ] || fail "expected 1 in-flight, got $FM_SUP_IN_FLIGHT"
  [ "$FM_SUP_WATCHER_FRESH" = false ] || fail "beacon absent must not read as fresh"
  [ "$FM_SUP_BEACON_DESC" = never ] || fail "beacon description should be 'never', got $FM_SUP_BEACON_DESC"
  pass "fm_supervision_unhealthy: true with in-flight task and no beacon ever"
}

test_predicate_unhealthy_stale_beacon() {
  local state="$TMP_ROOT/pred-stale/state"
  mkdir -p "$state"
  : > "$state/task1.meta"
  touch -t 202001010000 "$state/.last-watcher-beat"
  fm_supervision_unhealthy "$state" 300 || fail "predicate did not fire: in-flight task, beacon far outside grace"
  [ "$FM_SUP_WATCHER_FRESH" = false ] || fail "an ancient beacon must not read as fresh"
  pass "fm_supervision_unhealthy: true with in-flight task and a beacon far outside the grace window"
}

test_predicate_healthy_fresh_beacon() {
  local state="$TMP_ROOT/pred-fresh/state"
  mkdir -p "$state"
  : > "$state/task1.meta"
  touch "$state/.last-watcher-beat"
  if fm_supervision_unhealthy "$state" 300; then
    fail "predicate fired despite a fresh beacon"
  fi
  [ "$FM_SUP_WATCHER_FRESH" = true ] || fail "a beacon touched just now must read as fresh"
  pass "fm_supervision_unhealthy: false with in-flight task and a fresh beacon"
}

test_predicate_queue_pending_flag() {
  local state="$TMP_ROOT/pred-queue/state"
  mkdir -p "$state"
  fm_supervision_status "$state" 300
  [ "$FM_SUP_QUEUE_PENDING" = false ] || fail "empty/absent wake queue must not read as pending"
  printf 'record\n' > "$state/.wake-queue"
  fm_supervision_status "$state" 300
  [ "$FM_SUP_QUEUE_PENDING" = true ] || fail "a non-empty wake queue must read as pending"
  pass "fm_supervision_status: FM_SUP_QUEUE_PENDING tracks state/.wake-queue"
}

test_predicate_x_mode_needs_supervision() {
  local state="$TMP_ROOT/pred-x-mode/state"
  mkdir -p "$state"
  : > "$state/x-watch.check.sh"
  fm_supervision_needed "$state" 300 || fail "X-mode relay poll did not register as supervision need"
  [ "$FM_SUP_IN_FLIGHT" -eq 0 ] || fail "X-mode relay poll must not count as an in-flight task"
  [ "$FM_SUP_NEEDED" = true ] || fail "X-mode relay poll must set FM_SUP_NEEDED"
  fm_supervision_unhealthy "$state" 300 || fail "X-mode relay poll with no beacon must be unhealthy"
  pass "fm_supervision_needed: X-mode relay poll needs supervision"
}

test_predicate_source_needs_supervision() {
  local state="$TMP_ROOT/pred-source/state"
  mkdir -p "$state/procevent"
  : > "$state/procevent/source-only.source"
  fm_supervision_unhealthy "$state" 300 || fail "registered source with no beacon must be unhealthy"
  [ "$FM_SUP_IN_FLIGHT" -eq 0 ] || fail "a process-event source must not count as a task"
  [ "$FM_SUP_SOURCES" -eq 1 ] || fail "expected one registered process-event source"
  pass "fm_supervision_unhealthy: source-only home needs supervision"
}

# Register a custom check the way an operator does, through the real
# bin/fm-check-register.sh, so these cases bind to the shipped registration
# artifacts rather than to a hand-written imitation of them.
register_custom_check() {
  local state=$1 id=$2
  printf '#!/usr/bin/env bash\nexit 0\n' > "$state/$id.check.sh"
  chmod 700 "$state/$id.check.sh"
  FM_STATE_OVERRIDE="$state" "$ROOT/bin/fm-check-register.sh" "$id" >/dev/null \
    || fail "fm-check-register.sh could not register $id"
}

test_predicate_registered_check_needs_supervision() {
  local state="$TMP_ROOT/pred-check/state"
  mkdir -p "$state"
  register_custom_check "$state" issue-comments
  fm_supervision_needed "$state" 300 || fail "a registered custom check did not register as supervision need"
  [ "$FM_SUP_IN_FLIGHT" -eq 0 ] || fail "a registered custom check must not count as an in-flight task"
  [ "$FM_SUP_CHECKS" -eq 1 ] || fail "expected one registered custom check, got $FM_SUP_CHECKS"
  fm_supervision_unhealthy "$state" 300 || fail "a registered custom check with no beacon must be unhealthy"
  pass "fm_supervision_needed: a registered custom check needs supervision with no task in flight"
}

test_predicate_registered_check_survives_rebinding_drift() {
  local state="$TMP_ROOT/pred-check-drift/state"
  mkdir -p "$state"
  register_custom_check "$state" issue-comments
  printf '#!/usr/bin/env bash\necho drifted\n' > "$state/issue-comments.check.sh"
  fm_supervision_needed "$state" 300 \
    || fail "an edited registered check must keep supervision on so the sweep can report the rejection"
  [ "$FM_SUP_CHECKS" -eq 1 ] || fail "expected the edited check to stay counted, got $FM_SUP_CHECKS"
  pass "fm_supervision_needed: a registered check whose bytes drifted still needs supervision"
}

test_predicate_unregistered_check_needs_nothing() {
  local state="$TMP_ROOT/pred-check-unregistered/state"
  mkdir -p "$state"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$state/rogue.check.sh"
  chmod 700 "$state/rogue.check.sh"
  if fm_supervision_needed "$state" 300; then
    fail "a check with no trust binding must not arm supervision"
  fi
  [ "$FM_SUP_CHECKS" -eq 0 ] || fail "an unregistered check must not be counted, got $FM_SUP_CHECKS"
  pass "fm_supervision_needed: false for a check.sh with no registration binding"
}

test_predicate_task_pr_poll_is_not_a_custom_check() {
  local state="$TMP_ROOT/pred-pr-poll/state"
  mkdir -p "$state"
  : > "$state/task1.meta"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$state/task1.check.sh"
  chmod 700 "$state/task1.check.sh"
  : > "$state/task1.pr-poll"
  fm_supervision_needed "$state" 300 || fail "the in-flight task itself must need supervision"
  [ "$FM_SUP_IN_FLIGHT" -eq 1 ] || fail "expected the task to be the one in-flight need, got $FM_SUP_IN_FLIGHT"
  [ "$FM_SUP_CHECKS" -eq 0 ] || fail "a task PR poll must not count as a registered custom check"
  pass "fm_supervision_needed: a task PR poll without a trust binding is not a registered custom check"
}

test_predicate_relay_shim_is_not_a_custom_check() {
  local state="$TMP_ROOT/pred-relay-not-custom/state"
  mkdir -p "$state"
  : > "$state/x-watch.check.sh"
  fm_supervision_needed "$state" 300 || fail "the relay poll must still need supervision"
  [ "$FM_SUP_CHECKS" -eq 0 ] || fail "the relay shim keeps its own trust path and must not be counted as a custom check"
  pass "fm_supervision_status: the relay shim is not counted as a registered custom check"
}

# --- HOOK: bin/fm-turnend-guard.sh ------------------------------------------
#
# Each scenario gets its own directory carrying a copy of the two guard scripts
# under bin/, so the hook (invoked by absolute path) resolves its own FM_ROOT to
# that scenario dir regardless of the test's cwd.

install_guard_scripts() {
  local dir=$1
  mkdir -p "$dir/bin"
  cp "$ROOT/bin/fm-turnend-guard.sh" "$dir/bin/fm-turnend-guard.sh"
  cp "$ROOT/bin/fm-stop-policy-lib.sh" "$ROOT/bin/fm-classify-lib.sh" "$dir/bin/"
  cp "$ROOT/bin/fm-turnend-guard-grok.sh" "$dir/bin/fm-turnend-guard-grok.sh"
  cp "$ROOT/bin/fm-operational-input.sh" "$dir/bin/fm-operational-input.sh"
  cp "$ROOT/bin/fm-bash-compat-lib.sh" "$dir/bin/fm-bash-compat-lib.sh"
  cp "$ROOT/bin/fm-supervision-instructions.sh" "$dir/bin/fm-supervision-instructions.sh"
  cp "$ROOT/bin/fm-harness.sh" "$dir/bin/fm-harness.sh"
  cp "$ROOT/bin/fm-hermes-process-lib.sh" "$dir/bin/fm-hermes-process-lib.sh"
  cp "$ROOT/bin/fm-primary-scope-lib.sh" "$dir/bin/fm-primary-scope-lib.sh"
  cp "$ROOT/bin/fm-supervision-lib.sh" "$dir/bin/fm-supervision-lib.sh"
  cp "$ROOT/bin/fm-supervision-engine-lib.sh" "$dir/bin/fm-supervision-engine-lib.sh"
  cp "$ROOT/bin/fm-wake-lib.sh" "$dir/bin/fm-wake-lib.sh"
  cp "$ROOT/bin/fm-path-lib.sh" "$dir/bin/fm-path-lib.sh"
  cp "$ROOT/bin/fm-hook-host-lib.sh" "$dir/bin/fm-hook-host-lib.sh"
  cp "$ROOT/bin/fm-session-lock-lib.sh" "$dir/bin/fm-session-lock-lib.sh"
  cp "$ROOT/bin/fm-session-process.py" "$dir/bin/fm-session-process.py"
  cp "$ROOT/bin/fm-cursor-lib.sh" "$dir/bin/fm-cursor-lib.sh"
  # Launch probe sibling of fm-cursor-lib.sh; keep it next to the copy so a
  # fixture that ever verifies an executable does not source a missing file.
  cp "$ROOT/bin/fm-timeout-lib.sh" "$dir/bin/fm-timeout-lib.sh"
  mkdir -p "$dir/docs"
  cp -R "$ROOT/docs/supervision-protocols" "$dir/docs/supervision-protocols"
  chmod +x "$dir/bin/fm-turnend-guard.sh" "$dir/bin/fm-turnend-guard-grok.sh" "$dir/bin/fm-operational-input.sh" "$dir/bin/fm-supervision-instructions.sh" "$dir/bin/fm-harness.sh"
}

mark_codex_hook_root() {
  local dir=$1
  mkdir -p "$dir/.codex" "$dir/bin"
  cp "$ROOT/.codex/hooks.json" "$dir/.codex/hooks.json"
  cp "$ROOT/bin/fm-codex-hook.sh" "$dir/bin/fm-codex-hook.sh"
  chmod +x "$dir/bin/fm-codex-hook.sh"
}

# A primary-shaped checkout: plain (non-worktree) git repo, AGENTS.md, bin/,
# state/ - everything the hook's scoping check requires to treat it as primary.
make_primary_dir() {
  local dir=$1
  mkdir -p "$dir/state"
  git init -q "$dir"
  git -C "$dir" commit -q --allow-empty -m init
  : > "$dir/AGENTS.md"
  install_guard_scripts "$dir"
  printf '%s\n' "$dir"
}

# Same shape as primary, plus the .fm-secondmate-home marker bin/fm-home-seed.sh
# writes at seed time (regardless of treehouse-lease or git-clone acquisition).
make_secondmate_dir() {
  local dir=$1
  make_primary_dir "$dir" >/dev/null
  printf 'sm-test-1\n' > "$dir/.fm-secondmate-home"
  printf '%s\n' "$dir"
}

# A genuine linked `git worktree` of a base repo - the shape bin/fm-spawn.sh
# always hands crewmate/scout tasks working on firstmate itself. git-dir and
# git-common-dir differ here, unlike a plain checkout.
make_crewmate_worktree_dir() {
  local base=$1 dir=$2
  fm_git_worktree "$base" "$dir" fm/turnend-guard-test-branch
  mkdir -p "$dir/state"
  : > "$dir/AGENTS.md"
  install_guard_scripts "$dir"
  printf '%s\n' "$dir"
}

# A secondmate home's OWN child crew/scout worktree: a genuine linked git
# worktree of the secondmate home, so git-dir != git-common-dir exactly as for a
# main-home child worktree. A child worktree never carries the gitignored
# .fm-secondmate-home marker, so the marker force-include never fires for it and
# it stays exempt through the linked-worktree git-dir test.
make_secondmate_child_worktree_dir() {
  local home=$1 dir=$2
  git -C "$home" worktree add --quiet -b fm/turnend-secondmate-child "$dir"
  mkdir -p "$dir/state"
  : > "$dir/AGENTS.md"
  install_guard_scripts "$dir"
  printf '%s\n' "$dir"
}

# A treehouse-leased secondmate HOME: a genuine linked `git worktree` (git-dir !=
# git-common-dir, exactly like a default treehouse-leased home) that DOES carry a
# valid .fm-secondmate-home marker. This is the production topology the plain
# git-init secondmate fixture cannot represent; the guard must force-INCLUDE it
# as a guarded primary via the marker, not exempt it as a linked worktree.
make_secondmate_linked_home_dir() {
  local base=$1 dir=$2
  fm_git_worktree "$base" "$dir" fm/turnend-secondmate-linked-home
  mkdir -p "$dir/state"
  : > "$dir/AGENTS.md"
  install_guard_scripts "$dir"
  printf 'sm-linked-1\n' > "$dir/.fm-secondmate-home"
  printf '%s\n' "$dir"
}

run_hook() {
  local dir=$1 stop_active=$2 home
  home=$(cd "$dir" && pwd)
  printf '{"stop_hook_active":%s}' "$stop_active" | PATH="$BLIND_BIN:$PATH" CLAUDECODE=1 FM_HOME="$home" bash "$dir/bin/fm-turnend-guard.sh" 2>&1
}

nonexistent_pid() {
  local pid=999999
  while kill -0 "$pid" 2>/dev/null; do
    pid=$((pid + 1))
  done
  printf '%s\n' "$pid"
}

watcher_identity() {
  local dir=$1 pid=$2
  FM_STATE_OVERRIDE="$dir/state" bash -c '. "$1"; fm_pid_identity "$2"' _ "$dir/bin/fm-wake-lib.sh" "$pid"
}

record_watcher_lock() {
  local dir=$1 pid=$2 identity=$3 root bin_dir
  root=$(cd "$dir" && pwd)
  bin_dir=$(cd "$dir/bin" && pwd)
  mkdir -p "$dir/state/.watch.lock"
  printf '%s\n' "$pid" > "$dir/state/.watch.lock/pid"
  printf '%s\n' "$root" > "$dir/state/.watch.lock/fm-home"
  printf '%s\n' "$bin_dir/fm-watch.sh" > "$dir/state/.watch.lock/watcher-path"
  printf '%s\n' "$identity" > "$dir/state/.watch.lock/pid-identity"
}

test_hook_silent_when_no_work_in_flight() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-idle")
  out=$(run_hook "$dir" false); status=$?
  expect_code 0 "$status" "hook must exit 0 with no in-flight work"
  [ -z "$out" ] || fail "hook produced output with no in-flight work: $out"
  pass "fm-turnend-guard: silent no-op with nothing in flight"
}

test_hook_blocks_when_fresh_beacon_has_no_live_lock() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-fresh-no-lock")
  : > "$dir/state/task1.meta"
  touch "$dir/state/.last-watcher-beat"
  out=$(run_hook "$dir" false); status=$?
  expect_code 2 "$status" "hook must block when a fresh beacon has no live watcher lock"
  assert_contains "$out" "$REQUIRED_REASON" "block reason must contain the exact required instruction"
  pass "fm-turnend-guard: blocks when a fresh beacon has no live watcher lock"
}

test_hook_blocks_source_only_home() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-source-only")
  mkdir -p "$dir/state/procevent"
  : > "$dir/state/procevent/source-only.source"
  out=$(run_hook "$dir" false); status=$?
  expect_code 2 "$status" "non-Claude hook must block when a source-only home has no watcher"
  assert_contains "$out" "1 process-event source(s) registered" "block reason must identify the source-only supervision need"
  pass "fm-turnend-guard: non-Claude path blocks a source-only home"
}

test_hook_blocks_when_dead_lock_has_fresh_beacon() {
  local dir dead out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-dead-lock-fresh")
  dead=$(nonexistent_pid)
  : > "$dir/state/task1.meta"
  record_watcher_lock "$dir" "$dead" "dead watcher identity"
  touch "$dir/state/.last-watcher-beat"
  out=$(run_hook "$dir" false); status=$?
  expect_code 2 "$status" "hook must block when the watcher lock pid is dead despite a fresh beacon"
  assert_contains "$out" "$REQUIRED_REASON" "block reason must contain the exact required instruction"
  pass "fm-turnend-guard: blocks on a dead watcher lock even when the beacon is fresh"
}

test_hook_silent_with_live_lock_and_fresh_beacon() {
  local dir pid identity out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-live-lock-fresh")
  : > "$dir/state/task1.meta"
  sleep 60 &
  pid=$!
  identity=$(watcher_identity "$dir" "$pid") || {
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    fail "could not identify live watcher holder"
  }
  record_watcher_lock "$dir" "$pid" "$identity"
  touch "$dir/state/.last-watcher-beat"
  out=$(run_hook "$dir" false); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 0 "$status" "hook must exit 0 with a live identity-matched watcher lock and fresh beacon"
  [ -z "$out" ] || fail "hook produced output despite a live fresh watcher lock: $out"
  pass "fm-turnend-guard: silent no-op with a live watcher lock and fresh beacon"
}

test_hook_non_claude_health_ignores_claude_budget_contention() {
  local dir home pid identity holder harness payload out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-non-claude-budget-contention")
  home=$(cd "$dir" && pwd)
  : > "$dir/state/task1.meta"
  sleep 60 &
  pid=$!
  identity=$(watcher_identity "$dir" "$pid") || {
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    fail "could not identify non-Claude contention watcher"
  }
  record_watcher_lock "$dir" "$pid" "$identity"
  touch "$dir/state/.last-watcher-beat"
  printf 'session=claude-episode\ncount=3\nepoch=9\n' > "$dir/state/.turnend-claude-blocks"
  printf 'notice-state\n' > "$dir/state/.claude-autoarm-failure-notified"
  printf 'alarm-state\n' > "$dir/state/.claude-autoarm-failure-alarmed"
  sleep 60 &
  holder=$!
  mkdir -p "$dir/state/.turnend-claude-blocks.lock"
  printf '%s\n' "$holder" > "$dir/state/.turnend-claude-blocks.lock/pid"
  while IFS='|' read -r harness payload; do
    out=$(printf '%s' "$payload" | FM_HOME="$home" bash "$dir/bin/fm-turnend-guard.sh" 2>&1); status=$?
    expect_code 0 "$status" "$harness healthy path must ignore Claude budget-lock contention"
    [ -z "$out" ] || fail "$harness healthy path produced output: $out"
    [ "$(cat "$dir/state/.turnend-claude-blocks")" = $'session=claude-episode\ncount=3\nepoch=9' ] \
      || fail "$harness healthy path mutated the Claude block budget"
    [ "$(cat "$dir/state/.claude-autoarm-failure-notified")" = notice-state ] \
      || fail "$harness healthy path mutated the Claude failure notice"
    [ "$(cat "$dir/state/.claude-autoarm-failure-alarmed")" = alarm-state ] \
      || fail "$harness healthy path mutated the Claude attended alarm"
    [ "$(cat "$dir/state/.turnend-claude-blocks.lock/pid")" = "$holder" ] \
      || fail "$harness healthy path replaced the Claude budget-lock owner"
  done <<EOF
default|{"stop_hook_active":false}
Codex|{"cwd":"$dir","stop_hook_active":false}
OpenCode|{"stop_hook_active":false}
Pi|{"stop_hook_active":false}
pi-signed|{"stop_hook_active":false}
omp|{"stop_hook_active":false}
Grok|{"sessionId":"grok-session","stopHookActive":false}
Kimi|{"stop_hook_active":false}
EOF
  kill "$holder" "$pid" 2>/dev/null || true
  wait "$holder" "$pid" 2>/dev/null || true
  pass "fm-turnend-guard: healthy non-Claude harness paths ignore Claude episode contention"
}

test_hook_blocks_with_live_lock_and_stale_beacon() {
  local dir pid identity out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-live-lock-stale")
  : > "$dir/state/task1.meta"
  sleep 60 &
  pid=$!
  identity=$(watcher_identity "$dir" "$pid") || {
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    fail "could not identify live watcher holder"
  }
  record_watcher_lock "$dir" "$pid" "$identity"
  touch -t 202001010000 "$dir/state/.last-watcher-beat"
  out=$(run_hook "$dir" false); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 2 "$status" "hook must block when a live watcher lock has an ancient beacon"
  assert_contains "$out" "$REQUIRED_REASON" "block reason must contain the exact required instruction"
  pass "fm-turnend-guard: blocks on a live watcher lock with an ancient beacon"
}

test_hook_blocks_when_unhealthy_in_primary() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-block")
  : > "$dir/state/task1.meta"
  out=$(run_hook "$dir" false); status=$?
  expect_code 2 "$status" "hook must block (exit 2) when in-flight work has no live watcher"
  assert_contains "$out" "$REQUIRED_REASON" "block reason must contain the exact required instruction"
  assert_contains "$out" "TURN WOULD END BLIND" "block banner must read as an alarm"
  pass "fm-turnend-guard: blocks with the exact required reason in the primary when unhealthy"
}

test_hook_blocks_from_fm_home_state() {
  local dir home out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-fm-home")
  home="$TMP_ROOT/hook-fm-home-op"
  mkdir -p "$home/state"
  : > "$home/state/task1.meta"
  out=$(printf '{"stop_hook_active":false}' | PATH="$BLIND_BIN:$PATH" CLAUDECODE=1 FM_HOME="$home" bash "$dir/bin/fm-turnend-guard.sh" 2>&1); status=$?
  expect_code 2 "$status" "hook must inspect the active FM_HOME state dir"
  assert_contains "$out" "$REQUIRED_REASON" "block reason must contain the exact required instruction"
  pass "fm-turnend-guard: blocks from active FM_HOME state, not only repo-root state"
}

test_hook_x_mode_reason_sources_cadence() {
  local dir home out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-x-mode")
  home=$(cd "$dir" && pwd)
  mkdir -p "$dir/config"
  : > "$dir/config/x-mode.env"
  : > "$dir/state/task1.meta"
  out=$(run_hook "$dir" false); status=$?
  expect_code 2 "$status" "hook must block when in-flight X-mode work has no live watcher"
  assert_contains "$out" "source '$home/config/x-mode.env' first" "block reason must source the effective X-mode cadence"
  pass "fm-turnend-guard: X-mode repair reason sources the cadence config"
}

test_hook_x_mode_only_blocks_in_default_mode() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-x-mode-only")
  : > "$dir/state/x-watch.check.sh"
  out=$(run_hook "$dir" false); status=$?
  expect_code 2 "$status" "default hook mode must block an X-mode-only blind turn"
  assert_contains "$out" "X-mode relay polling needs supervision" "X-mode-only blind stop must identify its supervision need"
  pass "fm-turnend-guard: X-mode-only supervision remains guarded in default mode"
}

test_hook_registered_check_only_blocks_with_check_banner() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-check-only")
  register_custom_check "$dir/state" issue-comments
  out=$(run_hook "$dir" false); status=$?
  expect_code 2 "$status" "default hook mode must block a registered-check-only blind turn"
  assert_contains "$out" "1 registered custom check(s), but no live watcher" "check-only blind stop must identify its supervision need"
  assert_not_contains "$out" "X-mode relay polling needs supervision" "check-only blind stop must not be misreported as relay polling"
  pass "fm-turnend-guard: registered-check-only supervision is named in the block banner"
}

test_hook_ignores_repo_state_when_fm_home_set() {
  local dir home out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-fm-home-ignore-root")
  home="$TMP_ROOT/hook-fm-home-quiet"
  mkdir -p "$home/state"
  : > "$dir/state/task1.meta"
  out=$(printf '{"stop_hook_active":false}' | FM_HOME="$home" bash "$dir/bin/fm-turnend-guard.sh" 2>&1); status=$?
  expect_code 0 "$status" "hook must ignore repo-root state when FM_HOME selects another state dir"
  [ -z "$out" ] || fail "hook produced output from stale repo-root state despite FM_HOME: $out"
  pass "fm-turnend-guard: ignores stale repo-root state when FM_HOME is set"
}

test_hook_uses_state_override() {
  local dir home state out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-state-override")
  home="$TMP_ROOT/hook-state-override-home"
  state="$TMP_ROOT/hook-state-override-active"
  mkdir -p "$home/state" "$state"
  : > "$state/task1.meta"
  out=$(printf '{"stop_hook_active":false}' | PATH="$BLIND_BIN:$PATH" CLAUDECODE=1 FM_HOME="$home" FM_STATE_OVERRIDE="$state" bash "$dir/bin/fm-turnend-guard.sh" 2>&1); status=$?
  expect_code 2 "$status" "hook must let FM_STATE_OVERRIDE win over FM_HOME/state"
  assert_contains "$out" "$REQUIRED_REASON" "block reason must contain the exact required instruction"
  pass "fm-turnend-guard: uses FM_STATE_OVERRIDE ahead of FM_HOME/state"
}

test_hook_loop_guard_allows_retry() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-loopguard")
  : > "$dir/state/task1.meta"
  out=$(run_hook "$dir" true); status=$?
  expect_code 0 "$status" "hook must allow the stop when stop_hook_active is already true"
  [ -z "$out" ] || fail "hook produced output on the loop-guarded retry: $out"
  pass "fm-turnend-guard: stop_hook_active=true always allows the stop (never blocks twice in one turn)"
}

# A secondmate's OWN home runs a primary firstmate session and must be guarded
# exactly like the main primary. This was the guard's proven blind spot: the
# .fm-secondmate-home marker used to early-exit here, so an overnight secondmate
# could end a turn with an unsupervised child and sit blind. Removing that marker
# check makes the guard fire, mirroring the cd-guard.
test_hook_blocks_in_secondmate_own_home() {
  local dir out status
  dir=$(make_secondmate_dir "$TMP_ROOT/hook-secondmate")
  : > "$dir/state/task1.meta"
  out=$(run_hook "$dir" false); status=$?
  expect_code 2 "$status" "hook must guard a secondmate's own home like the main primary when unhealthy"
  assert_contains "$out" "$REQUIRED_REASON" "block reason must contain the exact required instruction"
  assert_contains "$out" "TURN WOULD END BLIND" "block banner must read as an alarm"
  pass "fm-turnend-guard: blocks a blind turn end in a secondmate's own home (.fm-secondmate-home no longer excludes it)"
}

# Idle-by-default: an empty-queue secondmate has no in-flight meta, so the guard
# exits at the in-flight gate - never forcing a busy continuation loop.
test_hook_silent_in_idle_secondmate_home() {
  local dir out status
  dir=$(make_secondmate_dir "$TMP_ROOT/hook-secondmate-idle")
  out=$(run_hook "$dir" false); status=$?
  expect_code 0 "$status" "hook must stay silent in an idle, empty-queue secondmate home"
  [ -z "$out" ] || fail "idle secondmate home produced guard output: $out"
  pass "fm-turnend-guard: idle-by-default - silent in a secondmate home with nothing in flight"
}

# The stop_hook_active loop guard bounds the secondmate to one forced
# continuation per turn, exactly as it does for the main primary - no wedged,
# un-endable session.
test_hook_secondmate_loop_guard_allows_retry() {
  local dir out status
  dir=$(make_secondmate_dir "$TMP_ROOT/hook-secondmate-loopguard")
  : > "$dir/state/task1.meta"
  out=$(run_hook "$dir" true); status=$?
  expect_code 0 "$status" "hook must allow the stop in a secondmate home when stop_hook_active is already true"
  [ -z "$out" ] || fail "secondmate loop-guarded retry produced output: $out"
  pass "fm-turnend-guard: stop_hook_active=true allows the stop in a secondmate home (never blocks twice in one turn)"
}

# The guard's half of the deferred-death recovery loop in a secondmate home,
# proven deterministically without a live model or any daemon: silent while the
# watcher is live (the secondmate ends its turn and relies on the background
# re-invoke), then blocks to force the re-arm once the watcher has exited and a
# second child event lands. The live half - that Claude Code autonomously
# re-invokes the model when the background watcher exits (Mechanism A) - is a
# harness property recorded empirically in docs/turnend-guard.md; it needs a live
# session and cannot be a hermetic CI assertion.
test_hook_secondmate_reinvoke_recovery_loop() {
  local dir pid identity out status
  dir=$(make_secondmate_dir "$TMP_ROOT/hook-secondmate-reinvoke")
  : > "$dir/state/child1.meta"
  sleep 60 &
  pid=$!
  identity=$(watcher_identity "$dir" "$pid") || {
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    fail "could not identify live watcher holder"
  }
  record_watcher_lock "$dir" "$pid" "$identity"
  touch "$dir/state/.last-watcher-beat"
  out=$(run_hook "$dir" false); status=$?
  expect_code 0 "$status" "secondmate turn must end silently while its watcher is live (Stop #1)"
  [ -z "$out" ] || {
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    fail "guard nagged a healthy secondmate at Stop #1: $out"
  }
  # The watcher exits on the wake (its normal lifecycle) and a SECOND child event
  # lands. On the re-invoked recovery turn the secondmate must re-arm; if it did
  # not, the guard blocks that turn's end and forces the re-arm (Stop #2).
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  rm -rf "$dir/state/.watch.lock"
  : > "$dir/state/child2.meta"
  touch "$dir/state/.last-watcher-beat"
  out=$(run_hook "$dir" false); status=$?
  expect_code 2 "$status" "secondmate recovery turn must not end blind after the watcher exits (Stop #2)"
  assert_contains "$out" "$REQUIRED_REASON" "block reason must contain the exact required instruction"
  pass "fm-turnend-guard: secondmate deferred-death recovery - silent while watched, forces re-arm once the watcher exits"
}

# The marker force-include must guard only the secondmate's OWN home, never its
# children: a secondmate's linked crew/scout worktree carries no marker, so it
# stays exempt by the same git-dir/git-common-dir test that exempts the main
# home's children.
test_hook_silent_in_secondmate_child_worktree() {
  local home dir out status
  home=$(make_secondmate_dir "$TMP_ROOT/hook-sm-child-home")
  dir="$TMP_ROOT/hook-sm-child-wt"
  make_secondmate_child_worktree_dir "$home" "$dir" >/dev/null
  : > "$dir/state/task1.meta"
  out=$(run_hook "$dir" false); status=$?
  expect_code 0 "$status" "hook must stay exempt in a secondmate's own child crew/scout worktree"
  [ -z "$out" ] || fail "hook produced output inside a secondmate's child worktree: $out"
  pass "fm-turnend-guard: inert in a secondmate's own child worktree (linked git worktree) even when unhealthy"
}

# THE regression the plain git-init fixtures masked: a treehouse-leased secondmate
# home is a genuine LINKED worktree (git-dir != git-common-dir), which the
# remove-only form wrongly exempted. With the marker force-include, its own
# primary session is GUARDED. The test asserts the fixture really is a linked
# worktree so it can never silently regress back into a plain-checkout shape.
test_hook_blocks_in_treehouse_leased_secondmate_home() {
  local base dir gd gcd out status
  base="$TMP_ROOT/hook-sm-leased-base"
  dir="$TMP_ROOT/hook-sm-leased-home"
  make_secondmate_linked_home_dir "$base" "$dir" >/dev/null
  gd=$(git -C "$dir" rev-parse --git-dir)
  gcd=$(git -C "$dir" rev-parse --git-common-dir)
  [ "$gd" != "$gcd" ] || fail "leased-home fixture must be a linked worktree (git-dir != git-common-dir), got equal: $gd"
  : > "$dir/state/task1.meta"
  out=$(run_hook "$dir" false); status=$?
  expect_code 2 "$status" "hook must GUARD a treehouse-leased (linked) secondmate home via its marker when unhealthy"
  assert_contains "$out" "$REQUIRED_REASON" "block reason must contain the exact required instruction"
  assert_contains "$out" "TURN WOULD END BLIND" "block banner must read as an alarm"
  pass "fm-turnend-guard: blocks a blind turn end in a treehouse-leased LINKED secondmate home (marker force-include)"
}

# Anti-spoof: a linked worktree with an INVALID (empty) marker must NOT be
# force-included. Marker validation rejects it, so it falls through to the
# linked-worktree exemption and stays exempt - a stray/empty marker file can
# never spoof a child worktree into being guarded.
test_hook_exempts_linked_worktree_with_stray_marker() {
  local base dir out status
  base="$TMP_ROOT/hook-stray-marker-base"
  dir="$TMP_ROOT/hook-stray-marker-wt"
  make_crewmate_worktree_dir "$base" "$dir" >/dev/null
  : > "$dir/.fm-secondmate-home"
  : > "$dir/state/task1.meta"
  out=$(run_hook "$dir" false); status=$?
  expect_code 0 "$status" "an empty/invalid marker must not spoof force-inclusion in a linked worktree"
  [ -z "$out" ] || fail "stray empty marker wrongly force-included a linked worktree: $out"
  pass "fm-turnend-guard: an invalid (empty) marker cannot spoof inclusion; linked worktree stays exempt"
}

# Anti-spoof under any locale: a NON-ASCII marker id must be REJECTED by the
# ASCII-only (C-collation) allowlist, so it can never force-include a linked
# worktree even where the ambient locale's collation would treat it as a letter.
# Rejection -> git-dir exemption -> the linked worktree stays exempt.
test_hook_exempts_linked_worktree_with_non_ascii_marker() {
  local base dir out status
  base="$TMP_ROOT/hook-nonascii-marker-base"
  dir="$TMP_ROOT/hook-nonascii-marker-wt"
  make_crewmate_worktree_dir "$base" "$dir" >/dev/null
  printf 'caf\xc3\xa9\n' > "$dir/.fm-secondmate-home"
  : > "$dir/state/task1.meta"
  out=$(run_hook "$dir" false); status=$?
  expect_code 0 "$status" "a non-ASCII marker id must not spoof force-inclusion in a linked worktree"
  [ -z "$out" ] || fail "non-ASCII marker wrongly force-included a linked worktree: $out"
  pass "fm-turnend-guard: a non-ASCII marker cannot spoof inclusion; linked worktree stays exempt"
}

test_hook_silent_in_crewmate_worktree() {
  local base dir out status
  base="$TMP_ROOT/hook-crew-base"
  dir="$TMP_ROOT/hook-crew-wt"
  make_crewmate_worktree_dir "$base" "$dir" >/dev/null
  : > "$dir/state/task1.meta"
  out=$(run_hook "$dir" false); status=$?
  expect_code 0 "$status" "hook must never block inside a crewmate task worktree"
  [ -z "$out" ] || fail "hook produced output inside a crewmate task worktree: $out"
  pass "fm-turnend-guard: inert in a crewmate/scout task worktree (linked git worktree) even when unhealthy"
}

test_hook_silent_without_jq() {
  local dir out status fakebin tool tool_path
  dir=$(make_primary_dir "$TMP_ROOT/hook-nojq")
  : > "$dir/state/task1.meta"
  fakebin=$(fm_fakebin "$TMP_ROOT/hook-nojq-fake")
  for tool in bash sh git cat printf date uname stat mkdir dirname; do
    tool_path=$(command -v "$tool") || fail "test host must provide $tool"
    ln -s "$tool_path" "$fakebin/$tool"
  done
  out=$(printf '{"stop_hook_active":false}' | PATH="$fakebin" bash "$dir/bin/fm-turnend-guard.sh" 2>&1)
  status=$?
  expect_code 0 "$status" "hook must fail open (exit 0) when jq is unavailable"
  [ -z "$out" ] || fail "hook produced output without jq: $out"
  pass "fm-turnend-guard: fails open (never blocks) when jq is missing"
}

test_hook_silent_without_stdin() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-nostdin")
  : > "$dir/state/task1.meta"
  out=$(bash "$dir/bin/fm-turnend-guard.sh" < /dev/null 2>&1); status=$?
  expect_code 0 "$status" "hook must exit 0 on empty/absent stdin"
  [ -z "$out" ] || fail "hook produced output on empty stdin: $out"
  pass "fm-turnend-guard: silent no-op on empty stdin"
}

test_hook_runs_fast() {
  local dir start elapsed_s
  dir=$(make_primary_dir "$TMP_ROOT/hook-timing")
  : > "$dir/state/task1.meta"
  start=$SECONDS
  run_hook "$dir" false >/dev/null
  elapsed_s=$((SECONDS - start))
  [ "$elapsed_s" -lt 3 ] || fail "hook took ${elapsed_s}s, expected well under a second (generous 3s CI margin)"
  pass "fm-turnend-guard: runs well under the generous timing margin (${elapsed_s}s)"
}

test_grok_adapter_forces_one_resume_when_unhealthy() {
  local dir fakebin log out status
  dir=$(make_primary_dir "$TMP_ROOT/grok-adapter-block")
  : > "$dir/state/task1.meta"
  fakebin=$(fm_fakebin "$TMP_ROOT/grok-adapter-fakebin")
  log="$TMP_ROOT/grok-adapter-call.log"
  cat > "$fakebin/grok" <<EOF
#!/usr/bin/env bash
{
  printf 'active=%s\n' "\${GROK_TURNEND_GUARD_ACTIVE:-}"
  printf 'home=%s\n' "\${GROK_HOME:-}"
  printf 'args:'
  for arg in "\$@"; do
    printf ' <%s>' "\$arg"
  done
  printf '\n'
} >> "$log"
EOF
  chmod +x "$fakebin/grok"
  out=$(printf '{"sessionId":"session-test","hookEventName":"stop"}' | PATH="$fakebin:$PATH" GROK_WORKSPACE_ROOT="$dir" bash "$dir/bin/fm-turnend-guard-grok.sh" 2>&1); status=$?
  expect_code 0 "$status" "grok adapter must fail open after queuing a forced resume"
  [ -z "$out" ] || fail "grok adapter printed output: $out"
  assert_contains "$(cat "$log")" 'active=1' "grok adapter must mark its forced resume as loop-guarded"
  assert_contains "$(cat "$log")" '<--resume>' "grok adapter must resume the current session"
  assert_contains "$(cat "$log")" '<session-test>' "grok adapter must pass the hook session id"
  assert_not_contains "$(cat "$log")" '<--permission-mode>' "grok adapter must not add a stronger permission mode"
  assert_not_contains "$(cat "$log")" '<bypassPermissions>' "grok adapter must not bypass permissions on forced resume"
  assert_contains "$(cat "$log")" 'FIRSTMATE_OP: v1 turn-end-guard: TURN WOULD END BLIND' "grok adapter must retain the typed guard kind"
  pass "fm-turnend-guard-grok: forces one explicitly marked same-session resume when the shared predicate blocks"
}

test_grok_adapter_loop_guard_skips_resume() {
  local dir fakebin log out status
  dir=$(make_primary_dir "$TMP_ROOT/grok-adapter-loop")
  : > "$dir/state/task1.meta"
  fakebin=$(fm_fakebin "$TMP_ROOT/grok-adapter-loop-fakebin")
  log="$TMP_ROOT/grok-adapter-loop-call.log"
  cat > "$fakebin/grok" <<EOF
#!/usr/bin/env bash
printf 'called\n' >> "$log"
EOF
  chmod +x "$fakebin/grok"
  out=$(printf '{"sessionId":"session-test","hookEventName":"stop"}' | PATH="$fakebin:$PATH" GROK_WORKSPACE_ROOT="$dir" GROK_TURNEND_GUARD_ACTIVE=1 bash "$dir/bin/fm-turnend-guard-grok.sh" 2>&1); status=$?
  expect_code 0 "$status" "grok adapter must allow its own forced resume turn to end"
  [ -z "$out" ] || fail "grok adapter printed output while loop-guarded: $out"
  [ ! -e "$log" ] || fail "grok adapter spawned another resume while loop-guarded: $(cat "$log")"
  pass "fm-turnend-guard-grok: legacy environment loop guard prevents a nested resume loop"
}

test_grok_adapter_native_false_blocks_without_resume() {
  local dir fakebin log out status
  dir=$(make_primary_dir "$TMP_ROOT/grok-native-false")
  : > "$dir/state/task1.meta"
  fakebin=$(fm_fakebin "$TMP_ROOT/grok-native-false-bin")
  log="$TMP_ROOT/grok-native-false.log"
  printf '#!/usr/bin/env bash\nprintf called >> %q\n' "$log" > "$fakebin/grok"
  chmod +x "$fakebin/grok"
  out=$(printf '%s' '{"sessionId":"native","stopHookActive":false}' | PATH="$fakebin:$PATH" GROK_WORKSPACE_ROOT="$dir" bash "$dir/bin/fm-turnend-guard-grok.sh" 2>&1); status=$?
  expect_code 2 "$status" "native stopHookActive=false must return the shared blocking status"
  assert_contains "$out" 'TURN WOULD END BLIND' "native block must pass shared guard feedback to Grok"
  [ ! -e "$log" ] || fail "native path started grok --resume"
  pass "fm-turnend-guard-grok: native false delegates blocking feedback with zero resume processes"
}

test_grok_adapter_native_true_allows_without_resume() {
  local dir fakebin log out status
  dir=$(make_primary_dir "$TMP_ROOT/grok-native-true")
  : > "$dir/state/task1.meta"
  fakebin=$(fm_fakebin "$TMP_ROOT/grok-native-true-bin")
  log="$TMP_ROOT/grok-native-true.log"
  printf '#!/usr/bin/env bash\nprintf called >> %q\n' "$log" > "$fakebin/grok"
  chmod +x "$fakebin/grok"
  out=$(printf '%s' '{"sessionId":"native","stopHookActive":true}' | PATH="$fakebin:$PATH" GROK_WORKSPACE_ROOT="$dir" bash "$dir/bin/fm-turnend-guard-grok.sh" 2>&1); status=$?
  expect_code 0 "$status" "native stopHookActive=true must allow the bounded continuation to stop"
  [ -z "$out" ] || fail "native true produced output: $out"
  [ ! -e "$log" ] || fail "native true started grok --resume"
  pass "fm-turnend-guard-grok: native true remains bounded and starts no resume process"
}

test_grok_adapter_snake_case_native_and_camel_precedence() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/grok-native-spellings")
  : > "$dir/state/task1.meta"
  out=$(printf '%s' '{"sessionId":"native","stop_hook_active":false}' | GROK_WORKSPACE_ROOT="$dir" bash "$dir/bin/fm-turnend-guard-grok.sh" 2>&1); status=$?
  expect_code 2 "$status" "typed snake_case false must select native blocking"
  assert_contains "$out" 'TURN WOULD END BLIND' "snake_case native block lost feedback"
  out=$(printf '%s' '{"sessionId":"native","stopHookActive":true,"stop_hook_active":false}' | GROK_WORKSPACE_ROOT="$dir" bash "$dir/bin/fm-turnend-guard-grok.sh" 2>&1); status=$?
  expect_code 0 "$status" "camelCase true must win over snake_case false"
  out=$(printf '%s' '{"sessionId":"native","stopHookActive":false,"stop_hook_active":true}' | GROK_WORKSPACE_ROOT="$dir" bash "$dir/bin/fm-turnend-guard-grok.sh" 2>&1); status=$?
  expect_code 2 "$status" "camelCase false must win over snake_case true"
  pass "fm-turnend-guard-grok: both spellings are typed and camelCase has deterministic precedence"
}

test_grok_adapter_invalid_inputs_start_neither_path() {
  local dir fakebin log payload out status
  dir=$(make_primary_dir "$TMP_ROOT/grok-invalid-inputs")
  : > "$dir/state/task1.meta"
  fakebin=$(fm_fakebin "$TMP_ROOT/grok-invalid-bin")
  log="$TMP_ROOT/grok-invalid.log"
  printf '#!/usr/bin/env bash\nprintf called >> %q\n' "$log" > "$fakebin/grok"
  chmod +x "$fakebin/grok"
  for payload in \
    ' ' \
    '{' \
    '{"sessionId":"x","stopHookActive":"false"}' \
    '{"sessionId":"x","stop_hook_active":1}' \
    '{"sessionId":"x"}{"sessionId":"y"}' \
    '{"sessionId":"x","stopHookActive":false}{"sessionId":"y","stopHookActive":false}' \
    '{"sessionId":"x","stopHookActive":"bad","stopHookActive":false}' \
    '{"sessionId":"x","stop_hook_active":false,"stop_hook_active":false}' \
    '{"sessionId":"x","sessionId":"y"}'
  do
    out=$(printf '%s' "$payload" | PATH="$fakebin:$PATH" GROK_WORKSPACE_ROOT="$dir" bash "$dir/bin/fm-turnend-guard-grok.sh" 2>&1); status=$?
    expect_code 0 "$status" "invalid Grok payload must conservatively allow without choosing a path"
    [ -z "$out" ] || fail "invalid Grok payload produced output: $out"
  done
  [ ! -e "$log" ] || fail "invalid Grok payload started a resume process"
  out=$(printf '%s' '{"sessionId":"x","stopHookActive":false}' | PATH="$fakebin:$PATH" GROK_WORKSPACE_ROOT="$TMP_ROOT/missing-grok-root" bash "$dir/bin/fm-turnend-guard-grok.sh" 2>&1); status=$?
  expect_code 0 "$status" "missing shared-guard prerequisite must conservatively allow"
  [ -z "$out" ] || fail "missing prerequisite produced output: $out"
  [ ! -e "$log" ] || fail "missing prerequisite started a resume process"
  pass "fm-turnend-guard-grok: malformed, invalidly typed, and missing-prerequisite payloads start neither path"
}

test_grok_adapter_missing_jq_and_no_supervision_allow() {
  local dir fakebin log out status tool tool_path
  dir=$(make_primary_dir "$TMP_ROOT/grok-nojq")
  : > "$dir/state/task1.meta"
  fakebin=$(fm_fakebin "$TMP_ROOT/grok-nojq-bin")
  log="$TMP_ROOT/grok-nojq.log"
  for tool in bash cat printf; do
    tool_path=$(command -v "$tool") || fail "test host must provide $tool"
    ln -s "$tool_path" "$fakebin/$tool"
  done
  printf '#!/usr/bin/env bash\nprintf called >> %q\n' "$log" > "$fakebin/grok"
  chmod +x "$fakebin/grok"
  out=$(printf '%s' '{"sessionId":"x","stopHookActive":false}' | PATH="$fakebin" GROK_WORKSPACE_ROOT="$dir" bash "$dir/bin/fm-turnend-guard-grok.sh" 2>&1); status=$?
  expect_code 0 "$status" "missing jq must conservatively allow"
  [ -z "$out" ] || fail "missing jq produced output: $out"
  [ ! -e "$log" ] || fail "missing jq started a resume process"

  dir=$(make_primary_dir "$TMP_ROOT/grok-native-no-work")
  out=$(printf '%s' '{"sessionId":"x","stopHookActive":false}' | GROK_WORKSPACE_ROOT="$dir" bash "$dir/bin/fm-turnend-guard-grok.sh" 2>&1); status=$?
  expect_code 0 "$status" "healthy no-supervision-needed native stop must allow"
  [ -z "$out" ] || fail "no-supervision-needed native stop produced output: $out"
  pass "fm-turnend-guard-grok: missing jq and no-supervision-needed stops stay silent and bounded"
}

# Grok loads Claude-compatible settings, so a TRACKED .claude/settings.json entry
# that also has a .grok/hooks/ counterpart must refuse to run under Grok, or the
# home gets a duplicate path. The regression this pins: the guard once tested
# GROK_AGENT alone, which a grok 1.0.0 HOOK process does not carry, so the
# Claude-only Stop auto-arm ran synchronously under Grok, foregrounded the
# watcher, and wedged the Grok turn for its declared 28800-second timeout.
#
# bin/fm-subagent-pretool-check.sh is the deliberate exception: Grok has no
# counterpart registration, so guarding it would REMOVE the guard from Grok
# rather than deduplicate it (docs/subagent-guard.md "Known residual gap").
# It is asserted to stay unguarded so the exception cannot be closed silently.
test_tracked_claude_entries_inert_under_grok() {
  local dir cmd script target guarded=0 unguarded=0
  command -v jq >/dev/null 2>&1 || fail "test host must provide jq"
  dir="$TMP_ROOT/claude-entries-grok-inert"
  mkdir -p "$dir/bin"
  for script in fm-turnend-guard.sh fm-claude-stop-autoarm.sh fm-sessionstart-run.sh \
    fm-arm-pretool-check.sh fm-cd-pretool-check.sh fm-kill-pretool-check.sh \
    fm-subagent-pretool-check.sh fm-host-mirror.sh \
    fm-handoff-trigger.sh fm-pstack-verify-hook.sh fm-failover.sh; do
    printf '#!/usr/bin/env bash\nprintf ran >> %q\n' "$dir/invoked" > "$dir/bin/$script"
    chmod +x "$dir/bin/$script"
  done

  # Runs one tracked command string and reports whether it reached its script.
  ran_under() {
    rm -f "$dir/invoked"
    env "$@" CLAUDE_PROJECT_DIR="$dir" bash -c "$cmd" </dev/null >/dev/null 2>&1
    [ -e "$dir/invoked" ]
  }

  while IFS= read -r cmd; do
    [ -n "$cmd" ] || continue
    target=$(printf '%s\n' "$cmd" | sed -n 's|.*/bin/\([a-z0-9-]*\.sh\).*|\1|p')
    [ -n "$target" ] || fail "could not identify the target script of tracked entry: $cmd"

    # Native Claude: EVERY tracked entry must still reach its script, or a guard
    # has silently disarmed Claude's own protection.
    ran_under -u GROK_AGENT -u GROK_HOOK_EVENT -u GROK_HOOK_NAME -u GROK_SESSION_ID \
      -u GROK_WORKSPACE_ROOT \
      || fail "tracked entry for $target did not run under a native Claude environment"

    if [ "$target" = fm-subagent-pretool-check.sh ]; then
      unguarded=$((unguarded + 1))
      ran_under -u GROK_AGENT GROK_HOOK_EVENT=pre_tool_use GROK_SESSION_ID=grok-test-session \
        || fail "the documented $target exception must stay unguarded; Grok has no counterpart to fall back to"
      continue
    fi

    guarded=$((guarded + 1))
    # grok 1.0.0 hook process: hook markers present, GROK_AGENT absent.
    ! ran_under -u GROK_AGENT GROK_HOOK_EVENT=stop \
      GROK_HOOK_NAME='project/settings:stop[0].hooks[0]' \
      GROK_SESSION_ID=grok-test-session GROK_WORKSPACE_ROOT="$dir" \
      || fail "tracked entry for $target ran under a grok 1.0.0 hook environment"
    # grok 0.2.73 child/tool process: GROK_AGENT present, hook markers absent.
    ! ran_under -u GROK_HOOK_EVENT -u GROK_HOOK_NAME GROK_AGENT=1 \
      || fail "tracked entry for $target ran under a legacy GROK_AGENT environment"
  done < <(jq -r '.hooks[][].hooks[].command' "$ROOT/.claude/settings.json")

  [ "$guarded" -eq 18 ] || fail "expected 18 grok-guarded tracked entries, saw $guarded"
  [ "$unguarded" -eq 1 ] || fail "expected 1 documented unguarded tracked entry, saw $unguarded"
  pass "tracked .claude/settings.json entries: $guarded inert under grok, the documented subagent exception still armed, all live under Claude"
}

test_codex_hook_uses_process_pwd_when_payload_cwd_is_outside_root() {
  local settings command dir expected_root outside payload out status log
  settings="$ROOT/.codex/hooks.json"
  [ -f "$settings" ] || fail "tracked .codex/hooks.json is missing"
  command=$(jq -r '.hooks.Stop[0].hooks[0].command // empty' "$settings")
  [ -n "$command" ] || fail "Stop hook command is missing from .codex/hooks.json"
  dir=$(make_primary_dir "$TMP_ROOT/codex-hook-root")
  mark_codex_hook_root "$dir"
  expected_root=$(cd "$dir" && pwd -P)
  outside="$TMP_ROOT/codex-hook-outside"
  mkdir -p "$outside"
  log="$TMP_ROOT/codex-hook-root.log"
  cat > "$dir/bin/fm-turnend-guard.sh" <<'EOF'
#!/usr/bin/env bash
{ printf 'guard=%s\n' "$0"; cat; } > "${FM_CODEX_GUARD_LOG:?}"
EOF
  chmod +x "$dir/bin/fm-turnend-guard.sh"
  payload=$(jq -cn --arg cwd "$outside" '{cwd:$cwd,stop_hook_active:false}')
  out=$(printf '%s' "$payload" | (cd "$dir" && FM_CODEX_GUARD_LOG="$log" bash -c "$command") 2>&1); status=$?
  expect_code 0 "$status" "codex hook must execute successfully when payload cwd is outside the firstmate root"
  [ "$out" = '{}' ] || fail "codex hook must return a single success object: $out"
  assert_contains "$(cat "$log")" "guard=$expected_root/bin/fm-turnend-guard.sh" "codex hook must use the hook process root"
  assert_contains "$(cat "$log")" "$payload" "codex hook must pass the original payload to the guard"
  pass ".codex/hooks.json: Stop hook uses hook process root when payload cwd is outside"
}

test_codex_hook_ignores_nested_git_root_guard() {
  local settings command dir nested subdir expected_root payload out status log
  settings="$ROOT/.codex/hooks.json"
  [ -f "$settings" ] || fail "tracked .codex/hooks.json is missing"
  command=$(jq -r '.hooks.Stop[0].hooks[0].command // empty' "$settings")
  [ -n "$command" ] || fail "Stop hook command is missing from .codex/hooks.json"
  dir=$(make_primary_dir "$TMP_ROOT/codex-hook-outer")
  mark_codex_hook_root "$dir"
  expected_root=$(cd "$dir" && pwd -P)
  log="$TMP_ROOT/codex-hook-outer.log"
  nested="$dir/projects/other"
  mkdir -p "$nested"
  git init -q "$nested"
  git -C "$nested" commit -q --allow-empty -m init
  : > "$nested/AGENTS.md"
  mark_codex_hook_root "$nested"
  cat > "$nested/bin/fm-turnend-guard.sh" <<'EOF'
#!/usr/bin/env bash
printf 'nested guard executed\n'
exit 99
EOF
  chmod +x "$nested/bin/fm-turnend-guard.sh"
  cat > "$dir/bin/fm-turnend-guard.sh" <<'EOF'
#!/usr/bin/env bash
{ printf 'guard=%s\n' "$0"; cat; } > "${FM_CODEX_GUARD_LOG:?}"
EOF
  chmod +x "$dir/bin/fm-turnend-guard.sh"
  subdir="$nested/deep/path"
  mkdir -p "$subdir"
  payload=$(jq -cn --arg cwd "$subdir" '{cwd:$cwd,stop_hook_active:false}')
  out=$(printf '%s' "$payload" | (cd "$dir" && FM_CODEX_GUARD_LOG="$log" bash -c "$command") 2>&1); status=$?
  expect_code 0 "$status" "codex hook must not execute a nested project guard"
  [ "$out" = '{}' ] || fail "codex hook must return a single success object: $out"
  assert_contains "$(cat "$log")" "guard=$expected_root/bin/fm-turnend-guard.sh" "codex hook must keep using the outer firstmate guard"
  assert_not_contains "$out" "nested guard executed" "codex hook must not execute nested project code"
  pass ".codex/hooks.json: Stop hook ignores nested git root guard scripts"
}

test_codex_hook_emits_one_json_document_and_preserves_failures() {
  local dir command route scenario want status stdout stderr expected payload
  dir="$TMP_ROOT/codex-json-output"
  mkdir -p "$dir/bin"
  : > "$dir/AGENTS.md"
  mark_codex_hook_root "$dir"
  command=$(jq -r '.hooks.Stop[0].hooks[0].command' "$ROOT/.codex/hooks.json")
  payload='{"stop_hook_active":false,"session_id":"wrapper-test"}'
  stdout="$dir/stdout"
  stderr="$dir/stderr"
  expected="$dir/expected"
  cat > "$dir/bin/fm-turnend-guard.sh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "${0##*/}:$*" > "$FM_TEST_OUTPUT_DIR/route"
cat > "$FM_TEST_OUTPUT_DIR/payload"
cat "$FM_TEST_OUTPUT_DIR/child.stdout"
cat "$FM_TEST_OUTPUT_DIR/child.stderr" >&2
exit "$FM_TEST_OUTPUT_CODE"
EOF
  chmod +x "$dir/bin/fm-turnend-guard.sh"
  for route in direct park; do
    if [ "$route" = park ]; then
      cp "$dir/bin/fm-turnend-guard.sh" "$dir/bin/fm-codex-stop-park.sh"
    fi
    for scenario in silent system-message empty-object block error; do
      want=0
      : > "$dir/child.stdout"
      : > "$dir/child.stderr"
      case "$scenario" in
        system-message) printf '{"systemMessage":"foreign owner diagnostic"}\n' > "$dir/child.stdout" ;;
        empty-object) printf '{}\n' > "$dir/child.stdout" ;;
        block) want=2; printf 'continue supervision\n' > "$dir/child.stderr" ;;
        error)
          want=1
          printf 'guard diagnostic\n' > "$dir/child.stdout"
          printf 'guard failed\n' > "$dir/child.stderr"
          ;;
      esac
      cp "$dir/child.stdout" "$expected"
      if [ "$want" -eq 0 ] && [ ! -s "$expected" ]; then
        printf '{}\n' > "$expected"
      fi
      printf '%s' "$payload" | (cd "$dir" && \
        FM_TEST_OUTPUT_DIR="$dir" FM_TEST_OUTPUT_CODE="$want" bash -c "$command") \
        > "$stdout" 2> "$stderr"
      status=$?
      expect_code "$want" "$status" "Codex $route $scenario exit status"
      cmp -s "$expected" "$stdout" || fail "Codex $route $scenario changed stdout: $(cat "$stdout")"
      cmp -s "$dir/child.stderr" "$stderr" || fail "Codex $route $scenario changed stderr"
      [ "$(cat "$dir/payload")" = "$payload" ] || fail "Codex $route $scenario changed the payload"
      if [ "$route" = park ]; then
        [ "$(cat "$dir/route")" = 'fm-codex-stop-park.sh:--guard' ] || fail "Codex did not select the park guard"
      else
        [ "$(cat "$dir/route")" = 'fm-turnend-guard.sh:' ] || fail "Codex did not select the direct guard"
      fi
      if [ "$want" -eq 0 ]; then
        jq -e . "$stdout" >/dev/null || fail "Codex $route $scenario returned invalid JSON"
        jq -se 'length == 1 and (.[0] | type == "object")' "$stdout" >/dev/null \
          || fail "Codex $route $scenario returned more than one JSON document"
      fi
      pass ".codex Stop wrapper: $route $scenario preserves stdout, stderr and exit $want"
    done
  done
}

test_codex_hook_preserves_streams_without_login_logout_output() {
  local dir command fixture_login other child stdout stderr expected payload status fakebin tool
  dir=$(make_primary_dir "$TMP_ROOT/codex-output-primary")
  mark_codex_hook_root "$dir"
  command=$(jq -r '.hooks.Stop[0].hooks[0].command' "$ROOT/.codex/hooks.json")
  fixture_login="$TMP_ROOT/codex-output-login"
  other="$TMP_ROOT/codex-output-other"
  mkdir -p "$fixture_login" "$other/bin"
  cp "$ROOT/bin/fm-codex-hook.sh" "$other/bin/fm-codex-hook.sh"
  chmod +x "$other/bin/fm-codex-hook.sh"
  printf ':\n' > "$fixture_login/.bash_profile"
  printf "printf '\\033[H\\033[2J\\033[3J'\n" > "$fixture_login/.bash_logout"
  stdout="$TMP_ROOT/codex-output.stdout"
  stderr="$TMP_ROOT/codex-output.stderr"
  expected="$TMP_ROOT/codex-output.expected"
  printf '{}\n' > "$expected"
  payload='{"stop_hook_active":false}'

  # Assert the logout fixture is effective, so a green test cannot come from
  # a host that happens to have a quiet login shell.
  HOME="$fixture_login" BASH_ENV='' bash -lc 'exit 0' > "$stdout" 2> "$stderr"
  [ -s "$stdout" ] || fail "the Codex noisy logout fixture did not emit anything"

  codex_output_case() {
    local label=$1 cwd=$2 input=$3 want=$4
    shift 4
    printf '%s' "$input" | (cd "$cwd" && env HOME="$fixture_login" BASH_ENV='' ENV='' \
      FM_HOME="$dir" FM_ROOT_OVERRIDE='' FM_STATE_OVERRIDE="$dir/state" \
      FM_CONFIG_OVERRIDE="$dir/config" "$@" bash -c "$command") > "$stdout" 2> "$stderr"
    status=$?
    expect_code "$want" "$status" "Codex Stop wrapper $label must preserve its exit status"
    if [ "$want" -eq 0 ]; then
      cmp -s "$expected" "$stdout" || fail "Codex Stop wrapper $label emitted something other than one success object"
    else
      [ ! -s "$stdout" ] || fail "Codex Stop wrapper $label contaminated nonzero stdout"
    fi
  }

  codex_output_case idle "$dir" "$payload" 0
  [ ! -s "$stderr" ] || fail "idle Codex Stop wrapper emitted a diagnostic"
  : > "$dir/state/task1.meta"
  # Use the same blocking guard policy as run_hook. A Codex ancestor can
  # otherwise select the detached-watcher warning and return success.
  codex_output_case supervision-down "$dir" "$payload" 2 PATH="$BLIND_BIN:$PATH" CLAUDECODE=1
  assert_contains "$(cat "$stderr")" 'TURN WOULD END BLIND' "Codex Stop wrapper lost its continuation reason"
  codex_output_case already-active "$dir" '{"stop_hook_active":true}' 0 PATH="$BLIND_BIN:$PATH" CLAUDECODE=1
  codex_output_case empty-input "$dir" '' 0
  codex_output_case non-firstmate "$other" "$payload" 0
  child=$(make_crewmate_worktree_dir "$TMP_ROOT/codex-output-parent" "$TMP_ROOT/codex-output-child")
  mark_codex_hook_root "$child"
  codex_output_case child-worktree "$child" "$payload" 0
  printf '{' > "$dir/.codex/hooks.json"
  codex_output_case malformed-registration "$dir" "$payload" 0
  mark_codex_hook_root "$dir"
  chmod -x "$dir/bin/fm-turnend-guard.sh"
  if [ ! -x "$dir/bin/fm-turnend-guard.sh" ]; then
    codex_output_case nonexecutable-guard "$dir" "$payload" 0
  fi
  chmod +x "$dir/bin/fm-turnend-guard.sh"

  fakebin=$(fm_fakebin "$TMP_ROOT/codex-output-nojq")
  for tool in bash cat; do
    ln -s "$(command -v "$tool")" "$fakebin/$tool"
  done
  codex_output_case missing-jq "$dir" "$payload" 0 PATH="$fakebin"

  cat > "$dir/bin/fm-turnend-guard.sh" <<'EOF'
#!/usr/bin/env bash
cat >/dev/null
printf 'fixture guard failed\n' >&2
exit 7
EOF
  codex_output_case runtime-error "$dir" "$payload" 7
  [ "$(cat "$stderr")" = 'fixture guard failed' ] || fail "Codex Stop wrapper changed runtime-error stderr"

  fakebin=$(fm_fakebin "$TMP_ROOT/codex-output-inherited-path")
  printf '#!/usr/bin/env bash\nprintf "inherited PATH used\\n"\n' > "$fakebin/codex-path-probe"
  chmod +x "$fakebin/codex-path-probe"
  cat > "$dir/bin/fm-turnend-guard.sh" <<'EOF'
#!/usr/bin/env bash
cat >/dev/null
codex-path-probe >&2
EOF
  codex_output_case inherited-path "$dir" "$payload" 0 PATH="$fakebin:$PATH"
  [ "$(cat "$stderr")" = 'inherited PATH used' ] || fail "Codex Stop wrapper lost its inherited PATH"

  # Current primaries route through the optional park's synchronous guard.
  # Exercise that dispatch without registering or running a native park.
  cat > "$dir/bin/fm-codex-stop-park.sh" <<'EOF'
#!/usr/bin/env bash
[ "$#" -eq 1 ] && [ "$1" = --guard ] || exit 99
cat > "${FM_HOME:?}/park-payload"
printf 'fixture park guard\n' >&2
exit "${FM_TEST_PARK_CODE:-0}"
EOF
  chmod +x "$dir/bin/fm-codex-stop-park.sh"
  codex_output_case park-guard-allow "$dir" "$payload" 0
  [ "$(cat "$dir/park-payload")" = "$payload" ] || fail "Codex Stop wrapper changed the park guard payload"
  [ "$(cat "$stderr")" = 'fixture park guard' ] || fail "Codex Stop wrapper changed park guard stderr"
  codex_output_case park-guard-block "$dir" "$payload" 2 FM_TEST_PARK_CODE=2
  [ "$(cat "$stderr")" = 'fixture park guard' ] || fail "Codex Stop wrapper lost park guard continuation stderr"
  unset -f codex_output_case
  pass ".codex Stop wrapper: clean success JSON, inherited PATH, unchanged errors and continuation without logout output"
}

test_opencode_plugin_anchors_guard_to_worktree() {
  local plugin parent worktree_dir wrong_dir out status
  plugin="$ROOT/.opencode/plugins/fm-primary-turnend-guard.js"
  [ -f "$plugin" ] || fail "tracked OpenCode primary plugin is missing"
  parent="$TMP_ROOT/opencode-plugin-parent"
  git init -q "$parent"
  worktree_dir="$parent/nested/opencode-plugin-worktree"
  wrong_dir="$TMP_ROOT/opencode-plugin-cwd/subdir"
  mkdir -p "$worktree_dir/bin" "$wrong_dir"
  cat > "$worktree_dir/bin/fm-turnend-guard.sh" <<'EOF'
#!/usr/bin/env bash
cat >/dev/null
printf 'guard-fired\n' >&2
exit 2
EOF
  chmod +x "$worktree_dir/bin/fm-turnend-guard.sh"
  # Runtime module-format warnings are host noise; this assertion owns plugin output only.
  out=$(NODE_NO_WARNINGS=1 PLUGIN="$plugin" DIRECTORY="$wrong_dir" WORKTREE="$worktree_dir" node 2>&1 <<'EOF'
import { pathToFileURL } from "node:url";

const mod = await import(pathToFileURL(process.env.PLUGIN).href);
let promptBody = "";
const client = {
  session: {
    promptAsync: async (request) => {
      promptBody = request.body.parts[0].text;
    },
  },
};
const hooks = await mod.FmPrimaryTurnendGuard({
  client,
  directory: process.env.DIRECTORY,
  worktree: process.env.WORKTREE,
});
await hooks.event({ event: { type: "session.idle", properties: { sessionID: "session-test" } } });
if (!promptBody.startsWith("\u2063FIRSTMATE_OP: v1 turn-end-guard: ")) {
  console.error(`untyped operational prompt: ${promptBody}`);
  process.exit(1);
}
if (!promptBody.includes("guard-fired")) {
  console.error(`missing prompt body: ${promptBody}`);
  process.exit(1);
}
if (!promptBody.includes("watcher cycle is missing, failed, or unhealthy")) {
  console.error(`missing recovery-only preamble: ${promptBody}`);
  process.exit(1);
}
if (promptBody.includes("Resume supervision according to the session-start operating block")) {
  console.error(`ordinary continuity leaked into guard follow-up: ${promptBody}`);
  process.exit(1);
}
EOF
)
  status=$?
  expect_code 0 "$status" "OpenCode plugin must run the guard from worktree even when directory is elsewhere"
  [ -z "$out" ] || fail "OpenCode plugin worktree-root test printed output: $out"
  pass ".opencode primary plugin: guard path is anchored to worktree, not directory"
}

test_pi_extension_injects_once_per_logical_agent_run() {
  local repo home ext log out status
  repo="$TMP_ROOT/pi-logical-run-root"
  home="$TMP_ROOT/pi-logical-run-home"
  ext="$repo/.pi/extensions/fm-primary-turnend-guard.ts"
  log="$TMP_ROOT/pi-logical-run-guard.log"
  mkdir -p "$repo/.pi/extensions/lib" "$repo/bin" "$home/state"
  cp "$ROOT/.pi/extensions/fm-primary-turnend-guard.ts" "$ext"
  cp "$ROOT/.pi/extensions/lib/fm-operational-input.ts" "$repo/.pi/extensions/lib/fm-operational-input.ts"
  cp "$ROOT/bin/fm-operational-input.sh" "$repo/bin/fm-operational-input.sh"
  cp "$ROOT/bin/fm-bash-compat-lib.sh" "$repo/bin/fm-bash-compat-lib.sh"
  cat > "$repo/bin/fm-turnend-guard.sh" <<'SH'
#!/usr/bin/env bash
cat >/dev/null
printf 'guard\n' >> "${FM_GUARD_LOG:?}"
printf 'logical-run guard fired\n' >&2
exit 2
SH
  cat > "$repo/bin/fm-arm-pretool-check.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$repo/bin/fm-turnend-guard.sh" "$repo/bin/fm-arm-pretool-check.sh"
  out=$(PLUGIN="$ext" FM_HOME="$home" FM_GUARD_LOG="$log" node --input-type=module 2>&1 <<'EOF'
import { readFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

const handlers = new Map();
let prompts = 0;
const pi = {
  on(event, handler) {
    handlers.set(event, handler);
  },
  async sendUserMessage(message, options) {
    prompts += 1;
    if (!message.startsWith("\u2063FIRSTMATE_OP: v1 turn-end-guard: ")) throw new Error(`untyped operational prompt: ${message}`);
    if (!message.includes("TURN WOULD END BLIND")) throw new Error(`unexpected prompt: ${message}`);
    if (!message.includes("watcher cycle is missing, failed, or unhealthy")) throw new Error(`guard prompt omitted recovery-only state: ${message}`);
    if (message.includes("Resume supervision according to the session-start operating block")) throw new Error(`guard prompt used ordinary continuity: ${message}`);
    if (options?.deliverAs !== "followUp") throw new Error("guard prompt was not a follow-up");
    await handlers.get("agent_settled")?.({ type: "agent_settled" }, {});
  },
};
const mod = await import(pathToFileURL(process.env.PLUGIN).href);
mod.default(pi);
if (handlers.has("turn_end")) throw new Error("guard still treats internal Pi turns as logical runs");
const settled = handlers.get("agent_settled");
if (!settled) throw new Error("agent_settled handler was not registered");

await settled({ type: "agent_settled" }, {});
if (prompts !== 1) throw new Error(`no-tool run injected ${prompts} follow-ups`);

for (let i = 0; i < 3; i += 1) {
  await handlers.get("turn_end")?.({ type: "turn_end", turnIndex: i }, {});
}
await settled({ type: "agent_settled" }, {});
if (prompts !== 2) throw new Error(`multi-tool run produced ${prompts - 1} follow-ups`);

const guardRuns = readFileSync(process.env.FM_GUARD_LOG, "utf8").trim().split("\n").length;
if (guardRuns !== 2) throw new Error(`guard predicate ran ${guardRuns} times for two logical runs`);
EOF
)
  status=$?
  expect_code 0 "$status" "Pi guard must inject once for no-tool and multi-tool logical runs"
  [ -z "$out" ] || fail "Pi logical-run guard test printed output: $out"
  pass ".pi primary extension: no-tool and multi-tool runs each inject exactly one guard follow-up"
}

test_pi_extension_retries_after_followup_delivery_failure() {
  local repo home ext out status
  repo="$TMP_ROOT/pi-delivery-failure-root"
  home="$TMP_ROOT/pi-delivery-failure-home"
  ext="$repo/.pi/extensions/fm-primary-turnend-guard.ts"
  mkdir -p "$repo/.pi/extensions/lib" "$repo/bin" "$home/state"
  cp "$ROOT/.pi/extensions/fm-primary-turnend-guard.ts" "$ext"
  cp "$ROOT/.pi/extensions/lib/fm-operational-input.ts" "$repo/.pi/extensions/lib/fm-operational-input.ts"
  cp "$ROOT/bin/fm-operational-input.sh" "$repo/bin/fm-operational-input.sh"
  cp "$ROOT/bin/fm-bash-compat-lib.sh" "$repo/bin/fm-bash-compat-lib.sh"
  cat > "$repo/bin/fm-turnend-guard.sh" <<'SH'
#!/usr/bin/env bash
cat >/dev/null
printf 'delivery failure guard\n' >&2
exit 2
SH
  cat > "$repo/bin/fm-arm-pretool-check.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$repo/bin/fm-turnend-guard.sh" "$repo/bin/fm-arm-pretool-check.sh"
  out=$(PLUGIN="$ext" FM_HOME="$home" node --input-type=module 2>&1 <<'EOF'
import { pathToFileURL } from "node:url";

const handlers = new Map();
let attempts = 0;
const pi = {
  on(event, handler) {
    handlers.set(event, handler);
  },
  async sendUserMessage() {
    attempts += 1;
    if (attempts === 1) throw new Error("synthetic delivery failure");
    await handlers.get("agent_settled")?.({ type: "agent_settled" }, {});
  },
};
const mod = await import(pathToFileURL(process.env.PLUGIN).href);
mod.default(pi);
const settled = handlers.get("agent_settled");
await settled({ type: "agent_settled" }, {});
await settled({ type: "agent_settled" }, {});
if (attempts !== 2) throw new Error(`expected delivery retry, saw ${attempts} attempts`);
EOF
)
  status=$?
  expect_code 0 "$status" "Pi guard latch must reset after follow-up delivery failure"
  [ -z "$out" ] || fail "Pi delivery-failure guard test printed output: $out"
  pass ".pi primary extension: delivery failure resets the logical-run latch"
}

# A Pi command started from inside the live session, such as the `pi --help`
# capability probe, auto-loads this extension too and passes the ancestor walk
# in lockOwnership. Its pid dies at once, so the marker must stay on the live
# session above it, while a dead or foreign marker pid is still replaced.
test_pi_extension_keeps_marker_of_live_ancestor_session() {
  local repo home ext marker_case out status
  repo="$TMP_ROOT/pi-marker-guard-root"
  home="$TMP_ROOT/pi-marker-guard-home"
  ext="$repo/.pi/extensions/fm-primary-turnend-guard.ts"
  mkdir -p "$repo/.pi/extensions/lib" "$repo/bin" "$home/state"
  cp "$ROOT/.pi/extensions/fm-primary-turnend-guard.ts" "$ext"
  cp "$ROOT/.pi/extensions/lib/fm-operational-input.ts" "$repo/.pi/extensions/lib/fm-operational-input.ts"
  cp "$ROOT/bin/fm-operational-input.sh" "$repo/bin/fm-operational-input.sh"
  cp "$ROOT/bin/fm-bash-compat-lib.sh" "$repo/bin/fm-bash-compat-lib.sh"
  for marker_case in nested dead foreign fresh; do
    rm -f "$home/state/.pi-turnend-extension-loaded"
    out=$(PLUGIN="$ext" FM_HOME="$home" MARKER_CASE="$marker_case" node --input-type=module 2>&1 <<'EOF'
import { spawn, spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

const marker = `${process.env.FM_HOME}/state/.pi-turnend-extension-loaded`;
const version = `sha256:${createHash("sha256").update(readFileSync(process.env.PLUGIN)).digest("hex")}`;
// The lock names the parent of this process: a live strict ancestor, exactly where
// the real session sits above a nested `pi --help`.
writeFileSync(`${process.env.FM_HOME}/state/.lock`, `${process.ppid}\n`);

const handlers = new Map();
const pi = {
  on(event, handler) {
    handlers.set(event, handler);
  },
  async sendUserMessage() {},
};
async function load() {
  const mod = await import(pathToFileURL(process.env.PLUGIN).href);
  mod.default(pi);
}
function expectBoundToThisProcess(label) {
  const content = readFileSync(marker, "utf8");
  if (content !== `${version}\n${process.pid}\n`) {
    throw new Error(`${label}: marker was not bound to this process: ${JSON.stringify(content)}`);
  }
}
function pidAlive(pid) {
  try {
    process.kill(Number(pid), 0);
    return true;
  } catch {
    return false;
  }
}

switch (process.env.MARKER_CASE) {
  case "nested": {
    const before = `${version}\n${process.ppid}\n`;
    writeFileSync(marker, before);
    await load();
    // "reload" exercises the session_start write path without a startup digest.
    await handlers.get("session_start")?.({ type: "session_start", reason: "reload" }, {});
    const after = readFileSync(marker, "utf8");
    if (after !== before) throw new Error(`nested load replaced the marker of the live session: ${JSON.stringify(after)}`);
    break;
  }
  case "dead": {
    const dead = spawnSync(process.execPath, ["-e", "0"], { stdio: "ignore" }).pid;
    if (!dead || pidAlive(dead)) throw new Error(`could not produce a dead pid (got ${dead})`);
    writeFileSync(marker, `${version}\n${dead}\n`);
    await load();
    expectBoundToThisProcess("marker on a dead pid");
    break;
  }
  case "foreign": {
    const foreign = spawn(process.execPath, ["-e", "setInterval(() => {}, 1000)"], { stdio: "ignore" });
    try {
      writeFileSync(marker, `${version}\n${foreign.pid}\n`);
      await load();
      expectBoundToThisProcess("marker on a live non-ancestor pid");
    } finally {
      foreign.kill("SIGTERM");
    }
    break;
  }
  case "fresh": {
    if (existsSync(marker)) throw new Error("fresh case started with a marker present");
    await load();
    expectBoundToThisProcess("fresh load");
    break;
  }
  default:
    throw new Error(`unknown marker case: ${process.env.MARKER_CASE}`);
}
EOF
)
    status=$?
    [ "$status" = 0 ] || fail "Pi turn-end marker guard failed for the '$marker_case' case (exit $status): $out"
    [ -z "$out" ] || fail "Pi turn-end marker guard '$marker_case' case printed output: $out"
  done
  pass ".pi primary extension: a nested load keeps the live session's turn-end marker"
}

# On Windows the session lock may hold a tagged win:<pid> (bin/fm-session-lock-lib.sh),
# and native Node sees that Windows pid directly. The extension records its marker
# for an owned or dead tagged holder and never for a live other one, while a
# malformed tag, and any tag off Windows, stays no identity at all. The platform is
# set per case so every host exercises both sides.
test_pi_extension_reads_a_windows_tagged_session_lock() {
  local repo home ext out status
  repo="$TMP_ROOT/pi-tagged-lock-root"
  home="$TMP_ROOT/pi-tagged-lock-home"
  ext="$repo/.pi/extensions/fm-primary-turnend-guard.ts"
  mkdir -p "$repo/.pi/extensions/lib" "$repo/bin" "$home/state"
  cp "$ROOT/.pi/extensions/fm-primary-turnend-guard.ts" "$ext"
  cp "$ROOT/.pi/extensions/lib/fm-operational-input.ts" "$repo/.pi/extensions/lib/fm-operational-input.ts"
  cp "$ROOT/bin/fm-operational-input.sh" "$repo/bin/fm-operational-input.sh"
  out=$(PLUGIN="$ext" FM_HOME="$home" node --input-type=module 2>&1 <<'EOF'
import { spawn, spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { existsSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

const marker = `${process.env.FM_HOME}/state/.pi-turnend-extension-loaded`;
const lock = `${process.env.FM_HOME}/state/.lock`;
const version = `sha256:${createHash("sha256").update(readFileSync(process.env.PLUGIN)).digest("hex")}`;
const platform = Object.getOwnPropertyDescriptor(process, "platform");
let loads = 0;
async function loadOn(name) {
  rmSync(marker, { force: true });
  Object.defineProperty(process, "platform", { ...platform, value: name });
  try {
    const mod = await import(`${pathToFileURL(process.env.PLUGIN).href}?tagged=${(loads += 1)}`);
    mod.default({ on() {}, async sendUserMessage() {} });
  } finally {
    Object.defineProperty(process, "platform", platform);
  }
}

const dead = spawnSync(process.execPath, ["-e", "0"], { stdio: "ignore" }).pid;
const other = spawn(process.execPath, ["-e", "setInterval(() => {}, 1000)"], { stdio: "ignore" });
try {
  const cases = [
    ["win32", `win:${process.pid}`, true, "an owned tagged lock"],
    ["win32", `win:${dead}`, true, "a dead tagged holder"],
    ["win32", `win:${other.pid}`, false, "a live other tagged holder"],
    ["win32", `${process.pid}`, true, "an owned local lock"],
    ["win32", "win:", false, "a bare tag"],
    ["win32", `win:${process.pid}x`, false, "a tag with trailing junk"],
    ["win32", `WIN:${process.pid}`, false, "a differently cased tag"],
    ["win32", "win:1", false, "a tagged pid 1"],
    ["linux", `win:${process.pid}`, false, "a tagged lock off Windows"],
    ["linux", `${process.pid}`, true, "an owned local lock off Windows"],
  ];
  for (const [name, value, expectMarker, label] of cases) {
    writeFileSync(lock, `${value}\n`);
    await loadOn(name);
    if (!expectMarker) {
      if (existsSync(marker)) throw new Error(`${label} (${name}) recorded a marker: ${readFileSync(marker, "utf8")}`);
      continue;
    }
    const content = existsSync(marker) ? readFileSync(marker, "utf8") : "";
    if (content !== `${version}\n${process.pid}\n`) {
      throw new Error(`${label} (${name}) did not record this process's marker: ${JSON.stringify(content)}`);
    }
  }
} finally {
  other.kill("SIGTERM");
}
EOF
)
  status=$?
  [ "$status" = 0 ] || fail "Pi turn-end guard misread a Windows-tagged session lock (exit $status): $out"
  [ -z "$out" ] || fail "Pi turn-end tagged-lock case printed output: $out"
  pass ".pi primary extension: the turn-end guard reads a Windows-tagged session lock only on Windows"
}

# --- --claude cooperative mode -----------------------------------------------
# With stop_hook_active=false, Claude cooperates with the Stop-owned auto-arm:
# allow on health, live owner
# claim, or a fresh rewake epoch; bounded re-block only when none materialize.

run_hook_claude() {
  local dir=$1 stop_active=$2 home
  home=$(cd "$dir" && pwd)
  jq -nc --arg t "$home/stop-transcript.jsonl" --argjson active "$stop_active" \
    '{session_id:"sess-claude-mode",stop_hook_active:$active,transcript_path:$t}' \
    | CLAUDECODE=1 FM_HOME="$home" bash "$dir/bin/fm-turnend-guard.sh" --claude 2>&1
}

seed_claude_failure() {
  local dir=$1 outcome=${2:-failed-suppressed}
  : > "$dir/state/.claude-autoarm-failure-notified"
  printf 'epoch=3 owner_pid=999 outcome=%s updated_at=1\n' "$outcome" > "$dir/state/.claude-autoarm-epoch"
  fm_touch_epoch "$(( $(date +%s) - 3600 ))" "$dir/state/.claude-autoarm-epoch"
}

seed_claude_budget() {
  local dir=$1 count=$2 epoch=${3:-2}
  printf 'session=sess-claude-mode\ncount=%s\nepoch=%s\n' "$count" "$epoch" > "$dir/state/.turnend-claude-blocks"
}

record_autoarm_owner() {
  local dir=$1 pid=$2
  mkdir -p "$dir/state/.claude-autoarm.lock"
  printf '%s\n' "$pid" > "$dir/state/.claude-autoarm.lock/pid"
  printf 'autoarm\n' > "$dir/state/.claude-autoarm.lock/role"
}

install_integrated_autoarm() {
  local dir=$1
  cp "$ROOT/bin/fm-claude-stop-autoarm.sh" "$dir/bin/fm-claude-stop-autoarm.sh"
  cp "$ROOT/bin/fm-primary-scope-lib.sh" "$dir/bin/fm-primary-scope-lib.sh"
  cp "$ROOT/bin/fm-bash-compat-lib.sh" "$dir/bin/fm-bash-compat-lib.sh"
  cp "$ROOT/bin/fm-supervision-lib.sh" "$dir/bin/fm-supervision-lib.sh"
  cp "$ROOT/bin/fm-wake-lib.sh" "$dir/bin/fm-wake-lib.sh"
  cp "$ROOT/bin/fm-path-lib.sh" "$dir/bin/fm-path-lib.sh"
  cp "$ROOT/bin/fm-hook-host-lib.sh" "$dir/bin/fm-hook-host-lib.sh"
  cp "$ROOT/bin/fm-session-lock-lib.sh" "$dir/bin/fm-session-lock-lib.sh"
  cp "$ROOT/bin/fm-session-process.py" "$dir/bin/fm-session-process.py"
  cp "$ROOT/bin/fm-cursor-lib.sh" "$dir/bin/fm-cursor-lib.sh"
  # Launch probe sibling of fm-cursor-lib.sh; keep it next to the copy so a
  # fixture that ever verifies an executable does not source a missing file.
  cp "$ROOT/bin/fm-timeout-lib.sh" "$dir/bin/fm-timeout-lib.sh"
  cp "$ROOT/bin/fm-lock.sh" "$dir/bin/fm-lock.sh"
  cp "$ROOT/bin/fm-supervision-engine-lib.sh" "$dir/bin/fm-supervision-engine-lib.sh"
  chmod +x "$dir/bin/fm-claude-stop-autoarm.sh" "$dir/bin/fm-lock.sh"
  ln -s /bin/bash "$dir/fake-claude"
  # These cases drive the watcher arm, so the home opts out of the supervision
  # host a Claude home otherwise runs by default.
  mkdir -p "$dir/config"
  : > "$dir/config/supervision-host-off"
}

run_integrated_autoarm() {
  local dir=$1 home
  home=$(cd "$dir" && pwd)
  # shellcheck disable=SC2016 # the fake harness expands FM_HOME inside its child shell.
  jq -nc --arg t "$home/stop-transcript.jsonl" \
    '{session_id:"sess-claude-mode",stop_hook_active:false,transcript_path:$t}' \
    | FM_HOME="$home" "$dir/fake-claude" -c '
        printf "%s\n" "$$" > "$FM_HOME/state/.lock"
        "$FM_HOME/bin/fm-claude-stop-autoarm.sh"
      ' 2>&1
}

# The same real hook, fired from a harness-named process that does NOT write
# state/.lock: whoever already holds that lock decides whether this firing is
# the owning session's or a competing one.
run_integrated_autoarm_unowned() {
  local dir=$1 home
  home=$(cd "$dir" && pwd)
  # shellcheck disable=SC2016 # the fake harness expands FM_HOME inside its child shell.
  printf '{"session_id":"sess-claude-mode","stop_hook_active":false}\n' \
    | FM_HOME="$home" "$dir/fake-claude" -c '"$FM_HOME/bin/fm-claude-stop-autoarm.sh"' 2>&1
}

write_integrated_failed_arm() {
  local dir=$1
  cat > "$dir/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
printf 'watcher: FAILED - persistent fixture failure\n'
exit 1
SH
  chmod +x "$dir/bin/fm-watch-arm.sh"
}

# Active-hook stops cannot leave the home blind when no auto-arm owns recovery.
test_parked_home_requires_monitoring() {
  local variant dir out status
  for variant in missing afk; do
    dir=$(make_primary_dir "$TMP_ROOT/parked-unmonitored-$variant")
    : > "$dir/state/task.meta"
    printf 'paused [at=1]: waiting for external completion\n' > "$dir/state/task.status"
    [ "$variant" != afk ] || : > "$dir/state/.afk"
    out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=0 run_hook_claude "$dir" true); status=$?
    expect_code 2 "$status" "parked $variant home must repair absent monitoring: $out"
    assert_contains "$out" "TURN WOULD END BLIND" "parked $variant home lost its monitoring failure"
  done
  pass "parked homes with inert auto-arm or dead away daemon retain supervision repair"
}

test_hook_claude_mode_reblocks_stop_hook_active_when_unhealthy() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-reblock")
  : > "$dir/state/task1.meta"
  out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=200 run_hook_claude "$dir" true); status=$?
  expect_code 2 "$status" "--claude must recover missing monitoring even after stop_hook_active"
  assert_contains "$out" "TURN WOULD END BLIND" "unclaimed recovery must explain the blind stop"
  assert_contains "$out" "Stop-owned auto-arm did not claim" "the repair must name missing auto-arm ownership"
  pass "fm-turnend-guard --claude: active-hook stop cannot reopen the blind-supervision window"
}

test_hook_claude_mode_reblocks_x_mode_without_tasks() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-x-mode")
  : > "$dir/state/x-watch.check.sh"
  out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=200 run_hook_claude "$dir" false); status=$?
  expect_code 2 "$status" "--claude mode must re-block an X-mode-only stop when no auto-arm claims recovery"
  assert_contains "$out" "X-mode relay polling needs supervision" "--claude X-mode re-block must name the active supervision need"
  [ -f "$dir/state/.turnend-claude-blocks" ] || fail "--claude X-mode re-block must consume the shared block budget"
  pass "fm-turnend-guard --claude: X-mode-only homes re-block when auto-arm recovery is absent"
}

test_hook_claude_mode_allows_when_autoarm_owner_alive() {
  local dir pid out out2 status status2 count count2
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-owner")
  : > "$dir/state/task1.meta"
  seed_claude_failure "$dir"
  seed_claude_budget "$dir" 3
  sleep 60 &
  pid=$!
  record_autoarm_owner "$dir" "$pid"
  out=$(run_hook_claude "$dir" false); status=$?
  count=$(sed -n '2s/^count=//p' "$dir/state/.turnend-claude-blocks")
  out2=$(run_hook_claude "$dir" false); status2=$?
  count2=$(sed -n '2s/^count=//p' "$dir/state/.turnend-claude-blocks")
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 0 "$status" "--claude mode must allow when the auto-arm owner process is alive"
  expect_code 0 "$status2" "--claude mode must keep allowing the same live auto-arm epoch"
  [ -z "$out" ] || fail "--claude owner-claimed allow produced output: $out"
  [ -z "$out2" ] || fail "repeated same-owner allow produced output: $out2"
  [ "$count" = 4 ] || fail "new live auto-arm epoch did not advance failure progression from 3 to 4: $count"
  [ "$count2" = 4 ] || fail "repeated observation advanced the same auto-arm epoch twice: $count2"
  assert_present "$dir/state/.claude-autoarm-failure-notified" "live auto-arm owner cleared the failure episode"
  assert_absent "$dir/state/.claude-autoarm-failure-alarmed" "live automatic continuation emitted the attended fail-open alarm"
  pass "fm-turnend-guard --claude: a live arming epoch advances once and repeated observation is idempotent"
}

test_hook_claude_mode_repeated_failed_to_arming_interleavings_reach_fail_open() {
  local dir out status pid i count epoch
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-arming-interleavings")
  : > "$dir/state/task1.meta"
  : > "$dir/state/.claude-autoarm-failure-notified"
  printf 'epoch=3 owner_pid=999 outcome=failed updated_at=%s\n' "$(date +%s)" > "$dir/state/.claude-autoarm-epoch"
  out=$(run_hook_claude "$dir" false); status=$?
  expect_code 0 "$status" "the first verified failed epoch must own its automatic handoff"

  epoch=3
  for i in 1 2 3 4; do
    epoch=$((epoch + 1))
    sleep 60 &
    pid=$!
    record_autoarm_owner "$dir" "$pid"
    printf 'epoch=%s owner_pid=%s outcome=arming updated_at=%s\n' "$epoch" "$pid" "$(date +%s)" > "$dir/state/.claude-autoarm-epoch"
    out=$(run_hook_claude "$dir" false); status=$?
    expect_code 0 "$status" "active arming epoch $i must own its Stop while advancing the failure budget"
    count=$(sed -n '2s/^count=//p' "$dir/state/.turnend-claude-blocks")
    [ "$count" = "$i" ] || fail "arming epoch $i produced non-monotonic count $count"
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    rm -rf "$dir/state/.claude-autoarm.lock"
    epoch=$((epoch + 1))
    printf 'epoch=%s owner_pid=999 outcome=failed-suppressed updated_at=%s\n' "$epoch" "$(date +%s)" > "$dir/state/.claude-autoarm-epoch"
  done

  out=$(run_hook_claude "$dir" false); status=$?
  expect_code 0 "$status" "repeated failed-to-arming interleavings must reach terminal fail-open"
  assert_contains "$out" 'FIRSTMATE SUPERVISION IS GENUINELY DOWN' "arming interleavings stalled before the bounded fail-open"
  assert_present "$dir/state/.claude-autoarm-failure-alarmed" "arming interleavings did not consume the one-time alarm"
  pass "fm-turnend-guard --claude: repeated failed-to-arming races make bounded monotonic progress"
}

test_hook_claude_mode_terminal_boundary_excludes_starting_owner() {
  local dir fakebin ready release once guard_out guard_status auto_out auto_status guard_pid
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-terminal-boundary")
  : > "$dir/state/task1.meta"
  : > "$dir/state/.claude-autoarm-failure-notified"
  printf 'epoch=3 owner_pid=999 outcome=failed-suppressed updated_at=%s\n' "$(date +%s)" > "$dir/state/.claude-autoarm-epoch"
  seed_claude_budget "$dir" 4 3
  install_integrated_autoarm "$dir"
  write_integrated_failed_arm "$dir"
  fakebin="$dir/fakebin"
  ready="$dir/terminal-ready"
  release="$dir/terminal-release"
  once="$dir/terminal-once"
  guard_out="$dir/guard.out"
  guard_status="$dir/guard.status"
  mkdir -p "$fakebin"
  mkfifo "$ready" "$release"
  cat > "$fakebin/cat" <<'SH'
#!/usr/bin/env bash
if [ "$1" = "$FM_TERMINAL_ROLE_PATH" ] \
  && [ "$(/bin/cat "$1" 2>/dev/null || true)" = terminal-check ] \
  && (set -C; : > "$FM_TERMINAL_ONCE") 2>/dev/null; then
  printf 'ready\n' > "$FM_TERMINAL_READY"
  IFS= read -r _ < "$FM_TERMINAL_RELEASE"
fi
exec /bin/cat "$@"
SH
  chmod +x "$fakebin/cat"
  (
    printf '{"stop_hook_active":false,"session_id":"sess-claude-mode"}' \
      | PATH="$fakebin:$PATH" \
        FM_TERMINAL_ROLE_PATH="$dir/state/.claude-autoarm.lock/role" \
        FM_TERMINAL_READY="$ready" \
        FM_TERMINAL_RELEASE="$release" \
        FM_TERMINAL_ONCE="$once" \
        CLAUDECODE=1 FM_HOME="$dir" bash "$dir/bin/fm-turnend-guard.sh" --claude \
          > "$guard_out" 2>&1
    printf '%s\n' "$?" > "$guard_status"
  ) &
  guard_pid=$!
  IFS= read -r _ < "$ready"
  auto_out=$(run_integrated_autoarm "$dir"); auto_status=$?
  printf 'release\n' > "$release"
  wait "$guard_pid"
  expect_code 0 "$auto_status" "an owner starting inside the terminal window must lose the existing owner boundary"
  [ -z "$auto_out" ] || fail "excluded terminal-window owner produced output: $auto_out"
  assert_absent "$dir/state/arm-ran" "excluded terminal-window owner started an arm cycle"
  expect_code 0 "$(cat "$guard_status")" "terminal boundary guard must complete without deadlock"
  assert_contains "$(cat "$guard_out")" 'FIRSTMATE SUPERVISION IS GENUINELY DOWN' "terminal boundary did not produce the one-time alarm"
  assert_absent "$dir/state/.claude-autoarm.lock" "terminal boundary left its owner lock behind"
  pass "fm-turnend-guard --claude: terminal owner boundary excludes a concurrent start without deadlock"
}

test_hook_claude_mode_allows_on_fresh_rewake_epoch() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-epoch")
  : > "$dir/state/task1.meta"
  printf 'epoch=3 owner_pid=999 outcome=rewake updated_at=%s\n' "$(date +%s)" > "$dir/state/.claude-autoarm-epoch"
  out=$(run_hook_claude "$dir" false); status=$?
  expect_code 0 "$status" "--claude mode must allow the stop whose rewake the auto-arm already owns"
  [ -z "$out" ] || fail "--claude rewake-epoch allow produced output: $out"
  pass "fm-turnend-guard --claude: fresh rewake epoch prevents a duplicate continuation for the same event"
}

# The 2026-08-14 lapse: a cycle armed, delivered one rewake, exited, and left its
# owner lock behind holding a live pid. Both Stop participants read that lock as
# "recovery is already under way", so with work in flight and a beacon 40 minutes
# cold every turn ended blind and nothing re-armed. A stale ledger outcome for
# the lock's own pid is the proof that no decision is in flight any more.
test_hook_claude_mode_blocks_on_abandoned_autoarm_claim() {
  local dir out status pid
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-abandoned-claim")
  : > "$dir/state/task1.meta"
  : > "$dir/state/task2.meta"
  sleep 60 &
  pid=$!
  record_autoarm_owner "$dir" "$pid"
  printf 'epoch=464 owner_pid=%s outcome=rewake updated_at=1\n' "$pid" > "$dir/state/.claude-autoarm-epoch"
  fm_touch_epoch "$(( $(date +%s) - 3600 ))" "$dir/state/.claude-autoarm-epoch"
  out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=200 run_hook_claude "$dir" false); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 2 "$status" "an owner lock left behind by a finished claim must not pass for recovery under way"
  assert_contains "$out" "TURN WOULD END BLIND" "abandoned-claim block must carry the blind-turn banner"
  assert_contains "$out" "2 task(s) in flight" "abandoned-claim block must name the unsupervised work"
  pass "fm-turnend-guard --claude: an abandoned auto-arm claim no longer allows a blind stop (incident regression)"
}

# The ledger-blind variant of the same lapse: a session teardown killed the claim's
# process group before it could record any outcome, so its entry still reads
# "arming" - in flight however old, by contract - while the recorded pid now belongs
# to an unrelated live process. The identity the claim wrote into its own lock is
# the only thing that separates that from a real arm still running.
test_hook_claude_mode_blocks_on_pid_reused_arming_claim() {
  local dir out status pid identity
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-reused-pid-claim")
  : > "$dir/state/task1.meta"
  : > "$dir/state/task2.meta"
  sleep 60 &
  pid=$!
  record_autoarm_owner "$dir" "$pid"
  # The claim recorded ITS OWN identity; this test shell now stands in for the
  # unrelated process that inherited the number.
  identity=$(fm_test_pid_identity "$$") || fail "could not compute a claim pid-identity"
  printf '%s\n' "$identity" > "$dir/state/.claude-autoarm.lock/pid-identity"
  printf 'epoch=464 owner_pid=%s outcome=arming updated_at=1\n' "$pid" > "$dir/state/.claude-autoarm-epoch"
  fm_touch_epoch "$(( $(date +%s) - 3600 ))" "$dir/state/.claude-autoarm-epoch"
  : > "$dir/state/.last-watcher-beat"
  out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=200 run_hook_claude "$dir" false); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 2 "$status" "a claim whose recorded identity no longer matches its live pid must not pass for recovery under way"
  assert_contains "$out" "TURN WOULD END BLIND" "reused-pid claim block must carry the blind-turn banner"
  assert_contains "$out" "2 task(s) in flight" "reused-pid claim block must name the unsupervised work"
  pass "fm-turnend-guard --claude: a claim whose pid was reused stops counting as recovery even while its entry reads arming"
}

# The legacy stuck-arming shape (the 2026-08-26 flap): a live identity-matched
# lock-holding owner frozen at arming past grace with a beacon just as stale
# must not count as recovery under way.
test_hook_claude_mode_blocks_on_stuck_arming_claim() {
  local dir out status pid identity
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-stuck-arming-claim")
  : > "$dir/state/task1.meta"
  : > "$dir/state/task2.meta"
  sleep 60 &
  pid=$!
  record_autoarm_owner "$dir" "$pid"
  identity=$(fm_test_pid_identity "$pid") || fail "could not compute a claim pid-identity"
  printf '%s\n' "$identity" > "$dir/state/.claude-autoarm.lock/pid-identity"
  printf 'epoch=464 owner_pid=%s outcome=arming updated_at=1\n' "$pid" > "$dir/state/.claude-autoarm-epoch"
  fm_touch_epoch "$(( $(date +%s) - 3600 ))" "$dir/state/.claude-autoarm-epoch"
  touch -t 202001010000 "$dir/state/.last-watcher-beat"
  out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=200 run_hook_claude "$dir" false); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 2 "$status" "a live owner stuck arming past grace with a stale beacon must not pass for recovery under way"
  assert_contains "$out" "TURN WOULD END BLIND" "stuck-arming claim block must carry the blind-turn banner"
  assert_contains "$out" "2 task(s) in flight" "stuck-arming claim block must name the unsupervised work"
  pass "fm-turnend-guard --claude: a hung owner frozen at arming with no watcher beat no longer allows a blind stop"
}

# The generation model's ownership proof: a live open ledger claim (two-line
# entry, identity-matched owner descending from the session-lock pid, watcher
# still beating) owns recovery with no owner lock held at all.
test_hook_claude_mode_allows_on_open_generation_claim() {
  local dir out status pid identity
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-open-generation")
  : > "$dir/state/task1.meta"
  printf '%s\n' "$$" > "$dir/state/.lock"
  sleep 60 &
  pid=$!
  identity=$(fm_test_pid_identity "$pid") || fail "could not compute a claim pid-identity"
  printf 'epoch=464 owner_pid=%s outcome=arming updated_at=1\n%s\n' "$pid" "$identity" \
    > "$dir/state/.claude-autoarm-epoch"
  fm_touch_epoch "$(( $(date +%s) - 3600 ))" "$dir/state/.claude-autoarm-epoch"
  : > "$dir/state/.last-watcher-beat"
  [ ! -e "$dir/state/.claude-autoarm.lock" ] || fail "this case must start with no owner lock at all"
  out=$(run_hook_claude "$dir" false); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 0 "$status" "--claude mode must allow when a live open generation claim owns recovery"
  [ -z "$out" ] || fail "open-generation-claim allow produced output: $out"
  pass "fm-turnend-guard --claude: a live open generation claim owns recovery with no lock held"
}

# The same claim gone stuck (entry and beacon both past grace) stops counting
# as recovery even though its owner is alive and identity-matched.
test_hook_claude_mode_blocks_on_stuck_generation_claim() {
  local dir out status pid identity
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-stuck-generation")
  : > "$dir/state/task1.meta"
  : > "$dir/state/task2.meta"
  sleep 60 &
  pid=$!
  identity=$(fm_test_pid_identity "$pid") || fail "could not compute a claim pid-identity"
  printf 'epoch=464 owner_pid=%s outcome=arming updated_at=1\n%s\n' "$pid" "$identity" \
    > "$dir/state/.claude-autoarm-epoch"
  fm_touch_epoch "$(( $(date +%s) - 3600 ))" "$dir/state/.claude-autoarm-epoch"
  touch -t 202001010000 "$dir/state/.last-watcher-beat"
  out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=200 run_hook_claude "$dir" false); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 2 "$status" "a stuck generation claim must not pass for recovery under way"
  assert_contains "$out" "TURN WOULD END BLIND" "stuck-generation-claim block must carry the blind-turn banner"
  assert_contains "$out" "2 task(s) in flight" "stuck-generation-claim block must name the unsupervised work"
  pass "fm-turnend-guard --claude: a stuck generation claim no longer allows a blind stop"
}

# The same abandoned claim on the terminal path: stepping aside for it allowed the
# stop silently AND spent no attended alarm, so a genuinely broken automatic
# mechanism stayed invisible. The guard must clear the claim and finish instead.
test_hook_claude_mode_terminal_fail_open_clears_abandoned_claim() {
  local dir out status pid
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-abandoned-terminal")
  : > "$dir/state/task1.meta"
  : > "$dir/state/.claude-autoarm-failure-notified"
  seed_claude_budget "$dir" 4 3
  sleep 60 &
  pid=$!
  record_autoarm_owner "$dir" "$pid"
  printf 'epoch=3 owner_pid=%s outcome=failed-suppressed updated_at=1\n' "$pid" > "$dir/state/.claude-autoarm-epoch"
  fm_touch_epoch "$(( $(date +%s) - 3600 ))" "$dir/state/.claude-autoarm-epoch"
  out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=200 run_hook_claude "$dir" false); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 0 "$status" "the verified attended fail-open still ends the turn once it is spent"
  assert_contains "$out" 'FIRSTMATE SUPERVISION IS GENUINELY DOWN' "an abandoned claim suppressed the episode's attended alarm"
  assert_present "$dir/state/.claude-autoarm-failure-alarmed" "abandoned-claim terminal path did not consume the one-time alarm"
  assert_absent "$dir/state/.claude-autoarm.lock" "abandoned-claim terminal path left the stale claim in place"
  assert_absent "$dir/state/.claude-autoarm.lock.steal" "abandoned-claim reclaim left its serialization mutex behind"
  pass "fm-turnend-guard --claude: the terminal path clears an abandoned claim instead of stepping aside silently"
}

test_hook_claude_mode_preserves_fresh_failed_progression() {
  local dir out status count
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-failed-epoch")
  : > "$dir/state/task1.meta"
  : > "$dir/state/.claude-autoarm-failure-notified"
  printf 'epoch=3 owner_pid=999 outcome=failed updated_at=%s\n' "$(date +%s)" > "$dir/state/.claude-autoarm-epoch"
  out=$(run_hook_claude "$dir" false); status=$?
  expect_code 0 "$status" "the first fresh failed epoch must count as its automatic continuation"
  [ -z "$out" ] || fail "fresh failed-epoch allow produced output: $out"
  assert_present "$dir/state/.turnend-claude-blocks" "fresh failed epoch did not preserve bounded progression"
  count=$(sed -n '2s/^count=//p' "$dir/state/.turnend-claude-blocks")
  [ "$count" = 0 ] || fail "the owned first failed epoch must not consume a blocked-stop count, got $count"
  printf 'epoch=4 owner_pid=999 outcome=failed-suppressed updated_at=%s\n' "$(date +%s)" > "$dir/state/.claude-autoarm-epoch"
  out=$(run_hook_claude "$dir" false); status=$?
  expect_code 2 "$status" "a later fresh failed epoch must consume the bounded progression"
  assert_absent "$dir/state/.claude-autoarm-failure-alarmed" "fresh failure progression emitted the attended fail-open alarm too early"
  count=$(sed -n '2s/^count=//p' "$dir/state/.turnend-claude-blocks")
  [ "$count" = 1 ] || fail "the later failed epoch must advance the blocked-stop count, got $count"
  pass "fm-turnend-guard --claude: fresh failed epochs preserve and advance monotonic fail-open progression"
}

test_hook_claude_mode_integrated_monotonic_fail_open() {
  local dir out status guard_out guard_status i pid identity count
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-integrated-fail-open")
  : > "$dir/state/task1.meta"
  install_integrated_autoarm "$dir"
  write_integrated_failed_arm "$dir"

  # Parallel hooks for one Claude Stop read the same transcript event.
  printf '{"type":"assistant","message":{"content":"first failed arm"}}\n' > "$dir/stop-transcript.jsonl"
  out=$(run_integrated_autoarm "$dir"); status=$?
  expect_code 2 "$status" "the first exhausted auto-arm cycle must emit its one failure notice"
  assert_contains "$out" "automatic supervision mechanism is broken" "the first integrated failure notice is missing"
  guard_out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=100 run_hook_claude "$dir" false); guard_status=$?
  expect_code 0 "$guard_status" "the first failed epoch must own its Stop handoff"
  count=$(sed -n '2s/^count=//p' "$dir/state/.turnend-claude-blocks")
  [ "$count" = 0 ] || fail "the first owned failure epoch must preserve a zero blocked-stop count, got $count"

  for i in 1 2 3 4; do
    printf '{"type":"assistant","message":{"content":"failed arm %s"}}\n' "$i" >> "$dir/stop-transcript.jsonl"
    out=$(run_integrated_autoarm "$dir"); status=$?
    expect_code 2 "$status" "failed epoch $i must retain the automatic retry handoff"
    assert_contains "$out" "suppressed continuation" "failed epoch $i did not carry its one-line reason: $out"
    assert_not_contains "$out" "automatic supervision mechanism is broken" "failed epoch $i repeated the operator notice: $out"
    guard_out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=100 run_hook_claude "$dir" true); guard_status=$?
    if [ "$i" -lt 4 ]; then
      expect_code 2 "$guard_status" "failed epoch $i must consume a bounded blind-stop block"
      assert_not_contains "$guard_out" 'FIRSTMATE SUPERVISION IS GENUINELY DOWN' "fail-open fired before the bounded progression ended"
    else
      expect_code 0 "$guard_status" "the bounded failure progression must reach the attended fail-open"
      assert_contains "$guard_out" 'FIRSTMATE SUPERVISION IS GENUINELY DOWN' "the integrated fail-open alarm is missing"
      assert_present "$dir/state/.claude-autoarm-failure-alarmed" "the integrated fail-open did not consume its episode alarm"
    fi
  done

  printf '{"type":"assistant","message":{"content":"post-alarm arm"}}\n' >> "$dir/stop-transcript.jsonl"
  out=$(run_integrated_autoarm "$dir"); status=$?
  expect_code 0 "$status" "the auto-arm must not re-trigger continuation after the final fail-open"
  assert_contains "$out" "suppressed continuation" "post-fail-open auto-arm did not carry its one-line reason: $out"
  assert_not_contains "$out" "automatic supervision mechanism is broken" "post-fail-open auto-arm repeated the operator notice: $out"
  guard_out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=100 run_hook_claude "$dir" true); guard_status=$?
  expect_code 2 "$guard_status" "a later unhealthy stop in the same episode must remain attended"
  assert_not_contains "$guard_out" 'FIRSTMATE SUPERVISION IS GENUINELY DOWN' "the attended alarm repeated in the same episode"

  sleep 60 &
  pid=$!
  identity=$(watcher_identity "$dir" "$pid") || {
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    fail "could not identify the positive recovery watcher"
  }
  record_watcher_lock "$dir" "$pid" "$identity"
  touch "$dir/state/.last-watcher-beat"
  out=$(run_integrated_autoarm "$dir"); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  rm -rf "$dir/state/.watch.lock"
  expect_code 0 "$status" "positive watcher recovery must make the auto-arm silent"
  assert_absent "$dir/state/.claude-autoarm-failure-notified" "positive recovery left the failure notice marker"
  assert_absent "$dir/state/.claude-autoarm-failure-alarmed" "positive recovery left the attended alarm marker"
  assert_absent "$dir/state/.turnend-claude-blocks" "positive recovery left the bounded block budget"
  guard_out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=100 run_hook_claude "$dir" false); guard_status=$?
  expect_code 2 "$guard_status" "a guard after one-shot recovery must start a fresh failure budget"
  count=$(sed -n '2s/^count=//p' "$dir/state/.turnend-claude-blocks")
  [ "$count" = 1 ] || fail "the independent post-recovery failure must start at count 1, got $count"

  out=$(run_integrated_autoarm "$dir"); status=$?
  expect_code 2 "$status" "a later failure after positive recovery must start a new episode"
  assert_contains "$out" "automatic supervision mechanism is broken" "the new failure episode notice was suppressed"
  pass "fm-turnend-guard --claude: integrated fresh failures reach one bounded fail-open, stop continuation, and reset on recovery"
}

# The auto-arm's ledger epoch advances only when the hook reaches its
# generation claim. An unowned hook with no session lock stays inert, so the
# ledger stays at the exhausted-failure epoch the hook wrote before it went
# quiet. The block budget used to advance only on an epoch change, so this
# shape re-blocked without limit and the attended fail-open never fired: the
# budget must count consecutive re-blocks against an unchanged epoch instead.
test_hook_claude_mode_frozen_epoch_reaches_bounded_fail_open() {
  local dir out status guard_out guard_status i pid identity count epoch_line
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-frozen-epoch")
  : > "$dir/state/task1.meta"
  install_integrated_autoarm "$dir"
  write_integrated_failed_arm "$dir"

  out=$(run_integrated_autoarm "$dir"); status=$?
  expect_code 2 "$status" "the exhausted auto-arm cycle must emit its one failure notice before going quiet"
  guard_out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=100 run_hook_claude "$dir" false); guard_status=$?
  expect_code 0 "$guard_status" "the first failed epoch must own its Stop handoff"
  epoch_line=$(sed -n '1p' "$dir/state/.claude-autoarm-epoch")

  # Remove the dead lock left by the fixture arm so this case isolates the
  # frozen-ledger accounting path rather than the live foreign-owner escape.
  rm -f "$dir/state/.lock"
  for i in 1 2 3 4; do
    out=$(run_integrated_autoarm_unowned "$dir"); status=$?
    expect_code 0 "$status" "an auto-arm outside the lock owner's ancestry must stay inert at stop $i"
    [ -z "$out" ] || fail "inert auto-arm produced output at stop $i: $out"
    [ "$(sed -n '1p' "$dir/state/.claude-autoarm-epoch")" = "$epoch_line" ] \
      || fail "the ledger epoch advanced at stop $i, so this case no longer drives a frozen epoch"
    guard_out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=100 run_hook_claude "$dir" false); guard_status=$?
    if [ "$i" -lt 4 ]; then
      expect_code 2 "$guard_status" "frozen-epoch stop $i must still re-block within the budget"
      assert_contains "$guard_out" "TURN WOULD END BLIND" "frozen-epoch re-block $i lost the blind-turn banner"
      assert_not_contains "$guard_out" 'FIRSTMATE SUPERVISION IS GENUINELY DOWN' "fail-open fired before the frozen-epoch budget was spent"
      assert_absent "$dir/state/.claude-autoarm-failure-alarmed" "frozen-epoch re-block $i consumed the attended alarm early"
    else
      expect_code 0 "$guard_status" "the frozen-epoch progression must reach the attended fail-open"
      assert_contains "$guard_out" 'FIRSTMATE SUPERVISION IS GENUINELY DOWN' "the frozen-epoch fail-open alarm is missing"
      assert_present "$dir/state/.claude-autoarm-failure-alarmed" "the frozen-epoch fail-open did not consume its episode alarm"
    fi
  done

  guard_out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=100 run_hook_claude "$dir" false); guard_status=$?
  expect_code 2 "$guard_status" "a later unhealthy stop after the frozen-epoch alarm must remain attended"
  assert_not_contains "$guard_out" 'FIRSTMATE SUPERVISION IS GENUINELY DOWN' "the attended alarm repeated against the frozen epoch"

  # The other direction: the bound must not outlive the failure. A verified
  # healthy watcher still lets the stop through and clears the whole episode.
  sleep 60 &
  pid=$!
  identity=$(watcher_identity "$dir" "$pid") || {
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    fail "could not identify the frozen-epoch recovery watcher"
  }
  record_watcher_lock "$dir" "$pid" "$identity"
  touch "$dir/state/.last-watcher-beat"
  guard_out=$(run_hook_claude "$dir" false); guard_status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  rm -rf "$dir/state/.watch.lock"
  expect_code 0 "$guard_status" "a healthy watcher must still allow the stop after a frozen-epoch alarm"
  [ -z "$guard_out" ] || fail "healthy allow after the frozen-epoch alarm produced output: $guard_out"
  assert_absent "$dir/state/.turnend-claude-blocks" "positive recovery left the frozen-epoch block budget"
  assert_absent "$dir/state/.claude-autoarm-failure-notified" "positive recovery left the failure notice"
  assert_absent "$dir/state/.claude-autoarm-failure-alarmed" "positive recovery left the attended alarm"
  guard_out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=100 run_hook_claude "$dir" false); guard_status=$?
  expect_code 2 "$guard_status" "a later unhealthy stop must re-block from a fresh budget"
  count=$(sed -n '2s/^count=//p' "$dir/state/.turnend-claude-blocks")
  [ "$count" = 1 ] || fail "the post-recovery episode must restart its budget at 1, got $count"
  pass "fm-turnend-guard --claude: an inert auto-arm's frozen epoch reaches one bounded fail-open and resets on recovery"
}

# The same frozen ledger without a verified failure episode: the budget must
# still provably run out, and the verified-failure gate - not a stuck counter -
# is what keeps the stop blocking after that.
test_hook_claude_mode_frozen_epoch_without_verified_failure_spends_budget_and_keeps_blocking() {
  local dir out status i count
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-frozen-unverified")
  : > "$dir/state/task1.meta"
  printf 'epoch=7 owner_pid=999 outcome=clean updated_at=1\n' > "$dir/state/.claude-autoarm-epoch"
  fm_touch_epoch "$(( $(date +%s) - 3600 ))" "$dir/state/.claude-autoarm-epoch"
  for i in 1 2 3 4 5; do
    out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=100 run_hook_claude "$dir" false); status=$?
    expect_code 2 "$status" "frozen unverified stop $i must keep blocking"
    assert_not_contains "$out" 'systemMessage' "an unverified frozen epoch must never fail open"
    [ "$(sed -n '1p' "$dir/state/.claude-autoarm-epoch")" = 'epoch=7 owner_pid=999 outcome=clean updated_at=1' ] \
      || fail "the guard rewrote the frozen ledger at stop $i"
  done
  count=$(sed -n '2s/^count=//p' "$dir/state/.turnend-claude-blocks")
  [ "$count" -gt 3 ] 2>/dev/null || fail "the block budget must run out against a frozen epoch, but the recorded count is ${count:-absent}"
  assert_absent "$dir/state/.claude-autoarm-failure-alarmed" "an unverified frozen epoch recorded an attended alarm"
  pass "fm-turnend-guard --claude: a frozen unverified epoch spends the budget yet still blocks"
}

test_hook_claude_mode_recovery_contention_is_not_ordinary_allow() {
  local dir pid identity holder out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-recovery-contention")
  : > "$dir/state/task1.meta"
  seed_claude_budget "$dir" 3
  : > "$dir/state/.claude-autoarm-failure-notified"
  : > "$dir/state/.claude-autoarm-failure-alarmed"
  sleep 60 &
  pid=$!
  identity=$(watcher_identity "$dir" "$pid") || fail "could not identify recovery-contention watcher"
  record_watcher_lock "$dir" "$pid" "$identity"
  touch "$dir/state/.last-watcher-beat"
  sleep 60 &
  holder=$!
  mkdir -p "$dir/state/.turnend-claude-blocks.lock"
  printf '%s\n' "$holder" > "$dir/state/.turnend-claude-blocks.lock/pid"
  out=$(run_hook_claude "$dir" false); status=$?
  expect_code 2 "$status" "a healthy guard must continue when the episode reset lock is busy"
  [ -z "$out" ] || fail "guard recovery contention produced output: $out"
  assert_present "$dir/state/.turnend-claude-blocks" "guard contention partially cleared the block budget"
  assert_present "$dir/state/.claude-autoarm-failure-notified" "guard contention partially cleared the failure notice"
  assert_present "$dir/state/.claude-autoarm-failure-alarmed" "guard contention partially cleared the attended alarm"
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  out=$(run_hook_claude "$dir" false); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 0 "$status" "the healthy guard must allow after completing the episode reset"
  assert_absent "$dir/state/.turnend-claude-blocks" "successful guard reset left the block budget"
  assert_absent "$dir/state/.claude-autoarm-failure-notified" "successful guard reset left the failure notice"
  assert_absent "$dir/state/.claude-autoarm-failure-alarmed" "successful guard reset left the attended alarm"
  pass "fm-turnend-guard --claude: reset contention preserves all episode state until retry"
}

test_hook_claude_mode_concurrent_recovery_resets_are_idempotent() {
  local dir pid identity auto_pid guard_pid auto_status guard_status
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-concurrent-recovery")
  : > "$dir/state/task1.meta"
  install_integrated_autoarm "$dir"
  write_integrated_failed_arm "$dir"
  seed_claude_budget "$dir" 3
  : > "$dir/state/.claude-autoarm-failure-notified"
  : > "$dir/state/.claude-autoarm-failure-alarmed"
  sleep 60 &
  pid=$!
  identity=$(watcher_identity "$dir" "$pid") || fail "could not identify concurrent recovery watcher"
  record_watcher_lock "$dir" "$pid" "$identity"
  touch "$dir/state/.last-watcher-beat"
  (run_integrated_autoarm "$dir" > "$dir/auto.out"; printf '%s\n' "$?" > "$dir/auto.status") &
  auto_pid=$!
  (FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=100 run_hook_claude "$dir" false > "$dir/guard.out"; printf '%s\n' "$?" > "$dir/guard.status") &
  guard_pid=$!
  wait "$auto_pid"
  wait "$guard_pid"
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  auto_status=$(cat "$dir/auto.status")
  guard_status=$(cat "$dir/guard.status")
  case "$auto_status:$guard_status" in
    0:0|0:2|2:0) : ;;
    *) fail "concurrent reset callers returned unsafe statuses auto=$auto_status guard=$guard_status" ;;
  esac
  assert_absent "$dir/state/.turnend-claude-blocks" "concurrent recovery left the block budget"
  assert_absent "$dir/state/.claude-autoarm-failure-notified" "concurrent recovery left the failure notice"
  assert_absent "$dir/state/.claude-autoarm-failure-alarmed" "concurrent recovery left the attended alarm"
  assert_absent "$dir/state/.claude-autoarm.lock" "concurrent recovery left the owner lock"
  assert_absent "$dir/state/.turnend-claude-blocks.lock" "concurrent recovery left the budget lock"
  pass "fm-turnend-guard --claude: concurrent auto-arm and guard resets are idempotent and deadlock-free"
}

# The production failure shape: the same-Stop auto-arm's open generation claim
# makes the synchronous guard step aside on every firing, so terminal_fail_open
# is never reached while the automatic continuation keeps exhausting. The
# exhausted auto-arm is then the only participant that knows no automatic
# continuation remains, so it commits the attended alarm itself - whichever
# terminal failure path the continuation takes. Both hooks fire per Stop here -
# the slow fixture keeps each generation claim open while the guard runs, so the
# guard deterministically takes its step-aside observe branch: one failure
# notice, then reasoned suppressed continuations, then exactly one loud final
# rewake carrying the alarm the auto-arm wrote, and quiet suppressed
# generations after it. <variant> picks the terminal path: arm (the watcher
# arm keeps failing), lost-handback / lost-announced-handback (the supervision
# host hands back a wake but leaves a pending or announced handling marker, so
# no rewake can commit), or signal (the hook is TERMed mid-arm).
assert_autoarm_commits_attended_alarm_on_exhausted_continuation() {
  local variant=$1 dir i guard_status auto_status pid identity
  local alarmed=-1 loud=0 suppressed_reasons=0 empty=0
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-autoarm-alarm-$variant")
  : > "$dir/state/task1.meta"
  install_integrated_autoarm "$dir"
  case "$variant" in
    arm|alarm-signal)
      cat > "$dir/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
: > "$FM_HOME/arm-entered"
waited=0
while [ ! -e "$FM_HOME/guard-done" ] && [ "$waited" -lt 600 ]; do
  sleep 0.05
  waited=$((waited + 1))
done
printf 'watcher: FAILED - persistent fixture failure\n'
exit 1
SH
      ;;
    signal)
      cat > "$dir/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
: > "$FM_HOME/arm-entered"
exec sleep 60
SH
      ;;
    lost-handback|lost-announced-handback)
      local marker=pending
      [ "$variant" = lost-handback ] || marker=announced
      rm -f "$dir/config/supervision-host-off"
      {
        cat <<'SH'
#!/usr/bin/env bash
: > "$FM_HOME/arm-entered"
waited=0
while [ ! -e "$FM_HOME/guard-done" ] && [ "$waited" -lt 600 ]; do
  sleep 0.05
  waited=$((waited + 1))
done
SH
        printf "printf '%s:handling:fixture-generation\\\\n' > \"\$FM_HOME/state/.watcher-down\"\n" "$marker"
        cat <<'SH'
printf 'signal: fixture.status\n'
printf 'supervision-host: watcher downtime could not be restored for the main hand-back\n'
exit 1
SH
      } > "$dir/bin/fm-supervision-host.sh"
      chmod +x "$dir/bin/fm-supervision-host.sh"
      ;;
  esac
  if [ "$variant" = alarm-signal ]; then
    # Deterministically TERM after the alarm commit, at budget-lock release.
    # The final-rewake contract requires exit 2 with the banner, not the quiet
    # exit used when some earlier invocation committed the episode's alarm.
    # Scope by script basename (never by AUTOARM_COMMITTED_ALARM) so only the
    # auto-arm hook self-TERMs and any missing/late flag regression still fails.
    cat >> "$dir/bin/fm-wake-lib.sh" <<'SH'
fixture_alarm_present=0
[ ! -e "$FM_HOME/state/.claude-autoarm-failure-alarmed" ] || fixture_alarm_present=1
eval "$(declare -f fm_lock_release | sed '1s/fm_lock_release/fixture_lock_release/')"
fm_lock_release() {
  fixture_lock_release "$@"
  case "${0##*/}" in
    fm-claude-stop-autoarm.sh)
      if [ "$fixture_alarm_present" -eq 0 ] \
        && [ "$1" = "$FM_HOME/state/.turnend-claude-blocks.lock" ] \
        && [ -e "$FM_HOME/state/.claude-autoarm-failure-alarmed" ]; then
        : > "$FM_HOME/state/.fixture-alarm-signaled"
        kill -TERM "${BASHPID:-$$}"
      fi
      ;;
  esac
}
SH
  fi
  chmod +x "$dir/bin/fm-watch-arm.sh" 2>/dev/null || true
  # Each Stop fires both hooks as children of one fake Claude session process
  # that holds state/.lock, as the harness does: the guard then recognizes the
  # lock as its own session's however the test itself is launched.
  cat > "$dir/stop-driver.sh" <<'SH'
i=$1 variant=$2
# Each Stop is a new fake-claude pid, as a real Stop is a new hook process.
# The session lock sidecar is what makes those Stops the same session, so an
# interrupted episode can still exhaust its budget instead of resetting.
export CLAUDECODE=1 CLAUDE_CODE_SESSION_ID=sess-claude-mode CLAUDE_PID=$$
printf '%s\n' "$$" > "$FM_HOME/state/.lock"
printf '%s\n' "$CLAUDE_CODE_SESSION_ID" > "$FM_HOME/state/.lock-session"
# This test covers the attended-alarm episode, not the stop policy's rolling
# continuation cap (tests/fm-stop-policy.test.sh owns that). The ledger is
# cleared so these Stops do not spend that session's reservations.
rm -f "$FM_HOME/state/.stop-hook.$CLAUDE_CODE_SESSION_ID.json" \
  "$FM_HOME/guard-done" "$FM_HOME/arm-entered"
transcript="$FM_HOME/stop-transcript.jsonl"
printf '{"type":"assistant","message":{"content":"recovery turn %s"}}\n' "$i" >> "$transcript"
payload=$(jq -nc --arg t "$transcript" \
  '{session_id:"sess-claude-mode",stop_hook_active:false,transcript_path:$t}')
printf '%s\n' "$payload" \
  | FM_CLAUDE_AUTOARM_ATTEMPTS=1 "$FM_HOME/bin/fm-claude-stop-autoarm.sh" > "$FM_HOME/auto-$i.out" 2>&1 &
auto_pid=$!
# Fire the guard only once this generation's claim is observed open and the
# auto-arm has entered its arm/host body, so the guard deterministically takes
# its step-aside observe branch while the arm holds on $FM_HOME/guard-done.
waited=0
while [ "$waited" -lt 200 ]; do
  if [ "$(sed -n '1s/^.*outcome=\([a-z][a-z-]*\) .*$/\1/p' "$FM_HOME/state/.claude-autoarm-epoch" 2>/dev/null)" = arming ] \
    && [ -e "$FM_HOME/arm-entered" ]; then
    break
  fi
  sleep 0.05
  waited=$((waited + 1))
done
[ "$waited" -lt 200 ] || : > "$FM_HOME/noclaim-$i"
printf '%s\n' "$payload" \
  | CLAUDECODE=1 FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=200 bash "$FM_HOME/bin/fm-turnend-guard.sh" --claude > "$FM_HOME/guard-$i.out" 2>&1
printf '%s' "$?" > "$FM_HOME/guard-$i.status"
: > "$FM_HOME/guard-done"
[ "$variant" != signal ] || kill -TERM "$auto_pid" 2>/dev/null || : > "$FM_HOME/nokill-$i"
wait "$auto_pid"
printf '%s' "$?" > "$FM_HOME/auto-$i.status"
SH
  for i in 1 2 3 4 5 6 7; do
    FM_HOME="$(cd "$dir" && pwd)" "$dir/fake-claude" "$dir/stop-driver.sh" "$i" "$variant"
    assert_absent "$dir/noclaim-$i" "the auto-arm never opened its generation claim ($variant, stop $i)"
    assert_absent "$dir/nokill-$i" "could not TERM the auto-arm generation owner ($variant, stop $i)"
    guard_status=$(cat "$dir/guard-$i.status")
    auto_status=$(cat "$dir/auto-$i.status")
    # The guard either steps aside for the open claim (0) or, on a transient
    # probe failure, takes its bounded re-block (2) - both paths charge this
    # new generation exactly once, and neither can alarm mid-claim because the
    # verified-failure gate reads outcome=arming.
    case "$guard_status" in
      0|2) : ;;
      *) fail "the guard returned an unsafe status $guard_status while the auto-arm's claim was open ($variant, stop $i)" ;;
    esac
    case "$auto_status" in
      0|2) : ;;
      *) fail "the auto-arm returned an unsafe status $auto_status ($variant, stop $i): $(cat "$dir/auto-$i.out")" ;;
    esac
    if [ -e "$dir/state/.claude-autoarm-failure-alarmed" ] && [ "$alarmed" -lt 0 ]; then
      alarmed=$i
    fi
    grep -q 'FIRSTMATE SUPERVISION IS GENUINELY DOWN' "$dir/auto-$i.out" && loud=$((loud + 1))
    grep -q 'suppressed continuation' "$dir/auto-$i.out" && suppressed_reasons=$((suppressed_reasons + 1))
    { [ "$auto_status" -eq 2 ] && [ ! -s "$dir/auto-$i.out" ]; } && empty=$((empty + 1))
    case "$variant" in
      lost-handback|lost-announced-handback)
        # The host's actionable wake lines ride every hand-back that rewakes.
        if [ "$auto_status" -eq 2 ]; then
          assert_contains "$(cat "$dir/auto-$i.out")" "supervision-host: watcher downtime could not be restored" \
            "a lost hand-back rewake dropped the host's actionable output ($variant, stop $i)"
        fi
        ;;
    esac
  done
  assert_present "$dir/state/.claude-autoarm-failure-notified" "the failure episode notice was never consumed ($variant)"
  [ "$alarmed" -ge 0 ] || fail "the auto-arm never committed the attended alarm ($variant)"
  expect_code 2 "$(cat "$dir/auto-$alarmed.status")" "the committing invocation must deliver its final rewake ($variant)"
  [ "$loud" -eq 1 ] || fail "the final supervision-down rewake fired $loud times instead of once ($variant)"
  [ "$suppressed_reasons" -ge 1 ] || fail "no suppressed continuation carried its one-line reason ($variant)"
  [ "$empty" -eq 0 ] || fail "$empty rewake-triggering continuations carried an empty body ($variant)"
  expect_code 2 "$(cat "$dir/auto-1.status")" "the first exhausted failure must still notify ($variant)"
  case "$variant" in
    arm|alarm-signal) assert_contains "$(cat "$dir/auto-1.out")" "automatic supervision mechanism is broken" "the first failure omitted its notice" ;;
    signal) assert_contains "$(cat "$dir/auto-1.out")" "firstmate watcher auto-arm INTERRUPTED" "the first interruption omitted its notice" ;;
    *) assert_contains "$(cat "$dir/auto-1.out")" "auto-arm FAILED - the supervision host returned an actionable wake" "the first lost hand-back omitted its notice" ;;
  esac
  [ "$alarmed" -ge 2 ] || fail "the alarm cannot precede the consumed failure notice, it fired at stop $alarmed ($variant)"
  if [ "${FM_CLAUDE_TURNEND_BLOCK_BUDGET:-3}" -le 3 ]; then
    [ "$alarmed" -lt 7 ] || fail "the alarm arrived too late at stop $alarmed to verify post-alarm suppression ($variant)"
  fi
  [ "$variant" != alarm-signal ] || assert_present "$dir/state/.fixture-alarm-signaled" "the alarm-signal fixture never injected its post-commit SIGTERM"
  i=$((alarmed + 1))
  while [ "$i" -le 7 ]; do
    expect_code 0 "$(cat "$dir/auto-$i.status")" "a post-alarm generation must stay suppressed, not rewake ($variant, stop $i)"
    assert_not_contains "$(cat "$dir/auto-$i.out")" 'FIRSTMATE SUPERVISION IS GENUINELY DOWN' "the attended alarm repeated after commit ($variant, stop $i)"
    i=$((i + 1))
  done
  # Positive recovery clears the whole episode - notice, alarm, and budget - so
  # the next failure episode restarts its own attended budget. The recovery
  # cycle closes non-actionably beside the verified healthy watcher.
  : > "$dir/config/supervision-host-off"
  printf '#!/usr/bin/env bash\nprintf '"'"'watcher: FAILED - persistent fixture failure\\n'"'"'\nexit 1\n' > "$dir/bin/fm-watch-arm.sh"
  sleep 60 &
  pid=$!
  identity=$(watcher_identity "$dir" "$pid") || fail "could not identify recovery watcher"
  record_watcher_lock "$dir" "$pid" "$identity"
  touch "$dir/state/.last-watcher-beat"
  auto_status=$(FM_CLAUDE_AUTOARM_ATTEMPTS=1 run_integrated_autoarm "$dir" > "$dir/auto-recovery.out"; printf '%s' "$?")
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 0 "$auto_status" "a healthy watcher must close the alarmed episode cleanly ($variant)"
  assert_absent "$dir/state/.claude-autoarm-failure-notified" "positive recovery left the failure notice ($variant)"
  assert_absent "$dir/state/.claude-autoarm-failure-alarmed" "positive recovery left the attended alarm ($variant)"
  assert_absent "$dir/state/.turnend-claude-blocks" "positive recovery left the block budget ($variant)"
}

test_hook_claude_mode_autoarm_commits_attended_alarm_on_exhausted_continuation() {
  assert_autoarm_commits_attended_alarm_on_exhausted_continuation arm
  pass "fm-turnend-guard --claude: the exhausted auto-arm commits the attended alarm once, then stays suppressed until recovery"
}

test_hook_claude_mode_autoarm_commits_attended_alarm_on_lost_handback() {
  assert_autoarm_commits_attended_alarm_on_exhausted_continuation lost-handback
  assert_autoarm_commits_attended_alarm_on_exhausted_continuation lost-announced-handback
  pass "fm-turnend-guard --claude: a repeatedly lost host hand-back on a pending or announced handling marker reaches the attended alarm"
}

test_hook_claude_mode_autoarm_commits_attended_alarm_on_interruption() {
  assert_autoarm_commits_attended_alarm_on_exhausted_continuation signal
  assert_autoarm_commits_attended_alarm_on_exhausted_continuation alarm-signal
  pass "fm-turnend-guard --claude: interruption reaches the attended alarm and preserves its final rewake after commit"
}

test_hook_claude_mode_observe_retries_brief_budget_lock_contention() {
  local dir guard_status count epoch
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-observe-lock-retry")
  : > "$dir/state/task1.meta"
  : > "$dir/state/.claude-autoarm-failure-notified"
  install_integrated_autoarm "$dir"
  cat > "$dir/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
: > "$FM_HOME/arm-entered"
exec sleep 30
SH
  chmod +x "$dir/bin/fm-watch-arm.sh"
  # Simulate one transient BUDGET_LOCK collision on the first try_acquire call
  # so the observe path must retry instead of silently dropping the charge.
  cat >> "$dir/bin/fm-wake-lib.sh" <<'SH'
eval "$(declare -f fm_lock_try_acquire | sed '1s/fm_lock_try_acquire/fixture_lock_try_acquire/')"
fm_lock_try_acquire() {
  if [ "$1" = "$FM_HOME/state/.turnend-claude-blocks.lock" ] \
    && [ ! -e "$FM_HOME/state/.fixture-budget-lock-contended" ]; then
    : > "$FM_HOME/state/.fixture-budget-lock-contended"
    return 1
  fi
  fixture_lock_try_acquire "$@"
}
SH
  cat > "$dir/observe-driver.sh" <<'SH'
export CLAUDECODE=1 CLAUDE_CODE_SESSION_ID=sess-claude-mode CLAUDE_PID=$$
printf '%s\n' "$$" > "$FM_HOME/state/.lock"
printf '%s\n' "$CLAUDE_CODE_SESSION_ID" > "$FM_HOME/state/.lock-session"
payload=$(jq -nc '{session_id:"sess-claude-mode",stop_hook_active:false}')
printf '%s\n' "$payload" \
  | FM_CLAUDE_AUTOARM_ATTEMPTS=1 "$FM_HOME/bin/fm-claude-stop-autoarm.sh" > "$FM_HOME/auto.out" 2>&1 &
auto_pid=$!
waited=0
while [ "$waited" -lt 200 ]; do
  if [ "$(sed -n '1s/^.*outcome=\([a-z][a-z-]*\) .*$/\1/p' "$FM_HOME/state/.claude-autoarm-epoch" 2>/dev/null)" = arming ] \
    && [ -e "$FM_HOME/arm-entered" ]; then
    break
  fi
  sleep 0.05
  waited=$((waited + 1))
done
[ "$waited" -lt 200 ] || : > "$FM_HOME/noclaim"
printf '%s\n' "$payload" \
  | CLAUDECODE=1 FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=200 bash "$FM_HOME/bin/fm-turnend-guard.sh" --claude > "$FM_HOME/guard.out" 2>&1
printf '%s' "$?" > "$FM_HOME/guard.status"
kill -TERM "$auto_pid" 2>/dev/null || true
wait "$auto_pid" 2>/dev/null || true
SH
  FM_HOME="$(cd "$dir" && pwd)" "$dir/fake-claude" "$dir/observe-driver.sh"
  assert_absent "$dir/noclaim" "the auto-arm never opened its generation claim under lock-retry test"
  guard_status=$(cat "$dir/guard.status")
  expect_code 0 "$guard_status" "the guard must still step aside after retrying the budget lock"
  assert_present "$dir/state/.fixture-budget-lock-contended" "the test never exercised budget-lock contention"
  assert_present "$dir/state/.turnend-claude-blocks" "brief budget-lock contention dropped the observe-path budget charge"
  count=$(sed -n '2s/^count=//p' "$dir/state/.turnend-claude-blocks" 2>/dev/null || true)
  epoch=$(sed -n '3s/^epoch=//p' "$dir/state/.turnend-claude-blocks" 2>/dev/null || true)
  [ "$count" = 1 ] || fail "expected count=1 after brief budget-lock contention, got $count"
  [ "$epoch" = 1 ] || fail "expected epoch=1 after brief budget-lock contention, got $epoch"
  pass "fm-turnend-guard --claude: observe-path budget accounting retries brief budget-lock contention"
}

test_hook_claude_mode_stale_rewake_epoch_blocks() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-stale-epoch")
  : > "$dir/state/task1.meta"
  printf 'epoch=3 owner_pid=999 outcome=rewake updated_at=1\n' > "$dir/state/.claude-autoarm-epoch"
  fm_touch_epoch "$(( $(date +%s) - 3600 ))" "$dir/state/.claude-autoarm-epoch"
  out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=200 run_hook_claude "$dir" false); status=$?
  expect_code 2 "$status" "--claude mode must not treat an ancient rewake epoch as this event's recovery"
  pass "fm-turnend-guard --claude: stale rewake epoch does not allow a blind stop"
}

test_hook_claude_mode_budget_without_verified_failure_keeps_blocking() {
  local dir out status i
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-budget")
  : > "$dir/state/task1.meta"
  for i in 1 2 3 4; do
    out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=100 run_hook_claude "$dir" false); status=$?
    expect_code 2 "$status" "--claude block $i must exit 2 within the budget"
  done
  count=$(sed -n '2s/^count=//p' "$dir/state/.turnend-claude-blocks")
  [ "$count" -gt 3 ] 2>/dev/null || fail "four consecutive blocks must spend the budget, but the recorded count is ${count:-absent}"
  assert_not_contains "$out" 'systemMessage' "budget exhaustion without verified auto-arm failure must not fail open"
  assert_absent "$dir/state/.claude-autoarm-failure-alarmed" "unverified budget exhaustion recorded an attended alarm"
  pass "fm-turnend-guard --claude: budget exhaustion alone cannot permit a blind stop"
}

test_hook_claude_mode_verified_failure_alarm_is_loud_and_once() {
  local dir out out2 status status2
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-verified-alarm")
  : > "$dir/state/task1.meta"
  seed_claude_failure "$dir"
  seed_claude_budget "$dir" 3
  out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=100 run_hook_claude "$dir" false); status=$?
  expect_code 0 "$status" "verified failure with exhausted budget must take the bounded attended fail-open"
  assert_contains "$out" 'FIRSTMATE SUPERVISION IS GENUINELY DOWN' "bounded fail-open alarm was not unmistakable"
  assert_contains "$out" 'Keep this session attended' "bounded fail-open alarm omitted the attended-session action"
  assert_contains "$out" 'diagnose the automatic Stop-hook and watcher startup' "bounded fail-open alarm omitted automatic-mechanism diagnosis"
  assert_not_contains "$out" 'fm-watch-arm.sh' "bounded fail-open alarm assigned a manual watcher launch"
  assert_present "$dir/state/.claude-autoarm-failure-alarmed" "bounded fail-open did not consume the episode alarm"
  out2=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=100 run_hook_claude "$dir" false); status2=$?
  expect_code 2 "$status2" "a consumed attended alarm must make later unhealthy stops block again"
  assert_not_contains "$out2" 'FIRSTMATE SUPERVISION IS GENUINELY DOWN' "attended failure alarm repeated in one episode"
  pass "fm-turnend-guard --claude: verified fail-open is loud, bounded, attended, and non-repeating"
}

test_hook_claude_mode_fail_open_requires_notice_and_failure_epoch() {
  local no_notice notice_only out status
  no_notice=$(make_primary_dir "$TMP_ROOT/hook-claude-alarm-no-notice")
  : > "$no_notice/state/task1.meta"
  printf 'epoch=3 owner_pid=999 outcome=failed-suppressed updated_at=1\n' > "$no_notice/state/.claude-autoarm-epoch"
  touch -t 202001010000 "$no_notice/state/.claude-autoarm-epoch"
  seed_claude_budget "$no_notice" 3
  out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=100 run_hook_claude "$no_notice" false); status=$?
  expect_code 2 "$status" "an exhausted failure epoch without the consumed notice must remain blocking"

  notice_only=$(make_primary_dir "$TMP_ROOT/hook-claude-alarm-no-epoch")
  : > "$notice_only/state/task1.meta"
  : > "$notice_only/state/.claude-autoarm-failure-notified"
  seed_claude_budget "$notice_only" 3
  out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=100 run_hook_claude "$notice_only" false); status=$?
  expect_code 2 "$status" "a consumed notice without an exhausted failure epoch must remain blocking"
  pass "fm-turnend-guard --claude: fail-open requires both exhausted retries and consumed notice"
}

test_hook_claude_mode_away_mode_never_uses_stop_autoarm_fail_open() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-alarm-afk")
  : > "$dir/state/task1.meta"
  : > "$dir/state/.afk"
  seed_claude_failure "$dir"
  seed_claude_budget "$dir" 3
  out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=100 run_hook_claude "$dir" false); status=$?
  expect_code 2 "$status" "away mode must not use a stale Stop-autoarm failure to fail open"
  assert_contains "$out" 'Away mode owns watcher supervision' "away-mode block lost its daemon ownership guidance"
  assert_absent "$dir/state/.claude-autoarm-failure-alarmed" "away mode consumed the Stop-autoarm attended alarm"
  pass "fm-turnend-guard --claude: away ownership excludes the Stop-autoarm fail-open"
}

test_hook_claude_mode_allow_resets_budget() {
  local dir pid identity out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-reset")
  : > "$dir/state/task1.meta"
  out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=100 run_hook_claude "$dir" false); status=$?
  expect_code 2 "$status" "first --claude block must exit 2"
  [ -f "$dir/state/.turnend-claude-blocks" ] || fail "--claude block must record the consecutive-block budget"
  : > "$dir/state/.claude-autoarm-failure-notified"
  : > "$dir/state/.claude-autoarm-failure-alarmed"
  sleep 60 &
  pid=$!
  identity=$(watcher_identity "$dir" "$pid") || {
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    fail "could not identify live watcher holder"
  }
  record_watcher_lock "$dir" "$pid" "$identity"
  touch "$dir/state/.last-watcher-beat"
  out=$(run_hook_claude "$dir" false); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  rm -rf "$dir/state/.watch.lock"
  expect_code 0 "$status" "--claude must allow once the watcher is healthy again"
  [ ! -f "$dir/state/.turnend-claude-blocks" ] || fail "--claude allow must reset the consecutive-block budget"
  [ ! -f "$dir/state/.claude-autoarm-failure-notified" ] || fail "positive watcher recovery must reset the failure notice"
  [ ! -f "$dir/state/.claude-autoarm-failure-alarmed" ] || fail "positive watcher recovery must reset the attended alarm"
  out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=100 run_hook_claude "$dir" false); status=$?
  expect_code 2 "$status" "a later unhealthy chain must re-block from a fresh budget"
  pass "fm-turnend-guard --claude: positive watcher recovery resets failure episode state"
}

test_hook_claude_mode_waits_for_late_claim() {
  local dir helper out status holder
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-wait")
  : > "$dir/state/task1.meta"
  (
    sleep 0.4
    sleep 60 &
    record_autoarm_owner "$dir" $!
    printf '%s\n' $! > "$dir/holder.pid"
    wait
  ) &
  helper=$!
  out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=3000 run_hook_claude "$dir" false); status=$?
  holder=$(cat "$dir/holder.pid" 2>/dev/null || true)
  kill "$holder" 2>/dev/null || true
  kill "$helper" 2>/dev/null || true
  wait "$helper" 2>/dev/null || true
  expect_code 0 "$status" "--claude must wait briefly for a late auto-arm claim instead of forcing a continuation"
  [ -z "$out" ] || fail "--claude late-claim wait produced output: $out"
  pass "fm-turnend-guard --claude: bounded claim wait avoids a token-consuming forced continuation"
}

test_hook_claude_mode_secondmate_reblocks_like_primary() {
  local dir pid out status
  dir=$(make_secondmate_dir "$TMP_ROOT/hook-claude-sm-reblock")
  : > "$dir/state/task1.meta"
  out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=200 run_hook_claude "$dir" false); status=$?
  expect_code 2 "$status" "--claude mode must re-block in a marked secondmate home exactly like the main primary"
  assert_contains "$out" "TURN WOULD END BLIND" "--claude secondmate re-block must carry the blind-turn banner"
  sleep 60 &
  pid=$!
  record_autoarm_owner "$dir" "$pid"
  out=$(run_hook_claude "$dir" false); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 0 "$status" "--claude mode must allow a claimed secondmate home"
  pass "fm-turnend-guard --claude: secondmate home re-blocks unclaimed and allows auto-arm-claimed stops"
}

# --- AWAY MODE: the daemon owns supervision ----------------------------------
#
# While state/.afk exists, bin/fm-supervise-daemon.sh owns supervision and runs
# bin/fm-watch.sh ONE-SHOT: the watcher exits on every wake and the daemon
# starts its replacement, so a turn boundary regularly lands in a hand-off with
# no watcher process holding the lock and nothing wrong. The guard must accept a
# live identity-matched daemon there, and must keep blocking on every genuine
# lapse - no daemon, a dead or pid-reused daemon, a stale beacon - and must not
# accept a daemon at all when away mode is off.

# Record a live away-mode daemon holding this home, the way the daemon does at
# startup: its singleton lock names the daemon pid plus the process identity it
# computed for itself (watcher_identity is that same fm_pid_identity read).
record_daemon_lock() {  # <dir> <pid> [identity]
  local dir=$1 pid=$2 identity=${3:-} lockdir
  if [ -z "$identity" ]; then
    identity=$(watcher_identity "$dir" "$pid") || return 1
  fi
  lockdir="$dir/state/.supervise-daemon.lock"
  mkdir -p "$lockdir"
  printf '%s\n' "$pid" > "$lockdir/pid"
  printf '%s\n' "$identity" > "$lockdir/pid-identity"
}

# An away-mode home mid-watcher-cycle: away flag, work in flight, a fresh beacon
# from the watcher that just exited, and NO watcher lock at all.
make_away_home_between_cycles() {  # <dir-path>
  local dir=$1
  dir=$(make_primary_dir "$dir")
  : > "$dir/state/task1.meta"
  : > "$dir/state/.afk"
  touch "$dir/state/.last-watcher-beat"
  printf '%s\n' "$dir"
}

test_hook_away_daemon_allows_between_watcher_cycles() {
  local dir pid out status
  dir=$(make_away_home_between_cycles "$TMP_ROOT/hook-afk-daemon-live")
  sleep 60 &
  pid=$!
  record_daemon_lock "$dir" "$pid" || {
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    fail "could not identify live away-mode daemon holder"
  }
  out=$(run_hook "$dir" false); status=$?
  expect_code 0 "$status" "away mode with a live daemon must not block between watcher cycles"
  [ -z "$out" ] || fail "away-mode daemon ownership still produced a block banner: $out"
  out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=100 run_hook_claude "$dir" false); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 0 "$status" "--claude away mode with a live daemon must not block between watcher cycles"
  [ -z "$out" ] || fail "--claude away-mode daemon ownership still produced a block banner: $out"
  pass "fm-turnend-guard: a live away-mode daemon satisfies supervision with no watcher holding the lock"
}

test_hook_away_daemon_allows_over_dead_watcher_lock() {
  local dir pid dead out status
  dir=$(make_away_home_between_cycles "$TMP_ROOT/hook-afk-daemon-dead-watcher")
  dead=$(nonexistent_pid)
  record_watcher_lock "$dir" "$dead" "dead watcher identity"
  sleep 60 &
  pid=$!
  record_daemon_lock "$dir" "$pid" || {
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    fail "could not identify live away-mode daemon holder"
  }
  out=$(run_hook "$dir" false); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 0 "$status" "a live away-mode daemon must outweigh a watcher lock its exited child left behind"
  [ -z "$out" ] || fail "away-mode daemon ownership still produced a block banner: $out"
  pass "fm-turnend-guard: away-mode daemon ownership survives a leftover dead watcher lock"
}

test_hook_away_mode_blocks_without_any_supervisor() {
  local dir out status
  dir=$(make_away_home_between_cycles "$TMP_ROOT/hook-afk-no-supervisor")
  out=$(run_hook "$dir" false); status=$?
  expect_code 2 "$status" "away mode with no daemon and no watcher must still block"
  assert_contains "$out" "$AWAY_REQUIRED_REASON" "away-mode block must point at the daemon, not normal supervision"
  pass "fm-turnend-guard: away mode with no daemon and no watcher still blocks"
}

test_hook_away_mode_blocks_on_dead_daemon() {
  local dir dead out status
  dir=$(make_away_home_between_cycles "$TMP_ROOT/hook-afk-dead-daemon")
  dead=$(nonexistent_pid)
  record_daemon_lock "$dir" "$dead" "dead daemon identity"
  out=$(run_hook "$dir" false); status=$?
  expect_code 2 "$status" "a daemon lock left by a dead daemon must not satisfy supervision"
  assert_contains "$out" "$AWAY_REQUIRED_REASON" "away-mode block must point at the daemon, not normal supervision"
  pass "fm-turnend-guard: away mode blocks on a dead away-mode daemon"
}

test_hook_away_mode_blocks_on_pid_reused_daemon() {
  local dir pid out status
  dir=$(make_away_home_between_cycles "$TMP_ROOT/hook-afk-reused-daemon")
  sleep 60 &
  pid=$!
  # Same pid, an identity from some earlier process: exactly what a recycled pid
  # looks like, and the reason a bare kill -0 is not ownership evidence.
  record_daemon_lock "$dir" "$pid" "some other process identity"
  out=$(run_hook "$dir" false); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 2 "$status" "a live pid whose recorded identity does not match must not satisfy supervision"
  assert_contains "$out" "$AWAY_REQUIRED_REASON" "away-mode block must point at the daemon, not normal supervision"
  pass "fm-turnend-guard: away mode blocks on a pid-reused away-mode daemon lock"
}

test_hook_away_mode_blocks_on_stale_beacon() {
  local dir pid out status
  dir=$(make_away_home_between_cycles "$TMP_ROOT/hook-afk-stale-beacon")
  touch -t 202001010000 "$dir/state/.last-watcher-beat"
  sleep 60 &
  pid=$!
  record_daemon_lock "$dir" "$pid" || {
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    fail "could not identify live away-mode daemon holder"
  }
  out=$(run_hook "$dir" false); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 2 "$status" "a live daemon that stopped restarting its watcher must block once the beacon goes stale"
  assert_contains "$out" "$AWAY_REQUIRED_REASON" "away-mode block must point at the daemon, not normal supervision"
  pass "fm-turnend-guard: away-mode daemon ownership never substitutes for a fresh beacon"
}

test_hook_daemon_lock_is_ignored_without_away_mode() {
  local dir pid out status
  dir=$(make_away_home_between_cycles "$TMP_ROOT/hook-no-afk-daemon-lock")
  rm -f "$dir/state/.afk"
  sleep 60 &
  pid=$!
  record_daemon_lock "$dir" "$pid" || {
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    fail "could not identify live daemon holder"
  }
  out=$(run_hook "$dir" false); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 2 "$status" "with away mode off the strict watcher predicate must be unchanged"
  assert_contains "$out" "$REQUIRED_REASON" "block reason must contain the exact required instruction"
  pass "fm-turnend-guard: a daemon lock proves nothing while away mode is off"
}

# --- AWAY MODE: beacon grace derives from the poll cadence -------------------
#
# The daemon starts a fresh one-shot watcher only after it finishes handling
# the previous wake, and that handling can legitimately outrun a flat 300s
# window under load (a slow registered check, a busy supervisor pane) with the
# daemon perfectly healthy throughout (fm-turnend-guard-afk-race). The guard
# must accept a live daemon there once FM_POLL justifies the wider window, but
# must still block a dead daemon or a beacon older than that wider grace.

test_hook_away_daemon_allows_beacon_within_poll_derived_grace() {
  local dir pid out status beat
  dir=$(make_away_home_between_cycles "$TMP_ROOT/hook-afk-poll-grace-healthy")
  sleep 60 &
  pid=$!
  record_daemon_lock "$dir" "$pid" || {
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    fail "could not identify live away-mode daemon holder"
  }
  # 400s is stale under the flat 300s default, but not under the poll-derived
  # grace (max(300, FM_POLL + 60) = 660 at FM_POLL=600) - a live daemon that
  # simply has not finished restarting its watcher yet.
  beat=$(( $(date +%s) - 400 ))
  fm_touch_epoch "$beat" "$dir/state/.last-watcher-beat"
  out=$(FM_GUARD_GRACE='' FM_POLL=600 run_hook "$dir" false); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 0 "$status" "a live daemon with a beacon within the poll-derived grace must not block"
  [ -z "$out" ] || fail "away-mode daemon within poll-derived grace still produced a block banner: $out"
  pass "fm-turnend-guard: away-mode beacon freshness uses the poll-derived grace, not the flat default"
}

test_hook_away_daemon_blocks_dead_daemon_despite_poll_derived_grace() {
  local dir dead out status
  dir=$(make_away_home_between_cycles "$TMP_ROOT/hook-afk-poll-grace-dead-daemon")
  dead=$(nonexistent_pid)
  record_daemon_lock "$dir" "$dead" "dead daemon identity"
  out=$(FM_GUARD_GRACE='' FM_POLL=600 run_hook "$dir" false); status=$?
  expect_code 2 "$status" "a wider poll-derived grace must not paper over a dead daemon"
  assert_contains "$out" "$AWAY_REQUIRED_REASON" "away-mode block must point at the daemon, not normal supervision"
  pass "fm-turnend-guard: a dead away-mode daemon still blocks under the poll-derived grace"
}

test_hook_away_daemon_blocks_beacon_older_than_poll_derived_grace() {
  local dir pid out status beat
  dir=$(make_away_home_between_cycles "$TMP_ROOT/hook-afk-poll-grace-stale")
  sleep 60 &
  pid=$!
  record_daemon_lock "$dir" "$pid" || {
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    fail "could not identify live away-mode daemon holder"
  }
  # 700s exceeds even the wider poll-derived grace (660 at FM_POLL=600), so a
  # live daemon that has genuinely stopped restarting its watcher still blocks.
  beat=$(( $(date +%s) - 700 ))
  fm_touch_epoch "$beat" "$dir/state/.last-watcher-beat"
  out=$(FM_GUARD_GRACE='' FM_POLL=600 run_hook "$dir" false); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 2 "$status" "a beacon older than the poll-derived grace must still block"
  assert_contains "$out" "$AWAY_REQUIRED_REASON" "away-mode block must point at the daemon, not normal supervision"
  pass "fm-turnend-guard: the poll-derived grace is bounded, not unlimited"
}

test_hook_no_afk_ignores_poll_derived_grace() {
  local dir pid out status beat
  dir=$(make_away_home_between_cycles "$TMP_ROOT/hook-no-afk-poll-grace")
  rm -f "$dir/state/.afk"
  sleep 60 &
  pid=$!
  record_daemon_lock "$dir" "$pid" || {
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    fail "could not identify live daemon holder"
  }
  # 400s would be within the poll-derived grace the away-mode branch would
  # accept, but away mode is off here, so the strict watcher predicate and its
  # flat default govern instead - old behavior, unaffected by FM_POLL.
  beat=$(( $(date +%s) - 400 ))
  fm_touch_epoch "$beat" "$dir/state/.last-watcher-beat"
  out=$(FM_GUARD_GRACE='' FM_POLL=600 run_hook "$dir" false); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 2 "$status" "without .afk, FM_POLL must not widen the strict watcher predicate's grace"
  assert_contains "$out" "$REQUIRED_REASON" "block reason must contain the exact required instruction"
  pass "fm-turnend-guard: with away mode off, the poll-derived grace never applies"
}

# --- HOOK, Codex mode: the foreground checkpoint must not end a turn blind ---
# A real process named codex is the harness ancestor, so bin/fm-harness.sh and
# the session ancestry resolve Codex structurally, as under a live Codex hook.
# The driver forks the hook straight from that process (no command
# substitution, whose fork would keep the codex name and shadow the session).
CODEX_BIN=$(mkdir -p "$TMP_ROOT/codex-harness" && ln -s "$(command -v bash)" "$TMP_ROOT/codex-harness/codex" && printf '%s\n' "$TMP_ROOT/codex-harness/codex")
CODEX_DRIVER="$TMP_ROOT/codex-driver.sh"
cat > "$CODEX_DRIVER" <<'SH'
# Runs under the codex-named process. Optionally starts a stand-in checkpoint
# (a script named fm-watch-checkpoint.sh whose `sleep` child holds the watch
# lock), then runs the guard once and records its exit and output.
set -u
if [ -n "${FM_T_CHECKPOINT:-}" ]; then
  "$FM_T_CHECKPOINT" "$FM_T_DIR/watcher.pid" &
  while [ ! -s "$FM_T_DIR/watcher.pid" ]; do sleep 0.05; done
fi
printf '%s' "$FM_T_PAYLOAD" | FM_HOME="$FM_T_HOME" bash "$FM_T_HOME/bin/fm-turnend-guard.sh" > "$FM_T_DIR/out" 2>&1
printf '%s\n' "$?" > "$FM_T_DIR/rc"
SH

codex_payload() {  # <session> <turn> <stop_hook_active>
  printf '{"session_id":"%s","turn_id":"%s","hook_event_name":"Stop","stop_hook_active":%s}' "$1" "$2" "$3"
}

# Run the guard under a codex-named harness process. Sets OUT and STATUS.
run_codex_hook() {  # <dir> <payload> [checkpoint-script]
  local dir=$1 payload=$2 checkpoint=${3:-} home io
  home=$(cd "$dir" && pwd)
  io="$dir/codex-io"
  rm -rf "$io"
  mkdir -p "$io"
  env -u CLAUDECODE -u PI_CODING_AGENT -u FM_PI_HARNESS -u GROK_AGENT -u CURSOR_AGENT -u CURSOR_INVOKED_AS \
    FM_T_HOME="$home" FM_T_DIR="$io" FM_T_PAYLOAD="$payload" FM_T_CHECKPOINT="$checkpoint" \
    "$CODEX_BIN" "$CODEX_DRIVER"
  OUT=$(cat "$io/out" 2>/dev/null)
  STATUS=$(cat "$io/rc" 2>/dev/null)
}

# A stand-in checkpoint whose watcher child is recorded as this home's live,
# identity-matched watch lock with a fresh beacon.
make_codex_checkpoint() {  # <dir>
  local dir=$1 script
  script="$dir/ckpt/fm-watch-checkpoint.sh"
  mkdir -p "$dir/ckpt"
  cat > "$script" <<SH
#!/usr/bin/env bash
sleep 30 &
pid=\$!
identity=\$(FM_STATE_OVERRIDE="$dir/state" bash -c '. "\$1"; fm_pid_identity "\$2"' _ "$dir/bin/fm-wake-lib.sh" "\$pid")
mkdir -p "$dir/state/.watch.lock"
printf '%s\n' "\$pid" > "$dir/state/.watch.lock/pid"
printf '%s\n' "$(cd "$dir" && pwd)" > "$dir/state/.watch.lock/fm-home"
printf '%s\n' "$(cd "$dir/bin" && pwd)/fm-watch.sh" > "$dir/state/.watch.lock/watcher-path"
printf '%s\n' "\$identity" > "$dir/state/.watch.lock/pid-identity"
touch "$dir/state/.last-watcher-beat"
printf '%s\n' "\$pid" > "\$1"
wait "\$pid"
SH
  chmod +x "$script"
  printf '%s\n' "$script"
}

stop_codex_checkpoint() {  # <dir>
  local pid
  pid=$(cat "$1/codex-io/watcher.pid" 2>/dev/null || true)
  [ -z "$pid" ] || kill "$pid" 2>/dev/null || true
}

test_codex_blocks_turn_end_while_own_checkpoint_runs() {
  local dir checkpoint
  dir=$(make_primary_dir "$TMP_ROOT/codex-own-checkpoint")
  : > "$dir/state/task1.meta"
  checkpoint=$(make_codex_checkpoint "$dir")
  run_codex_hook "$dir" "$(codex_payload s1 t1 false)" "$checkpoint"
  stop_codex_checkpoint "$dir"
  expect_code 2 "$STATUS" "a Codex stop while this session's own checkpoint runs must block; nothing reads it after the turn ends: $OUT"
  assert_contains "$OUT" "foreground checkpoint is still running" "the block must name the running checkpoint"
  assert_contains "$OUT" "Poll its exec session with write_stdin" "the block must name the repair"
  assert_not_contains "$OUT" "start the next checkpoint" "the block must not ask for another checkpoint"
  pass "fm-turnend-guard codex: blocks a turn end while its own checkpoint is still running"
}

test_codex_reblocks_open_checkpoint_after_its_own_block() {
  local dir checkpoint now
  dir=$(make_primary_dir "$TMP_ROOT/codex-own-checkpoint-reblock")
  : > "$dir/state/task1.meta"
  now=$(date +%s)
  jq -nc --argjson now "$now" --argjson n 12 '{times:[range($n)|$now],streak:0}' > "$dir/state/.stop-hook.s1.json"
  checkpoint=$(make_codex_checkpoint "$dir")
  run_codex_hook "$dir" "$(codex_payload s1 t1 true)" "$checkpoint"
  stop_codex_checkpoint "$dir"
  expect_code 2 "$STATUS" "stop_hook_active=true and a spent hourly budget must not end a Codex turn over a checkpoint that is still running: $OUT"
  assert_contains "$OUT" "foreground checkpoint is still running" "the re-block must name the running checkpoint"
  pass "fm-turnend-guard codex: stop_hook_active and the hourly budget do not end a turn over a running checkpoint"
}

test_hook_passive_parked_home_without_watcher_blocks() {
  local dir home out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-passive-parked-blind")
  : > "$dir/state/task1.meta"
  printf 'paused [at=1]: awaiting external check completion\n' > "$dir/state/task1.status"
  home=$(cd "$dir" && pwd)
  status=0
  out=$(printf '{"session_id":"passive-parked","stop_hook_active":false}' \
    | PATH="$BLIND_BIN:$PATH" CLAUDECODE=1 FM_HOME="$home" bash "$dir/bin/fm-turnend-guard.sh" 2>&1) || status=$?
  expect_code 2 "$status" "a parked passive home with no watcher must still be told to restore monitoring: $out"
  assert_contains "$out" "TURN WOULD END BLIND" "the block must carry the blind-turn banner"
  pass "fm-turnend-guard: the parked shortcut never ends a passive turn without a watcher"
}

test_codex_holds_own_checkpoint_then_active_continuation_can_end() {
  local dir checkpoint home io grace=${1:-300} age=${2:-0}
  dir=$(make_primary_dir "$TMP_ROOT/codex-own-checkpoint-ends-$grace")
  : > "$dir/state/task1.meta"
  checkpoint=$(make_codex_checkpoint "$dir")
  home=$(cd "$dir" && pwd)
  io="$dir/codex-io"
  mkdir -p "$io"
  # One codex session: block, continue while its checkpoint runs, then continue
  # again once that checkpoint has ended with nothing advanced.
  # shellcheck disable=SC2016 # the codex-named shell expands its own FM_T_* environment.
  env -u CLAUDECODE -u PI_CODING_AGENT -u FM_PI_HARNESS -u GROK_AGENT -u CURSOR_AGENT -u CURSOR_INVOKED_AS \
    FM_T_HOME="$home" FM_T_DIR="$io" FM_T_CHECKPOINT="$checkpoint" \
    FM_T_FIRST="$(codex_payload s1 t1 false)" FM_T_NEXT="$(codex_payload s1 t1 true)" FM_GUARD_GRACE="$grace" FM_T_AGE="$age" \
    "$CODEX_BIN" -c '
"$FM_T_CHECKPOINT" "$FM_T_DIR/watcher.pid" &
ckpt=$!
while [ ! -s "$FM_T_DIR/watcher.pid" ]; do sleep 0.05; done
sleep "$FM_T_AGE"
printf "%s" "$FM_T_FIRST" | FM_HOME="$FM_T_HOME" bash "$FM_T_HOME/bin/fm-turnend-guard.sh" > "$FM_T_DIR/out1" 2>&1
printf "%s\n" "$?" > "$FM_T_DIR/rc1"
printf "%s" "$FM_T_NEXT" | FM_HOME="$FM_T_HOME" bash "$FM_T_HOME/bin/fm-turnend-guard.sh" > "$FM_T_DIR/out2" 2>&1
printf "%s\n" "$?" > "$FM_T_DIR/rc2"
kill "$(cat "$FM_T_DIR/watcher.pid")" 2>/dev/null
wait "$ckpt" 2>/dev/null
printf "%s" "$FM_T_NEXT" | FM_HOME="$FM_T_HOME" bash "$FM_T_HOME/bin/fm-turnend-guard.sh" > "$FM_T_DIR/out3" 2>&1
printf "%s\n" "$?" > "$FM_T_DIR/rc3"
:'
  expect_code 2 "$(cat "$io/rc1")" "a Codex stop while this session's own checkpoint runs must block: $(cat "$io/out1")"
  expect_code 2 "$(cat "$io/rc2")" "a continuation while the own checkpoint is still alive must stay held: $(cat "$io/out2")"
  expect_code 0 "$(cat "$io/rc3")" "once the own checkpoint has ended, the active continuation may end: $(cat "$io/out3")"
  pass "fm-turnend-guard codex: holds the turn while its own checkpoint runs, then the active continuation may end"
}

test_codex_allows_watcher_owned_by_another_session() {
  local dir checkpoint io pid
  dir=$(make_primary_dir "$TMP_ROOT/codex-foreign-checkpoint")
  : > "$dir/state/task1.meta"
  checkpoint=$(make_codex_checkpoint "$dir")
  io="$dir/foreign-io"
  mkdir -p "$io"
  # A different codex process starts the checkpoint; this hook's session did not.
  env -u CLAUDECODE "$CODEX_BIN" -c "\"$checkpoint\" \"$io/watcher.pid\"; :" &
  pid=$!
  while [ ! -s "$io/watcher.pid" ]; do sleep 0.05; done
  run_codex_hook "$dir" "$(codex_payload s1 t1 false)"
  kill "$(cat "$io/watcher.pid")" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 0 "$STATUS" "a healthy watcher outside this session's checkpoint is still supervision: $OUT"
  pass "fm-turnend-guard codex: a live watcher another session owns still allows the stop"
}


test_codex_missing_watcher_allows_stop_without_a_checkpoint_loop() {
  local dir
  dir=$(make_primary_dir "$TMP_ROOT/codex-missing-watcher")
  : > "$dir/state/task1.meta"
  run_codex_hook "$dir" "$(codex_payload s1 t1 false)"
  expect_code 0 "$STATUS" "a Codex stop with no watcher must end instead of blocking: $OUT"
  assert_contains "$OUT" "NO PERSISTENT WATCHER" "the allow must name the missing hold"
  assert_not_contains "$OUT" "fm-watch-checkpoint.sh" "the allow must not name a checkpoint command"
  run_codex_hook "$dir" "$(codex_payload s1 t1 true)"
  expect_code 0 "$STATUS" "the real active continuation must also end without a watcher: $OUT"
  assert_not_contains "$OUT" "start the next checkpoint" "the allow must not ask for another checkpoint"
  pass "fm-turnend-guard codex: a missing watcher allows initial and active stops without a checkpoint loop"
}

test_codex_detach_hold_allows_stop_when_the_watcher_is_healthy() {
  local dir pid
  dir=$(make_primary_dir "$TMP_ROOT/codex-detach-hold")
  : > "$dir/state/task1.meta"
  cat > "$dir/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
set -m
sleep 60 >/dev/null 2>&1 </dev/null &
pid=$!
disown "$pid" 2>/dev/null || true
identity=$(FM_STATE_OVERRIDE="$FM_HOME/state" bash -c '. "$1"; fm_pid_identity "$2"' _ "$FM_HOME/bin/fm-wake-lib.sh" "$pid")
mkdir -p "$FM_HOME/state/.watch.lock"
printf '%s\n' "$pid" > "$FM_HOME/state/.watch.lock/pid"
printf '%s\n' "$FM_HOME" > "$FM_HOME/state/.watch.lock/fm-home"
printf '%s\n' "$FM_HOME/bin/fm-watch.sh" > "$FM_HOME/state/.watch.lock/watcher-path"
printf '%s\n' "$identity" > "$FM_HOME/state/.watch.lock/pid-identity"
touch "$FM_HOME/state/.last-watcher-beat"
printf '%s\n' "$pid" > "$FM_HOME/state/detach-pid"
echo "watcher: ${FM_TEST_ARM_VERB:-started} pid=$pid"
exit 0
SH
  chmod +x "$dir/bin/fm-watch-arm.sh"
  run_codex_hook "$dir" "$(codex_payload s1 t1 false)"
  pid=$(cat "$dir/state/detach-pid" 2>/dev/null || true)
  [ -n "$pid" ] && kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 0 "$STATUS" "a confirmed detached hold must allow the stop: $OUT"
  assert_contains "$OUT" "FIRSTMATE WATCHER RE-ARMED" "a started hold must carry the re-arm notice"
  [ -n "$pid" ] || fail "the detach stub did not record a watcher pid"
  rm -rf "$dir/state/.watch.lock" "$dir/state/detach-pid"
  export FM_TEST_ARM_VERB=attached
  run_codex_hook "$dir" "$(codex_payload s1 t2 false)"
  unset FM_TEST_ARM_VERB
  pid=$(cat "$dir/state/detach-pid" 2>/dev/null || true)
  [ -n "$pid" ] && kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 0 "$STATUS" "an attached watcher must allow the stop: $OUT"
  [ -z "$OUT" ] || fail "an attached watcher must be silent: $OUT"
  pass "fm-turnend-guard codex: a started hold allows the stop with its notice, and an attached watcher stays silent"
}

test_codex_host_away_skips_the_detach_with_a_notice() {
  local dir pid identity
  dir=$(make_primary_dir "$TMP_ROOT/codex-host-away")
  : > "$dir/state/task1.meta"
  mkdir -p "$dir/config"
  : > "$dir/config/supervision-host"
  : > "$dir/state/.afk-contract"
  cat > "$dir/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$1" > "$FM_HOME/state/arm-called"
SH
  chmod +x "$dir/bin/fm-watch-arm.sh"
  run_codex_hook "$dir" "$(codex_payload s1 t1 false)"
  expect_code 0 "$STATUS" "a host home under an away record must allow the stop: $OUT"
  assert_contains "$OUT" "not running until the next checkpoint" "the allow must say away supervision is off"
  [ ! -e "$dir/state/arm-called" ] || fail "a host home under an away record must not detach a hold"
  bash -c 'sleep 30; :' _ --grok-hold >/dev/null 2>&1 &
  pid=$!
  identity=$(FM_STATE_OVERRIDE="$dir/state" bash -c '. "$1"; fm_pid_identity "$2"' _ "$dir/bin/fm-wake-lib.sh" "$pid")
  mkdir -p "$dir/state/.watch.lock"
  printf '%s\n' "$pid" > "$dir/state/.watch.lock/pid"
  printf '%s\n' "$dir" > "$dir/state/.watch.lock/fm-home"
  printf '%s\n' "$dir/bin/fm-watch.sh" > "$dir/state/.watch.lock/watcher-path"
  printf '%s\n' "$identity" > "$dir/state/.watch.lock/pid-identity"
  touch "$dir/state/.last-watcher-beat"
  run_codex_hook "$dir" "$(codex_payload s1 t2 false)"
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 0 "$STATUS" "a hold under an away record must allow the stop: $OUT"
  assert_contains "$OUT" "not running until the next checkpoint" "a hold must not read as away supervision"
  pass "fm-turnend-guard codex: a host home under an away record skips the detach and reports the gap"
}

test_codex_host_selected_allows_stop_without_a_second_watcher() {
  local dir
  dir=$(make_primary_dir "$TMP_ROOT/codex-host-selected")
  : > "$dir/state/task1.meta"
  mkdir -p "$dir/config"
  : > "$dir/config/supervision-host"
  cat > "$dir/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$1" > "$FM_HOME/state/arm-called"
exit 0
SH
  chmod +x "$dir/bin/fm-watch-arm.sh"
  run_codex_hook "$dir" "$(codex_payload s1 t1 false)"
  expect_code 0 "$STATUS" "a host-selected Codex home must allow the stop: $OUT"
  assert_not_contains "$OUT" "fm-watch-checkpoint.sh" "the allow must not name a checkpoint command"
  [ "$(cat "$dir/state/arm-called" 2>/dev/null)" = --detach-hold ] || fail "a host-selected home must still ask the arm for a watcher"
  pass "fm-turnend-guard codex: a selected supervision host home still lets the stop end through the arm"
}


test_codex_legacy_records_do_not_hold_active_stop() {
  local dir queue
  dir=$(make_primary_dir "$TMP_ROOT/codex-stale-record")
  queue='1790000000 1 signal task1.status done'
  printf '%s\n' "$queue" > "$dir/state/.wake-queue"
  printf 'turn=t1\nprogress=legacy\nblocks=2\n' > "$dir/state/.turnend-codex-block.s1"
  run_codex_hook "$dir" "$(codex_payload s1 t1 false)"
  expect_code 2 "$STATUS" "a legacy block counter must not allow an initial queued stop: $OUT"
  run_codex_hook "$dir" "$(codex_payload s1 t2 false)"
  expect_code 2 "$STATUS" "a new turn with a queued wake must request handling: $OUT"
  run_codex_hook "$dir" "$(codex_payload s2 t2 false)"
  expect_code 2 "$STATUS" "a new session with a queued wake must request handling: $OUT"
  run_codex_hook "$dir" "$(codex_payload s1 t2 true)"
  expect_code 0 "$STATUS" "an active continuation must stop regardless of the legacy record: $OUT"
  run_codex_hook "$dir" "$(codex_payload s3 t9 true)"
  expect_code 0 "$STATUS" "an active continuation from another hook needs no guard block record: $OUT"
  [ "$(cat "$dir/state/.wake-queue")" = "$queue" ] || fail "active continuations consumed a queued wake"
  pass "fm-turnend-guard codex: legacy block records do not change initial or active-stop behavior"
}


test_codex_queued_wake_allows_active_stop() {
  local dir queue
  dir=$(make_primary_dir "$TMP_ROOT/codex-queue-active")
  queue='1790000000 1 signal task1.status done'
  printf '%s\n' "$queue" > "$dir/state/.wake-queue"
  run_codex_hook "$dir" "$(codex_payload s1 t1 false)"
  expect_code 2 "$STATUS" "the initial queued stop must request handling: $OUT"
  assert_contains "$OUT" "acknowledge" "the block must name the pending wake repair"
  run_codex_hook "$dir" "$(codex_payload s1 t1 true)"
  expect_code 0 "$STATUS" "the real active continuation must allow the turn to end: $OUT"
  [ "$(cat "$dir/state/.wake-queue")" = "$queue" ] || fail "the active stop consumed a queued wake"
  pass "fm-turnend-guard codex: an active continuation ends with its queued wake retained"
}

test_codex_foreign_lock_owner_gets_read_only_exit() {
  local dir owner
  dir=$(make_primary_dir "$TMP_ROOT/codex-foreign-owner")
  : > "$dir/state/task1.meta"
  env -u CLAUDECODE "$CODEX_BIN" -c 'sleep 30; :' &
  owner=$!
  printf '%s\n' "$owner" > "$dir/state/.lock"
  run_codex_hook "$dir" "$(codex_payload s1 t1 false)"
  kill "$owner" 2>/dev/null || true
  wait "$owner" 2>/dev/null || true
  expect_code 0 "$STATUS" "a read-only Codex session must not be held by a home another live session owns: $OUT"
  assert_contains "$OUT" "OWNED BY ANOTHER LIVE SESSION" "the read-only exit must explain the ownership conflict"
  pass "fm-turnend-guard codex: a home owned by another live session gets the read-only diagnostic exit"
}

test_codex_no_work_stays_silent() {
  local dir
  dir=$(make_primary_dir "$TMP_ROOT/codex-idle")
  run_codex_hook "$dir" "$(codex_payload s1 t1 false)"
  expect_code 0 "$STATUS" "Codex with nothing in flight must allow the stop"
  [ -z "$OUT" ] || fail "Codex with nothing in flight produced output: $OUT"
  pass "fm-turnend-guard codex: silent with nothing in flight"
}


test_codex_queued_wake_remains_after_active_stop() {
  local dir queue
  dir=$(make_primary_dir "$TMP_ROOT/codex-queued-wake")
  queue='1790000000 1 signal task1.status done'
  printf '%s\n' "$queue" > "$dir/state/.wake-queue"
  run_codex_hook "$dir" "$(codex_payload s1 t1 false)"
  expect_code 2 "$STATUS" "a queued wake still needs handling after the last task clears: $OUT"
  assert_contains "$OUT" "acknowledge" "the block must name the pending wake repair"
  run_codex_hook "$dir" "$(codex_payload s1 t1 true)"
  expect_code 0 "$STATUS" "the active continuation may end after the last task clears: $OUT"
  [ "$(cat "$dir/state/.wake-queue")" = "$queue" ] || fail "the active stop acknowledged the wake"
  rm -f "$dir/state/.wake-queue"
  run_codex_hook "$dir" "$(codex_payload s1 t1 true)"
  expect_code 0 "$STATUS" "after the queued wake clears, an idle Codex turn may end: $OUT"
  pass "fm-turnend-guard codex: queued work survives the active stop after the last task clears"
}

test_non_codex_default_mode_keeps_one_shot_allow() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/non-codex-one-shot")
  : > "$dir/state/task1.meta"
  out=$(run_hook "$dir" true); status=$?
  expect_code 0 "$status" "the default (non-Codex) mode keeps its one-shot stop_hook_active allow: $out"
  out=$(run_hook "$dir" false); status=$?
  expect_code 2 "$status" "the default (non-Codex) mode still blocks a first unsupervised stop"
  pass "fm-turnend-guard: non-Codex default mode keeps its one-shot allow"
}

test_secondmate_event_instructions_finish_turn() {
  local dir out
  dir=$(make_secondmate_dir "$TMP_ROOT/sm-event-instructions")
  cp -R "$ROOT/bin/." "$dir/bin/"
  mkdir -p "$dir/parent/state"
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$dir/parent" > "$dir/.fm-secondmate-parent"
  out=$(FM_HOME="$dir" FM_TASK_INBOX="$dir/parent/state/sm-test-1.inbox" TMUX=fixture,1,0 TMUX_PANE=%27 "$dir/bin/fm-supervision-instructions.sh" --harness codex)
  assert_contains "$out" 'Mode: Secondmate event-driven turns.' "secondmate must receive the outside-turn protocol"
  assert_contains "$out" 'end this turn' "secondmate must finish its handling turn"
  assert_contains "$out" 'If bin/fm-watch.sh --secondmate reports a failure, tell the parent that the outside-turn watcher failed, then stop.' "secondmate failure must end the turn"
  assert_not_contains "$out" 'run one bin/fm-watch-checkpoint.sh' "secondmate fallback must not name a checkpoint run"
  out=$(FM_HOME="$dir" FM_CODEX_WATCH_CHECKPOINT=7 FM_TASK_INBOX="$dir/parent/state/sm-test-1.inbox" TMUX=fixture,1,0 TMUX_PANE=%27 "$dir/bin/fm-supervision-instructions.sh" --harness codex --repair-line)
  assert_contains "$out" 'if it reports a failure, do not start a foreground checkpoint' "secondmate repair must not start a checkpoint"
  assert_not_contains "$out" 'bin/fm-watch-checkpoint.sh' "secondmate repair must not print a checkpoint command"
  pass "secondmate instructions end the handling turn without model polling"
}


test_secondmate_active_stop_retains_queued_wake() {
  local dir queue
  dir=$(make_secondmate_dir "$TMP_ROOT/sm-active-stop")
  cp -R "$ROOT/bin/." "$dir/bin/"
  mkdir -p "$dir/parent/state"
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$dir/parent" > "$dir/.fm-secondmate-parent"
  queue='1790000000 1 signal task1.status done'
  printf '%s\n' "$queue" > "$dir/state/.wake-queue"
  export FM_TASK_INBOX="$dir/parent/state/sm-test-1.inbox" TMUX=fixture,1,0 TMUX_PANE=%27
  run_codex_hook "$dir" "$(codex_payload s1 t1 false)"
  expect_code 2 "$STATUS" "the initial secondmate stop must request handling: $OUT"
  assert_not_contains "$OUT" "fm-watch-checkpoint.sh" "the secondmate block must not print a checkpoint command"
  run_codex_hook "$dir" "$(codex_payload s1 t1 true)"
  unset FM_TASK_INBOX TMUX TMUX_PANE
  expect_code 0 "$STATUS" "the active secondmate continuation must allow stop: $OUT"
  [ "$(cat "$dir/state/.wake-queue")" = "$queue" ] || fail "the active secondmate stop consumed a queued wake"
  pass "fm-turnend-guard codex: an active secondmate continuation ends with its queued wake retained"
}

test_secondmate_event_status_requires_notification_owner() {
  local dir out status
  dir=$(make_secondmate_dir "$TMP_ROOT/sm-event-status")
  cp -R "$ROOT/bin/." "$dir/bin/"
  out=$(FM_HOME="$dir" "$dir/bin/fm-watch.sh" --secondmate-status 2>&1)
  status=$?
  expect_code 1 "$status" "a missing outside-turn owner must refuse readiness"
  assert_contains "$out" 'secondmate watcher: not ready' "status must explain the missing notification proof"
  pass "secondmate readiness fails closed without its watcher notification owner"
}

test_secondmate_event_watcher_survives_and_notifies() {
  local dir
  command -v tmux >/dev/null 2>&1 || { printf 'skip: tmux not found for secondmate event watcher\n'; return; }
  dir=$(make_secondmate_dir "$TMP_ROOT/sm-event-runtime")
  cp -R "$ROOT/bin/." "$dir/bin/"
  if ! python3 - "$dir" "$BASH" "$CODEX_BIN" <<'PY'
import json, os, pathlib, shlex, shutil, signal, subprocess, sys, tempfile, time
root = pathlib.Path(sys.argv[1])
socket_root = pathlib.Path(tempfile.mkdtemp(prefix='fm-sm-event-', dir='/tmp'))
socket = str(socket_root/'socket')
(root/'parent/state').mkdir(parents=True)
(root/'config').mkdir(exist_ok=True)
(root/'bashbin').mkdir()
os.symlink(sys.argv[2], root/'bashbin/bash')
(root/'.fm-secondmate-parent').write_text('schema=fm-secondmate-parent.v1\nroute=local\nparent_home='+str(root/'parent')+'\n')
fixture = root/'session.py'
fixture.write_text(r'''
import json, os, pathlib, signal, subprocess, sys, time
root = pathlib.Path(sys.argv[1])
watch = str(root/'bin/fm-watch.sh')
def phase(name, **details):
    (root/'phase.json').write_text(json.dumps({'phase':name,'at':time.time(),**details}))
def run(*args, input_text=None):
    phase('command', argv=args)
    result=subprocess.run(args, input=input_text, text=True, capture_output=True, timeout=25)
    phase('command-returned', argv=args, exit_code=result.returncode)
    return result
def require(ok, message):
    if not ok: raise RuntimeError(message)
turns=[0]
def guard(active=False):
    if not active: turns[0]+=1
    return run(str(root/'bin/fm-turnend-guard.sh'),input_text=json.dumps({'session_id':'sm-event','turn_id':'test-'+str(turns[0]),'stop_hook_active':active}))
def until(test, label):
    phase('condition-wait', label=label)
    for _ in range(400):
        if test(): return
        time.sleep(0.1)
    raise RuntimeError('bounded condition did not become true: '+label)
try:
    phase('fixture-start')
    (root/'state/.lock').write_text(str(os.getppid())+'\n')
    check=root/'state/probe.check.sh'
    check.write_text('#!/usr/bin/env bash\n[ ! -f "'+str(root/'trigger')+'" ] || echo actionable\n')
    check.chmod(0o700)
    r=run(str(root/'bin/fm-check-register.sh'), 'probe')
    require(r.returncode==0, 'check registration: '+r.stderr)
    require(run(str(root/'bin/fm-harness.sh')).stdout.strip()=='codex', 'portable fixture did not establish a Codex-shaped ancestor')
    require(guard().returncode==2, 'selected secondmate ended blind without a watcher')
    require(guard(True).returncode==0, 'unproven watcher lost the active-continuation allow')
    require(not (root/'parent/state/sm-test-1.status').exists(), 'secondmate guard wrote a parent blocker')
    r=run(watch, '--secondmate')
    require(r.returncode==0, 'outside-turn start: '+r.stdout+r.stderr)
    until(lambda:run(watch,'--secondmate-status').returncode==0,'outside-turn watcher readiness')
    pid=(root/'state/.watch.lock/pid').read_text().strip()
    r=run(watch, '--secondmate')
    require(r.returncode==0 and (root/'state/.watch.lock/pid').read_text().strip()==pid, 'repeat start changed the singleton')
    require(run(watch, '--secondmate-status').returncode==0, 'live watcher was not ready')
    require(guard().returncode==0, 'live outside-turn watcher did not permit the real guard to stop')
    os.kill(int(pid),signal.SIGSTOP)
    try:
        os.utime(root/'state/.last-watcher-beat',(1,1))
        require(guard().returncode==2, 'stale beacon allowed a secondmate stop')
    finally:os.kill(int(pid),signal.SIGCONT)
    until(lambda:run(watch,'--secondmate-status').returncode==0,'fresh beacon after resume')
    binding=(root/'state/.secondmate-watch').read_text()
    os.kill(int(pid),signal.SIGSTOP)
    try:
        lines=binding.splitlines();lines[3]='/tmp/wrong-secondmate-socket'
        (root/'state/.secondmate-watch').write_text('\n'.join(lines)+'\n')
        require(guard().returncode==2 and guard(True).returncode==0, 'mismatched route allowed a fresh stop or lost the active-continuation allow')
    finally:
        (root/'state/.secondmate-watch').write_text(binding)
        os.kill(int(pid),signal.SIGCONT)
    inbox=root/'parent/state/sm-test-1.inbox'
    time.sleep(2)
    require(not list(inbox.glob('*.msg')), 'no-change heartbeat rang the mate')
    (root/'trigger').touch()
    until(lambda: bool(list(inbox.glob('*.msg'))), 'first notification')
    (root/'trigger').unlink()
    rec=next(inbox.glob('*.msg'))
    require('FIRSTMATE_OP' in rec.read_text() and 'watcher' in rec.read_text(), 'notification lost its typed watcher envelope')
    require((root/'state/.wake-queue').stat().st_size>0, 'notification was written before the durable wake')
    os.utime(rec,(1,1))
    retry=run(str(root/'bashbin/bash'),'-c','. "$1/bin/fm-task-inbox-lib.sh"; fm_task_inbox_due_action "$2/state" sm-test-1','_',str(root),str(root/'parent'))
    require(retry.returncode==0 and retry.stdout.startswith('ring '+str(rec)), 'parent retry owner did not select the child-written ordinary record')
    time.sleep(2)
    require(len(list(inbox.glob('*.msg')))==1, 'pending input produced duplicate notification records')
    require(run(watch, '--secondmate-status').returncode==0, 'watcher stopped after its actionable wake')
    (inbox/'handled').mkdir(exist_ok=True)
    rec.rename(inbox/'handled'/rec.name)
    (root/'trigger').touch()
    until(lambda: bool(list(inbox.glob('*.msg'))), 'notification after acknowledgement')
    (root/'trigger').unlink()
    require(len(list((inbox/'handled').glob('*.msg')))==1, 'delivery consumed an acknowledgement')
    for pending in inbox.glob('*.msg'): pending.rename(inbox/'handled'/pending.name)
    queued=(root/'state/.wake-queue').stat().st_size
    inbox.chmod(0o500)
    try:
        (root/'trigger').touch()
        until(lambda:(root/'state/.wake-queue').stat().st_size>queued,'wake during failing notification')
        (root/'trigger').unlink()
        time.sleep(2)
        require(not list(inbox.glob('*.msg')) and run(watch,'--secondmate-status').returncode==0, 'failed notification stopped the idle watcher')
    finally: inbox.chmod(0o700)
    until(lambda: bool(list(inbox.glob('*.msg'))), 'retried notification')
    lines=(root/'state/.secondmate-watch').read_text().splitlines()
    lines[1]='mismatched-process-identity'
    (root/'state/.secondmate-watch').write_text('\n'.join(lines)+'\n')
    require(run(watch, '--secondmate-status').returncode==1, 'reused session identity supplied readiness')
    until(lambda: not (root/'state/.watch.lock/pid').exists(), 'identity-loss shutdown')
    require(bool(list(inbox.glob('*.msg'))), 'owner shutdown acknowledged an unhandled event')
    # Independent unsupported-owner scenario: no pending input is claimed here.
    (root/'state/.wake-queue').write_text('')
    (root/'config/supervision-host').touch()
    (root/'config/supervision-host-off').unlink(missing_ok=True)
    require(run(watch,'--secondmate-selected').returncode==1,'host ownership did not take precedence')
    stopped=guard()
    text=stopped.stdout+stopped.stderr
    require(stopped.returncode==0, 'selected supervision host still blocked the stop: '+text)
    require('fm-watch-checkpoint.sh' not in text, 'host allow named a checkpoint')
    (root/'result.json').write_text(json.dumps({'passed': True, 'watcher_pid':pid}))
except Exception as exc:
    (root/'result.json').write_text(json.dumps({'passed':False,'error':str(exc)}))
''')
env={k:v for k,v in os.environ.items() if not k.startswith('FM_') and k not in ('TMUX','TMUX_PANE','CLAUDECODE')}
env.update(FM_HOME=str(root), FM_ROOT_OVERRIDE=str(root), FM_STATE_OVERRIDE=str(root/'state'), FM_CONFIG_OVERRIDE=str(root/'config'),
           FM_TASK_INBOX=str(root/'parent/state/sm-test-1.inbox'), FM_POLL='1', FM_HEARTBEAT='1', FM_HEARTBEAT_MAX='1', FM_CHECK_INTERVAL='1',
           PATH=str(root/'bashbin')+os.pathsep+os.environ['PATH'])
def tmux(*args):
    return subprocess.run(['tmux','-S',socket,*args],env=env,text=True,capture_output=True)
try:
    command=shlex.join([sys.executable,str(fixture),str(root)])+'; :'
    r=tmux('new-session','-d','-s','fixture','-n','sm-test-1','-c',str(root),shlex.join([sys.argv[3],'-c',command]))
    if r.returncode: raise RuntimeError(r.stderr)
    for _ in range(1000):
        if (root/'result.json').exists(): break
        time.sleep(0.1)
    if not (root/'result.json').exists():
        phase=(root/'phase.json').read_text() if (root/'phase.json').exists() else 'not started'
        log=root/'state/.secondmate-watch.log'
        raise RuntimeError('fixture timed out; '+phase+'\n'+(log.read_text() if log.exists() else 'no watcher log'))
    result=json.loads((root/'result.json').read_text())
    if not result['passed']:
        log=root/'state/.secondmate-watch.log'
        inbox=root/'parent/state/sm-test-1.inbox'
        state={p.name:p.read_text() for p in (root/'state/.secondmate-watch',root/'state/.secondmate-watch-message') if p.exists()}
        raise RuntimeError(result['error']+'\nstate='+json.dumps(state)+'\ninbox='+str(list(inbox.glob('**/*')))+'\n'+(log.read_text() if log.exists() else 'no watcher log'))
finally:
    tmux('kill-server')
    for _ in range(100):
        if not (root/'state/.watch.lock/pid').exists(): break
        time.sleep(0.1)
    lock=root/'state/.watch.lock/pid'
    if lock.exists():
        pid=int(lock.read_text())
        args=subprocess.run(['ps','-p',str(pid),'-o','args='],text=True,capture_output=True).stdout
        if str(root/'bin/fm-watch.sh') in args: os.kill(pid,signal.SIGTERM)
    # This directory belongs only to this fixture; cleanup must preserve its error.
    shutil.rmtree(socket_root,ignore_errors=True)
PY
  then
    fail "secondmate event watcher runtime failed"
  fi
  pass "secondmate watcher survives wakes, deduplicates inbox notifications and stops on identity loss"
}

test_secondmate_event_scope_and_clock() {
  local dir out status
  dir=$(make_secondmate_dir "$TMP_ROOT/sm-event-scope")
  cp -R "$ROOT/bin/." "$dir/bin/"
  mkdir -p "$dir/parent/state" "$dir/config"
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$dir/parent" > "$dir/.fm-secondmate-parent"
  for scope in primary invalid remote away host; do
    printf 'sm-test-1\n' > "$dir/.fm-secondmate-home"
    printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$dir/parent" > "$dir/.fm-secondmate-parent"
    case "$scope" in
      primary) rm "$dir/.fm-secondmate-home" ;;
      invalid) printf 'bad marker!\n' > "$dir/.fm-secondmate-home" ;;
      remote) printf 'schema=fm-secondmate-parent.v1\nroute=remote\n' > "$dir/.fm-secondmate-parent" ;;
      away) touch "$dir/state/.afk" ;;
      host) touch "$dir/config/supervision-host" ;;
    esac
    if FM_HOME="$dir" FM_TASK_INBOX="$dir/parent/state/sm-test-1.inbox" TMUX=fixture,1,0 TMUX_PANE=%27 "$dir/bin/fm-watch.sh" --secondmate-selected; then
      fail "unsupported $scope scope was selected"
    fi
    rm -f "$dir/state/.afk" "$dir/config/supervision-host"
  done
  out=$(FM_HOME="$dir" "$dir/bin/fm-brief.sh" --secondmate --no-projects lab-charter 2>&1); status=$?
  expect_code 0 "$status" "charter generation failed: $out"
  assert_contains "$(cat "$dir/data/lab-charter/brief.md")" 'end the turn when the emitted supervision protocol proves' "charter omitted the conditional turn end"
  dir=$(make_primary_dir "$TMP_ROOT/sm-heartbeat-clock")
  cp -R "$ROOT/bin/." "$dir/bin/"
  python3 - "$dir/state/.last-heartbeat" <<'PY'
import os,pathlib,sys
p=pathlib.Path(sys.argv[1]);p.touch();os.utime(p,(1,1))
PY
  out=$(FM_HOME="$dir" FM_WATCH_NOW=100 FM_WATCH_ONCE=1 FM_HEARTBEAT=1 FM_HEARTBEAT_MAX=1 "$dir/bin/fm-watch.sh" 2>&1); status=$?
  expect_code 0 "$status" "one-clock watcher failed: $out"
  assert_contains "$(cat "$dir/state/.watch-triage.log")" 'absorbed heartbeat (no captain-relevant change)' "clock case never absorbed a heartbeat"
  assert_not_contains "$out" 'heartbeat' "no-change heartbeat escaped triage"
  pass "secondmate selection excludes unsupported scopes and the test clock proves heartbeat absorption"
}

# A Herdr pane only names the binding candidate. Real processes stand in for the
# pane shell, its session-lock-owning child and an unrelated stranger; a fake
# herdr reports process-info about them and a fake tty foreground serves tmux.
# Only a leftover --grok-hold is takeover-eligible: a managed-hold or other
# healthy owner keeps its protocol, so the route is not selected, the start
# leaves that owner running, and the Codex Stop hook still allows the stop.
test_secondmate_other_owner_keeps_protocol() {
  local dir out rc owner identity
  dir=$(make_secondmate_dir "$TMP_ROOT/sm-other-owner")
  cp -R "$ROOT/bin/." "$dir/bin/"
  mkdir -p "$dir/parent/state"
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$dir/parent" > "$dir/.fm-secondmate-parent"
  : > "$dir/state/task1.meta"
  for mode in --managed-hold --grok-hold; do
    bash -c '
      trap "kill %1 2>/dev/null; wait; exit" TERM
      sleep 60 & wait
    ' fm-watch.sh "$mode" & owner=$!
    identity=$(bash -c '. "$1"; fm_pid_identity "$2"' _ "$dir/bin/fm-wake-lib.sh" "$owner") || fail "could not read the $mode watcher's identity"
    record_watcher_lock "$dir" "$owner" "$identity"
    touch "$dir/state/.last-watcher-beat"
    rc=0; FM_HOME="$dir" FM_TASK_INBOX="$dir/parent/state/sm-test-1.inbox" TMUX=fixture,1,0 TMUX_PANE=%27 \
      "$dir/bin/fm-watch.sh" --secondmate-selected || rc=$?
    if [ "$mode" = --managed-hold ]; then
      expect_code 1 "$rc" "a healthy $mode owner selected the secondmate route"
      rc=0; out=$(FM_HOME="$dir" FM_TASK_INBOX="$dir/parent/state/sm-test-1.inbox" TMUX=fixture,1,0 TMUX_PANE=%27 \
        "$dir/bin/fm-watch.sh" --secondmate 2>&1) || rc=$?
      [ "$rc" -ne 0 ] || fail "the secondmate start ran over a healthy $mode owner: $out"
      kill -0 "$owner" 2>/dev/null || fail "the secondmate start stopped a healthy $mode owner"
      export FM_TASK_INBOX="$dir/parent/state/sm-test-1.inbox" TMUX=fixture,1,0 TMUX_PANE=%27
      run_codex_hook "$dir" "$(codex_payload s1 t1 false)"
      unset FM_TASK_INBOX TMUX TMUX_PANE
      expect_code 0 "$STATUS" "the Stop hook blocked a secondmate home a healthy $mode owner supervises: $OUT"
    else
      expect_code 0 "$rc" "a leftover $mode watcher in a Codex home was not selected for takeover"
    fi
    kill "$owner" 2>/dev/null || true
    wait "$owner" 2>/dev/null || true
  done
  pass "secondmate takeover is limited to a leftover --grok-hold; a managed-hold owner keeps its protocol and the stop"
}

test_secondmate_event_herdr_binding() {
  local dir shell owner stranger identity real_ps out rc i watcher start elapsed fake_watcher other_watcher dead_pid status
  local -a herdr_env=(HERDR_SESSION=lab HERDR_PANE_ID=w1:p1) tmux_env=("TMUX=/tmp/fm-fake-tmux-socket,1,0" TMUX_PANE=%27)
  dir=$(make_secondmate_dir "$TMP_ROOT/sm-event-herdr")
  cp -R "$ROOT/bin/." "$dir/bin/"
  mkdir -p "$dir/parent/state" "$dir/fakebin"
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$dir/parent" > "$dir/.fm-secondmate-parent"
  cat > "$dir/fakebin/herdr" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_T_HERDR_LOG"
case "${1:-} ${2:-}" in
  "pane process-info") [ ! -e "$FM_T_HERDR_HANG" ] || sleep 30; cat "$FM_T_HERDR_INFO" ;;
  "status --json") printf '{"client":{"version":"0.7.4","protocol":14},"server":{"running":true}}\n' ;;
  "agent get") printf '{"result":{"agent":{"agent":"codex","agent_status":"idle"}}}\n' ;;
  "pane read")
    printf '  >_ OpenAI Codex (v0.162.1)\n\n'
    if [ -s "$FM_T_HERDR_COMPOSER" ]; then
      fold -w 48 "$FM_T_HERDR_COMPOSER" | awk 'NR == 1 { print "› " $0; next } { print "  " $0 }'
    else
      printf '› \n'
    fi
    printf '\n  GPT-6-Sol medium · main · 100%% context left\n' ;;
  "pane send-text") printf '%s' "$4" >> "$FM_T_HERDR_COMPOSER" ;;
  "pane send-keys") [ "$4" != Enter ] || : > "$FM_T_HERDR_COMPOSER" ;;
esac
exit 0
SH
  cat > "$dir/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
case "$*" in
  *pane_pid*) printf '%s\n' "$FM_T_SHELL" ;;
  *pane_tty*) printf '/dev/ttys-fm-fake\n' ;;
  *) exit 1 ;;
esac
SH
  cat > "$dir/fakebin/ps" <<'SH'
#!/usr/bin/env bash
[ "${1:-}" != -t ] || { printf '%s %s %s sleep\n' "$FM_T_OWNER" "$FM_T_OWNER" "$FM_T_OWNER"; exit 0; }
exec "$FM_T_REAL_PS" "$@"
SH
  real_ps=$(command -v ps)
  chmod +x "$dir/fakebin/herdr" "$dir/fakebin/tmux" "$dir/fakebin/ps"
  # The lock owner is a Codex-named session below the pane shell. Told to, it
  # runs the production fm_secondmate_watch_start, so the binding under test
  # is the one production writes; it then stays up as the lock owner for at
  # most two minutes, so a failed run leaves nothing behind for long.
  cat > "$dir/owner.sh" <<'SH'
printf '%s\n' "$$" > "$FM_HOME/state/.lock"
printf '%s\n' "$$" > "$FM_T_DIR/owner.pid"
i=0
while [ ! -e "$FM_T_DIR/start" ] && [ "$i" -lt 1200 ]; do sleep 0.05; i=$((i + 1)); done
rc=0
. "$FM_HOME/bin/fm-push-transition-lib.sh" && fm_secondmate_watch_start > "$FM_T_DIR/start.out" 2>&1 || rc=$?
printf '%s\n' "$rc" > "$FM_T_DIR/start.rc"
i=0
while [ ! -e "$FM_T_DIR/start2" ] && [ "$i" -lt 2400 ]; do sleep 0.05; i=$((i + 1)); done
rc=0
[ ! -e "$FM_T_DIR/start2" ] || { fm_secondmate_watch_start > "$FM_T_DIR/start2.out" 2>&1 || rc=$?; printf '%s\n' "$rc" > "$FM_T_DIR/start2.rc"; }
i=0
while [ "$i" -lt 120 ]; do sleep 1; i=$((i + 1)); done
SH
  # shellcheck disable=SC2016 # positional params expand in the child shell.
  env -u TMUX -u TMUX_PANE FM_HOME="$dir" STATE="$dir/state" CONFIG="$dir/config" FM_T_DIR="$dir" \
    FM_TASK_INBOX="$dir/parent/state/sm-test-1.inbox" PATH="$dir/fakebin:$PATH" FM_T_REAL_PS="$real_ps" \
    FM_T_HERDR_INFO="$dir/process-info.json" FM_T_HERDR_LOG="$dir/herdr.log" FM_T_HERDR_COMPOSER="$dir/composer" \
    FM_T_HERDR_HANG="$dir/hang" FM_BACKEND_HERDR_IDLE_SHELL_PROOF_POLLS=1 FM_POLL=1 "${herdr_env[@]}" \
    "$BASH" -c '"$1" "$2" & wait' _ "$CODEX_BIN" "$dir/owner.sh" >/dev/null 2>&1 &
  shell=$!
  sleep 60 >/dev/null 2>&1 &
  stranger=$!
  i=0
  while [ ! -s "$dir/owner.pid" ] && [ "$i" -lt 200 ]; do sleep 0.05; i=$((i + 1)); done
  [ -s "$dir/owner.pid" ] || { kill "$shell" "$stranger" 2>/dev/null; fail "the fixture's lock owner never started"; }
  owner=$(cat "$dir/owner.pid")

  sm_call() {  # [VAR=value...] <function> [args...]: one route function in this home
    local -a envs=()
    while [ "$#" -gt 0 ] && [[ $1 == *=* ]]; do envs+=("$1"); shift; done
    # shellcheck disable=SC2016 # positional params expand in the child shell.
    env -u TMUX -u TMUX_PANE -u HERDR_SESSION -u HERDR_PANE_ID FM_HOME="$dir" STATE="$dir/state" CONFIG="$dir/config" \
      FM_TASK_INBOX="$dir/parent/state/sm-test-1.inbox" PATH="$dir/fakebin:$PATH" FM_T_REAL_PS="$real_ps" FM_T_SHELL="$shell" FM_T_OWNER="$owner" \
      FM_T_HERDR_INFO="$dir/process-info.json" FM_T_HERDR_LOG="$dir/herdr.log" FM_T_HERDR_COMPOSER="$dir/composer" \
      FM_T_HERDR_HANG="$dir/hang" FM_BACKEND_HERDR_IDLE_SHELL_PROOF_POLLS=1 ${envs[@]+"${envs[@]}"} \
      "$BASH" -c '. "$FM_HOME/bin/fm-push-transition-lib.sh" && "$@"' _ "$@"
  }
  herdr_info() {  # <pane-id> <shell-pid> <foreground-pid>
    printf '{"result":{"type":"pane_process_info","process_info":{"pane_id":"%s","shell_pid":%s,"foreground_process_group_id":%s,"foreground_processes":[{"pid":%s,"name":"codex","argv0":"codex"}]}}}\n' \
      "$1" "$2" "$3" "$3" > "$dir/process-info.json"
  }
  binding() {  # <line>...: replace the binding file
    printf '%s\n' "$@" > "$dir/state/.secondmate-watch"
  }
  expect_binding() {  # <expected-exit> <label> [VAR=value...]
    local expected=$1 label=$2 status=0
    shift 2
    sm_call "$@" fm_secondmate_watch_binding_valid >/dev/null 2>&1 || status=$?
    expect_code "$expected" "$status" "$label"
  }

  rc=0; env -u TMUX -u TMUX_PANE FM_HOME="$dir" FM_TASK_INBOX="$dir/parent/state/sm-test-1.inbox" "${herdr_env[@]}" \
    "$dir/bin/fm-watch.sh" --secondmate-selected || rc=$?
  expect_code 0 "$rc" "a local Codex secondmate in a Herdr pane was not selected"
  rc=0; env -u TMUX -u TMUX_PANE FM_HOME="$dir" FM_TASK_INBOX="$dir/parent/state/sm-test-1.inbox" HERDR_SESSION=lab \
    "$dir/bin/fm-watch.sh" --secondmate-selected || rc=$?
  expect_code 1 "$rc" "a Herdr session without HERDR_PANE_ID was selected"
  rc=0; env -u TMUX -u TMUX_PANE FM_HOME="$dir" FM_TASK_INBOX="$dir/parent/state/sm-test-1.inbox" HERDR_PANE_ID=w1:p1 \
    "$dir/bin/fm-watch.sh" --secondmate-selected || rc=$?
  expect_code 0 "$rc" "a Herdr pane without HERDR_SESSION (the default session) was not selected"

  identity=$(sm_call fm_pid_identity "$owner") || fail "could not read the lock owner's identity"
  herdr_info w1:p1 "$shell" "$owner"
  expect_binding 1 "a missing binding file validated" "${herdr_env[@]}"
  # A healthy leftover --grok-hold watcher (left by a Grok-era launch or a
  # detached Stop-hook hold) holds this home's lock, and another home has
  # a watcher of its own: the production start must stop only this home's.
  # Stop and reap the sleeper when its watcher wrapper receives TERM, so it
  # cannot outlive cleanup while holding the test runner output pipe open.
  bash -c '
    trap "kill %1 2>/dev/null; wait; exit" TERM
    sleep 300 & wait
  ' fm-watch.sh --grok-hold & fake_watcher=$!
  mkdir -p "$dir/state/.watch.lock" "$dir/other/state/.watch.lock"
  printf '%s\n' "$fake_watcher" > "$dir/state/.watch.lock/pid"
  printf '%s\n' "$dir" > "$dir/state/.watch.lock/fm-home"
  printf '%s\n' "$dir/bin/fm-watch.sh" > "$dir/state/.watch.lock/watcher-path"
  bash -c '. "$1"; fm_pid_identity "$2"' _ "$dir/bin/fm-wake-lib.sh" "$fake_watcher" > "$dir/state/.watch.lock/pid-identity" \
    || fail "could not record the leftover watcher's identity"
  : > "$dir/state/.last-watcher-beat"
  sleep 300 & other_watcher=$!
  printf '%s\n' "$other_watcher" > "$dir/other/state/.watch.lock/pid"
  rc=0; env -u TMUX -u TMUX_PANE FM_HOME="$dir" FM_TASK_INBOX="$dir/parent/state/sm-test-1.inbox" "${herdr_env[@]}" \
    "$dir/bin/fm-watch.sh" --secondmate-selected || rc=$?
  expect_code 0 "$rc" "a leftover watcher from another ownership mode deselected this home"
  : > "$dir/start"
  i=0
  while [ ! -s "$dir/start.rc" ] && [ "$i" -lt 400 ]; do sleep 0.05; i=$((i + 1)); done
  [ -s "$dir/start.rc" ] || fail "the production watcher start never returned"
  [ "$(cat "$dir/start.rc")" = 0 ] || fail "the production start failed behind the leftover watcher: $(cat "$dir/start.out" 2>/dev/null)"
  wait "$fake_watcher" 2>/dev/null || true
  kill -0 "$fake_watcher" 2>/dev/null && fail "the production start left this home's leftover watcher running"
  kill -0 "$other_watcher" 2>/dev/null || fail "the production start stopped another home's watcher"
  kill "$other_watcher" 2>/dev/null || true
  out=$(cat "$dir/state/.secondmate-watch" 2>/dev/null || true)
  expect_binding 0 "the binding the production start wrote did not validate" "${herdr_env[@]}"
  watcher=$(cat "$dir/state/.watch.lock/pid" 2>/dev/null || true)
  if [ -n "$watcher" ] && ps -o args= -p "$watcher" 2>/dev/null | grep -Fq -- "$dir/bin/fm-watch.sh --secondmate-hold"; then
    kill "$watcher" 2>/dev/null || true
  fi
  [ "$(printf '%s\n' "$out" | sed -n 5p)" = herdr ] \
    || fail "the production start did not record a Herdr binding:"$'\n'"$out"$'\n'"$(cat "$dir/start.out" 2>/dev/null)"
  [ "$(printf '%s\n' "$out" | sed -n 3,4p | tr '\n' ' ')" = 'lab:w1:p1 lab ' ] \
    || fail "the production start recorded the wrong Herdr target or route: $out"
  : > "$dir/hang"
  start=$(date +%s)
  expect_binding 1 "a hung Herdr process-info read validated" "${herdr_env[@]}"
  elapsed=$(( $(date +%s) - start ))
  rm -f "$dir/hang"
  [ "$elapsed" -le 9 ] || fail "a hung Herdr process-info read held the binding proof for ${elapsed}s"
  binding "$owner" "$identity" lab:w1:p1 lab herdr
  expect_binding 0 "a proven Herdr binding did not validate" "${herdr_env[@]}"
  binding "$owner" "$identity" default:w1:p1 default herdr
  expect_binding 0 "a default-session Herdr binding did not validate without HERDR_SESSION" HERDR_PANE_ID=w1:p1
  expect_binding 1 "a default-session binding validated for another pane" HERDR_PANE_ID=w2:p2
  binding "$owner" "$identity" lab:w1:p1 lab herdr
  expect_binding 1 "a Herdr binding validated without HERDR_PANE_ID" HERDR_SESSION=lab
  herdr_info w2:p2 "$shell" "$owner"
  expect_binding 1 "a binding recorded for another pane validated" HERDR_SESSION=lab HERDR_PANE_ID=w2:p2
  expect_binding 1 "process-info describing a different pane validated" "${herdr_env[@]}"
  herdr_info w1:p1 "$stranger" "$owner"
  expect_binding 1 "a lock owner outside the pane's process tree validated" "${herdr_env[@]}"
  herdr_info w1:p1 "$shell" "$stranger"
  expect_binding 1 "a lock owner outside the foreground group validated" "${herdr_env[@]}"
  herdr_info w1:p1 "$shell" "$owner"
  binding "$owner" mismatched-process-identity lab:w1:p1 lab herdr
  expect_binding 1 "a changed lock-owner identity validated" "${herdr_env[@]}"
  binding "$owner" "$identity" lab:w1:p1 lab herdr
  printf '%s\n' "$stranger" > "$dir/state/.lock"
  expect_binding 1 "a binding for a replaced lock owner validated" "${herdr_env[@]}"
  printf '%s\n' "$owner" > "$dir/state/.lock"
  expect_binding 0 "the restored Herdr binding did not validate" "${herdr_env[@]}"

  # A failed binding proof behind a healthy leftover watcher must leave that
  # watcher running: the start proves the new binding before it stops it.
  bash -c '
    trap "kill %1 2>/dev/null; wait; exit" TERM
    sleep 300 & wait
  ' fm-watch.sh --grok-hold & fake_watcher=$!
  mkdir -p "$dir/state/.watch.lock"
  printf '%s\n' "$fake_watcher" > "$dir/state/.watch.lock/pid"
  printf '%s\n' "$dir" > "$dir/state/.watch.lock/fm-home"
  printf '%s\n' "$dir/bin/fm-watch.sh" > "$dir/state/.watch.lock/watcher-path"
  bash -c '. "$1"; fm_pid_identity "$2"' _ "$dir/bin/fm-wake-lib.sh" "$fake_watcher" > "$dir/state/.watch.lock/pid-identity" \
    || fail "could not record the second leftover watcher's identity"
  : > "$dir/state/.last-watcher-beat"
  herdr_info w2:p2 "$shell" "$owner"
  : > "$dir/start2"
  i=0
  while [ ! -s "$dir/start2.rc" ] && [ "$i" -lt 400 ]; do sleep 0.05; i=$((i + 1)); done
  [ -s "$dir/start2.rc" ] || fail "the production start behind a failing proof never returned"
  [ "$(cat "$dir/start2.rc")" != 0 ] || fail "the production start succeeded on a binding proof that should fail"
  kill -0 "$fake_watcher" 2>/dev/null || fail "a failed binding proof stopped this home's leftover watcher"
  kill "$fake_watcher" 2>/dev/null || true
  wait "$fake_watcher" 2>/dev/null || true
  herdr_info w1:p1 "$shell" "$owner"
  binding "$owner" "$identity" lab:w1:p1 lab herdr

  # A session lock left naming a dead pid by a host restart: the start must
  # name the re-anchor remedy instead of a bare ownership refusal.
  sleep 0.1 & dead_pid=$!
  wait "$dead_pid" 2>/dev/null || true
  printf '%s\n' "$dead_pid" > "$dir/state/.lock"
  status=0
  # shellcheck disable=SC2016 # $FM_HOME expands in the child shell.
  out=$(env -u TMUX -u TMUX_PANE FM_HOME="$dir" STATE="$dir/state" CONFIG="$dir/config" \
    FM_TASK_INBOX="$dir/parent/state/sm-test-1.inbox" PATH="$dir/fakebin:$PATH" FM_T_REAL_PS="$real_ps" \
    FM_T_HERDR_INFO="$dir/process-info.json" FM_T_HERDR_LOG="$dir/herdr.log" FM_T_HERDR_COMPOSER="$dir/composer" \
    "${herdr_env[@]}" "$CODEX_BIN" -c '. "$FM_HOME/bin/fm-push-transition-lib.sh" && fm_secondmate_watch_start' 2>&1) || status=$?
  expect_code 1 "$status" "a start behind a dead session lock succeeded"
  assert_contains "$out" 'session lock names dead pid' "a dead session lock did not name its remedy"
  printf '%s\n' "$owner" > "$dir/state/.lock"

  out=$(sm_call "${herdr_env[@]}" fm_secondmate_watch_notify 2>&1) || fail "Herdr notification failed: $out"
  [ -n "$(ls "$dir/parent/state/sm-test-1.inbox/"*.msg 2>/dev/null)" ] || fail "Herdr notification wrote no parent inbox record"
  grep -F 'pane send-text w1:p1 ' "$dir/herdr.log" | grep -Fq -- '--session lab' \
    || fail "Herdr notification did not ring the recorded target:"$'\n'"$(cat "$dir/herdr.log")"

  binding "$owner" "$identity" %27 /tmp/fm-fake-tmux-socket
  expect_binding 0 "a legacy four-line tmux binding stopped validating" "${tmux_env[@]}"
  expect_binding 1 "a tmux binding validated inside a Herdr pane" "${herdr_env[@]}"
  kill "$shell" "$owner" "$stranger" 2>/dev/null || true
  wait "$shell" "$stranger" 2>/dev/null || true
  pass "secondmate Herdr binding is proven from the lock owner and rings its recorded target; the default session needs no HERDR_SESSION, a leftover watcher is taken over for this home only, and legacy tmux bindings still validate"
}

# A parked Stop is logged only once the healthy failure-episode reset succeeds;
# a refused reset yields the repair decision alone.
test_parked_refused_reset_logs_only_repair() {
  local variant dir pid identity out status
  for variant in reset refused; do
    dir=$(make_primary_dir "$TMP_ROOT/parked-reset-$variant")
    : > "$dir/state/task.meta"
    printf 'paused [at=1]: waiting for external completion\n' > "$dir/state/task.status"
    [ "$variant" != refused ] || mkdir -p "$dir/state/.claude-autoarm-failure-notified"
    sleep 60 &
    pid=$!
    identity=$(watcher_identity "$dir" "$pid") || { kill "$pid" 2>/dev/null || true; fail "could not identify live watcher holder"; }
    record_watcher_lock "$dir" "$pid" "$identity"
    touch "$dir/state/.last-watcher-beat"
    out=$(run_hook_claude "$dir" false); status=$?
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    [ "$(grep -c '^STOPHOOK v1 ' "$dir/state/stop-hook.log" 2>/dev/null)" = 1 ] \
      || fail "$variant parked stop must emit exactly one decision: $(cat "$dir/state/stop-hook.log" 2>/dev/null)"
    if [ "$variant" = reset ]; then
      expect_code 0 "$status" "healthy parked stop must end the turn: $out"
      grep -q 'status=parked ' "$dir/state/stop-hook.log" || fail "healthy parked stop was not logged as parked"
    else
      expect_code 2 "$status" "a refused reset must repair: $out"
      ! grep -q 'status=parked ' "$dir/state/stop-hook.log" || fail "a refused reset still logged a parked stop"
    fi
  done
  pass "parked stop is logged only after the failure-episode reset succeeds"
}

if [ "${FM_TEST_ONLY:-}" = codex-continuation ]; then
  trap fm_test_cleanup EXIT
  test_codex_queued_wake_allows_active_stop
  test_codex_legacy_records_do_not_hold_active_stop
  test_codex_queued_wake_remains_after_active_stop
  test_secondmate_active_stop_retains_queued_wake
  test_codex_missing_watcher_allows_stop_without_a_checkpoint_loop
  test_codex_reblocks_open_checkpoint_after_its_own_block
  test_codex_holds_own_checkpoint_then_active_continuation_can_end
  exit 0
fi
if [ "${FM_TEST_ONLY:-}" = stop-policy-review ]; then
  trap fm_test_cleanup EXIT
  test_parked_home_requires_monitoring
  test_parked_refused_reset_logs_only_repair
  exit 0
fi
if [ "${FM_TEST_ONLY:-}" = stop-policy ]; then
  trap fm_test_cleanup EXIT
  test_parked_home_requires_monitoring
  test_parked_refused_reset_logs_only_repair
  test_hook_claude_mode_reblocks_stop_hook_active_when_unhealthy
  test_hook_claude_mode_allows_when_autoarm_owner_alive
  test_hook_claude_mode_allows_on_fresh_rewake_epoch
  test_hook_claude_mode_integrated_monotonic_fail_open
  test_hook_claude_mode_autoarm_commits_attended_alarm_on_exhausted_continuation
  test_hook_claude_mode_autoarm_commits_attended_alarm_on_lost_handback
  test_hook_claude_mode_autoarm_commits_attended_alarm_on_interruption
  test_hook_claude_mode_observe_retries_brief_budget_lock_contention
  test_codex_reblocks_open_checkpoint_after_its_own_block
  test_codex_holds_own_checkpoint_then_active_continuation_can_end
  test_hook_passive_parked_home_without_watcher_blocks
  exit 0
fi
if [ "${FM_TEST_ONLY:-}" = secondmate-endturn ]; then
  test_secondmate_event_instructions_finish_turn
  test_secondmate_event_status_requires_notification_owner
  test_secondmate_event_watcher_survives_and_notifies
  test_secondmate_event_scope_and_clock
  test_secondmate_other_owner_keeps_protocol
  test_secondmate_event_herdr_binding
  exit 0
fi

test_secondmate_event_instructions_finish_turn
test_secondmate_active_stop_retains_queued_wake
test_secondmate_event_status_requires_notification_owner
test_secondmate_event_watcher_survives_and_notifies
test_secondmate_event_scope_and_clock
test_secondmate_other_owner_keeps_protocol
test_secondmate_event_herdr_binding
test_predicate_healthy_no_inflight
test_predicate_unhealthy_no_beacon
test_predicate_unhealthy_stale_beacon
test_predicate_healthy_fresh_beacon
test_predicate_queue_pending_flag
test_predicate_x_mode_needs_supervision
test_predicate_source_needs_supervision
test_predicate_registered_check_needs_supervision
test_predicate_registered_check_survives_rebinding_drift
test_predicate_unregistered_check_needs_nothing
test_predicate_task_pr_poll_is_not_a_custom_check
test_predicate_relay_shim_is_not_a_custom_check
test_hook_silent_when_no_work_in_flight
test_hook_blocks_when_fresh_beacon_has_no_live_lock
test_hook_blocks_source_only_home
test_hook_blocks_when_dead_lock_has_fresh_beacon
test_hook_silent_with_live_lock_and_fresh_beacon
test_hook_non_claude_health_ignores_claude_budget_contention
test_hook_blocks_with_live_lock_and_stale_beacon
test_hook_blocks_when_unhealthy_in_primary
test_hook_blocks_from_fm_home_state
test_hook_x_mode_reason_sources_cadence
test_hook_x_mode_only_blocks_in_default_mode
test_hook_registered_check_only_blocks_with_check_banner
test_hook_ignores_repo_state_when_fm_home_set
test_hook_uses_state_override
test_hook_loop_guard_allows_retry
test_hook_blocks_in_secondmate_own_home
test_hook_silent_in_idle_secondmate_home
test_hook_secondmate_loop_guard_allows_retry
test_hook_secondmate_reinvoke_recovery_loop
test_hook_silent_in_secondmate_child_worktree
test_hook_blocks_in_treehouse_leased_secondmate_home
test_hook_exempts_linked_worktree_with_stray_marker
test_hook_exempts_linked_worktree_with_non_ascii_marker
test_hook_silent_in_crewmate_worktree
test_hook_silent_without_jq
test_hook_silent_without_stdin
test_hook_runs_fast
test_grok_adapter_forces_one_resume_when_unhealthy
test_grok_adapter_loop_guard_skips_resume
test_grok_adapter_native_false_blocks_without_resume
test_grok_adapter_native_true_allows_without_resume
test_grok_adapter_snake_case_native_and_camel_precedence
test_grok_adapter_invalid_inputs_start_neither_path
test_grok_adapter_missing_jq_and_no_supervision_allow
test_tracked_claude_entries_inert_under_grok
test_codex_hook_uses_process_pwd_when_payload_cwd_is_outside_root
test_codex_hook_ignores_nested_git_root_guard
test_codex_hook_emits_one_json_document_and_preserves_failures
test_codex_hook_preserves_streams_without_login_logout_output
test_opencode_plugin_anchors_guard_to_worktree
test_pi_extension_injects_once_per_logical_agent_run
test_pi_extension_retries_after_followup_delivery_failure
test_pi_extension_keeps_marker_of_live_ancestor_session
test_pi_extension_reads_a_windows_tagged_session_lock
test_parked_home_requires_monitoring
test_parked_refused_reset_logs_only_repair
test_hook_claude_mode_reblocks_stop_hook_active_when_unhealthy
test_hook_claude_mode_reblocks_x_mode_without_tasks
test_hook_claude_mode_allows_when_autoarm_owner_alive
test_hook_claude_mode_repeated_failed_to_arming_interleavings_reach_fail_open
test_hook_claude_mode_terminal_boundary_excludes_starting_owner
test_hook_claude_mode_allows_on_fresh_rewake_epoch
test_hook_claude_mode_blocks_on_abandoned_autoarm_claim
test_hook_claude_mode_blocks_on_pid_reused_arming_claim
test_hook_claude_mode_blocks_on_stuck_arming_claim
test_hook_claude_mode_allows_on_open_generation_claim
test_hook_claude_mode_blocks_on_stuck_generation_claim
test_hook_claude_mode_terminal_fail_open_clears_abandoned_claim
test_hook_claude_mode_preserves_fresh_failed_progression
test_hook_claude_mode_integrated_monotonic_fail_open
test_hook_claude_mode_frozen_epoch_reaches_bounded_fail_open
test_hook_claude_mode_frozen_epoch_without_verified_failure_spends_budget_and_keeps_blocking
test_hook_claude_mode_recovery_contention_is_not_ordinary_allow
test_hook_claude_mode_concurrent_recovery_resets_are_idempotent
test_hook_claude_mode_autoarm_commits_attended_alarm_on_exhausted_continuation
test_hook_claude_mode_autoarm_commits_attended_alarm_on_lost_handback
test_hook_claude_mode_autoarm_commits_attended_alarm_on_interruption
test_hook_claude_mode_observe_retries_brief_budget_lock_contention
test_hook_claude_mode_stale_rewake_epoch_blocks
test_hook_claude_mode_budget_without_verified_failure_keeps_blocking
test_hook_claude_mode_verified_failure_alarm_is_loud_and_once
test_hook_claude_mode_fail_open_requires_notice_and_failure_epoch
test_hook_claude_mode_away_mode_never_uses_stop_autoarm_fail_open
test_hook_claude_mode_allow_resets_budget
test_hook_claude_mode_waits_for_late_claim
test_hook_claude_mode_secondmate_reblocks_like_primary
test_hook_away_daemon_allows_between_watcher_cycles
test_hook_away_daemon_allows_over_dead_watcher_lock
test_hook_away_mode_blocks_without_any_supervisor
test_hook_away_mode_blocks_on_dead_daemon
test_hook_away_mode_blocks_on_pid_reused_daemon
test_hook_away_mode_blocks_on_stale_beacon
test_hook_daemon_lock_is_ignored_without_away_mode
test_hook_away_daemon_allows_beacon_within_poll_derived_grace
test_hook_away_daemon_blocks_dead_daemon_despite_poll_derived_grace
test_hook_away_daemon_blocks_beacon_older_than_poll_derived_grace
test_hook_no_afk_ignores_poll_derived_grace
test_codex_blocks_turn_end_while_own_checkpoint_runs
test_codex_reblocks_open_checkpoint_after_its_own_block
test_codex_holds_own_checkpoint_then_active_continuation_can_end
test_hook_passive_parked_home_without_watcher_blocks
test_codex_holds_own_checkpoint_then_active_continuation_can_end 1 2
test_codex_allows_watcher_owned_by_another_session
test_codex_missing_watcher_allows_stop_without_a_checkpoint_loop
test_codex_detach_hold_allows_stop_when_the_watcher_is_healthy
test_codex_host_selected_allows_stop_without_a_second_watcher
test_codex_host_away_skips_the_detach_with_a_notice
test_codex_legacy_records_do_not_hold_active_stop
test_codex_queued_wake_allows_active_stop
test_codex_foreign_lock_owner_gets_read_only_exit
test_codex_no_work_stays_silent
test_codex_queued_wake_remains_after_active_stop
test_non_codex_default_mode_keeps_one_shot_allow
