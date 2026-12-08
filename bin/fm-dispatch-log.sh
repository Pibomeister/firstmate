#!/usr/bin/env bash
# fm-dispatch-log.sh - timestamped captain-goal intake ledger with a dispatch SLA.
#
# Usage:
#   fm-dispatch-log.sh received   <goal-id> --summary <text> [--project <name>]
#   fm-dispatch-log.sh dispatched <goal-id> --task <task-id> [--note <text>]
#   fm-dispatch-log.sh queued     <goal-id> --reason <text>
#   fm-dispatch-log.sh blocked    <goal-id> --reason <text>
#   fm-dispatch-log.sh failover   --task <task-id|captain> --from <runtime> --to <runtime> --reason <token>
#   fm-dispatch-log.sh failover-skip --task <task-id|captain> --from <runtime> --to <runtime> --reason <text>
#   fm-dispatch-log.sh overdue
#   fm-dispatch-log.sh open
#   fm-dispatch-log.sh show       [<goal-id>]
#
# A goal is one new captain ask for work: a chat request, an inbox note, or an
# away-mode ask. A follow-up that only amends a goal already in the ledger is
# not a new goal. Its id is `<project-or-topic>-<yyyymmddHHMM>` from the moment
# it was read (add `-2`, `-3` for more goals in the same minute) and must match
# [A-Za-z0-9._-]+.
#
# Every new goal gets one `received` line the moment it is read, and then,
# within the dispatch SLA (default 15 minutes), a `dispatched` line naming the
# spawned task or a `blocked` line naming the concrete reason nothing can start.
# Routing a goal to a secondmate is `dispatched --task secondmate:<id>`; the
# secondmate logs the goal again in its own home's ledger.
# `queued` records work waiting behind other work: it is not final, and the
# goal still goes overdue until it is dispatched or blocked.
# The ledger is append-only TSV:
#   <utc-iso>\t<epoch>\t<event>\t<goal-id>\t<detail>
# A goal's current state is its newest line. `dispatched` and `blocked` are
# final; a later `dispatched` supersedes a `blocked`.
# The SLA is judged once, at the goal's first final line anywhere in its history:
# if that line is past the SLA, its detail ends with ` late=<m>m` (minutes since
# `received`) and it also prints `LATE <goal-id> late=<m>m`, so a late dispatch
# stays on record for `show`. `queued` lines and lines after the first final line
# never add a late mark. A trailing ` late=<m>m` in the free text of a
# `dispatched`, `queued`, or `blocked` line is dropped, so only the script can
# write the mark.
#
# `failover` records one provider switch of a running task, or of the captain
# session (`--task captain`), as written by bin/fm-failover.sh: its goal-id
# column is the goal whose `dispatched` line names that task (the newest one),
# else the task id itself, and its detail is
# `task=<task-id> from=<runtime> to=<runtime> reason=<token>`. It needs no
# `received` line, never changes a goal's state, SLA, or late mark, and is
# skipped by `overdue`, `open`, and the `show` state line; `show` still
# lists it among the goal's lines. --from, --to, and --reason are single tokens
# of letters, digits, and _ . : / @ -.
# `failover-skip` uses the same attribution and does not change goal state.
#
# A goal is overdue when its newest line is `received` or `queued` and the SLA
# has passed since its clock start: `received` if it has never had a final line
# (`queued` does not reset it), else its newest `queued` line. A re-queued goal
# that goes overdue and is later dispatched gets no second late mark.
#
# `overdue` prints every overdue goal, with age counted from its clock start, as
# `OVERDUE <goal-id> age=<m>m received=<iso>
# [project=<name> ]summary=<text>`, then every goal whose late final line was
# written in the last 24 hours, as `LATE <goal-id> late=<m>m event=<event>`; older
# late marks stay in `show`. It exits 3 when any OVERDUE line exists and 0 otherwise;
# exit 3 is a result to act on, not an error.
#
# `open` prints every goal not yet dispatched or blocked, oldest first, whatever
# its age, as `OPEN <goal-id> event=<received|queued> at=<iso> <received detail>`,
# followed by ` <reason>` for a queued goal; a handoff lists these so a successor
# session sees every captain goal still waiting. It always exits 0 and prints
# nothing when no goal is open.
#
# Refuses, and writes nothing, when: the goal id is not [A-Za-z0-9._-]+; a
# required flag is missing, empty, or only space after tab and newline folding;
# an optional flag (`--project`, `--note`) is passed blank; a flag does not
# belong to the subcommand; `--task` or `--reason` is only a late mark, which
# that event would drop; a flag value starts with `-`; an argument is unknown;
# FM_DISPATCH_NOW is not a whole number;
# FM_DISPATCH_SLA_MINUTES is not a whole number and the subcommand reads the SLA
# (`dispatched`, `queued`, `blocked`, `overdue`; `received`, `open`, and `show` do not); or
# `dispatched`/`queued`/`blocked` names a goal with no `received` line (all exit 1).
# Mutating subcommands serialize ledger reads and appends under
# <state>/.dispatch-log.lock so concurrent `received` or first-final writes
# cannot duplicate intake or double-judge lateness.
# An unknown subcommand prints this usage and exits 2. `received` for an id
# already in the ledger exits 4, so a retry can tell "already logged" from a
# mistake.
# Tabs and newlines in free text are folded to spaces.
# `show` with no id prints the ledger, and an empty ledger exits 0 with no output.
# `show <goal-id>` prints one state line,
# `STATE <goal-id> event=<event> at=<iso> <detail>`, then that goal's ledger
# lines. An id with no ledger line exits 1, even when the ledger is empty.
#
# Environment: FM_HOME selects the home; FM_STATE_OVERRIDE overrides its state
# directory (the ledger is <state>/dispatch-log.tsv); FM_DISPATCH_SLA_MINUTES
# overrides the default SLA as a decimal whole number (a leading zero does not
# make it octal); FM_DISPATCH_NOW overrides the current epoch (tests only).
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
LOG="$STATE/dispatch-log.tsv"
LOCK="$STATE/.dispatch-log.lock"
SLA_MIN="${FM_DISPATCH_SLA_MINUTES:-15}"

