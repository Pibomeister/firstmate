#!/usr/bin/env bash
# Behavioral tests for `bin/fm-teardown.sh <task-id> --retire`:
# non-forced, non-destructive archiving of a ship task record once its
# recorded PR/MR/change is proved merged or closed on the forge.
set -u

# shellcheck source=tests/lib.sh disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
fm_git_identity fmtest fmtest@example.invalid

TEARDOWN="$ROOT/bin/fm-teardown.sh"
TMP_ROOT=$(fm_test_tmproot fm-teardown-retire)

make_retire_case() {  # <name> <task-id> <pr-url>
  local name=$1 id=$2 pr_url=$3 case_dir
  case_dir="$TMP_ROOT/$name"
  rm -rf "$case_dir"
  mkdir -p "$case_dir/state/$id.inbox/handled" "$case_dir/config" "$case_dir/data/$id" "$case_dir/fakebin"
  printf 'manual\n' > "$case_dir/config/backlog-backend"

  git init -q -b main "$case_dir/origin.git" --bare
  git clone -q "$case_dir/origin.git" "$case_dir/project"
  git -C "$case_dir/project" commit -q --allow-empty -m "init"
  git -C "$case_dir/project" push -q -u origin main
  git -C "$case_dir/project" worktree add -q -b "fm/$id" "$case_dir/wt" main

  # Commit unpushed local work AND create dirty uncommitted + untracked files
  # to prove --retire never deletes or resets local work.
  printf 'unpushed\n' > "$case_dir/wt/unpushed.txt"
  git -C "$case_dir/wt" add unpushed.txt
  git -C "$case_dir/wt" commit -q -m "unpushed work"
  printf 'dirty-edit\n' >> "$case_dir/wt/unpushed.txt"
  printf 'local-draft\n' > "$case_dir/wt/untracked-draft.txt"

  cat > "$case_dir/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
if [ "$1" = -S ] && [ "$3" = display-message ] && [ "$5" = '#{pid}' ]; then
  if [ "${FM_TEST_ENDPOINT:-}" = stopped ]; then echo "no server running on $2" >&2; exit 1; fi
  echo "$FM_TEST_SERVER_PID"
  exit 0
fi
case "$1" in
  list-windows)
    if [ "$2" = -a ]; then echo @9; exit 0; fi
    if [ "$3" = =fm-sess ]; then echo '@3|1|fm-task-merged'; exit 0; fi
    case "${FM_TEST_ENDPOINT:-missing}" in
      live) echo fm-task-merged ;;
      unknown) exit 1 ;;
    esac
    exit 0 ;;
  display-message) echo claude; exit 0 ;;
  list-panes) exit 0 ;;
esac
printf 'tmux %s\n' "$*" >> "${FM_RETIRE_CALL_LOG:?}"
exit 0
SH
  cat > "$case_dir/fakebin/treehouse" <<'SH'
#!/usr/bin/env bash
printf 'treehouse %s\n' "$*" >> "${FM_RETIRE_CALL_LOG:?}"
exit 0
SH
  chmod +x "$case_dir/fakebin/tmux" "$case_dir/fakebin/treehouse"
  : > "$case_dir/calls.log"

  fm_write_meta "$case_dir/state/$id.meta" \
    "window=fm-sess:fm-$id" \
    "tmux_socket=$(cd "$case_dir" && pwd -P)/socket" "tmux_server_pid=${FM_TEST_RECORDED_PID:-$$}" \
    "tmux_server_identity=$FM_TEST_OWNER_IDENTITY" "tmux_window_id=@3" \
    "worktree=$case_dir/wt" \
    "project=$case_dir/project" \
    "kind=ship" \
    "mode=no-mistakes" \
    "spawn_gen=s1797000000.123.abc" \
    ${pr_url:+"pr=$pr_url"}
  printf 'done [at=1797000001]: PR %s checks green\n' "${pr_url:-none}" > "$case_dir/state/$id.status"
  printf 'schema=fm-task-inbox.v1\nat=2026-12-15T10:00:00Z\n--\nsteer-1\n' > "$case_dir/state/$id.inbox/handled/001.msg"
  printf 'schema=fm-task-inbox.v1\nat=2026-12-15T09:50:00Z\n--\nsteer-0\n' > "$case_dir/state/$id.inbox/handled/000.msg"

  # Guard binary stub in an isolated root so fm-guard is a no-op.
  mkdir -p "$case_dir/root/bin"
  cat > "$case_dir/root/bin/fm-guard.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$case_dir/root/bin/fm-guard.sh"
  printf '%s\n' "$case_dir"
}

