#!/usr/bin/env bash
# Stop the processes a closed task left behind.
#
# Usage:
#   fm-task-reap.sh task <task-id> [--dry-run]
#   fm-task-reap.sh --help
#
# task reaps one closed task of this home.
# A task is closed when data/<id>/closeout.receipt starts with
# "closeout v1 task=<id>" and state/<id>.meta is gone.
#
# A process belongs to a task only when its environment carries both stamps
# fm-spawn exports: FM_TASK_ID=<id> and FM_TASK_INBOX=<this state>/<id>.inbox.
# Never signalled: an unstamped process, this script and its ancestors, a
# process younger than one hour, a shared daemon that only inherited the stamp
# (no-mistakes daemon, lavish and chrome-devtools bridges, claude-mem worker,
# tmux, herdr, zellij server, Orca and Paseo apps and the paseo daemon,
# ssh-agent, gpg-agent), and a PID whose start time changed between the listing
# and the signal. Tests alone may lower the age floor, with FM_TEST_SEAM=1 and
# FM_TASK_REAP_MIN_AGE=<seconds>.
# Stamped processes get TERM, then KILL if they are still the same process.
# macOS hides the environment of system binaries, so those are not seen here;
# fm-teardown.sh's working-directory reap covers the ones inside the worktree.
#
# One line per stamped process: <verb> pid=<n> task=<id> <command>, where verb
# is reaped, would-reap, young, spared, changed or survived.
# Exit 0: no stamped process remains. 3: at least one remains.
# Exit 1: refused, or the process table could not be read. 2: usage.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"

# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"

usage() { sed -n '/^# Usage:/,/^#$/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2; exit 2; }
refuse() { echo "REFUSED: $*" >&2; exit 1; }

valid_id() {
  case "$1" in ''|.*|*[!A-Za-z0-9._-]*) return 1 ;; esac
}

closed() {  # <task-id>
  local line=
  [ ! -e "$STATE/$1.meta" ] || return 1
  IFS= read -r line 2>/dev/null < "$DATA/$1/closeout.receipt" || return 1
  case "$line" in "closeout v1 task=$1"|"closeout v1 task=$1 "*) return 0 ;; esac
  return 1
}

command_of() { ps -ww -o command= -p "$1" 2>/dev/null; }
identity_of() {
  local start
  start=$(ps -o lstart= -p "$1" 2>/dev/null) || return 1
  [ -n "$start" ] || return 1
  printf '%s\n' "$start"
}

gone() {  # <pid>
  local state
  state=$(ps -o state= -p "$1" 2>/dev/null) || return 0
  case "$state" in ''|Z*) return 0 ;; esac
  return 1
}

age_of() {  # <pid> - seconds since start, from ps etime [[dd-]hh:]mm:ss
  ps -o etime= -p "$1" 2>/dev/null | awk '{
    d = 0; t = $1
    if (split(t, a, "-") == 2) { d = a[1]; t = a[2] }
    n = split(t, p, ":"); s = 0
    for (i = 1; i <= n; i++) s = s * 60 + p[i]
    print d * 86400 + s
  }'
}

# Every PID whose environment names an inbox under this state directory.
candidates() {
  local out file
  if [ -d /proc/self ] && [ -r /proc/self/environ ]; then
    for file in /proc/[0-9]*/environ; do
      grep -qsF "FM_TASK_INBOX=$STATE_REAL/" "$file" 2>/dev/null || continue
      file=${file%/environ}
      printf '%s\n' "${file#/proc/}"
    done
    return 0
  fi
  out=$(fm_run_timed 60 ps -axEww -o pid=,command=) || return 1
  [ -n "$out" ] || return 1
  printf '%s\n' "$out" | grep -F "FM_TASK_INBOX=$STATE_REAL/" | awk '{print $1}'
}

# Prints the task id a process is stamped with, if both stamps agree.
stamp_of() {  # <pid>
  local env cmd full rest id
  if [ -r "/proc/$1/environ" ]; then
    env=$(tr '\0' '\n' 2>/dev/null < "/proc/$1/environ") || return 1
    id=$(printf '%s\n' "$env" | sed -n 's/^FM_TASK_ID=//p' | head -n 1)
    valid_id "$id" || return 1
    printf '%s\n' "$env" | grep -qxF "FM_TASK_INBOX=$STATE_REAL/$id.inbox" || return 1
  else
    cmd=$(command_of "$1") || return 1
    full=$(ps -Eww -o command= -p "$1" 2>/dev/null) || return 1
    env=" ${full#"$cmd"} "
    rest=${env#*" FM_TASK_INBOX=$STATE_REAL/"}
    [ "$rest" != "$env" ] || return 1
    id=${rest%%.inbox *}
    valid_id "$id" || return 1
    case "$env" in *" FM_TASK_ID=$id "*) ;; *) return 1 ;; esac
  fi
  printf '%s\n' "$id"
}

