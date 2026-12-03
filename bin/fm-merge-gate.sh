#!/usr/bin/env bash
# Dormant, fail-closed bug-bot merge entrypoint.
# Usage: fm-merge-gate.sh <ticket-id> <canonical GitHub PR URL>
# It requires $FM_HOME/config/merge-gate.json, schema fm-merge-gate-config.v1,
# with keys repository, ticket_prefix, base_branch, closing_keyword,
# check_app_id, checks (required check names), red_paths and allowed_paths
# (case-insensitive regex lists), green_max_lines and green_max_files (at most
# 400 and 10), and yellow_max_lines and yellow_max_files (at most 100 and 3).
# Without that private config every request refuses. The config is validated
# and consumed from one temporary snapshot, with the live file's hash re-read
# before merge. It reads
# $FM_HOME/data/bug-bot/handoff/automerge, which is off when
# absent. The complete contents must be off, green, or green,yellow (a final
# newline is allowed); replacing it with off is the one-write kill action.
# Nothing in this script writes that switch or enables it. A trusted merge
# worker, not the intake bot, owns this entrypoint and the companion record at
# handoff/merge/<ticket-id>.json. The record schema is fm-merge-gate.v1 with
# task_id, pr_url, head_sha, intake_class, final_class, stop, red_reasons,
# pipeline_run, verify_head, verify_receipt, and verify_sha256. The receipt is
# exactly one JSON object in data/<task_id>/ with head_sha, pipeline_run,
# repro_exit_code=0 and verify_exit_code=0; appended retry objects refuse. Both local records are worker-attested; their existence
# is not a security boundary against a same-UID intake process. Live use must
# wait for credential isolation and a trusted evidence producer.
# The record and receipt are each hashed and validated from one snapshot, then
# their live hashes are compared again immediately before invoking the merge helper.
#
# This entrypoint reads the PR and human vetoes live, then reads changed files
# from GitHub's immutable base-SHA...head-SHA comparison. The captured base
# SHA must also equal the live base-branch tip before and after policy checks;
# a behind-base PR refuses until it is rebased and re-validated. The gate
# resolves the PR's no-mistakes run through its CLI; requires exact-head
# merge-review PASS; re-reads required checks and merge review after the veto
# read; then re-reads mutable policy, vetoes and the run's step records
# immediately before calling fm-pr-merge.sh with --expected-head. That helper
# repeats its own live checks and submits --match-head-commit. A remote veto
# after the final local read cannot be atomic with GitHub's merge API, so the
# switch is an immediate best-effort stop, not a retroactive cancellation of an
# in-flight API call.
#
# The stricter of intake_class and final_class decides the switch class and
# size limits. The PR body must carry exactly one no-mistakes pipeline
# attestation block for the live head, with every step before pr completed and
# no extra step fields; the run ID comes from the merge record, not the PR body.
# Before merge the run must still be monitoring CI and its persisted
# ci_ready_at must be at or after its last push, with every non-ci step
# completed. The run's no-mistakes records ($NM_HOME/state.sqlite, read-only)
# must carry no override, skip or approval reason on any step. This needs
# no-mistakes v1.84.0 or a build exposing runs.ci_ready_at, last_pushed_at,
# last_pushed_sha and review_approved_head_sha plus
# step_results.approval_reason; older schemas refuse before merge.
# A merge-queue placement is not a landing.
#
# The private config's positive scope and LOW-yellow limits are deliberately
# narrow; unknown code paths go to human review. Red paths, deletion SQL on
# any single added line, a red reason, a stop, or a human veto always refuse.
# The SQL guard reads each added line on its own, so SQL split across lines
# is not detected by it; red-path refusals still apply. A textual
# path guard is defense in depth; it does not prove semantic safety.
# Prints exactly one verdict line. Exit 0 means landing was confirmed at the
# reviewed head, by fm-pr-merge or, after a helper failure, by GitHub's PR read;
# exit 3 means GitHub accepted the PR into its merge queue, which may still
# land after this process exits. Every other outcome is a refusal.
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
FM_HOME=${FM_HOME:-$(cd "$SCRIPT_DIR/.." && pwd)}
HANDOFF="$FM_HOME/data/bug-bot/handoff"
CONFIG="$FM_HOME/config/merge-gate.json"

