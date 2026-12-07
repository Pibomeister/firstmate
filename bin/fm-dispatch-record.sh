#!/usr/bin/env bash
# fm-dispatch-record.sh - one Vercel Board thread per dispatch or captain order.
#
# Usage:
#   fm-dispatch-record.sh send --dispatch-id <id> --task <task-id> --target captain|worker
#       [--worker <harness>] [--model <name>] [--account <name>] [--artifact <pointer>]
#   fm-dispatch-record.sh ack --dispatch-id <id>
#   fm-dispatch-record.sh complete --dispatch-id <id> --outcome <text>
#       [--tested-sha <sha>] [--check-result <result>] [--evidence <pointer>]
#   fm-dispatch-record.sh fail --dispatch-id <id> --outcome <text>
#   fm-dispatch-record.sh park --dispatch-id <id> --outcome <text>
#   fm-dispatch-record.sh list [--task <task-id>] [--dispatch-id <id>]
#   fm-dispatch-record.sh show <dispatch-id>
#   fm-dispatch-record.sh check
#
# Each send is one attempt: a worker spawn or relaunch (dispatch id is spawn_gen)
# or a captain-order send (dispatch id is the order id). The record lives on the
# shared board every fleet bot can reach, not in a home-local ledger.
# Channel: fm/dispatch. One thread per (origin, dispatch_id). origin is this
# home's producer scope_id (bin/fm-producer-identity-lib.sh): a write-once UUID,
# not a host name or address. Replay, supersede, and settle match that origin.
# The root message is the record and is edited in place for ack, complete, fail,
# park, and supersede. A stale completion is a reply on that thread.
# Parked never maps to status=failed. @vercel/board 0.56.1 thread commands
# (post, edit, label, read) have no blocked or waiting state; waiting and
# block exist only on `vb tasks`, which this adapter does not wrap. Park
# therefore leaves the record live (status sent or acknowledged, live=1)
# and sets parked=1.
#
# Lookup of one dispatch uses board labels (dispatch_id, origin). A worker
# supersede lists live worker attempts for that origin and task_id the same way.
# list pages this home's records with --label origin=$ORIGIN and --before from
# each page's older cursor. A previously seen older cursor ends paging.
# check pages only live records: --label origin=$ORIGIN
# plus --label live=1, which post sets and complete, fail, and supersede drop
# via board label --unset live --unset parked. Park sets parked=1 and keeps
# live=1. Each page is parsed in one jq pass with no
# per-record shell subshells. Board order is newest activity last on each page;
# list prints that order, not a re-sort. --before with a label filter needs a
# self-hosted board; Vercel's hosted board rejects that combination.
#
# send is idempotent: a second send of the same origin and dispatch_id prints
# replay and posts nothing new (board --idempotency-key plus a labeled read).
# A worker send for a task that already has a live worker attempt (status sent
# or acknowledged) with a different dispatch_id posts the new thread first,
# then edits the old one to superseded. If that edit fails it prints
# `partial sent <new> superseded-failed <old>` on stdout and stderr and
# exits 0: the new record is live. If the new post fails the old record
# stays live; fail it with fm-dispatch-record.sh fail --dispatch-id <old>.
# Captain orders share task_id captain and do not supersede each other.
# complete and fail settle a dispatch whose own status is sent or acknowledged,
# including one that is parked. park requires the same live status, stores
# outcome, and does not change status.
# A settle edit that reports revision_conflict re-reads once and retries.
# After that re-read, a status that is neither the wanted status nor
# sent/acknowledged is a stale reply (exit 3), the same as a first load that
# is not live. Settling a record already at the wanted status retries the
# live-label drop, prints that status, and exits 0 with no reply. A completion
# whose dispatch_id is not live is recorded as a stale reply, prints stale,
# and exits 3.
# tested_sha, check_result, and evidence are separate fields. A done status
# is never treated as a passing check.
# Captain-order artifact is `-`: the order body is home-local and other bots
# cannot read that path. Worker artifact is a fleet-relative pointer.
#
# list prints one DISPATCH line per this-origin record in board order. show
# prints STATE then the record body. check prints one LIVE line per sent or
# acknowledged this-origin record that still has live=1. A live record labeled
# parked=1 is not STUCK: a parked wait is a deliberate hold, not a silent
# worker, and a STUCK wake would present that hold as a failure. Before judging
# STUCK it refreshes each unparked live worker record with the newest file
# under that worker's data/<id>/ and that file's mtime, editing the thread
# only when that mtime is newer than the stored artifact_at or stored is empty
# (--if-revision). A live-labeled done, failed, or superseded row has live
# and parked dropped during check.
# Any file under data/<id>/ counts as progress,
# including a name with space or `=`; those names are not stored as the artifact
# pointer. If that edit fails for a non-timeout reason, check logs the failure
# and judges STUCK from the newer of the stored artifact_at and the local
# newest mtime. STUCK then means no new artifact for dispatch-stale-hours
# (default 2). An empty channel is only the board CLI's exact channel_not_found
# or "Couldn't find channel" read; any other failed read is a failure. A
# missing, unreachable, or malformed board is refused: report, write nothing,
# exit 1. Absent config/board (and BOARD_URL) is that same refusal for this
# CLI; spawn, order, and teardown skip the write unless config/board has the
# exact line dispatch-record=on.
# A malformed root whose labels.origin is this home is skipped with warn on
# list and check. Other roots are skipped silently. A malformed root whose
# labels match the dispatch or task being written is refused (exit 1, write
# nothing). origin, dispatch_id, task_id, and labels.origin match
# [A-Za-z0-9._~-]{1,64} (labels.origin may be empty), with no leading `-`
# and not only dots. Thread id and revision are 1-18 digits, end to end.
# Any other spelling is malformed. A malformed row with no numeric thread
# id warns as thread unknown. worker, model, account, and artifact reject
# ASCII whitespace, `=`, and control characters; empty after stripping is
# refused. Write and read use the same ASCII class (space, tab, CR, LF,
# VT, FF). On read, worker, model, account, artifact, tested_sha,
# check_result, evidence, related, and outcome are capped at 200
# characters, and artifact_at is `-` or `YYYY-MM-DDTHH:MM:SSZ`.
# complete/fail store at most 200 UTF-8 bytes of outcome, tested_sha,
# check_result, and evidence, cut on a codepoint boundary. Evidence with
# space or `=`, only control characters, or longer than 200 bytes, is
# stored on evidence and does not replace the artifact pointer. Writes
# strip the same control characters as reads. Board CLI stderr is not
# mixed into a successful payload. EXIT, TERM, INT, and HUP remove the
# per-run temp directory.
#
# Writes use config/board profile= as --as. The board CLI owns authentication.
# bin/fm-board.sh is the only board I/O path. Each board call is bounded by
# fm_run_timed (FM_DISPATCH_BOARD_TIMEOUT, default 8s).
#
# Environment: FM_HOME, FM_STATE_OVERRIDE (producer identity only),
# BOARD_URL, FM_BOARD_CLI, FM_TEST_SEAM, FM_NOW (bin/fm-clock-lib.sh),
# FM_DISPATCH_BOARD_TIMEOUT, FM_DISPATCH_PAGE_LIMIT.
# Exit: 0 success, replay, or partial supersede; 1 failure; 2 usage; 3 stale
# completion.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
DR_TMP=
dr_cleanup() {
  [ -n "${DR_TMP:-}" ] || return 0
  rm -rf -- "$DR_TMP"
  DR_TMP=
}
trap dr_cleanup EXIT
trap 'exit 143' TERM
trap 'exit 130' INT
trap 'exit 129' HUP
DR_TMP=$(umask 077; mktemp -d "${TMPDIR:-/tmp}/fm-dr.XXXXXX") \
  || { printf 'fm-dispatch-record: cannot create temp directory\n' >&2; exit 1; }

