#!/usr/bin/env bash
# Dormant, fail-closed bug-bot merge entrypoint.
# Usage: fm-merge-gate.sh <ticket-id> <canonical GitHub PR URL>
#        fm-merge-gate.sh -h | --help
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
# repro_exit_code=0 and verify_exit_code=0; appended retry objects refuse.
# When merge-gate.json configures verification_proof (mode runner-attestation,
# ak-gate, or both, with a supervisor-private state_dir disjoint from
# $FM_HOME/data, $FM_HOME/state, and project_dir, optional check name, optional
# ak_gate_sha256 pin, and default require_protected_bubblewrap=true), the merge record must also bind
# proof_attestation and proof_attestation_sha256 (for runner-attestation/both)
# and/or proof_run_id (for ak-gate/both). Protected bubblewrap requires
# runner-attestation or both mode because AgentKit DecisionRecord JSON does
# not encode Bubblewrap provenance on its own. The gate verifies the
# content-addressed runner-verifier-attestation JSON at the exact clean head
# (supervisor-readback-bubblewrap-v3 provenance, distinct verifier and
# implementer seats, passing structured_result and regression_baseline with
# exit_status=0, plus check/run_id binding) and/or invokes
# `env -u NODE_OPTIONS node <ak_gate> check --evidence --dir
# <state_dir>/evidence --run <proof_run_id> --project <project_dir> --json`
# from `/` (refusing stderr note: lines and cross-binding receipt_id inside
# inputs.admitted in both mode), then rechecks those bindings and hashes
# immediately before invoking the merge helper.
# Without verification_proof, both local records are worker-attested; their
# existence is not a security boundary against a same-UID intake process. Live
# use must wait for credential isolation and a trusted evidence producer.
# The record and receipt are each hashed and validated from one snapshot, then
# their live hashes are compared again immediately before invoking the merge helper.
#
# This entrypoint reads the PR and human vetoes live, then reads changed files
# from GitHub's immutable base-SHA...head-SHA comparison. The captured base
# SHA must also equal the live base-branch tip before and after policy checks;
# a behind-base PR refuses until it is rebased and re-validated. The gate
# resolves the PR's no-mistakes run through its CLI; requires exact-head
# merge-review PASS; re-reads merge review after the veto read; then re-reads
# required checks, vetoes, mutable policy and the run's step records
# immediately before calling fm-pr-merge.sh with --expected-head. That helper
# repeats the same shared checks (fm-merge-gate-preconditions.sh) plus the live
# base tip just before forge submission and submits --match-head-commit. A remote veto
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
# reviewed head, by fm-pr-merge or, after a helper failure that followed its
# forge-submission marker, by GitHub's PR read (an unmarked failure refuses);
# exit 3 means GitHub accepted the PR into its merge queue, which may still
# land after this process exits. Every other outcome is a refusal.
set -euo pipefail

case "${1:-}" in
  -h | --help)
    sed -n '2,${/^#/!q;p;}' "$0" | sed 's/^# \{0,1\}//'
    exit 0
    ;;
esac

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=bin/fm-merge-gate-preconditions.sh
. "$SCRIPT_DIR/fm-merge-gate-preconditions.sh"
FM_HOME=${FM_HOME:-$(cd "$SCRIPT_DIR/.." && pwd)}
HANDOFF="$FM_HOME/data/bug-bot/handoff"
CONFIG="$FM_HOME/config/merge-gate.json"

refuse() {
  printf 'merge-gate: refused %s\n' "$1" >&2
  exit 1
}

[ "$#" -eq 2 ] || refuse 'usage: fm-merge-gate.sh <ticket-id> <PR URL>'
TICKET_ID=$1
PR_URL=$2
for tool in jq gh no-mistakes shasum base64; do
  command -v "$tool" >/dev/null 2>&1 || refuse "missing $tool"
done
command -v sqlite3 >/dev/null 2>&1 || command -v python3 >/dev/null 2>&1 || refuse 'missing sqlite3'
[ -d "$FM_HOME/config" ] && [ ! -L "$FM_HOME/config" ] || refuse 'merge-gate config absent'
[ -f "$CONFIG" ] && [ ! -L "$CONFIG" ] || refuse 'merge-gate config absent'
CONFIG_READ=$(mktemp "${TMPDIR:-/tmp}/fm-merge-gate.XXXXXX" 2>/dev/null) || refuse 'merge-gate config snapshot unavailable'
VERIFY_READ=
RECORD_READ=
ATTEMPT_FILE=
trap 'rm -f "$CONFIG_READ" "$VERIFY_READ" "$RECORD_READ" "$ATTEMPT_FILE"' EXIT
cp "$CONFIG" "$CONFIG_READ" 2>/dev/null || refuse 'merge-gate config unreadable'
CONFIG_HASH=$(shasum -a 256 "$CONFIG_READ" 2>/dev/null | awk '{print $1}') || refuse 'merge-gate config unreadable'
[ "$(shasum -a 256 "$CONFIG" 2>/dev/null | awk '{print $1}')" = "$CONFIG_HASH" ] || refuse 'merge-gate config changed during gate'
jq -e -s '
  length == 1 and (.[0] |
    type == "object" and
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
    (.yellow_max_files | type == "number" and . == floor and . > 0 and . <= 3) and
    (.yellow_max_lines <= .green_max_lines) and
    (.yellow_max_files <= .green_max_files))
