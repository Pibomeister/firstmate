#!/usr/bin/env bash
# Close a finished ship or scout task and prove that nothing of it survived.
#
# Usage:
#   fm-closeout.sh <task-id> [--merged] [--legacy-record] [--spawn-gen <gen>]
#   fm-closeout.sh queue <task-id>
#   fm-closeout.sh due
#   fm-closeout.sh --help
#
# closeout runs bin/fm-teardown.sh, which alone decides whether the work has
# landed and does the cleanup. It never passes --force. When teardown refuses,
# closeout changes nothing, leaves nothing behind and exits with teardown's
# status. Before teardown it writes data/<id>/closeout.pending with what the
# task was, so a closeout interrupted after cleanup can be run again to finish.
# When the owner record is gone, closeout writes data/<id>/closeout.receipt,
# removes the pending file, and checks the terminal, the task's stamped
# processes (bin/fm-task-reap.sh, which stops them and owns their age floor),
# the temp folders, the owner record and a validation run still active for the
# branch. A check that cannot be read, or that has no branch or terminal to
# look for, is unknown, never clean; terminal=gone needs the backend to answer
# that the terminal is absent.
#
# Receipt: "closeout v1 task=<id>" first, then what the task was (outcome, kind,
# mode, project, worktree, branch, head, pr), every Git-ignored entry cleanup
# did not save with its size in KiB or "unknown", one
# "check <name>=gone|left|unknown" line per check, the reaper's process lines,
# and result=complete|incomplete. A worktree that is a pool slot another task
# now claims is not read: its branch, head and ignored entries are unknown.
# Running closeout again on a closed task repeats the checks.
#
# Automatic closeout of merged pull requests, with no supervisor turn: the merge
# monitor calls queue, which records state/<id>.closeout-due bound to that
# launch, and a watcher check sweep then runs due in the background while an
# entry is queued. A local-only landing is not queued, because its commits
# exist only on this machine. due closes each entry older
# than FM_CLOSEOUT_GRACE_SECS (300) with --merged, which first keeps a task that
# is not a ship task or holds an open decision (an open status decision or a
# captain hold, or a hold that cannot be read); teardown still proves the work
# landed. A kept or incomplete entry records why, is reported as
# "closeout kept <id>: <why>" and is retried after FM_CLOSEOUT_RETRY_SECS
# (1800). A config/auto-closeout file whose first line is off turns due off for
# the home.
#
# --spawn-gen closes only that launch: closeout refuses when the owner record
# carries another spawn_gen, and passes it to teardown, which checks it again
# under its own locks. due passes the queued entry's spawn_gen, and changes or
# removes an entry only while it still names that launch. An entry whose owner
# record is gone stays queued while a receipt or a pending file remains, so an
# interrupted closeout is finished by a later sweep.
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
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"

usage() { sed -n '/^# Usage:/,/^#$/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2; exit 2; }
refuse() { echo "REFUSED: $*" >&2; exit 1; }

valid_id() { case "$1" in ''|.*|*[!A-Za-z0-9._-]*) return 1 ;; esac; }

# entry <file> <key>
entry() { sed -n "s/^$2=//p" "$1" 2>/dev/null | head -n 1; }

# Every change to an entry holds this short lock; the due sweep's own lock is
# held across whole closeouts, so queue does not wait on it.
MARK_LOCK="$STATE/.closeout-mark.lock"

queue_task() {  # <task-id>
  local meta="$STATE/$1.meta" mark="$STATE/$1.closeout-due"
  local gen
  [ -f "$meta" ] || refuse "$1 has no owner record"
  gen=$(fm_meta_get "$meta" spawn_gen)
  fm_lock_acquire_wait "$MARK_LOCK" || refuse "the closeout queue lock could not be taken"
  # An entry from an earlier launch of this id is replaced, not kept.
  if [ ! -f "$mark" ] || [ "$(entry "$mark" spawn_gen)" != "$gen" ]; then
    printf 'merged_at=%s\nspawn_gen=%s\n' "$(date +%s)" "$gen" > "$mark.tmp" && mv -f "$mark.tmp" "$mark"
  fi
  fm_lock_release "$MARK_LOCK"
}