usage() {
  awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "$0"
}

fail() {
  printf 'fm-dispatch-log: %s\n' "$*" >&2
  exit 1
}

LOCK_HELD=0
STEAL_HELD=0

release_lock() {
  if [ "$STEAL_HELD" -eq 1 ]; then
    rm -f "$LOCK.steal/pid" 2>/dev/null || true
    rmdir "$LOCK.steal" 2>/dev/null || true
    STEAL_HELD=0
  fi
  if [ "$LOCK_HELD" -eq 1 ]; then
    rm -f "$LOCK/pid" 2>/dev/null || true
    rmdir "$LOCK" 2>/dev/null || true
    LOCK_HELD=0
  fi
}

pid_dead() {  # <pid> -> 0 when numeric and not alive
  case "$1" in ''|0*|*[!0-9]*) return 1 ;; esac
  ! kill -0 "$1" 2>/dev/null
}

acquire_lock() {
  local holder='' empty_waits=0 steal_waits=0
  mkdir -p "$STATE"
  trap 'release_lock' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  while ! mkdir "$LOCK" 2>/dev/null; do
    [ -d "$STATE" ] || fail "state directory vanished while waiting for lock"
    holder=$(cat "$LOCK/pid" 2>/dev/null || true)
    if pid_dead "$holder"; then
      if mkdir "$LOCK.steal" 2>/dev/null; then
        STEAL_HELD=1
        printf '%s\n' "$$" >"$LOCK.steal/pid"
        holder=$(cat "$LOCK/pid" 2>/dev/null || true)
        if [ -d "$LOCK" ] && pid_dead "$holder"; then
          rm -f "$LOCK/pid" 2>/dev/null || true
          rmdir "$LOCK" 2>/dev/null || true
        fi
        rm -f "$LOCK.steal/pid" 2>/dev/null || true
        rmdir "$LOCK.steal" 2>/dev/null || true
        STEAL_HELD=0
        empty_waits=0
        continue
      fi
    elif [ -z "$holder" ] && [ -d "$LOCK" ]; then
      empty_waits=$((empty_waits + 1))
      if [ "$empty_waits" -ge 40 ] && mkdir "$LOCK.steal" 2>/dev/null; then
        STEAL_HELD=1
        printf '%s\n' "$$" >"$LOCK.steal/pid"
        holder=$(cat "$LOCK/pid" 2>/dev/null || true)
        if [ -d "$LOCK" ] && [ -z "$holder" ]; then
          rm -f "$LOCK/pid" 2>/dev/null || true
          rmdir "$LOCK" 2>/dev/null || true
        fi
        rm -f "$LOCK.steal/pid" 2>/dev/null || true
        rmdir "$LOCK.steal" 2>/dev/null || true
        STEAL_HELD=0
        empty_waits=0
        continue
      fi
    else
      empty_waits=0
    fi
    if [ -d "$LOCK.steal" ]; then
      holder=$(cat "$LOCK.steal/pid" 2>/dev/null || true)
      if pid_dead "$holder"; then
        rm -f "$LOCK.steal/pid" 2>/dev/null || true
        rmdir "$LOCK.steal" 2>/dev/null || true
        steal_waits=0
        continue
      elif [ -z "$holder" ]; then
        steal_waits=$((steal_waits + 1))
        if [ "$steal_waits" -ge 40 ]; then
          rm -f "$LOCK.steal/pid" 2>/dev/null || true
          rmdir "$LOCK.steal" 2>/dev/null || true
          steal_waits=0
          continue
        fi
      fi
    else
      steal_waits=0
    fi
    sleep 0.05
  done
  LOCK_HELD=1
  printf '%s\n' "$$" >"$LOCK/pid"
}

