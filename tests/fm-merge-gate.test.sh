#!/usr/bin/env bash
# Behavioral fixtures for the dormant bug-bot merge gate.
set -u
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

GATE="$ROOT/bin/fm-merge-gate.sh"
REAL_JQ=$(command -v jq) || fail 'jq is required for merge-gate fixtures'
REAL_SHASUM=$(command -v shasum) || fail 'shasum is required for merge-gate fixtures'
REAL_GREP=$(command -v grep) || fail 'grep is required for merge-gate fixtures'
TMP_ROOT=$(fm_test_tmproot fm-merge-gate-tests)
if REAL_SQLITE3=$(command -v sqlite3 2>/dev/null); then
  :
elif command -v python3 >/dev/null 2>&1; then
  mkdir -p "$TMP_ROOT/sqlite3-fallback"
  cat > "$TMP_ROOT/sqlite3-fallback/sqlite3" <<'PY'
#!/usr/bin/env python3
import sqlite3, sys
from pathlib import Path
args = sys.argv[1:]
readonly = False
sep = "|"
pos = []
i = 0
while i < len(args):
    a = args[i]
    if a == "-readonly":
        readonly = True
    elif a in ("-batch", "-noheader", "-bail"):
        pass
    elif a == "-separator":
        i += 1
        sep = args[i]
    elif a == "-init":
        i += 1
    elif a.startswith("-"):
        pass
    else:
        pos.append(a)
    i += 1
db_path = pos[0]
sql = " ".join(pos[1:]) if len(pos) > 1 else sys.stdin.read()
if readonly:
    conn = sqlite3.connect(Path(db_path).resolve().as_uri() + "?mode=ro", uri=True, timeout=30)
else:
    conn = sqlite3.connect(db_path, timeout=30)
try:
    s = sql.strip()
    if s.upper().startswith("SELECT") and ";" not in s.rstrip(";"):
        for row in conn.execute(sql).fetchall():
            print(sep.join("" if v is None else str(v) for v in row))
    else:
        conn.executescript(sql)
        conn.commit()
finally:
    conn.close()
PY
  chmod +x "$TMP_ROOT/sqlite3-fallback/sqlite3"
  PATH="$TMP_ROOT/sqlite3-fallback:$PATH"
  export PATH
  REAL_SQLITE3="$TMP_ROOT/sqlite3-fallback/sqlite3"
else
  fail 'sqlite3 or python3 is required for merge-gate fixtures'
fi
HEAD=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
BASE_HEAD=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
OTHER_HEAD=cccccccccccccccccccccccccccccccccccccccc
URL=https://github.com/example/repo/pull/7
EMPTY_DIFF='sha256:e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855'

make_case() {
  local name=$1 dir="$TMP_ROOT/$1" hash
  mkdir -p "$dir/bin" "$dir/fakebin" "$dir/home/config" "$dir/home/state" "$dir/home/data/bug-bot/handoff/merge" "$dir/home/data/task-1" "$dir/nm"
  cat > "$dir/home/config/merge-gate.json" <<'JSON'
{"schema":"fm-merge-gate-config.v1","repository":"example/repo","ticket_prefix":"TKT","base_branch":"main","closing_keyword":"Closes","check_app_id":42,"checks":["ci","integration"],"red_paths":["(^|/)auth/","billing"],"allowed_paths":["^ui/.*\\.css$","^docs/.*\\.md$"],"green_max_lines":400,"green_max_files":10,"yellow_max_lines":100,"yellow_max_files":3}
JSON
  cp "$GATE" "$dir/bin/fm-merge-gate.sh" || fail "$name: gate is missing"
  cp "$ROOT/bin/fm-merge-gate-preconditions.sh" "$dir/bin/" || fail "$name: shared preconditions are missing"
  cat > "$dir/bin/fm-merge-review.sh" <<'SH'
#!/usr/bin/env bash
if [ "$1" = covers ]; then [ ! -e "$FM_TEST_CASE/review-unconfigured" ]; exit; fi
if [ -e "$FM_TEST_CASE/race-review-block" ]; then
  if [ -e "$FM_TEST_CASE/review-read" ]; then touch "$FM_TEST_CASE/review-block"; else touch "$FM_TEST_CASE/review-read"; fi
fi
[ ! -e "$FM_TEST_CASE/review-block" ] || { echo 'merge-review: blocked'; exit 1; }
if [ -e "$FM_TEST_CASE/review-blocks" ]; then
  echo "merge-review: approved head=$4 approvals=anthropic:APPROVE,google:APPROVE blocks=xai url=$2"
else
  echo "merge-review: approved head=$4 approvals=anthropic:APPROVE,google:APPROVE blocks=none url=$2"
fi
SH
  cat > "$dir/bin/fm-pr-merge.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_TEST_CASE/merge-calls"
printf '%s\n' "$@" > "$FM_TEST_CASE/merge-argv"
printf '%s\n' "${FM_PR_MERGE_AUTOMERGE_BASE_BRANCH:-}" "${FM_PR_MERGE_AUTOMERGE_BASE_SHA:-}" "${FM_PR_MERGE_AUTOMERGE_RUN_ID:-}" "${FM_PR_MERGE_AUTOMERGE_TASK_BRANCH:-}" "${FM_PR_MERGE_AUTOMERGE_VERIFY_FILE:-}" "${FM_PR_MERGE_AUTOMERGE_VERIFY_SHA256:-}" > "$FM_TEST_CASE/merge-env"
printf '%s\n' "${FM_PR_MERGE_AUTOMERGE_PROOF_FILE:-}" "${FM_PR_MERGE_AUTOMERGE_PROOF_SHA256:-}" "${FM_PR_MERGE_AUTOMERGE_PROOF_RUN_ID:-}" "${FM_PR_MERGE_AUTOMERGE_PROOF_GATE_SHA256:-}" > "$FM_TEST_CASE/merge-proof-env"
if [ -e "$FM_TEST_CASE/merge-pre-submit-refused" ]; then
  echo 'fm-pr-merge: pre-submission refusal' >&2
  exit 1
fi
if [ -e "$FM_TEST_CASE/merge-spoofed-stderr-refusal" ]; then
  echo 'fm-pr-merge: forge submission attempted' >&2
  exit 1
fi
if [ -n "${FM_PR_MERGE_AUTOMERGE_ATTEMPT_FILE:-}" ]; then
  printf 'attempted\n' > "$FM_PR_MERGE_AUTOMERGE_ATTEMPT_FILE"
fi
echo 'fm-pr-merge: forge submission attempted' >&2
if [ -e "$FM_TEST_CASE/merge-failed-merged" ]; then
  echo 'gh: merge request failed' >&2
  echo "actionable: the merge command for $2 failed, but the pull request reads back as state=MERGED, merged=true, isInMergeQueue=false" >&2
  exit 1
elif [ -e "$FM_TEST_CASE/merge-failed-after-landing" ]; then
  echo 'gh: merge outcome read failed' >&2
  exit 1
elif [ -e "$FM_TEST_CASE/merge-failed-queued-no-marker" ]; then
  echo 'gh: queue outcome read failed' >&2
  exit 1
elif [ -e "$FM_TEST_CASE/merge-failed" ]; then
  echo 'gh: merge request failed' >&2
  exit 1
elif [ -e "$FM_TEST_CASE/merge-failed-queued" ]; then
  echo 'gh: merge request failed' >&2
  echo "actionable: the merge command for $2 failed, but the pull request reads back as state=OPEN, merged=false, isInMergeQueue=true" >&2
  exit 1
elif [ -e "$FM_TEST_CASE/merge-queued" ]; then
  echo "verified: $2 is queued (state=OPEN, merged=false, isInMergeQueue=true)"
else
  echo "verified: $2 is merged (state=MERGED, merged=true, isInMergeQueue=false)"
fi
SH
  cat > "$dir/fakebin/gh" <<'SH'
#!/usr/bin/env bash
[ "$1" = api ] || exit 1
if [ -e "$FM_TEST_CASE/change-receipt-at-pr-read" ] && [[ " $* " == *"/pulls/7 "* ]]; then
  printf '{"head_sha":"%s","pipeline_run":"run-1","repro_exit_code":1,"verify_exit_code":0}\n' "$FM_TEST_EXPECTED_HEAD" > "$FM_TEST_CASE/home/data/task-1/verify.json"
  rm "$FM_TEST_CASE/change-receipt-at-pr-read"
fi
if [ -e "$FM_TEST_CASE/require-canonical-host" ]; then
  case " $* " in *' --hostname github.com '*) ;; *) exit 1 ;; esac
fi
for arg in "$@"; do
  if [ "$arg" = graphql ]; then
    if [ -e "$FM_TEST_CASE/require-graphql-string-variables" ]; then
      case " $* " in *' -f owner=example -f repo=true -F number=7 '*) ;; *) exit 1 ;; esac
    fi
    if [ -e "$FM_TEST_CASE/queue-live-merged" ]; then
      printf '{"data":{"repository":{"pullRequest":{"state":"MERGED","merged":true,"isInMergeQueue":false,"headRefOid":"%s"}}}}\n' "$FM_TEST_EXPECTED_HEAD"
      exit 0
    fi
    if [ -e "$FM_TEST_CASE/queue-live-true" ] || { [ -e "$FM_TEST_CASE/merge-queued" ] && [ ! -e "$FM_TEST_CASE/queue-live-false" ]; }; then queued=true; else queued=false; fi
    printf '{"data":{"repository":{"pullRequest":{"state":"OPEN","merged":false,"isInMergeQueue":%s,"headRefOid":"%s"}}}}\n' "$queued" "$FM_TEST_EXPECTED_HEAD"
    exit 0
  fi
done
for arg in "$@"; do case "$arg" in /repos/*) path=$arg ;; esac; done
case "$path" in
  */branches/*) printf '{"commit":{"sha":"%s"}}\n' "$(cat "$FM_TEST_CASE/base-tip")" ;;
  */compare/*)
    if [ -f "$FM_TEST_CASE/pinned-compare.json" ]; then
      [ "$path" = "/repos/example/repo/compare/$FM_TEST_EXPECTED_BASE...$FM_TEST_EXPECTED_HEAD?per_page=100" ] || exit 1
      cat "$FM_TEST_CASE/pinned-compare.json"
    else
      printf '{"status":"ahead","merge_base_commit":{"sha":"%s"},"files":%s}\n' \
        "$(cat "$FM_TEST_CASE/base-head")" "$(cat "$FM_TEST_CASE/files.json")"
    fi ;;
  */pulls/7/files*) cat "$FM_TEST_CASE/files.json" ;;
  */pulls/7/reviews*) cat "$FM_TEST_CASE/reviews.json" ;;
  */pulls/7/comments*) cat "$FM_TEST_CASE/inline.json" ;;
  */issues/7/comments*) cat "$FM_TEST_CASE/comments.json" ;;
  */check-runs*)
    if [ -e "$FM_TEST_CASE/race-check-neutral" ]; then
      if [ -e "$FM_TEST_CASE/check-read" ]; then
        "$FM_TEST_REAL_JQ" '.check_runs[1].conclusion="neutral"' "$FM_TEST_CASE/checks.json" > "$FM_TEST_CASE/checks.tmp"
        mv "$FM_TEST_CASE/checks.tmp" "$FM_TEST_CASE/checks.json"
      else
        touch "$FM_TEST_CASE/check-read"
      fi
    fi
    if [ -e "$FM_TEST_CASE/race-check-hold" ]; then
      if [ -e "$FM_TEST_CASE/check-hold-read" ]; then
        printf '[{"body":"hold","user":{"type":"User"}}]\n' > "$FM_TEST_CASE/comments.json"
      else
        touch "$FM_TEST_CASE/check-hold-read"
      fi
    fi
    cat "$FM_TEST_CASE/checks.json" ;;
  */pulls/7)
    if [ -e "$FM_TEST_CASE/merge-calls" ] && [ -e "$FM_TEST_CASE/rest-readback-fails" ]; then exit 1; fi
    if [ -e "$FM_TEST_CASE/restore-record-at-pr-read" ]; then
      cp "$FM_TEST_CASE/stopped-record.json" "$FM_TEST_CASE/home/data/bug-bot/handoff/merge/TKT-1.json"
      rm "$FM_TEST_CASE/restore-record-at-pr-read"
    fi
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
    if [ -e "$FM_TEST_CASE/race-config" ]; then printf ' ' >> "$FM_TEST_CASE/home/config/merge-gate.json"; rm "$FM_TEST_CASE/race-config"; fi
    if [ -e "$FM_TEST_CASE/race-record" ]; then printf ' ' >> "$FM_TEST_CASE/home/data/bug-bot/handoff/merge/TKT-1.json"; rm "$FM_TEST_CASE/race-record"; fi
    if [ -e "$FM_TEST_CASE/race-vanish" ]; then rm "$FM_TEST_CASE/home/config/merge-gate.json" "$FM_TEST_CASE/race-vanish"; fi
    reads=$(($(cat "$FM_TEST_CASE/pr-reads" 2>/dev/null || echo 0) + 1))
    echo "$reads" > "$FM_TEST_CASE/pr-reads"
    if [ "$reads" -eq 2 ] && [ -e "$FM_TEST_CASE/race-pipeline-abort" ]; then
      "$FM_TEST_REAL_SQLITE3" "$FM_TEST_CASE/nm/state.sqlite" "UPDATE runs SET status='cancelled' WHERE id='run-1'"
      rm "$FM_TEST_CASE/race-pipeline-abort"
    fi
    if [ "$reads" -eq 2 ] && [ -e "$FM_TEST_CASE/race-late" ]; then
      case $(cat "$FM_TEST_CASE/race-late") in
        off) printf 'off\n' > "$FM_TEST_CASE/home/data/bug-bot/handoff/automerge" ;;
        config) printf ' ' >> "$FM_TEST_CASE/home/config/merge-gate.json" ;;
        record) printf ' ' >> "$FM_TEST_CASE/home/data/bug-bot/handoff/merge/TKT-1.json" ;;
        base-tip) printf '%s\n' cccccccccccccccccccccccccccccccccccccccc > "$FM_TEST_CASE/base-tip" ;;
      esac
    fi
    if [ -e "$FM_TEST_CASE/merge-calls" ] && [ -e "$FM_TEST_CASE/merge-failed-merged-no-live-state" ]; then
      cat "$FM_TEST_CASE/pr.json"
    elif [ -e "$FM_TEST_CASE/merge-calls" ] && [ -e "$FM_TEST_CASE/merge-failed-other-head" ]; then
      "$FM_TEST_REAL_JQ" --arg head cccccccccccccccccccccccccccccccccccccccc '.head.sha=$head | .state="closed" | .merged=true' "$FM_TEST_CASE/pr.json"
    elif [ -e "$FM_TEST_CASE/merge-calls" ] && { [ -e "$FM_TEST_CASE/merge-failed-merged" ] || [ -e "$FM_TEST_CASE/merge-failed-after-landing" ]; }; then
      "$FM_TEST_REAL_JQ" '.state="closed" | .merged=true' "$FM_TEST_CASE/pr.json"
    else
      cat "$FM_TEST_CASE/pr.json"
    fi ;;
  *) exit 1 ;;
