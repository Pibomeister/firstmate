#!/usr/bin/env bash
# Close a finished ship or scout task and prove that nothing of it survived.
#
# Usage:
#   fm-closeout.sh <task-id> [--legacy-record] [--min-age <seconds>]
#   fm-closeout.sh --help
#
# closeout runs bin/fm-teardown.sh, which alone decides whether the work has
# landed and does the cleanup. It never passes --force. When teardown refuses,
# closeout changes nothing, writes nothing and exits with teardown's status.
# When the owner record is gone, closeout writes data/<id>/closeout.receipt and
# checks the terminal, the task's stamped processes (bin/fm-task-reap.sh, which
# stops them and owns the age floor --min-age overrides), the temp folders, the
# owner record and a validation run still recorded for the branch. A check that
# cannot be read is unknown, never clean.
#
# Receipt: "closeout v1 task=<id>" first, then what the task was (outcome, kind,
# mode, project, worktree, branch, head, pr), the Git-ignored entries cleanup
# did not save with their size in KiB, one "check <name>=gone|left|unknown" line
# per check, the reaper's process lines, and result=complete|incomplete.
# Running closeout again on a closed task repeats the checks.
#
# Exit 0: closed and nothing is left. 3: closed, but a check is left or unknown.
# Exit 1: refused. 2: usage. Any other status is teardown's own.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"

# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"
# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"

usage() { sed -n '/^# Usage:/,/^#$/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2; exit 2; }
refuse() { echo "REFUSED: $*" >&2; exit 1; }

ID=
LEGACY=()
REAP_ARGS=()
case "${1:-}" in
  --help|-h) sed -n '2,/^set -u/p' "${BASH_SOURCE[0]}" | sed -e '$d' -e 's/^# \{0,1\}//'; exit 0 ;;
  ''|-*|.*|*[!A-Za-z0-9._-]*) usage ;;
  *) ID=$1; shift ;;
esac
while [ "$#" -gt 0 ]; do
  case "$1" in
    --legacy-record) LEGACY=(--legacy-record); shift ;;
    --min-age) case "${2:-}" in ''|*[!0-9]*) usage ;; esac; REAP_ARGS=(--min-age "$2"); shift 2 ;;
    *) usage ;;
  esac
done

META="$STATE/$ID.meta"
RECEIPT="$DATA/$ID/closeout.receipt"
FIELDS="closed_at outcome kind mode project worktree tasktmp backend target branch head pr"

# field <key>: a header field of an existing receipt.
field() { sed -n "s/^$1=//p" "$RECEIPT" | head -n 1; }

header=
ignored=
teardown_rc=0
if [ -f "$META" ]; then
  kind=$(fm_meta_get "$META" kind)
  case "$kind" in
    ship|scout) ;;
    *) refuse "$ID is a ${kind:-unrecorded} task; closeout handles ship and scout tasks only" ;;
  esac
  worktree=$(fm_meta_get "$META" worktree)
  branch=$(git -C "$worktree" symbolic-ref --quiet --short HEAD 2>/dev/null || true)
  outcome=landed
  [ "$kind" != scout ] || outcome=reported
  header=$(
    printf 'closed_at=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    printf 'outcome=%s\nkind=%s\n' "$outcome" "$kind"
    printf 'mode=%s\n' "$(fm_meta_get "$META" mode)"
    printf 'project=%s\n' "$(fm_meta_get "$META" project)"
    printf 'worktree=%s\n' "$worktree"
    printf 'tasktmp=%s\n' "$(fm_meta_get "$META" tasktmp)"
    printf 'backend=%s\n' "$(fm_backend_of_meta "$META")"
    printf 'target=%s\n' "$(fm_backend_target_of_meta "$META")"
    printf 'branch=%s\n' "$branch"
    printf 'head=%s\n' "$(git -C "$worktree" rev-parse HEAD 2>/dev/null || true)"
    printf 'pr=%s\n' "$(fm_meta_get "$META" pr)"
  )
  # Names and sizes of what cleanup will not save, read while the copy exists.
  if entries=$(fm_run_timed 60 git -C "$worktree" ls-files --others --ignored --exclude-standard --directory 2>/dev/null); then
    count=0
    deadline=$((SECONDS + 60))
    while IFS= read -r entry; do
      [ -n "$entry" ] || continue
      count=$((count + 1))
      [ "$count" -le 50 ] || continue
      size=unknown
      if [ "$SECONDS" -lt "$deadline" ]; then
        size=$(fm_run_timed $((deadline - SECONDS)) du -sk "$worktree/$entry" 2>/dev/null | awk '{print $1}')
      fi
      ignored="$ignored"$'\n'"ignored ${size:-unknown} $entry"
    done <<<"$entries"
    [ "$count" -le 50 ] || ignored="$ignored"$'\n'"ignored-more $((count - 50))"
  else
    ignored=$'\n'"ignored unknown (the copy's ignored files could not be listed)"
  fi

  "$SCRIPT_DIR/fm-teardown.sh" "$ID" ${LEGACY[@]+"${LEGACY[@]}"} || teardown_rc=$?
  if [ -f "$META" ]; then
    [ "$teardown_rc" -ne 0 ] || teardown_rc=1
    exit "$teardown_rc"
  fi
