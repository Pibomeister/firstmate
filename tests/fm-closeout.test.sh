#!/usr/bin/env bash
# Behavioral coverage for bin/fm-closeout.sh against the real teardown: a landed
# task ends with nothing left and a receipt that lists each check, a refused
# cleanup changes nothing, anything that survives or cannot be read is reported
# until a rerun finds it gone, and a closeout stopped after cleanup can finish.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

command -v node >/dev/null 2>&1 || { echo "skip: node is required"; exit 0; }

TMP_ROOT=$(fm_test_tmproot fm-closeout)
CLOSEOUT="$ROOT/bin/fm-closeout.sh"
SPAWNED="$TMP_ROOT/spawned"
: > "$SPAWNED"
OUT=
RC=0
PID=

fm_git_identity fmtest fmtest@example.invalid

# shellcheck disable=SC2329 # Invoked by the EXIT trap.
stop_spawned() {
  local p
  while IFS= read -r p; do kill -KILL "$p" 2>/dev/null; wait "$p" 2>/dev/null; done < "$SPAWNED"
}
trap 'stop_spawned; fm_test_cleanup' EXIT

# new_case <name> [worktree-subpath]: a project with an origin, a task worktree
# whose branch is pushed, and fakes for the tools teardown and closeout call.
# The fakes read $C/windows (window names tmux still lists; a missing file makes
# tmux fail) and $C/runs (validation ledger, cut to the --limit asked for).
new_case() {
  local fake
  C="$TMP_ROOT/$1"
  W="$C/${2:-wt}"
  fake="$C/fakebin"
  mkdir -p "$C/state" "$C/config" "$C/data/task-x1" "$C/home/state" "$fake"
  C=$(cd "$C" && pwd -P)
  fake="$C/fakebin"
  : > "$C/windows"
  : > "$C/runs"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$fake/treehouse"
  cat > "$fake/tmux" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = list-windows ]; then
  [ -f "$C/windows" ] || { echo "server exited unexpectedly" >&2; exit 1; }
  cat "$C/windows"
fi
exit 0
SH
  cat > "$fake/no-mistakes" <<SH
#!/usr/bin/env bash
[ "\${1:-}" = runs ] || exit 0
[ "\${2:-}" = --limit ] || exit 2
head -n "\${3:-0}" "$C/runs"
SH
  cat > "$fake/gh-axi" <<'SH'
#!/usr/bin/env bash
case "${1:-} ${2:-}" in
  "pr list") printf '%s\n' "count: 0 (showing first 0)" "pull_requests[]: []" ;;
  "pr view") exit 1 ;;