install_fake_gh() {  # <fakebin> <mode: merged|closed|open|fail|bad>
  local fb=$1 mode=$2
  cat > "$fb/gh" <<SH
#!/usr/bin/env bash
case "$mode" in
  merged) printf 'state=MERGED\nmerged=true\n' ;;
  closed) printf 'state=CLOSED\nmerged=false\n' ;;
  open)   printf 'state=OPEN\nmerged=false\n' ;;
  bad)    printf 'state=OPEN\nmerged=true\n' ;;
  fail)   echo 'error: network unreachable' >&2; exit 1 ;;
esac
SH
  chmod +x "$fb/gh"
  # Ensure gh-axi fallback cannot mask a deliberate gh failure.
  cat > "$fb/gh-axi" <<'SH'
#!/usr/bin/env bash
echo 'error: gh-axi unavailable in test' >&2
exit 1
SH
  chmod +x "$fb/gh-axi"
}

run_retire() {  # <case-dir> <args...>
  local case_dir=$1
  shift
  FM_HOME="$case_dir" FM_ROOT_OVERRIDE="$case_dir/root" \
    FM_RETIRE_CALL_LOG="$case_dir/calls.log" \
    TMUX="$(cd "$case_dir" && pwd -P)/${FM_TEST_SOCKET:-socket},1,1" FM_TEST_SERVER_PID=$$ \
    PATH="$case_dir/fakebin:$PATH" \
    bash "$TEARDOWN" "$@"
}