esac
SH
  cat > "$dir/fakebin/no-mistakes" <<'SH'
#!/usr/bin/env bash
cat "$FM_TEST_CASE/pipeline.toon"
SH
  chmod +x "$dir/bin"/*.sh "$dir/fakebin"/*
  printf 'green\n' > "$dir/home/data/bug-bot/handoff/automerge"
  printf '%s\n' "$BASE_HEAD" > "$dir/base-head"
  printf '%s\n' "$BASE_HEAD" > "$dir/base-tip"
  printf 'mode=no-mistakes\nbranch=fm/TKT-1-colors\npr=%s\n' "$URL" > "$dir/home/state/task-1.meta"
  printf '{"head_sha":"%s","pipeline_run":"run-1","repro_exit_code":0,"verify_exit_code":0}\n' "$HEAD" > "$dir/home/data/task-1/verify.json"
  hash=$(shasum -a 256 "$dir/home/data/task-1/verify.json" | awk '{print $1}')
  # shellcheck disable=SC2016 # The dollar-prefixed names belong to jq.
  jq -n --arg url "$URL" --arg head "$HEAD" --arg receipt "$dir/home/data/task-1/verify.json" --arg hash "$hash" '
    {schema:"fm-merge-gate.v1", task_id:"task-1", pr_url:$url, head_sha:$head,
     intake_class:"green", final_class:"green", stop:false, red_reasons:[],
     pipeline_run:"run-1", verify_head:$head, verify_receipt:$receipt, verify_sha256:$hash}
  ' > "$dir/home/data/bug-bot/handoff/merge/TKT-1.json"
  cat > "$dir/pr.json" <<JSON
{"state":"open","merged":false,"draft":false,"mergeable":true,"head":{"sha":"$HEAD","ref":"fm/TKT-1-colors"},"base":{"ref":"main","sha":"$BASE_HEAD"},"title":"Fix color (TKT-1)","body":"Closes TKT-1","changed_files":1,"additions":2,"deletions":1,"labels":[]}
JSON
  # shellcheck disable=SC2016 # $att is a jq variable.
  edit_json "$dir/pr.json" --arg att "$(attestation "$HEAD")" '.body += "\n\n" + $att'
  cat > "$dir/files.json" <<'JSON'
[{"filename":"ui/theme.css","status":"modified","additions":2,"deletions":1,"patch":"@@ -1 +1 @@\n-old\n+new"}]
JSON
  cat > "$dir/checks.json" <<JSON
{"total_count":2,"check_runs":[{"id":1,"name":"ci","head_sha":"$HEAD","status":"completed","conclusion":"success","app":{"id":42}},{"id":2,"name":"integration","head_sha":"$HEAD","status":"completed","conclusion":"success","app":{"id":42}}]}
JSON
  printf '[]\n' > "$dir/reviews.json"
  printf '[]\n' > "$dir/comments.json"
  printf '[]\n' > "$dir/inline.json"
  sqlite3 "$dir/nm/state.sqlite" "CREATE TABLE step_results (run_id TEXT, step_name TEXT, status TEXT, override_reason TEXT, skip_reason TEXT, approval_reason TEXT);
    INSERT INTO step_results (run_id, step_name, status) VALUES
    ('run-1','intent','completed'),('run-1','rebase','completed'),('run-1','review','completed'),
    ('run-1','test','completed'),('run-1','document','completed'),('run-1','lint','completed'),
    ('run-1','push','completed'),('run-1','pr','completed'),('run-1','ci','running'),
    ('run-2','review','completed');
    CREATE TABLE runs (id TEXT, status TEXT, branch TEXT, head_sha TEXT, pr_url TEXT, ci_ready_at INTEGER, last_pushed_at INTEGER, last_pushed_sha TEXT, review_approved_head_sha TEXT);
    INSERT INTO runs VALUES ('run-1','running','fm/TKT-1-colors','$HEAD','$URL',200,100,'$HEAD','$HEAD');"
  cat > "$dir/pipeline.toon" <<TOON
run:
  id: "run-1"
  branch: fm/TKT-1-colors
  status: running
  head_sha: $HEAD
  pr: "$URL"
  findings: 5 awaiting
  steps[9]{step,status,findings,duration_ms}:
    intent,completed,0,1
    rebase,completed,0,1
    review,completed,0,1
    test,completed,0,1
    document,completed,0,1
    lint,completed,0,1
    push,completed,0,1
    pr,completed,0,1
    ci,running,0,1
TOON
  printf '%s\n' "$dir"
}

attestation() {
  printf '<!-- no-mistakes-pipeline-attestation:v1 {"head_sha":"%s","steps":[{"step":"intent","status":"completed"},{"step":"rebase","status":"%s"},{"step":"review","status":"completed"},{"step":"test","status":"completed"},{"step":"document","status":"completed"},{"step":"lint","status":"completed"},{"step":"push","status":"completed"},{"step":"pr","status":"running"},{"step":"ci","status":"pending"}],"live_validation":{"verdict":"go","live":9,"total":9}} -->' "$1" "${2:-completed}"
}

run_gate() {
  local dir=$1 url=${2:-$URL}
  FM_TEST_CASE="$dir" FM_TEST_EXPECTED_HEAD="$HEAD" FM_TEST_EXPECTED_BASE="$BASE_HEAD" FM_TEST_REAL_JQ="$REAL_JQ" FM_TEST_REAL_SHASUM="$REAL_SHASUM" FM_TEST_REAL_GREP="$REAL_GREP" FM_TEST_REAL_SQLITE3="$REAL_SQLITE3" FM_HOME="$dir/home" NM_HOME="$dir/nm" PATH="$dir/fakebin:$PATH" \
    bash "$dir/bin/fm-merge-gate.sh" TKT-1 "$url" > "$dir/output" 2>&1
}

expect_refusal() {
  local dir=$1 reason=$2 want=${3:-} rc
  run_gate "$dir"
  rc=$?
  [ "$rc" -eq 1 ] || fail "$reason: expected refusal exit 1, got $rc: $(cat "$dir/output")"
  [ ! -e "$dir/merge-calls" ] || fail "$reason: merge tool was called"
  if [ "$(wc -l < "$dir/output")" -ne 1 ] || ! grep -q "^merge-gate: refused $want" "$dir/output"; then
    fail "$reason: expected one refusal line '$want': $(cat "$dir/output")"
  fi
}

edit_json() {
  local file=$1
  shift
  jq "$@" "$file" > "$file.tmp" && mv "$file.tmp" "$file"
}

edit_record() { edit_json "$1/home/data/bug-bot/handoff/merge/TKT-1.json" "$2"; }

test_absent_switch_refuses() {
  local dir; dir=$(make_case absent-switch)
  rm "$dir/home/data/bug-bot/handoff/automerge"
  expect_refusal "$dir" 'absent switch defaults off'
  pass "${FUNCNAME[0]}"
}

test_absent_config_refuses() {
  local dir; dir=$(make_case absent-config)
  rm "$dir/home/config/merge-gate.json"
  expect_refusal "$dir" 'absent private config'
  pass "${FUNCNAME[0]}"
}

test_snapshot_allocation_emits_one_refusal() {
  local dir; dir=$(make_case missing-temp-directory)
  TMPDIR="$dir/missing" expect_refusal "$dir" 'unavailable snapshot directory' 'merge-gate config snapshot unavailable'
  pass "${FUNCNAME[0]}"
}

test_clean_head_merges_once() {
  local dir; dir=$(make_case clean)
  run_gate "$dir" || fail "clean: $(cat "$dir/output")"
  [ "$(wc -l < "$dir/merge-calls")" -eq 1 ] || fail 'clean: expected one merge call'
  [ "$(cat "$dir/merge-argv")" = "$(printf '%s\n' task-1 "$URL" --expected-head "$HEAD")" ] || fail 'clean: merge helper arguments were not separate and pinned'
  [ "$(cat "$dir/merge-env")" = "$(printf '%s\n' main "$BASE_HEAD" run-1 fm/TKT-1-colors "$dir/home/data/task-1/verify.json" "$(shasum -a 256 "$dir/home/data/task-1/verify.json" | awk '{print $1}')")" ] || fail 'clean: helper did not receive bound base, run and receipt evidence'
  grep -q '^merge-gate: merged ' "$dir/output" || fail 'clean: missing merged verdict'
  pass "${FUNCNAME[0]}"
}

test_receipt_path_json_escaped() {
  local dir; dir=$(make_case 'receipt-quote"case')
  run_gate "$dir" || fail "quoted receipt path should be valid: $(cat "$dir/output")"
  [ "$(wc -l < "$dir/merge-calls")" -eq 1 ] || fail 'quoted receipt path did not reach merge helper once'
  pass "${FUNCNAME[0]}"
}

test_red_and_stop_refuse() {
  local dir; dir=$(make_case red)
  jq '.final_class="red"' "$dir/home/data/bug-bot/handoff/merge/TKT-1.json" > "$dir/tmp" && mv "$dir/tmp" "$dir/home/data/bug-bot/handoff/merge/TKT-1.json"
  expect_refusal "$dir" 'red class'
  dir=$(make_case stopped)
  jq '.stop=true' "$dir/home/data/bug-bot/handoff/merge/TKT-1.json" > "$dir/tmp" && mv "$dir/tmp" "$dir/home/data/bug-bot/handoff/merge/TKT-1.json"
  expect_refusal "$dir" 'stopped run'
  pass "${FUNCNAME[0]}"
}

test_red_path_and_rename_refuse() {
  local dir; dir=$(make_case red-path)
  jq '.[0].filename="apps/api/src/auth/session.ts"' "$dir/files.json" > "$dir/tmp" && mv "$dir/tmp" "$dir/files.json"
  expect_refusal "$dir" 'red path'
  dir=$(make_case renamed)
  jq '.[0].status="renamed" | .[0].previous_filename="apps/api/src/auth/session.ts"' "$dir/files.json" > "$dir/tmp" && mv "$dir/tmp" "$dir/files.json"
  expect_refusal "$dir" 'rename'
  pass "${FUNCNAME[0]}"
}

test_file_policy_uses_pinned_compare() {
  local dir; dir=$(make_case pinned-head-files)
  cat > "$dir/pinned-compare.json" <<JSON
{"status":"ahead","merge_base_commit":{"sha":"$BASE_HEAD"},"files":[{"filename":"ui/auth/session.css","status":"modified","additions":2,"deletions":1,"patch":"@@ -1 +1 @@\\n-old\\n+new"}]}
JSON
  expect_refusal "$dir" 'file policy uses pinned compare instead of mutable PR files' 'red path in diff'
  dir=$(make_case nonancestor-base)
  cat > "$dir/pinned-compare.json" <<JSON
{"status":"diverged","merge_base_commit":{"sha":"$HEAD"},"files":[{"filename":"ui/theme.css","status":"modified","additions":2,"deletions":1,"patch":"@@ -1 +1 @@\\n-old\\n+new"}]}
JSON
  expect_refusal "$dir" 'nonancestor base cannot authorize an exact-head diff' 'incomplete pinned comparison'
  dir=$(make_case incomplete-compare)
  printf '{"status":"ahead","merge_base_commit":{"sha":"%s"},"files":[]}\n' "$BASE_HEAD" > "$dir/pinned-compare.json"
  expect_refusal "$dir" 'pinned compare must contain every changed file' 'incomplete pinned comparison'
  pass "${FUNCNAME[0]}"
}

test_policy_tool_failures_refuse() {
  local dir; dir=$(make_case red-path-jq-error)
  cat > "$dir/fakebin/jq" <<'SH'
#!/usr/bin/env bash
case "$*" in *'red_paths[]'*) exit 2 ;; esac
exec "$FM_TEST_REAL_JQ" "$@"
SH
  chmod +x "$dir/fakebin/jq"
  expect_refusal "$dir" 'red-path evaluation error' 'red-path policy unreadable'

  dir=$(make_case required-check-jq-error)
  cat > "$dir/fakebin/jq" <<'SH'
#!/usr/bin/env bash
case "$*" in *'.checks[]'*) printf 'ci\n'; exit 2 ;; esac
exec "$FM_TEST_REAL_JQ" "$@"
SH
  chmod +x "$dir/fakebin/jq"
  expect_refusal "$dir" 'partial required-check enumeration' 'required checks unreadable'

  dir=$(make_case sql-grep-error)
  cat > "$dir/fakebin/grep" <<'SH'
#!/usr/bin/env bash
case " $* " in *' -Ei '*) exit 2 ;; esac
exec "$FM_TEST_REAL_GREP" "$@"
SH
  chmod +x "$dir/fakebin/grep"
  expect_refusal "$dir" 'SQL scan error' 'deletion SQL scan failed'
  pass "${FUNCNAME[0]}"
}

test_filename_control_character_refuses() {
  local dir; dir=$(make_case filename-trailing-newline)
  edit_json "$dir/files.json" '.[0].filename="ui/theme.css\n"'
  expect_refusal "$dir" 'filename ending in newline' 'unsafe changed path'
  pass "${FUNCNAME[0]}"
}

test_live_base_tip_stays_bound() {
  local dir; dir=$(make_case live-base-matches)
  run_gate "$dir" || fail "matching live base tip should pass: $(cat "$dir/output")"
  dir=$(make_case live-base-advanced)
  printf '%s\n' "$OTHER_HEAD" > "$dir/base-tip"
  expect_refusal "$dir" 'advanced live base tip' 'base moved, rebase and re-validate'
  dir=$(make_case live-base-moves-during-gate)
  printf 'base-tip\n' > "$dir/race-late"
  expect_refusal "$dir" 'live base tip moving during gate' 'base moved, rebase and re-validate'
  pass "${FUNCNAME[0]}"
}

test_low_yellow_boundaries() {
  local dir; dir=$(make_case low-yellow)
  jq '.intake_class="yellow" | .final_class="yellow"' "$dir/home/data/bug-bot/handoff/merge/TKT-1.json" > "$dir/tmp" && mv "$dir/tmp" "$dir/home/data/bug-bot/handoff/merge/TKT-1.json"
  printf 'green,yellow\n' > "$dir/home/data/bug-bot/handoff/automerge"
  run_gate "$dir" || fail "low yellow: $(cat "$dir/output")"
  rm "$dir/merge-calls"
  jq '.additions=101' "$dir/pr.json" > "$dir/tmp" && mv "$dir/tmp" "$dir/pr.json"
  expect_refusal "$dir" 'yellow over 100 lines'
  pass "${FUNCNAME[0]}"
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
  pass "${FUNCNAME[0]}"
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
  pass "${FUNCNAME[0]}"
}

test_checks_and_attestation_refuse() {
  local dir hash; dir=$(make_case failed-check)
  jq '.check_runs[0].conclusion="failure"' "$dir/checks.json" > "$dir/tmp" && mv "$dir/tmp" "$dir/checks.json"
  expect_refusal "$dir" 'failed required check'
  dir=$(make_case wrong-app)
  jq '.check_runs[0].app.id=999' "$dir/checks.json" > "$dir/tmp" && mv "$dir/tmp" "$dir/checks.json"
  expect_refusal "$dir" 'wrong check producer'
  dir=$(make_case missing-attestation)
  edit_json "$dir/pr.json" '.body="Closes TKT-1"'
  expect_refusal "$dir" 'missing pipeline attestation' 'PR head, shape, or hold failed'
  local body
  for body in "$(attestation bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb)" "$(attestation "$HEAD" skipped)" \
    "$(attestation "$HEAD")"$'\n'"$(attestation "$HEAD")" \
    "$(attestation "$HEAD" | sed 's/"step":"test","status":"completed"/"step":"test","status":"completed","override_reason":"flaky"/')" \
    "$(attestation "$HEAD" | sed 's/{"step":"lint","status":"completed"},//')"; do
    dir=$(make_case "attestation-$(printf '%s' "$body" | cksum | awk '{print $1}')")
    # shellcheck disable=SC2016 # $b is a jq variable.
    edit_json "$dir/pr.json" --arg b "Closes TKT-1"$'\n\n'"$body" '.body=$b'
    expect_refusal "$dir" "bad attestation: ${body:60:60}" 'PR head, shape, or hold failed'
  done
  dir=$(make_case edited-receipt)
  printf 'tampered\n' >> "$dir/home/data/task-1/verify.json"
  expect_refusal "$dir" 'edited verify receipt'
  dir=$(make_case multiple-verify-objects)
  edit_json "$dir/home/data/task-1/verify.json" '.repro_exit_code=1'
  printf '{"head_sha":"%s","pipeline_run":"run-1","repro_exit_code":0,"verify_exit_code":0}\n' "$HEAD" >> "$dir/home/data/task-1/verify.json"
  hash=$(shasum -a 256 "$dir/home/data/task-1/verify.json" | awk '{print $1}')
  edit_record "$dir" ".verify_sha256=\"$hash\""
  expect_refusal "$dir" 'multiple verification receipt objects' 'verify receipt failed or stale'
  dir=$(make_case receipt-changes-during-gate)
  touch "$dir/change-receipt-at-pr-read"
  expect_refusal "$dir" 'receipt changes after verification' 'verify receipt changed before merge'
  pass "${FUNCNAME[0]}"
}

test_receipt_hash_and_validation_use_same_bytes() {
  local dir hash; dir=$(make_case receipt-hash-race)
  edit_json "$dir/home/data/task-1/verify.json" '.repro_exit_code=1'
  hash=$(shasum -a 256 "$dir/home/data/task-1/verify.json" | awk '{print $1}')
  edit_record "$dir" ".verify_sha256=\"$hash\""
  cat > "$dir/fakebin/shasum" <<'SH'
#!/usr/bin/env bash
"$FM_TEST_REAL_SHASUM" "$@"
if [ -e "$FM_TEST_CASE/replace-receipt-after-hash" ]; then
  for arg in "$@"; do
    case "${arg##*/}" in
      fm-merge-verify.*)
        printf '{"head_sha":"%s","pipeline_run":"run-1","repro_exit_code":0,"verify_exit_code":0}\n' "$FM_TEST_EXPECTED_HEAD" > "$FM_TEST_CASE/home/data/task-1/verify.json"
        rm "$FM_TEST_CASE/replace-receipt-after-hash"
        break ;;
    esac
  done
