#!/usr/bin/env bash
# Behavioral coverage for bin/fm-closeout.sh against the real teardown: a landed
# task ends with nothing left and a receipt that lists each check, a refused
# cleanup changes nothing, and anything that survives is reported until a rerun
# finds it gone.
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

# new_case <name>: a project with an origin, a task worktree whose branch is
# pushed, and fakes for the tools teardown and closeout call. The fakes read
# $C/windows (window names tmux still lists) and $C/runs (validation ledger).
new_case() {
  local fake
  C="$TMP_ROOT/$1"
  fake="$C/fakebin"
  mkdir -p "$C/state" "$C/config" "$C/data/task-x1" "$C/home" "$fake"
  C=$(cd "$C" && pwd -P)
  fake="$C/fakebin"
  : > "$C/windows"
  : > "$C/runs"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$fake/treehouse"
  cat > "$fake/tmux" <<SH
#!/usr/bin/env bash
[ "\${1:-}" != list-windows ] || cat "$C/windows"
exit 0
SH
  cat > "$fake/no-mistakes" <<SH
#!/usr/bin/env bash
[ "\${1:-}" != runs ] || cat "$C/runs"
exit 0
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
  printf 'ignored/\n' > "$C/seed/.gitignore"
  git -C "$C/seed" add .gitignore
  git -C "$C/seed" commit -q -m baseline
  git -C "$C/seed" push -q origin HEAD:main
  git clone -q "$C/origin.git" "$C/project"
  git -C "$C/project" worktree add -q -b fm/task-x1 "$C/wt" main
  mkdir "$C/wt/ignored"
  printf 'local only\n' > "$C/wt/ignored/note"
  git -C "$C/wt" push -q origin fm/task-x1
  touch "$C/state/.last-watcher-beat"
  fm_write_meta "$C/state/task-x1.meta" \
    "window=firstmate:fm-task-x1" \
    "endpoint_task_id=task-x1" \
    "worktree=$C/wt" \
    "project=$C/project" \
    "kind=ship" \
    "mode=no-mistakes" \
    "pr=https://github.com/example/repo/pull/7" \
    "spawn_gen=closeout-test"
}

closeout() {
  RC=0
  OUT=$(FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$C/home" FM_STATE_OVERRIDE="$C/state" \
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
  closeout task-x1 --min-age 0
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
  printf 'unlanded\n' > "$C/wt/work"
  git -C "$C/wt" add work
  git -C "$C/wt" commit -q -m unpushed
  start_stamped
  closeout task-x1 --min-age 0
  [ "$RC" -ne 0 ] || fail "closeout accepted unlanded work"
  assert_contains "$OUT" REFUSED "the refusal is not shown"
  assert_present "$C/state/task-x1.meta" "a refusal removed the owner record"
  assert_present "$C/wt/ignored/note" "a refusal touched the worktree"
  assert_absent "$C/data/task-x1/closeout.receipt" "a refusal wrote a receipt"
  alive "$PID" || fail "a refusal stopped a process"
  pass "a refused cleanup changes nothing and exits non-zero"
}

test_survivors_are_reported_until_a_rerun_finds_them_gone() {
  new_case survivors
  printf 'fm-task-x1\n' > "$C/windows"
  printf '  running      fm/task-x1 0123abcd  2026-01-02 03:04\n' > "$C/runs"
  start_stamped
  closeout task-x1
  expect_code 3 "$RC" "closeout with survivors: $OUT"
  has_line 'check terminal=left' "the surviving terminal is not reported"
  has_line 'check processes=left' "the young process is not reported"
  has_line 'check validation_run=left' "the running validation is not reported"
  has_line 'result=incomplete' "the result is not incomplete"
  alive "$PID" || fail "a process under the age floor was stopped"

  : > "$C/windows"
  printf '  completed    fm/task-x1 0123abcd  2026-01-02 03:04\n' > "$C/runs"
  closeout task-x1 --min-age 0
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
  closeout
  expect_code 2 "$RC" "missing task id"
  pass "unknown tasks, secondmates and --force are refused"
}

fm_test_run \
  test_landed_task_leaves_nothing_and_writes_a_receipt \
  test_a_refused_cleanup_changes_nothing \
  test_survivors_are_reported_until_a_rerun_finds_them_gone \
  test_an_unreadable_validation_ledger_is_unknown \
  test_targets_it_cannot_close_are_refused