test_current_tmux_record_with_empty_window_keeps_its_slot_and_refuses_retirement() {
  local case_dir id=task-merged meta out
  case_dir=$(make_retire_case damaged-window "$id" https://github.com/o/r/pull/42)
  install_fake_gh "$case_dir/fakebin" merged
  meta="$case_dir/state/$id.meta"
  sed 's/^window=.*/window=/' "$meta" > "$case_dir/damaged.meta"
  sed '/^pr=/d' "$case_dir/damaged.meta" > "$meta"
  rm "$case_dir/state/$id.status"
  out=$(FM_HOME="$case_dir" bash "$ROOT/bin/fm-afk-contract.sh" live-workers) || fail "worker count failed"
  assert_equals 1 "$out" "empty window released a current tmux worker's slot"
  cp "$case_dir/damaged.meta" "$meta"
  if out=$(FM_TEST_ENDPOINT=live run_retire "$case_dir" "$id" --retire 2>&1); then
    fail "retired a current tmux record with no window name"
  fi
  assert_contains "$out" "missing, empty, or ambiguous window endpoint" "retirement skipped endpoint validation: $out"
  cmp -s "$case_dir/damaged.meta" "$meta" || fail "refusal changed the damaged record"
  pass "a current tmux record with an empty window keeps its slot and refuses retirement"
}

test_retire_archives_merged_pr_and_leaves_worktree_branch_and_endpoint_untouched() {
  local case_dir id=task-merged url="https://github.com/o/r/pull/42" sha out rc=0 archive
  case_dir=$(make_retire_case merged "$id" "$url")
  install_fake_gh "$case_dir/fakebin" merged
  sha=$(git -C "$case_dir/wt" rev-parse HEAD)

  # Seed a PR-poll sidecar + check file to verify volatile poll state is cleared.
  printf 'github\n%s\ngithub.com\no/r\n42\n' "$url" > "$case_dir/state/$id.pr-poll"
  chmod 0600 "$case_dir/state/$id.pr-poll"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$case_dir/state/$id.check.sh"
  chmod 0600 "$case_dir/state/$id.check.sh"

  mkdir -p "$case_dir/state/$id.kiro-home" "$case_dir/state/$id.polytoken-sessions"
  touch "$case_dir/state/$id.kiro-home/session" "$case_dir/state/$id.polytoken-sessions/history" "$case_dir/state/$id.claude-settings.json"
  cp "$case_dir/state/$id.meta" "$case_dir/meta.orig"
  cp "$case_dir/state/$id.status" "$case_dir/status.orig"
  printf 'mode=plain\nphase=begun at=1797000001\n' > "$case_dir/progress.orig"
  cp "$case_dir/progress.orig" "$case_dir/state/$id.teardown-progress"
  cp "$case_dir/state/$id.inbox/handled/001.msg" "$case_dir/msg.orig"

  mv "$case_dir/state/$id.inbox/handled/001.msg" "$case_dir/state/$id.inbox/001.msg"
  if out=$(run_retire "$case_dir" "$id" --retire 2>&1); then fail "retired an unacknowledged instruction"; fi
  assert_contains "$out" "unacknowledged steering instruction" "refusal must name pending steering: $out"
  assert_contains "$out" "001.msg" "refusal omitted the instruction: $out"
  cmp -s "$case_dir/msg.orig" "$case_dir/state/$id.inbox/001.msg" || fail "refusal changed pending steer"
  mv "$case_dir/state/$id.inbox/001.msg" "$case_dir/state/$id.inbox/handled/"
  if out=$(FM_TEST_ENDPOINT=live run_retire "$case_dir" "$id" --retire 2>&1); then fail "retired a live worker"; fi
  assert_contains "$out" "endpoint fm-sess:fm-$id is live" "live endpoint refusal: $out"
  if out=$(FM_TEST_SOCKET=foreign run_retire "$case_dir" "$id" --retire 2>&1); then fail "retired from another socket"; fi
  assert_contains "$out" "cannot determine liveness" "wrong server refusal: $out"
  if out=$(FM_TEST_ENDPOINT=unknown run_retire "$case_dir" "$id" --retire 2>&1); then fail "retired an unreadable endpoint"; fi
  assert_contains "$out" "cannot determine liveness" "unreadable endpoint refusal: $out"
  assert_absent "$case_dir/state/task-records" "refused retirement created an archive"
  cmp -s "$case_dir/meta.orig" "$case_dir/state/$id.meta" || fail "refusal changed task metadata"

  out=$(run_retire "$case_dir" "$id" --retire 2>&1) || rc=$?
  expect_code 0 "$rc" "retire on merged PR should succeed: $out"
  assert_contains "$out" "retire $id complete (PR $url merged; archived at " "missing retire confirmation: $out"

  # Record left the live set.
  assert_absent "$case_dir/state/$id.meta" "live meta must be removed after retire"
  cmp -s "$case_dir/progress.orig" "$case_dir/state/$id.teardown-progress" || fail "retirement removed or changed existing teardown progress"
  assert_absent "$case_dir/state/$id.status" "live status must be removed after retire"
  cmp -s "$case_dir/msg.orig" "$case_dir/state/$id.inbox/handled/001.msg" || fail "retirement changed acknowledged steer"
  assert_present "$case_dir/state/$id.kiro-home/session" "worker lost Kiro session"
  assert_present "$case_dir/state/$id.polytoken-sessions/history" "worker lost Polytoken history"
  assert_present "$case_dir/state/$id.claude-settings.json" "worker lost settings"
  assert_absent "$case_dir/state/$id.check.sh" "PR poll check must be removed after retire"

  # Record stays recoverable in state/task-records/<id>.<epoch>/.
  archive=$(find "$case_dir/state/task-records" -mindepth 1 -maxdepth 1 -type d -name "$id.*" | head -1)
  [ -n "$archive" ] || fail "no archive directory created under state/task-records"
  cmp -s "$case_dir/meta.orig" "$archive/$id.meta" || fail "archived meta does not match original"
  cmp -s "$case_dir/status.orig" "$archive/$id.status" || fail "archived status does not match original"
  cmp -s "$case_dir/msg.orig" "$archive/$id.inbox/handled/001.msg" || fail "archived inbox msg does not match original"

  # Worktree, branch, uncommitted files, and endpoint are untouched.
  assert_present "$case_dir/wt/untracked-draft.txt" "untracked file was touched"
  assert_equals "$sha" "$(git -C "$case_dir/project" rev-parse "refs/heads/fm/$id")" "task branch moved or deleted"
  [ ! -s "$case_dir/calls.log" ] || fail "retire invoked endpoint/worktree tools: $(cat "$case_dir/calls.log")"
  pass "retire archives a merged PR task record and leaves worktree, branch, and endpoint untouched"
}

test_retire_archives_closed_unmerged_pr_without_deleting_unlanded_work() {
  local case_dir id=task-closed url="https://github.com/o/r/pull/43" sha out rc=0 archive
  local dead_pid
  sleep 0 &
  dead_pid=$!
  wait "$dead_pid"
  case_dir=$(FM_TEST_RECORDED_PID="$dead_pid" make_retire_case closed "$id" "$url")
  install_fake_gh "$case_dir/fakebin" closed
  sha=$(git -C "$case_dir/wt" rev-parse HEAD)

  # Plain teardown must still refuse unlanded work on a closed PR.
  out=$(run_retire "$case_dir" "$id" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "plain teardown should refuse unlanded work on a closed PR: $out"
  assert_present "$case_dir/state/$id.meta" "plain teardown refusal removed meta"

  # Non-forced --retire archives the task record while preserving branch, copy,
  # unpushed commit, and dirty files.
  mkdir -p "$case_dir/logs/project"
  printf 'harness=claude\n' >> "$case_dir/state/$id.meta"
  "$ROOT/bin/fm-task-budget.sh" bind claude "$case_dir/wt" "$case_dir/logs" FM_BUDGET_LAUNCH_retire1 - >> "$case_dir/state/$id.meta" || fail "budget binding failed"
  : > "$case_dir/state/lane-budget"
  python3 - "$case_dir" <<'LOG'
import datetime, json, pathlib, sys
root = pathlib.Path(sys.argv[1])
now = datetime.datetime.now(datetime.timezone.utc).isoformat()
with (root / "logs/project/main.jsonl").open("w") as log:
    for role, message in [
        ("user", {"role": "user", "content": "FM_BUDGET_LAUNCH_retire1"}),
        ("assistant", {"id": "reply", "usage": {"input_tokens": 3, "output_tokens": 2,
                       "cache_creation_input_tokens": 1, "cache_read_input_tokens": 10}}),
    ]:
        print(json.dumps(dict(type=role, timestamp=now, sessionId="main", cwd=str((root / "wt").resolve()),
                              isSidechain=False, message=message)), file=log)
LOG
  cp "$case_dir/state/$id.meta" "$case_dir/meta.orig"
  rc=0
  out=$(FM_TEST_ENDPOINT=stopped run_retire "$case_dir" "$id" --retire 2>&1) || rc=$?
  expect_code 0 "$rc" "retire on closed PR with a stopped server should succeed without --force: $out"
  assert_contains "$out" "retire $id complete (PR $url closed; archived at " "missing closed PR retire line: $out"

  grep -Fxq 'budget_folded_fresh=6' "$case_dir/state/lane-budget" || fail "retirement lost input, output or cache write"
  grep -Fxq 'budget_folded_inclusive=16' "$case_dir/state/lane-budget" || fail "retirement lost cache reads"
  assert_absent "$case_dir/state/$id.meta" "live meta must leave the live set"
  archive=$(find "$case_dir/state/task-records" -mindepth 1 -maxdepth 1 -type d -name "$id.*" | head -1)
  [ -n "$archive" ] || fail "no archive created for closed PR"
  cmp -s "$case_dir/meta.orig" "$archive/$id.meta" || fail "archived meta mismatch"

  assert_equals "$sha" "$(git -C "$case_dir/project" rev-parse "refs/heads/fm/$id")" "branch was altered or deleted"
  assert_equals "$sha" "$(git -C "$case_dir/wt" rev-parse HEAD)" "worktree HEAD changed"
  assert_contains "$(cat "$case_dir/wt/unpushed.txt")" "dirty-edit" "dirty edit in local copy lost"
  assert_present "$case_dir/wt/untracked-draft.txt" "untracked file in local copy lost"
  [ ! -s "$case_dir/calls.log" ] || fail "retire invoked endpoint/worktree tools: $(cat "$case_dir/calls.log")"
  pass "retire archives a closed unmerged PR task record without deleting branch, local copy, or unlanded work"
}

test_retire_refuses_open_unprovable_missing_pr_and_invalid_combinations() {
  local case_dir id=task-refuse url="https://github.com/o/r/pull/44" out rc

  # 1. Open PR -> refuse.
  case_dir=$(make_retire_case open "$id" "$url")
  install_fake_gh "$case_dir/fakebin" open
  rc=0
  out=$(run_retire "$case_dir" "$id" --retire 2>&1) || rc=$?
  expect_code 1 "$rc" "open PR must refuse"
  assert_contains "$out" "still open" "open PR refusal must name open state: $out"
  assert_present "$case_dir/state/$id.meta" "open PR refusal removed live meta"
  assert_absent "$case_dir/state/task-records" "open PR refusal created an archive"

  # 2. Forge failure -> refuse.
  install_fake_gh "$case_dir/fakebin" fail
  rc=0
  out=$(run_retire "$case_dir" "$id" --retire 2>&1) || rc=$?
  expect_code 1 "$rc" "unreadable forge must refuse"
  assert_contains "$out" "could not prove the state of PR" "forge error refusal wording: $out"
  assert_present "$case_dir/state/$id.meta" "forge error removed live meta"

  # 3. Contradictory forge payload (OPEN + merged=true) -> refuse.
  install_fake_gh "$case_dir/fakebin" bad
  rc=0
  out=$(run_retire "$case_dir" "$id" --retire 2>&1) || rc=$?
  expect_code 1 "$rc" "contradictory forge state must refuse"
  assert_present "$case_dir/state/$id.meta" "contradictory state removed live meta"

  # 4. --retire with --force or --release -> usage error (exit 2).
  install_fake_gh "$case_dir/fakebin" merged
  rc=0
  out=$(run_retire "$case_dir" "$id" --retire --force 2>&1) || rc=$?
  expect_code 2 "$rc" "--retire --force must exit 2: $out"
  rc=0
  out=$(run_retire "$case_dir" "$id" --retire --release 2>&1) || rc=$?
  expect_code 2 "$rc" "--retire --release must exit 2: $out"
  assert_present "$case_dir/state/$id.meta" "flag conflict removed live meta"

  # 5. Missing pr= -> refuse.
  case_dir=$(make_retire_case no-pr "$id" "")
  install_fake_gh "$case_dir/fakebin" merged
  rc=0
  out=$(run_retire "$case_dir" "$id" --retire 2>&1) || rc=$?
  expect_code 1 "$rc" "missing pr= must refuse"
  assert_contains "$out" "no single non-empty pr= URL" "missing pr= refusal wording: $out"
  assert_present "$case_dir/state/$id.meta" "missing pr= removed live meta"

  # 6. Non-ship kind -> refuse.
  case_dir=$(make_retire_case scout-kind "$id" "$url")
  install_fake_gh "$case_dir/fakebin" merged
  printf 'kind=scout\n' >> "$case_dir/state/$id.meta"
  rc=0
  out=$(run_retire "$case_dir" "$id" --retire 2>&1) || rc=$?
  expect_code 1 "$rc" "scout kind must refuse"
  assert_contains "$out" "retire supports only ship tasks" "scout refusal wording: $out"
  assert_present "$case_dir/state/$id.meta" "scout refusal removed live meta"

  # 7. Unsafe/symlinked state/task-records -> refuse before removing live meta.
  case_dir=$(make_retire_case unsafe-archive "$id" "$url")
  install_fake_gh "$case_dir/fakebin" merged
  mkdir -p "$case_dir/outside"
  ln -s "$case_dir/outside" "$case_dir/state/task-records"
  rc=0
  out=$(run_retire "$case_dir" "$id" --retire 2>&1) || rc=$?
  expect_code 1 "$rc" "archive failure must refuse retire"
  assert_contains "$out" "could not archive" "archive failure wording: $out"
  assert_present "$case_dir/state/$id.meta" "archive failure removed live meta"
  pass "retire refuses open/unprovable/contradictory PRs, missing pr=, non-ship tasks, --force/--release, and failed archival"
}

test_retire_supports_forgejo_and_gitlab_prs() {
  local case_dir id=task-gl url="https://gitlab.example/team/app/-/merge_requests/9" out rc=0 archive
  case_dir=$(make_retire_case gitlab "$id" "$url")
  cat > "$case_dir/fakebin/glab" <<'SH'
#!/usr/bin/env bash
printf '{"state":"closed"}\n'
SH
  chmod +x "$case_dir/fakebin/glab"

  out=$(run_retire "$case_dir" "$id" --retire 2>&1) || rc=$?
  expect_code 0 "$rc" "retire on closed GitLab MR should succeed: $out"
  assert_contains "$out" "PR $url closed" "GitLab closed state missing: $out"
  assert_absent "$case_dir/state/$id.meta" "GitLab live meta still present"
  archive=$(find "$case_dir/state/task-records" -mindepth 1 -maxdepth 1 -type d -name "$id.*" | head -1)
  [ -n "$archive" ] && [ -f "$archive/$id.meta" ] || fail "GitLab archive missing"
  url="https://code.example/o/r/pulls/42"
  case_dir=$(make_retire_case forgejo "$id" "$url")
  cat > "$case_dir/fakebin/tea" <<'SH'
#!/usr/bin/env bash
case "$1" in
  login) echo '[{"name":"test","url":"https://code.example"}]' ;;
  api) printf '{"state":"%s","merged":true,"head":{"sha":"abc"}}\n' "$FM_TEST_STATE" ;;
esac
SH
  chmod +x "$case_dir/fakebin/tea"
  local state
  for state in open invalid; do
    if FM_TEST_STATE="$state" run_retire "$case_dir" "$id" --retire >/dev/null 2>&1; then
      fail "Forgejo $state with merged=true authorized retirement"
    fi
    assert_present "$case_dir/state/$id.meta" "contradictory forge evidence removed task"
  done
  out=$(FM_TEST_STATE=closed run_retire "$case_dir" "$id" --retire 2>&1) || fail "Forgejo merged retirement failed: $out"
  assert_contains "$out" "PR $url merged" "Forgejo merged state missing: $out"
  pass "retire proves closed/merged state on non-GitHub forges via fm-pr-lib.sh"
}

