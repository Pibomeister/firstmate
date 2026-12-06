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
# and supersede. A stale completion is a reply on that thread.
#
# Lookup of one dispatch uses board labels (dispatch_id, origin). A worker
# supersede lists live worker attempts for that origin and task_id the same way.
# list and check page this home's records with --label origin=$ORIGIN and
# --before from each page's older cursor; they do not rely on a single default
# page of 50. Each page is parsed in one jq pass. Board order is newest
# activity last on each page; list prints that order, not a re-sort.
#
# send is idempotent: a second send of the same origin and dispatch_id prints
# replay and posts nothing new (board --idempotency-key plus a labeled read).
# A worker send for a task that already has a live worker attempt (status sent
# or acknowledged) with a different dispatch_id posts the new thread first,
# then edits the old one to superseded. If that edit fails it prints
# `partial sent <new> superseded-failed <old>` and exits 0: the new record is
# live. Captain orders share task_id captain and do not supersede each other.
# complete and fail settle a dispatch whose own status is sent or acknowledged.
# Settling a record already at the wanted status prints that status and exits 0
# with no reply. A completion whose dispatch_id is not live is recorded as a
# stale reply, prints stale, and exits 3.
# tested_sha, check_result, and evidence are separate fields. A done status
# is never treated as a passing check.
# Captain-order artifact is `-`: the order body is home-local and other bots
# cannot read that path. Worker artifact is a fleet-relative pointer.
#
# list prints one DISPATCH line per this-origin record in board order. show
# prints STATE then the record body. check prints one LIVE line per sent or
# acknowledged this-origin record. Before judging STUCK it refreshes each live
# worker record with the newest file under that worker's data/<id>/ and that
# file's mtime, editing the thread only when the pointer or time changed
# (--if-revision). STUCK then means no new artifact for dispatch-stale-hours
# (default 2). An empty channel, including the board CLI's channel_not_found /
# "Couldn't find channel" read, is an empty list. A missing, unreachable, or
# malformed board is refused: report, write nothing, exit 1. Absent
# config/board (and BOARD_URL) is that same refusal for this CLI; spawn, order,
# and teardown skip the write unless config/board has the exact line
# dispatch-record=on.
# A malformed root whose labels.origin is this home is skipped with warn on
# list and check. Other roots are skipped silently. A malformed root whose
# labels match the dispatch or task being written is refused (exit 1, write
# nothing). worker, model, account, and artifact reject space and `=`.
# complete/fail store at most 200 UTF-8 bytes of outcome, cut on a codepoint
# boundary. Board text is control-stripped on read. Board CLI stderr is not
# mixed into a successful payload.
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
BOARD_TIMEOUT=${FM_DISPATCH_BOARD_TIMEOUT:-8}
PAGE_LIMIT=${FM_DISPATCH_PAGE_LIMIT:-50}
BOARD_LAST_ERR=
STALE_HOURS=2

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
  case "$1" in ''|*[!A-Za-z0-9._~-]*) return 1 ;; esac
  return 0
}