# shellcheck source=bin/fm-clock-lib.sh
. "$SCRIPT_DIR/fm-clock-lib.sh"
# shellcheck source=bin/fm-board-lib.sh
. "$SCRIPT_DIR/fm-board-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"
# shellcheck source=bin/fm-producer-identity-lib.sh
. "$SCRIPT_DIR/fm-producer-identity-lib.sh"

CHANNEL=fm/dispatch
RECORD_KIND='fm-dispatch v1'
LIVE_LABEL=live
LIVE_VALUE=1
PARKED_LABEL=parked
PARKED_VALUE=1
BOARD_TIMEOUT=${FM_DISPATCH_BOARD_TIMEOUT:-8}
PAGE_LIMIT=${FM_DISPATCH_PAGE_LIMIT:-50}
STALE_HOURS=2
P_PROGRESS_EPOCH=
EDIT_ERR=

usage() {
  awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "$0"
}

fail() {
  printf 'fm-dispatch-record: %s\n' "$*" >&2
  exit 1
}

usage_die() {
  printf 'fm-dispatch-record: %s\n' "$*" >&2
  exit 2
}

valid_id() {
  case "$1" in ''|-*) return 1 ;; esac
  case "$1" in *[!A-Za-z0-9._~-]*) return 1 ;; esac
  case "$1" in *[!.]*) ;; *) return 1 ;; esac
  [ "${#1}" -le 64 ]
}

