#!/usr/bin/env bash
# fm-host-audit.sh - one read-only host audit: measure disk, load, memory,
# processes, working copies and stale owner claims, write one report and one
# heartbeat line, and tell the main home about what crossed a level.
# It uses no model and no agent session, and it removes nothing.
#
# Usage:
#   FM_HOME=<main-home> fm-host-audit.sh [run]
#       One audit for a 6-hour cadence.
#   FM_HOME=<main-home> fm-host-audit.sh run --dry-run
#       Print the same report and name what would be sent. Writes no report or
#       heartbeat, sends no wake or order, and records nothing, so this run
#       never stands in for one that publishes.
#   fm-host-audit.sh --help
#
# Levels: ok, note (in the report only), wake (one check wake in the main
# home's queue naming every condition at wake or page), page (also one durable
# captain order per condition, sender host-audit, fixed text, so a condition
# that still holds keeps one open order). A quiet audit sends nothing new. An
# order not confirmed sent inside the time budget stays recorded, and every
# later run retries it until it is sent, even when its condition has cleared.
# unknown is a measure whose probe failed, timed out, was skipped, or had no
# fresh source; it is never reported as ok. A known wake or page in the same
# measure outranks an unknown part of it.
#
# Measures, one "measure=<name> level=<level> ..." line each:
#   disk_free       df on /System/Volumes/Data, or / where that is absent.
#   disk_growth     free space lost since the host ledger row about
#                   growth_window_secs old; page when the disk would fill
#                   within growth_page_full_hours at that rate.
#   load            load per core, averaged over the last hour of host ledger
#                   rows; page only when two audits in a row are over load_page.
#   memory          swap used, and the newest state/memory-guard.tsv sample of
#                   the main home; note on swap, wake on a guard alarm, page on
#                   an alarm in two audits in a row.
#   processes       one ps snapshot by kind (agent, mcp, test, other) and age,
#                   agent as bin/fm-agent-process-lib.sh identifies it; wake when
#                   agent processes exceed agent_ratio_wake times the task
#                   records not proved dead; unknown below that while any
#                   session cannot be read.
#   working_copies  every directory holding .git one or two levels under
#                   worktree_roots, plus recorded task worktrees: landed (clean
#                   with HEAD on the default branch, the local one too for a
#                   mode=local-only record, or within the recorded head of the
#                   record's current PR once merged), dirty, local_only (HEAD on
#                   no remote ref), pushed, unknown (also a merged PR head that
#                   cannot be compared), from local refs only (no fetch). An
#                   unreadable root, directory or size leaves the measure
#                   incomplete; the overload size skip does not.
#                   landed_unreleased is an owned landed copy with a recorded
#                   merged PR, or whose session is proved gone, and never a
#                   secondmate home; wake above landed_unreleased_wake.
#   stale_claims    task records whose session is dead or missing and whose
#                   status log declares no wait (secondmate records excluded).
#                   note when any, wake over claim_wake_hours, page over
#                   claim_page_hours; age is since the newest change to the
#                   record or its status log. The report lists each. An
#                   unreadable status log, or a tmux record naming another
#                   server than this process addresses, is unknown.
#
# Owners are the task records of FM_HOME and of every local secondmate home its
# data/secondmates.md reaches. When any of them cannot be read, or a registry
# line starts with "- " and does not parse, ownership and claims are unknown.
# Remote homes are audited on their own host.
#
# Time: the whole run is bounded by budget_secs, a tenth of it (at most 30 s)
# held back for writing the result; every external probe gets the smaller of
# probe_secs and what remains, and is skipped when nothing remains. Session
# probes and process identification run eight at a time; identification and
# delivery are bounded by what remains rather than by probe_secs, and delivery
# may also use the held-back tenth.
# Over scan_load_per_core the working-copy size scan is skipped. Each skip is a
# "skipped:" line in the report and makes the heartbeat partial.
#
# Files, in ${XDG_STATE_HOME:-$HOME/.local/state}/firstmate/host-audit
# (FM_HOST_AUDIT_DIR overrides it):
#   report-latest.txt  the newest report
#   heartbeat.log      one line per run, newest last:
#     host-audit-heartbeat v1 start=<epoch> end=<epoch> result=<ok|partial|failed>
#       worst=<ok|note|wake|page> unknown=<n> host=<name>
#     (one physical line). failed means the report or a wake or order could not
#     be written, or the run stopped early. Trimmed to 2000 lines.
#   prior              the two-in-a-row readings of the last run
#   unsent-orders      measures whose page order is not yet confirmed sent
# The host ledger is read from FM_HOST_LEDGER_DIR or its default
# (bin/fm-host-ledger.sh owns the format).
#
# config/host-audit (optional key=value; # lines and blanks ignored; the last
# line for a key wins; a non-numeric value, or zero for budget_secs, probe_secs
# or growth_window_secs, keeps its default with a note).
# Keys and defaults:
#   disk_note_gib=100 disk_wake_gib=60 disk_page_gib=30
#   growth_window_secs=21600 growth_note_gib=10 growth_wake_gib=20
#   growth_page_full_hours=48
#   load_note=1.5 load_wake=3 load_page=6
#   swap_note_gib=8 memory_record_max_age_secs=1200
#   agent_ratio_wake=1.5 landed_unreleased_wake=10
#   claim_wake_hours=24 claim_page_hours=72
#   budget_secs=300 probe_secs=10 scan_load_per_core=6
#   worktree_roots=$HOME/orca/workspaces   (colon list)
#
# Exit status: 0 a real run was published, or a dry run only printed, whatever
# it found; 1 it was refused or could not publish or send; 2 usage error.
# Test seams, honoured only with FM_TEST_SEAM=1: FM_HOST_AUDIT_VOLUME,
# FM_HOST_AUDIT_CORES and FM_HOST_AUDIT_MEMINFO.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"