fi
SH
  chmod +x "$dir/fakebin/shasum"
  touch "$dir/replace-receipt-after-hash"
  expect_refusal "$dir" 'receipt hash race cannot validate replacement' 'verify receipt failed or stale'
  [ ! -e "$dir/replace-receipt-after-hash" ] || fail 'receipt hash race did not replace the live file'
  pass "${FUNCNAME[0]}"
}

test_record_hash_and_validation_use_same_bytes() {
  local dir; dir=$(make_case record-hash-race)
  edit_record "$dir" '.stop=true'
  cp "$dir/home/data/bug-bot/handoff/merge/TKT-1.json" "$dir/stopped-record.json"
  jq '.stop=false' "$dir/stopped-record.json" > "$dir/eligible-record.json"
  cat > "$dir/fakebin/shasum" <<'SH'
#!/usr/bin/env bash
"$FM_TEST_REAL_SHASUM" "$@"
if [ -e "$FM_TEST_CASE/replace-record-after-hash" ]; then
  for arg in "$@"; do
    case "${arg##*/}" in
      TKT-1.json | fm-merge-record.*)
        cp "$FM_TEST_CASE/eligible-record.json" "$FM_TEST_CASE/home/data/bug-bot/handoff/merge/TKT-1.json"
        rm "$FM_TEST_CASE/replace-record-after-hash"
        break ;;
    esac
  done
fi
SH
  chmod +x "$dir/fakebin/shasum"
  touch "$dir/replace-record-after-hash" "$dir/restore-record-at-pr-read"
  expect_refusal "$dir" 'record hash race cannot validate replacement' 'stopped run'
  [ ! -e "$dir/replace-record-after-hash" ] || fail 'record hash race did not replace the live file'
  pass "${FUNCNAME[0]}"
}

test_receipt_parent_symlink_refuses() {
  local dir; dir=$(make_case receipt-parent-symlink)
  mkdir -p "$dir/outside"
  cp "$dir/home/data/task-1/verify.json" "$dir/outside/verify.json"
  ln -s "$dir/outside" "$dir/home/data/task-1/out"
  # shellcheck disable=SC2016 # $p is a jq variable.
  edit_json "$dir/home/data/bug-bot/handoff/merge/TKT-1.json" --arg p "$dir/home/data/task-1/out/verify.json" '.verify_receipt=$p'
  expect_refusal "$dir" 'receipt parent symlink escapes task data' 'verify receipt outside task data'
  pass "${FUNCNAME[0]}"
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
  dir=$(make_case plusplus-sql)
  jq '.[0].patch="@@ -1 +1 @@\n+++retries; await db.query(\"DELETE FROM sessions\")"' "$dir/files.json" > "$dir/tmp" && mv "$dir/tmp" "$dir/files.json"
  expect_refusal "$dir" 'deletion SQL on added line starting with ++' 'deletion SQL in diff'
  dir=$(make_case large-added-text-sql)
  jq '.[0].patch="@@ -1 +1,2 @@\n+await db.query(\"DELETE FROM sessions\")\n+const svg = \"" + ("M0 0L1 1" * 10000) + "\";"' "$dir/files.json" > "$dir/tmp" && mv "$dir/tmp" "$dir/files.json"
  expect_refusal "$dir" 'deletion SQL before more than 64KB of added text' 'deletion SQL in diff'
  dir=$(make_case truncate-table-sql)
  jq '.[0].patch="@@ -1 +1 @@\n+TRUNCATE TABLE users;"' "$dir/files.json" > "$dir/tmp" && mv "$dir/tmp" "$dir/files.json"
  expect_refusal "$dir" 'TRUNCATE TABLE' 'deletion SQL in diff'
  dir=$(make_case tailwind-apply-truncate)
  edit_json "$dir/files.json" '.[0].patch="@@ -1 +1 @@\n+@apply truncate font-bold;"'
  expect_refusal "$dir" '@apply truncate utility list' 'deletion SQL in diff'
  dir=$(make_case drop-table-sql)
  jq '.[0].patch="@@ -1 +1 @@\n+DROP TABLE users;"' "$dir/files.json" > "$dir/tmp" && mv "$dir/tmp" "$dir/files.json"
  expect_refusal "$dir" 'DROP TABLE' 'deletion SQL in diff'
  dir=$(make_case drop-materialized-view)
  edit_json "$dir/files.json" '.[0].patch="@@ -1 +1 @@\n+DROP MATERIALIZED VIEW old_users;"'
  expect_refusal "$dir" 'DROP MATERIALIZED VIEW' 'deletion SQL in diff'
  dir=$(make_case commented-drop-materialized-view)
  edit_json "$dir/files.json" '.[0].patch="@@ -1 +1 @@\n+DROP/*reason*/MATERIALIZED/*reason*/VIEW old_users;"'
  expect_refusal "$dir" 'comment-separated DROP MATERIALIZED VIEW' 'deletion SQL in diff'
  dir=$(make_case commented-drop-table)
  edit_json "$dir/files.json" '.[0].patch="@@ -1 +1 @@\n+DROP/*reason*/TABLE users;"'
  expect_refusal "$dir" 'DROP block comment TABLE' 'deletion SQL in diff'
  dir=$(make_case commented-truncate-table)
  edit_json "$dir/files.json" '.[0].patch="@@ -1 +1 @@\n+TRUNCATE/*reason*/TABLE users;"'
  expect_refusal "$dir" 'TRUNCATE block comment TABLE' 'deletion SQL in diff'
  dir=$(make_case drop-column-sql)
  jq '.[0].patch="@@ -1 +1 @@\n+await db.query(\"ALTER TABLE users DROP COLUMN email\")"' "$dir/files.json" > "$dir/tmp" && mv "$dir/tmp" "$dir/files.json"
  expect_refusal "$dir" 'ALTER TABLE DROP COLUMN' 'deletion SQL in diff'
  dir=$(make_case drop-column-no-keyword)
  edit_json "$dir/files.json" '.[0].patch="@@ -1 +1 @@\n+ALTER TABLE users DROP email;"'
  expect_refusal "$dir" 'ALTER TABLE DROP without COLUMN' 'deletion SQL in diff'
  dir=$(make_case lowercase-spaced-sql)
  jq '.[0].patch="@@ -1 +1 @@\n+await db.query(\"delete   from\tsessions where id = 1\")"' "$dir/files.json" > "$dir/tmp" && mv "$dir/tmp" "$dir/files.json"
  expect_refusal "$dir" 'lowercase multi-space DELETE FROM' 'deletion SQL in diff'
  dir=$(make_case unknown-code)
  jq '.[0].filename="apps/api/apps/api/src/notes/notes.controller.ts"' "$dir/files.json" > "$dir/tmp" && mv "$dir/tmp" "$dir/files.json"
  expect_refusal "$dir" 'unlisted code path'
  dir=$(make_case commented-delete-from)
  edit_json "$dir/files.json" '.[0].patch="@@ -1 +1 @@\n+await db.query(\"DELETE/*reason*/FROM users\")"'
  expect_refusal "$dir" 'DELETE block comment FROM' 'deletion SQL in diff'
  pass "${FUNCNAME[0]}"
}