' "$CONFIG_READ" >/dev/null 2>&1 || refuse 'invalid merge-gate config'
fm_merge_gate_validate_proof_config "$CONFIG_READ" "$FM_HOME" || refuse "$(fm_merge_gate_error)"
PROOF_GATE_HASH=$FM_MERGE_GATE_PROOF_AK_GATE_SHA256
REPO=$(jq -r .repository "$CONFIG_READ")
PR_OWNER=${REPO%%/*}
PR_REPO=${REPO#*/}
PREFIX=$(jq -r .ticket_prefix "$CONFIG_READ")
BASE_BRANCH=$(jq -r .base_branch "$CONFIG_READ")
CLOSE_WORD=$(jq -r .closing_keyword "$CONFIG_READ")
[[ "$TICKET_ID" =~ ^${PREFIX}-[0-9]+$ ]] || refuse 'invalid ticket ID'
PR_PREFIX="https://github.com/$REPO/pull/"
case "$PR_URL" in "$PR_PREFIX"*) PR_NUMBER=${PR_URL#"$PR_PREFIX"} ;; *) refuse 'PR outside configured repository' ;; esac
[[ "$PR_NUMBER" =~ ^[1-9][0-9]*$ ]] || refuse 'invalid PR number'
[ -x "$SCRIPT_DIR/fm-merge-review.sh" ] || refuse 'merge-review command unavailable'
[ -x "$SCRIPT_DIR/fm-pr-merge.sh" ] || refuse 'pinned merge command unavailable'

for d in "$FM_HOME/state" "$FM_HOME/data" "$FM_HOME/data/bug-bot" "$HANDOFF" "$HANDOFF/merge"; do
  [ ! -L "$d" ] || refuse 'symlinked handoff or state directory'
done
switch_path="$HANDOFF/automerge"
record_path="$HANDOFF/merge/$TICKET_ID.json"
fm_merge_gate_read_switch "$switch_path" || refuse "$(fm_merge_gate_error)"
switch=$FM_MERGE_GATE_SWITCH
[ "$switch" != off ] || refuse 'automerge off'
[ -f "$record_path" ] && [ ! -L "$record_path" ] || refuse 'missing merge record'
RECORD_READ=$(mktemp "${TMPDIR:-/tmp}/fm-merge-record.XXXXXX" 2>/dev/null) || refuse 'merge record snapshot unavailable'
cp "$record_path" "$RECORD_READ" 2>/dev/null || refuse 'merge record unreadable'
record_hash=$(shasum -a 256 "$RECORD_READ" 2>/dev/null | awk '{print $1}') || refuse 'merge record unreadable'
jq -e -s --arg url "$PR_URL" '
  length == 1 and (.[0] |
    type == "object" and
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
    (.verify_sha256 | type == "string" and test("^[0-9a-f]{64}$")))
' "$RECORD_READ" >/dev/null 2>&1 || refuse 'invalid merge record'
TASK_ID=$(jq -r .task_id "$RECORD_READ")
HEAD=$(jq -r .head_sha "$RECORD_READ")
CLASS=$(jq -r 'if .intake_class == "yellow" or .final_class == "yellow" then "yellow" else .final_class end' "$RECORD_READ")
RUN_ID=$(jq -r .pipeline_run "$RECORD_READ")
meta_path="$FM_HOME/state/$TASK_ID.meta"
[ -f "$meta_path" ] && [ ! -L "$meta_path" ] || refuse 'missing Firstmate task metadata'
meta_value() { awk -F= -v key="$1" 'index($0, "=") > 0 && $1 == key { sub(/^[^=]*=/, ""); val = $0; found = 1 } END { if (found) print val }' "$meta_path"; }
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
[ -d "$FM_HOME/data/$TASK_ID" ] && [ ! -L "$FM_HOME/data/$TASK_ID" ] || refuse 'task data unreadable'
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

PROOF_FILE=
PROOF_HASH=
PROOF_RUN_ID=
PROOF_ATT_RUN=
PROOF_AK_RCPT=
if [ "$FM_MERGE_GATE_PROOF_MODE" = ak-gate ] || [ "$FM_MERGE_GATE_PROOF_MODE" = both ]; then
  jq -e '
    .proof_run_id | type == "string" and test("^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$") and (contains("..") | not)
  ' "$RECORD_READ" >/dev/null 2>&1 || refuse 'missing verification proof run id in merge record'
  PROOF_RUN_ID=$(jq -r .proof_run_id "$RECORD_READ")
fi
if [ "$FM_MERGE_GATE_PROOF_MODE" = both ]; then
  PROOF_ATT_RUN=$PROOF_RUN_ID
fi
if [ "$FM_MERGE_GATE_PROOF_MODE" = runner-attestation ] || [ "$FM_MERGE_GATE_PROOF_MODE" = both ]; then
  jq -e '
    (.proof_attestation | type == "string" and length > 0) and
    (.proof_attestation_sha256 | type == "string" and test("^[0-9a-f]{64}$"))
  ' "$RECORD_READ" >/dev/null 2>&1 || refuse 'missing verification proof attestation in merge record'
  PROOF_FILE=$(jq -r .proof_attestation "$RECORD_READ")
  PROOF_HASH=$(jq -r .proof_attestation_sha256 "$RECORD_READ")
  fm_merge_gate_verify_attestation "$FM_MERGE_GATE_PROOF_STATE_DIR" "$PROOF_FILE" "$PROOF_HASH" "$HEAD" \
    "$FM_MERGE_GATE_PROOF_REQUIRE_BWRAP" "$PROOF_ATT_RUN" "$FM_MERGE_GATE_PROOF_CHECK" \
    || refuse "$(fm_merge_gate_error)"
  if [ "$FM_MERGE_GATE_PROOF_MODE" = both ]; then
    PROOF_AK_RCPT=$FM_MERGE_GATE_PROOF_RECEIPT_ID
  fi
fi
if [ "$FM_MERGE_GATE_PROOF_MODE" = ak-gate ] || [ "$FM_MERGE_GATE_PROOF_MODE" = both ]; then
  fm_merge_gate_verify_ak_gate "$FM_MERGE_GATE_PROOF_AK_GATE" "$FM_MERGE_GATE_PROOF_STATE_DIR" \
    "$PROOF_RUN_ID" "$FM_MERGE_GATE_PROOF_PROJECT_DIR" "$HEAD" \
    "$FM_MERGE_GATE_PROOF_REQUIRE_BWRAP" "$PROOF_AK_RCPT" \
    || refuse "$(fm_merge_gate_error)"
fi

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
sql_deletion_pattern='(^|[^[:alnum:]_])((DELETE'"$sql_separator"'((LOW_PRIORITY|QUICK|IGNORE)'"$sql_separator"')*([[:alpha:]_][[:alnum:]_$.]*'"$sql_separator"')?FROM|DROP'"$sql_separator"'((TEMPORARY'"$sql_separator"')?TABLE|SCHEMA|DATABASE|INDEX|COLUMN|VIEW|MATERIALIZED'"$sql_separator"'VIEW|POLICY|TRIGGER|FUNCTION|ROLE|OWNED))([^[:alnum:]_]|$)|TRUNCATE'"$sql_separator"'(TABLE'"$sql_separator"')?["`[]?[[:alpha:]_])'
sql_alter_drop_pattern='(^|[^[:alnum:]_])ALTER'"$sql_separator"'TABLE'"$sql_separator"'[^;]*'"$sql_separator"'DROP'"$sql_separator"'(COLUMN'"$sql_separator"')?["`[]?[[:alpha:]_]'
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
  grep -Ei -e "$sql_deletion_pattern" -e "$sql_alter_drop_pattern" <<<"$added" >/dev/null || sql_status=$?
  case "$sql_status" in 0) refuse 'deletion SQL in diff' ;; 1) ;; *) refuse 'deletion SQL scan failed' ;; esac
  inspected=$((inspected + 1))