usage() {
  sed -n '2,/^set -u/p' "$0" | sed '$d; s/^# \{0,1\}//'
}

DRY_RUN=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --help|-h) usage; exit 0 ;;
    --dry-run) DRY_RUN=1 ;;
    run) ;;
    *) echo "usage: fm-host-audit.sh [run] [--dry-run] | --help" >&2; exit 2 ;;
  esac
  shift
done

if [ -z "${FM_HOME:-}" ] || [ ! -d "$FM_HOME/state" ] || [ ! -d "$FM_HOME/data" ]; then
  echo "host-audit: refused: FM_HOME must name a home with state/ and data/" >&2
  exit 1
fi
FM_HOME=$(cd "$FM_HOME" && pwd -P) || exit 1
export FM_HOME
MAIN_STATE=${FM_STATE_OVERRIDE:-$FM_HOME/state}
CONFIG=${FM_CONFIG_OVERRIDE:-$FM_HOME/config}/host-audit
DIR=${FM_HOST_AUDIT_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/firstmate/host-audit}
LEDGER_DIR=${FM_HOST_LEDGER_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/firstmate/host-ledger}
VOLUME=/System/Volumes/Data
[ -d "$VOLUME" ] || VOLUME=/
CORES=
MEMINFO=/proc/meminfo
if [ "${FM_TEST_SEAM:-}" = 1 ]; then
  VOLUME=${FM_HOST_AUDIT_VOLUME:-$VOLUME}
  CORES=${FM_HOST_AUDIT_CORES:-}
  MEMINFO=${FM_HOST_AUDIT_MEMINFO:-$MEMINFO}
fi

# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-classify-lib.sh
. "$SCRIPT_DIR/fm-classify-lib.sh"
# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-agent-process-lib.sh
. "$SCRIPT_DIR/fm-agent-process-lib.sh"
# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-secondmate-registry-lib.sh
. "$SCRIPT_DIR/fm-secondmate-registry-lib.sh"

# --- configuration -----------------------------------------------------------

disk_note_gib=100 disk_wake_gib=60 disk_page_gib=30
growth_window_secs=21600 growth_note_gib=10 growth_wake_gib=20 growth_page_full_hours=48
load_note=1.5 load_wake=3 load_page=6
swap_note_gib=8 memory_record_max_age_secs=1200
agent_ratio_wake=1.5 landed_unreleased_wake=10
claim_wake_hours=24 claim_page_hours=72
budget_secs=300 probe_secs=10 scan_load_per_core=6
worktree_roots=$HOME/orca/workspaces
INTEGER_KEYS=" growth_window_secs memory_record_max_age_secs landed_unreleased_wake claim_wake_hours claim_page_hours budget_secs probe_secs "
NUMBER_KEYS=" disk_note_gib disk_wake_gib disk_page_gib growth_note_gib growth_wake_gib growth_page_full_hours load_note load_wake load_page swap_note_gib agent_ratio_wake scan_load_per_core "

is_integer() { case "$1" in ''|*[!0-9]*) return 1 ;; esac; }
is_number() { case "$1" in ''|.*|*.|*.*.*|*[!0-9.]*) return 1 ;; esac; }

load_config() {
  local line key value
  [ -e "$CONFIG" ] || return 0
  if [ ! -r "$CONFIG" ]; then
    echo "host-audit: $CONFIG cannot be read; using defaults" >&2
    return 0
  fi
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in ''|'#'*) continue ;; *=*) ;; *) continue ;; esac
    key=${line%%=*}
    value=${line#*=}
    case "$key" in
      worktree_roots) worktree_roots=$value; continue ;;
      ''|*[!a-z_]*) echo "host-audit: unknown key ignored: $key" >&2; continue ;;
    esac
    case "$INTEGER_KEYS" in
      *" $key "*)
        is_integer "$value" || { echo "host-audit: $key needs a whole number; using the default" >&2; continue; }
        case "$key=$((10#$value))" in
          budget_secs=0|probe_secs=0|growth_window_secs=0)
            echo "host-audit: $key needs a number above zero; using the default" >&2
            continue
            ;;
        esac
        printf -v "$key" '%s' "$((10#$value))"
        continue
        ;;
    esac
    case "$NUMBER_KEYS" in
      *" $key "*)
        is_number "$value" || { echo "host-audit: $key needs a number; using the default" >&2; continue; }
        printf -v "$key" '%s' "$value"
        ;;
      *) echo "host-audit: unknown key ignored: $key" >&2 ;;
    esac
  done < "$CONFIG"
}
load_config

# --- bounded probes ----------------------------------------------------------

START=$(date +%s)
HOST=$(uname -n 2>/dev/null) || HOST=unknown
HOST=${HOST%%.*}
[ -n "$HOST" ] || HOST=unknown

# A tenth of the budget, at most 30 s, is held back to write the result.
DEADLINE=$((START + budget_secs - (budget_secs / 10 < 30 ? budget_secs / 10 : 30)))

remaining() {
  local left=$((DEADLINE - $(date +%s)))
  [ "$left" -gt 0 ] || left=0
  printf '%s' "$left"
}

# probe_bound: print the bound for one probe, or fail when the budget is spent.
probe_bound() {
  local left
  left=$(remaining)
  [ "$left" -gt 0 ] || return 1
  [ "$probe_secs" -lt "$left" ] && left=$probe_secs
  printf '%s' "$left"
}

probe() {  # <command> [args...]
  local bound
  bound=$(probe_bound) || return 124
  fm_run_timed "$bound" "$@"
}

probe_fn() {  # <function> [args...]
  local bound
  bound=$(probe_bound) || return 124
  fm_run_timed_fn "$bound" "$@"
}