fold_field() {
  local v=${1:--}
  v=$(printf '%s' "$v" | LC_ALL=C tr -d '\000-\010\013-\037\177')
  v=${v//$'\t'/ }
  v=${v//$'\r'/ }
  v=${v//$'\n'/ }
  printf '%s' "$v"
}

# token_field: worker, model, account, or artifact. No ASCII whitespace,
# '=', or control characters. Empty after stripping is refused, including
# when the input was only control characters. Does not map empty to `-`.
# Unicode spaces are not ASCII whitespace; jq token uses the same class.
token_field() {
  local v
  v=$(printf '%s' "${1-}" | LC_ALL=C tr -d '\000-\010\013-\037\177')
  v=${v//$'\t'/ }
  v=${v//$'\r'/ }
  v=${v//$'\n'/ }
  case "$v" in
    ''|*[[:space:]]*|*=*) return 1 ;;
  esac
  printf '%s' "$v"
}

iso_of() {
  date -u -r "$1" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || date -u -d "@$1" '+%Y-%m-%dT%H:%M:%SZ'
}

require_board() {
  fm_board_load_config || fail "$BOARD_CONFIG_ERROR"
  fm_board_resolve_cli || fail "$BOARD_CONFIG_ERROR"
  [ -n "$BOARD_DEFAULT_PROFILE" ] || fail "config/board profile= is required to write or read dispatch records"
  fm_producer_identity_load "${FM_STATE_OVERRIDE:-$FM_HOME/state}" \
    || fail "home origin is unavailable"
  ORIGIN=$FM_PRODUCER_SCOPE_ID
  valid_id "$ORIGIN" || fail "home origin is malformed"
  STALE_HOURS=${BOARD_DISPATCH_STALE_HOURS:-2}
}

board() {
  local out err rc=0 errfile
  errfile=$(mktemp "$DR_TMP/fm-dr-err.XXXXXX") \
    || fail "cannot capture board stderr"
  out=$(FM_HOME="$FM_HOME" fm_run_timed "$BOARD_TIMEOUT" \
    bash "$SCRIPT_DIR/fm-board.sh" "$@" 2>"$errfile") || rc=$?
  err=$(cat "$errfile" 2>/dev/null || true)
  rm -f "$errfile"
  if [ "$rc" -eq 124 ] || fm_timed_out "$rc"; then
    printf 'fm-dispatch-record: board timed out\n' >&2
    [ -n "$err" ] && printf '%s\n' "$(fm_board_strip_controls "$err" 300)" >&2
    return 124
  fi
  if [ "$rc" -ne 0 ]; then
    printf '%s\n' "$(fm_board_strip_controls "${err:-$out}" 300)" >&2
    return "$rc"
  fi
  [ -n "$err" ] && printf '%s\n' "$(fm_board_strip_controls "$err" 300)" >&2
  printf '%s' "$out"
}

# board_read_json <extra args...>: JSON from fm-board.sh read --json, or fail.
# Only the exact empty-channel forms channel_not_found and "Couldn't find
# channel" are an empty list. Other failed reads, including other text that
# mentions "no channel", are failures.
board_read_json() {
  local out err rc=0 errfile
  errfile=$(mktemp "$DR_TMP/fm-dr-read.XXXXXX") \
    || fail "cannot capture board stderr"
  out=$(board read "$CHANNEL" --json --as "$BOARD_DEFAULT_PROFILE" "$@" 2>"$errfile") || rc=$?
  err=$(cat "$errfile" 2>/dev/null || true)
  rm -f "$errfile"
  if [ "$rc" -eq 124 ]; then
    printf '%s\n' "$err" >&2
    exit 124
  fi
  if [ "$rc" -ne 0 ]; then
    case "${err}${out}" in
      *'Couldn'\''t find channel'*|*channel_not_found*)
        printf '%s\n' '{"threads":[],"cursor":0,"older":null}'
        return 0
        ;;
    esac
    printf '%s\n' "$(fm_board_strip_controls "${err:-$out}" 300)" >&2
    fail "board read failed"
  fi
  [ -n "$err" ] && printf '%s\n' "$err" >&2
  printf '%s' "$out" | jq -e . >/dev/null 2>&1 || fail "board read returned malformed JSON"
  printf '%s\n' "$out"
}

epoch_of_iso() {
  date -u -j -f '%Y-%m-%dT%H:%M:%SZ' "$1" +%s 2>/dev/null \
    || date -u -d "$1" +%s 2>/dev/null
}

# At most <n> bytes, never splitting a UTF-8 codepoint.
truncate_utf8_bytes() {
  local n=${1:-200}
  python3 -c 'import sys
n=int(sys.argv[1])
b=sys.stdin.buffer.read()
if len(b)<=n:
    sys.stdout.buffer.write(b)
    raise SystemExit(0)
while n>0 and n<len(b) and (b[n]&0xc0)==0x80:
    n-=1
sys.stdout.buffer.write(b[:n])' "$n" 2>/dev/null || head -c "$n"
}

# apply_evidence: truncate evidence to 200 bytes. Copy it to the artifact
# pointer only when the folded value is a token and already fits the cap.
apply_evidence() {
  local folded art
  folded=$(fold_field "$evidence")
  P_EVIDENCE=$(printf '%s' "$folded" | truncate_utf8_bytes 200)
  [ "$evidence" != - ] || return 0
  [ -n "$folded" ] || return 0
  [ "$P_EVIDENCE" = "$folded" ] || return 0
  art=$(token_field "$P_EVIDENCE") || return 0
  P_ARTIFACT=$art
}

# emit_body: print a record body from the P_* fields.
emit_body() {
  printf '%s\n' "$RECORD_KIND"
  printf 'origin=%s\n' "$P_ORIGIN"
  printf 'dispatch_id=%s\n' "$P_DISPATCH"
  printf 'task_id=%s\n' "$P_TASK"
  printf 'target=%s\n' "$P_TARGET"
  printf 'worker=%s\n' "${P_WORKER:--}"
  printf 'model=%s\n' "${P_MODEL:--}"
  printf 'account=%s\n' "${P_ACCOUNT:--}"
  printf 'status=%s\n' "$P_STATUS"
  printf 'artifact=%s\n' "${P_ARTIFACT:--}"
  printf 'artifact_at=%s\n' "${P_ARTIFACT_AT:--}"
  printf 'tested_sha=%s\n' "${P_TESTED_SHA:--}"
  printf 'check_result=%s\n' "${P_CHECK_RESULT:--}"
  printf 'evidence=%s\n' "${P_EVIDENCE:--}"
  printf 'outcome=%s\n' "${P_OUTCOME:--}"
  printf 'related=%s\n' "${P_RELATED:--}"
}

print_dispatch_line() {  # prefix
  printf '%s %s origin=%s task=%s target=%s status=%s worker=%s model=%s account=%s artifact=%s artifact_at=%s\n' \
    "$1" "$P_DISPATCH" "$P_ORIGIN" "$P_TASK" "$P_TARGET" "$P_STATUS" "$P_WORKER" \
    "$P_MODEL" "$P_ACCOUNT" "$P_ARTIFACT" "$P_ARTIFACT_AT"
}

# ingest_page <json>: one jq pass over the threads array. Fields are parsed in
# jq. The bash loop only stores already-parsed rows.
ingest_page() {
  local json=$1 snippet kind id rev origin_label origin dispatch task target
  local worker model account status artifact artifact_at tested_sha check_result
  local evidence outcome related
  local us=$'\x1f'
  snippet=$(printf '%s' "$json" | jq -r --arg kind "$RECORD_KIND" '
    def strip:
      explode | map(select(. == 9 or . == 10 or (. >= 32 and . != 127))) | implode;
    def clean:
      strip | gsub("[\t\r\n]"; " ");
    def valid_id:
      test("\\A[A-Za-z0-9._~-]{1,64}\\z")
      and (startswith("-") | not)
      and (test("\\A\\.+\\z") | not);
    def numeric:
      test("\\A[0-9]{1,18}\\z");
    def cap:
      if length > 200 then .[0:200] else . end;
    def ts:
      . == "-" or test("\\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\\z");
    def token:
      . == "-" or (length > 0 and (test("[ \\t\\n\\v\\f\\r=]") | not));
    def parse:
      (split("\n") | map(strip)) as $lines
      | if ($lines | length) == 0 or $lines[0] != $kind then
          null
        elif ($lines[1:] | map(select(length > 0 and (contains("=") | not))) | length) > 0 then
          null
        else
          (
            $lines[1:]
            | map(select(contains("=")))
            | map(split("=") | {key: .[0], value: (.[1:] | join("=") | clean)})
            | from_entries
          ) as $f
          | ($f.worker // "-" | clean) as $w
          | ($f.model // "-" | clean) as $m
          | ($f.account // "-" | clean) as $a
          | ($f.artifact // "-" | clean) as $art
          | ($f.artifact_at // "-" | clean) as $at
          | if (($f.origin | type) == "string" and ($f.origin | valid_id))
              and (($f.dispatch_id | type) == "string" and ($f.dispatch_id | valid_id))
              and (($f.task_id | type) == "string" and ($f.task_id | valid_id))
              and ($f.target == "captain" or $f.target == "worker")
              and ($f.status == "sent" or $f.status == "acknowledged" or $f.status == "done"
                   or $f.status == "failed" or $f.status == "superseded" or $f.status == "stale")
              and ($w | token) and ($m | token) and ($a | token) and ($art | token)
              and ($at | ts)
            then
              {
                origin: $f.origin,
                dispatch: $f.dispatch_id,
                task: $f.task_id,
                target: $f.target,
                worker: ($w | cap),
                model: ($m | cap),
                account: ($a | cap),
                status: $f.status,
                artifact: ($art | cap),
                artifact_at: $at,
                tested_sha: ($f.tested_sha // "-" | clean | cap),
                check_result: ($f.check_result // "-" | clean | cap),
                evidence: ($f.evidence // "-" | clean | cap),
                outcome: ($f.outcome // "-" | clean | cap),
                related: ($f.related // "-" | clean | cap)
              }
            else null end
        end;
    if type != "object" or (.threads | type) != "array" then
      "INGEST_BAD"
    else
      .threads[] |
      (.message.id | tostring) as $id |
      (.message.revision // 0 | tostring) as $rev |
      (.message.labels.origin // "" | tostring) as $ol |
      (if (.message.labels.parked // "" | tostring) == "1" then "1" else "" end) as $pl |
      if ($id | numeric | not) or ($rev | numeric | not)
          or ($ol != "" and ($ol | valid_id | not)) then
        ["MALFORMED",
         (if ($id | numeric) then $id else "unknown" end),
         (if ($rev | numeric) then $rev else "" end),
         (if ($ol | valid_id) then $ol else "" end)] | join("\u001f")
      else
        ((.message.text // "") | parse) as $p |
        if $p == null then
          ["MALFORMED", $id, $rev, $ol] | join("\u001f")
        else
          ["OK", $id, $rev, $ol, $p.origin, $p.dispatch, $p.task, $p.target,
           $p.worker, $p.model, $p.account, $p.status, $p.artifact, $p.artifact_at,
           $p.tested_sha, $p.check_result, $p.evidence, $p.outcome, $p.related, $pl] | join("\u001f")
        end
      end
    end
  ') || fail "board channel read is not a threads document"
  while IFS="$us" read -r kind id rev origin_label origin dispatch task target worker model account status artifact artifact_at tested_sha check_result evidence outcome related parked || [ -n "${kind:-}" ]; do
    [ -n "${kind:-}" ] || continue
    if [ "$kind" = INGEST_BAD ]; then
      fail "board channel read is not a threads document"
    fi
    if [ "$kind" = MALFORMED ]; then
      if [ "${FAIL_MALFORMED:-0}" = 1 ]; then
        fail "malformed dispatch record on thread $id"
      fi
      if [ "$origin_label" = "$ORIGIN" ]; then
        printf 'warn: skipped malformed dispatch record on thread %s\n' "$id"
      fi
      continue
    fi
    [ "$kind" = OK ] || continue
    fm_board_thread_valid "$id" || fail "board thread id is not numeric: $(fm_board_strip_controls "$id" 40)"
    THREAD_IDS+=("$id")
    THREAD_REVS+=("$rev")
    THREAD_ORIGIN+=("$origin")
    THREAD_DISPATCH+=("$dispatch")
    THREAD_TASK+=("$task")
    THREAD_TARGET+=("$target")
    THREAD_WORKER+=("$worker")
    THREAD_MODEL+=("$model")
    THREAD_ACCOUNT+=("$account")
    THREAD_STATUS+=("$status")
    THREAD_ARTIFACT+=("$artifact")
    THREAD_ARTIFACT_AT+=("$artifact_at")
    THREAD_TESTED_SHA+=("$tested_sha")
    THREAD_CHECK_RESULT+=("$check_result")
    THREAD_EVIDENCE+=("$evidence")
    THREAD_OUTCOME+=("$outcome")
    THREAD_RELATED+=("$related")
    THREAD_PARKED+=("$parked")
  done <<< "$snippet"
}

reset_threads() {
  THREAD_IDS=()
  THREAD_REVS=()
  THREAD_ORIGIN=()
  THREAD_DISPATCH=()
  THREAD_TASK=()
  THREAD_TARGET=()
  THREAD_WORKER=()
  THREAD_MODEL=()
  THREAD_ACCOUNT=()
  THREAD_STATUS=()
  THREAD_ARTIFACT=()
  THREAD_ARTIFACT_AT=()
  THREAD_TESTED_SHA=()
  THREAD_CHECK_RESULT=()
  THREAD_EVIDENCE=()
  THREAD_OUTCOME=()
  THREAD_RELATED=()
  THREAD_PARKED=()
}

apply_thread() {  # <index>
  local i=$1
  P_ORIGIN=${THREAD_ORIGIN[$i]}
  P_DISPATCH=${THREAD_DISPATCH[$i]}
  P_TASK=${THREAD_TASK[$i]}
  P_TARGET=${THREAD_TARGET[$i]}
  P_WORKER=${THREAD_WORKER[$i]}
  P_MODEL=${THREAD_MODEL[$i]}
  P_ACCOUNT=${THREAD_ACCOUNT[$i]}
  P_STATUS=${THREAD_STATUS[$i]}
  P_ARTIFACT=${THREAD_ARTIFACT[$i]}
  P_ARTIFACT_AT=${THREAD_ARTIFACT_AT[$i]}
  P_TESTED_SHA=${THREAD_TESTED_SHA[$i]:--}
  P_CHECK_RESULT=${THREAD_CHECK_RESULT[$i]:--}
  P_EVIDENCE=${THREAD_EVIDENCE[$i]:--}
  P_OUTCOME=${THREAD_OUTCOME[$i]:--}
  P_RELATED=${THREAD_RELATED[$i]:--}
  P_PARKED=${THREAD_PARKED[$i]:-}
  P_PROGRESS_EPOCH=
}

# load_labeled <k=v>...: threads matching every label. Malformed roots fail closed.
load_labeled() {
  local json
  FAIL_MALFORMED=1
  reset_threads
  json=$(board_read_json --limit 500 "$@")
  ingest_page "$json"
}

# load_origin_pages [extra --label args]: this-origin pages via --before.
# Malformed roots warn and skip. A previously seen older cursor ends paging.
load_origin_pages() {
  local json older seen=
  FAIL_MALFORMED=0
  reset_threads
  json=$(board_read_json --limit "$PAGE_LIMIT" --label "origin=$ORIGIN" "$@")
  ingest_page "$json"
  older=$(printf '%s' "$json" | jq -r '.older // empty')
  while [ -n "$older" ] && [ "$older" != null ]; do
    case " $seen " in *" $older "*) break ;; esac
    seen="$seen $older"
    json=$(board_read_json --limit "$PAGE_LIMIT" --before "$older" --label "origin=$ORIGIN" "$@")
    ingest_page "$json"
    older=$(printf '%s' "$json" | jq -r '.older // empty')
  done
}

load_pages() {
  load_origin_pages
}

load_live_pages() {
  load_origin_pages --label "${LIVE_LABEL}=${LIVE_VALUE}"
}

find_index_by_dispatch() {  # <dispatch_id> -> index on stdout, 1 if missing
  local i=0
  while [ "$i" -lt "${#THREAD_IDS[@]}" ]; do
    if [ "${THREAD_DISPATCH[$i]}" = "$1" ] && [ "${THREAD_ORIGIN[$i]}" = "$ORIGIN" ]; then
      printf '%s\n' "$i"
      return 0
    fi
    i=$((i + 1))
  done
  return 1
}

live_indexes_for_task() {
  local i=0
  while [ "$i" -lt "${#THREAD_IDS[@]}" ]; do
    if [ "${THREAD_TASK[$i]}" = "$1" ] && [ "${THREAD_ORIGIN[$i]}" = "$ORIGIN" ] \
      && [ "${THREAD_TARGET[$i]}" = worker ]; then
      case "${THREAD_STATUS[$i]}" in sent|acknowledged) printf '%s\n' "$i" ;; esac
    fi
    i=$((i + 1))
  done
}

post_record() {
  local out id rc=0
  out=$(emit_body | board post "$CHANNEL" --as "$BOARD_DEFAULT_PROFILE" \
    --idempotency-key "${ORIGIN}~${P_DISPATCH}" \
    --label "origin=$P_ORIGIN" \
    --label "dispatch_id=$P_DISPATCH" \
    --label "task_id=$P_TASK" \
    --label "target=$P_TARGET" \
    --label "${LIVE_LABEL}=${LIVE_VALUE}" \
    --file -) || rc=$?
  [ "$rc" -eq 124 ] && exit 124
  [ "$rc" -eq 0 ] || fail "board post failed"
  id=${out#id: }
  id=${id%%$'\n'*}
  fm_board_thread_valid "$id" || fail "board post did not return a thread id"
  printf '%s\n' "$id"
}

edit_record() {  # <thread-id> [revision]
  local args=(edit "$1" --as "$BOARD_DEFAULT_PROFILE" --file -) rc=0 errfile
  EDIT_ERR=
  [ -z "${2-}" ] || args+=(--if-revision "$2")
  errfile=$(mktemp "$DR_TMP/fm-dr-edit.XXXXXX") \
    || return 1
  emit_body | board "${args[@]}" >/dev/null 2>"$errfile" || rc=$?
  EDIT_ERR=$(cat "$errfile" 2>/dev/null || true)
  rm -f "$errfile"
  [ -n "$EDIT_ERR" ] && printf '%s\n' "$(fm_board_strip_controls "$EDIT_ERR" 300)" >&2
  return "$rc"
}

# Timeout returns 124 so send and settle can keep going. Do not exit.
drop_live_label() {  # <thread-id>
  local rc=0
  board label "$1" --as "$BOARD_DEFAULT_PROFILE" --json \
    --unset "$LIVE_LABEL" --unset "$PARKED_LABEL" >/dev/null || rc=$?
  [ "$rc" -eq 124 ] && return 124
  if [ "$rc" -ne 0 ]; then
    printf 'fm-dispatch-record: live label was not dropped on thread %s\n' "$1" >&2
    return "$rc"
  fi
  return 0
}

set_parked_label() {  # <thread-id>
  local rc=0
  board label "$1" --as "$BOARD_DEFAULT_PROFILE" --json \
    "${PARKED_LABEL}=${PARKED_VALUE}" >/dev/null || rc=$?
  [ "$rc" -eq 124 ] && return 124
  if [ "$rc" -ne 0 ]; then
    printf 'fm-dispatch-record: parked label was not set on thread %s\n' "$1" >&2
    return "$rc"
  fi
  return 0
}

reply_stale() {  # <thread-id>
  local rc=0
  emit_body | board reply "$1" --as "$BOARD_DEFAULT_PROFILE" --file - >/dev/null || rc=$?
  [ "$rc" -eq 124 ] && exit 124
  [ "$rc" -eq 0 ] || fail "board reply failed"
}

touch_artifact_time() {
  P_ARTIFACT_AT=$(iso_of "$(fm_now)")
}

cmd_send() {
  local dispatch='' task='' target='' worker=- model=- account=- artifact=-
  local live='' old_id='' old_idx=''
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --dispatch-id) [ -n "${2-}" ] || usage_die "--dispatch-id needs a value"; dispatch=$2; shift 2 ;;
      --task) [ -n "${2-}" ] || usage_die "--task needs a value"; task=$2; shift 2 ;;
      --target) [ -n "${2-}" ] || usage_die "--target needs a value"; target=$2; shift 2 ;;
      --worker) [ -n "${2-}" ] || usage_die "--worker needs a value"; worker=$2; shift 2 ;;
      --model) [ -n "${2-}" ] || usage_die "--model needs a value"; model=$2; shift 2 ;;
      --account) [ -n "${2-}" ] || usage_die "--account needs a value"; account=$2; shift 2 ;;
      --artifact) [ -n "${2-}" ] || usage_die "--artifact needs a value"; artifact=$2; shift 2 ;;
      *) usage_die "unknown flag: $1" ;;
    esac
  done
  valid_id "$dispatch" || usage_die "dispatch id must match [A-Za-z0-9._~-]{1,64}"
  valid_id "$task" || usage_die "task id must match [A-Za-z0-9._~-]{1,64}"
  case "$target" in captain|worker) ;; *) usage_die "target must be captain or worker" ;; esac
  worker=$(token_field "$worker") || usage_die "worker must not contain space, =, or control characters"
  model=$(token_field "$model") || usage_die "model must not contain space, =, or control characters"
  account=$(token_field "$account") || usage_die "account must not contain space, =, or control characters"
  artifact=$(token_field "$artifact") || usage_die "artifact must not contain space, =, or control characters"
  require_board
  load_labeled --label "origin=$ORIGIN" --label "dispatch_id=$dispatch"
  if find_index_by_dispatch "$dispatch" >/dev/null; then
    printf 'replay %s\n' "$dispatch"
    return 0
  fi
  live=''
  if [ "$target" = worker ]; then
    load_labeled --label "origin=$ORIGIN" --label "task_id=$task" --label "target=worker"
    live=$(live_indexes_for_task "$task" || true)
  fi
  P_ORIGIN=$ORIGIN
  P_DISPATCH=$dispatch
  P_TASK=$task
  P_TARGET=$target
  P_WORKER=$worker
  P_MODEL=$model
  P_ACCOUNT=$account
  P_STATUS=sent
  P_ARTIFACT=$artifact
  P_TESTED_SHA=-
  P_CHECK_RESULT=-
  P_EVIDENCE=-
  P_OUTCOME=-
  P_RELATED=-
  touch_artifact_time
  post_record >/dev/null
  for old_idx in $live; do
    [ -n "$old_idx" ] || continue
    apply_thread "$old_idx"
    old_id=$P_DISPATCH
    P_STATUS=superseded
    P_RELATED=$dispatch
    touch_artifact_time
    if ! edit_record "${THREAD_IDS[$old_idx]}" "${THREAD_REVS[$old_idx]}"; then
      printf 'partial sent %s superseded-failed %s\n' "$dispatch" "$old_id"
      printf 'partial sent %s superseded-failed %s\n' "$dispatch" "$old_id" >&2
      return 0
    fi
    drop_live_label "${THREAD_IDS[$old_idx]}" || true
    printf 'superseded %s\n' "$old_id"
  done
  printf 'sent %s\n' "$dispatch"
}

load_one() {  # <dispatch_id>; sets LOADED_IDX
  require_board
  load_labeled --label "origin=$ORIGIN" --label "dispatch_id=$1"
  LOADED_IDX=$(find_index_by_dispatch "$1") || fail "no dispatch record: $1"
  apply_thread "$LOADED_IDX"
}

cmd_ack() {
  local dispatch='' rc=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --dispatch-id) [ -n "${2-}" ] || usage_die "--dispatch-id needs a value"; dispatch=$2; shift 2 ;;
      *) usage_die "unknown flag: $1" ;;
    esac
  done
  valid_id "$dispatch" || usage_die "dispatch id must match [A-Za-z0-9._~-]{1,64}"
  load_one "$dispatch"
  case "$P_STATUS" in
    acknowledged) printf 'acknowledged %s\n' "$dispatch"; return 0 ;;
    sent) ;;
    *) fail "dispatch $dispatch is $P_STATUS and cannot be acknowledged" ;;
  esac
  P_STATUS=acknowledged
  touch_artifact_time
  edit_record "${THREAD_IDS[$LOADED_IDX]}" "${THREAD_REVS[$LOADED_IDX]}" || rc=$?
  [ "$rc" -eq 124 ] && exit 124
  [ "$rc" -eq 0 ] || fail "board edit failed"
  printf 'acknowledged %s\n' "$dispatch"
}

cmd_park() {
  local dispatch='' outcome='' rc=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --dispatch-id) [ -n "${2-}" ] || usage_die "--dispatch-id needs a value"; dispatch=$2; shift 2 ;;
      --outcome) [ -n "${2-}" ] || usage_die "--outcome needs a value"; outcome=$2; shift 2 ;;
      *) usage_die "unknown flag: $1" ;;
    esac
  done
  valid_id "$dispatch" || usage_die "dispatch id must match [A-Za-z0-9._~-]{1,64}"
  [ -n "$outcome" ] || usage_die "--outcome is required"
  load_one "$dispatch"
  case "$P_STATUS" in
    sent|acknowledged) ;;
    *) fail "dispatch $dispatch is $P_STATUS and cannot be parked" ;;
  esac
  P_OUTCOME=$(fold_field "$outcome" | truncate_utf8_bytes 200)
  edit_record "${THREAD_IDS[$LOADED_IDX]}" "${THREAD_REVS[$LOADED_IDX]}" || rc=$?
  [ "$rc" -eq 124 ] && exit 124
  [ "$rc" -eq 0 ] || fail "board edit failed"
  set_parked_label "${THREAD_IDS[$LOADED_IDX]}" || rc=$?
  [ "$rc" -eq 124 ] && exit 124
  [ "$rc" -eq 0 ] || fail "board label failed"
  printf 'parked %s\n' "$dispatch"
}

# Stale completion of a dispatch that is not sent/acknowledged: reply, exit 3.
stale_complete() {  # <dispatch> <outcome> <tested_sha> <check_result> <evidence>
  local dispatch=$1 outcome=$2 tested_sha=$3 check_result=$4 evidence=$5
  local live='' live_id='' live_idx=''
  load_labeled --label "origin=$ORIGIN" --label "task_id=$P_TASK"
  live=$(live_indexes_for_task "$P_TASK" || true)
  for live_idx in $live; do
    [ -n "$live_idx" ] || continue
    apply_thread "$live_idx"
    live_id=$P_DISPATCH
  done
  load_one "$dispatch"
  P_STATUS=stale
  P_OUTCOME=$(fold_field "$outcome" | truncate_utf8_bytes 200)
  P_TESTED_SHA=$(fold_field "$tested_sha" | truncate_utf8_bytes 200)
  P_CHECK_RESULT=$(fold_field "$check_result" | truncate_utf8_bytes 200)
  P_EVIDENCE=$(fold_field "$evidence" | truncate_utf8_bytes 200)
  P_RELATED=${live_id:--}
  touch_artifact_time
  reply_stale "${THREAD_IDS[$LOADED_IDX]}"
  printf 'stale %s live=%s\n' "$dispatch" "${live_id:-none}"
  exit 3
}

settle() {  # done|failed
  local want=$1 dispatch='' outcome='' tested_sha=- check_result=- evidence=-
  local rc=0
  shift
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --dispatch-id) [ -n "${2-}" ] || usage_die "--dispatch-id needs a value"; dispatch=$2; shift 2 ;;
      --outcome) [ -n "${2-}" ] || usage_die "--outcome needs a value"; outcome=$2; shift 2 ;;
      --tested-sha) [ -n "${2-}" ] || usage_die "--tested-sha needs a value"; tested_sha=$2; shift 2 ;;
      --check-result) [ -n "${2-}" ] || usage_die "--check-result needs a value"; check_result=$2; shift 2 ;;
      --evidence) [ -n "${2-}" ] || usage_die "--evidence needs a value"; evidence=$2; shift 2 ;;
      *) usage_die "unknown flag: $1" ;;
    esac
  done
  valid_id "$dispatch" || usage_die "dispatch id must match [A-Za-z0-9._~-]{1,64}"
  [ -n "$outcome" ] || usage_die "--outcome is required"
  load_one "$dispatch"
  if [ "$P_STATUS" = "$want" ]; then
    drop_live_label "${THREAD_IDS[$LOADED_IDX]}" || true
    printf '%s %s\n' "$want" "$dispatch"
    return 0
  fi
  case "$P_STATUS" in
    sent|acknowledged) ;;
    *) stale_complete "$dispatch" "$outcome" "$tested_sha" "$check_result" "$evidence" ;;
  esac
  P_STATUS=$want
  P_OUTCOME=$(fold_field "$outcome" | truncate_utf8_bytes 200)
  P_TESTED_SHA=$(fold_field "$tested_sha" | truncate_utf8_bytes 200)
  P_CHECK_RESULT=$(fold_field "$check_result" | truncate_utf8_bytes 200)
  apply_evidence
  touch_artifact_time
  edit_record "${THREAD_IDS[$LOADED_IDX]}" "${THREAD_REVS[$LOADED_IDX]}" || rc=$?
  if [ "$rc" -ne 0 ] && [ "$rc" -ne 124 ]; then
    case "$EDIT_ERR" in
      *revision*conflict*)
        load_one "$dispatch"
        if [ "$P_STATUS" = "$want" ]; then
          drop_live_label "${THREAD_IDS[$LOADED_IDX]}" || true
          printf '%s %s\n' "$want" "$dispatch"
          return 0
        fi
        case "$P_STATUS" in
          sent|acknowledged)
            P_STATUS=$want
            P_OUTCOME=$(fold_field "$outcome" | truncate_utf8_bytes 200)
            P_TESTED_SHA=$(fold_field "$tested_sha" | truncate_utf8_bytes 200)
            P_CHECK_RESULT=$(fold_field "$check_result" | truncate_utf8_bytes 200)
            apply_evidence
            touch_artifact_time
            rc=0
            edit_record "${THREAD_IDS[$LOADED_IDX]}" "${THREAD_REVS[$LOADED_IDX]}" || rc=$?
            ;;
          *)
            stale_complete "$dispatch" "$outcome" "$tested_sha" "$check_result" "$evidence"
            ;;
        esac
        ;;
    esac
  fi
  [ "$rc" -eq 124 ] && exit 124
  [ "$rc" -eq 0 ] || fail "board edit failed"
  drop_live_label "${THREAD_IDS[$LOADED_IDX]}" || true
  printf '%s %s\n' "$want" "$dispatch"
}