fold_field() {
  local v=${1:--}
  v=${v//$'\t'/ }
  v=${v//$'\r'/ }
  v=${v//$'\n'/ }
  printf '%s' "$v"
}

# token_field: worker, model, account, or artifact. No spaces or '='.
token_field() {
  local v
  v=$(fold_field "$1")
  case "$v" in
    *[[:space:]]*|*=*) return 1 ;;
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
  BOARD_LAST_ERR=
  errfile=$(mktemp "${TMPDIR:-/tmp}/fm-dr-err.XXXXXX") \
    || fail "cannot capture board stderr"
  out=$(FM_HOME="$FM_HOME" fm_run_timed "$BOARD_TIMEOUT" \
    bash "$SCRIPT_DIR/fm-board.sh" "$@" 2>"$errfile") || rc=$?
  err=$(cat "$errfile" 2>/dev/null || true)
  rm -f "$errfile"
  BOARD_LAST_ERR=$err
  if [ "$rc" -eq 124 ] || fm_timed_out "$rc"; then
    printf 'fm-dispatch-record: board timed out\n' >&2
    [ -n "$err" ] && printf '%s\n' "$err" >&2
    return 124
  fi
  if [ "$rc" -ne 0 ]; then
    printf '%s\n' "${err:-$out}" >&2
    return "$rc"
  fi
  [ -n "$err" ] && printf '%s\n' "$err" >&2
  printf '%s' "$out"
}

# board_read_json <extra args...>: JSON from fm-board.sh read --json, or fail.
# A missing channel (Couldn't find channel / channel_not_found) is empty.
board_read_json() {
  local out err rc=0 errfile
  errfile=$(mktemp "${TMPDIR:-/tmp}/fm-dr-read.XXXXXX") \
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
      *'Couldn'\''t find channel'*|*'channel_not_found'*|*'no channel'*|*'No channel'*)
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

strip_line() {
  local v=$1
  v=${v//$'\000'/}; v=${v//$'\001'/}; v=${v//$'\002'/}; v=${v//$'\003'/}
  v=${v//$'\004'/}; v=${v//$'\005'/}; v=${v//$'\006'/}; v=${v//$'\007'/}
  v=${v//$'\010'/}
  v=${v//$'\013'/}; v=${v//$'\014'/}; v=${v//$'\015'/}; v=${v//$'\016'/}
  v=${v//$'\017'/}; v=${v//$'\020'/}; v=${v//$'\021'/}; v=${v//$'\022'/}
  v=${v//$'\023'/}; v=${v//$'\024'/}; v=${v//$'\025'/}; v=${v//$'\026'/}
  v=${v//$'\027'/}; v=${v//$'\030'/}; v=${v//$'\031'/}; v=${v//$'\032'/}
  v=${v//$'\033'/}; v=${v//$'\034'/}; v=${v//$'\035'/}; v=${v//$'\036'/}
  v=${v//$'\037'/}; v=${v//$'\177'/}
  printf '%s' "$v"
}

# parse_body <text>: set P_* fields or return 1 if the body is not a record.
parse_body() {
  local text=$1 line key value
  P_ORIGIN=; P_DISPATCH=; P_TASK=; P_TARGET=; P_WORKER=-; P_MODEL=-; P_ACCOUNT=-
  P_STATUS=; P_ARTIFACT=-; P_ARTIFACT_AT=-; P_TESTED_SHA=-
  P_CHECK_RESULT=-; P_EVIDENCE=-; P_OUTCOME=-; P_RELATED=-
  [ -n "$text" ] || return 1
  IFS= read -r line < <(printf '%s\n' "$text") || return 1
  line=$(strip_line "$line")
  [ "$line" = "$RECORD_KIND" ] || return 1
  while IFS= read -r line; do
    line=$(strip_line "$line")
    case "$line" in
      '') continue ;;
      *=*) ;;
      *) return 1 ;;
    esac
    key=${line%%=*}
    value=${line#*=}
    case "$key" in
      origin) P_ORIGIN=$value ;;
      dispatch_id) P_DISPATCH=$value ;;
      task_id) P_TASK=$value ;;
      target) P_TARGET=$value ;;
      worker) P_WORKER=$value ;;
      model) P_MODEL=$value ;;
      account) P_ACCOUNT=$value ;;
      status) P_STATUS=$value ;;
      artifact) P_ARTIFACT=$value ;;
      artifact_at) P_ARTIFACT_AT=$value ;;
      tested_sha) P_TESTED_SHA=$value ;;
      check_result) P_CHECK_RESULT=$value ;;
      evidence) P_EVIDENCE=$value ;;
      outcome) P_OUTCOME=$value ;;
      related) P_RELATED=$value ;;
      *) ;;
    esac
  done < <(printf '%s\n' "$text" | tail -n +2)
  valid_id "$P_ORIGIN" || return 1
  valid_id "$P_DISPATCH" || return 1
  valid_id "$P_TASK" || return 1
  case "$P_TARGET" in captain|worker) ;; *) return 1 ;; esac
  case "$P_STATUS" in sent|acknowledged|done|failed|superseded|stale) ;; *) return 1 ;; esac
  token_field "$P_WORKER" >/dev/null || return 1
  token_field "$P_MODEL" >/dev/null || return 1
  token_field "$P_ACCOUNT" >/dev/null || return 1
  token_field "$P_ARTIFACT" >/dev/null || return 1
  P_WORKER=$(token_field "$P_WORKER")
  P_MODEL=$(token_field "$P_MODEL")
  P_ACCOUNT=$(token_field "$P_ACCOUNT")
  P_ARTIFACT=$(token_field "$P_ARTIFACT")
  return 0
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