test_non_sql_frontend_code_is_allowed() {
  local dir name
  for name in css-drop-shadow tailwind-truncate delete-then-array-from import-from; do
    dir=$(make_case "$name")
    case "$name" in
      css-drop-shadow) jq '.[0].patch="@@ -1 +1 @@\n+filter: drop-shadow(0 1px 2px #000);"' ;;
      tailwind-truncate) jq '.[0].patch="@@ -1 +1 @@\n+<div className=\"truncate\">{title}</div>"' ;;
      delete-then-array-from) jq '.[0].patch="@@ -1 +1,2 @@\n+await api.deleteGroup(id);\n+const ids = Array.from(set);"' ;;
      import-from) jq '.[0].patch="@@ -1 +1,2 @@\n+// delete stale rows on save\n+import { truncate } from \"./text\";"' ;;
    esac < "$dir/files.json" > "$dir/tmp" && mv "$dir/tmp" "$dir/files.json"
    run_gate "$dir" || fail "$name should pass: $(cat "$dir/output")"
    [ "$(wc -l < "$dir/merge-calls")" -eq 1 ] || fail "$name did not reach the merge helper once"
  done
  pass "${FUNCNAME[0]}"
}

test_switch_contents_refuse() {
  local dir; dir=$(make_case switch-off)
  printf 'off\n' > "$dir/home/data/bug-bot/handoff/automerge"
  expect_refusal "$dir" 'explicit off switch' 'automerge off'
  dir=$(make_case switch-invalid)
  printf 'green yellow\n' > "$dir/home/data/bug-bot/handoff/automerge"
  expect_refusal "$dir" 'invalid switch contents' 'invalid automerge switch'
  dir=$(make_case switch-trailing)
  printf 'green\n\n' > "$dir/home/data/bug-bot/handoff/automerge"
  expect_refusal "$dir" 'switch with extra bytes' 'invalid automerge switch'
  dir=$(make_case switch-nul)
  printf 'green\0' > "$dir/home/data/bug-bot/handoff/automerge"
  expect_refusal "$dir" 'switch with NUL byte' 'invalid automerge switch'
  dir=$(make_case switch-allowed-without-newline)
  printf green > "$dir/home/data/bug-bot/handoff/automerge"
  run_gate "$dir" || fail "switch without newline should pass: $(cat "$dir/output")"
  pass "${FUNCNAME[0]}"
}

test_changed_file_enumeration_failure_refuses() {
  local dir; dir=$(make_case partial-enumeration)
  edit_json "$dir/pr.json" '.changed_files=2'
  edit_json "$dir/files.json" '. += [.[0] | .filename="ui/second.css"]'
  cat > "$dir/fakebin/jq" <<'SH'
#!/usr/bin/env bash
if [ "${*: -1}" = '.[] | @base64' ]; then
  "$FM_TEST_REAL_JQ" "$@" | head -n 1
  exit 1
fi
exec "$FM_TEST_REAL_JQ" "$@"
SH
  chmod +x "$dir/fakebin/jq"
  expect_refusal "$dir" 'partial file enumeration' 'pinned comparison files unreadable'
  pass "${FUNCNAME[0]}"
}

test_graphql_string_variables() {
  local dir rc url=https://github.com/example/true/pull/7
  dir=$(make_case graphql-string-repo)
  edit_json "$dir/home/config/merge-gate.json" '.repository="example/true"'
  edit_record "$dir" ".pr_url=\"$url\""
  printf 'mode=no-mistakes\nbranch=fm/TKT-1-colors\npr=%s\n' "$url" > "$dir/home/state/task-1.meta"
  sed "s@${URL}@${url}@" "$dir/pipeline.toon" > "$dir/tmp" && mv "$dir/tmp" "$dir/pipeline.toon"
  sqlite3 "$dir/nm/state.sqlite" "UPDATE runs SET pr_url='$url' WHERE id='run-1'"
  touch "$dir/merge-queued" "$dir/require-graphql-string-variables"
  run_gate "$dir" "$url"
  rc=$?
  [ "$rc" -eq 3 ] || fail "GraphQL owner/repo must be string variables: exit=$rc output=$(cat "$dir/output")"
  pass "${FUNCNAME[0]}"
}

test_record_class_and_evidence_refuse() {
  local dir; dir=$(make_case red-intake)
  edit_record "$dir" '.intake_class="red"'
  expect_refusal "$dir" 'red intake class' 'red intake class'
  dir=$(make_case red-reason)
  edit_record "$dir" '.red_reasons=["touches billing"]'
  expect_refusal "$dir" 'recorded red reason' 'red reason recorded'
  dir=$(make_case yellow-green-switch)
  edit_record "$dir" '.intake_class="yellow" | .final_class="yellow"'
  expect_refusal "$dir" 'yellow under green-only switch' 'yellow not enabled'
  dir=$(make_case intake-yellow-green-switch)
  edit_record "$dir" '.intake_class="yellow"'
  expect_refusal "$dir" 'yellow intake under green-only switch' 'yellow not enabled'
  dir=$(make_case intake-yellow-size)
  edit_record "$dir" '.intake_class="yellow"'
  printf 'green,yellow\n' > "$dir/home/data/bug-bot/handoff/automerge"
  edit_json "$dir/pr.json" '.additions=101'
  expect_refusal "$dir" 'yellow intake uses LOW-yellow limits' 'LOW yellow size limit exceeded'
  dir=$(make_case yellow-files)
  edit_record "$dir" '.final_class="yellow"'
  printf 'green,yellow\n' > "$dir/home/data/bug-bot/handoff/automerge"
  edit_json "$dir/pr.json" '.changed_files=4'
  expect_refusal "$dir" 'yellow over 3 files' 'LOW yellow size limit exceeded'
  dir=$(make_case verify-head)
  edit_record "$dir" '.verify_head="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"'
  expect_refusal "$dir" 'verification at another head' 'verification at another head'
  pass "${FUNCNAME[0]}"
}

test_pr_shape_and_size_refuse() {
  local dir; dir=$(make_case green-lines)
  edit_json "$dir/pr.json" '.additions=400'
  expect_refusal "$dir" 'green over 400 lines' 'green size limit exceeded'
  dir=$(make_case green-files)
  edit_json "$dir/pr.json" '.changed_files=11'
  expect_refusal "$dir" 'green over 10 files' 'PR head, shape, or hold failed'
  local filter
  for filter in '.mergeable=false' '.base.ref="develop"' '.head.ref="fm/other-colors"' \
    '.title="Fix color"' '.body|=sub("Closes TKT-1"; "")' '.labels=[{"name":"On Hold"}]' '.labels=[{"name":"HOLD"}]'; do
    dir=$(make_case "shape-$(printf '%s' "$filter" | tr -c 'A-Za-z0-9' '-')")
    edit_json "$dir/pr.json" "$filter"
    expect_refusal "$dir" "PR shape $filter" 'PR head, shape, or hold failed'
  done
  pass "${FUNCNAME[0]}"
}

test_required_checks_refuse() {
  local dir; dir=$(make_case missing-check)
  edit_json "$dir/checks.json" '.check_runs=[.check_runs[0]] | .total_count=1'
  expect_refusal "$dir" 'missing required check' 'required check integration not green at head'
  dir=$(make_case failed-second-check)
  edit_json "$dir/checks.json" '.check_runs[1].conclusion="failure"'
  expect_refusal "$dir" 'failed second required check' 'required check integration not green at head'
  dir=$(make_case check-other-head)
  edit_json "$dir/checks.json" '.check_runs[1].head_sha="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"'
  expect_refusal "$dir" 'required check at another head' 'required check integration not green at head'
  pass "${FUNCNAME[0]}"
}

test_pipeline_state_refuses() {
  local dir; dir=$(make_case pipeline-head)
  sed "s/^  head_sha: $HEAD\$/  head_sha: bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb/" "$dir/pipeline.toon" > "$dir/tmp" && mv "$dir/tmp" "$dir/pipeline.toon"
  expect_refusal "$dir" 'pipeline at another head' 'pipeline at another head'
  dir=$(make_case pipeline-branch)
  sed 's@^  branch: fm/TKT-1-colors$@  branch: fm/TKT-2-other@' "$dir/pipeline.toon" > "$dir/tmp" && mv "$dir/tmp" "$dir/pipeline.toon"
  expect_refusal "$dir" 'pipeline on another branch' 'pipeline bound to another task branch'
  dir=$(make_case pipeline-not-ready)
  sqlite3 "$dir/nm/state.sqlite" "UPDATE runs SET ci_ready_at=NULL WHERE id='run-1'"
  expect_refusal "$dir" 'active monitor without CI readiness' 'pipeline not CI-ready at head'
  dir=$(make_case pipeline-post-merge)
  sed 's/^  status: running$/  status: completed/' "$dir/pipeline.toon" > "$dir/tmp" && mv "$dir/tmp" "$dir/pipeline.toon"
  expect_refusal "$dir" 'terminal run is not an active pre-merge monitor' 'pipeline not in CI-ready monitor'
  local sql
  for sql in "UPDATE step_results SET status='skipped' WHERE step_name='lint'" \
    "UPDATE step_results SET status='awaiting_approval' WHERE run_id='run-1' AND step_name='review'" \
    "UPDATE step_results SET status='failed' WHERE run_id='run-1' AND step_name='ci'" \
    "DELETE FROM step_results WHERE step_name='ci'" \
    "DELETE FROM step_results WHERE run_id='run-1' AND step_name='document'" \
    "UPDATE step_results SET override_reason='tests flaked' WHERE run_id='run-1' AND step_name='test'" \
    "UPDATE step_results SET skip_reason='no lint' WHERE run_id='run-1' AND step_name='lint'" \
    "UPDATE step_results SET approval_reason='approved failing test' WHERE run_id='run-1' AND step_name='test'" \
    "DELETE FROM step_results WHERE run_id='run-1'"; do
    dir=$(make_case "steps-$(printf '%s' "$sql" | cksum | awk '{print $1}')")
    sqlite3 "$dir/nm/state.sqlite" "$sql"
    expect_refusal "$dir" "step records: $sql" 'pipeline steps incomplete or waived'
  done
  dir=$(make_case steps-db-missing)
  rm "$dir/nm/state.sqlite"
  expect_refusal "$dir" 'missing step records' 'no-mistakes step records unreadable'
  dir=$(make_case review-unconfigured)
  touch "$dir/review-unconfigured"
  expect_refusal "$dir" 'merge review not configured' 'merge review not configured'
  pass "${FUNCNAME[0]}"
}