esac
exit 0
SH
  printf '#!/usr/bin/env bash\nexit 1\n' > "$fake/gh"
  chmod +x "$fake"/*
  git init -q --bare "$C/origin.git"
  git -C "$C/origin.git" symbolic-ref HEAD refs/heads/main
  git clone -q "$C/origin.git" "$C/seed" 2>/dev/null
  printf 'ignored/\n*.log\n' > "$C/seed/.gitignore"
  git -C "$C/seed" add .gitignore
  git -C "$C/seed" commit -q -m baseline
  git -C "$C/seed" push -q origin HEAD:main
  git clone -q "$C/origin.git" "$C/project"
  mkdir -p "$(dirname "$W")"
  git -C "$C/project" worktree add -q -b fm/task-x1 "$W" main
  mkdir "$W/ignored"
  printf 'local only\n' > "$W/ignored/note"
  git -C "$W" push -q origin fm/task-x1
  touch "$C/state/.last-watcher-beat"
  fm_write_meta "$C/state/task-x1.meta" \
    "window=firstmate:fm-task-x1" \
    "endpoint_task_id=task-x1" \
    "worktree=$W" \
    "project=$C/project" \
    "kind=ship" \
    "mode=no-mistakes" \
    "pr=https://github.com/example/repo/pull/7" \
    "spawn_gen=closeout-test"
}

# MIN_AGE=<seconds> closeout ...: lowers the reaper's age floor through the
# test seam.
closeout() {
  RC=0
  OUT=$(FM_TEST_SEAM=1 FM_TASK_REAP_MIN_AGE="${MIN_AGE:-}" \
    FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$C/home" FM_STATE_OVERRIDE="$C/state" \
    FM_DATA_OVERRIDE="$C/data" FM_CONFIG_OVERRIDE="$C/config" \
    PATH="$C/fakebin:$PATH" "$CLOSEOUT" "$@" 2>&1) || RC=$?
}

# A process carrying the task's stamp, started outside the worktree so only the
# stamp can identify it.
start_stamped() {
  local i=0
  (cd "$TMP_ROOT" && FM_TASK_ID=task-x1 FM_TASK_INBOX="$C/state/task-x1.inbox" \
    exec node -e 'setTimeout(function () {}, 120000)' >/dev/null 2>&1) &
  PID=$!
  printf '%s\n' "$PID" >> "$SPAWNED"
  while [ "$i" -lt 100 ]; do
    case "$(ps -o command= -p "$PID" 2>/dev/null)" in *node*) return 0 ;; esac
    i=$((i + 1))
    sleep 0.1
  done
  fail "stamped process did not start"
}

alive() { kill -0 "$1" 2>/dev/null && [ "$(ps -o state= -p "$1" 2>/dev/null | cut -c1)" != Z ]; }

receipt() { cat "$C/data/task-x1/closeout.receipt"; }

has_line() { # <line> <message>
  receipt | grep -qxF -- "$1" || fail "$2"$'\n'"$(receipt)"$'\n'"$OUT"
}

test_landed_task_leaves_nothing_and_writes_a_receipt() {
  new_case landed
  start_stamped
  MIN_AGE=0 closeout task-x1
  expect_code 0 "$RC" "closeout of a landed task: $OUT"
  assert_absent "$C/state/task-x1.meta" "the owner record survived"
  alive "$PID" && fail "the task's stamped process survived"
  [ "$(receipt | head -n 1)" = 'closeout v1 task=task-x1' ] || fail "receipt header"
  has_line 'outcome=landed' "the outcome is not recorded"
  has_line 'branch=fm/task-x1' "the branch is not recorded"
  has_line 'pr=https://github.com/example/repo/pull/7' "the PR is not recorded"
  has_line 'check terminal=gone' "terminal check"
  has_line 'check processes=gone' "process check"
  has_line 'check temp=gone' "temp folder check"
  has_line 'check owner_record=gone' "owner record check"
  has_line 'check validation_run=gone' "validation run check"
  has_line 'result=complete' "the result is not complete"
  assert_contains "$(receipt)" "ignored/" "the unsaved ignored files are not listed"
  assert_contains "$(receipt)" "reaped pid=$PID " "the stopped process is not listed"
  pass "a landed task leaves nothing behind and its receipt lists each check"
}

test_a_refused_cleanup_changes_nothing() {
  new_case refused
  printf 'unlanded\n' > "$W/work"
  git -C "$W" add work
  git -C "$W" commit -q -m unpushed
  start_stamped
  MIN_AGE=0 closeout task-x1
  [ "$RC" -ne 0 ] || fail "closeout accepted unlanded work"
  assert_contains "$OUT" REFUSED "the refusal is not shown"
  assert_present "$C/state/task-x1.meta" "a refusal removed the owner record"
  assert_present "$W/ignored/note" "a refusal touched the worktree"
  assert_absent "$C/data/task-x1/closeout.receipt" "a refusal wrote a receipt"
  assert_absent "$C/data/task-x1/closeout.pending" "a refusal left its pending record"
  alive "$PID" || fail "a refusal stopped a process"
  pass "a refused cleanup changes nothing and exits non-zero"
}

test_survivors_are_reported_until_a_rerun_finds_them_gone() {
  new_case survivors
  printf 'fm-task-x1\n' > "$C/windows"
  printf '  pending      fm/task-x1 0123abcd  2026-01-02 03:04\n' > "$C/runs"
  start_stamped
  closeout task-x1
  expect_code 3 "$RC" "closeout with survivors: $OUT"
  has_line 'check terminal=left' "the surviving terminal is not reported"
  has_line 'check processes=left' "the young process is not reported"
  has_line 'check validation_run=left' "the pending validation is not reported"
  has_line 'result=incomplete' "the result is not incomplete"
  alive "$PID" || fail "a process under the age floor was stopped"

  : > "$C/windows"
  printf '  completed    fm/task-x1 0123abcd  2026-01-02 03:04\n' > "$C/runs"
  MIN_AGE=0 closeout task-x1
  expect_code 0 "$RC" "rerun of an incomplete closeout: $OUT"
  has_line 'result=complete' "the rerun did not complete the receipt"
  has_line 'branch=fm/task-x1' "the rerun lost the recorded branch"
  alive "$PID" && fail "the rerun left the process"
  pass "survivors are reported and a rerun completes the receipt"
}

test_an_unreadable_validation_ledger_is_unknown() {
  new_case unknown
  # shellcheck disable=SC2016 # Written into the fake script verbatim.
  printf '#!/usr/bin/env bash\n[ "${1:-}" != runs ] || exit 1\nexit 0\n' > "$C/fakebin/no-mistakes"
  closeout task-x1
  expect_code 3 "$RC" "closeout with an unreadable ledger: $OUT"
  has_line 'check validation_run=unknown' "a failed read was not reported as unknown"
  has_line 'result=incomplete' "an unknown check counted as complete"
  pass "a check that cannot be read is unknown, never clean"
}

test_every_ignored_entry_is_listed() {
  new_case ignored
  local i=1
  while [ "$i" -le 60 ]; do : > "$W/build-$i.log"; i=$((i + 1)); done
  : > "$W/with space.log"
  MIN_AGE=0 closeout task-x1
  expect_code 0 "$RC" "closeout with many ignored files: $OUT"
  [ "$(receipt | grep -c '^ignored [0-9][0-9]* ')" -eq 62 ] \
    || fail "not every ignored entry is listed with its size"$'\n'"$(receipt)"
  has_line 'ignored 0 with space.log' "a name with a space is not listed whole"
  has_line 'ignored 0 build-60.log' "the 60th ignored file is not listed"
  pass "every ignored entry is listed with its size"
}

test_unreadable_or_unanswered_checks_are_unknown() {
  new_case unanswered
  rm -f "$C/windows"
  git -C "$W" checkout -q --detach
  MIN_AGE=0 closeout task-x1
  expect_code 3 "$RC" "closeout with checks it cannot answer: $OUT"
  has_line 'check terminal=unknown' "a terminal that cannot be listed counted as gone"
  has_line 'check validation_run=unknown' "a run check with no branch counted as gone"
  has_line 'result=incomplete' "an unknown check counted as complete"
  pass "a terminal that cannot be read and a run with no branch are unknown"
}

test_old_runs_past_the_first_fifty_are_still_seen() {
  new_case many-runs
  local i=1
  : > "$C/runs"
  while [ "$i" -le 120 ]; do
    printf '  completed    fm/other-%s 0123abcd  2026-01-02 03:04\n' "$i" >> "$C/runs"
    i=$((i + 1))
  done
  printf '  running      fm/task-x1 0123abcd  2026-01-02 03:04\n' >> "$C/runs"
  MIN_AGE=0 closeout task-x1
  expect_code 3 "$RC" "closeout with a running validation deep in the ledger: $OUT"
  has_line 'check validation_run=left' "a running validation past the first 50 runs was missed"
  pass "the validation check reads as many runs as the fleet's run reader"
}

test_a_slot_another_task_claims_is_not_read() {
  new_case pool pool/slot-1/repo
  printf '{}\n' > "$C/pool/treehouse-state.json"
  printf 'task=task-other\nhome=%s\n' "$C/home" > "$C/pool/slot-1/.fm-slot-owner"
  MIN_AGE=0 closeout task-x1
  has_line 'branch=unknown' "the branch of another task's slot was read"
  has_line 'head=unknown' "the head of another task's slot was read"
  receipt | grep -q '^ignored unknown (the copy is a pool slot another task claims)$' \
    || fail "the ignored files of another task's slot were listed"$'\n'"$(receipt)"
  receipt | grep -q '^ignored [0-9]' && fail "an ignored entry of another task's slot was listed"
  pass "a pool slot another task claims is recorded as unknown, not read"
}

test_a_closeout_stopped_after_cleanup_can_finish() {
  new_case interrupted
  local real
  real=$(command -v mktemp)
  # The first receipt write stops the closeout, as a crash after cleanup would.
  cat > "$C/fakebin/mktemp" <<SH
#!/usr/bin/env bash
case "\$*" in
  */.closeout.*)
    if [ ! -e "$C/stopped" ]; then
      : > "$C/stopped"
      kill -KILL "\$PPID"
      exit 1
    fi
    ;;
