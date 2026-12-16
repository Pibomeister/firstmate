#!/usr/bin/env bash
set -euo pipefail
ROOT={run-worktree}
. "$ROOT/tests/wake-helpers.sh"
. "$ROOT/tests/task-inbox-helpers.sh"
WATCH="$ROOT/bin/fm-watch.sh"
TMP_ROOT=$(fm_test_tmproot nm-live-unread-steer)
OUT=${EVIDENCE_DIR:?}
LOG="$OUT/unread-steer-live.txt"
: > "$LOG"

check() {
  ( unset FM_TASK_INBOX_RING_MAX
    PATH="$1/fakebin:$PATH" FM_STATE_OVERRIDE="$1/state" FM_SEND_LOG="$1/send.log" \
      FM_FAKE_TMUX_CAPTURE="$(idle_capture "$1")" FM_TASK_INBOX_GRACE_SECS=60 \
      bash -c '. "$1" && inbox_steer_check sess:fm-t1 t1' _ "$WATCH"
  ) >> "$LOG" 2>&1
}

open_decisions() {
  bash -c '. "$1/bin/fm-classify-lib.sh" && status_open_decisions "$2"' _ "$ROOT" "$1"
}

dir=$(setup_watch_case live-default)
state="$dir/state"
: > "$dir/send.log"
rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 \
  $'rebase onto origin/main\nand fix shellcheck\n\nStanding captain holds in force:\n- hold synthetic: merge nothing')
age_path "$rec"
check "$dir"
rings=$(grep -cF 'Firstmate instruction waiting' "$dir/send.log" || true)
[ "$rings" = 1 ] || { echo "expected one ring, got $rings" >&2; exit 1; }
[ ! -e "$state/t1.status" ] || { echo 'blocker filed during first ring' >&2; exit 1; }
[ ! -s "$state/.wake-queue" ] || { echo 'wake filed during first ring' >&2; exit 1; }
action=$(unset FM_TASK_INBOX_RING_MAX; FM_TASK_INBOX_GRACE_SECS=60 inbox_lib "$state" fm_task_inbox_due_action "$state" t1)
[ "$action" = quiet ] || { echo "expected post-ring quiet, got $action" >&2; exit 1; }
{
  printf 'SCENARIO: unread steer past budget on an idle worker\n'
  printf 'INPUT RECORD: 001.msg\n'
  printf 'INPUT TEXT: rebase onto origin/main / and fix shellcheck\n'
  printf '\nAFTER FIRST DUE POLL\n'
  printf 'doorbell_count=%s\n' "$rings"
  printf 'post_ring_due_action=%s\n' "$action"
  printf 'status_exists=%s\n' "$([ -e "$state/t1.status" ] && echo yes || echo no)"
  printf 'wake_lines=%s\n' "$([ ! -f "$state/.wake-queue" ] && printf 0 || wc -l < "$state/.wake-queue")"
  printf '\nDOORBELL SENT TO WORKER\n'
  cat "$dir/send.log"
} >> "$LOG"

printf '001.msg\t1\t100\n' > "$state/t1.inbox/.ring-state"
check "$dir"
rings=$(grep -cF 'Firstmate instruction waiting' "$dir/send.log" || true)
[ "$rings" = 1 ] || { echo 'a second doorbell was sent' >&2; exit 1; }
open=$(open_decisions "$state/t1.status")
case "$open" in
  *$'unread-steer-001\tblocked\tunread steer 001.msg: rebase onto origin/main and fix shellcheck'*) ;;
  *) printf 'missing exact unread text blocker: %s\n' "$open" >&2; exit 1 ;;
