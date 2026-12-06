#!/usr/bin/env bash
# Shared mutable-evidence and verification-proof checks for the dormant bug-bot
# merge gate.
# Source this file. Call fm_merge_gate_validate_proof_config,
# fm_merge_gate_verify_attestation, fm_merge_gate_verify_ak_gate, and
# fm_merge_gate_pre_submit with the gate's bound paths, hashes, repository, PR,
# head, no-mistakes run, and optional verification_proof bindings
# ([proof-file] [proof-hash] [proof-run-id] [fm-home] [proof-gate-hash]). On
# refusal every
# helper sets FM_MERGE_GATE_ERROR and returns nonzero. The gate and
# fm-pr-merge.sh call the same fm_merge_gate_pre_submit function so evidence
# changed during helper preflight cannot be trusted.

FM_MERGE_GATE_ERROR=
FM_MERGE_GATE_SWITCH=
FM_MERGE_GATE_PROOF_MODE=none
FM_MERGE_GATE_PROOF_STATE_DIR=
FM_MERGE_GATE_PROOF_AK_GATE=
FM_MERGE_GATE_PROOF_AK_GATE_SHA256=
FM_MERGE_GATE_PROOF_PROJECT_DIR=
FM_MERGE_GATE_PROOF_REQUIRE_BWRAP=true
FM_MERGE_GATE_PROOF_CHECK=
FM_MERGE_GATE_PROOF_RECEIPT_ID=
FM_MERGE_GATE_EMPTY_DIFF='sha256:e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855'

fm_merge_gate_error() { printf '%s' "$FM_MERGE_GATE_ERROR"; }

fm_merge_gate_sqlite_read() { # <db> <sql>
  local db=$1 sql=$2
  [ -f "$db" ] && [ ! -L "$db" ] || return 1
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
  # Reject root-only, trailing slash (which resolves leaf symlinks in POSIX lstat),
  # duplicate slashes, traversal segments, and whitespace control characters.
  case "$1" in
    /|*/) return 1 ;;
    *"//"* | *"/../"* | *"/./"* | *"/.." | *"/." | *$'\n'* | *$'\r'* | *$'\t'*) return 1 ;;
  esac
}