test_ci_readiness_binding_refuses() {
  local dir sql label
  for label in ready-before-push wrong-pushed-head wrong-approved-head wrong-run-pr wrong-run-branch wrong-run-head inactive-run; do
    dir=$(make_case "readiness-$label")
    case "$label" in
      ready-before-push) sql="UPDATE runs SET ci_ready_at=99" ;;
      wrong-pushed-head) sql="UPDATE runs SET last_pushed_sha='$OTHER_HEAD'" ;;
      wrong-approved-head) sql="UPDATE runs SET review_approved_head_sha='$OTHER_HEAD'" ;;
      wrong-run-pr) sql="UPDATE runs SET pr_url='https://github.com/other/repo/pull/7'" ;;
      wrong-run-branch) sql="UPDATE runs SET branch='fm/TKT-2-other'" ;;
      wrong-run-head) sql="UPDATE runs SET head_sha='$OTHER_HEAD'" ;;
      inactive-run) sql="UPDATE runs SET status='failed'" ;;
    esac
    sqlite3 "$dir/nm/state.sqlite" "$sql"
    expect_refusal "$dir" "$label" 'pipeline not CI-ready at head'
  done
  dir=$(make_case old-ci-readiness-schema)
  sqlite3 "$dir/nm/state.sqlite" 'CREATE TABLE runs_old AS SELECT id,status,branch,head_sha,pr_url,last_pushed_at,last_pushed_sha,review_approved_head_sha FROM runs;
    DROP TABLE runs;
    ALTER TABLE runs_old RENAME TO runs;'
  expect_refusal "$dir" 'old no-mistakes schema lacks CI readiness field' 'no-mistakes v1.84.0+ CI readiness capability required'
  pass "${FUNCNAME[0]}"
}

test_sqlite_output_is_headerless() {
  local dir; dir=$(make_case sqlite-user-profile)
  mkdir -p "$dir/sqlite-home"
  printf '.headers on\n.mode csv\n.separator ;\n' > "$dir/sqlite-home/.sqliterc"
  cat > "$dir/fakebin/sqlite3" <<'SH'
#!/usr/bin/env bash
case " $* " in
  *' -init /dev/null '*) ;;
  *) case "$*" in *'SELECT count('* ) printf 'count(*)\n' ;; esac ;;
esac
exec "$FM_TEST_REAL_SQLITE3" "$@"
SH
  chmod +x "$dir/fakebin/sqlite3"
  HOME="$dir/sqlite-home" run_gate "$dir" || fail "SQLite user profile changed eligibility: $(cat "$dir/output")"
  pass "${FUNCNAME[0]}"
}

test_no_mistakes_approval_reason_schema_floor() {
  local dir; dir=$(make_case current-nm-schema)
  run_gate "$dir" || fail "current no-mistakes schema should pass: $(cat "$dir/output")"
  dir=$(make_case old-nm-schema)
  sqlite3 "$dir/nm/state.sqlite" 'CREATE TABLE step_results_old AS SELECT run_id, step_name, status, override_reason, skip_reason FROM step_results;
    DROP TABLE step_results;
    ALTER TABLE step_results_old RENAME TO step_results;'
  expect_refusal "$dir" 'old no-mistakes schema lacks approval_reason' 'no-mistakes v1.84.0+ approval_reason capability required'
  pass "${FUNCNAME[0]}"
}

test_pipeline_toon_scalar_quoting() {
  local dir; dir=$(make_case pipeline-unquoted-id)
  sed 's/^  id: "run-1"$/  id: run-1/' "$dir/pipeline.toon" > "$dir/tmp" && mv "$dir/tmp" "$dir/pipeline.toon"
  run_gate "$dir" || fail "unquoted run ID should pass: $(cat "$dir/output")"
  dir=$(make_case pipeline-quoted-head)
  sed "s/^  head_sha: $HEAD\$/  head_sha: \"$HEAD\"/" "$dir/pipeline.toon" > "$dir/tmp" && mv "$dir/tmp" "$dir/pipeline.toon"
  run_gate "$dir" || fail "quoted head SHA should pass: $(cat "$dir/output")"
  pass "${FUNCNAME[0]}"
}

test_hold_comment_variants_refuse() {
  local dir body i=0
  for body in 'Hold.' 'HOLD!' 'hold: waiting on QA' '/hold' 'Please hold' 'Putting this on hold'; do
    i=$((i + 1))
    dir=$(make_case "hold-comment-$i")
    jq -n --arg body "$body" '[{"body":$body,"user":{"type":"User"}}]' > "$dir/comments.json"
    expect_refusal "$dir" "hold comment '$body'" 'human review or hold veto'
  done
  dir=$(make_case review-body-hold)
  printf '[{"state":"COMMENTED","body":"Hold, waiting on QA","user":{"type":"User"}}]\n' > "$dir/reviews.json"
  expect_refusal "$dir" 'hold in human review body' 'human review or hold veto'
  dir=$(make_case approved-review-hold)
  printf '[{"state":"APPROVED","body":"LGTM but hold until Friday","user":{"type":"User"}}]\n' > "$dir/reviews.json"
  expect_refusal "$dir" 'hold in approved review body' 'human review or hold veto'
  dir=$(make_case inline-hold)
  printf '[{"body":"please HOLD this line","user":{"type":"User"}}]\n' > "$dir/inline.json"
  expect_refusal "$dir" 'hold in inline review comment' 'human review or hold veto'
  dir=$(make_case bot-hold)
  printf '[{"state":"COMMENTED","body":"hold","user":{"type":"Bot"}}]\n' > "$dir/reviews.json"
  printf '[{"body":"hold","user":{"type":"Bot"}}]\n' > "$dir/inline.json"
  printf '[{"body":"hold","user":{"type":"Bot"}},{"body":"holding pattern is fine","user":{"type":"User"}}]\n' > "$dir/comments.json"
  run_gate "$dir" || fail "bot hold and non-word hold: $(cat "$dir/output")"
  pass "${FUNCNAME[0]}"
}

test_red_path_case_insensitive() {
  local dir; dir=$(make_case upper-red-regex)
  edit_json "$dir/home/config/merge-gate.json" '.red_paths=["Stripe"] | .allowed_paths=["^ui/"]'
  edit_json "$dir/files.json" '.[0].filename="ui/stripe/button.css"'
  expect_refusal "$dir" 'uppercase red regex matches lowercase path' 'red path in diff'
  dir=$(make_case upper-red-path)
  edit_json "$dir/home/config/merge-gate.json" '.allowed_paths=["^ui/"]'
  edit_json "$dir/files.json" '.[0].filename="ui/Billing/button.css"'
  expect_refusal "$dir" 'lowercase red regex matches uppercase path' 'red path in diff'
  pass "${FUNCNAME[0]}"
}

test_mid_gate_changes_refuse() {
  local dir; dir=$(make_case mid-config)
  touch "$dir/race-config"
  expect_refusal "$dir" 'config changed during gate' 'merge-gate config changed during gate'
  dir=$(make_case mid-record)
  touch "$dir/race-record"
  expect_refusal "$dir" 'record changed during gate' 'merge record changed during gate'
  dir=$(make_case mid-vanish)
  touch "$dir/race-vanish"
  expect_refusal "$dir" 'config vanished during gate' 'merge-gate config changed during gate'
  dir=$(make_case late-off-final)
  echo off > "$dir/race-late"
  expect_refusal "$dir" 'switch off before merge' 'automerge off'
  dir=$(make_case late-config)
  echo config > "$dir/race-late"
  expect_refusal "$dir" 'config changed before merge' 'merge-gate config changed before merge'
  dir=$(make_case late-record)
  echo record > "$dir/race-late"
  expect_refusal "$dir" 'record changed before merge' 'merge record changed before merge'
  dir=$(make_case late-pipeline-abort)
  touch "$dir/race-pipeline-abort"
  expect_refusal "$dir" 'CI monitor aborted before merge' 'pipeline not CI-ready at head'
  dir=$(make_case late-check-neutral)
  touch "$dir/race-check-neutral"
  expect_refusal "$dir" 'required check rerun becomes neutral' 'required check integration not green at head'
  dir=$(make_case late-review-block)
  touch "$dir/race-review-block"
  expect_refusal "$dir" 'merge-review verdict becomes blocked' 'merge review not approved'
  dir=$(make_case late-check-hold)
  touch "$dir/race-check-hold"
  expect_refusal "$dir" 'human hold posted during late check read' 'final human review or hold veto'
  pass "${FUNCNAME[0]}"
}

test_config_replaced_after_validation_refuses() {
  local dir; dir=$(make_case config-after-validation)
  cat > "$dir/fakebin/jq" <<'SH'
#!/usr/bin/env bash
"$FM_TEST_REAL_JQ" "$@"
rc=$?
if [ -e "$FM_TEST_CASE/change-config-after-jq" ]; then
  rm "$FM_TEST_CASE/change-config-after-jq"
  "$FM_TEST_REAL_JQ" '.green_max_lines=1000' "$FM_TEST_CASE/home/config/merge-gate.json" > "$FM_TEST_CASE/config.tmp"
  mv "$FM_TEST_CASE/config.tmp" "$FM_TEST_CASE/home/config/merge-gate.json"
fi
exit "$rc"
SH
  chmod +x "$dir/fakebin/jq"
  touch "$dir/change-config-after-jq"
  expect_refusal "$dir" 'config replaced after validation' 'merge-gate config changed during gate'
  pass "${FUNCNAME[0]}"
}

test_queued_merge_is_not_landed() {
  local dir rc; dir=$(make_case merge-queued)
  touch "$dir/merge-queued"
  run_gate "$dir"
  rc=$?
  expect_code 3 "$rc" 'queued: gate must return a distinct queued exit code'
  [ "$(cat "$dir/output")" = "merge-gate: queued $URL head=$HEAD" ] || fail "queued: $(cat "$dir/output")"
  dir=$(make_case queued-then-cancelled)
  touch "$dir/merge-queued" "$dir/queue-live-false"
  run_gate "$dir"
  rc=$?
  expect_code 1 "$rc" 'cancelled queue must not remain queued'
  [ "$(cat "$dir/output")" = 'merge-gate: refused merge queue not confirmed' ] || fail "cancelled queue: $(cat "$dir/output")"
  dir=$(make_case queued-then-landed)
  touch "$dir/merge-queued" "$dir/queue-live-merged"
  run_gate "$dir" || fail "queue landed before readback: $(cat "$dir/output")"
  [ "$(cat "$dir/output")" = "merge-gate: merged $URL head=$HEAD" ] || fail "queue landed verdict: $(cat "$dir/output")"
  pass "${FUNCNAME[0]}"
}

test_lowercase_branch_matches_ticket() {
  local dir; dir=$(make_case lowercase-branch)
  edit_json "$dir/pr.json" '.head.ref="fm/tkt-1-fix"'
  printf 'mode=no-mistakes\nbranch=fm/tkt-1-fix\npr=%s\n' "$URL" > "$dir/home/state/task-1.meta"
  sed 's@^  branch: fm/TKT-1-colors$@  branch: fm/tkt-1-fix@' "$dir/pipeline.toon" > "$dir/tmp" && mv "$dir/tmp" "$dir/pipeline.toon"
  sqlite3 "$dir/nm/state.sqlite" "UPDATE runs SET branch='fm/tkt-1-fix' WHERE id='run-1'"
  run_gate "$dir" || fail "lowercase branch: $(cat "$dir/output")"
  grep -q '^merge-gate: merged ' "$dir/output" || fail 'lowercase branch: missing merged verdict'
  pass "${FUNCNAME[0]}"
}

test_review_blocks_and_missing_patch_refuse() {
  local dir; dir=$(make_case review-approved-with-block)
  touch "$dir/review-blocks"
  expect_refusal "$dir" 'approved line naming a blocker' 'merge review verdict not approved'
  dir=$(make_case missing-patch)
  edit_json "$dir/files.json" 'del(.[0].patch)'
  expect_refusal "$dir" 'binary or patchless change' 'missing textual diff'
  pass "${FUNCNAME[0]}"
}

test_failed_merge_command_reads_back() {
  local dir rc; dir=$(make_case merge-failed-merged)
  touch "$dir/merge-failed-merged"
  run_gate "$dir" || fail "failed exit then MERGED: $(cat "$dir/output")"
  [ "$(cat "$dir/output")" = "merge-gate: merged $URL head=$HEAD" ] || fail "failed exit then MERGED: $(cat "$dir/output")"
  dir=$(make_case merge-failed)
  touch "$dir/merge-failed"
  run_gate "$dir"
  rc=$?
  expect_code 1 "$rc" 'failed merge must refuse'
  [ "$(cat "$dir/output")" = 'merge-gate: refused pinned merge command failed' ] || fail "failed merge: $(cat "$dir/output")"
  pass "${FUNCNAME[0]}"
}

test_failed_merge_without_helper_marker_reads_back() {
  local dir; dir=$(make_case merge-failed-after-landing)
  touch "$dir/merge-failed-after-landing"
  run_gate "$dir" || fail "failed helper read after landing: $(cat "$dir/output")"
  [ "$(cat "$dir/output")" = "merge-gate: merged $URL head=$HEAD" ] || fail "failed helper read after landing: $(cat "$dir/output")"
  pass "${FUNCNAME[0]}"
}