esac
case "$open" in *'Standing captain holds'*) echo 'standing holds leaked into blocker' >&2; exit 1 ;; esac
[ "$(grep -c 'unread-steer-001' "$state/t1.status")" = 1 ] || { echo 'blocker not unique' >&2; exit 1; }
{
  printf '\nAFTER POST-RING GRACE\n'
  printf 'doorbell_count=%s\n' "$rings"
  printf 'wake_lines=%s\n' "$(wc -l < "$state/.wake-queue")"
  printf '\nOPEN DECISIONS\n%s\n' "$open"
  printf '\nPERSISTED STATUS\n'
  cat "$state/t1.status"
  printf '\nPERSISTED WAKE\n'
  cat "$state/.wake-queue"
} >> "$LOG"

check "$dir"
inbox_lib "$state" fm_task_inbox_file_blocker "$state" t1 "$rec"
[ "$(grep -c 'unread-steer-001' "$state/t1.status")" = 1 ] || { echo 'repeat duplicated blocker' >&2; exit 1; }
[ "$(grep -cF 'Firstmate instruction waiting' "$dir/send.log" || true)" = 1 ] || { echo 'repeat duplicated ring' >&2; exit 1; }
mv "$rec" "$state/t1.inbox/handled/"
check "$dir"
open=$(open_decisions "$state/t1.status")
[ -z "$open" ] || { printf 'ack left decisions open: %s\n' "$open" >&2; exit 1; }
grep -qF 'resolved [key=unread-steer-001]' "$state/t1.status" || { echo 'ack wrote no resolution' >&2; exit 1; }
{
  printf '\nAFTER REPEATED POLL AND ACKNOWLEDGEMENT\n'
  printf 'doorbell_count=%s\n' "$(grep -cF 'Firstmate instruction waiting' "$dir/send.log" || true)"
  printf 'unread_key_status_lines=%s\n' "$(grep -c 'unread-steer-001' "$state/t1.status")"
  printf 'open_decisions=%s\n' "${open:-<none>}"
  printf '\nFINAL STATUS\n'
  cat "$state/t1.status"
  printf '\nRESULT: PASS - one re-ring, one exact-text blocker, no duplicates, acknowledgement closes it\n'
} >> "$LOG"

# Adversarial boundary: a symlinked worker status must not be overwritten, the
# stale wake must survive, and a later poll must retry the actual blocker.
dir=$(setup_watch_case live-symlink)
state="$dir/state"
: > "$dir/send.log"
printf 'outside\n' > "$dir/outside.status"
ln -s "$dir/outside.status" "$state/t1.status"
rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 'must not follow symlink')
age_path "$rec"
printf '001.msg\t1\t100\n' > "$state/t1.inbox/.ring-state"
check "$dir"
[ "$(cat "$dir/outside.status")" = outside ] || { echo 'symlink target changed' >&2; exit 1; }
grep -qF 'unread firstmate instruction' "$state/.wake-queue" || { echo 'symlink refusal dropped wake' >&2; exit 1; }
{
  printf '\n\nSCENARIO: symlinked status refuses blocker write without losing alert\n'
  printf 'outside_status_after_refusal=%s\n' "$(cat "$dir/outside.status")"
  printf 'wake_lines=%s\n' "$(wc -l < "$state/.wake-queue")"
  printf '\nPERSISTED WAKE\n'
  cat "$state/.wake-queue"
} >> "$LOG"
rm "$state/t1.status"
printf 'paused: waiting on release\n' > "$state/t1.status"
check "$dir"
grep -qF 'unread steer 001.msg: must not follow symlink' "$state/t1.status" || { echo 'retry did not file actual text' >&2; exit 1; }
declared=$(bash -c '. "$1/bin/fm-classify-lib.sh" && status_declared_wait_line "$2"' _ "$ROOT" "$state/t1.status")
[ "$declared" = 'paused: waiting on release' ] || { echo 'retry erased worker pause' >&2; exit 1; }
{
  printf '\nAFTER STATUS RECOVERY AND RETRY\n'
  printf 'declared_worker_wait=%s\n' "$declared"
  printf '\nRECOVERED STATUS\n'
  cat "$state/t1.status"
  printf '\nRESULT: PASS - external file unchanged, wake retained, exact-text blocker retried without erasing worker wait\n'
} >> "$LOG"