# settle_mark <mark> <gen> [<content>]: remove the entry, or replace it with
# content, only while it still names launch gen.
settle_mark() {
  fm_lock_acquire_wait "$MARK_LOCK" || return 0
  if [ -f "$1" ] && [ "$(entry "$1" spawn_gen)" = "$2" ]; then
    if [ "$#" -ge 3 ]; then
      printf '%s\n' "$3" > "$1.tmp" && mv -f "$1.tmp" "$1"
    else
      rm -f "$1"
    fi
  fi
  fm_lock_release "$MARK_LOCK"
}

run_due() {
  local lock="$STATE/.closeout-due.lock" mark id gen now merged tried out rc why
  [ "$(head -n 1 "${FM_CONFIG_OVERRIDE:-$FM_HOME/config}/auto-closeout" 2>/dev/null)" != off ] || return 0
  fm_lock_try_acquire "$lock" || return 0
  trap 'fm_lock_release "$STATE/.closeout-due.lock"' EXIT
  for mark in "$STATE"/*.closeout-due; do
    [ -f "$mark" ] || continue
    id=${mark##*/}
    id=${id%.closeout-due}
    valid_id "$id" || continue
    gen=$(entry "$mark" spawn_gen)
    if [ -f "$STATE/$id.meta" ]; then
      [ "$(fm_meta_get "$STATE/$id.meta" spawn_gen)" = "$gen" ] \
        || { settle_mark "$mark" "$gen"; continue; }
    elif [ ! -f "$DATA/$id/closeout.receipt" ] && [ ! -f "$DATA/$id/closeout.pending" ]; then
      settle_mark "$mark" "$gen"
      continue
    fi
    now=$(date +%s)
    merged=$(entry "$mark" merged_at)
    tried=$(entry "$mark" attempted_at)
    [ "$((now - ${merged:-0}))" -ge "${FM_CLOSEOUT_GRACE_SECS:-300}" ] || continue
    [ -z "$tried" ] || [ "$((now - tried))" -ge "${FM_CLOSEOUT_RETRY_SECS:-1800}" ] || continue
    rc=0
    out=$("${BASH_SOURCE[0]}" "$id" --merged --spawn-gen "$gen" 2>&1 </dev/null) || rc=$?
    if [ "$rc" -eq 0 ]; then
      settle_mark "$mark" "$gen"
      continue
    fi
    why=$(printf '%s\n' "$out" | grep -m 1 -E '^(REFUSED|error|kept|closeout incomplete)' \
      || printf '%s\n' "$out" | tail -n 1)
    settle_mark "$mark" "$gen" "$(printf 'merged_at=%s\nspawn_gen=%s\nattempted_at=%s\nkept=%s' \
      "$merged" "$gen" "$now" "$why")"
    printf 'closeout kept %s: %s\n' "$id" "$why"
  done
}

# Reasons to keep a merged task that teardown does not judge.
keep_merged() {
  local status=0
  [ "$(fm_meta_get "$META" kind)" = ship ] || { echo "kept: not a ship task"; return 0; }
  # shellcheck source=bin/fm-classify-lib.sh
  . "$SCRIPT_DIR/fm-classify-lib.sh"
  [ -z "$(status_open_decisions "$STATE/$ID.status")" ] \
    || { echo "kept: the task holds an open decision"; return 0; }
  "$SCRIPT_DIR/fm-captain-hold.sh" open "$ID" --distinguish-absent >/dev/null 2>&1 || status=$?
  case "$status" in
    1|3) return 1 ;;
    0) echo "kept: an open decision is held for the captain" ;;
    *) echo "kept: whether a decision is held could not be read" ;;
  esac
}

ID=
MERGED=0
LEGACY=()
EXPECT_GEN=()
case "${1:-}" in
  --help|-h) sed -n '2,/^set -u/p' "${BASH_SOURCE[0]}" | sed -e '$d' -e 's/^# \{0,1\}//'; exit 0 ;;
  queue)
    if [ "$#" -ne 2 ] || ! valid_id "$2"; then usage; fi
    queue_task "$2"; exit ;;
  due) [ "$#" -eq 1 ] || usage; run_due; exit ;;
  ''|-*) usage ;;
  *) valid_id "$1" || usage; ID=$1; shift ;;
