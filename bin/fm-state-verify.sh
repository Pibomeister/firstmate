#!/usr/bin/env bash
# fm-state-verify.sh - read-only boundary invariant verifier for a Firstmate home.
#
# Usage:
#   fm-state-verify.sh [--home <dir>] [--json]
#   fm-state-verify.sh -h | --help
#
# Inspects runtime and durable state files under an FM_HOME without creating,
# modifying, or deleting any file or directory. Fails closed on symlinks,
# unreadable state files, malformed records, and cross-file invariant breaks:
#   1. Top-level home, state, data, and config directory hygiene (no symlinks).
#   2. Session lock (state/.lock), sidecar (state/.lock-session), and handle
#      (state/captain-handle) shape and pairing.
#   3. Order exclusivity across data/orders/{pending,acked,done,parked}, header
#      and kind validity, outcome pairing, and data/orders/log.tsv shape.
#   4. Dispatch ledger (state/dispatch-log.tsv) format, unique received rows,
#      prior received requirement, and non-negative resolution timestamps.
#   5. Task metadata (state/*.meta) key=value shape, conflicting duplicate keys,
#      valid kind values, and state/*.status symlink hygiene.
#   6. Wake queue (state/.wake-queue), counter (state/.wake-queue.seq), and
#      append-only wake ledger (state/wake-ledger.tsv) format, sequence
#      uniqueness, counter monotonicity, and queue/ledger disjointness.
#   7. Optional bug-bot merge-gate config (config/merge-gate.json) schema
#      fm-merge-gate-config.v1 including yellow_max_* <= green_max_* bounds.
#
# Exit status:
#   0  all invariant checks passed (0 violations)
#   1  one or more invariant violations found (or missing/unreadable home)
#   2  invalid CLI usage
#
# Environment:
#   FM_HOME             operational home to verify (default: repo root)
#   FM_STATE_OVERRIDE   override state directory (default: $FM_HOME/state)
#   FM_DATA_OVERRIDE    override data directory (default: $FM_HOME/data)
#   FM_CONFIG_OVERRIDE  override config directory (default: $FM_HOME/config)
set -euo pipefail

SCRIPT_DIR="$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; CDPATH='' cd -- "${d:-/}" && pwd)"
# shellcheck source=bin/fm-bash-compat-lib.sh
. "$SCRIPT_DIR/fm-bash-compat-lib.sh"
FM_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

usage() {
  awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "$0"
}

JSON_OUT=0
HOME_ARG=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    -h|--help)
      usage
      exit 0
      ;;
    --json)
      JSON_OUT=1
      shift
      ;;
    --home)
      if [ "$#" -lt 2 ] || [ -z "$2" ]; then
        printf 'fm-state-verify: --home requires a non-empty path\n' >&2
        exit 2
      fi
      HOME_ARG=$2
      shift 2
      ;;
    *)
      printf 'fm-state-verify: unknown argument: %s\n' "$1" >&2
      exit 2
      ;;
  esac
done

if [ -n "$HOME_ARG" ]; then
  FM_HOME="$HOME_ARG"
else
  FM_HOME="${FM_HOME:-$FM_ROOT}"
fi
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"

CHECKS_RUN=0
VIOLATION_COUNT=0
VIOLATION_CODES=()
VIOLATION_PATHS=()
VIOLATION_DETAILS=()

add_violation() {
  VIOLATION_CODES[VIOLATION_COUNT]=$1
  VIOLATION_PATHS[VIOLATION_COUNT]=$2
  VIOLATION_DETAILS[VIOLATION_COUNT]=$3
  VIOLATION_COUNT=$((VIOLATION_COUNT + 1))
}