esac
exec "$real" "\$@"
SH
  chmod +x "$C/fakebin/mktemp"
  MIN_AGE=0 closeout task-x1
  assert_present "$C/stopped" "the closeout was not stopped"
  assert_absent "$C/state/task-x1.meta" "the cleanup did not run before the stop"
  assert_absent "$C/data/task-x1/closeout.receipt" "the stop came after the receipt"
  MIN_AGE=0 closeout task-x1
  expect_code 0 "$RC" "a rerun after the stop: $OUT"
  has_line 'branch=fm/task-x1' "the rerun lost what the task was"
  has_line 'result=complete' "the rerun did not complete the receipt"
  assert_contains "$(receipt)" "ignored/" "the rerun lost the ignored entries"
  assert_absent "$C/data/task-x1/closeout.pending" "the pending record survived the receipt"
  pass "a closeout stopped after cleanup finishes on a rerun"
}

test_targets_it_cannot_close_are_refused() {
  new_case refusals
  closeout task-none
  expect_code 1 "$RC" "unknown task"
  sed 's/^kind=ship$/kind=secondmate/' "$C/state/task-x1.meta" > "$C/meta"
  mv "$C/meta" "$C/state/task-x1.meta"
  closeout task-x1
  expect_code 1 "$RC" "secondmate"
  assert_present "$C/state/task-x1.meta" "a secondmate record was removed"
  closeout task-x1 --force
  expect_code 2 "$RC" "--force must not be accepted"
  closeout task-x1 --min-age 0
  expect_code 2 "$RC" "--min-age must not be accepted"
  closeout
  expect_code 2 "$RC" "missing task id"
  pass "unknown tasks, secondmates and --force are refused"
}