now_epoch() {
  local epoch=${FM_DISPATCH_NOW:-$(date +%s)}
  case "$epoch" in
    ''|*[!0-9]*) fail "FM_DISPATCH_NOW must be a whole number" ;;
  esac
  printf '%s\n' "$((10#$epoch))"
}

iso_of() {
  date -u -r "$1" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || date -u -d "@$1" '+%Y-%m-%dT%H:%M:%SZ'
}

clean() { printf '%s' "$1" | tr '\t\r\n' '   '; }

strip_late() { clean "$1" | sed -E 's/( late=[0-9]+m)+$//'; }

has_text() {
  case "$1" in *[![:space:]]*) return 0 ;; esac
  return 1
}

valid_id() {
  case "$1" in ''|*[!A-Za-z0-9._-]*) return 1 ;; esac
  return 0
}

sla_seconds() {
  local minutes=$SLA_MIN
  case "$minutes" in ''|*[!0-9]*) fail "FM_DISPATCH_SLA_MINUTES must be a whole number" ;; esac
  minutes=$((10#$minutes))
  printf '%s\n' "$((minutes * 60))"
}

latest_event() {  # <goal-id> -> newest event name, empty when absent
  [ -f "$LOG" ] || return 0
  awk -F '\t' -v g="$1" '$4 == g && $3 != "failover" && $3 != "failover-skip" { e = $3 } END { if (e != "") print e }' "$LOG"
}

append() {  # <epoch> <event> <goal-id> <detail>
  mkdir -p "$STATE"
  printf '%s\t%s\t%s\t%s\t%s\n' "$(iso_of "$1")" "$1" "$2" "$3" "$(clean "$4")" >> "$LOG"
  printf '%s %s %s: %s\n' "$(iso_of "$1")" "$2" "$3" "$(clean "$4")"
}

resolve() {  # <event> <goal-id> <detail>: append a resolution, marking lateness
  local sla epoch received judged age late='' detail
  sla=$(sla_seconds)
  epoch=$(now_epoch)
  detail=$(strip_late "$3")
  acquire_lock
  received=$(awk -F '\t' -v g="$2" '$4 == g && $3 == "received" { print $2; exit }' "$LOG" 2>/dev/null || true)
  case "$received" in
    ''|*[!0-9]*) fail "goal $2 has no received line" ;;
  esac
  received=$((10#$received))
  judged=$(awk -F '\t' -v g="$2" '$4 == g && ($3 == "dispatched" || $3 == "blocked") { print "yes"; exit }' "$LOG")
  if [ "$1" != queued ] && [ -z "$judged" ]; then
    age=$((epoch - received))
    [ "$age" -le "$sla" ] || late=" late=$((age / 60))m"
  fi
  append "$epoch" "$1" "$2" "$detail$late"
  [ -z "$late" ] || printf 'LATE %s%s\n' "$2" "$late"
}

case "${1:-}" in
  -h|--help) usage; exit 0 ;;
  received|dispatched|queued|blocked|failover|failover-skip|overdue|open|show) cmd=$1; shift ;;
  *) usage >&2; exit 2 ;;
esac