esac
while [ "$#" -gt 0 ]; do
  case "$1" in
    --merged) MERGED=1; shift ;;
    --legacy-record) LEGACY=(--legacy-record); shift ;;
    --spawn-gen)
      [ "$#" -ge 2 ] && [ -n "$2" ] || usage
      EXPECT_GEN=(--expect-spawn-gen "$2"); shift 2 ;;
    *) usage ;;
  esac
done

META="$STATE/$ID.meta"
RECEIPT="$DATA/$ID/closeout.receipt"
PENDING="$DATA/$ID/closeout.pending"
FIELDS="closed_at outcome kind mode project worktree tasktmp backend target branch head pr"

# field <file> <key>: a header field of an existing receipt or pending file.
field() { sed -n "s/^$2=//p" "$1" | head -n 1; }

# One line per name, so a newline inside a name cannot forge a receipt line.
one_line() { printf '%s' "$1" | tr '\n' '?'; }

header=
ignored=
teardown_rc=0
if [ -f "$META" ]; then
  kind=$(fm_meta_get "$META" kind)
  case "$kind" in
    ship|scout) ;;
    *) refuse "$ID is a ${kind:-unrecorded} task; closeout handles ship and scout tasks only" ;;
  esac
  if [ "${#EXPECT_GEN[@]}" -gt 0 ] && [ "$(fm_meta_get "$META" spawn_gen)" != "${EXPECT_GEN[1]}" ]; then
    refuse "$ID's owner record is not the launch this closeout was asked for (expected spawn_gen ${EXPECT_GEN[1]}); nothing was changed"
  fi
  if [ "$MERGED" -eq 1 ] && keep_merged; then
    exit 1
  fi
  worktree=$(fm_meta_get "$META" worktree)
  project=$(fm_meta_get "$META" project)
  # A pool slot another task claims now holds that task's work: never read it.
  readable=1
  if fm_treehouse_pool_slot "$project" "$worktree"; then
    fm_treehouse_slot_owner_state "$worktree" "$ID"
    case "$FM_TREEHOUSE_SLOT_OWNER" in mine|absent) ;; *) readable=0 ;; esac
  fi
  branch=unknown
  head=unknown
  if [ "$readable" -eq 1 ]; then
    branch=$(git -C "$worktree" symbolic-ref --quiet --short HEAD 2>/dev/null || true)
    head=$(git -C "$worktree" rev-parse HEAD 2>/dev/null || true)
  fi
  outcome=landed
  [ "$kind" != scout ] || outcome=reported
  header=$(
    printf 'closed_at=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    printf 'outcome=%s\nkind=%s\n' "$outcome" "$kind"
    printf 'mode=%s\n' "$(fm_meta_get "$META" mode)"
    printf 'project=%s\n' "$project"
    printf 'worktree=%s\n' "$worktree"
    printf 'tasktmp=%s\n' "$(fm_meta_get "$META" tasktmp)"
    printf 'backend=%s\n' "$(fm_backend_of_meta "$META")"
    printf 'target=%s\n' "$(fm_backend_target_of_meta "$META")"
    printf 'branch=%s\n' "$branch"
    printf 'head=%s\n' "$head"
    printf 'pr=%s\n' "$(fm_meta_get "$META" pr)"
  )
  # Names and sizes of what cleanup will not save, read while the copy exists.
  ignored=$'\n'"ignored unknown (the copy's ignored files could not be listed)"
  [ "$readable" -eq 1 ] || ignored=$'\n'"ignored unknown (the copy is a pool slot another task claims)"
  list="$DATA/$ID/.closeout-ignored.$$"
  if [ "$readable" -eq 1 ] && mkdir -p "$DATA/$ID" \
     && fm_run_timed 60 git -C "$worktree" ls-files -z --others --ignored --exclude-standard --directory > "$list" 2>/dev/null; then
    ignored=
    deadline=$((SECONDS + 60))
    while IFS= read -r -d '' entry; do
      [ -n "$entry" ] || continue
      size=
      if [ "$SECONDS" -lt "$deadline" ]; then
        size=$(fm_run_timed $((deadline - SECONDS)) du -sk "$worktree/$entry" 2>/dev/null | awk '{print $1}')
      fi
      ignored="$ignored"$'\n'"ignored ${size:-unknown} $(one_line "$entry")"
    done < "$list"
  fi
  rm -f "$list"

  # Enough to finish the closeout if it stops after cleanup; removed on refusal.
  if ! { mkdir -p "$DATA/$ID" \
         && printf 'closeout v1 task=%s\n%s%s\nresult=incomplete\n' "$ID" "$header" "$ignored" > "$PENDING.tmp" \
         && mv -f "$PENDING.tmp" "$PENDING"; }; then
    rm -f "$PENDING.tmp"
    refuse "the pending record for $ID could not be written; nothing was changed"
  fi

  "$SCRIPT_DIR/fm-teardown.sh" "$ID" ${LEGACY[@]+"${LEGACY[@]}"} ${EXPECT_GEN[@]+"${EXPECT_GEN[@]}"} || teardown_rc=$?
  if [ -f "$META" ]; then
    rm -f "$PENDING"
    rmdir "$DATA/$ID" 2>/dev/null
    [ "$teardown_rc" -ne 0 ] || teardown_rc=1
    exit "$teardown_rc"
  fi