cmd_list() {
  local task='' dispatch='' i=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --task) [ -n "${2-}" ] || usage_die "--task needs a value"; task=$2; shift 2 ;;
      --dispatch-id) [ -n "${2-}" ] || usage_die "--dispatch-id needs a value"; dispatch=$2; shift 2 ;;
      *) usage_die "unknown flag: $1" ;;
    esac
  done
  [ -z "$task" ] || valid_id "$task" || usage_die "task id must match [A-Za-z0-9._~-]{1,64}"
  [ -z "$dispatch" ] || valid_id "$dispatch" || usage_die "dispatch id must match [A-Za-z0-9._~-]{1,64}"
  require_board
  load_pages
  while [ "$i" -lt "${#THREAD_IDS[@]}" ]; do
    apply_thread "$i"
    i=$((i + 1))
    [ "$P_ORIGIN" = "$ORIGIN" ] || continue
    [ -z "$task" ] || [ "$P_TASK" = "$task" ] || continue
    [ -z "$dispatch" ] || [ "$P_DISPATCH" = "$dispatch" ] || continue
    print_dispatch_line DISPATCH
  done
}

cmd_show() {
  local dispatch=${1-}
  [ -n "$dispatch" ] || usage_die "show needs a dispatch id"
  valid_id "$dispatch" || usage_die "dispatch id must match [A-Za-z0-9._~-]{1,64}"
  load_one "$dispatch"
  print_dispatch_line STATE
  emit_body
}