fm_merge_gate_path_disjoint() { # <real-a> <real-b>
  local a=${1%/} b=${2%/}
  [ "$a" != "$b" ] || return 1
  case "$a" in "$b"/*) return 1 ;; esac
  case "$b" in "$a"/*) return 1 ;; esac
}

fm_merge_gate_dir_owner_private() { # <dir>
  local dir=$1 uid meta owner mode
  [ -d "$dir" ] && [ ! -L "$dir" ] || return 1
  uid=$(id -u 2>/dev/null) || return 1
  if command -v python3 >/dev/null 2>&1; then
    python3 - "$dir" "$uid" 2>/dev/null <<'PY'
import os, stat, sys
st = os.lstat(sys.argv[1])
uid = int(sys.argv[2])
if not stat.S_ISDIR(st.st_mode):
    sys.exit(1)
if st.st_uid != uid or (st.st_mode & 0o022) != 0:
    sys.exit(1)
PY
    return $?
  fi
  if meta=$(stat -c '%u:%a' "$dir" 2>/dev/null) || meta=$(stat -f '%u:%Lp' "$dir" 2>/dev/null); then
    owner=${meta%%:*}
    mode=${meta#*:}
    [ "$owner" = "$uid" ] || return 1
    [[ "$mode" =~ ^[0-7]+$ ]] || return 1
    [ $((8#$mode & 022)) -eq 0 ] || return 1
    return 0
  fi
  return 1
}

fm_merge_gate_path_owner_or_root_nonwritable() { # <path> <file|dir>
  local target=$1 kind=$2 uid meta owner mode
  case "$kind" in
    file) [ -f "$target" ] && [ ! -L "$target" ] || return 1 ;;
    dir) [ -d "$target" ] && [ ! -L "$target" ] || return 1 ;;
    *) return 1 ;;
  esac
  uid=$(id -u 2>/dev/null) || return 1
  if command -v python3 >/dev/null 2>&1; then
    python3 - "$target" "$uid" "$kind" 2>/dev/null <<'PY'
import os, stat, sys
st = os.lstat(sys.argv[1])
uid = int(sys.argv[2])
kind = sys.argv[3]
if kind == "file" and not stat.S_ISREG(st.st_mode):
    sys.exit(1)
if kind == "dir" and not stat.S_ISDIR(st.st_mode):
    sys.exit(1)
if st.st_uid not in (0, uid) or (st.st_mode & 0o022) != 0:
    sys.exit(1)
PY
    return $?
  fi
  if meta=$(stat -c '%u:%a' "$target" 2>/dev/null) || meta=$(stat -f '%u:%Lp' "$target" 2>/dev/null); then
    owner=${meta%%:*}
    mode=${meta#*:}
    [ "$owner" = 0 ] || [ "$owner" = "$uid" ] || return 1
    [[ "$mode" =~ ^[0-7]+$ ]] || return 1
    [ $((8#$mode & 022)) -eq 0 ] || return 1
    return 0
  fi
  return 1
}

fm_merge_gate_validate_proof_config() { # <config-snapshot> [fm-home]
  local config=$1 fm_home=${2:-} state_real home_real data_real state_fm_real proj_real gate_dir gate_dir_real gate_real pinned_gate_hash
  FM_MERGE_GATE_ERROR=
  FM_MERGE_GATE_PROOF_MODE=none
  FM_MERGE_GATE_PROOF_STATE_DIR=
  FM_MERGE_GATE_PROOF_AK_GATE=
  FM_MERGE_GATE_PROOF_AK_GATE_SHA256=
  FM_MERGE_GATE_PROOF_PROJECT_DIR=
  FM_MERGE_GATE_PROOF_REQUIRE_BWRAP=true
  FM_MERGE_GATE_PROOF_CHECK=
  jq -e -s 'length == 1 and (.[0] | type == "object")' "$config" >/dev/null 2>&1 \
    || { FM_MERGE_GATE_ERROR='invalid verification proof config'; return 1; }
  if jq -e -s 'length == 1 and (.[0] | has("verification_proof") | not)' "$config" >/dev/null 2>&1; then
    return 0
  fi
  jq -e -s '
    length == 1 and (.[0] | .verification_proof | type == "object" and
      (keys - ["mode", "state_dir", "ak_gate", "ak_gate_sha256", "project_dir", "require_protected_bubblewrap", "check"] | length == 0) and
      (.mode | IN("runner-attestation", "ak-gate", "both")) and
      (.state_dir | type == "string" and test("^/") and (test("[[:cntrl:]]") | not)) and
      (if has("require_protected_bubblewrap") then (.require_protected_bubblewrap | type == "boolean") else true end) and
      (if has("check") then (.check | type == "string" and length > 0 and (test("[[:cntrl:]]") | not)) else true end) and
      (if has("ak_gate_sha256") then (.ak_gate_sha256 | type == "string" and test("^[0-9a-f]{64}$")) else true end) and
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
  pinned_gate_hash=$(jq -r '.verification_proof.ak_gate_sha256 // empty' "$config" 2>/dev/null) \
    || { FM_MERGE_GATE_ERROR='invalid verification proof config'; return 1; }
  FM_MERGE_GATE_PROOF_PROJECT_DIR=$(jq -r '.verification_proof.project_dir // empty' "$config" 2>/dev/null) \
    || { FM_MERGE_GATE_ERROR='invalid verification proof config'; return 1; }
  FM_MERGE_GATE_PROOF_REQUIRE_BWRAP=$(jq -r 'if .verification_proof | has("require_protected_bubblewrap") then (.verification_proof.require_protected_bubblewrap | tostring) else "true" end' "$config" 2>/dev/null) \
    || { FM_MERGE_GATE_ERROR='invalid verification proof config'; return 1; }
  FM_MERGE_GATE_PROOF_CHECK=$(jq -r '.verification_proof.check // empty' "$config" 2>/dev/null) \
    || { FM_MERGE_GATE_ERROR='invalid verification proof config'; return 1; }
  # AgentKit DecisionRecord JSON does not encode Bubblewrap provenance on its own;
  # require_protected_bubblewrap=true requires runner-attestation or both.
  if [ "$FM_MERGE_GATE_PROOF_MODE" = ak-gate ] && [ "$FM_MERGE_GATE_PROOF_REQUIRE_BWRAP" = true ]; then
    FM_MERGE_GATE_ERROR='protected bubblewrap requires runner-attestation or both mode'
    return 1
  fi
  fm_merge_gate_path_safe_abs "$FM_MERGE_GATE_PROOF_STATE_DIR" \
    || { FM_MERGE_GATE_ERROR='unsafe verification proof state dir'; return 1; }
  [ -d "$FM_MERGE_GATE_PROOF_STATE_DIR" ] && [ ! -L "$FM_MERGE_GATE_PROOF_STATE_DIR" ] \
    || { FM_MERGE_GATE_ERROR='verification proof state dir missing or symlink'; return 1; }
  state_real=$(cd -P "$FM_MERGE_GATE_PROOF_STATE_DIR" 2>/dev/null && pwd -P) \
    || { FM_MERGE_GATE_ERROR='verification proof state dir unreadable'; return 1; }
  if [ "$FM_MERGE_GATE_PROOF_REQUIRE_BWRAP" = true ]; then
    fm_merge_gate_dir_owner_private "$FM_MERGE_GATE_PROOF_STATE_DIR" \
      || { FM_MERGE_GATE_ERROR='verification proof state dir must be owned and non-group/world-writable'; return 1; }
  fi
  data_real=
  if [ -n "$fm_home" ]; then
    home_real=$(cd -P "$fm_home" 2>/dev/null && pwd -P) \
      || { FM_MERGE_GATE_ERROR='verification proof home unreadable'; return 1; }
    if [ -d "$fm_home/data" ]; then
      data_real=$(cd -P "$fm_home/data" 2>/dev/null && pwd -P) \
        || { FM_MERGE_GATE_ERROR='verification proof home data unreadable'; return 1; }
    else
      data_real="${home_real%/}/data"
    fi
    if [ -d "$fm_home/state" ]; then
      state_fm_real=$(cd -P "$fm_home/state" 2>/dev/null && pwd -P) \
        || { FM_MERGE_GATE_ERROR='verification proof home state unreadable'; return 1; }
    else
      state_fm_real="${home_real%/}/state"
    fi
    fm_merge_gate_path_disjoint "$state_real" "$data_real" \
      || { FM_MERGE_GATE_ERROR='verification proof state dir overlaps task data'; return 1; }
    fm_merge_gate_path_disjoint "$state_real" "$state_fm_real" \
      || { FM_MERGE_GATE_ERROR='verification proof state dir overlaps home state'; return 1; }
  fi
  if [ "$FM_MERGE_GATE_PROOF_MODE" = ak-gate ] || [ "$FM_MERGE_GATE_PROOF_MODE" = both ]; then
    if ! fm_merge_gate_path_safe_abs "$FM_MERGE_GATE_PROOF_AK_GATE" \
      || ! fm_merge_gate_path_safe_abs "$FM_MERGE_GATE_PROOF_PROJECT_DIR"; then
      FM_MERGE_GATE_ERROR='unsafe verification proof gate or project path'
      return 1
    fi
    [ -f "$FM_MERGE_GATE_PROOF_AK_GATE" ] && [ ! -L "$FM_MERGE_GATE_PROOF_AK_GATE" ] \
      || { FM_MERGE_GATE_ERROR='verification proof gate script missing or symlink'; return 1; }
    gate_dir=$(dirname "$FM_MERGE_GATE_PROOF_AK_GATE")
    [ -d "$gate_dir" ] && [ ! -L "$gate_dir" ] \
      || { FM_MERGE_GATE_ERROR='verification proof gate dir missing or symlink'; return 1; }
    if ! fm_merge_gate_path_owner_or_root_nonwritable "$FM_MERGE_GATE_PROOF_AK_GATE" file \
      || ! fm_merge_gate_path_owner_or_root_nonwritable "$gate_dir" dir; then
      FM_MERGE_GATE_ERROR='verification proof gate script or dir must be owner/root and non-group/world-writable'
      return 1
    fi
    [ -d "$FM_MERGE_GATE_PROOF_PROJECT_DIR" ] && [ ! -L "$FM_MERGE_GATE_PROOF_PROJECT_DIR" ] \
      || { FM_MERGE_GATE_ERROR='verification proof project dir missing or symlink'; return 1; }
    proj_real=$(cd -P "$FM_MERGE_GATE_PROOF_PROJECT_DIR" 2>/dev/null && pwd -P) \
      || { FM_MERGE_GATE_ERROR='verification proof project dir unreadable'; return 1; }
    gate_dir_real=$(cd -P "$gate_dir" 2>/dev/null && pwd -P) \
      || { FM_MERGE_GATE_ERROR='verification proof gate dir unreadable'; return 1; }
    gate_real="${gate_dir_real%/}/$(basename "$FM_MERGE_GATE_PROOF_AK_GATE")"
    fm_merge_gate_path_disjoint "$state_real" "$proj_real" \
      || { FM_MERGE_GATE_ERROR='verification proof state dir overlaps project dir'; return 1; }
    fm_merge_gate_path_disjoint "$gate_real" "$proj_real" \
      || { FM_MERGE_GATE_ERROR='verification proof gate script inside project dir'; return 1; }
    if [ -n "$data_real" ]; then
      fm_merge_gate_path_disjoint "$gate_real" "$data_real" \
        || { FM_MERGE_GATE_ERROR='verification proof gate script inside task data'; return 1; }
    fi
    FM_MERGE_GATE_PROOF_AK_GATE_SHA256=$(shasum -a 256 "$FM_MERGE_GATE_PROOF_AK_GATE" 2>/dev/null | awk '{print $1}') \
      || { FM_MERGE_GATE_ERROR='verification proof gate script unreadable'; return 1; }
    [[ "$FM_MERGE_GATE_PROOF_AK_GATE_SHA256" =~ ^[0-9a-f]{64}$ ]] \
      || { FM_MERGE_GATE_ERROR='verification proof gate script unreadable'; return 1; }
    if [ -n "$pinned_gate_hash" ] && [ "$FM_MERGE_GATE_PROOF_AK_GATE_SHA256" != "$pinned_gate_hash" ]; then
      FM_MERGE_GATE_ERROR='verification proof gate script hash mismatch'
      return 1
    fi
  fi
}

fm_merge_gate_verify_attestation() { # <state-dir> <attestation-path> <expected-sha256> <head> <require-bwrap> [expected-run-id] [expected-check]
  local state_dir=$1 path=$2 expected_hash=$3 head=$4 require_bwrap=$5
  local expected_run_id=${6:-} expected_check=${7:-}
  local att_dir att_dir_real file_dir_real base snap actual_hash
  FM_MERGE_GATE_ERROR=
  FM_MERGE_GATE_PROOF_RECEIPT_ID=
  [[ "$expected_hash" =~ ^[0-9a-f]{64}$ ]] \
    || { FM_MERGE_GATE_ERROR='invalid verification proof attestation hash'; return 1; }
  fm_merge_gate_path_safe_abs "$path" \
    || { FM_MERGE_GATE_ERROR='unsafe verification proof attestation path'; return 1; }
  att_dir="${state_dir%/}/attestations"
  [ -d "$att_dir" ] && [ ! -L "$att_dir" ] \
    || { FM_MERGE_GATE_ERROR='verification proof attestations dir missing or symlink'; return 1; }
  if [ "$require_bwrap" = true ]; then
    fm_merge_gate_dir_owner_private "$att_dir" \
      || { FM_MERGE_GATE_ERROR='verification proof attestations dir must be owned and non-group/world-writable'; return 1; }
  fi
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
  if ! jq -e -s --arg head "$head" --arg empty_diff "$FM_MERGE_GATE_EMPTY_DIFF" \
    --arg require_bwrap "$require_bwrap" --arg exp_run "$expected_run_id" --arg exp_check "$expected_check" '
    length == 1 and (.[0] |
      type == "object" and
      .schema == "runner-verifier-attestation" and
      (.schema_version | IN(1, 3)) and
      .recorded_by == "ak runner run-verify" and
      (.run_id | type == "string" and test("^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$")) and
      (if $exp_run != "" then .run_id == $exp_run else true end) and
      (.receipt_id | type == "string" and length > 0) and
      (.check | type == "string" and length > 0) and
      (if $exp_check != "" then .check == $exp_check else true end) and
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
          .exit_status == 0 and
          (.revision | type == "string" and test("^[0-9a-f]{40}$") and . != $head) and
          (.outcome | type == "object" and .status == "passed"))
      else true end))
  ' "$snap" >/dev/null 2>&1; then
    rm -f "$snap"
    FM_MERGE_GATE_ERROR='verification proof attestation failed or invalid'
    return 1
  fi
  FM_MERGE_GATE_PROOF_RECEIPT_ID=$(jq -r .receipt_id "$snap" 2>/dev/null) || FM_MERGE_GATE_PROOF_RECEIPT_ID=
  rm -f "$snap"
  [ -n "$FM_MERGE_GATE_PROOF_RECEIPT_ID" ] \
    || { FM_MERGE_GATE_ERROR='verification proof attestation receipt id unreadable'; return 1; }
  fm_merge_gate_hash_matches "$path" "$expected_hash" \
    || { FM_MERGE_GATE_ERROR='verification proof attestation changed during check'; return 1; }
}

fm_merge_gate_verify_ak_gate() { # <ak-gate> <state-dir> <proof-run-id> <project-dir> <head> <require-bwrap> [expected-receipt-id]
  local ak_gate=$1 state_dir=$2 proof_run_id=$3 project_dir=$4 head=$5 require_bwrap=$6
  local expected_receipt_id=${7:-}
  local ev_dir err_file out rc=0
  FM_MERGE_GATE_ERROR=
  command -v node >/dev/null 2>&1 \
    || { FM_MERGE_GATE_ERROR='node required for verification proof gate'; return 1; }
  [[ "$proof_run_id" =~ ^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$ ]] && [[ "$proof_run_id" != *..* ]] \
    || { FM_MERGE_GATE_ERROR='invalid verification proof run id'; return 1; }
  ev_dir="${state_dir%/}/evidence"
  [ -d "$ev_dir" ] && [ ! -L "$ev_dir" ] \
    || { FM_MERGE_GATE_ERROR='verification proof evidence dir missing or symlink'; return 1; }
  if [ "$require_bwrap" = true ]; then
    fm_merge_gate_dir_owner_private "$ev_dir" \
      || { FM_MERGE_GATE_ERROR='verification proof evidence dir must be owned and non-group/world-writable'; return 1; }
  fi
  err_file=$(mktemp "${TMPDIR:-/tmp}/fm-merge-ak-err.XXXXXX" 2>/dev/null) \
    || { FM_MERGE_GATE_ERROR='verification proof stderr capture unavailable'; return 1; }
  out=$(cd / && env -u NODE_OPTIONS node "$ak_gate" check --evidence --dir "$ev_dir" --run "$proof_run_id" --project "$project_dir" --json 2>"$err_file") || rc=$?
  if [ "$rc" -ne 0 ]; then
    rm -f "$err_file"
    FM_MERGE_GATE_ERROR='agentkit verification proof gate refused'
    return 1
  fi
  if grep -Fq 'note:' "$err_file" 2>/dev/null; then
    rm -f "$err_file"
    FM_MERGE_GATE_ERROR='agentkit verification proof gate emitted non-proof note'
    return 1
  fi
  rm -f "$err_file"
  printf '%s' "$out" | jq -e -s --arg head "$head" --arg run "$proof_run_id" \
    --arg empty_diff "$FM_MERGE_GATE_EMPTY_DIFF" --arg require_bwrap "$require_bwrap" \
    --arg exp_rcpt "$expected_receipt_id" '
    length == 1 and (.[0] |
      type == "object" and
      .run_id == $run and
      .outcome == "allowed" and
      (.head | type == "object" and .revision == $head and .diff_hash == $empty_diff) and
      (.reasons | type == "array" and length == 0) and
      (.inputs | type == "object" and (.evidence | type == "array" and length > 0) and
        (if $exp_rcpt != "" then
          (.admitted | type == "array" and any(type == "object" and .id == $exp_rcpt))
        elif $require_bwrap == "true" then
          (.admitted | type == "array" and length > 0)
        else true end)))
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
  local db=$1 run=$2 branch=$3 head=$4 url=$5 evidence ready count ci_running ci_bad unfinished waived
  [ -f "$db" ] && [ ! -L "$db" ] || { FM_MERGE_GATE_ERROR='no-mistakes step records unreadable'; return 1; }
  [[ "$run" =~ ^[A-Za-z0-9-]+$ ]] \
    && [[ "$branch" =~ ^[A-Za-z0-9._/-]+$ ]] \
    && [[ "$head" =~ ^[0-9a-f]{40}$ ]] \
    && [[ "$url" =~ ^https://github\.com/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+/pull/[1-9][0-9]*$ ]] \
    || { FM_MERGE_GATE_ERROR='no-mistakes step records unreadable'; return 1; }
  evidence=$(fm_merge_gate_sqlite_read "$db" "SELECT
    (SELECT count(*) FROM runs WHERE id = '$run' AND status = 'running' AND branch = '$branch' AND head_sha = '$head' AND pr_url = '$url' AND review_approved_head_sha = '$head' AND last_pushed_sha = '$head' AND typeof(last_pushed_at) = 'integer' AND typeof(ci_ready_at) = 'integer' AND last_pushed_at > 0 AND ci_ready_at >= last_pushed_at),
    count(DISTINCT step_name),
    coalesce(sum(step_name = 'ci' AND status = 'running'), 0),
    coalesce(sum(step_name = 'ci' AND coalesce(status, '') != 'running'), 0),
    coalesce(sum(coalesce(step_name, '') != 'ci' AND coalesce(status, '') != 'completed'), 0),
    coalesce(sum(trim(coalesce(override_reason, '')) != '' OR trim(coalesce(skip_reason, '')) != '' OR trim(coalesce(approval_reason, '')) != ''), 0)
    FROM step_results WHERE run_id = '$run'" 2>/dev/null) \
    || { FM_MERGE_GATE_ERROR='no-mistakes step records unreadable'; return 1; }
  case "$evidence" in '' | *$'\n'*) FM_MERGE_GATE_ERROR='no-mistakes step records unreadable'; return 1 ;; esac
  IFS='|' read -r ready count ci_running ci_bad unfinished waived <<< "$evidence"
  [ "$ready" = 1 ] || { FM_MERGE_GATE_ERROR='pipeline not CI-ready at head'; return 1; }
  [[ "$count" =~ ^[0-9]+$ ]] && [ "$count" -ge 9 ] \
    && [ "$ci_running|$ci_bad|$unfinished|$waived" = '1|0|0|0' ] \
    || { FM_MERGE_GATE_ERROR='pipeline steps incomplete or waived'; return 1; }
}

fm_merge_gate_hash_matches() { # <path> <expected hash>
  local actual
  [ -f "$1" ] && [ ! -L "$1" ] && [ -n "$2" ] || return 1
  actual=$(shasum -a 256 "$1" 2>/dev/null | awk '{print $1}') || return 1
  [ "$actual" = "$2" ]
}

fm_merge_gate_pre_submit() { # <switch> <value> <config> <config-hash> <record> <record-hash> <receipt> <receipt-hash> <repo> <PR number> <head> <db> <run> <branch> <PR URL> [proof-file] [proof-hash] [proof-run-id] [fm-home] [proof-gate-hash]
  local switch_path=$1 value=$2 config=$3 config_hash=$4 record=$5 record_hash=$6
  local receipt=$7 receipt_hash=$8 repo=$9 number=${10} head=${11} db=${12}
  local run=${13} branch=${14} url=${15}
  local proof_file=${16:-} proof_hash=${17:-} proof_run_id=${18:-} fm_home=${19:-} proof_gate_hash=${20:-}
  local config_read='' record_read='' snapshot_hash att_expected_run='' ak_expected_rcpt=''
  FM_MERGE_GATE_ERROR=
  [ -f "$config" ] && [ ! -L "$config" ] \
    || { FM_MERGE_GATE_ERROR='merge-gate config changed before merge'; return 1; }
  config_read=$(mktemp "${TMPDIR:-/tmp}/fm-merge-config.XXXXXX" 2>/dev/null) \
    || { FM_MERGE_GATE_ERROR='merge-gate config snapshot unavailable'; return 1; }
  if ! cp "$config" "$config_read" 2>/dev/null; then
    rm -f "$config_read"
    FM_MERGE_GATE_ERROR='merge-gate config unreadable'
    return 1
  fi
  snapshot_hash=$(shasum -a 256 "$config_read" 2>/dev/null | awk '{print $1}') || snapshot_hash=
  if [ -z "$snapshot_hash" ] || [ "$snapshot_hash" != "$config_hash" ]; then
    rm -f "$config_read"
    FM_MERGE_GATE_ERROR='merge-gate config changed before merge'
    return 1
  fi
  if ! fm_merge_gate_validate_proof_config "$config_read" "$fm_home"; then
    rm -f "$config_read"
    return 1
  fi
  if ! fm_merge_gate_required_checks "$repo" "$head" "$config_read"; then
    rm -f "$config_read"
    return 1
  fi
  rm -f "$config_read"
  if [ "$FM_MERGE_GATE_PROOF_MODE" = ak-gate ] || [ "$FM_MERGE_GATE_PROOF_MODE" = both ]; then
    if [ -z "$proof_gate_hash" ]; then
      FM_MERGE_GATE_ERROR='verification proof gate script binding missing'
      return 1
    fi
    if [ "$FM_MERGE_GATE_PROOF_AK_GATE_SHA256" != "$proof_gate_hash" ]; then
      FM_MERGE_GATE_ERROR='verification proof gate script changed before merge'
      return 1
    fi
  fi
  fm_merge_gate_hold_labels "$repo" "$number" "$head" || return 1
  fm_merge_gate_vetoes "$repo" "$number" || { FM_MERGE_GATE_ERROR='final human review or hold veto'; return 1; }

  # Snapshot the merge record once after symlink/regular-file verification and run
  # all binding checks against the hashed snapshot.
  [ -f "$record" ] && [ ! -L "$record" ] \
    || { FM_MERGE_GATE_ERROR='merge record changed before merge'; return 1; }
  record_read=$(mktemp "${TMPDIR:-/tmp}/fm-merge-record.XXXXXX" 2>/dev/null) \
    || { FM_MERGE_GATE_ERROR='merge record snapshot unavailable'; return 1; }
  if ! cp "$record" "$record_read" 2>/dev/null; then
    rm -f "$record_read"
    FM_MERGE_GATE_ERROR='merge record unreadable'
    return 1
  fi
  snapshot_hash=$(shasum -a 256 "$record_read" 2>/dev/null | awk '{print $1}') || snapshot_hash=
  if [ -z "$snapshot_hash" ] || [ "$snapshot_hash" != "$record_hash" ]; then
    rm -f "$record_read"
    FM_MERGE_GATE_ERROR='merge record changed before merge'
    return 1
  fi
  if ! jq -e -s --arg head "$head" --arg run "$run" --arg receipt "$receipt" --arg hash "$receipt_hash" '
    length == 1 and (.[0] |
      type == "object" and
      .head_sha == $head and .pipeline_run == $run and
      .verify_receipt == $receipt and .verify_sha256 == $hash)
  ' "$record_read" >/dev/null 2>&1; then
    rm -f "$record_read"
    FM_MERGE_GATE_ERROR='merge record binding changed before merge'
    return 1
  fi
  if [ "$FM_MERGE_GATE_PROOF_MODE" = runner-attestation ] || [ "$FM_MERGE_GATE_PROOF_MODE" = both ]; then
    if [ -z "$proof_file" ] || [ -z "$proof_hash" ]; then
      rm -f "$record_read"
      FM_MERGE_GATE_ERROR='verification proof attestation binding missing'
      return 1
    fi
    if ! jq -e -s --arg pf "$proof_file" --arg ph "$proof_hash" '
      length == 1 and (.[0] | type == "object" and .proof_attestation == $pf and .proof_attestation_sha256 == $ph)
    ' "$record_read" >/dev/null 2>&1; then
      rm -f "$record_read"
      FM_MERGE_GATE_ERROR='merge record proof binding changed before merge'
      return 1
    fi
  fi
  if [ "$FM_MERGE_GATE_PROOF_MODE" = ak-gate ] || [ "$FM_MERGE_GATE_PROOF_MODE" = both ]; then
    if [ -z "$proof_run_id" ]; then
      rm -f "$record_read"
      FM_MERGE_GATE_ERROR='verification proof run binding missing'
      return 1
    fi
    if ! jq -e -s --arg prid "$proof_run_id" '
      length == 1 and (.[0] | type == "object" and .proof_run_id == $prid)
    ' "$record_read" >/dev/null 2>&1; then
      rm -f "$record_read"
      FM_MERGE_GATE_ERROR='merge record proof run binding changed before merge'
      return 1
    fi
  fi
  rm -f "$record_read"

  # Run expensive verification-proof and pipeline reads BEFORE the final local
  # switch and file-hash rechecks so a mid-check kill switch or file edit is caught.
  if [ "$FM_MERGE_GATE_PROOF_MODE" = both ]; then
    att_expected_run=$proof_run_id
  fi
  if [ "$FM_MERGE_GATE_PROOF_MODE" = runner-attestation ] || [ "$FM_MERGE_GATE_PROOF_MODE" = both ]; then
    fm_merge_gate_verify_attestation "$FM_MERGE_GATE_PROOF_STATE_DIR" "$proof_file" "$proof_hash" "$head" \
      "$FM_MERGE_GATE_PROOF_REQUIRE_BWRAP" "$att_expected_run" "$FM_MERGE_GATE_PROOF_CHECK" || return 1
    if [ "$FM_MERGE_GATE_PROOF_MODE" = both ]; then
      ak_expected_rcpt=$FM_MERGE_GATE_PROOF_RECEIPT_ID
    fi
  fi
  if [ "$FM_MERGE_GATE_PROOF_MODE" = ak-gate ] || [ "$FM_MERGE_GATE_PROOF_MODE" = both ]; then
    fm_merge_gate_verify_ak_gate "$FM_MERGE_GATE_PROOF_AK_GATE" "$FM_MERGE_GATE_PROOF_STATE_DIR" \
      "$proof_run_id" "$FM_MERGE_GATE_PROOF_PROJECT_DIR" "$head" \
      "$FM_MERGE_GATE_PROOF_REQUIRE_BWRAP" "$ak_expected_rcpt" || return 1
  fi
  fm_merge_gate_pipeline_evidence "$db" "$run" "$branch" "$head" "$url" || return 1

  # Final local recheck immediately prior to forge submission.
  fm_merge_gate_read_switch "$switch_path" || return 1
  [ "$FM_MERGE_GATE_SWITCH" != off ] || { FM_MERGE_GATE_ERROR='automerge off'; return 1; }
  [ "$FM_MERGE_GATE_SWITCH" = "$value" ] || { FM_MERGE_GATE_ERROR='automerge changed before merge'; return 1; }
  fm_merge_gate_hash_matches "$config" "$config_hash" || { FM_MERGE_GATE_ERROR='merge-gate config changed before merge'; return 1; }
  fm_merge_gate_hash_matches "$record" "$record_hash" || { FM_MERGE_GATE_ERROR='merge record changed before merge'; return 1; }
  fm_merge_gate_hash_matches "$receipt" "$receipt_hash" || { FM_MERGE_GATE_ERROR='verify receipt changed before merge'; return 1; }
  if [ "$FM_MERGE_GATE_PROOF_MODE" = runner-attestation ] || [ "$FM_MERGE_GATE_PROOF_MODE" = both ]; then
    fm_merge_gate_hash_matches "$proof_file" "$proof_hash" \
      || { FM_MERGE_GATE_ERROR='verification proof attestation changed before merge'; return 1; }
  fi
  if [ "$FM_MERGE_GATE_PROOF_MODE" = ak-gate ] || [ "$FM_MERGE_GATE_PROOF_MODE" = both ]; then
    fm_merge_gate_hash_matches "$FM_MERGE_GATE_PROOF_AK_GATE" "$FM_MERGE_GATE_PROOF_AK_GATE_SHA256" \
      || { FM_MERGE_GATE_ERROR='verification proof gate script changed before merge'; return 1; }
  fi
}
