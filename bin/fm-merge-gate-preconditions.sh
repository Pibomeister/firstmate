#!/usr/bin/env bash
# Shared mutable-evidence checks for the dormant bug-bot merge gate.
# Source this file. Call fm_merge_gate_pre_submit with the gate's bound paths,
# hashes, repository, PR, head, and no-mistakes run. On refusal it sets
# FM_MERGE_GATE_ERROR and returns nonzero. The gate and the helper call the
# same function so evidence changed during helper preflight cannot be trusted.

FM_MERGE_GATE_ERROR=
FM_MERGE_GATE_SWITCH=
FM_MERGE_GATE_PROOF_MODE=none
FM_MERGE_GATE_PROOF_STATE_DIR=
FM_MERGE_GATE_PROOF_AK_GATE=
FM_MERGE_GATE_PROOF_PROJECT_DIR=
FM_MERGE_GATE_PROOF_REQUIRE_BWRAP=true
FM_MERGE_GATE_EMPTY_DIFF='sha256:e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855'

fm_merge_gate_error() { printf '%s' "$FM_MERGE_GATE_ERROR"; }

fm_merge_gate_sqlite_read() { # <db> <sql>
  local db=$1 sql=$2
  [ -f "$db" ] || return 1
  if command -v sqlite3 >/dev/null 2>&1; then
    sqlite3 -readonly -batch -noheader -separator '|' -init /dev/null "$db" "$sql"
  elif command -v python3 >/dev/null 2>&1; then
    python3 - "$db" "$sql" <<'PY'
import sqlite3, sys
from pathlib import Path
db_path, sql = sys.argv[1], sys.argv[2]
uri = Path(db_path).resolve().as_uri() + "?mode=ro"
conn = sqlite3.connect(uri, uri=True, timeout=30)
try:
    cur = conn.execute(sql)
    for row in cur.fetchall():
        print("|".join("" if v is None else str(v) for v in row))
finally:
    conn.close()
PY
  else
    return 1
  fi
}