# newest_worker_artifact <task-id>: print "<epoch><TAB>data/<id>/<rel>" for the
# newest file under data/<id>/, or return 1 when that directory is empty.
newest_worker_artifact() {
  local root
  root="${FM_DATA_OVERRIDE:-$FM_HOME/data}/$1"
  [ -d "$root" ] || return 1
  python3 -c '
import os, sys
root, task = sys.argv[1], sys.argv[2]
newest = None
for dirpath, _dirs, files in os.walk(root):
    for name in files:
        path = os.path.join(dirpath, name)
        try:
            mtime = os.stat(path).st_mtime
        except OSError:
            continue
        if not os.path.isfile(path):
            continue
        if newest is None or mtime > newest[0]:
            newest = (mtime, path)
if newest is None:
    sys.exit(1)
rel = os.path.relpath(newest[1], root).replace("\\", "/")
if rel.startswith(".."):
    sys.exit(1)
sys.stdout.write("%d\tdata/%s/%s\n" % (int(newest[0]), task, rel))
' "$root" "$1"
}

# refresh_live_worker_artifact <index>: edit the live worker record when the
# newest on-disk mtime is newer than stored artifact_at, or stored is empty.
# Sets P_PROGRESS_EPOCH to the newer of stored artifact_at and the local
# newest mtime. A relative path with space or = is not stored as the artifact
# pointer; it still counts as progress.
refresh_live_worker_artifact() {
  local idx=$1 newest epoch ptr iso rc=0 stored_epoch ptr_ok=0
  P_PROGRESS_EPOCH=$(epoch_of_iso "$P_ARTIFACT_AT" 2>/dev/null || true)
  [ "$P_TARGET" = worker ] || return 0
  newest=$(newest_worker_artifact "$P_TASK") || return 0
  epoch=${newest%%$'\t'*}
  ptr=${newest#*$'\t'}
  [ -n "$epoch" ] || return 0
  stored_epoch=$P_PROGRESS_EPOCH
  if [ -z "$P_PROGRESS_EPOCH" ] || [ "$epoch" -gt "$P_PROGRESS_EPOCH" ]; then
    P_PROGRESS_EPOCH=$epoch
  fi
  [ -n "$ptr" ] || return 0
  if ptr=$(token_field "$ptr"); then
    ptr_ok=1
  fi
  [ "$ptr_ok" = 1 ] || return 0
  if [ -n "$stored_epoch" ] && [ "$epoch" -le "$stored_epoch" ]; then
    return 0
  fi
  iso=$(iso_of "$epoch")
  [ "$ptr" = "$P_ARTIFACT" ] && [ "$iso" = "$P_ARTIFACT_AT" ] && return 0
  P_ARTIFACT=$ptr
  P_ARTIFACT_AT=$iso
  edit_record "${THREAD_IDS[$idx]}" "${THREAD_REVS[$idx]}" || rc=$?
  [ "$rc" -eq 124 ] && exit 124
  if [ "$rc" -ne 0 ]; then
    printf 'fm-dispatch-record: artifact refresh edit failed on thread %s (exit %s)\n' \
      "${THREAD_IDS[$idx]}" "$rc" >&2
    P_ARTIFACT=${THREAD_ARTIFACT[$idx]}
    P_ARTIFACT_AT=${THREAD_ARTIFACT_AT[$idx]}
    P_PROGRESS_EPOCH=$epoch
    if [ -n "$stored_epoch" ] && [ "$stored_epoch" -gt "$P_PROGRESS_EPOCH" ]; then
      P_PROGRESS_EPOCH=$stored_epoch
    fi
    return 0
  fi
}

cmd_check() {
  local i=0 now stale_secs
  require_board
  load_live_pages
  now=$(fm_now)
  stale_secs=$((STALE_HOURS * 3600))
  while [ "$i" -lt "${#THREAD_IDS[@]}" ]; do
    apply_thread "$i"
    if [ "$P_ORIGIN" = "$ORIGIN" ]; then
      case "$P_STATUS" in
        sent|acknowledged)
          if [ "${P_PARKED:-}" = "$PARKED_VALUE" ]; then
            print_dispatch_line LIVE
          else
            refresh_live_worker_artifact "$i"
            print_dispatch_line LIVE
            if [ -z "${P_PROGRESS_EPOCH:-}" ] || [ $((now - P_PROGRESS_EPOCH)) -ge "$stale_secs" ]; then
              print_dispatch_line STUCK
            fi
          fi
          ;;
        done|failed|superseded)
          drop_live_label "${THREAD_IDS[$i]}" || true
          ;;
      esac
    fi
    i=$((i + 1))
  done
}

case "${1-}" in
  -h|--help|help) usage; exit 0 ;;
  send) shift; cmd_send "$@" ;;
  ack) shift; cmd_ack "$@" ;;
  complete) shift; settle "done" "$@" ;;
  fail) shift; settle failed "$@" ;;
  park) shift; cmd_park "$@" ;;
  list) shift; cmd_list "$@" ;;
  show) shift; cmd_show "$@" ;;
  check) shift; [ "$#" -eq 0 ] || usage_die "check takes no arguments"; cmd_check ;;
  '') usage >&2; exit 2 ;;
  *) usage_die "unknown command: $1" ;;
esac
