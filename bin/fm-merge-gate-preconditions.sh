#!/usr/bin/env bash
# Shared mutable-evidence checks for the dormant bug-bot merge gate.
# Source this file. Call fm_merge_gate_pre_submit with the gate's bound paths,
# hashes, repository, PR, head, and no-mistakes run. On refusal it sets
# FM_MERGE_GATE_ERROR and returns nonzero. The gate and the helper call the
# same function so evidence changed during helper preflight cannot be trusted.

FM_MERGE_GATE_ERROR=
FM_MERGE_GATE_SWITCH=

fm_merge_gate_error() { printf '%s' "$FM_MERGE_GATE_ERROR"; }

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
  evidence=$(sqlite3 -readonly -batch -noheader -separator '|' -init /dev/null "$db" "SELECT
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

fm_merge_gate_pre_submit() { # <switch> <value> <config> <config-hash> <record> <record-hash> <receipt> <receipt-hash> <repo> <PR number> <head> <db> <run> <branch> <PR URL>
  local switch_path=$1 value=$2 config=$3 config_hash=$4 record=$5 record_hash=$6
  local receipt=$7 receipt_hash=$8 repo=$9 number=${10} head=${11} db=${12}
  local run=${13} branch=${14} url=${15} config_read snapshot_hash
  FM_MERGE_GATE_ERROR=
  config_read=$(mktemp "${TMPDIR:-/tmp}/fm-merge-config.XXXXXX" 2>/dev/null) \
    || { FM_MERGE_GATE_ERROR='merge-gate config snapshot unavailable'; return 1; }
  cp "$config" "$config_read" 2>/dev/null \
    || { rm -f "$config_read"; FM_MERGE_GATE_ERROR='merge-gate config unreadable'; return 1; }
  snapshot_hash=$(shasum -a 256 "$config_read" 2>/dev/null | awk '{print $1}') \
    || { rm -f "$config_read"; FM_MERGE_GATE_ERROR='merge-gate config unreadable'; return 1; }
  [ "$snapshot_hash" = "$config_hash" ] \
    || { rm -f "$config_read"; FM_MERGE_GATE_ERROR='merge-gate config changed before merge'; return 1; }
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
  fm_merge_gate_pipeline_evidence "$db" "$run" "$branch" "$head" "$url"
}