else
  # A receipt, or the pending file of a closeout that stopped after cleanup.
  source_file=
  for f in "$RECEIPT" "$PENDING"; do
    [ "$(head -n 1 "$f" 2>/dev/null)" = "closeout v1 task=$ID" ] || continue
    source_file=$f
    break
  done
  [ -n "$source_file" ] || refuse "$ID has no owner record and no closeout receipt in this home"
  header=$(for key in $FIELDS; do printf '%s=%s\n' "$key" "$(field "$source_file" "$key")"; done)
  ignored=$(sed -n '/^ignored /p' "$source_file")
  [ -z "$ignored" ] || ignored=$'\n'"$ignored"
fi

value() { printf '%s\n' "$header" | sed -n "s/^$1=//p" | head -n 1; }

write_receipt() {  # <checks>
  local tmp
  mkdir -p "$DATA/$ID" || return 1
  tmp=$(mktemp "$DATA/$ID/.closeout.XXXXXX") || return 1
  printf 'closeout v1 task=%s\n%s%s\n%s\n' "$ID" "$header" "$ignored" "$1" > "$tmp" \
    && mv -f "$tmp" "$RECEIPT" \
    && rm -f "$PENDING"
}

# The reaper acts only on a task whose receipt exists, so record the close first.
write_receipt 'result=incomplete' || refuse "the receipt for $ID could not be written"

process_lines=$("$SCRIPT_DIR/fm-task-reap.sh" task "$ID")
case $? in
  0) processes=gone ;;
  3) processes=left ;;
  *) processes=unknown ;;
esac

# gone only when the backend answers that the terminal is absent.
terminal_state() {  # <backend> <target>
  local rc=0
  case "$1" in
    orca)
      fm_backend_source orca || { echo unknown; return 0; }
      fm_backend_orca_terminal_exists "$2" >/dev/null 2>&1 || rc=$?
      case "$rc" in 0) echo left ;; 1) echo gone ;; *) echo unknown ;; esac
      ;;
    *)
      case "$(fm_backend_agent_state "$1" "$2" 2>/dev/null)" in
        missing) echo gone ;;
        alive|dead|ambiguous) echo left ;;
        *)
          if fm_backend_target_exists "$1" "$2" "fm-$ID" >/dev/null 2>&1; then echo left; else echo unknown; fi
          ;;
      esac
      ;;
  esac
}
terminal=unknown
target=$(value target)
if [ -n "$target" ]; then
  terminal=$(fm_run_timed_fn 60 terminal_state "$(value backend)" "$target" 2>/dev/null) || terminal=unknown
  case "$terminal" in gone|left) ;; *) terminal=unknown ;; esac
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
# The run limit matches bin/fm-crew-state.sh's FM_CREW_STATE_RUNS_LIMIT default.
run=gone
branch=$(value branch)
if [ "$(value mode)" = no-mistakes ]; then
  case "$branch" in
    ''|unknown) run=unknown ;;
    *)
      if ledger=$(cd "$(value project)" 2>/dev/null && fm_run_timed 60 no-mistakes runs --limit 200 2>/dev/null); then
        printf '%s\n' "$ledger" \
          | awk -v b="$branch" '($1 == "running" || $1 == "pending") && $2 == b { found = 1 } END { exit !found }' \
          && run=left
      else
        run=unknown
      fi
      ;;
  esac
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