# ingest_thread_fields: append one thread from id/rev/origin_label/text.
# FAIL_MALFORMED=1 refuses. Warn only for a malformed root of this home.
ingest_thread_fields() {
  fm_board_thread_valid "$id" || fail "board thread id is not numeric: $(fm_board_strip_controls "$id" 40)"
  if parse_body "$text"; then
    store_thread_fields "$id" "$rev"
    return 0
  fi
  if [ "${FAIL_MALFORMED:-0}" = 1 ]; then
    fail "malformed dispatch record on thread $id"
  fi
  if [ "$origin_label" = "$ORIGIN" ]; then
    printf 'warn: skipped malformed dispatch record on thread %s\n' "$id"
  fi
}

# ingest_page <json>: one jq pass over the threads array.
ingest_page() {
  local json=$1 snippet INGEST_BAD=0 id rev origin_label text
  snippet=$(printf '%s' "$json" | jq -r '
    if type != "object" or (.threads | type) != "array" then
      "INGEST_BAD=1"
    else
      .threads[] |
      "id=\(.message.id|tostring|@sh); rev=\(.message.revision // 0|@sh); origin_label=\(.message.labels.origin // ""|@sh); text=\(.message.text // ""|@sh); ingest_thread_fields"
    end
  ') || fail "board channel read is not a threads document"
  eval "$snippet"
  [ "$INGEST_BAD" != 1 ] || fail "board channel read is not a threads document"
}

reset_threads() {
  THREAD_IDS=()
  THREAD_BODIES=()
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
  P_TESTED_SHA=-
  P_CHECK_RESULT=-
  P_EVIDENCE=-
  P_OUTCOME=-
  P_RELATED=-
}

store_thread_fields() {  # <id> <rev>
  THREAD_IDS+=("$1")
  THREAD_BODIES+=("$text")
  THREAD_REVS+=("$2")
  THREAD_ORIGIN+=("$P_ORIGIN")
  THREAD_DISPATCH+=("$P_DISPATCH")
  THREAD_TASK+=("$P_TASK")
  THREAD_TARGET+=("$P_TARGET")
  THREAD_WORKER+=("$P_WORKER")
  THREAD_MODEL+=("$P_MODEL")
  THREAD_ACCOUNT+=("$P_ACCOUNT")
  THREAD_STATUS+=("$P_STATUS")
  THREAD_ARTIFACT+=("$P_ARTIFACT")
  THREAD_ARTIFACT_AT+=("$P_ARTIFACT_AT")
}

# load_labeled <k=v>...: threads matching every label. Malformed roots fail closed.
load_labeled() {
  local json
  FAIL_MALFORMED=1
  reset_threads
  json=$(board_read_json --limit 500 "$@")
  ingest_page "$json"
}

# load_pages: this-origin pages via --label origin= and older/--before.
# Malformed roots warn and skip.
load_pages() {
  local json older
  FAIL_MALFORMED=0
  reset_threads
  json=$(board_read_json --limit "$PAGE_LIMIT" --label "origin=$ORIGIN")
  ingest_page "$json"
  older=$(printf '%s' "$json" | jq -r '.older // empty')
  while [ -n "$older" ] && [ "$older" != null ]; do
    json=$(board_read_json --limit "$PAGE_LIMIT" --before "$older" --label "origin=$ORIGIN")
    ingest_page "$json"
    older=$(printf '%s' "$json" | jq -r '.older // empty')
  done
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
    --file -) || rc=$?
  [ "$rc" -eq 124 ] && exit 124
  [ "$rc" -eq 0 ] || fail "board post failed"
  id=${out#id: }
  id=${id%%$'\n'*}
  fm_board_thread_valid "$id" || fail "board post did not return a thread id"
  printf '%s\n' "$id"
}

edit_record() {  # <thread-id> [revision]
  local args=(edit "$1" --as "$BOARD_DEFAULT_PROFILE" --file -) rc=0
  [ -z "${2-}" ] || args+=(--if-revision "$2")
  emit_body | board "${args[@]}" >/dev/null || rc=$?
  return "$rc"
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
  valid_id "$dispatch" || usage_die "dispatch id must match [A-Za-z0-9._~-]+"
  valid_id "$task" || usage_die "task id must match [A-Za-z0-9._~-]+"
  case "$target" in captain|worker) ;; *) usage_die "target must be captain or worker" ;; esac
  worker=$(token_field "$worker") || usage_die "worker must not contain space or ="
  model=$(token_field "$model") || usage_die "model must not contain space or ="
  account=$(token_field "$account") || usage_die "account must not contain space or ="
  artifact=$(token_field "$artifact") || usage_die "artifact must not contain space or ="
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
    parse_body "${THREAD_BODIES[$old_idx]}"
    old_id=$P_DISPATCH
    P_STATUS=superseded
    P_RELATED=$dispatch
    touch_artifact_time
    if ! edit_record "${THREAD_IDS[$old_idx]}" "${THREAD_REVS[$old_idx]}"; then
      printf 'partial sent %s superseded-failed %s\n' "$dispatch" "$old_id"
      return 0
    fi
    printf 'superseded %s\n' "$old_id"
  done
  printf 'sent %s\n' "$dispatch"
}