fm_merge_gate_path_safe_abs() { # <path>
  case "$1" in
    /*) ;;
    *) return 1 ;;
  esac
  case "$1" in
    *"/../"* | *"/./"* | *"/.." | *"/." | *$'\n'* | *$'\r'* | *$'\t'*) return 1 ;;
  esac
}

fm_merge_gate_path_disjoint() { # <real-a> <real-b>
  local a=${1%/} b=${2%/}
  [ "$a" != "$b" ] || return 1
  case "$a" in "$b"/*) return 1 ;; esac
  case "$b" in "$a"/*) return 1 ;; esac
}

fm_merge_gate_validate_proof_config() { # <config-snapshot> [fm-home]
  local config=$1 fm_home=${2:-} state_real home_real data_real
  FM_MERGE_GATE_ERROR=
  FM_MERGE_GATE_PROOF_MODE=none
  FM_MERGE_GATE_PROOF_STATE_DIR=
  FM_MERGE_GATE_PROOF_AK_GATE=
  FM_MERGE_GATE_PROOF_PROJECT_DIR=
  FM_MERGE_GATE_PROOF_REQUIRE_BWRAP=true
  if jq -e 'has("verification_proof") | not' "$config" >/dev/null 2>&1; then
    return 0
  fi
  jq -e '
    (.verification_proof | type == "object" and
      (keys - ["mode", "state_dir", "ak_gate", "project_dir", "require_protected_bubblewrap"] | length == 0) and
      (.mode | IN("runner-attestation", "ak-gate", "both")) and
      (.state_dir | type == "string" and test("^/") and (test("[[:cntrl:]]") | not)) and
      (if has("require_protected_bubblewrap") then (.require_protected_bubblewrap | type == "boolean") else true end) and
      (if .mode == "ak-gate" or .mode == "both" then
        (.ak_gate | type == "string" and test("^/") and (test("[[:cntrl:]]") | not)) and
        (.project_dir | type == "string" and test("^/") and (test("[[:cntrl:]]") | not))
      else
        (if has("ak_gate") then (.ak_gate | type == "string" and test("^/") and (test("[[:cntrl:]]") | not)) else true end) and
        (if has("project_dir") then (.project_dir | type == "string" and test("^/") and (test("[[:cntrl:]]") | not)) else true end)
      end))
  ' "$config" >/dev/null 2>&1 || { FM_MERGE_GATE_ERROR='invalid verification proof config'; return 1; }
  FM_MERGE_GATE_PROOF_MODE=$(jq -r '.verification_proof.mode' "$config" 2>/dev/null) \
    || { FM_MERGE_GATE_ERROR='invalid verification proof config'; return 1; }
  FM_MERGE_GATE_PROOF_STATE_DIR=$(jq -r '.verification_proof.state_dir' "$config" 2>/dev/null) \
    || { FM_MERGE_GATE_ERROR='invalid verification proof config'; return 1; }
  FM_MERGE_GATE_PROOF_AK_GATE=$(jq -r '.verification_proof.ak_gate // empty' "$config" 2>/dev/null) \
    || { FM_MERGE_GATE_ERROR='invalid verification proof config'; return 1; }
  FM_MERGE_GATE_PROOF_PROJECT_DIR=$(jq -r '.verification_proof.project_dir // empty' "$config" 2>/dev/null) \
    || { FM_MERGE_GATE_ERROR='invalid verification proof config'; return 1; }
  FM_MERGE_GATE_PROOF_REQUIRE_BWRAP=$(jq -r 'if .verification_proof | has("require_protected_bubblewrap") then (.verification_proof.require_protected_bubblewrap | tostring) else "true" end' "$config" 2>/dev/null) \
    || { FM_MERGE_GATE_ERROR='invalid verification proof config'; return 1; }
  fm_merge_gate_path_safe_abs "$FM_MERGE_GATE_PROOF_STATE_DIR" \
    || { FM_MERGE_GATE_ERROR='unsafe verification proof state dir'; return 1; }
  [ -d "$FM_MERGE_GATE_PROOF_STATE_DIR" ] && [ ! -L "$FM_MERGE_GATE_PROOF_STATE_DIR" ] \
    || { FM_MERGE_GATE_ERROR='verification proof state dir missing or symlink'; return 1; }
  state_real=$(cd -P "$FM_MERGE_GATE_PROOF_STATE_DIR" 2>/dev/null && pwd -P) \
    || { FM_MERGE_GATE_ERROR='verification proof state dir unreadable'; return 1; }
  if [ -n "$fm_home" ]; then
    home_real=$(cd -P "$fm_home" 2>/dev/null && pwd -P) \
      || { FM_MERGE_GATE_ERROR='verification proof home unreadable'; return 1; }
    if [ -d "$fm_home/data" ]; then
      data_real=$(cd -P "$fm_home/data" 2>/dev/null && pwd -P) \
        || { FM_MERGE_GATE_ERROR='verification proof home data unreadable'; return 1; }
    else
      data_real="${home_real%/}/data"
    fi
    fm_merge_gate_path_disjoint "$state_real" "$data_real" \
      || { FM_MERGE_GATE_ERROR='verification proof state dir overlaps task data'; return 1; }
  fi
  if [ "$FM_MERGE_GATE_PROOF_MODE" = ak-gate ] || [ "$FM_MERGE_GATE_PROOF_MODE" = both ]; then
    if ! fm_merge_gate_path_safe_abs "$FM_MERGE_GATE_PROOF_AK_GATE" \
      || ! fm_merge_gate_path_safe_abs "$FM_MERGE_GATE_PROOF_PROJECT_DIR"; then
      FM_MERGE_GATE_ERROR='unsafe verification proof gate or project path'
      return 1
    fi
    [ -f "$FM_MERGE_GATE_PROOF_AK_GATE" ] && [ ! -L "$FM_MERGE_GATE_PROOF_AK_GATE" ] \
      || { FM_MERGE_GATE_ERROR='verification proof gate script missing or symlink'; return 1; }
    [ -d "$FM_MERGE_GATE_PROOF_PROJECT_DIR" ] && [ ! -L "$FM_MERGE_GATE_PROOF_PROJECT_DIR" ] \
      || { FM_MERGE_GATE_ERROR='verification proof project dir missing or symlink'; return 1; }
  fi
}

fm_merge_gate_verify_attestation() { # <state-dir> <attestation-path> <expected-sha256> <head> <require-bwrap>
  local state_dir=$1 path=$2 expected_hash=$3 head=$4 require_bwrap=$5
  local att_dir att_dir_real file_dir_real base snap actual_hash
  FM_MERGE_GATE_ERROR=
  [[ "$expected_hash" =~ ^[0-9a-f]{64}$ ]] \
    || { FM_MERGE_GATE_ERROR='invalid verification proof attestation hash'; return 1; }
  fm_merge_gate_path_safe_abs "$path" \
    || { FM_MERGE_GATE_ERROR='unsafe verification proof attestation path'; return 1; }
  att_dir="${state_dir%/}/attestations"
  [ -d "$att_dir" ] && [ ! -L "$att_dir" ] \
    || { FM_MERGE_GATE_ERROR='verification proof attestations dir missing or symlink'; return 1; }
  case "$path" in "$att_dir/"*) ;; *) FM_MERGE_GATE_ERROR='verification proof attestation outside state dir'; return 1 ;; esac
  [ -f "$path" ] && [ ! -L "$path" ] \
    || { FM_MERGE_GATE_ERROR='verification proof attestation missing or symlink'; return 1; }
  att_dir_real=$(cd -P "$att_dir" 2>/dev/null && pwd -P) \
    || { FM_MERGE_GATE_ERROR='verification proof attestations dir unreadable'; return 1; }
  file_dir_real=$(cd -P "$(dirname "$path")" 2>/dev/null && pwd -P) \
    || { FM_MERGE_GATE_ERROR='verification proof attestation dir unreadable'; return 1; }
  [ "$file_dir_real" = "$att_dir_real" ] \
    || { FM_MERGE_GATE_ERROR='verification proof attestation outside attestations dir'; return 1; }
  base=$(basename "$path")
  [ "$base" = "${expected_hash}.json" ] \
    || { FM_MERGE_GATE_ERROR='verification proof attestation filename hash mismatch'; return 1; }
  snap=$(mktemp "${TMPDIR:-/tmp}/fm-merge-proof.XXXXXX" 2>/dev/null) \
    || { FM_MERGE_GATE_ERROR='verification proof snapshot unavailable'; return 1; }
  if ! cp "$path" "$snap" 2>/dev/null; then
    rm -f "$snap"
    FM_MERGE_GATE_ERROR='verification proof attestation unreadable'
    return 1
  fi
  actual_hash=$(shasum -a 256 "$snap" 2>/dev/null | awk '{print $1}') || actual_hash=
  if [ "$actual_hash" != "$expected_hash" ]; then
    rm -f "$snap"
    FM_MERGE_GATE_ERROR='verification proof attestation hash mismatch'
    return 1
  fi
  if ! jq -e -s --arg head "$head" --arg empty_diff "$FM_MERGE_GATE_EMPTY_DIFF" --arg require_bwrap "$require_bwrap" '
    length == 1 and (.[0] |
      type == "object" and
      .schema == "runner-verifier-attestation" and
      .recorded_by == "ak runner run-verify" and
      (.source_revision | type == "object" and .revision == $head and .diff_hash == $empty_diff) and
      .exit_status == 0 and
      (.verifier_seat | type == "string" and length > 0) and
      (.implementer_seat | type == "string" and length > 0) and
      .verifier_seat != .implementer_seat and
      (.verifier_seat as $ver | .implementer_seat as $impl |
        (.excluded_lineage | type == "array" and length > 0 and all(type == "string" and length > 0) and any(. == $impl) and all(. != $ver)) and
        (.build_implementer_seats | type == "array" and length > 0 and all(type == "string" and length > 0) and any(. == $impl) and all(. != $ver))) and
      (if $require_bwrap == "true" then
        .schema_version == 3 and
        .provenance == "supervisor-readback-bubblewrap-v3" and
        (.oracle_hash | type == "string" and test("^sha256:[0-9a-f]{64}$")) and
        (.structured_result | type == "object" and .status == "passed" and
          (.required | type == "array" and length > 0 and all(type == "string" and length > 0)))
      else
        (if has("structured_result") and .structured_result != null then
          (.structured_result | type == "object" and .status == "passed")
        else true end)
      end) and
      (if has("regression_baseline") and .regression_baseline != null then
        (.regression_baseline | type == "object" and
          (.revision | type == "string" and test("^[0-9a-f]{40}$") and . != $head) and
          (.outcome | type == "object" and .status == "passed"))
      else true end))
  ' "$snap" >/dev/null 2>&1; then
    rm -f "$snap"
    FM_MERGE_GATE_ERROR='verification proof attestation failed or invalid'
    return 1
  fi
  rm -f "$snap"
  fm_merge_gate_hash_matches "$path" "$expected_hash" \
    || { FM_MERGE_GATE_ERROR='verification proof attestation changed during check'; return 1; }
}

fm_merge_gate_verify_ak_gate() { # <ak-gate> <state-dir> <proof-run-id> <project-dir> <head> <require-bwrap>
  local ak_gate=$1 state_dir=$2 proof_run_id=$3 project_dir=$4 head=$5 require_bwrap=$6
  local ev_dir out rc=0
  FM_MERGE_GATE_ERROR=
  command -v node >/dev/null 2>&1 \
    || { FM_MERGE_GATE_ERROR='node required for verification proof gate'; return 1; }
  [[ "$proof_run_id" =~ ^[A-Za-z0-9._-]+$ ]] && [[ "$proof_run_id" != *..* ]] \
    || { FM_MERGE_GATE_ERROR='invalid verification proof run id'; return 1; }
  ev_dir="${state_dir%/}/evidence"
  [ -d "$ev_dir" ] && [ ! -L "$ev_dir" ] \
    || { FM_MERGE_GATE_ERROR='verification proof evidence dir missing or symlink'; return 1; }
  out=$(cd / && node "$ak_gate" check --evidence --dir "$ev_dir" --run "$proof_run_id" --project "$project_dir" --json 2>/dev/null) || rc=$?
  [ "$rc" -eq 0 ] || { FM_MERGE_GATE_ERROR='agentkit verification proof gate refused'; return 1; }
  printf '%s' "$out" | jq -e -s --arg head "$head" --arg run "$proof_run_id" \
    --arg empty_diff "$FM_MERGE_GATE_EMPTY_DIFF" --arg require_bwrap "$require_bwrap" '
    length == 1 and (.[0] |
      type == "object" and
      .run_id == $run and
      .outcome == "allowed" and
      (.head | type == "object" and .revision == $head and .diff_hash == $empty_diff) and
      (.reasons | type == "array" and all(type == "object" and .code == "coverage-limit")) and
      (.inputs | type == "object" and (.evidence | type == "array" and length > 0) and
        (if $require_bwrap == "true" then (.admitted | type == "array" and length > 0) else true end)))
  ' >/dev/null 2>&1 || { FM_MERGE_GATE_ERROR='agentkit verification proof decision invalid'; return 1; }
}

fm_merge_gate_read_switch() { # <path>
  local encoded
  FM_MERGE_GATE_ERROR=
  FM_MERGE_GATE_SWITCH=
  [ -f "$1" ] && [ ! -L "$1" ] || { FM_MERGE_GATE_ERROR='automerge off or unreadable'; return 1; }
  encoded=$(base64 < "$1" 2>/dev/null) || { FM_MERGE_GATE_ERROR='automerge unreadable'; return 1; }
  case "$encoded" in
    Z3JlZW4= | Z3JlZW4K) FM_MERGE_GATE_SWITCH=green ;;
    Z3JlZW4seWVsbG93 | Z3JlZW4seWVsbG93Cg==) FM_MERGE_GATE_SWITCH=green,yellow ;;
    b2Zm | b2ZmCg==) FM_MERGE_GATE_SWITCH=off ;;
    *) FM_MERGE_GATE_ERROR='invalid automerge switch'; return 1 ;;
  esac
}

fm_merge_gate_required_checks() { # <owner/repo> <head> <config>
  local repo=$1 head=$2 config=$3 app names expected checks name inspected=0
  app=$(jq -r .check_app_id "$config" 2>/dev/null) || { FM_MERGE_GATE_ERROR='required checks unreadable'; return 1; }
  names=$(jq -r '.checks[]' "$config" 2>/dev/null) || { FM_MERGE_GATE_ERROR='required checks unreadable'; return 1; }
  expected=$(jq '.checks | length' "$config" 2>/dev/null) || { FM_MERGE_GATE_ERROR='required checks unreadable'; return 1; }
  checks=$(gh api --hostname github.com "/repos/$repo/commits/$head/check-runs?per_page=100" 2>/dev/null) \
    || { FM_MERGE_GATE_ERROR='check-runs read failed'; return 1; }
  printf '%s' "$checks" | jq -e '.total_count == (.check_runs | length) and .total_count <= 100' >/dev/null 2>&1 \
    || { FM_MERGE_GATE_ERROR='incomplete check-run list'; return 1; }
  while IFS= read -r name; do
    printf '%s' "$checks" | jq -e --arg name "$name" --arg head "$head" --argjson app "$app" '
      [.check_runs[] | select(.name == $name and .head_sha == $head and .app.id == $app)]
      | length > 0 and (max_by(.id) | .status == "completed" and .conclusion == "success")
    ' >/dev/null 2>&1 || { FM_MERGE_GATE_ERROR="required check $name not green at head"; return 1; }
    inspected=$((inspected + 1))
  done <<< "$names"
  [ "$inspected" -eq "$expected" ] || { FM_MERGE_GATE_ERROR='required checks incomplete'; return 1; }
}

fm_merge_gate_vetoes() { # <owner/repo> <PR number>
  local repo=$1 number=$2 reviews comments inline
  reviews=$(gh api --hostname github.com "/repos/$repo/pulls/$number/reviews?per_page=100" 2>/dev/null) \
    || { FM_MERGE_GATE_ERROR='human review or hold veto'; return 1; }
  comments=$(gh api --hostname github.com "/repos/$repo/issues/$number/comments?per_page=100" 2>/dev/null) \
    || { FM_MERGE_GATE_ERROR='human review or hold veto'; return 1; }
  inline=$(gh api --hostname github.com "/repos/$repo/pulls/$number/comments?per_page=100" 2>/dev/null) \
    || { FM_MERGE_GATE_ERROR='human review or hold veto'; return 1; }
  printf '%s' "$reviews" | jq -e 'type == "array" and length < 100 and all(.user.type == "Bot" or (.state != "CHANGES_REQUESTED" and ((.body // "") | test("\\bhold\\b"; "i") | not)))' >/dev/null 2>&1 \
    || { FM_MERGE_GATE_ERROR='human review or hold veto'; return 1; }
  printf '%s\n%s' "$comments" "$inline" | jq -e -s 'length == 2 and all(type == "array" and length < 100 and all((.user.type == "Bot") or ((.body // "") | test("\\bhold\\b"; "i") | not)))' >/dev/null 2>&1 \
    || { FM_MERGE_GATE_ERROR='human review or hold veto'; return 1; }
}

fm_merge_gate_hold_labels() { # <owner/repo> <PR number> <head>
  local pr
  pr=$(gh api --hostname github.com "/repos/$1/pulls/$2" 2>/dev/null) \
    || { FM_MERGE_GATE_ERROR='final PR head, shape, or hold changed'; return 1; }
  printf '%s' "$pr" | jq -e --arg head "$3" '
    .head.sha == $head and ((.labels // []) | all(.name | test("\\bhold\\b"; "i") | not))
  ' >/dev/null 2>&1 || { FM_MERGE_GATE_ERROR='final PR head, shape, or hold changed'; return 1; }
}

fm_merge_gate_pipeline_evidence() { # <db> <run> <branch> <head> <PR URL>
  local db=$1 run=$2 branch=$3 head=$4 url=$5 evidence ready count ci_running unfinished waived
  [ -f "$db" ] || { FM_MERGE_GATE_ERROR='no-mistakes step records unreadable'; return 1; }
  evidence=$(fm_merge_gate_sqlite_read "$db" "SELECT
    (SELECT count(*) FROM runs WHERE id = '$run' AND status = 'running' AND branch = '$branch' AND head_sha = '$head' AND pr_url = '$url' AND review_approved_head_sha = '$head' AND last_pushed_sha = '$head' AND last_pushed_at > 0 AND ci_ready_at >= last_pushed_at),
    count(*),
    coalesce(sum(step_name = 'ci' AND status = 'running'), 0),
    coalesce(sum(step_name != 'ci' AND status != 'completed'), 0),
    coalesce(sum(trim(coalesce(override_reason, '')) != '' OR trim(coalesce(skip_reason, '')) != '' OR trim(coalesce(approval_reason, '')) != ''), 0)
    FROM step_results WHERE run_id = '$run'" 2>/dev/null) \
    || { FM_MERGE_GATE_ERROR='no-mistakes step records unreadable'; return 1; }
  case "$evidence" in '' | *$'\n'*) FM_MERGE_GATE_ERROR='no-mistakes step records unreadable'; return 1 ;; esac
  IFS='|' read -r ready count ci_running unfinished waived <<< "$evidence"
  [ "$ready" = 1 ] || { FM_MERGE_GATE_ERROR='pipeline not CI-ready at head'; return 1; }
  [[ "$count" =~ ^[0-9]+$ ]] && [ "$count" -ge 9 ] \
    && [ "$ci_running|$unfinished|$waived" = '1|0|0' ] \
    || { FM_MERGE_GATE_ERROR='pipeline steps incomplete or waived'; return 1; }
}

fm_merge_gate_hash_matches() { # <path> <expected hash>
  local actual
  [ -f "$1" ] && [ ! -L "$1" ] && [ -n "$2" ] || return 1
  actual=$(shasum -a 256 "$1" 2>/dev/null | awk '{print $1}') || return 1
  [ "$actual" = "$2" ]
}

fm_merge_gate_pre_submit() { # <switch> <value> <config> <config-hash> <record> <record-hash> <receipt> <receipt-hash> <repo> <PR number> <head> <db> <run> <branch> <PR URL> [proof-file] [proof-hash] [proof-run-id] [fm-home]
  local switch_path=$1 value=$2 config=$3 config_hash=$4 record=$5 record_hash=$6
  local receipt=$7 receipt_hash=$8 repo=$9 number=${10} head=${11} db=${12}
  local run=${13} branch=${14} url=${15}
  local proof_file=${16:-} proof_hash=${17:-} proof_run_id=${18:-} fm_home=${19:-}
  local config_read snapshot_hash
  FM_MERGE_GATE_ERROR=
  config_read=$(mktemp "${TMPDIR:-/tmp}/fm-merge-config.XXXXXX" 2>/dev/null) \
    || { FM_MERGE_GATE_ERROR='merge-gate config snapshot unavailable'; return 1; }
  cp "$config" "$config_read" 2>/dev/null \
    || { rm -f "$config_read"; FM_MERGE_GATE_ERROR='merge-gate config unreadable'; return 1; }
  snapshot_hash=$(shasum -a 256 "$config_read" 2>/dev/null | awk '{print $1}') \
    || { rm -f "$config_read"; FM_MERGE_GATE_ERROR='merge-gate config unreadable'; return 1; }
  [ "$snapshot_hash" = "$config_hash" ] \
    || { rm -f "$config_read"; FM_MERGE_GATE_ERROR='merge-gate config changed before merge'; return 1; }
  if ! fm_merge_gate_validate_proof_config "$config_read" "$fm_home"; then rm -f "$config_read"; return 1; fi
  if ! fm_merge_gate_required_checks "$repo" "$head" "$config_read"; then rm -f "$config_read"; return 1; fi
  rm -f "$config_read"
  fm_merge_gate_hold_labels "$repo" "$number" "$head" || return 1
  fm_merge_gate_vetoes "$repo" "$number" || { FM_MERGE_GATE_ERROR='final human review or hold veto'; return 1; }
  fm_merge_gate_read_switch "$switch_path" || return 1
  [ "$FM_MERGE_GATE_SWITCH" != off ] || { FM_MERGE_GATE_ERROR='automerge off'; return 1; }
  [ "$FM_MERGE_GATE_SWITCH" = "$value" ] || { FM_MERGE_GATE_ERROR='automerge changed before merge'; return 1; }
  fm_merge_gate_hash_matches "$config" "$config_hash" || { FM_MERGE_GATE_ERROR='merge-gate config changed before merge'; return 1; }
  fm_merge_gate_hash_matches "$record" "$record_hash" || { FM_MERGE_GATE_ERROR='merge record changed before merge'; return 1; }
  fm_merge_gate_hash_matches "$receipt" "$receipt_hash" || { FM_MERGE_GATE_ERROR='verify receipt changed before merge'; return 1; }
  jq -e --arg head "$head" --arg run "$run" --arg receipt "$receipt" --arg hash "$receipt_hash" '
    .head_sha == $head and .pipeline_run == $run and
    .verify_receipt == $receipt and .verify_sha256 == $hash
  ' "$record" >/dev/null 2>&1 || { FM_MERGE_GATE_ERROR='merge record binding changed before merge'; return 1; }
  if [ "$FM_MERGE_GATE_PROOF_MODE" = runner-attestation ] || [ "$FM_MERGE_GATE_PROOF_MODE" = both ]; then
    [ -n "$proof_file" ] && [ -n "$proof_hash" ] \
      || { FM_MERGE_GATE_ERROR='verification proof attestation binding missing'; return 1; }
    jq -e --arg pf "$proof_file" --arg ph "$proof_hash" '
      .proof_attestation == $pf and .proof_attestation_sha256 == $ph
    ' "$record" >/dev/null 2>&1 || { FM_MERGE_GATE_ERROR='merge record proof binding changed before merge'; return 1; }
    fm_merge_gate_verify_attestation "$FM_MERGE_GATE_PROOF_STATE_DIR" "$proof_file" "$proof_hash" "$head" "$FM_MERGE_GATE_PROOF_REQUIRE_BWRAP" || return 1
  fi
  if [ "$FM_MERGE_GATE_PROOF_MODE" = ak-gate ] || [ "$FM_MERGE_GATE_PROOF_MODE" = both ]; then
    [ -n "$proof_run_id" ] \
      || { FM_MERGE_GATE_ERROR='verification proof run binding missing'; return 1; }
    jq -e --arg prid "$proof_run_id" '
      .proof_run_id == $prid
    ' "$record" >/dev/null 2>&1 || { FM_MERGE_GATE_ERROR='merge record proof run binding changed before merge'; return 1; }
    fm_merge_gate_verify_ak_gate "$FM_MERGE_GATE_PROOF_AK_GATE" "$FM_MERGE_GATE_PROOF_STATE_DIR" "$proof_run_id" "$FM_MERGE_GATE_PROOF_PROJECT_DIR" "$head" "$FM_MERGE_GATE_PROOF_REQUIRE_BWRAP" || return 1
  fi
  fm_merge_gate_pipeline_evidence "$db" "$run" "$branch" "$head" "$url"
}