done <<< "$encoded_files"
[ "$inspected" -eq "$FILE_COUNT" ] || refuse 'pinned comparison file count changed'

fm_merge_gate_required_checks "$REPO" "$HEAD" "$CONFIG_READ" || refuse "$(fm_merge_gate_error)"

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
[ -f "$NM_DB" ] && [ ! -L "$NM_DB" ] || refuse 'no-mistakes step records unreadable'
sqlite_read() { fm_merge_gate_sqlite_read "$NM_DB" "$1"; }
sqlite_read 'SELECT approval_reason FROM step_results LIMIT 0' >/dev/null 2>&1 || refuse 'no-mistakes v1.84.0+ approval_reason capability required'
sqlite_read 'SELECT ci_ready_at, last_pushed_at, last_pushed_sha, review_approved_head_sha FROM runs LIMIT 0' >/dev/null 2>&1 || refuse 'no-mistakes v1.84.0+ CI readiness capability required'
fm_merge_gate_pipeline_evidence "$NM_DB" "$RUN_ID" "$TASK_BRANCH" "$HEAD" "$PR_URL" || refuse "$(fm_merge_gate_error)"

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

fm_merge_gate_vetoes "$REPO" "$PR_NUMBER" || refuse "$(fm_merge_gate_error)"
read_merge_review