goal=''
case "$cmd" in
  received|dispatched|queued|blocked)
    goal="${1:-}"
    valid_id "$goal" || fail "goal id must match [A-Za-z0-9._-]+: '${goal}'"
    shift
    ;;
  show)
    if [ "$#" -gt 0 ]; then goal=$1; shift; fi
    ;;
esac

summary='' project='' task='' note='' reason='' from='' to=''
seen_summary=0 seen_project=0 seen_task=0 seen_note=0 seen_reason=0 seen_from=0 seen_to=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --summary)
      [ $# -ge 2 ] || fail "--summary needs a value"
      case "$2" in -*) fail "--summary value looks like a flag: $2" ;; esac
      summary=$2
      seen_summary=1
      shift 2
      ;;
    --project)
      [ $# -ge 2 ] || fail "--project needs a value"
      case "$2" in -*) fail "--project value looks like a flag: $2" ;; esac
      project=$2
      seen_project=1
      shift 2
      ;;
    --task)
      [ $# -ge 2 ] || fail "--task needs a value"
      case "$2" in -*) fail "--task value looks like a flag: $2" ;; esac
      task=$2
      seen_task=1
      shift 2
      ;;
    --note)
      [ $# -ge 2 ] || fail "--note needs a value"
      case "$2" in -*) fail "--note value looks like a flag: $2" ;; esac
      note=$2
      seen_note=1
      shift 2
      ;;
    --from|--to)
      [ $# -ge 2 ] || fail "$1 needs a value"
      case "$2" in -*) fail "$1 value looks like a flag: $2" ;; esac
      if [ "$1" = --from ]; then from=$2; seen_from=1; else to=$2; seen_to=1; fi
      shift 2
      ;;
    --reason)
      [ $# -ge 2 ] || fail "--reason needs a value"
      case "$2" in -*) fail "--reason value looks like a flag: $2" ;; esac
      reason=$2
      seen_reason=1
      shift 2
      ;;
    *) fail "unknown argument: $1" ;;
  esac
done

case "$cmd" in
  received)
    [ "$seen_task" -eq 0 ] && [ "$seen_note" -eq 0 ] && [ "$seen_reason" -eq 0 ] && [ "$seen_from" -eq 0 ] && [ "$seen_to" -eq 0 ] \
      || fail "received only accepts --summary and --project"
    [ "$seen_project" -eq 0 ] || has_text "$project" || fail "--project must not be blank"
    ;;
  dispatched)
    [ "$seen_summary" -eq 0 ] && [ "$seen_project" -eq 0 ] && [ "$seen_reason" -eq 0 ] && [ "$seen_from" -eq 0 ] && [ "$seen_to" -eq 0 ] \
      || fail "dispatched only accepts --task and --note"
    [ "$seen_note" -eq 0 ] || has_text "$note" || fail "--note must not be blank"
    ;;
  queued|blocked)
    [ "$seen_summary" -eq 0 ] && [ "$seen_project" -eq 0 ] && [ "$seen_task" -eq 0 ] && [ "$seen_note" -eq 0 ] && [ "$seen_from" -eq 0 ] && [ "$seen_to" -eq 0 ] \
      || fail "$cmd only accepts --reason"
    ;;
  failover|failover-skip)
    [ "$seen_summary" -eq 0 ] && [ "$seen_project" -eq 0 ] && [ "$seen_note" -eq 0 ] \
      || fail "$cmd only accepts --task, --from, --to, and --reason"
    ;;
  overdue|open|show)
    [ "$seen_summary" -eq 0 ] && [ "$seen_project" -eq 0 ] && [ "$seen_task" -eq 0 ] && [ "$seen_note" -eq 0 ] && [ "$seen_reason" -eq 0 ] && [ "$seen_from" -eq 0 ] && [ "$seen_to" -eq 0 ] \
      || fail "$cmd accepts no flags"
    ;;
esac