test_failed_merge_on_replaced_head_refuses() {
  local dir; dir=$(make_case failed-merge-other-head)
  touch "$dir/merge-failed-merged" "$dir/merge-failed-other-head"
  if run_gate "$dir"; then fail 'failed merge at a replacement head was reported as our merge'; fi
  grep -Fq "$OTHER_HEAD" "$dir/output" || fail "replacement head was not named: $(cat "$dir/output")"
  grep -q '^merge-gate: refused ' "$dir/output" || fail "replacement head was not refused: $(cat "$dir/output")"
  dir=$(make_case failed-merge-not-landed)
  touch "$dir/merge-failed-merged" "$dir/merge-failed-merged-no-live-state"
  run_gate "$dir"
  local rc=$?
  expect_code 1 "$rc" 'failed merge action text without live landed state must refuse'
  [ "$(cat "$dir/output")" = 'merge-gate: refused failed merge not confirmed landed' ] || fail "failed merge live state: $(cat "$dir/output")"
  pass "${FUNCNAME[0]}"
}

test_failed_merge_queue_needs_live_confirmation() {
  local dir rc; dir=$(make_case failed-queued-live)
  touch "$dir/merge-failed-queued" "$dir/queue-live-true" "$dir/require-canonical-host"
  run_gate "$dir"
  rc=$?
  expect_code 3 "$rc" 'failed merge with confirmed live queue must report queued'
  [ "$(cat "$dir/output")" = "merge-gate: queued $URL head=$HEAD" ] || fail "confirmed queue: $(cat "$dir/output")"
  dir=$(make_case failed-queued-no-marker)
  touch "$dir/merge-failed-queued-no-marker" "$dir/queue-live-true"
  run_gate "$dir"
  rc=$?
  [ "$rc" -eq 3 ] || fail "queue readback without helper marker: exit=$rc output=$(cat "$dir/output")"
  [ "$(cat "$dir/output")" = "merge-gate: queued $URL head=$HEAD" ] || fail "unmarked queue: $(cat "$dir/output")"
  dir=$(make_case failed-queued-rest-unreadable)
  touch "$dir/merge-failed-queued-no-marker" "$dir/queue-live-true" "$dir/rest-readback-fails"
  run_gate "$dir"
  rc=$?
  [ "$rc" -eq 3 ] || fail "REST failure hid confirmed queue: exit=$rc output=$(cat "$dir/output")"
  [ "$(cat "$dir/output")" = "merge-gate: queued $URL head=$HEAD" ] || fail "REST failure queue verdict: $(cat "$dir/output")"
  dir=$(make_case failed-merged-rest-unreadable)
  touch "$dir/merge-failed-queued-no-marker" "$dir/queue-live-merged" "$dir/rest-readback-fails"
  run_gate "$dir" || fail "REST failure hid confirmed landing: $(cat "$dir/output")"
  [ "$(cat "$dir/output")" = "merge-gate: merged $URL head=$HEAD" ] || fail "REST failure merged verdict: $(cat "$dir/output")"
  dir=$(make_case failed-queued-cancelled)
  touch "$dir/merge-failed-queued"
  run_gate "$dir"
  rc=$?
  expect_code 1 "$rc" 'failed merge with cancelled queue must refuse'
  [ "$(cat "$dir/output")" = 'merge-gate: refused merge queue not confirmed' ] || fail "cancelled queue: $(cat "$dir/output")"
  pass "${FUNCNAME[0]}"
}

test_pre_submission_refusal_never_reports_queue() {
  local dir rc; dir=$(make_case pre-submit-refusal-with-concurrent-queue)
  touch "$dir/merge-pre-submit-refused" "$dir/queue-live-true"
  run_gate "$dir"
  rc=$?
  [ "$rc" -eq 1 ] || fail "pre-submission refusal was reported as queued: exit=$rc output=$(cat "$dir/output")"
  [ "$(cat "$dir/output")" = 'merge-gate: refused pinned merge command refused before submission' ] || fail "pre-submission refusal verdict: $(cat "$dir/output")"
  pass "${FUNCNAME[0]}"
}

test_gh_api_uses_canonical_host() {
  local dir; dir=$(make_case canonical-host)
  touch "$dir/require-canonical-host"
  GH_HOST=enterprise.invalid run_gate "$dir" || fail "canonical host was not selected: $(cat "$dir/output")"
  pass "${FUNCNAME[0]}"
}

setup_proof_state() { # <dir> <mode> [require_bwrap]
  local dir=$1 mode=$2 require_bwrap=${3:-true}
  local state="$dir/runner-state" proj="$dir/project" gate_dir="$dir/gatebin" gate="$dir/gatebin/ak-gate.mjs"
  local att_tmp att_hash att_path
  mkdir -p "$state/attestations" "$state/evidence" "$proj" "$gate_dir"
  chmod 700 "$state" "$state/attestations" "$state/evidence"
  chmod 755 "$gate_dir"
  cat > "$gate" <<'JS'
import fs from "node:fs";
import path from "node:path";
const args = process.argv.slice(2);
if (process.cwd() !== "/") {
  process.stderr.write(`expected cwd / got ${process.cwd()}\n`);
  process.exit(2);
}
if (args[0] !== "check" || !args.includes("--evidence") || !args.includes("--json") || !args.includes("--run") || !args.includes("--project")) {
  process.stderr.write(`unexpected args: ${args.join(" ")}\n`);
  process.exit(2);
}
const idx = args.indexOf("--dir");
const evDir = idx >= 0 ? args[idx + 1] : "";
const caseDir = path.dirname(path.dirname(evDir));
const counterFile = path.join(caseDir, "ak-gate-calls");
const count = (fs.existsSync(counterFile) ? Number(fs.readFileSync(counterFile, "utf8").trim()) : 0) + 1;
fs.writeFileSync(counterFile, String(count));
const errFile = path.join(caseDir, "ak-stderr");
if (fs.existsSync(errFile)) process.stderr.write(fs.readFileSync(errFile, "utf8"));
const decisionFile = (count >= 2 && fs.existsSync(path.join(caseDir, "ak-decision-second.json")))
  ? path.join(caseDir, "ak-decision-second.json")
  : path.join(caseDir, "ak-decision.json");
const exitFile = (count >= 2 && fs.existsSync(path.join(caseDir, "ak-exit-second")))
  ? path.join(caseDir, "ak-exit-second")
  : path.join(caseDir, "ak-exit");
if (fs.existsSync(decisionFile)) process.stdout.write(fs.readFileSync(decisionFile, "utf8"));
const code = fs.existsSync(exitFile) ? Number(fs.readFileSync(exitFile, "utf8").trim()) : 0;
process.exit(code);
JS
  chmod 644 "$gate"
  att_tmp="$dir/att.tmp.json"
  cat > "$att_tmp" <<JSON
{
  "schema": "runner-verifier-attestation",
  "schema_version": 3,
  "provenance": "supervisor-readback-bubblewrap-v3",
  "oracle_hash": "sha256:1111111111111111111111111111111111111111111111111111111111111111",
  "id": "att-1",
  "run_id": "ak-run-1",
  "receipt_id": "rcpt-1",
  "check": "paired-check",
  "verifier_seat": "seat-verifier",
  "implementer_seat": "seat-impl",
  "build_implementer_seats": ["seat-impl"],
  "excluded_lineage": ["seat-impl"],
  "argv": ["/runtime", "test"],
  "export": {"method": "git-clone-shared", "revision": "$HEAD"},
  "source_revision": {"revision": "$HEAD", "diff_hash": "$EMPTY_DIFF"},
  "exit_status": 0,
  "output_digest": "sha256:2222222222222222222222222222222222222222222222222222222222222222",
  "recorded_by": "ak runner run-verify",
  "structured_result": {"required": ["setup", "reproduction", "neighbor"], "status": "passed", "digest": "sha256:3333333333333333333333333333333333333333333333333333333333333333"},
  "regression_baseline": {"revision": "$BASE_HEAD", "exit_status": 0, "outcome": {"status": "passed"}}
}
JSON
  att_hash=$("$REAL_SHASUM" -a 256 "$att_tmp" | awk '{print $1}')
  att_path="$state/attestations/${att_hash}.json"
  mv "$att_tmp" "$att_path"
  cat > "$dir/ak-decision.json" <<JSON
{"run_id":"ak-run-1","transition":"ship","head":{"revision":"$HEAD","diff_hash":"$EMPTY_DIFF"},"outcome":"allowed","reasons":[],"inputs":{"phase":["build-checks","verify"],"evidence":[{"id":"rcpt-1","schema":"verification","hash":"sha256:4444444444444444444444444444444444444444444444444444444444444444"}],"admitted":[{"id":"rcpt-1","schema":"verification","hash":"sha256:4444444444444444444444444444444444444444444444444444444444444444"}]},"trust":"worker-attested","decided_at":"2026-12-06T20:00:00Z"}
JSON
  # shellcheck disable=SC2016 # The dollar-prefixed names belong to jq.
  "$REAL_JQ" --arg mode "$mode" --arg state "$state" --arg gate "$gate" --arg proj "$proj" --argjson req "$require_bwrap" '
    .verification_proof = {mode: $mode, state_dir: $state, ak_gate: $gate, project_dir: $proj, require_protected_bubblewrap: $req}
  ' "$dir/home/config/merge-gate.json" > "$dir/cfg.tmp"
  mv "$dir/cfg.tmp" "$dir/home/config/merge-gate.json"
  # shellcheck disable=SC2016 # The dollar-prefixed names belong to jq.
  "$REAL_JQ" --arg pf "$att_path" --arg ph "$att_hash" --arg rid "ak-run-1" '
    .proof_attestation = $pf | .proof_attestation_sha256 = $ph | .proof_run_id = $rid
  ' "$dir/home/data/bug-bot/handoff/merge/TKT-1.json" > "$dir/rec.tmp"
  mv "$dir/rec.tmp" "$dir/home/data/bug-bot/handoff/merge/TKT-1.json"
  printf '%s\n' "$att_path" > "$dir/proof-att-path"
  printf '%s\n' "$att_hash" > "$dir/proof-att-hash"
}

rewrite_attestation() { # <dir> <jq-filter>
  local dir=$1 filter=$2 old_path new_tmp new_hash new_path
  old_path=$(cat "$dir/proof-att-path")
  new_tmp="$dir/att-mod.tmp"
  "$REAL_JQ" "$filter" "$old_path" > "$new_tmp"
  rm -f "$old_path"
  new_hash=$("$REAL_SHASUM" -a 256 "$new_tmp" | awk '{print $1}')
  new_path="$dir/runner-state/attestations/${new_hash}.json"
  mv "$new_tmp" "$new_path"
  # shellcheck disable=SC2016 # The dollar-prefixed names belong to jq.
  "$REAL_JQ" --arg pf "$new_path" --arg ph "$new_hash" '
    .proof_attestation = $pf | .proof_attestation_sha256 = $ph
  ' "$dir/home/data/bug-bot/handoff/merge/TKT-1.json" > "$dir/rec.tmp"
  mv "$dir/rec.tmp" "$dir/home/data/bug-bot/handoff/merge/TKT-1.json"
  printf '%s\n' "$new_path" > "$dir/proof-att-path"
  printf '%s\n' "$new_hash" > "$dir/proof-att-hash"
}