else
  [ "$(head -n 1 "$RECEIPT" 2>/dev/null)" = "closeout v1 task=$ID" ] \
    || refuse "$ID has no owner record and no closeout receipt in this home"
  header=$(for key in $FIELDS; do printf '%s=%s\n' "$key" "$(field "$key")"; done)
  ignored=$(sed -n '/^ignored[ -]/p' "$RECEIPT")
  [ -z "$ignored" ] || ignored=$'\n'"$ignored"
fi

value() { printf '%s\n' "$header" | sed -n "s/^$1=//p" | head -n 1; }

write_receipt() {  # <checks>
  local tmp
  mkdir -p "$DATA/$ID" || return 1
  tmp=$(mktemp "$DATA/$ID/.closeout.XXXXXX") || return 1
  printf 'closeout v1 task=%s\n%s%s\n%s\n' "$ID" "$header" "$ignored" "$1" > "$tmp" \
    && mv -f "$tmp" "$RECEIPT"
}

# The reaper acts only on a task whose receipt exists, so record the close first.
write_receipt 'result=incomplete' || refuse "the receipt for $ID could not be written"

process_lines=$("$SCRIPT_DIR/fm-task-reap.sh" task "$ID" ${REAP_ARGS[@]+"${REAP_ARGS[@]}"})
case $? in
  0) processes=gone ;;
  3) processes=left ;;
  *) processes=unknown ;;
esac

terminal=gone
target=$(value target)
if [ -n "$target" ] \
   && (fm_backend_target_exists "$(value backend)" "$target" "fm-$ID") >/dev/null 2>&1; then
  terminal=left
fi

# The launch folder name mirrors spawn_launch_home_token in bin/fm-spawn.sh.
temp=gone
tasktmp=$(value tasktmp)
[ -z "$tasktmp" ] || [ ! -e "$tasktmp" ] || temp=left
home_real=$(cd "$FM_HOME" 2>/dev/null && pwd -P) || home_real=$FM_HOME
if command -v shasum >/dev/null 2>&1; then
  token=$(printf '%s' "$home_real" | shasum -a 256 | awk '{print $1}')
else
  token=$(printf '%s' "$home_real" | sha256sum 2>/dev/null | awk '{print $1}')
fi
if [ -z "$token" ]; then
  [ "$temp" = left ] || temp=unknown
elif [ -e "/tmp/fm-$ID+$token" ]; then
  temp=left
fi

owner=gone
[ ! -e "$META" ] || owner=left

# Only no-mistakes tasks start validation runs; a branch is needed to find one.
run=gone
branch=$(value branch)
if [ "$(value mode)" = no-mistakes ] && [ -n "$branch" ]; then
  if ledger=$(cd "$(value project)" 2>/dev/null && fm_run_timed 60 no-mistakes runs --limit 50 2>/dev/null); then
    printf '%s\n' "$ledger" | awk -v b="$branch" '$1 == "running" && $2 == b { found = 1 } END { exit !found }' \
      && run=left
  else
    run=unknown
  fi
fi

checks="check terminal=$terminal
check processes=$processes
check temp=$temp
check owner_record=$owner
check validation_run=$run"
result=complete
case "$checks" in *=left*|*=unknown*) result=incomplete ;; esac
[ -z "$process_lines" ] || checks="$checks"$'\n'"$(printf '%s\n' "$process_lines" | sed 's/^/process /')"
write_receipt "$checks"$'\n'"result=$result" || refuse "the receipt for $ID could not be written"

printf 'closeout %s task=%s receipt=%s\n' "$result" "$ID" "$RECEIPT"
printf '%s\n' "$checks"
[ "$teardown_rc" -eq 0 ] || exit "$teardown_rc"
[ "$result" = complete ] || exit 3
