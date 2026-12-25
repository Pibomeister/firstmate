#!/usr/bin/env bash
# fm-task-records.sh - keep a retired task's records for later measurement.
#
# Usage:
#   fm-task-records.sh keep <task-id> [--print-path]
#   fm-task-records.sh prune
#   fm-task-records.sh --help
#
# keep copies state/<id>.meta, state/<id>.status, and the steering-inbox
# records state/<id>.inbox/*.msg and state/<id>.inbox/handled/*.msg into a new
# entry state/task-records/<id>.<epoch>/, under the same names, so the entry
# reads like a one-task state directory. With --print-path, it prints the
# published entry path on stdout when an entry was created. It never moves or
# removes a live record: bin/fm-teardown.sh calls keep just before it removes
# them.
# Only regular files are copied; a symlinked source is skipped. A task with
# none of those records gets no entry. A reused id gets a fresh entry because
# <epoch> is the keep time, advanced past any existing entry of that id.
# The entry is assembled under a dot-named staging directory and renamed into
# place, so a reader never sees a partial entry.
#
# The archive is private home state. Supervision never reads it: every live
# reader names state/<id>.<suffix> directly or globs state/*.<suffix>, and
# neither form reaches inside state/task-records/. bin/fm-rsi-instrument.sh is
# its one reader.
#
# Retention. keep and prune remove entries older than 90 days by directory
# mtime, and abandoned staging directories older than 1 day. A symlinked or
# non-directory state/task-records refuses rather than being followed.
#
# Exit 0 on success, 1 on an unsafe archive or failed copy, 2 on usage.
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
ARCHIVE="$STATE/task-records"
RETAIN_DAYS=90

usage() { sed -n '2,/^set -eu$/s/^# \{0,1\}//p' "$0"; }

die() {
  printf 'fm-task-records: %s\n' "$*" >&2
  exit "${2:-1}"
}

task_id_safe() {  # <id>
  local LC_ALL=C
  case "${1-}" in
    ''|.*|*[!A-Za-z0-9._-]*) return 1 ;;
  esac
}

archive_root() {  # ensure a real archive directory
  if [ -L "$ARCHIVE" ] || { [ -e "$ARCHIVE" ] && [ ! -d "$ARCHIVE" ]; }; then
    die "unsafe task-record archive: $ARCHIVE"
  fi
  mkdir -p -- "$ARCHIVE" || die "cannot create task-record archive: $ARCHIVE"
}

prune() {
  [ -d "$ARCHIVE" ] && [ ! -L "$ARCHIVE" ] || return 0
  find "$ARCHIVE" -mindepth 1 -maxdepth 1 -type d ! -name '.*' -mtime +"$RETAIN_DAYS" \
    -exec rm -rf -- {} + || echo "fm-task-records: warning: could not prune $ARCHIVE" >&2
  find "$ARCHIVE" -mindepth 1 -maxdepth 1 -type d -name '.staging.*' -mtime +1 \
    -exec rm -rf -- {} + || echo "fm-task-records: warning: could not prune staging in $ARCHIVE" >&2
  return 0
}

copy_regular() {  # <source> <dest>
  [ -f "$1" ] && [ ! -L "$1" ] || return 0
  cp -p -- "$1" "$2"
}

keep() {  # <task-id> [--print-path]
  local id=$1 print_path=0 stage epoch msg sub copied=0 dest=''
  [ "${2:-}" != --print-path ] || print_path=1
  task_id_safe "$id" || die "invalid task id: $id" 2
  [ -d "$STATE" ] || die "no state directory: $STATE"
  archive_root
  stage=$(mktemp -d "$ARCHIVE/.staging.$id.XXXXXX") || die "cannot stage task records for $id"
  # shellcheck disable=SC2064
  trap "rm -rf -- '$stage'" EXIT
  copy_regular "$STATE/$id.meta" "$stage/$id.meta" || die "cannot copy $id.meta"
  copy_regular "$STATE/$id.status" "$stage/$id.status" || die "cannot copy $id.status"
  if [ -d "$STATE/$id.inbox" ] && [ ! -L "$STATE/$id.inbox" ]; then
    for sub in "" handled/; do
      [ -z "$sub" ] || { [ -d "$STATE/$id.inbox/$sub" ] && [ ! -L "$STATE/$id.inbox/handled" ]; } || continue
      for msg in "$STATE/$id.inbox/$sub"*.msg; do
        [ -f "$msg" ] && [ ! -L "$msg" ] || continue
        mkdir -p -- "$stage/$id.inbox/$sub" || die "cannot stage $id inbox"
        cp -p -- "$msg" "$stage/$id.inbox/$sub" || die "cannot copy $msg"
      done
    done
  fi
  for msg in "$stage"/*; do
    [ -e "$msg" ] && copied=1
  done
  if [ "$copied" -eq 1 ]; then
    touch -- "$stage"
    epoch=$(date +%s)
    while [ -e "$ARCHIVE/$id.$epoch" ] || [ -L "$ARCHIVE/$id.$epoch" ]; do
      epoch=$((epoch + 1))
    done
    dest="$ARCHIVE/$id.$epoch"
    mv -- "$stage" "$dest" || die "cannot publish task records for $id"
  fi
  trap - EXIT
  rm -rf -- "$stage"
  prune
  [ "$print_path" -eq 0 ] || [ -z "$dest" ] || printf '%s\n' "$dest"
}

[ "$#" -ge 1 ] || { usage >&2; exit 2; }
case "$1:$#" in
  -h:1|--help:1) usage ;;
  keep:2) keep "$2" ;;
  keep:3)
    [ "$3" = --print-path ] || { usage >&2; exit 2; }
    keep "$2" --print-path
    ;;
  prune:1) prune ;;
  *) usage >&2; exit 2 ;;
esac