test_verification_proof_runner_attestation_and_refusals() {
  local dir att_path att_hash
  dir=$(make_case proof-attestation-pass)
  setup_proof_state "$dir" runner-attestation true
  run_gate "$dir" || fail "valid runner-attestation proof should merge: $(cat "$dir/output")"
  att_path=$(cat "$dir/proof-att-path")
  att_hash=$(cat "$dir/proof-att-hash")
  [ "$(sed -n '1p' "$dir/merge-proof-env")" = "$att_path" ] || fail 'proof attestation path was not forwarded to fm-pr-merge'
  [ "$(sed -n '2p' "$dir/merge-proof-env")" = "$att_hash" ] || fail 'proof attestation hash was not forwarded to fm-pr-merge'

  dir=$(make_case proof-bad-mode)
  setup_proof_state "$dir" runner-attestation true
  "$REAL_JQ" '.verification_proof.mode="worker-only"' "$dir/home/config/merge-gate.json" > "$dir/cfg.tmp"
  mv "$dir/cfg.tmp" "$dir/home/config/merge-gate.json"
  expect_refusal "$dir" 'unknown proof mode' 'invalid verification proof config'

  dir=$(make_case proof-null-config)
  "$REAL_JQ" '.verification_proof=null' "$dir/home/config/merge-gate.json" > "$dir/cfg.tmp"
  mv "$dir/cfg.tmp" "$dir/home/config/merge-gate.json"
  expect_refusal "$dir" 'null verification_proof' 'invalid verification proof config'

  dir=$(make_case proof-state-inside-task-data)
  setup_proof_state "$dir" runner-attestation true
  mkdir -p "$dir/home/data/private-state/attestations"
  chmod 700 "$dir/home/data/private-state" "$dir/home/data/private-state/attestations"
  # shellcheck disable=SC2016 # $st is a jq variable.
  "$REAL_JQ" --arg st "$dir/home/data/private-state" '.verification_proof.state_dir=$st' "$dir/home/config/merge-gate.json" > "$dir/cfg.tmp"
  mv "$dir/cfg.tmp" "$dir/home/config/merge-gate.json"
  expect_refusal "$dir" 'state_dir overlapping FM_HOME/data' 'verification proof state dir overlaps task data'

  dir=$(make_case proof-missing-record-fields)
  setup_proof_state "$dir" runner-attestation true
  "$REAL_JQ" 'del(.proof_attestation, .proof_attestation_sha256)' "$dir/home/data/bug-bot/handoff/merge/TKT-1.json" > "$dir/rec.tmp"
  mv "$dir/rec.tmp" "$dir/home/data/bug-bot/handoff/merge/TKT-1.json"
  expect_refusal "$dir" 'missing proof attestation in record' 'missing verification proof attestation in merge record'

  dir=$(make_case proof-symlink-attestation)
  setup_proof_state "$dir" runner-attestation true
  att_path=$(cat "$dir/proof-att-path")
  mv "$att_path" "$dir/outside.json"
  ln -s "$dir/outside.json" "$att_path"
  expect_refusal "$dir" 'symlinked attestation' 'verification proof attestation missing or symlink'

  dir=$(make_case proof-filename-hash-mismatch)
  setup_proof_state "$dir" runner-attestation true
  att_path=$(cat "$dir/proof-att-path")
  mv "$att_path" "$dir/runner-state/attestations/wrong-name.json"
  # shellcheck disable=SC2016 # $pf is a jq variable.
  "$REAL_JQ" --arg pf "$dir/runner-state/attestations/wrong-name.json" '.proof_attestation=$pf' "$dir/home/data/bug-bot/handoff/merge/TKT-1.json" > "$dir/rec.tmp"
  mv "$dir/rec.tmp" "$dir/home/data/bug-bot/handoff/merge/TKT-1.json"
  expect_refusal "$dir" 'attestation filename stem != sha256' 'verification proof attestation filename hash mismatch'

  dir=$(make_case proof-hash-mismatch)
  setup_proof_state "$dir" runner-attestation true
  printf ' \n' >> "$(cat "$dir/proof-att-path")"
  expect_refusal "$dir" 'tampered attestation bytes' 'verification proof attestation hash mismatch'

  dir=$(make_case proof-wrong-head)
  setup_proof_state "$dir" runner-attestation true
  rewrite_attestation "$dir" ".source_revision.revision = \"$OTHER_HEAD\""
  expect_refusal "$dir" 'attestation for another head' 'verification proof attestation failed or invalid'

  dir=$(make_case proof-dirty-diff)
  setup_proof_state "$dir" runner-attestation true
  rewrite_attestation "$dir" '.source_revision.diff_hash = "sha256:9999999999999999999999999999999999999999999999999999999999999999"'
  expect_refusal "$dir" 'dirty attestation diff_hash' 'verification proof attestation failed or invalid'

  dir=$(make_case proof-self-verify)
  setup_proof_state "$dir" runner-attestation true
  rewrite_attestation "$dir" '.verifier_seat = .implementer_seat'
  expect_refusal "$dir" 'verifier equals implementer' 'verification proof attestation failed or invalid'

  dir=$(make_case proof-verifier-in-excluded-lineage)
  setup_proof_state "$dir" runner-attestation true
  rewrite_attestation "$dir" '.excluded_lineage += ["seat-verifier"]'
  expect_refusal "$dir" 'verifier inside excluded_lineage' 'verification proof attestation failed or invalid'

  dir=$(make_case proof-missing-bwrap-provenance)
  setup_proof_state "$dir" runner-attestation true
  rewrite_attestation "$dir" 'del(.provenance)'
  expect_refusal "$dir" 'missing bubblewrap provenance' 'verification proof attestation failed or invalid'

  dir=$(make_case proof-failed-structured-result)
  setup_proof_state "$dir" runner-attestation true
  rewrite_attestation "$dir" '.structured_result.status = "inconclusive"'
  expect_refusal "$dir" 'inconclusive structured_result' 'verification proof attestation failed or invalid'

  dir=$(make_case proof-failed-regression-baseline)
  setup_proof_state "$dir" runner-attestation true
  rewrite_attestation "$dir" '.regression_baseline.outcome.status = "inconclusive"'
  expect_refusal "$dir" 'inconclusive regression_baseline' 'verification proof attestation failed or invalid'

  dir=$(make_case proof-regression-baseline-nonzero-exit)
  setup_proof_state "$dir" runner-attestation true
  rewrite_attestation "$dir" '.regression_baseline.exit_status = 1'
  expect_refusal "$dir" 'nonzero regression_baseline exit_status' 'verification proof attestation failed or invalid'

  dir=$(make_case proof-check-mismatch)
  setup_proof_state "$dir" runner-attestation true
  "$REAL_JQ" '.verification_proof.check="expected-bug-check"' "$dir/home/config/merge-gate.json" > "$dir/cfg.tmp"
  mv "$dir/cfg.tmp" "$dir/home/config/merge-gate.json"
  expect_refusal "$dir" 'attestation check name mismatch' 'verification proof attestation failed or invalid'

  dir=$(make_case proof-trailing-slash-symlink-state)
  setup_proof_state "$dir" runner-attestation true
  mv "$dir/runner-state" "$dir/real-runner-state"
  ln -s "$dir/real-runner-state" "$dir/runner-state"
  # shellcheck disable=SC2016 # $st is a jq variable.
  "$REAL_JQ" --arg st "$dir/runner-state/" '.verification_proof.state_dir=$st' "$dir/home/config/merge-gate.json" > "$dir/cfg.tmp"
  mv "$dir/cfg.tmp" "$dir/home/config/merge-gate.json"
  expect_refusal "$dir" 'trailing-slash symlink state_dir' 'unsafe verification proof state dir'

  dir=$(make_case proof-symlinked-nm-db)
  setup_proof_state "$dir" runner-attestation true
  mv "$dir/nm/state.sqlite" "$dir/nm/real.sqlite"
  ln -s "$dir/nm/real.sqlite" "$dir/nm/state.sqlite"
  expect_refusal "$dir" 'symlinked no-mistakes DB' 'no-mistakes step records unreadable'

  dir=$(make_case proof-v1-non-bwrap-pass-and-fail)
  setup_proof_state "$dir" runner-attestation false
  rewrite_attestation "$dir" '.schema_version = 1 | del(.provenance, .oracle_hash, .structured_result, .regression_baseline)'
  run_gate "$dir" || fail "v1 attestation with require_protected_bubblewrap=false should merge: $(cat "$dir/output")"

  dir=$(make_case proof-v1-failed-structured)
  setup_proof_state "$dir" runner-attestation false
  rewrite_attestation "$dir" '.schema_version = 1 | .structured_result.status = "failed"'
  expect_refusal "$dir" 'failed structured_result even when require_protected_bubblewrap=false' 'verification proof attestation failed or invalid'

  dir=$(make_case proof-mid-gate-tamper)
  setup_proof_state "$dir" runner-attestation true
  att_path=$(cat "$dir/proof-att-path")
  cp "$dir/fakebin/gh" "$dir/fakebin/gh-orig"
  cat > "$dir/fakebin/gh" <<SH
#!/usr/bin/env bash
for a in "\$@"; do
  if [[ "\$a" == *"/pulls/7/reviews"* ]] && [ ! -e "$dir/tampered-proof" ]; then
    printf ' ' >> "$att_path"
    touch "$dir/tampered-proof"
  fi
done
exec "$dir/fakebin/gh-orig" "\$@"
SH
  chmod +x "$dir/fakebin/gh"
  expect_refusal "$dir" 'attestation tampered before pre-submit' 'verification proof attestation hash mismatch'
  pass "${FUNCNAME[0]}"
}

test_verification_proof_ak_gate_and_both_modes() {
  local dir
  dir=$(make_case proof-ak-gate-bwrap-refused)
  setup_proof_state "$dir" ak-gate true
  expect_refusal "$dir" 'ak-gate mode with require_protected_bubblewrap=true must refuse' \
    'protected bubblewrap requires runner-attestation or both mode'

  dir=$(make_case proof-ak-gate-non-bwrap-pass)
  setup_proof_state "$dir" ak-gate false
  run_gate "$dir" || fail "valid ak-gate proof (require_protected_bubblewrap=false) should merge: $(cat "$dir/output")"
  [ "$(sed -n '3p' "$dir/merge-proof-env")" = 'ak-run-1' ] || fail 'proof_run_id was not forwarded to fm-pr-merge'
  [ "$(cat "$dir/ak-gate-calls")" -ge 2 ] || fail 'ak-gate must be checked both during gate and pre-submit'

  dir=$(make_case proof-both-pass)
  setup_proof_state "$dir" both true
  run_gate "$dir" || fail "valid both-mode proof should merge: $(cat "$dir/output")"

  dir=$(make_case proof-both-cross-run-mismatch)
  setup_proof_state "$dir" both true
  rewrite_attestation "$dir" '.run_id = "other-run-99"'
  expect_refusal "$dir" 'both mode cross-run mismatch' 'verification proof attestation failed or invalid'

  dir=$(make_case proof-both-unadmitted-receipt)
  setup_proof_state "$dir" both true
  "$REAL_JQ" '.inputs.admitted=[{"id":"other-rcpt","schema":"verification","hash":"sha256:5555555555555555555555555555555555555555555555555555555555555555"}]' "$dir/ak-decision.json" > "$dir/dec.tmp"
  mv "$dir/dec.tmp" "$dir/ak-decision.json"
  expect_refusal "$dir" 'both mode receipt not in admitted list' 'agentkit verification proof decision invalid'

  dir=$(make_case proof-ak-gate-stderr-note)
  setup_proof_state "$dir" both true
  printf 'note: verifier seat v1 is host-unattested\n' > "$dir/ak-stderr"
  expect_refusal "$dir" 'ak-gate stderr note refuses' 'agentkit verification proof gate emitted non-proof note'

  dir=$(make_case proof-ak-gate-unattested)
  setup_proof_state "$dir" both true
  cat > "$dir/ak-decision.json" <<JSON
{"run_id":"ak-run-1","transition":"ship","head":{"revision":"$HEAD","diff_hash":"$EMPTY_DIFF"},"outcome":"refused","reasons":[{"code":"unattested-verifier","detail":"host-unattested"}],"inputs":{"phase":["verify"],"evidence":[]}}
JSON
  printf '1\n' > "$dir/ak-exit"
  expect_refusal "$dir" 'ak-gate unattested-verifier refusal' 'agentkit verification proof gate refused'

  dir=$(make_case proof-ak-gate-wrong-head)
  setup_proof_state "$dir" both true
  # shellcheck disable=SC2016 # $h is a jq variable.
  "$REAL_JQ" --arg h "$OTHER_HEAD" '.head.revision=$h' "$dir/ak-decision.json" > "$dir/dec.tmp"
  mv "$dir/dec.tmp" "$dir/ak-decision.json"
  expect_refusal "$dir" 'ak-gate decision for another head' 'agentkit verification proof decision invalid'

  dir=$(make_case proof-ak-gate-empty-admitted)
  setup_proof_state "$dir" both true
  "$REAL_JQ" '.inputs.admitted=[]' "$dir/ak-decision.json" > "$dir/dec.tmp"
  mv "$dir/dec.tmp" "$dir/ak-decision.json"
  expect_refusal "$dir" 'ak-gate empty admitted list under protected bwrap' 'agentkit verification proof decision invalid'

  dir=$(make_case proof-ak-gate-flips-before-submit)
  setup_proof_state "$dir" both true
  printf '1\n' > "$dir/ak-exit-second"
  expect_refusal "$dir" 'ak-gate flips before pre-submit' 'agentkit verification proof gate refused'
  pass "${FUNCNAME[0]}"
}