load_one() {  # <dispatch_id>; sets LOADED_IDX
  require_board
  load_labeled --label "origin=$ORIGIN" --label "dispatch_id=$1"
  LOADED_IDX=$(find_index_by_dispatch "$1") || fail "no dispatch record: $1"
  parse_body "${THREAD_BODIES[$LOADED_IDX]}"
}

cmd_ack() {
  local dispatch='' rc=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --dispatch-id) [ -n "${2-}" ] || usage_die "--dispatch-id needs a value"; dispatch=$2; shift 2 ;;
      *) usage_die "unknown flag: $1" ;;
    esac
  done
  valid_id "$dispatch" || usage_die "dispatch id must match [A-Za-z0-9._~-]+"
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

settle() {  # done|failed
  local want=$1 dispatch='' outcome='' tested_sha=- check_result=- evidence=-
  local live='' live_id='' live_idx='' rc=0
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
  valid_id "$dispatch" || usage_die "dispatch id must match [A-Za-z0-9._~-]+"
  [ -n "$outcome" ] || usage_die "--outcome is required"
  load_one "$dispatch"
  if [ "$P_STATUS" = "$want" ]; then
    printf '%s %s\n' "$want" "$dispatch"
    return 0
  fi
  case "$P_STATUS" in
    sent|acknowledged) ;;
    *)
      load_labeled --label "origin=$ORIGIN" --label "task_id=$P_TASK"
      live=$(live_indexes_for_task "$P_TASK" || true)
      for live_idx in $live; do
        [ -n "$live_idx" ] || continue
        parse_body "${THREAD_BODIES[$live_idx]}"
        live_id=$P_DISPATCH
      done
      load_one "$dispatch"
      P_STATUS=stale
      P_OUTCOME=$(fold_field "$outcome" | truncate_utf8_bytes 200)
      P_TESTED_SHA=$(fold_field "$tested_sha")
      P_CHECK_RESULT=$(fold_field "$check_result")
      P_EVIDENCE=$(fold_field "$evidence")
      P_RELATED=${live_id:--}
      touch_artifact_time
      reply_stale "${THREAD_IDS[$LOADED_IDX]}"
      printf 'stale %s live=%s\n' "$dispatch" "${live_id:-none}"
      exit 3
      ;;
  esac
  P_STATUS=$want
  P_OUTCOME=$(fold_field "$outcome" | truncate_utf8_bytes 200)
  P_TESTED_SHA=$(fold_field "$tested_sha")
  P_CHECK_RESULT=$(fold_field "$check_result")
  P_EVIDENCE=$(fold_field "$evidence")
  if [ "$evidence" != - ]; then
    P_ARTIFACT=$(token_field "$evidence") || P_ARTIFACT=-
  fi
  touch_artifact_time
  edit_record "${THREAD_IDS[$LOADED_IDX]}" "${THREAD_REVS[$LOADED_IDX]}" || rc=$?
  [ "$rc" -eq 124 ] && exit 124
  [ "$rc" -eq 0 ] || fail "board edit failed"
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
  [ -z "$task" ] || valid_id "$task" || usage_die "task id must match [A-Za-z0-9._~-]+"
  [ -z "$dispatch" ] || valid_id "$dispatch" || usage_die "dispatch id must match [A-Za-z0-9._~-]+"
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
  valid_id "$dispatch" || usage_die "dispatch id must match [A-Za-z0-9._~-]+"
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
# newest on-disk artifact pointer or mtime changed.
refresh_live_worker_artifact() {
  local idx=$1 newest epoch ptr iso rc=0
  [ "$P_TARGET" = worker ] || return 0
  newest=$(newest_worker_artifact "$P_TASK") || return 0
  epoch=${newest%%$'\t'*}
  ptr=${newest#*$'\t'}
  [ -n "$epoch" ] && [ -n "$ptr" ] || return 0
  ptr=$(token_field "$ptr") || return 0
  iso=$(iso_of "$epoch")
  [ "$ptr" = "$P_ARTIFACT" ] && [ "$iso" = "$P_ARTIFACT_AT" ] && return 0
  P_ARTIFACT=$ptr
  P_ARTIFACT_AT=$iso
  edit_record "${THREAD_IDS[$idx]}" "${THREAD_REVS[$idx]}" || rc=$?
  [ "$rc" -eq 124 ] && exit 124
  if [ "$rc" -ne 0 ]; then
    apply_thread "$idx"
    return 0
  fi
  THREAD_BODIES[idx]=$(emit_body)
  THREAD_REVS[idx]=$((THREAD_REVS[idx] + 1))
  THREAD_ARTIFACT[idx]=$P_ARTIFACT
  THREAD_ARTIFACT_AT[idx]=$P_ARTIFACT_AT
}

cmd_check() {
  local i=0 now stale_secs at_epoch
  require_board
  load_pages
  now=$(fm_now)
  stale_secs=$((STALE_HOURS * 3600))
  while [ "$i" -lt "${#THREAD_IDS[@]}" ]; do
    apply_thread "$i"
    if [ "$P_ORIGIN" = "$ORIGIN" ]; then
      case "$P_STATUS" in
        sent|acknowledged)
          refresh_live_worker_artifact "$i"
          print_dispatch_line LIVE
          at_epoch=$(epoch_of_iso "$P_ARTIFACT_AT" 2>/dev/null || true)
          if [ -z "$at_epoch" ] || [ $((now - at_epoch)) -ge "$stale_secs" ]; then
            print_dispatch_line STUCK
          fi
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
  list) shift; cmd_list "$@" ;;
  show) shift; cmd_show "$@" ;;
  check) shift; [ "$#" -eq 0 ] || usage_die "check takes no arguments"; cmd_check ;;
  '') usage >&2; exit 2 ;;
  *) usage_die "unknown command: $1" ;;
esac
