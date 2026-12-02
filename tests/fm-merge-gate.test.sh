#!/usr/bin/env bash
# Behavioral fixtures for the dormant bug-bot merge gate.
set -u
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

GATE="$ROOT/bin/fm-merge-gate.sh"
TMP_ROOT=$(fm_test_tmproot fm-merge-gate-tests)
HEAD=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
URL=https://github.com/example/repo/pull/7

make_case() {
  local name=$1 dir="$TMP_ROOT/$1" hash
  mkdir -p "$dir/bin" "$dir/fakebin" "$dir/home/config" "$dir/home/state" "$dir/home/data/bug-bot/handoff/merge" "$dir/home/data/task-1"
  cat > "$dir/home/config/merge-gate.json" <<'JSON'
{"schema":"fm-merge-gate-config.v1","repository":"example/repo","ticket_prefix":"TKT","base_branch":"main","closing_keyword":"Closes","check_app_id":42,"checks":["ci","integration"],"red_paths":["(^|/)auth/","billing"],"allowed_paths":["^ui/.*\\.css$","^docs/.*\\.md$"],"binary_paths":[],"green_max_lines":400,"green_max_files":10,"yellow_max_lines":100,"yellow_max_files":3}
JSON
  cp "$GATE" "$dir/bin/fm-merge-gate.sh" || fail "$name: gate is missing"
  cat > "$dir/bin/fm-merge-review.sh" <<'SH'
#!/usr/bin/env bash
[ ! -e "$FM_TEST_CASE/review-block" ] || { echo 'merge-review: blocked'; exit 1; }
echo "merge-review: approved head=$4"
SH
  cat > "$dir/bin/fm-pr-merge.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_TEST_CASE/merge-calls"
echo merged
SH
  cat > "$dir/fakebin/gh-axi" <<'SH'
#!/usr/bin/env bash
for arg in "$@"; do case "$arg" in /repos/*) path=$arg ;; esac; done
case "$path" in
  */pulls/7/files*) cat "$FM_TEST_CASE/files.json" ;;
  */pulls/7/reviews*) cat "$FM_TEST_CASE/reviews.json" ;;
  */issues/7/comments*) cat "$FM_TEST_CASE/comments.json" ;;
  */check-runs*) cat "$FM_TEST_CASE/checks.json" ;;
  */pulls/7)
    if [ -e "$FM_TEST_CASE/race-hold" ]; then
      if [ -e "$FM_TEST_CASE/pr-read" ]; then
        printf '[{"body":"hold","user":{"type":"User"}}]\n' > "$FM_TEST_CASE/comments.json"
      else
        touch "$FM_TEST_CASE/pr-read"
      fi
    fi
    if [ -e "$FM_TEST_CASE/race-off" ] && [ ! -e "$FM_TEST_CASE/pr-read" ]; then
      touch "$FM_TEST_CASE/pr-read"
      printf 'off\n' > "$FM_TEST_CASE/home/data/bug-bot/handoff/automerge"
    fi
    cat "$FM_TEST_CASE/pr.json" ;;
  *) exit 1 ;;
esac
SH
  cat > "$dir/fakebin/no-mistakes" <<'SH'