case "${1:-}" in
  -h | --help)
    sed -n '2,${/^#/!q;p;}' "$0" | sed 's/^# \{0,1\}//'
    exit 0
    ;;
esac

refuse() {
  printf 'merge-gate: refused %s\n' "$1" >&2
  exit 1
}

[ "$#" -eq 2 ] || refuse 'usage: fm-merge-gate.sh <ticket-id> <PR URL>'
TICKET_ID=$1
PR_URL=$2
for tool in jq gh no-mistakes shasum sqlite3 base64; do
  command -v "$tool" >/dev/null 2>&1 || refuse "missing $tool"
done
[ -f "$CONFIG" ] && [ ! -L "$CONFIG" ] || refuse 'merge-gate config absent'
CONFIG_READ=$(mktemp "${TMPDIR:-/tmp}/fm-merge-gate.XXXXXX" 2>/dev/null) || refuse 'merge-gate config snapshot unavailable'
VERIFY_READ=
RECORD_READ=
trap 'rm -f "$CONFIG_READ" "$VERIFY_READ" "$RECORD_READ"' EXIT
cp "$CONFIG" "$CONFIG_READ" 2>/dev/null || refuse 'merge-gate config unreadable'
CONFIG_HASH=$(shasum -a 256 "$CONFIG_READ" 2>/dev/null | awk '{print $1}') || refuse 'merge-gate config unreadable'
[ "$(shasum -a 256 "$CONFIG" 2>/dev/null | awk '{print $1}')" = "$CONFIG_HASH" ] || refuse 'merge-gate config changed during gate'
jq -e '
  .schema == "fm-merge-gate-config.v1" and
  (.repository | type == "string" and test("^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$")) and
  (.ticket_prefix | type == "string" and test("^[A-Z][A-Z0-9]*$")) and
  (.base_branch | type == "string" and test("^[A-Za-z0-9._/-]+$")) and
  (.closing_keyword | type == "string" and test("^[A-Za-z]+$")) and
  (.check_app_id | type == "number" and . == floor and . > 0) and
  (.checks | type == "array" and length > 0 and all(type == "string" and length > 0)) and
  (.red_paths | type == "array" and length > 0 and all(type == "string" and length > 0) and all(. as $re | try ("x" | test($re) | type == "boolean") catch false)) and
  (.allowed_paths | type == "array" and length > 0 and all(type == "string" and length > 0) and all(. as $re | try ("x" | test($re) | type == "boolean") catch false)) and
  (.green_max_lines | type == "number" and . == floor and . > 0 and . <= 400) and
  (.green_max_files | type == "number" and . == floor and . > 0 and . <= 10) and
  (.yellow_max_lines | type == "number" and . == floor and . > 0 and . <= 100) and
  (.yellow_max_files | type == "number" and . == floor and . > 0 and . <= 3)
' "$CONFIG_READ" >/dev/null 2>&1 || refuse 'invalid merge-gate config'
REPO=$(jq -r .repository "$CONFIG_READ")
PR_OWNER=${REPO%%/*}
PR_REPO=${REPO#*/}
PREFIX=$(jq -r .ticket_prefix "$CONFIG_READ")
BASE_BRANCH=$(jq -r .base_branch "$CONFIG_READ")
CLOSE_WORD=$(jq -r .closing_keyword "$CONFIG_READ")
CHECK_APP=$(jq -r .check_app_id "$CONFIG_READ")
[[ "$TICKET_ID" =~ ^${PREFIX}-[0-9]+$ ]] || refuse 'invalid ticket ID'
PR_PREFIX="https://github.com/$REPO/pull/"
case "$PR_URL" in "$PR_PREFIX"*) PR_NUMBER=${PR_URL#"$PR_PREFIX"} ;; *) refuse 'PR outside configured repository' ;; esac
[[ "$PR_NUMBER" =~ ^[1-9][0-9]*$ ]] || refuse 'invalid PR number'
[ -x "$SCRIPT_DIR/fm-merge-review.sh" ] || refuse 'merge-review command unavailable'
[ -x "$SCRIPT_DIR/fm-pr-merge.sh" ] || refuse 'pinned merge command unavailable'

switch_path="$HANDOFF/automerge"
record_path="$HANDOFF/merge/$TICKET_ID.json"
read_switch() {
  local encoded
  [ -f "$switch_path" ] && [ ! -L "$switch_path" ] || refuse 'automerge off or unreadable'
  encoded=$(base64 < "$switch_path") || refuse 'automerge unreadable'
  # These are the exact bytes for each value, with or without one newline.
  case "$encoded" in
    Z3JlZW4= | Z3JlZW4K) printf green ;;
    Z3JlZW4seWVsbG93 | Z3JlZW4seWVsbG93Cg==) printf green,yellow ;;
    b2Zm | b2ZmCg==) refuse 'automerge off' ;;
    *) refuse 'invalid automerge switch' ;;
  esac
}