check_existing_dir() {
  local path=$1 label=$2
  if [ -L "$path" ]; then
    add_violation "symlink_refusal" "$path" "$label must not be a symlink"
    return 1
  fi
  if [ ! -e "$path" ]; then
    return 2
  fi
  if [ ! -d "$path" ]; then
    add_violation "not_directory" "$path" "$label must be a directory"
    return 1
  fi
  if [ ! -r "$path" ] || [ ! -x "$path" ]; then
    add_violation "unreadable_dir" "$path" "$label is not readable"
    return 1
  fi
  return 0
}

check_existing_file() {
  local path=$1 label=$2
  if [ -L "$path" ]; then
    add_violation "symlink_refusal" "$path" "$label must not be a symlink"
    return 1
  fi
  if [ ! -e "$path" ]; then
    return 2
  fi
  if [ ! -f "$path" ]; then
    add_violation "not_regular_file" "$path" "$label must be a regular file"
    return 1
  fi
  if [ ! -r "$path" ]; then
    add_violation "unreadable_file" "$path" "$label is not readable"
    return 1
  fi
  return 0
}

valid_lock_pid() {
  local val=$1 num
  case "$val" in
    win:*)
      num=${val#win:}
      case "$num" in
        ''|0*|*[!0-9]*) return 1 ;;
        *) return 0 ;;
      esac
      ;;
    ''|0*|*[!0-9]*)
      return 1
      ;;
    *)
      return 0
      ;;
  esac
}

verify_home_boundaries() {
  CHECKS_RUN=$((CHECKS_RUN + 1))
  if [ -L "$FM_HOME" ]; then
    add_violation "symlink_refusal" "$FM_HOME" "FM_HOME must not be a symlink"
    return 1
  fi
  if [ ! -e "$FM_HOME" ]; then
    add_violation "home_missing" "$FM_HOME" "FM_HOME does not exist"
    return 1
  fi
  if [ ! -d "$FM_HOME" ]; then
    add_violation "not_directory" "$FM_HOME" "FM_HOME must be a directory"
    return 1
  fi
  if [ ! -r "$FM_HOME" ] || [ ! -x "$FM_HOME" ]; then
    add_violation "unreadable_dir" "$FM_HOME" "FM_HOME is not readable"
    return 1
  fi
  return 0
}