due() {
  RC=0
  OUT=$(FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$C/home" FM_STATE_OVERRIDE="$C/state" \
    FM_DATA_OVERRIDE="$C/data" FM_CONFIG_OVERRIDE="$C/config" FM_CLOSEOUT_GRACE_SECS="${GRACE:-0}" \
    PATH="$C/fakebin:$PATH" "$CLOSEOUT" due 2>&1) || RC=$?
}

queue() {
  FM_HOME="$C/home" FM_STATE_OVERRIDE="$C/state" "$CLOSEOUT" queue task-x1 \
    || fail "queueing a merged task failed"
}

MARK=state/task-x1.closeout-due

test_a_queued_merge_is_closed_without_a_supervisor() {
  new_case queued
  queue
  GRACE=3600 due
  assert_present "$C/state/task-x1.meta" "a task inside the grace period was closed"
  due
  expect_code 0 "$RC" "due: $OUT"
  assert_absent "$C/state/task-x1.meta" "the merged task was not closed: $OUT"
  assert_absent "$C/$MARK" "the finished entry stayed queued"
  has_line 'result=complete' "no complete receipt"
  pass "a queued merge is closed by the due run alone"
}

test_an_open_decision_keeps_the_task() {
  new_case decision
  printf 'needs-decision [key=ship-it]: which way?\n' > "$C/state/task-x1.status"
  queue
  due
  assert_present "$C/state/task-x1.meta" "a task with an open decision was closed"
  assert_grep 'open decision' "$C/$MARK" "the reason was not recorded"
  printf 'resolved [key=ship-it]: answered\n' >> "$C/state/task-x1.status"
  due
  assert_present "$C/state/task-x1.meta" "a kept task was retried before the retry interval"
  FM_CLOSEOUT_RETRY_SECS=0 due
  assert_absent "$C/state/task-x1.meta" "the answered task was not closed on retry: $OUT"
  pass "an open decision keeps the task until it is resolved"
}

test_without_the_merge_proof_the_task_is_kept() {
  new_case noproof
  printf 'unlanded\n' > "$C/wt/work"
  git -C "$C/wt" add work
  git -C "$C/wt" commit -q -m unpushed
  queue
  due
  assert_present "$C/state/task-x1.meta" "unlanded work was closed"
  assert_present "$C/wt/work" "unlanded work was removed"
  assert_grep 'kept=' "$C/$MARK" "the reason was not recorded"
  assert_contains "$OUT" 'closeout kept task-x1' "the kept task was not reported"
  pass "work that has not landed is kept and reported"
}

test_a_relaunched_task_drops_the_old_entry() {
  new_case relaunched
  queue
  sed 's/^spawn_gen=.*/spawn_gen=a-later-launch/' "$C/state/task-x1.meta" > "$C/meta"
  mv "$C/meta" "$C/state/task-x1.meta"
  due
  assert_present "$C/state/task-x1.meta" "a later launch was closed for an earlier merge"
  assert_absent "$C/$MARK" "the stale entry stayed queued"
  pass "an entry never applies to a later launch of the same id"
}

test_a_relaunch_that_merges_again_is_closed() {
  new_case remerged
  queue
  sed 's/^spawn_gen=.*/spawn_gen=a-later-launch/' "$C/state/task-x1.meta" > "$C/meta"
  mv "$C/meta" "$C/state/task-x1.meta"
  queue
  due
  assert_absent "$C/state/task-x1.meta" "the later launch's merge was not closed: $OUT"
  pass "a later launch that merges replaces the earlier launch's entry"
}

# stop_after_cleanup: the first receipt write kills the closeout, as a crash
# after cleanup would.
stop_after_cleanup() {
  local real
  real=$(command -v mktemp)
  cat > "$C/fakebin/mktemp" <<SH
#!/usr/bin/env bash
case "\$*" in
  */.closeout.*)
    if [ ! -e "$C/stopped" ]; then
      : > "$C/stopped"
      kill -KILL "\$PPID"
      exit 1
    fi
    ;;
esac
exec "$real" "\$@"
SH
  chmod +x "$C/fakebin/mktemp"
}