test_retire_preserves_unlaunched_reservation() {
  local case_dir id=unlaunched slot
  case_dir=$(make_retire_case reserved "$id" "")
  rm "$case_dir/state/$id.meta"
  slot="$case_dir/pool/slots/free"
  mkdir -p "$case_dir/pool/slots"
  echo '{}' > "$case_dir/pool/treehouse-state.json"
  git -C "$case_dir/project" worktree add -q --detach "$slot" main || fail "cannot prepare clean lane"
  printf 'worktree=%s\nproject=%s\n' "$slot" "$case_dir/project" > "$case_dir/state/$id.lane-reserve"
  if run_retire "$case_dir" "$id" --retire >/dev/null 2>&1; then fail "retired a reservation without a task"; fi
  assert_present "$case_dir/state/$id.lane-reserve" "retirement released a reservation"
  [ ! -s "$case_dir/calls.log" ] || fail "retirement invoked treehouse without a task"
  pass "retirement requires a task record and preserves reserved worktrees"
}

fm_test_run \
  test_current_tmux_record_with_empty_window_keeps_its_slot_and_refuses_retirement \
  test_retire_preserves_unlaunched_reservation \
  test_retire_archives_merged_pr_and_leaves_worktree_branch_and_endpoint_untouched \
  test_retire_archives_closed_unmerged_pr_without_deleting_unlanded_work \
  test_retire_refuses_open_unprovable_missing_pr_and_invalid_combinations \
  test_retire_supports_forgejo_and_gitlab_prs