switch=$(read_switch)
[ -f "$record_path" ] && [ ! -L "$record_path" ] || refuse 'missing merge record'
RECORD_READ=$(mktemp "${TMPDIR:-/tmp}/fm-merge-record.XXXXXX" 2>/dev/null) || refuse 'merge record snapshot unavailable'
cp "$record_path" "$RECORD_READ" 2>/dev/null || refuse 'merge record unreadable'
record_hash=$(shasum -a 256 "$RECORD_READ" 2>/dev/null | awk '{print $1}') || refuse 'merge record unreadable'
jq -e --arg url "$PR_URL" '
  .schema == "fm-merge-gate.v1" and
  .pr_url == $url and
  (.task_id | type == "string" and test("^[A-Za-z0-9][A-Za-z0-9-]*$")) and
  (.head_sha | type == "string" and test("^[0-9a-f]{40}$")) and
  (.intake_class | IN("green", "yellow", "red")) and
  (.final_class | IN("green", "yellow", "red")) and
  (.stop | type == "boolean") and
  (.red_reasons | type == "array") and
  (.pipeline_run | type == "string" and test("^[A-Za-z0-9-]+$")) and
  (.verify_head | type == "string") and
  (.verify_receipt | type == "string") and
  (.verify_sha256 | type == "string" and test("^[0-9a-f]{64}$"))
' "$RECORD_READ" >/dev/null 2>&1 || refuse 'invalid merge record'
TASK_ID=$(jq -r .task_id "$RECORD_READ")
HEAD=$(jq -r .head_sha "$RECORD_READ")
CLASS=$(jq -r 'if .intake_class == "yellow" or .final_class == "yellow" then "yellow" else .final_class end' "$RECORD_READ")
RUN_ID=$(jq -r .pipeline_run "$RECORD_READ")
meta_path="$FM_HOME/state/$TASK_ID.meta"
[ -f "$meta_path" ] && [ ! -L "$meta_path" ] || refuse 'missing Firstmate task metadata'
meta_value() { awk -F= -v key="$1" '$1 == key { sub(/^[^=]*=/, ""); print; exit }' "$meta_path"; }
[ "$(meta_value mode)" = no-mistakes ] || refuse 'task did not use no-mistakes'
[ "$(meta_value pr)" = "$PR_URL" ] || refuse 'task bound to another PR'
TASK_BRANCH=$(meta_value branch)
[[ "$TASK_BRANCH" =~ ^[A-Za-z0-9._/-]+$ ]] || refuse 'invalid task branch'
[ "$(jq -r .intake_class "$RECORD_READ")" != red ] || refuse 'red intake class'
[ "$(jq -r .final_class "$RECORD_READ")" != red ] || refuse 'red final class'
[ "$(jq -r .stop "$RECORD_READ")" = false ] || refuse 'stopped run'
[ "$(jq '.red_reasons | length' "$RECORD_READ")" -eq 0 ] || refuse 'red reason recorded'
[ "$CLASS" != yellow ] || [ "$switch" = green,yellow ] || refuse 'yellow not enabled'
[ "$(jq -r .verify_head "$RECORD_READ")" = "$HEAD" ] || refuse 'verification at another head'