test_a_queued_closeout_stopped_after_cleanup_is_resumed() {
  new_case queued-interrupted
  stop_after_cleanup
  queue
  due
  assert_present "$C/stopped" "the closeout was not stopped"
  assert_absent "$C/state/task-x1.meta" "the cleanup did not run before the stop"
  assert_present "$C/data/task-x1/closeout.pending" "the stop left no pending record"
  FM_CLOSEOUT_RETRY_SECS=0 due
  assert_present "$C/data/task-x1/closeout.receipt" "the queued closeout was dropped, not resumed: $OUT"
  has_line 'result=complete' "the resumed closeout did not complete the receipt"
  assert_absent "$C/data/task-x1/closeout.pending" "the pending record survived the resume"
  assert_absent "$C/$MARK" "the finished entry stayed queued"
  pass "a queued closeout stopped after cleanup is resumed, not dropped"
}

# relaunch_during_closeout: while closeout lists the copy's ignored files, the
# task is relaunched (a new spawn_gen) and that launch's merge is queued.
relaunch_during_closeout() {
  local real
  real=$(command -v du)
  cat > "$C/fakebin/du" <<SH
#!/usr/bin/env bash
if [ ! -e "$C/relaunched" ]; then
  : > "$C/relaunched"
  sed 's/^spawn_gen=.*/spawn_gen=a-later-launch/' "$C/state/task-x1.meta" > "$C/meta.new"
  mv "$C/meta.new" "$C/state/task-x1.meta"
  FM_HOME="$C/home" FM_STATE_OVERRIDE="$C/state" "$CLOSEOUT" queue task-x1 >/dev/null 2>&1
fi
exec "$real" "\$@"
SH
  chmod +x "$C/fakebin/du"
}

test_a_relaunch_during_closeout_is_not_removed() {
  new_case relaunch-race
  relaunch_during_closeout
  queue
  due
  assert_present "$C/relaunched" "the relaunch did not happen during the closeout"
  assert_present "$C/state/task-x1.meta" "the later launch's owner record was removed: $OUT"
  assert_present "$W/ignored/note" "the later launch's copy was removed: $OUT"
  assert_grep 'spawn_gen=a-later-launch' "$C/$MARK" "the later launch's entry was lost"
  assert_no_grep 'attempted_at=' "$C/$MARK" "the earlier attempt rewrote the later launch's entry"
  pass "a launch that starts during a closeout is kept with its own entry"
}

test_a_home_can_turn_automatic_closeout_off() {
  new_case switched-off
  printf 'off\n' > "$C/config/auto-closeout"
  queue
  due
  assert_present "$C/state/task-x1.meta" "a home that turned it off was cleaned"
  pass "config/auto-closeout=off leaves queued tasks alone"
}

fm_test_run \
  test_a_queued_merge_is_closed_without_a_supervisor \
  test_an_open_decision_keeps_the_task \
  test_without_the_merge_proof_the_task_is_kept \
  test_a_relaunched_task_drops_the_old_entry \
  test_a_relaunch_that_merges_again_is_closed \
  test_a_home_can_turn_automatic_closeout_off \
  test_a_queued_closeout_stopped_after_cleanup_is_resumed \
  test_a_relaunch_during_closeout_is_not_removed \
  test_landed_task_leaves_nothing_and_writes_a_receipt \
  test_a_refused_cleanup_changes_nothing \
  test_survivors_are_reported_until_a_rerun_finds_them_gone \
  test_an_unreadable_validation_ledger_is_unknown \
  test_every_ignored_entry_is_listed \
  test_unreadable_or_unanswered_checks_are_unknown \
  test_old_runs_past_the_first_fifty_are_still_seen \
  test_a_slot_another_task_claims_is_not_read \
  test_a_closeout_stopped_after_cleanup_can_finish \
  test_targets_it_cannot_close_are_refused