#!/usr/bin/env bash
cat "$FM_TEST_CASE/pipeline.toon"
SH
  chmod +x "$dir/bin"/*.sh "$dir/fakebin"/*
  printf 'green\n' > "$dir/home/data/bug-bot/handoff/automerge"
  printf 'mode=no-mistakes\nbranch=fm/TKT-1-colors\npr=%s\n' "$URL" > "$dir/home/state/task-1.meta"
  printf '{"head_sha":"%s","pipeline_run":"run-1","repro_exit_code":0,"verify_exit_code":0}\n' "$HEAD" > "$dir/home/data/task-1/verify.json"
  hash=$(shasum -a 256 "$dir/home/data/task-1/verify.json" | awk '{print $1}')
  cat > "$dir/home/data/bug-bot/handoff/merge/TKT-1.json" <<JSON
{"schema":"fm-merge-gate.v1","task_id":"task-1","pr_url":"$URL","head_sha":"$HEAD","intake_class":"green","final_class":"green","stop":false,"red_reasons":[],"pipeline_run":"run-1","verify_head":"$HEAD","verify_receipt":"$dir/home/data/task-1/verify.json","verify_sha256":"$hash"}
JSON
  cat > "$dir/pr.json" <<JSON
{"state":"open","draft":false,"mergeable":true,"head":{"sha":"$HEAD","ref":"fm/TKT-1-colors"},"base":{"ref":"main"},"title":"Fix color (TKT-1)","body":"Closes TKT-1\\nno-mistakes-run: run-1","changed_files":1,"additions":2,"deletions":1,"labels":[]}
JSON
  cat > "$dir/files.json" <<'JSON'
[{"filename":"ui/theme.css","status":"modified","additions":2,"deletions":1,"patch":"@@ -1 +1 @@\n-old\n+new"}]
JSON
  cat > "$dir/checks.json" <<JSON
{"total_count":2,"check_runs":[{"id":1,"name":"ci","head_sha":"$HEAD","status":"completed","conclusion":"success","app":{"id":42}},{"id":2,"name":"integration","head_sha":"$HEAD","status":"completed","conclusion":"success","app":{"id":42}}]}
JSON
  printf '[]\n' > "$dir/reviews.json"
  printf '[]\n' > "$dir/comments.json"
  cat > "$dir/pipeline.toon" <<TOON
run:
  id: "run-1"
  branch: fm/TKT-1-colors
  status: completed
  head_sha: $HEAD
  pr: "$URL"
  steps[9]{step,status,findings,duration_ms}:
    intent,completed,0,1
    rebase,completed,0,1
    review,completed,0,1
    test,completed,0,1
    document,completed,0,1
    lint,completed,0,1
    push,completed,0,1
    pr,completed,0,1
    ci,completed,0,1
outcome: passed
TOON
  printf '%s\n' "$dir"
}

run_gate() {
  local dir=$1
  FM_TEST_CASE="$dir" FM_HOME="$dir/home" PATH="$dir/fakebin:$PATH" \
    bash "$dir/bin/fm-merge-gate.sh" TKT-1 "$URL" > "$dir/output" 2>&1
}

expect_refusal() {
  local dir=$1 reason=$2
  if run_gate "$dir"; then fail "$reason: merge gate accepted"; fi
  [ ! -e "$dir/merge-calls" ] || fail "$reason: merge tool was called"
  grep -q '^merge-gate: refused ' "$dir/output" || fail "$reason: missing one-line refusal: $(cat "$dir/output")"
  pass "$reason"
}

test_absent_switch_refuses() {
  local dir; dir=$(make_case absent-switch)
  rm "$dir/home/data/bug-bot/handoff/automerge"
  expect_refusal "$dir" 'absent switch defaults off'
}

test_absent_config_refuses() {
  local dir; dir=$(make_case absent-config)
  rm "$dir/home/config/merge-gate.json"
  expect_refusal "$dir" 'absent private config'
}

test_clean_head_merges_once() {
  local dir; dir=$(make_case clean)
  run_gate "$dir" || fail "clean: $(cat "$dir/output")"
  [ "$(wc -l < "$dir/merge-calls")" -eq 1 ] || fail 'clean: expected one merge call'
  grep -q -- "--expected-head $HEAD" "$dir/merge-calls" || fail 'clean: head was not pinned'
  grep -q '^merge-gate: merged ' "$dir/output" || fail 'clean: missing merged verdict'
  pass 'clean exact-head fixture merges once'
}

test_red_and_stop_refuse() {
  local dir; dir=$(make_case red)
  jq '.final_class="red"' "$dir/home/data/bug-bot/handoff/merge/TKT-1.json" > "$dir/tmp" && mv "$dir/tmp" "$dir/home/data/bug-bot/handoff/merge/TKT-1.json"
  expect_refusal "$dir" 'red class'
  dir=$(make_case stopped)
  jq '.stop=true' "$dir/home/data/bug-bot/handoff/merge/TKT-1.json" > "$dir/tmp" && mv "$dir/tmp" "$dir/home/data/bug-bot/handoff/merge/TKT-1.json"
  expect_refusal "$dir" 'stopped run'
}

test_red_path_and_rename_refuse() {
  local dir; dir=$(make_case red-path)
  jq '.[0].filename="apps/api/src/auth/session.ts"' "$dir/files.json" > "$dir/tmp" && mv "$dir/tmp" "$dir/files.json"
  expect_refusal "$dir" 'red path'
  dir=$(make_case renamed)
  jq '.[0].status="renamed" | .[0].previous_filename="apps/api/src/auth/session.ts"' "$dir/files.json" > "$dir/tmp" && mv "$dir/tmp" "$dir/files.json"
  expect_refusal "$dir" 'rename'
}

test_low_yellow_boundaries() {
  local dir; dir=$(make_case low-yellow)
  jq '.intake_class="yellow" | .final_class="yellow"' "$dir/home/data/bug-bot/handoff/merge/TKT-1.json" > "$dir/tmp" && mv "$dir/tmp" "$dir/home/data/bug-bot/handoff/merge/TKT-1.json"
  printf 'green,yellow\n' > "$dir/home/data/bug-bot/handoff/automerge"
  run_gate "$dir" || fail "low yellow: $(cat "$dir/output")"
  rm "$dir/merge-calls"
  jq '.additions=101' "$dir/pr.json" > "$dir/tmp" && mv "$dir/tmp" "$dir/pr.json"
  expect_refusal "$dir" 'yellow over 100 lines'
}

test_head_pipeline_and_review_refuse() {
  local dir; dir=$(make_case stale-head)
  jq '.head.sha="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"' "$dir/pr.json" > "$dir/tmp" && mv "$dir/tmp" "$dir/pr.json"
  expect_refusal "$dir" 'stale head'
  dir=$(make_case foreign-run)
  sed 's@https://github.com/example/repo/pull/7@https://github.com/Other/repo/pull/7@' "$dir/pipeline.toon" > "$dir/tmp" && mv "$dir/tmp" "$dir/pipeline.toon"
  expect_refusal "$dir" 'foreign pipeline run'
  dir=$(make_case blocked-review)
  touch "$dir/review-block"
  expect_refusal "$dir" 'blocked review'
}

test_draft_hold_and_late_off_refuse() {
  local dir; dir=$(make_case draft)
  jq '.draft=true' "$dir/pr.json" > "$dir/tmp" && mv "$dir/tmp" "$dir/pr.json"
  expect_refusal "$dir" 'draft PR'
  dir=$(make_case hold)
  jq '.labels=[{"name":"hold"}]' "$dir/pr.json" > "$dir/tmp" && mv "$dir/tmp" "$dir/pr.json"
  expect_refusal "$dir" 'hold label'
  dir=$(make_case late-off)
  touch "$dir/race-off"
  expect_refusal "$dir" 'late switch off'
  dir=$(make_case late-hold)
  touch "$dir/race-hold"
  expect_refusal "$dir" 'late human hold'
}

test_checks_and_attestation_refuse() {
  local dir; dir=$(make_case failed-check)
  jq '.check_runs[0].conclusion="failure"' "$dir/checks.json" > "$dir/tmp" && mv "$dir/tmp" "$dir/checks.json"
  expect_refusal "$dir" 'failed required check'
  dir=$(make_case wrong-app)
  jq '.check_runs[0].app.id=999' "$dir/checks.json" > "$dir/tmp" && mv "$dir/tmp" "$dir/checks.json"
  expect_refusal "$dir" 'wrong check producer'
  dir=$(make_case forged-body)
  jq '.body="Closes TKT-1"' "$dir/pr.json" > "$dir/tmp" && mv "$dir/tmp" "$dir/pr.json"
  expect_refusal "$dir" 'missing pipeline body reference'
  dir=$(make_case waived-run)
  sed 's/^outcome: passed$/outcome: passed-with-override/' "$dir/pipeline.toon" > "$dir/tmp" && mv "$dir/tmp" "$dir/pipeline.toon"
  expect_refusal "$dir" 'waived pipeline outcome'
  dir=$(make_case edited-receipt)
  printf 'tampered\n' >> "$dir/home/data/task-1/verify.json"
  expect_refusal "$dir" 'edited verify receipt'
}

test_veto_and_diff_guard_refuse() {
  local dir; dir=$(make_case changes-requested)
  printf '[{"state":"CHANGES_REQUESTED","user":{"type":"User"}}]\n' > "$dir/reviews.json"
  expect_refusal "$dir" 'human changes requested'
  dir=$(make_case veto-comment)
  printf '[{"body":"hold","user":{"type":"User"}}]\n' > "$dir/comments.json"
  expect_refusal "$dir" 'hold comment'
  dir=$(make_case sql)
  jq '.[0].patch="+DELETE FROM users"' "$dir/files.json" > "$dir/tmp" && mv "$dir/tmp" "$dir/files.json"
  expect_refusal "$dir" 'deletion SQL'
  dir=$(make_case unknown-code)
  jq '.[0].filename="apps/api/apps/api/src/notes/notes.controller.ts"' "$dir/files.json" > "$dir/tmp" && mv "$dir/tmp" "$dir/files.json"
  expect_refusal "$dir" 'unlisted code path'
}

fm_test_run \
  test_absent_switch_refuses \
  test_absent_config_refuses \
  test_clean_head_merges_once \
  test_red_and_stop_refuse \
  test_red_path_and_rename_refuse \
  test_low_yellow_boundaries \
  test_head_pipeline_and_review_refuse \
  test_draft_hold_and_late_off_refuse \
  test_checks_and_attestation_refuse \
  test_veto_and_diff_guard_refuse