# A long-lived shared service, judged by the program it runs, never by text
# further along its arguments.
shared_daemon() {  # <command>
  local w0 w1 w2 rest word
  case "$1" in
    /*/Orca.app/Contents/Frameworks/*|/Applications/Orca.app/Contents/MacOS/Orca|"/Applications/Orca.app/Contents/MacOS/Orca "*) return 0 ;;
  esac
  read -r w0 w1 w2 rest <<<"$1"
  case "${w0##*/}" in
    tmux|tmux:|herdr|ssh-agent|gpg-agent) return 0 ;;
    no-mistakes|paseo) [ "$w1" != daemon ] || return 0 ;;
    zellij) case " $w1 $w2 $rest " in *" --server "*) return 0 ;; esac ;;
  esac
  for word in "$w0" "$w1" "$w2"; do
    case "$word" in
      */lavish-axi/*server.mjs|*chrome-devtools-axi-bridge.js|*/claude-mem/*worker-service.cjs) return 0 ;;
      */thedotmack/plugin/scripts/*worker-service.cjs|*/Paseo.app/Contents/*) return 0 ;;
    esac
  done
  return 1
}

ancestors() {
  local pid=$$ chain=" "
  while [ -n "$pid" ] && [ "$pid" -gt 1 ] 2>/dev/null; do
    chain="$chain$pid "
    pid=$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d '[:space:]')
  done
  printf '%s' "$chain"
}

same_process() {  # <pid> <identity>
  local now
  now=$(identity_of "$1") || return 1
  [ "$now" = "$2" ]
}

TASK=
MIN_AGE=3600
if [ "${FM_TEST_SEAM:-}" = 1 ]; then
  case "${FM_TASK_REAP_MIN_AGE:-}" in ''|*[!0-9]*) ;; *) MIN_AGE=$FM_TASK_REAP_MIN_AGE ;; esac
fi
DRY_RUN=0
case "${1:-}" in
  task) TASK=${2:-}; valid_id "$TASK" || usage; shift 2 ;;
  --help|-h) sed -n '2,/^set -u/p' "${BASH_SOURCE[0]}" | sed -e '$d' -e 's/^# \{0,1\}//'; exit 0 ;;
  *) usage ;;
esac
while [ "$#" -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=1; shift ;;
    *) usage ;;
  esac
done

STATE_REAL=$(cd "$STATE" 2>/dev/null && pwd -P) || refuse "no state directory at $STATE"
closed "$TASK" || refuse "$TASK is not closed (closeout receipt present and owner record gone are both required)"

listed=$(candidates) || refuse "the process table could not be read"
skip=$(ancestors)
REMAINING=0
PIDS=()
IDENTITIES=()
LABELS=()
for pid in $listed; do
  case "$skip" in *" $pid "*) continue ;; esac
  # Start time first: if the PID is reused after this, the recheck sees it.
  identity=$(identity_of "$pid") || continue
  id=$(stamp_of "$pid") || continue
  [ "$id" = "$TASK" ] || continue
  cmd=$(command_of "$pid") || continue
  label="pid=$pid task=$id $(printf '%.160s' "$cmd" | tr '\n' ' ')"
  if shared_daemon "$cmd"; then
    echo "spared $label"; REMAINING=1; continue
  fi
  age=$(age_of "$pid")
  if [ -z "$age" ] || [ "$age" -lt "$MIN_AGE" ]; then
    gone "$pid" && continue
    echo "young $label"; REMAINING=1; continue
  fi
  if [ "$DRY_RUN" -eq 1 ]; then
    echo "would-reap $label"; REMAINING=1; continue
  fi
  PIDS+=("$pid")
  IDENTITIES+=("$identity")
  LABELS+=("$label")
done

[ "${#PIDS[@]}" -gt 0 ] || { [ "$REMAINING" -eq 0 ] || exit 3; exit 0; }

SIGNALLED=()
for i in "${!PIDS[@]}"; do
  SIGNALLED[i]=0
  if same_process "${PIDS[i]}" "${IDENTITIES[i]}"; then
    kill -TERM "${PIDS[i]}" 2>/dev/null || true
    SIGNALLED[i]=1
  fi
done
sleep 2
for i in "${!PIDS[@]}"; do
  if [ "${SIGNALLED[i]}" -eq 1 ] && ! gone "${PIDS[i]}" \
     && same_process "${PIDS[i]}" "${IDENTITIES[i]}"; then
    kill -KILL "${PIDS[i]}" 2>/dev/null || true
  fi
done
sleep 1
for i in "${!PIDS[@]}"; do
  if [ "${SIGNALLED[i]}" -eq 0 ]; then
    gone "${PIDS[i]}" && continue
    echo "changed ${LABELS[i]}"; REMAINING=1
  elif gone "${PIDS[i]}" || ! same_process "${PIDS[i]}" "${IDENTITIES[i]}"; then
    echo "reaped ${LABELS[i]}"
  else
    echo "survived ${LABELS[i]}"; REMAINING=1
  fi
done
[ "$REMAINING" -eq 0 ] || exit 3