# The final local read closes the check/merge gap for switch, class and veto
# changes that occur during the expensive evidence reads. GitHub still owns the
# final head race through --expected-head and --match-head-commit.
fm_merge_gate_read_switch "$switch_path" || refuse "$(fm_merge_gate_error)"
now=$FM_MERGE_GATE_SWITCH
[ "$now" != off ] || refuse 'automerge off'
[ "$now" = "$switch" ] || refuse 'automerge changed during gate'
[ "$(shasum -a 256 "$CONFIG" 2>/dev/null | awk '{print $1}')" = "$CONFIG_HASH" ] || refuse 'merge-gate config changed during gate'
[ "$(shasum -a 256 "$record_path" 2>/dev/null | awk '{print $1}')" = "$record_hash" ] || refuse 'merge record changed during gate'
pr=$(api_read "$PR_API") || refuse 'final PR read failed'
printf '%s' "$pr" | pr_shape || refuse 'final PR head, shape, or hold changed'
read_live_base_tip
fm_merge_gate_pre_submit "$switch_path" "$switch" "$CONFIG" "$CONFIG_HASH" \
  "$record_path" "$record_hash" "$VERIFY_FILE" "$VERIFY_HASH" "$REPO" \
  "$PR_NUMBER" "$HEAD" "$NM_DB" "$RUN_ID" "$TASK_BRANCH" "$PR_URL" \
  "$PROOF_FILE" "$PROOF_HASH" "$PROOF_RUN_ID" "$FM_HOME" "$PROOF_GATE_HASH" \
  || refuse "$(fm_merge_gate_error)"
ATTEMPT_FILE=$(mktemp "${TMPDIR:-/tmp}/fm-merge-attempt.XXXXXX" 2>/dev/null) || refuse 'merge attempt marker unavailable'
merge_status=0
merged=$(FM_PR_MERGE_AUTOMERGE_SWITCH="$switch_path" FM_PR_MERGE_AUTOMERGE_EXPECTED="$switch" \
  FM_PR_MERGE_AUTOMERGE_CONFIG="$CONFIG" FM_PR_MERGE_AUTOMERGE_CONFIG_SHA256="$CONFIG_HASH" \
  FM_PR_MERGE_AUTOMERGE_RECORD="$record_path" FM_PR_MERGE_AUTOMERGE_RECORD_SHA256="$record_hash" \
  FM_PR_MERGE_AUTOMERGE_VERIFY_FILE="$VERIFY_FILE" FM_PR_MERGE_AUTOMERGE_VERIFY_SHA256="$VERIFY_HASH" \
  FM_PR_MERGE_AUTOMERGE_PROOF_FILE="$PROOF_FILE" FM_PR_MERGE_AUTOMERGE_PROOF_SHA256="$PROOF_HASH" \
  FM_PR_MERGE_AUTOMERGE_PROOF_RUN_ID="$PROOF_RUN_ID" \
  FM_PR_MERGE_AUTOMERGE_PROOF_GATE_SHA256="$PROOF_GATE_HASH" \
  FM_PR_MERGE_AUTOMERGE_ATTEMPT_FILE="$ATTEMPT_FILE" \
  FM_PR_MERGE_AUTOMERGE_BASE_BRANCH="$BASE_BRANCH" FM_PR_MERGE_AUTOMERGE_BASE_SHA="$BASE_SHA" \
  FM_PR_MERGE_AUTOMERGE_RUN_ID="$RUN_ID" FM_PR_MERGE_AUTOMERGE_TASK_BRANCH="$TASK_BRANCH" \
  "$SCRIPT_DIR/fm-pr-merge.sh" "$TASK_ID" "$PR_URL" --expected-head "$HEAD" 2>&1) || merge_status=$?
readback="the merge command for $PR_URL failed, but the pull request reads back as state="
rest_readable=false
if [ "$merge_status" -ne 0 ]; then
  [ -f "$ATTEMPT_FILE" ] && [ ! -L "$ATTEMPT_FILE" ] && [ "$(cat "$ATTEMPT_FILE" 2>/dev/null)" = attempted ] \
    || refuse 'pinned merge command refused before submission'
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