VERIFY_FILE=$(jq -r .verify_receipt "$RECORD_READ")
case "$VERIFY_FILE" in *"/../"* | *"/./"* | *$'\n'*) refuse 'unsafe verify receipt path' ;; esac
case "$VERIFY_FILE" in "$FM_HOME/data/$TASK_ID/"*) ;; *) refuse 'verify receipt outside task data' ;; esac
[ -f "$VERIFY_FILE" ] && [ ! -L "$VERIFY_FILE" ] || refuse 'missing verify receipt'
TASK_DATA_REAL=$(cd -P "$FM_HOME/data/$TASK_ID" 2>/dev/null && pwd -P) || refuse 'task data unreadable'
VERIFY_DIR_REAL=$(cd -P "$(dirname "$VERIFY_FILE")" 2>/dev/null && pwd -P) || refuse 'verify receipt directory unreadable'
case "$VERIFY_DIR_REAL" in "$TASK_DATA_REAL" | "$TASK_DATA_REAL"/*) ;; *) refuse 'verify receipt outside task data' ;; esac
VERIFY_READ=$(mktemp "${TMPDIR:-/tmp}/fm-merge-verify.XXXXXX" 2>/dev/null) || refuse 'verify receipt snapshot unavailable'
cp "$VERIFY_FILE" "$VERIFY_READ" 2>/dev/null || refuse 'verify receipt unreadable'
VERIFY_HASH=$(shasum -a 256 "$VERIFY_READ" 2>/dev/null | awk '{print $1}') || refuse 'verify receipt unreadable'
[ "$VERIFY_HASH" = "$(jq -r .verify_sha256 "$RECORD_READ")" ] || refuse 'edited verify receipt'
jq -e -s --arg head "$HEAD" --arg run "$RUN_ID" '
  length == 1 and (.[0] |
    type == "object" and .head_sha == $head and .pipeline_run == $run and
    .repro_exit_code == 0 and .verify_exit_code == 0)
' "$VERIFY_READ" >/dev/null 2>&1 || refuse 'verify receipt failed or stale'

api_read() {
  gh api --hostname github.com "$1" 2>/dev/null || return 1
}
PR_API="/repos/$REPO/pulls/$PR_NUMBER"
pr=$(api_read "$PR_API") || refuse 'PR read failed'
BASE_SHA=$(printf '%s' "$pr" | jq -r '.base.sha // empty')
[[ "$BASE_SHA" =~ ^[0-9a-f]{40}$ ]] || refuse 'invalid PR base head'
BASE_PATH=$(printf '%s' "$BASE_BRANCH" | jq -sRr @uri)
read_live_base_tip() {
  local branch tip
  branch=$(api_read "/repos/$REPO/branches/$BASE_PATH") || refuse 'live base branch unreadable'
  tip=$(printf '%s' "$branch" | jq -r '.commit.sha // empty')
  [[ "$tip" =~ ^[0-9a-f]{40}$ ]] || refuse 'live base branch unreadable'
  [ "$tip" = "$BASE_SHA" ] || refuse "base moved, rebase and re-validate live=$tip expected=$BASE_SHA"
}
read_live_base_tip
pr_shape() {
  jq -e --arg head "$HEAD" --arg id "$TICKET_ID" --arg base "$BASE_BRANCH" --arg base_sha "$BASE_SHA" --arg close "$CLOSE_WORD" '
    .state == "open" and .draft == false and .mergeable == true and
    .base.ref == $base and .base.sha == $base_sha and .head.sha == $head and
    (.head.ref | test("(^|/)" + $id + "(-|$)"; "i")) and
    (.title | endswith("(" + $id + ")")) and
    (.body | type == "string" and test("(^|\\n)" + $close + " " + $id + "(\\n|$)")) and
    ([.body | match("<!-- no-mistakes-pipeline-attestation:v1 (\\{[^\n]*\\}) -->"; "g") | .captures[0].string]
      | length == 1 and (.[0] | (try fromjson catch null) |
        type == "object" and .head_sha == $head and (.steps | type == "array" and
          ([.[].step] | sort) == ["ci", "document", "intent", "lint", "pr", "push", "rebase", "review", "test"] and
          all(type == "object" and (keys - ["status", "step"] | length == 0) and
            if .step == "pr" then .status | IN("running", "completed")
            elif .step == "ci" then .status | IN("pending", "running", "completed")
            else .status == "completed" end)))) and
    ((.labels // []) | all(.name | test("\\bhold\\b"; "i") | not)) and
    (.changed_files | type == "number" and . >= 1 and . <= 10) and
    (.additions | type == "number" and . >= 0) and
    (.deletions | type == "number" and . >= 0)
  ' >/dev/null 2>&1
}
printf '%s' "$pr" | pr_shape || refuse 'PR head, shape, or hold failed'
FILE_COUNT=$(printf '%s' "$pr" | jq -r .changed_files)
CHANGED_LINES=$(printf '%s' "$pr" | jq '.additions + .deletions')
[ "$FILE_COUNT" -le "$(jq -r .green_max_files "$CONFIG_READ")" ] &&
  [ "$CHANGED_LINES" -le "$(jq -r .green_max_lines "$CONFIG_READ")" ] || refuse 'green size limit exceeded'
if [ "$CLASS" = yellow ]; then
  [ "$FILE_COUNT" -le "$(jq -r .yellow_max_files "$CONFIG_READ")" ] &&
    [ "$CHANGED_LINES" -le "$(jq -r .yellow_max_lines "$CONFIG_READ")" ] || refuse 'LOW yellow size limit exceeded'
fi

comparison=$(api_read "/repos/$REPO/compare/$BASE_SHA...$HEAD?per_page=100") || refuse 'pinned comparison read failed'
printf '%s' "$comparison" | jq -e --arg base "$BASE_SHA" --argjson count "$FILE_COUNT" '
  .status == "ahead" and .merge_base_commit.sha == $base and
  (.files | type == "array" and length == $count)
' >/dev/null 2>&1 || refuse 'incomplete pinned comparison'
files=$(printf '%s' "$comparison" | jq -c .files) || refuse 'pinned comparison files unreadable'
encoded_files=$(printf '%s' "$files" | jq -r '.[] | @base64') || refuse 'pinned comparison files unreadable'
inspected=0
sql_separator='([[:space:]]|/\*[^*]*\*+([^/*][^*]*\*+)*/)+'
sql_deletion_pattern='(^|[^[:alnum:]_])((DELETE'"$sql_separator"'FROM|DROP'"$sql_separator"'(TABLE|SCHEMA|DATABASE|INDEX|COLUMN|VIEW|MATERIALIZED'"$sql_separator"'VIEW))([^[:alnum:]_]|$)|TRUNCATE'"$sql_separator"'(TABLE'"$sql_separator"')?["`]?[[:alpha:]_])'
sql_alter_drop_pattern='(^|[^[:alnum:]_])ALTER'"$sql_separator"'TABLE'"$sql_separator"'[^;]*'"$sql_separator"'DROP'"$sql_separator"'(COLUMN'"$sql_separator"')?["`]?[[:alpha:]_]'
while IFS= read -r encoded; do
  item=$(printf '%s' "$encoded" | base64 -d 2>/dev/null) || refuse 'invalid PR file record'
  printf '%s' "$item" | jq -e '.filename | type == "string" and (test("[[:cntrl:]]") | not)' >/dev/null 2>&1 || refuse 'unsafe changed path'
  path=$(printf '%s' "$item" | jq -r .filename)
  status=$(printf '%s' "$item" | jq -r .status)
  previous=$(printf '%s' "$item" | jq -r '.previous_filename // "null"')
  patch=$(printf '%s' "$item" | jq -r '.patch // "null"')
  [ -n "$path" ] || refuse 'invalid changed path'
  case "$path" in /* | *../* | *$'\n'* | *$'\t'*) refuse 'unsafe changed path' ;; esac
  red=$(printf '%s' "$path" | jq -R --slurpfile cfg "$CONFIG_READ" '. as $path | any($cfg[0].red_paths[]; . as $re | $path | test($re; "i"))' 2>/dev/null) || refuse 'red-path policy unreadable'
  case "$red" in true) refuse 'red path in diff' ;; false) ;; *) refuse 'red-path policy unreadable' ;; esac
  [ "$patch" != null ] || refuse 'missing textual diff'
  case "$status" in added | modified) ;; *) refuse 'deletion or rename in diff' ;; esac
  [ "$previous" = null ] || refuse 'renamed path in diff'
  printf '%s' "$path" | jq -R -e --slurpfile cfg "$CONFIG_READ" '. as $path | any($cfg[0].allowed_paths[]; . as $re | $path | test($re; "i"))' >/dev/null 2>&1 || refuse 'diff outside configured positive scope'
  added=$(printf '%s\n' "$patch" | awk '/^\+/ { print substr($0, 2) }')
  sql_status=0
  printf '%s\n' "$added" | grep -Ei -e "$sql_deletion_pattern" -e "$sql_alter_drop_pattern" >/dev/null || sql_status=$?
  case "$sql_status" in 0) refuse 'deletion SQL in diff' ;; 1) ;; *) refuse 'deletion SQL scan failed' ;; esac
  inspected=$((inspected + 1))
done <<< "$encoded_files"
[ "$inspected" -eq "$FILE_COUNT" ] || refuse 'pinned comparison file count changed'

check_names=$(jq -r '.checks[]' "$CONFIG_READ") || refuse 'required checks unreadable'
check_count=$(jq '.checks | length' "$CONFIG_READ") || refuse 'required checks unreadable'
read_required_checks() {
  local checks name inspected_checks=0
  checks=$(api_read "/repos/$REPO/commits/$HEAD/check-runs?per_page=100") || refuse 'check-runs read failed'
  printf '%s' "$checks" | jq -e '.total_count == (.check_runs | length) and .total_count <= 100' >/dev/null 2>&1 || refuse 'incomplete check-run list'
  while IFS= read -r name; do
    printf '%s' "$checks" | jq -e --arg name "$name" --arg head "$HEAD" --argjson app "$CHECK_APP" '
      [.check_runs[] | select(.name == $name and .head_sha == $head and .app.id == $app)]
      | length > 0 and (max_by(.id) | .status == "completed" and .conclusion == "success")
    ' >/dev/null 2>&1 || refuse "required check $name not green at head"
    inspected_checks=$((inspected_checks + 1))
  done <<< "$check_names"
  [ "$inspected_checks" -eq "$check_count" ] || refuse 'required checks incomplete'
}
read_required_checks

pipeline=$(no-mistakes axi status --run "$RUN_ID" 2>/dev/null) || refuse 'no-mistakes run unreadable'
pipeline_field_equals() {
  printf '%s\n' "$pipeline" | grep -Fqx -e "  $1: $2" -e "  $1: \"$2\""
}
pipeline_field_equals id "$RUN_ID" || refuse 'foreign pipeline run'
pipeline_field_equals branch "$TASK_BRANCH" || refuse 'pipeline bound to another task branch'
pipeline_field_equals head_sha "$HEAD" || refuse 'pipeline at another head'
pipeline_field_equals pr "$PR_URL" || refuse 'pipeline for another PR'
pipeline_field_equals status running || refuse 'pipeline not in CI-ready monitor'
NM_DB="${NM_HOME:-$HOME/.no-mistakes}/state.sqlite"
[ -f "$NM_DB" ] || refuse 'no-mistakes step records unreadable'
sqlite_read() { sqlite3 -readonly -batch -noheader -separator '|' -init /dev/null "$NM_DB" "$1"; }
sqlite_read 'SELECT approval_reason FROM step_results LIMIT 0' >/dev/null 2>&1 || refuse 'no-mistakes v1.84.0+ approval_reason capability required'
sqlite_read 'SELECT ci_ready_at, last_pushed_at, last_pushed_sha, review_approved_head_sha FROM runs LIMIT 0' >/dev/null 2>&1 || refuse 'no-mistakes v1.84.0+ CI readiness capability required'
check_pipeline_evidence() {
  local evidence ready count ci_running unfinished waived
  evidence=$(sqlite_read "SELECT
    (SELECT count(*) FROM runs WHERE id = '$RUN_ID' AND status = 'running' AND branch = '$TASK_BRANCH' AND head_sha = '$HEAD' AND pr_url = '$PR_URL' AND review_approved_head_sha = '$HEAD' AND last_pushed_sha = '$HEAD' AND last_pushed_at > 0 AND ci_ready_at >= last_pushed_at),
    count(*),
    coalesce(sum(step_name = 'ci' AND status = 'running'), 0),
    coalesce(sum(step_name != 'ci' AND status != 'completed'), 0),
    coalesce(sum(trim(coalesce(override_reason, '')) != '' OR trim(coalesce(skip_reason, '')) != '' OR trim(coalesce(approval_reason, '')) != ''), 0)
    FROM step_results WHERE run_id = '$RUN_ID'" 2>/dev/null) || refuse 'no-mistakes step records unreadable'
  case "$evidence" in '' | *$'\n'*) refuse 'no-mistakes step records unreadable' ;; esac
  IFS='|' read -r ready count ci_running unfinished waived <<< "$evidence"
  [ "$ready" = 1 ] || refuse 'pipeline not CI-ready at head'
  [[ "$count" =~ ^[0-9]+$ ]] && [ "$count" -ge 9 ] || refuse 'pipeline steps incomplete or waived'
  [ "$ci_running|$unfinished|$waived" = '1|0|0' ] || refuse 'pipeline steps incomplete or waived'
}
check_pipeline_evidence

"$SCRIPT_DIR/fm-merge-review.sh" covers "$PR_URL" >/dev/null 2>&1 || refuse 'merge review not configured'
read_merge_review() {
  local review
  review=$("$SCRIPT_DIR/fm-merge-review.sh" check "$PR_URL" --head "$HEAD" 2>/dev/null) || refuse 'merge review not approved'
  case "$review" in
    *$'\n'*) refuse 'merge review verdict not approved' ;;
    "merge-review: approved head=$HEAD "*" blocks=none "*) ;;
    *) refuse 'merge review verdict not approved' ;;
  esac
}
read_merge_review

read_vetoes() {
  local reviews comments inline
  reviews=$(api_read "$PR_API/reviews?per_page=100") || return 1
  comments=$(api_read "/repos/$REPO/issues/$PR_NUMBER/comments?per_page=100") || return 1
  inline=$(api_read "$PR_API/comments?per_page=100") || return 1
  printf '%s' "$reviews" | jq -e 'type == "array" and length < 100 and all(.user.type == "Bot" or (.state != "CHANGES_REQUESTED" and ((.body // "") | test("\\bhold\\b"; "i") | not)))' >/dev/null 2>&1 || return 1
  printf '%s\n%s' "$comments" "$inline" | jq -e -s 'length == 2 and all(type == "array" and length < 100 and all((.user.type == "Bot") or ((.body // "") | test("\\bhold\\b"; "i") | not)))' >/dev/null 2>&1 || return 1
}
read_vetoes || refuse 'human review or hold veto'

read_required_checks
read_merge_review

# The final local read closes the check/merge gap for switch, class and veto
# changes that occur during the expensive evidence reads. GitHub still owns the
# final head race through --expected-head and --match-head-commit.
now=$(read_switch)
[ "$now" = "$switch" ] || refuse 'automerge changed during gate'
[ "$(shasum -a 256 "$CONFIG" 2>/dev/null | awk '{print $1}')" = "$CONFIG_HASH" ] || refuse 'merge-gate config changed during gate'
[ "$(shasum -a 256 "$record_path" 2>/dev/null | awk '{print $1}')" = "$record_hash" ] || refuse 'merge record changed during gate'
pr=$(api_read "$PR_API") || refuse 'final PR read failed'
printf '%s' "$pr" | pr_shape || refuse 'final PR head, shape, or hold changed'
read_vetoes || refuse 'final human review or hold veto'
read_live_base_tip
now=$(read_switch)
[ "$now" = "$switch" ] || refuse 'automerge changed before merge'
[ "$(shasum -a 256 "$CONFIG" 2>/dev/null | awk '{print $1}')" = "$CONFIG_HASH" ] || refuse 'merge-gate config changed before merge'
[ "$(shasum -a 256 "$record_path" 2>/dev/null | awk '{print $1}')" = "$record_hash" ] || refuse 'merge record changed before merge'
[ "$(shasum -a 256 "$VERIFY_FILE" 2>/dev/null | awk '{print $1}')" = "$VERIFY_HASH" ] || refuse 'verify receipt changed before merge'
check_pipeline_evidence
merge_status=0
merged=$(FM_PR_MERGE_AUTOMERGE_SWITCH="$switch_path" FM_PR_MERGE_AUTOMERGE_EXPECTED="$switch" \
  FM_PR_MERGE_AUTOMERGE_CONFIG="$CONFIG" FM_PR_MERGE_AUTOMERGE_CONFIG_SHA256="$CONFIG_HASH" \
  FM_PR_MERGE_AUTOMERGE_RECORD="$record_path" FM_PR_MERGE_AUTOMERGE_RECORD_SHA256="$record_hash" \
  FM_PR_MERGE_AUTOMERGE_BASE_BRANCH="$BASE_BRANCH" FM_PR_MERGE_AUTOMERGE_BASE_SHA="$BASE_SHA" \
  FM_PR_MERGE_AUTOMERGE_RUN_ID="$RUN_ID" FM_PR_MERGE_AUTOMERGE_TASK_BRANCH="$TASK_BRANCH" \
  "$SCRIPT_DIR/fm-pr-merge.sh" "$TASK_ID" "$PR_URL" --expected-head "$HEAD" 2>&1) || merge_status=$?
readback="the merge command for $PR_URL failed, but the pull request reads back as state="
rest_readable=false
if [ "$merge_status" -ne 0 ]; then
  if outcome_pr=$(api_read "$PR_API"); then
    rest_readable=true
    actual_head=$(printf '%s' "$outcome_pr" | jq -r '.head.sha // empty')
    [[ "$actual_head" =~ ^[0-9a-f]{40}$ ]] || refuse 'failed merge head unreadable'
    [ "$actual_head" = "$HEAD" ] || refuse "merge outcome head changed actual=$actual_head expected=$HEAD"
    if printf '%s' "$outcome_pr" | jq -e '.state == "closed" and .merged == true' >/dev/null 2>&1; then
      printf 'merge-gate: merged %s head=%s\n' "$PR_URL" "$HEAD"
      exit 0
    fi
    if printf '%s\n' "$merged" | grep -Fq "actionable: ${readback}MERGED, merged=true,"; then
      refuse 'failed merge not confirmed landed'
    fi
  fi
fi
if [ "$merge_status" -eq 0 ] && printf '%s\n' "$merged" | grep -Fq "verified: $PR_URL is merged (state=MERGED, merged=true,"; then
  printf 'merge-gate: merged %s head=%s\n' "$PR_URL" "$HEAD"
  exit 0
fi
queue_reported=false
if printf '%s\n' "$merged" | grep -Fq -e "verified: $PR_URL is queued (state=OPEN, merged=false, isInMergeQueue=true)" -e "actionable: ${readback}OPEN, merged=false, isInMergeQueue=true"; then
  queue_reported=true
fi
if [ "$queue_reported" = true ] || { [ "$merge_status" -ne 0 ] && { [ "$rest_readable" = false ] || printf '%s' "$outcome_pr" | jq -e '.state == "open" and .merged == false' >/dev/null 2>&1; }; }; then
  # shellcheck disable=SC2016  # GraphQL variables are literal query syntax.
  queue=$(gh api --hostname github.com graphql \
    -f 'query=query($owner:String!,$repo:String!,$number:Int!){repository(owner:$owner,name:$repo){pullRequest(number:$number){state merged isInMergeQueue headRefOid}}}' \
    -f "owner=$PR_OWNER" -f "repo=$PR_REPO" -F "number=$PR_NUMBER" 2>/dev/null) || refuse 'merge queue unreadable'
  if printf '%s' "$queue" | jq -e --arg head "$HEAD" \
    '.data.repository.pullRequest | .state == "MERGED" and .merged == true and .headRefOid == $head' >/dev/null 2>&1; then
    printf 'merge-gate: merged %s head=%s\n' "$PR_URL" "$HEAD"
    exit 0
  fi
  if printf '%s' "$queue" | jq -e --arg head "$HEAD" \
    '.data.repository.pullRequest | .state == "OPEN" and .merged == false and .isInMergeQueue == true and .headRefOid == $head' \
    >/dev/null 2>&1; then
    printf 'merge-gate: queued %s head=%s\n' "$PR_URL" "$HEAD"
    exit 3
  fi
  if [ "$merge_status" -ne 0 ] && [ "$rest_readable" = false ]; then refuse 'failed merge outcome unreadable'; fi
  [ "$queue_reported" = false ] || refuse 'merge queue not confirmed'
fi
[ "$merge_status" -eq 0 ] || refuse 'pinned merge command failed'
refuse 'merge outcome unreadable'