verify_lock_and_handle() {
  local lock="$STATE/.lock" sidecar="$STATE/.lock-session" handle="$STATE/captain-handle"
  local rc=0 lock_present=0 first_line="" code path detail

  CHECKS_RUN=$((CHECKS_RUN + 1))
  check_existing_file "$lock" "session lock" || rc=$?
  if [ "$rc" -eq 0 ]; then
    lock_present=1
    if ! IFS= read -r first_line < "$lock" && [ -z "$first_line" ]; then
      add_violation "lock_empty" "$lock" "session lock is empty"
    elif ! valid_lock_pid "$first_line"; then
      add_violation "lock_invalid_pid" "$lock" "session lock line 1 is not a valid pid: $first_line"
    fi
  fi

  rc=0
  check_existing_file "$sidecar" "session lock sidecar" || rc=$?
  if [ "$rc" -eq 0 ]; then
    if [ "$lock_present" -eq 0 ]; then
      add_violation "lock_orphan_sidecar" "$sidecar" "state/.lock-session exists without state/.lock"
    fi
    while IFS=$'\t' read -r code path detail; do
      [ -n "$code" ] || continue
      add_violation "$code" "$path" "$detail"
    done < <(LC_ALL=C awk -v file="$sidecar" '
      NR == 1 { next }
      /^[[:space:]]*$/ { next }
      $0 !~ /^[A-Za-z_][A-Za-z0-9_]*=/ {
        printf "lock_session_malformed\t%s\tline %d is not key=value\n", file, NR
        next
      }
      {
        idx = index($0, "=")
        k = substr($0, 1, idx - 1)
        v = substr($0, idx + 1)
        if (k == "anchor_pid" && v != "" && v !~ /^(win:)?[1-9][0-9]*$/) {
          printf "lock_session_invalid_pid\t%s\tline %d has invalid anchor_pid: %s\n", file, NR, v
        }
        if (k == "codex_daemon_pid" && v != "" && v !~ /^[1-9][0-9]*$/) {
          printf "lock_session_invalid_pid\t%s\tline %d has invalid codex_daemon_pid: %s\n", file, NR, v
        }
      }
    ' "$sidecar")
  fi

  rc=0
  check_existing_file "$handle" "captain handle" || rc=$?
  if [ "$rc" -eq 0 ]; then
    while IFS=$'\t' read -r code path detail; do
      [ -n "$code" ] || continue
      add_violation "$code" "$path" "$detail"
    done < <(LC_ALL=C awk -v file="$handle" '
      /^[[:space:]]*$/ { next }
      $0 !~ /^[A-Za-z_][A-Za-z0-9_]*=/ {
        printf "captain_handle_malformed\t%s\tline %d is not key=value\n", file, NR
        next
      }
      {
        idx = index($0, "=")
        k = substr($0, 1, idx - 1)
        v = substr($0, idx + 1)
        seen[k] = v
        if (k == "at" && v !~ /^[0-9]+$/) {
          printf "captain_handle_malformed\t%s\tline %d has non-numeric at=%s\n", file, NR, v
        }
      }
      END {
        if (!("backend" in seen) || seen["backend"] == "") {
          printf "captain_handle_malformed\t%s\tmissing non-empty backend=\n", file
        }
        if (!("target" in seen) || seen["target"] == "") {
          printf "captain_handle_malformed\t%s\tmissing non-empty target=\n", file
        }
      }
    ' "$handle")
  fi
}

verify_orders() {
  local orders="$DATA/orders" s dir f base id rc
  local code path detail
  local order_entries=""

  CHECKS_RUN=$((CHECKS_RUN + 1))
  rc=0
  check_existing_dir "$orders" "orders directory" || rc=$?
  [ "$rc" -eq 0 ] || return 0

  for s in pending acked 'done' parked; do
    dir="$orders/$s"
    rc=0
    check_existing_dir "$dir" "orders/$s directory" || rc=$?
    [ "$rc" -eq 0 ] || continue

    for f in "$dir"/*.order; do
      [ -e "$f" ] || [ -L "$f" ] || continue
      base=${f##*/}
      id=${base%.order}
      rc=0
      check_existing_file "$f" "order file" || rc=$?
      if [ "$rc" -eq 0 ]; then
        order_entries="${order_entries}${id}"$'\t'"${s}"$'\n'
        while IFS=$'\t' read -r code path detail; do
          [ -n "$code" ] || continue
          add_violation "$code" "$path" "$detail"
        done < <(LC_ALL=C awk -v file="$f" -v expected_id="$id" '
          BEGIN { sep = 0; seen_id = 0; seen_kind = 0 }
          $0 == "--" { sep = 1; exit }
          {
            idx = index($0, "=")
            if (idx == 0) {
              printf "order_invalid_header\t%s\theader line %d missing =\n", file, NR
              next
            }
            k = substr($0, 1, idx - 1)
            v = substr($0, idx + 1)
            if (k == "id" && !seen_id) {
              seen_id = 1
              if (v != expected_id) {
                printf "order_id_mismatch\t%s\theader id=%s does not match filename %s\n", file, v, expected_id
              }
            } else if (k == "kind" && !seen_kind) {
              seen_kind = 1
              if (v != "order" && v != "hold") {
                printf "order_invalid_kind\t%s\tinvalid kind=%s\n", file, v
              }
            } else if (k == "sha256" && v !~ /^[0-9a-f]{64}$/) {
              printf "order_invalid_sha256\t%s\tinvalid sha256=%s\n", file, v
            }
          }
          END {
            if (!sep) {
              printf "order_missing_separator\t%s\tmissing -- header separator\n", file
            }
            if (!seen_kind) {
              printf "order_invalid_kind\t%s\tmissing kind= header\n", file
            }
            if (!seen_id) {
              printf "order_id_mismatch\t%s\tmissing id= header\n", file
            }
          }
        ' "$f")
      fi

      if [ "$s" = 'done' ] || [ "$s" = parked ]; then
        if [ ! -e "$dir/$id.outcome" ] && [ ! -L "$dir/$id.outcome" ]; then
          add_violation "order_missing_outcome" "$dir/$id.order" "finished order in $s/ is missing $id.outcome"
        fi
      fi
    done

    for f in "$dir"/*.outcome; do
      [ -e "$f" ] || [ -L "$f" ] || continue
      base=${f##*/}
      id=${base%.outcome}
      rc=0
      check_existing_file "$f" "order outcome file" || rc=$?
      if [ "$s" = pending ] || [ "$s" = acked ]; then
        add_violation "order_premature_outcome" "$f" "outcome file must not exist in $s/"
      elif [ ! -e "$dir/$id.order" ] && [ ! -L "$dir/$id.order" ]; then
        add_violation "order_orphan_outcome" "$f" "outcome file in $s/ has no matching $id.order"
      fi
    done
  done

  if [ -n "$order_entries" ]; then
    while IFS=$'\t' read -r code path detail; do
      [ -n "$code" ] || continue
      add_violation "$code" "$path" "$detail"
    done < <(printf '%s' "$order_entries" | LC_ALL=C awk -F '\t' -v root="$orders" '
      NF == 2 {
        id = $1; st = $2
        if (id in states) {
          states[id] = states[id] "," st
          dup[id] = 1
        } else {
          states[id] = st
          order[++n] = id
        }
      }
      END {
        for (i = 1; i <= n; i++) {
          id = order[i]
          if (dup[id]) {
            printf "order_duplicate_state\t%s\torder %s exists in multiple states: %s\n", root, id, states[id]
          }
        }
      }
    ')
  fi

  rc=0
  check_existing_file "$orders/log.tsv" "order event log" || rc=$?
  if [ "$rc" -eq 0 ]; then
    while IFS=$'\t' read -r code path detail; do
      [ -n "$code" ] || continue
      add_violation "$code" "$path" "$detail"
    done < <(LC_ALL=C awk -F '\t' -v file="$orders/log.tsv" '
      /^[[:space:]]*$/ { next }
      {
        if (NF != 6) {
          printf "order_log_malformed\t%s\tline %d has %d columns (expected 6)\n", file, NR, NF
          next
        }
        if ($2 !~ /^[0-9]+$/) {
          printf "order_log_malformed\t%s\tline %d has non-numeric epoch: %s\n", file, NR, $2
        }
        if ($4 !~ /^(sent|replay|delivered|resent|redelivered|acked|skip|done|parked|escalated|escalate-failed)$/) {
          printf "order_log_malformed\t%s\tline %d has unknown event: %s\n", file, NR, $4
        }
      }
    ' "$orders/log.tsv")
  fi
}

verify_dispatch_log() {
  local log="$STATE/dispatch-log.tsv" rc=0 code path detail

  CHECKS_RUN=$((CHECKS_RUN + 1))
  check_existing_file "$log" "dispatch log" || rc=$?
  [ "$rc" -eq 0 ] || return 0

  while IFS=$'\t' read -r code path detail; do
    [ -n "$code" ] || continue
    add_violation "$code" "$path" "$detail"
  done < <(LC_ALL=C awk -F '\t' -v file="$log" '
    function cmp_uint(a, b) {
      sub(/^0+/, "", a); sub(/^0+/, "", b)
      if (length(a) != length(b)) return (length(a) > length(b)) ? 1 : -1
      if (a == b) return 0
      return (a > b) ? 1 : -1
    }
    /^[[:space:]]*$/ { next }
    {
      if (NF != 5) {
        printf "dispatch_log_malformed\t%s\tline %d has %d columns (expected 5)\n", file, NR, NF
        next
      }
      epoch = $2; ev = $3; goal = $4
      if (epoch !~ /^[0-9]+$/) {
        printf "dispatch_log_malformed\t%s\tline %d has non-numeric epoch: %s\n", file, NR, epoch
        next
      }
      if (ev !~ /^(received|dispatched|queued|blocked|failover|failover-skip)$/) {
        printf "dispatch_log_malformed\t%s\tline %d has unknown event: %s\n", file, NR, ev
        next
      }
      if (goal !~ /^[A-Za-z0-9._-]+$/) {
        printf "dispatch_log_malformed\t%s\tline %d has invalid goal id: %s\n", file, NR, goal
        next
      }
      if (ev == "failover" || ev == "failover-skip") next
      if (ev == "received") {
        if (goal in recv_at) {
          printf "dispatch_log_duplicate_received\t%s\tline %d duplicates received for goal %s\n", file, NR, goal
        } else {
          recv_at[goal] = epoch
        }
      } else {
        if (!(goal in recv_at)) {
          printf "dispatch_log_missing_received\t%s\tline %d has %s before received for goal %s\n", file, NR, ev, goal
        } else if (cmp_uint(epoch, recv_at[goal]) < 0) {
          printf "dispatch_log_epoch_before_received\t%s\tline %d has %s epoch %s before received %s for goal %s\n", file, NR, ev, epoch, recv_at[goal], goal
        }
      }
    }
  ' "$log")
}

verify_meta_and_status_files() {
  local f rc code path detail

  CHECKS_RUN=$((CHECKS_RUN + 1))
  for f in "$STATE"/*.meta; do
    [ -e "$f" ] || [ -L "$f" ] || continue
    rc=0
    check_existing_file "$f" "task metadata" || rc=$?
    [ "$rc" -eq 0 ] || continue

    while IFS=$'\t' read -r code path detail; do
      [ -n "$code" ] || continue
      add_violation "$code" "$path" "$detail"
    done < <(LC_ALL=C awk -v file="$f" '
      /^[[:space:]]*$/ { next }
      $0 !~ /^[A-Za-z_][A-Za-z0-9_]*=/ {
        printf "meta_malformed_line\t%s\tline %d is not key=value\n", file, NR
        next
      }
      {
        idx = index($0, "=")
        k = substr($0, 1, idx - 1)
        v = substr($0, idx + 1)
        if (k in first_val) {
          if (v != last_val[k] && !(k in conflicted)) {
            conflicted[k] = 1
            printf "meta_duplicate_key_conflict\t%s\tkey %s has conflicting values (%s vs %s)\n", file, k, first_val[k], v
          }
          last_val[k] = v
        } else {
          first_val[k] = v
          last_val[k] = v
        }
      }
      END {
        if ("kind" in last_val && last_val["kind"] != "" && last_val["kind"] !~ /^(ship|scout|secondmate)$/) {
          printf "meta_invalid_kind\t%s\tinvalid kind=%s\n", file, last_val["kind"]
        }
      }
    ' "$f")
  done

  for f in "$STATE"/*.status; do
    [ -e "$f" ] || [ -L "$f" ] || continue
    rc=0
    check_existing_file "$f" "task status log" || rc=$?
  done
}

verify_wake_invariants() {
  local queue="$STATE/.wake-queue" seq_file="$STATE/.wake-queue.seq" ledger="$STATE/wake-ledger.tsv"
  local q_rc=0 s_rc=0 l_rc=0
  local has_q=0 has_s=0 has_l=0 seq_val="" code path detail

  CHECKS_RUN=$((CHECKS_RUN + 1))
  check_existing_file "$queue" "wake queue" || q_rc=$?
  [ "$q_rc" -ne 0 ] || has_q=1

  check_existing_file "$seq_file" "wake sequence counter" || s_rc=$?
  if [ "$s_rc" -eq 0 ]; then
    has_s=1
    IFS= read -r seq_val < "$seq_file" || seq_val=""
    case "$seq_val" in
      ''|*[!0-9]*)
        add_violation "wake_seq_malformed" "$seq_file" "wake sequence counter is not a whole number: $seq_val"
        has_s=0
        ;;
    esac
  fi

  check_existing_file "$ledger" "wake ledger" || l_rc=$?
  [ "$l_rc" -ne 0 ] || has_l=1

  if [ "$has_q" -eq 0 ] && [ "$has_l" -eq 0 ]; then
    return 0
  fi

  while IFS=$'\t' read -r code path detail; do
    [ -n "$code" ] || continue
    add_violation "$code" "$path" "$detail"
  done < <(LC_ALL=C awk \
    -v qfile="$queue" -v has_q="$has_q" \
    -v lfile="$ledger" -v has_l="$has_l" \
    -v sfile="$seq_file" -v has_s="$has_s" -v sval="$seq_val" '
    function norm_uint(v) {
      sub(/^0+/, "", v)
      return (v == "") ? "0" : v
    }
    function cmp_uint(a, b) {
      a = norm_uint(a); b = norm_uint(b)
      if (length(a) != length(b)) return (length(a) > length(b)) ? 1 : -1
      if (a == b) return 0
      return (a > b) ? 1 : -1
    }
    BEGIN {
      max_q = "0"
      max_l = "0"
      if (has_q == 1) {
        qnr = 0
        while ((getline line < qfile) > 0) {
          qnr++
          if (line ~ /^[[:space:]]*$/) continue
          nf = split(line, f, "\t")
          if (nf < 5 || f[1] !~ /^[0-9]+$/ || f[2] !~ /^[1-9][0-9]*$/ || f[3] !~ /^(signal|stale|check|heartbeat|incident)$/) {
            printf "wake_queue_malformed\t%s\tline %d is malformed\n", qfile, qnr
            continue
          }
          seq = norm_uint(f[2])
          if (seq in q_seen) {
            printf "wake_queue_duplicate_seq\t%s\tline %d duplicates sequence %s\n", qfile, qnr, seq
          } else {
            q_seen[seq] = 1
            q_order[++q_count] = seq
          }
          if (cmp_uint(seq, max_q) > 0) max_q = seq
        }
        close(qfile)
      }
      if (has_l == 1) {
        lnr = 0
        while ((getline line < lfile) > 0) {
          lnr++
          if (line ~ /^[[:space:]]*$/) continue
          nf = split(line, f, "\t")
          if (nf != 6 || f[1] !~ /^[0-9]+$/ || f[2] !~ /^(ack|retired|pruned|consumed)$/ || f[5] !~ /^[0-9]+(,[0-9]+)*$/ || f[6] !~ /^\[.*\]$/) {
            printf "wake_ledger_malformed\t%s\tline %d is malformed\n", lfile, lnr
            continue
          }
          nseq = split(f[5], seqs, ",")
          for (i = 1; i <= nseq; i++) {
            s = norm_uint(seqs[i])
            l_seen[s] = 1
            if (cmp_uint(s, max_l) > 0) max_l = s
          }
        }
        close(lfile)
      }
      for (i = 1; i <= q_count; i++) {
        s = q_order[i]
        if (s in l_seen) {
          printf "wake_queue_ledger_overlap\t%s\tsequence %s is active in .wake-queue and already recorded in wake-ledger.tsv\n", qfile, s
        }
      }
      if (has_s == 1) {
        if (has_q == 1 && cmp_uint(sval, max_q) < 0) {
          printf "wake_seq_behind_queue\t%s\tcounter %s is behind queued sequence %s\n", sfile, sval, max_q
        }
        if (has_l == 1 && cmp_uint(sval, max_l) < 0) {
          printf "wake_seq_behind_ledger\t%s\tcounter %s is behind wake-ledger sequence %s\n", sfile, sval, max_l
        }
      }
    }
  ')
}

verify_merge_gate_config() {
  local cfg="$CONFIG/merge-gate.json" rc=0

  CHECKS_RUN=$((CHECKS_RUN + 1))
  check_existing_file "$cfg" "merge-gate config" || rc=$?
  [ "$rc" -eq 0 ] || return 0

  if command -v jq >/dev/null 2>&1; then
    if ! jq -e -s '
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
    ' "$cfg" >/dev/null 2>&1; then
      add_violation "merge_gate_config_invalid" "$cfg" "config/merge-gate.json fails fm-merge-gate-config.v1 schema or yellow<=green bounds"
    fi
  else
    add_violation "merge_gate_config_unverifiable" "$cfg" "jq is required to validate config/merge-gate.json"
  fi
}

json_escape() {
  LC_ALL=C awk -v s="$1" '
    BEGIN {
      for (i = 1; i < 32; i++) ctl[sprintf("%c", i)] = sprintf("\\u%04x", i)
      out = ""
      n = length(s)
      for (i = 1; i <= n; i++) {
        c = substr(s, i, 1)
        if (c == "\\") out = out "\\\\"
        else if (c == "\"") out = out "\\\""
        else if (c == "\b") out = out "\\b"
        else if (c == "\f") out = out "\\f"
        else if (c == "\n") out = out "\\n"
        else if (c == "\r") out = out "\\r"
        else if (c == "\t") out = out "\\t"
        else if (c in ctl) out = out ctl[c]
        else out = out c
      }
      printf "\"%s\"", out
    }
  '
}

if verify_home_boundaries; then
  state_rc=0
  check_existing_dir "$STATE" "state directory" || state_rc=$?
  if [ "$state_rc" -eq 0 ]; then
    verify_lock_and_handle
    verify_dispatch_log
    verify_meta_and_status_files
    verify_wake_invariants
  fi

  data_rc=0
  check_existing_dir "$DATA" "data directory" || data_rc=$?
  if [ "$data_rc" -eq 0 ]; then
    verify_orders
  fi

  config_rc=0
  check_existing_dir "$CONFIG" "config directory" || config_rc=$?
  if [ "$config_rc" -eq 0 ]; then
    verify_merge_gate_config
  fi
fi

if [ "$JSON_OUT" -eq 1 ]; then
  ok_word="true"
  [ "$VIOLATION_COUNT" -eq 0 ] || ok_word="false"
  printf '{"schema":"fm-state-verify.v1","ok":%s,"home":%s,"checks_run":%d,"violation_count":%d,"violations":[' \
    "$ok_word" "$(json_escape "$FM_HOME")" "$CHECKS_RUN" "$VIOLATION_COUNT"
  idx=0
  while [ "$idx" -lt "$VIOLATION_COUNT" ]; do
    [ "$idx" -eq 0 ] || printf ','
    printf '{"code":%s,"path":%s,"detail":%s}' \
      "$(json_escape "${VIOLATION_CODES[$idx]}")" \
      "$(json_escape "${VIOLATION_PATHS[$idx]}")" \
      "$(json_escape "${VIOLATION_DETAILS[$idx]}")"
    idx=$((idx + 1))
  done
  printf ']}\n'
else
  idx=0
  while [ "$idx" -lt "$VIOLATION_COUNT" ]; do
    printf 'VIOLATION %s %s: %s\n' \
      "${VIOLATION_CODES[$idx]}" "${VIOLATION_PATHS[$idx]}" "${VIOLATION_DETAILS[$idx]}"
    idx=$((idx + 1))
  done
  if [ "$VIOLATION_COUNT" -eq 0 ]; then
    printf 'state-verify: ok checks=%d violations=0\n' "$CHECKS_RUN"
  else
    printf 'state-verify: fail checks=%d violations=%d\n' "$CHECKS_RUN" "$VIOLATION_COUNT"
  fi
fi

[ "$VIOLATION_COUNT" -eq 0 ]