case "$cmd" in
  received)
    has_text "$summary" || fail "received needs --summary"
    epoch=$(now_epoch)
    acquire_lock
    if [ -n "$(latest_event "$goal")" ]; then
      printf 'fm-dispatch-log: goal %s is already in the ledger\n' "$goal" >&2
      exit 4
    fi
    detail="summary=$summary"
    [ -z "$project" ] || detail="project=$project $detail"
    append "$epoch" received "$goal" "$detail"
    ;;
  dispatched)
    has_text "$(strip_late "$task")" || fail "dispatched needs --task"
    detail="task=$task"
    [ -z "$note" ] || detail="$detail note=$note"
    resolve dispatched "$goal" "$detail"
    ;;
  failover|failover-skip)
    valid_id "$task" || fail "failover needs --task <task-id|captain> matching [A-Za-z0-9._-]+"
    for v in "$from" "$to"; do
      case "$v" in ''|*[!A-Za-z0-9._:/@-]*) fail "failover needs --from, --to, and --reason, each one token of letters, digits, and _ . : / @ -" ;; esac
    done
    has_text "$reason" || fail 'failover needs --reason'
    [ "$cmd" != failover ] || case "$reason" in *[!A-Za-z0-9._:/@-]*) fail 'failover reason must be one token' ;; esac
    epoch=$(now_epoch)
    acquire_lock
    goal=''
    if [ -f "$LOG" ]; then
      goal=$(awk -F '\t' -v t="$task" '$3 == "dispatched" { split($5, w, " "); if (w[1] == "task=" t) g = $4 } END { print g }' "$LOG")
    fi
    [ -n "$goal" ] || goal=$task
    append "$epoch" "$cmd" "$goal" "task=$task from=$from to=$to reason=$reason"
    ;;
  queued|blocked)
    has_text "$(strip_late "$reason")" || fail "$cmd needs --reason"
    resolve "$cmd" "$goal" "reason=$reason"
    ;;
  overdue)
    sla=$(sla_seconds)
    [ -f "$LOG" ] || exit 0
    now=$(now_epoch)
    rc=0
    out=$(awk -F '\t' -v now="$now" -v sla="$sla" '
      $3 == "failover" || $3 == "failover-skip" { next }
      ($3 == "dispatched" || $3 == "blocked") && !($4 in final) {
        final[$4] = $2
        if (match($5, / late=[0-9]+m$/)) { late[$4] = substr($5, RSTART + 6, RLENGTH - 6); lev[$4] = $3 }
      }
      $3 == "queued" && ($4 in final) { start[$4] = $2 }
      $3 == "received" { if (!($4 in seen)) { seen[$4] = 1; order[++n] = $4 }; start[$4] = $2; iso[$4] = $1; det[$4] = $5 }
      { ev[$4] = $3 }
      END {
        for (i = 1; i <= n; i++) {
          g = order[i]
          if ((ev[g] == "received" || ev[g] == "queued") && now - start[g] > sla) {
            printf "OVERDUE %s age=%dm received=%s %s\n", g, int((now - start[g]) / 60), iso[g], det[g]
            over = 1
          }
        }
        for (i = 1; i <= n; i++) {
          g = order[i]
          if ((g in late) && now - final[g] <= 86400) printf "LATE %s late=%s event=%s\n", g, late[g], lev[g]
        }
        exit over ? 3 : 0
      }' "$LOG") || rc=$?
    [ -z "$out" ] || printf '%s\n' "$out"
    exit "$rc"
    ;;
  open)
    [ -f "$LOG" ] || exit 0
    awk -F '\t' '
      $3 == "failover" || $3 == "failover-skip" { next }
      $3 == "received" { if (!($4 in seen)) { seen[$4] = 1; order[++n] = $4 }; iso[$4] = $1; det[$4] = $5 }
      { ev[$4] = $3; at[$4] = $1; last[$4] = $5 }
      END {
        for (i = 1; i <= n; i++) {
          g = order[i]
          if (ev[g] == "received") printf "OPEN %s event=received at=%s %s\n", g, at[g], det[g]
          else if (ev[g] == "queued") printf "OPEN %s event=queued at=%s %s %s\n", g, at[g], det[g], last[g]
        }
      }' "$LOG"
    ;;
  show)
    if [ -z "$goal" ]; then
      [ -f "$LOG" ] || exit 0
      cat "$LOG"
      exit 0
    fi
    [ -f "$LOG" ] || fail "goal $goal is not in the ledger"
    state=$(awk -F '\t' -v g="$goal" '
      $4 == g && $3 != "failover" && $3 != "failover-skip" { e = $3; iso = $1; det = $5; found = 1 }
      END { if (found) printf "STATE %s event=%s at=%s %s\n", g, e, iso, det }
    ' "$LOG")
    [ -n "$state" ] || fail "goal $goal is not in the ledger"
    printf '%s\n' "$state"
    awk -F '\t' -v g="$goal" '$4 == g' "$LOG"
    ;;
esac