WORK=$(mktemp -d "${TMPDIR:-/tmp}/fm-host-audit.XXXXXX") || {
  echo "host-audit: cannot create a work directory" >&2
  exit 1
}
REPORT="$WORK/report"
DETAIL="$WORK/detail"
SKIPS="$WORK/skips"
: > "$REPORT"
: > "$DETAIL"
: > "$SKIPS"
HEARTBEAT_DUE=0
WORST=ok
UNKNOWNS=0
ALERTS=
PAGES=
LOCKED=0

heartbeat() {  # <result>
  local line tmp
  HEARTBEAT_DUE=0
  line="host-audit-heartbeat v1 start=$START end=$(date +%s) result=$1 worst=$WORST unknown=$UNKNOWNS host=$HOST"
  printf '%s\n' "$line" >> "$DIR/heartbeat.log" || return 1
  if [ "$(grep -c . "$DIR/heartbeat.log")" -gt 2000 ]; then
    tmp="$DIR/.heartbeat.$$"
    tail -n 2000 "$DIR/heartbeat.log" > "$tmp" && mv -f "$tmp" "$DIR/heartbeat.log"
  fi
  return 0
}

# shellcheck disable=SC2329 # Invoked by the EXIT trap.
finish() {
  [ "$HEARTBEAT_DUE" -eq 0 ] || heartbeat failed
  [ "$LOCKED" -eq 0 ] || fm_lock_release "$DIR/.lock"
  rm -rf "$WORK"
}
trap finish EXIT
trap 'exit 1' HUP INT TERM

if [ "$DRY_RUN" -eq 0 ]; then
  mkdir -p "$DIR" 2>/dev/null || { echo "host-audit: cannot create $DIR" >&2; exit 1; }
  if ! fm_lock_try_acquire "$DIR/.lock"; then
    echo "host-audit: refused: another audit is running" >&2
    exit 1
  fi
  LOCKED=1
  HEARTBEAT_DUE=1
fi

# --- helpers -----------------------------------------------------------------

above() { awk -v a="$1" -v b="$2" 'BEGIN { exit !(a + 0 > b + 0) }'; }
below() { awk -v a="$1" -v b="$2" 'BEGIN { exit !(a + 0 < b + 0) }'; }
gib() { awk -v k="$1" 'BEGIN { printf "%.1f", k / 1048576 }'; }
kib() { awk -v g="$1" 'BEGIN { printf "%.0f", g * 1048576 }'; }

STAT_FMT=bsd
stat -f %m / >/dev/null 2>&1 || STAT_FMT=gnu
mtime_epoch() {  # <path>
  local m=
  if [ "$STAT_FMT" = bsd ]; then
    m=$(stat -f %m "$1" 2>/dev/null)
  else
    m=$(stat -c %Y "$1" 2>/dev/null)
  fi
  is_integer "$m" || return 1
  printf '%s' "$m"
}

rank() {
  case "$1" in note) echo 1 ;; wake) echo 2 ;; page) echo 3 ;; *) echo 0 ;; esac
}

# settle <level> <incomplete 0|1>: an incomplete measure is never ok or note.
settle() {
  if [ "$2" -eq 1 ] && [ "$(rank "$1")" -lt 2 ]; then
    printf 'unknown'
  else
    printf '%s' "$1"
  fi
}

emit() {  # <measure> <level> <fields>
  printf 'measure=%s level=%s %s\n' "$1" "$2" "$3" >> "$REPORT"
  if [ "$2" = unknown ]; then
    UNKNOWNS=$((UNKNOWNS + 1))
    return 0
  fi
  [ "$(rank "$2")" -le "$(rank "$WORST")" ] || WORST=$2
  case "$2" in
    wake) ALERTS="$ALERTS $1=$2" ;;
    page) ALERTS="$ALERTS $1=$2"; PAGES="$PAGES $1" ;;
  esac
}

skip() { printf 'skipped: %s\n' "$1" >> "$SKIPS"; }

# Readings that must hold in two audits in a row. A record older than two
# intervals is not the previous audit.
PRIOR_LOAD=0
PRIOR_MEMORY=0
NOW_LOAD=0
NOW_MEMORY=0
read_prior() {
  local at load memory
  [ -r "$DIR/prior" ] || return 0
  read -r at load memory < "$DIR/prior" || return 0
  is_integer "$at" || return 0
  [ $((START - at)) -le 46800 ] || return 0
  [ "$load" = 1 ] && PRIOR_LOAD=1
  [ "$memory" = 1 ] && PRIOR_MEMORY=1
  return 0
}

# --- disk --------------------------------------------------------------------

LEDGER_FILES=()
for f in "$LEDGER_DIR"/ledger-*.tsv; do
  [ -f "$f" ] && LEDGER_FILES+=("$f")
done