test_verification_proof_python_sqlite_fallback() {
  local dir no_sqlite_bin tool rc=0
  command -v python3 >/dev/null 2>&1 || { pass "${FUNCNAME[0]}"; return 0; }
  dir=$(make_case python-sqlite-fallback)
  setup_proof_state "$dir" both true
  no_sqlite_bin="$dir/nosqlite-bin"
  mkdir -p "$no_sqlite_bin"
  for tool in bash jq shasum base64 awk sed grep cp mv rm cat mktemp dirname basename tr head tail wc env id node python3; do
    local found
    found=$(command -v "$tool" 2>/dev/null) || continue
    ln -sf "$found" "$no_sqlite_bin/$tool"
  done
  FM_HOME="$dir/home" NM_HOME="$dir/nm" FM_TEST_CASE="$dir" \
    FM_TEST_EXPECTED_HEAD="$HEAD" FM_TEST_EXPECTED_BASE="$BASE_HEAD" \
    FM_TEST_REAL_JQ="$REAL_JQ" FM_TEST_REAL_SHASUM="$REAL_SHASUM" FM_TEST_REAL_GREP="$REAL_GREP" \
    PATH="$dir/fakebin:$no_sqlite_bin" \
    "$dir/bin/fm-merge-gate.sh" TKT-1 "$URL" > "$dir/output" 2>&1 || rc=$?
  expect_code 0 "$rc" "gate should work via python3 sqlite3 fallback when sqlite3 CLI is absent: $(cat "$dir/output")"

  sqlite3 "$dir/nm/state.sqlite" "UPDATE step_results SET status = NULL WHERE step_name = 'test'"
  rc=0
  FM_HOME="$dir/home" NM_HOME="$dir/nm" FM_TEST_CASE="$dir" \
    FM_TEST_EXPECTED_HEAD="$HEAD" FM_TEST_EXPECTED_BASE="$BASE_HEAD" \
    FM_TEST_REAL_JQ="$REAL_JQ" FM_TEST_REAL_SHASUM="$REAL_SHASUM" FM_TEST_REAL_GREP="$REAL_GREP" \
    PATH="$dir/fakebin:$no_sqlite_bin" \
    "$dir/bin/fm-merge-gate.sh" TKT-1 "$URL" > "$dir/output" 2>&1 || rc=$?
  expect_code 1 "$rc" "python3 sqlite3 fallback must refuse NULL step status: $(cat "$dir/output")"
  [ "$(cat "$dir/output")" = 'merge-gate: refused pipeline steps incomplete or waived' ] \
    || fail "unexpected NULL step status refusal: $(cat "$dir/output")"
  pass "${FUNCNAME[0]}"
}

test_round2_and_deferred_hardening_guards() {
  local dir gate_hash rc

  # R2-SEC-1: group/world-writable state_dir/evidence refuses under require_protected_bubblewrap=true
  dir=$(make_case proof-writable-evidence-dir)
  setup_proof_state "$dir" both true
  chmod 775 "$dir/runner-state/evidence"
  expect_refusal "$dir" 'group-writable state_dir/evidence' \
    'verification proof evidence dir must be owned and non-group/world-writable'

  # R2-SEC-2: group/world-writable ak-gate.mjs or gate dir refuses; ak_gate_sha256 pin works
  dir=$(make_case proof-writable-ak-gate-file)
  setup_proof_state "$dir" both true
  chmod 664 "$dir/gatebin/ak-gate.mjs"
  expect_refusal "$dir" 'group-writable ak-gate.mjs' \
    'verification proof gate script or dir must be owner/root and non-group/world-writable'

  dir=$(make_case proof-writable-ak-gate-dir)
  setup_proof_state "$dir" both true
  chmod 775 "$dir/gatebin"
  expect_refusal "$dir" 'group-writable gatebin dir' \
    'verification proof gate script or dir must be owner/root and non-group/world-writable'

  dir=$(make_case proof-writable-ak-gate-non-bwrap-mode)
  setup_proof_state "$dir" ak-gate false
  chmod 664 "$dir/gatebin/ak-gate.mjs"
  expect_refusal "$dir" 'group-writable ak-gate.mjs in ak-gate non-bwrap mode' \
    'verification proof gate script or dir must be owner/root and non-group/world-writable'

  dir=$(make_case proof-pinned-ak-gate-hash-pass)
  setup_proof_state "$dir" both true
  gate_hash=$("$REAL_SHASUM" -a 256 "$dir/gatebin/ak-gate.mjs" | awk '{print $1}')
  # shellcheck disable=SC2016 # $gh is a jq variable.
  "$REAL_JQ" --arg gh "$gate_hash" '.verification_proof.ak_gate_sha256=$gh' \
    "$dir/home/config/merge-gate.json" > "$dir/cfg.tmp"
  mv "$dir/cfg.tmp" "$dir/home/config/merge-gate.json"
  run_gate "$dir" || fail "pinned ak_gate_sha256 match should merge: $(cat "$dir/output")"
  [ "$(sed -n '4p' "$dir/merge-proof-env")" = "$gate_hash" ] \
    || fail 'proof gate sha256 was not forwarded to fm-pr-merge'

  dir=$(make_case proof-pinned-ak-gate-hash-mismatch)
  setup_proof_state "$dir" both true
  "$REAL_JQ" '.verification_proof.ak_gate_sha256="0000000000000000000000000000000000000000000000000000000000000000"' \
    "$dir/home/config/merge-gate.json" > "$dir/cfg.tmp"
  mv "$dir/cfg.tmp" "$dir/home/config/merge-gate.json"
  expect_refusal "$dir" 'mismatched ak_gate_sha256' 'verification proof gate script hash mismatch'

  # R2-SEC-3: symlinked FM_HOME/data and FM_HOME/data/<TASK_ID> refuse
  dir=$(make_case proof-symlinked-home-data)
  mv "$dir/home/data" "$dir/real-data"
  ln -s "$dir/real-data" "$dir/home/data"
  expect_refusal "$dir" 'symlinked FM_HOME/data' 'symlinked handoff or state directory'

  dir=$(make_case proof-symlinked-task-data)
  mv "$dir/home/data/task-1" "$dir/real-task-1"
  ln -s "$dir/real-task-1" "$dir/home/data/task-1"
  expect_refusal "$dir" 'symlinked FM_HOME/data/<task>' 'task data unreadable'

  # R2-SEC-4: concatenated multi-object config or merge record refuses
  dir=$(make_case multi-object-config)
  cp "$dir/home/config/merge-gate.json" "$dir/cfg.dup"
  cat "$dir/cfg.dup" >> "$dir/home/config/merge-gate.json"
  rm -f "$dir/cfg.dup"
  expect_refusal "$dir" 'concatenated multi-object config' 'invalid merge-gate config'

  dir=$(make_case multi-object-record)
  cp "$dir/home/data/bug-bot/handoff/merge/TKT-1.json" "$dir/rec.dup"
  cat "$dir/rec.dup" >> "$dir/home/data/bug-bot/handoff/merge/TKT-1.json"
  rm -f "$dir/rec.dup"
  expect_refusal "$dir" 'concatenated multi-object merge record' 'invalid merge record'

  # R2-SEC-5: duplicate non-running ci row refuses
  dir=$(make_case duplicate-ci-failed-row)
  sqlite3 "$dir/nm/state.sqlite" "INSERT INTO step_results (run_id, step_name, status) VALUES ('run-1', 'ci', 'failed')"
  expect_refusal "$dir" 'duplicate failed ci row' 'pipeline steps incomplete or waived'

  # R1-SEC-7: expanded single-line deletion SQL patterns refuse
  local sql_case idx=0
  for sql_case in \
    'DELETE IGNORE FROM users;' \
    'DELETE LOW_PRIORITY FROM users;' \
    'DELETE t FROM users t;' \
    'DROP TEMPORARY TABLE tmp_users;' \
    'DROP POLICY p ON users;' \
    'DROP TRIGGER tr_users;' \
    'DROP FUNCTION fn_users;' \
    'DROP ROLE app_admin;' \
    'DROP OWNED BY app_admin;' \
    'TRUNCATE [users];' \
    'TRUNCATE TABLE [users];' \
    'ALTER TABLE users DROP [email];'; do
    idx=$((idx + 1))
    dir=$(make_case "expanded-sql-$idx")
    # shellcheck disable=SC2016 # $patch is a jq variable.
    "$REAL_JQ" -n --arg patch "@@ -1 +1 @@"$'\n'"+$sql_case" \
      '[{filename:"docs/note.md",status:"modified",additions:1,deletions:0,patch:$patch}]' > "$dir/files.json"
    expect_refusal "$dir" "expanded SQL ($sql_case)" 'deletion SQL in diff'
  done

  # R1-SEC-9: spoofed stderr attempt line without private attempt file refuses
  dir=$(make_case spoofed-stderr-attempt-marker)
  touch "$dir/merge-spoofed-stderr-refusal" "$dir/merge-failed-merged"
  run_gate "$dir"
  rc=$?
  expect_code 1 "$rc" 'spoofed stderr attempt marker must refuse'
  [ "$(cat "$dir/output")" = 'merge-gate: refused pinned merge command refused before submission' ] \
    || fail "spoofed stderr verdict: $(cat "$dir/output")"

  # R2-COR-1: setup_proof_state works cleanly under umask 0002
  dir=$(make_case proof-umask-0002)
  (umask 0002 && setup_proof_state "$dir" both true)
  run_gate "$dir" || fail "proof-gated merge should pass under umask 0002: $(cat "$dir/output")"

  pass "${FUNCNAME[0]}"
}

test_meta_last_match_and_yellow_green_bounds() {
  local dir

  # Appended pr= supersedes an earlier pr= line (last-match semantics).
  dir=$(make_case meta-last-match-pr-rebound)
  printf 'pr=https://github.com/example/repo/pull/99\n' >> "$dir/home/state/task-1.meta"
  expect_refusal "$dir" 'rebound pr in meta refuses old PR' 'task bound to another PR'

  # Appended mode= supersedes an earlier mode= line: downgrade refuses.
  dir=$(make_case meta-last-match-mode-downgrade)
  printf 'mode=direct-PR\n' >> "$dir/home/state/task-1.meta"
  expect_refusal "$dir" 'downgraded mode in meta refuses' 'task did not use no-mistakes'

  # Appended mode=no-mistakes supersedes an earlier mode=direct-PR line: succeeds.
  dir=$(make_case meta-last-match-mode-upgrade)
  printf 'mode=direct-PR\nbranch=fm/TKT-1-colors\npr=%s\nmode=no-mistakes\n' "$URL" > "$dir/home/state/task-1.meta"
  run_gate "$dir" || fail "upgraded mode in meta should pass: $(cat "$dir/output")"

  # yellow_max_lines > green_max_lines must fail config validation.
  dir=$(make_case yellow-lines-exceeds-green)
  edit_json "$dir/home/config/merge-gate.json" '.green_max_lines = 50 | .yellow_max_lines = 100'
  expect_refusal "$dir" 'yellow_max_lines > green_max_lines refuses' 'invalid merge-gate config'

  # yellow_max_files > green_max_files must fail config validation.
  dir=$(make_case yellow-files-exceeds-green)
  edit_json "$dir/home/config/merge-gate.json" '.green_max_files = 2 | .yellow_max_files = 3'
  expect_refusal "$dir" 'yellow_max_files > green_max_files refuses' 'invalid merge-gate config'

  pass "${FUNCNAME[0]}"
}

fm_test_run \
  test_lowercase_branch_matches_ticket \
  test_review_blocks_and_missing_patch_refuse \
  test_failed_merge_command_reads_back \
  test_failed_merge_without_helper_marker_reads_back \
  test_failed_merge_on_replaced_head_refuses \
  test_failed_merge_queue_needs_live_confirmation \
  test_pre_submission_refusal_never_reports_queue \
  test_gh_api_uses_canonical_host \
  test_verification_proof_runner_attestation_and_refusals \
  test_verification_proof_ak_gate_and_both_modes \
  test_verification_proof_python_sqlite_fallback \
  test_round2_and_deferred_hardening_guards \
  test_absent_switch_refuses \
  test_absent_config_refuses \
  test_snapshot_allocation_emits_one_refusal \
  test_clean_head_merges_once \
  test_receipt_path_json_escaped \
  test_red_and_stop_refuse \
  test_red_path_and_rename_refuse \
  test_file_policy_uses_pinned_compare \
  test_policy_tool_failures_refuse \
  test_filename_control_character_refuses \
  test_live_base_tip_stays_bound \
  test_low_yellow_boundaries \
  test_head_pipeline_and_review_refuse \
  test_draft_hold_and_late_off_refuse \
  test_checks_and_attestation_refuse \
  test_receipt_hash_and_validation_use_same_bytes \
  test_record_hash_and_validation_use_same_bytes \
  test_receipt_parent_symlink_refuses \
  test_veto_and_diff_guard_refuse \
  test_non_sql_frontend_code_is_allowed \
  test_switch_contents_refuse \
  test_changed_file_enumeration_failure_refuses \
  test_graphql_string_variables \
  test_record_class_and_evidence_refuse \
  test_pr_shape_and_size_refuse \
  test_required_checks_refuse \
  test_pipeline_state_refuses \
  test_ci_readiness_binding_refuses \
  test_sqlite_output_is_headerless \
  test_no_mistakes_approval_reason_schema_floor \
  test_pipeline_toon_scalar_quoting \
  test_hold_comment_variants_refuse \
  test_red_path_case_insensitive \
  test_mid_gate_changes_refuse \
  test_config_replaced_after_validation_refuses \
  test_queued_merge_is_not_landed \
  test_meta_last_match_and_yellow_green_bounds