measure_disk() {
  local free level=ok base lost lost_kib full_hours full_shown
  free=$(probe df -Pk "$VOLUME" 2>/dev/null | awk 'NR == 2 { print $4 }')
  if ! is_integer "$free"; then
    emit disk_free unknown "free_gib=unknown volume=$VOLUME"
    emit disk_growth unknown "lost_gib=unknown"
    return 0
  fi
  if below "$free" "$(kib "$disk_page_gib")"; then
    level=page
  elif below "$free" "$(kib "$disk_wake_gib")"; then
    level=wake
  elif below "$free" "$(kib "$disk_note_gib")"; then
    level=note
  fi
  emit disk_free "$level" "free_gib=$(gib "$free") volume=$VOLUME"

  base=
  if [ "${#LEDGER_FILES[@]}" -gt 0 ]; then
    base=$(awk -F '\t' -v at="$((START - growth_window_secs))" '
      $1 ~ /^[0-9]+$/ && $11 ~ /^[0-9]+$/ && $1 <= at && $1 >= at - 3600 && $1 > best { best = $1; v = $11 }
      END { if (v != "") print v }' "${LEDGER_FILES[@]}")
  fi
  if ! is_integer "$base"; then
    emit disk_growth unknown "lost_gib=unknown reason=no-ledger-row-at-window-start"
    return 0
  fi
  lost_kib=$((base - free))
  lost=$(gib "$lost_kib")
  level=ok
  full_hours=none
  full_shown=none
  if [ "$lost_kib" -gt 0 ]; then
    full_hours=$(awk -v f="$free" -v l="$lost_kib" -v w="$growth_window_secs" 'BEGIN { printf "%.6f", f / (l / (w / 3600)) }')
    full_shown=$(awk -v h="$full_hours" 'BEGIN { printf "%.1f", h }')
  fi
  if [ "$full_hours" != none ] && below "$full_hours" "$growth_page_full_hours"; then
    level=page
  elif above "$lost_kib" "$(kib "$growth_wake_gib")"; then
    level=wake
  elif above "$lost_kib" "$(kib "$growth_note_gib")"; then
    level=note
  fi
  emit disk_growth "$level" "lost_gib=$lost window_h=$((growth_window_secs / 3600)) full_in_h=$full_shown"
}

# --- load and memory ---------------------------------------------------------

LOAD_PER_CORE=unknown

two_decimals() { awk -v v="$1" 'BEGIN { printf "%.2f", v }'; }

measure_load() {
  local cores=$CORES avg='' level=ok
  [ -n "$cores" ] || cores=$(probe getconf _NPROCESSORS_ONLN 2>/dev/null)
  if [ "${#LEDGER_FILES[@]}" -gt 0 ]; then
    avg=$(awk -F '\t' -v from="$((START - 3600))" '
      $1 ~ /^[0-9]+$/ && $1 >= from && $2 ~ /^[0-9.]+$/ { s += $2; n++ }
      END { if (n) printf "%.4f", s / n }' "${LEDGER_FILES[@]}")
  fi
  if ! is_integer "$cores" || [ "$cores" -eq 0 ] || [ -z "$avg" ]; then
    emit load unknown "per_core=unknown reason=no-ledger-row-in-last-hour"
    return 0
  fi
  LOAD_PER_CORE=$(awk -v a="$avg" -v c="$cores" 'BEGIN { printf "%.6f", a / c }')
  if above "$LOAD_PER_CORE" "$load_page"; then
    NOW_LOAD=1
    level=wake
    [ "$PRIOR_LOAD" -eq 0 ] || level=page
  elif above "$LOAD_PER_CORE" "$load_wake"; then
    level=wake
  elif above "$LOAD_PER_CORE" "$load_note"; then
    level=note
  fi
  emit load "$level" "per_core=$(two_decimals "$LOAD_PER_CORE") cores=$cores"
}

measure_memory() {
  local swap guard=unknown at status level=ok incomplete=0 record="$MAIN_STATE/memory-guard.tsv"
  swap=$(probe sysctl -n vm.swapusage 2>/dev/null | sed -n 's/.*used = \([0-9]*\)[.0-9]*M.*/\1/p')
  if [ -z "$swap" ] && [ -r "$MEMINFO" ]; then
    swap=$(awk '/^SwapTotal:/ { t = $2 } /^SwapFree:/ { f = $2 } END { if (t != "" && f != "") printf "%d", (t - f) / 1024 }' "$MEMINFO")
  fi
  if [ -r "$record" ]; then
    read -r at status <<EOF
$(tail -n 1 "$record" | awk -F '\t' '{ print $1, $6 }')
EOF
    if is_integer "${at:-}" && [ $((START - at)) -le "$memory_record_max_age_secs" ]; then
      case "$status" in ok|watch|alarm) guard=$status ;; esac
    fi
  fi
  if ! is_integer "$swap"; then
    swap=unknown
    incomplete=1
  elif above "$swap" "$(awk -v g="$swap_note_gib" 'BEGIN { print g * 1024 }')"; then
    level=note
  fi
  [ "$guard" != unknown ] || incomplete=1
  if [ "$guard" = alarm ]; then
    NOW_MEMORY=1
    level=wake
    [ "$PRIOR_MEMORY" -eq 0 ] || level=page
  fi
  emit memory "$(settle "$level" "$incomplete")" "swap_used_mib=$swap guard=$guard"
}

# --- owners and sessions -----------------------------------------------------

phys() {  # <path> -> the physical path when it is a directory, else the path
  local r
  if [ -d "$1" ] && r=$(cd -P -- "$1" 2>/dev/null && pwd -P); then
    printf '%s' "$r"
  else
    printf '%s' "$1"
  fi
}

# absent <path>: 0 only when <path> provably does not exist, so a failed lookup
# is never read as a missing entry.
absent() {
  local p=$1 parent
  case "$p" in /*) ;; *) return 1 ;; esac
  while :; do
    parent=${p%/*}
    [ -n "$parent" ] || parent=/
    if [ -d "$parent" ]; then
      [ -x "$parent" ] && [ ! -e "$p" ] && [ ! -L "$p" ]
      return
    fi
    if [ -e "$parent" ] || [ -L "$parent" ]; then return 1; fi
    p=$parent
  done
}

searchable() { [ -d "$1" ] && [ -r "$1" ] && [ -x "$1" ]; }

OWNERS_OK=1
RECORDS="$WORK/records"   # home<TAB>id<TAB>meta
: > "$RECORDS"

collect_records() {
  local queue=("$FM_HOME") seen=$'\n' home meta id reg line sub
  while [ "${#queue[@]}" -gt 0 ]; do
    home=${queue[0]}
    queue=("${queue[@]:1}")
    case "$seen" in *$'\n'"$home"$'\n'*) continue ;; esac
    seen="$seen$home"$'\n'
    searchable "$home" || { OWNERS_OK=0; continue; }
    if ! absent "$home/state" && ! searchable "$home/state"; then OWNERS_OK=0; fi
    for meta in "$home"/state/*.meta; do
      [ -f "$meta" ] || continue
      [ -r "$meta" ] || { OWNERS_OK=0; continue; }
      id=${meta##*/}
      printf '%s\t%s\t%s\n' "$home" "${id%.meta}" "$meta" >> "$RECORDS"
    done
    reg="$home/data/secondmates.md"
    if absent "$home/data" || absent "$reg"; then continue; fi
    [ -f "$reg" ] && [ -r "$reg" ] || { OWNERS_OK=0; continue; }
    while IFS= read -r line || [ -n "$line" ]; do
      if ! secondmate_registry_parse_line "$line"; then
        case "$line" in '- '*) OWNERS_OK=0 ;; esac
        continue
      fi
      [ "$SECONDMATE_REGISTRY_REMOTE" -eq 0 ] || continue
      sub=$SECONDMATE_REGISTRY_HOME
      case "$sub" in \~/*) sub="$HOME/${sub#\~/}" ;; esac
      absent "$sub" && continue
      [ -d "$sub" ] || { OWNERS_OK=0; continue; }
      queue+=("$(phys "$sub")")
    done < "$reg"
  done
}

# session_state <meta>: alive, gone, or unknown.
# shellcheck disable=SC2329 # Invoked through probe_fn.
session_state() {
  local meta=$1 backend target state
  backend=$(fm_backend_of_meta "$meta")
  target=$(fm_backend_target_of_meta "$meta")
  if [ -z "$target" ]; then
    printf 'gone'
    return 0
  fi
  if [ "$backend" = tmux ]; then
    state=$(fm_meta_get "$meta" tmux_socket)
    if [ -n "$state" ]; then
      fm_backend_source tmux || { printf 'unknown'; return 0; }
      if [ "$(fm_backend_tmux_canonical_socket "$state")" != "$(fm_backend_tmux_addressed_socket)" ]; then
        printf 'unknown'
        return 0
      fi
    fi
  fi
  if [ "$backend" = orca ]; then
    fm_backend_source orca || { printf 'unknown'; return 0; }
    state=$(fm_backend_orca_agent_state "$target")
  else
    state=$(fm_backend_agent_state "$backend" "$target")
  fi
  case "$state" in
    alive) printf 'alive' ;;
    dead|missing) printf 'gone' ;;
    *) printf 'unknown' ;;
  esac
}

# OWNERS: worktree-path<TAB>session<TAB>merged(0|1)<TAB>secondmate(0|1)<TAB>
# local-only(0|1)<TAB>merged PR head (may be empty), one per recorded path.
OWNERS="$WORK/owners"
: > "$OWNERS"
LIVE_TASKS=0
SESSIONS_UNKNOWN=0
STALE_DEAD=0
STALE_UNKNOWN=0
STALE_WAKE=0
STALE_PAGE=0

# Session probes dominate the run on a busy host, so they run PROBE_JOBS at a
# time; record n's verdict lands in $WORK/session.<n>.
PROBE_JOBS=8

probe_sessions() {
  local home id meta n=0
  while IFS=$'\t' read -r home id meta <&3; do
    n=$((n + 1))
    ( probe_fn session_state "$meta" 2>/dev/null </dev/null > "$WORK/session.$n" ||
      printf 'unknown' > "$WORK/session.$n" ) 3<&- &
    [ $((n % PROBE_JOBS)) -ne 0 ] || wait
  done 3< "$RECORDS"
  wait
}

judge_records() {
  local home id meta state kind key path merged secondmate localonly head status newest at age_h n=0
  probe_sessions
  while IFS=$'\t' read -r home id meta <&3; do
    n=$((n + 1))
    state=$(cat "$WORK/session.$n" 2>/dev/null)
    case "$state" in alive|gone) ;; *) state=unknown ;; esac
    [ "$state" = gone ] || LIVE_TASKS=$((LIVE_TASKS + 1))
    [ "$state" != unknown ] || SESSIONS_UNKNOWN=$((SESSIONS_UNKNOWN + 1))
    merged=0 head=
    if fm_pr_url_parse "$(fm_meta_get "$meta" pr)" &&
      fm_pr_poll_merge_already_notified "$home/state" "$id" \
        "$FM_PR_PROVIDER" "$FM_PR_HOST" "$FM_PR_PATH" "$FM_PR_NUMBER"; then
      merged=1
      head=$(fm_meta_get "$meta" pr_head)
    fi
    kind=$(fm_meta_get "$meta" kind)
    secondmate=0
    [ "$kind" != secondmate ] || secondmate=1
    localonly=0
    [ "$(fm_meta_get "$meta" mode)" != local-only ] || localonly=1
    for key in worktree home; do
      path=$(fm_meta_get "$meta" "$key")
      [ -z "$path" ] ||
        printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$(phys "$path")" "$state" "$merged" "$secondmate" "$localonly" "$head" >> "$OWNERS"
    done
    [ "$secondmate" -eq 0 ] || continue
    [ "$state" != alive ] || continue
    status="$home/state/$id.status"
    if [ -e "$status" ] && [ ! -r "$status" ]; then
      STALE_UNKNOWN=$((STALE_UNKNOWN + 1))
      continue
    fi
    [ -z "$(status_declared_wait_line "$status" 2>/dev/null)" ] || continue
    if [ "$state" = unknown ]; then
      STALE_UNKNOWN=$((STALE_UNKNOWN + 1))
      continue
    fi
    newest=$(mtime_epoch "$meta") || newest=$START
    at=$(mtime_epoch "$status") || at=0
    [ "$at" -le "$newest" ] || newest=$at
    age_h=$(((START - newest) / 3600))
    STALE_DEAD=$((STALE_DEAD + 1))
    [ "$age_h" -lt "$claim_wake_hours" ] || STALE_WAKE=$((STALE_WAKE + 1))
    [ "$age_h" -lt "$claim_page_hours" ] || STALE_PAGE=$((STALE_PAGE + 1))
    printf 'claim id=%s age_h=%s home=%s worktree=%s\n' "$id" "$age_h" "$home" \
      "$(fm_meta_get "$meta" worktree)" >> "$DETAIL"
  done 3< "$RECORDS"
}

measure_claims() {
  local level=ok incomplete=0
  [ "$STALE_DEAD" -eq 0 ] || level=note
  [ "$STALE_WAKE" -eq 0 ] || level=wake
  [ "$STALE_PAGE" -eq 0 ] || level=page
  [ "$STALE_UNKNOWN" -eq 0 ] && [ "$OWNERS_OK" -eq 1 ] || incomplete=1
  emit stale_claims "$(settle "$level" "$incomplete")" \
    "dead=$STALE_DEAD unknown=$STALE_UNKNOWN over_${claim_wake_hours}h=$STALE_WAKE over_${claim_page_hours}h=$STALE_PAGE owners=$([ "$OWNERS_OK" -eq 1 ] && echo read || echo unreadable)"
}

# --- processes ---------------------------------------------------------------

# classify_argv0s <list> <slice>: print every PROBE_JOBS-th argv0 that names a
# verified harness.
# shellcheck disable=SC2329 # Invoked through agent_pids.
classify_argv0s() {
  local argv0 n=0
  while IFS= read -r argv0; do
    n=$((n + 1))
    [ $((n % PROBE_JOBS)) -eq "$2" ] || continue
    case "$(fm_agent_process_classify_name "$argv0" "$argv0")" in
      agent) printf '%s\n' "$argv0" ;;
    esac
  done < "$1"
}

# agent_pids <ps-table>: print the pid of every agent process. Each distinct
# argv0 is classified once, because a loaded host cannot afford one per process.
# shellcheck disable=SC2329 # Invoked through fm_run_timed_fn.
agent_pids() {
  local slice=0 names pid command
  awk '$1 ~ /^[0-9]+$/ && NF >= 4 { print $4 }' "$1" | LC_ALL=C sort -u > "$WORK/argv0"
  while [ "$slice" -lt "$PROBE_JOBS" ]; do
    classify_argv0s "$WORK/argv0" "$slice" > "$WORK/agent-names.$slice" &
    slice=$((slice + 1))
  done
  wait
  names=$'\n'$(cat "$WORK"/agent-names.*)$'\n'
  while read -r pid _ _ command; do
    [ -n "$command" ] || continue
    case "$names" in
      *$'\n'"${command%%[[:space:]]*}"$'\n'*) printf '%s\n' "$pid" ;;
      *)
        if fm_hermes_process_matches "$command" || fm_gemini_args_are_gemini "$command"; then
          printf '%s\n' "$pid"
        fi
        ;;
    esac
  done < "$1"
}

measure_processes() {
  local table="$WORK/ps" out="$WORK/ps.summary" scope=-axo total rss agents level=ok incomplete=0 live bound
  [ "$(uname -s 2>/dev/null)" = Darwin ] || scope=-eo
  if ! probe ps "$scope" pid=,rss=,etime=,command= > "$table" 2>/dev/null ||
    ! { bound=$(remaining) && [ "$bound" -gt 0 ]; } ||
    ! fm_run_timed_fn "$bound" agent_pids "$table" > "$WORK/agent-pids" 2>/dev/null; then
    emit processes unknown "total=unknown"
    return 0
  fi
  awk '
    function age(e,   d, n, p, s) {
      d = 0
      if (split(e, p, "-") == 2) { d = p[1]; e = p[2] }
      n = split(e, p, ":")
      s = n == 3 ? p[1] * 3600 + p[2] * 60 + p[3] : p[1] * 60 + p[2]
      return d * 86400 + s
    }
    FILENAME == ARGV[1] { agent[$1] = 1; next }
    $1 ~ /^[0-9]+$/ && NF >= 4 {
      line = tolower($0)
      if ($1 in agent) k = "agent"
      else if (line ~ /mcp/) k = "mcp"
      else if (line ~ /fm-test-run|\.test\.sh|vitest|jest|pytest/) k = "test"
      else k = "other"
      s = age($3)
      count[k]++; mem[k] += $2
      bucket[k, (s < 3600 ? 1 : (s < 86400 ? 2 : 3))]++
      total++; rss += $2
    }
    END {
      printf "total %d %d %d\n", total, rss / 1024, count["agent"]
      n = split("agent mcp test other", kinds, " ")
      for (i = 1; i <= n; i++) {
        k = kinds[i]
        printf "processes kind=%s count=%d rss_mib=%d under_1h=%d under_24h=%d over_24h=%d\n", \
          k, count[k], mem[k] / 1024, bucket[k, 1], bucket[k, 2], bucket[k, 3]
      }
    }' "$WORK/agent-pids" "$table" > "$out"
  read -r _ total rss agents < "$out"
  sed -n '2,$p' "$out" >> "$DETAIL"
  if [ "$OWNERS_OK" -eq 1 ]; then
    live=$LIVE_TASKS
    if above "$agents" "$(awk -v r="$agent_ratio_wake" -v t="$live" 'BEGIN { print r * (t > 0 ? t : 1) }')"; then
      level=wake
    fi
    [ "$SESSIONS_UNKNOWN" -eq 0 ] || incomplete=1
  else
    live=unknown
    incomplete=1
  fi
  emit processes "$(settle "$level" "$incomplete")" "total=$total rss_mib=$rss agents=$agents live_tasks=$live"
}

# --- working copies ----------------------------------------------------------

COPIES="$WORK/copies"
COPIES_INCOMPLETE=0

unread_copies() {  # <what>
  COPIES_INCOMPLETE=1
  skip "$1"
}

collect_copies() {
  local roots root entry sub path
  : > "$COPIES.raw"
  IFS=: read -r -a roots <<< "$worktree_roots"
  for root in ${roots[@]+"${roots[@]}"}; do
    [ -n "$root" ] || continue
    absent "$root" && continue
    if ! searchable "$root"; then
      unread_copies "working-copy root cannot be read: $root"
      continue
    fi
    for entry in "$root"/*/; do
      entry=${entry%/}
      [ -d "$entry" ] || continue
      if [ -e "$entry/.git" ]; then
        printf '%s\n' "$(phys "$entry")" >> "$COPIES.raw"
        continue
      fi
      searchable "$entry" || { unread_copies "working-copy directory cannot be read: $entry"; continue; }
      for sub in "$entry"/*/; do
        sub=${sub%/}
        if [ -e "$sub/.git" ]; then
          printf '%s\n' "$(phys "$sub")" >> "$COPIES.raw"
        elif [ -d "$sub" ] && [ ! -x "$sub" ]; then
          unread_copies "working-copy directory cannot be read: $sub"
        fi
      done
    done
  done
  while IFS=$'\t' read -r path _; do
    if [ -e "$path/.git" ]; then
      printf '%s\n' "$path" >> "$COPIES.raw"
    elif ! absent "$path/.git"; then
      unread_copies "recorded working copy cannot be read: $path"
    fi
  done < "$OWNERS"
  LC_ALL=C sort -u "$COPIES.raw" > "$COPIES"
}

audit_git() {  # <copy> <git args...>
  local copy=$1
  shift
  probe git -C "$copy" --no-optional-locks -c core.fsmonitor=false "$@"
}

# copy_state <copy> <merged 0|1> <local-only 0|1> <merged-pr-head>: landed,
# dirty, local_only, pushed, unknown.
copy_state() {
  local copy=$1 merged=$2 localonly=$3 head=$4 status ref refs local_ref='' target rc
  status=$(audit_git "$copy" status --porcelain 2>/dev/null) || { echo unknown; return; }
  [ -z "$status" ] || { echo dirty; return; }
  ref=$(audit_git "$copy" symbolic-ref -q refs/remotes/origin/HEAD 2>/dev/null) || ref=
  if [ "$localonly" -eq 1 ]; then
    for refs in ${ref:+"refs/heads/${ref#refs/remotes/origin/}"} refs/heads/main refs/heads/master; do
      if audit_git "$copy" rev-parse --verify -q "$refs" >/dev/null 2>&1; then
        local_ref=$refs
        break
      fi
      [ -z "$ref" ] || break
    done
  fi
  if [ -z "$ref" ]; then
    for refs in refs/remotes/origin/main refs/remotes/origin/master; do
      if audit_git "$copy" rev-parse --verify -q "$refs" >/dev/null 2>&1; then
        ref=$refs
        break
      fi
    done
  fi
  set --
  [ -z "$local_ref" ] || set -- "$local_ref"
  [ -z "$ref" ] || set -- "$@" "$ref"
  [ "$merged" -eq 0 ] || set -- "$@" "$head"
  for target in "$@"; do
    rc=0
    audit_git "$copy" merge-base --is-ancestor HEAD "$target" >/dev/null 2>&1 || rc=$?
    case "$rc" in
      0) echo landed; return ;;
      1) ;;
      *) echo unknown; return ;;
    esac
  done
  refs=$(audit_git "$copy" for-each-ref --count=1 --contains HEAD --format='%(refname)' refs/remotes 2>/dev/null) ||
    { echo unknown; return; }
  [ -n "$refs" ] && echo pushed || echo local_only
}

measure_copies() {
  local path state owned session merged secondmate localonly head size total=0 owned_n=0 unowned=0 landed=0 dirty=0 local_only=0
  local pushed=0 unknown=0 unreleased=0 unreleased_unknown=0 size_kib=0 sized=yes level=ok incomplete=0
  local unscanned=0 unsized=0 owner_fields release
  collect_copies
  if [ "$LOAD_PER_CORE" != unknown ] && above "$LOAD_PER_CORE" "$scan_load_per_core"; then
    sized=skipped
    skip "working-copy sizes (load per core $(two_decimals "$LOAD_PER_CORE") is over $scan_load_per_core)"
  fi
  : > "$WORK/scanned"
  while IFS= read -r path <&3; do
    total=$((total + 1))
    owned=no session=none merged=0 secondmate=0 localonly=0 head=
    owner_fields=$(FM_AUDIT_PATH=$path awk -F '\t' '
      $1 == ENVIRON["FM_AUDIT_PATH"] {
        found = 1
        if ($2 == "alive" || s == "") s = $2
        else if ($2 == "unknown" && s == "gone") s = $2
        if ($3 == 1) m = 1
        if ($4 == 1) k = 1
        if ($5 == 1) o = 1
        if ($6 != "") h = $6
      }
      END { if (found) print s, m + 0, k + 0, o + 0, h }' "$OWNERS")
    if [ -n "$owner_fields" ]; then
      owned=yes
      read -r session merged secondmate localonly head <<< "$owner_fields"
      owned_n=$((owned_n + 1))
    else
      unowned=$((unowned + 1))
    fi
    if [ "$(remaining)" -gt 0 ]; then
      state=$(copy_state "$path" "$merged" "$localonly" "$head")
    else
      state=unknown
      unscanned=$((unscanned + 1))
    fi
    case "$state" in
      landed) landed=$((landed + 1)) ;;
      dirty) dirty=$((dirty + 1)) ;;
      local_only) local_only=$((local_only + 1)) ;;
      pushed) pushed=$((pushed + 1)) ;;
      *) unknown=$((unknown + 1)) ;;
    esac
    release=no
    if [ "$owned" = yes ] && [ "$secondmate" -eq 0 ] && [ "$state" = landed ]; then
      if [ "$merged" -eq 1 ] || [ "$session" = gone ]; then
        release=yes
        unreleased=$((unreleased + 1))
      elif [ "$session" = unknown ]; then
        release=unknown
        unreleased_unknown=$((unreleased_unknown + 1))
      fi
    fi
    [ "$OWNERS_OK" -eq 1 ] || owned=unknown
    printf '%s\t%s\t%s\t%s\n' "$state" "$owned" "$release" "$path" >> "$WORK/scanned"
  done 3< "$COPIES"
  [ "$unscanned" -eq 0 ] || skip "$unscanned working copies not classified (time budget spent)"
  # Sizes come after every classification, so a spent budget costs sizes first.
  while IFS=$'\t' read -r state owned release path <&3; do
    size=unmeasured
    if [ "$sized" != skipped ]; then
      if size=$(probe du -sk "$path" 2>/dev/null) && size=${size%%[!0-9]*} && is_integer "$size"; then
        size_kib=$((size_kib + size))
      else
        size=unmeasured
        unsized=$((unsized + 1))
      fi
    fi
    printf 'copy state=%s owned=%s release_due=%s size_kib=%s path=%s\n' \
      "$state" "$owned" "$release" "$size" "$path" >> "$DETAIL"
  done 3< "$WORK/scanned"
  if [ "$sized" = skipped ]; then
    size_kib=skipped
  elif [ "$unsized" -gt 0 ]; then
    unread_copies "$unsized working-copy sizes (unreadable or out of time)"
    size_kib="partial:$size_kib"
  fi
  [ "$unreleased" -le "$landed_unreleased_wake" ] || level=wake
  [ "$unknown" -eq 0 ] && [ "$unreleased_unknown" -eq 0 ] && [ "$OWNERS_OK" -eq 1 ] &&
    [ "$COPIES_INCOMPLETE" -eq 0 ] || incomplete=1
  if [ "$OWNERS_OK" -eq 0 ]; then
    owned_n=unknown
    unowned=unknown
    unreleased=unknown
    level=ok
  fi
  emit working_copies "$(settle "$level" "$incomplete")" \
    "total=$total owned=$owned_n unowned=$unowned landed=$landed dirty=$dirty local_only=$local_only pushed=$pushed unknown=$unknown landed_unreleased=$unreleased size_kib=$size_kib"
}

# --- run ---------------------------------------------------------------------

read_prior
measure_disk
measure_load
measure_memory
collect_records
judge_records
measure_processes
measure_claims
measure_copies

{
  printf 'host-audit report v1 start=%s host=%s home=%s\n' "$START" "$HOST" "$FM_HOME"
  cat "$REPORT" "$SKIPS" "$DETAIL"
} > "$WORK/full"
cat "$WORK/full"

FAILED=0
publish() {
  local tmp="$DIR/.report.$$"
  [ ! -d "$DIR/report-latest.txt" ] || return 1
  cp "$WORK/full" "$tmp" && mv -f "$tmp" "$DIR/report-latest.txt"
}

order_text() {  # <measure>: fixed text, so an open order is not repeated
  case "$1" in
    stale_claims)
      printf 'Host audit: owner records older than %s hours have a dead session and no declared wait. The combined list is in %s.' \
        "$claim_page_hours" "$DIR/report-latest.txt" ;;
    *)
      printf 'Host audit: %s is at the page level on this host. Read %s.' "$1" "$DIR/report-latest.txt" ;;
  esac
}

ORDERS_DUE=
[ ! -r "$DIR/unsent-orders" ] || read -r ORDERS_DUE < "$DIR/unsent-orders" || true
for name in $PAGES; do
  case " $ORDERS_DUE " in
    *" $name "*) ;;
    *) ORDERS_DUE="${ORDERS_DUE:+$ORDERS_DUE }$name" ;;
  esac
done

if [ "$DRY_RUN" -eq 1 ]; then
  [ -z "$ALERTS" ] || printf 'host-audit: would wake:%s\n' "$ALERTS"
  for name in $ORDERS_DUE; do
    printf 'host-audit: would order: %s\n' "$(order_text "$name")"
  done
  exit 0
fi

# delivery_left: seconds of the whole budget left for one delivery, keeping one
# for the heartbeat.
delivery_left() {
  local left=$((START + budget_secs - 1 - $(date +%s)))
  [ "$left" -gt 0 ] || left=0
  printf '%s' "$left"
}

record_unsent() {  # <measures>
  local tmp="$DIR/.unsent.$$"
  printf '%s\n' "$1" > "$tmp" && mv -f "$tmp" "$DIR/unsent-orders"
}

publish || { echo "host-audit: cannot write $DIR/report-latest.txt" >&2; FAILED=1; }
printf '%s %s %s\n' "$START" "$NOW_LOAD" "$NOW_MEMORY" > "$DIR/prior" || FAILED=1
record_unsent "$ORDERS_DUE" || { echo "host-audit: cannot record the orders due" >&2; FAILED=1; }
if [ -n "$ALERTS" ]; then
  STATE=$MAIN_STATE
  left=$(delivery_left)
  [ "$left" -gt 0 ] || left=1
  fm_run_timed_fn "$left" fm_wake_append check host-audit "check: host-audit:$ALERTS report=$DIR/report-latest.txt" ||
    { echo "host-audit: wake not queued" >&2; FAILED=1; }
fi
UNSENT=" $ORDERS_DUE "
for name in $ORDERS_DUE; do
  left=$(delivery_left)
  if [ "$left" -gt 0 ] &&
    fm_run_timed "$left" "$SCRIPT_DIR/fm-order.sh" send --from host-audit -- "$(order_text "$name")" >/dev/null; then
    UNSENT=${UNSENT/ $name / }
    record_unsent "$UNSENT" || FAILED=1
  else
    echo "host-audit: order not sent for $name; recorded for the next run" >&2
    FAILED=1
  fi
done

RESULT=ok
if [ "$UNKNOWNS" -gt 0 ] || [ -s "$SKIPS" ]; then RESULT=partial; fi
[ "$FAILED" -eq 0 ] || RESULT=failed
heartbeat "$RESULT" || { echo "host-audit: cannot write the heartbeat" >&2; exit 1; }
[ "$FAILED" -eq 0 ] || exit 1
exit 0
