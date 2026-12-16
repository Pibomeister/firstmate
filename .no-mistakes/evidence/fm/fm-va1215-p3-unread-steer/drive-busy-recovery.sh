#!/usr/bin/env bash
set -euo pipefail
ROOT={run-worktree}
. "$ROOT/tests/wake-helpers.sh"
. "$ROOT/tests/task-inbox-helpers.sh"
WATCH="$ROOT/bin/fm-watch.sh"
TMP_ROOT=$(fm_test_tmproot nm-live-busy-recovery)
OUT=${EVIDENCE_DIR:?}
LOG="$OUT/busy-recovery-live.txt"
: > "$LOG"
age_by() { python3 -c 'import os,sys,time; t=time.time()-int(sys.argv[2]); os.utime(sys.argv[1],(t,t))' "$1" "$2"; }

# A verified stuck-busy local secondmate stays uninterrupted before the charter
# bound, then receives one bounded recovery interrupt and redirect.
dir=$(busy_case live-busy-bound)
fm_write_meta "$dir/state/t1.meta" 'window=sess:fm-t1' 'kind=secondmate' 'harness=grok'
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "%s/control.log"\n' "$dir" > "$dir/fakebin/fm-control"
chmod +x "$dir/fakebin/fm-control"
: > "$dir/control.log"; : > "$dir/send.log"
age_by "$dir/state/t1.inbox/001.msg" 120
FM_CONTROL_BIN="$dir/fakebin/fm-control" busy_steer_check "$dir"
FM_CONTROL_BIN="$dir/fakebin/fm-control" busy_steer_check "$dir"
FM_CONTROL_BIN="$dir/fakebin/fm-control" busy_steer_check "$dir"
[ ! -s "$dir/control.log" ] || { echo 'interrupt before 300-second bound' >&2; exit 1; }
[ ! -s "$dir/state/.wake-queue" ] || { echo 'alarm before 300-second bound' >&2; exit 1; }
busy_count=$(cut -f2 "$dir/state/t1.inbox/.busy-state")
[ "$busy_count" -ge 2 ] || { echo 'busy path was not exercised' >&2; exit 1; }
{
  printf 'SCENARIO: stuck-busy local secondmate respects recovery allowance\n'
  printf 'record_age_seconds=120\nbusy_poll_count=%s\ninterrupt_count=0\nwake_lines=0\n' "$busy_count"
} >> "$LOG"
age_by "$dir/state/t1.inbox/001.msg" 310
FM_CONTROL_BIN="$dir/fakebin/fm-control" busy_steer_check "$dir"
[ "$(grep -c '^t1 interrupt$' "$dir/control.log")" = 1 ] || { echo 'missing recovery after bound' >&2; exit 1; }
[ ! -s "$dir/state/.wake-queue" ] || { echo 'successful recovery also alarmed' >&2; exit 1; }
{
  printf '\nAFTER RECORD AGE 310 SECONDS\n'
  printf 'interrupt_count=%s\n' "$(grep -c '^t1 interrupt$' "$dir/control.log")"
  printf 'wake_lines=%s\n' "$([ ! -s "$dir/state/.wake-queue" ] && printf 0 || wc -l < "$dir/state/.wake-queue")"
  printf '\nLIFECYCLE LOG\n'; cat "$dir/control.log"
  printf '\nDOORBELL LOG\n'; cat "$dir/send.log"
  printf '\nRESULT: PASS - no early interrupt or alarm; one recovery interrupt and redirect after the allowance\n'
} >> "$LOG"

recover_case() {
  local d=$(setup_watch_case "$1")
  fm_write_meta "$d/state/t1.meta" 'window=sess:fm-t1' 'kind=secondmate' 'harness=codex' 'spawn_gen=g1'
  cat > "$d/fakebin/fm-control" <<'SH'
#!/usr/bin/env bash
printf 'FM_HOME=%s %s\n' "${FM_HOME:-}" "$*" >> "$FM_CONTROL_LOG"
exit 1
SH
  chmod +x "$d/fakebin/fm-control"
  : > "$d/control.log"; : > "$d/send.log"
  printf '%s' "$d"
}
recover_check() {
  PATH="$1/fakebin:$PATH" FM_STATE_OVERRIDE="$1/state" FM_SEND_LOG="$1/send.log" \
    FM_FAKE_TMUX_CAPTURE="$(idle_capture "$1")" FM_TASK_INBOX_GRACE_SECS=0 \
    FM_TASK_INBOX_RING_MAX="$2" FM_TASK_INBOX_SECONDMATE_ESCALATE_SECS=999999999 \
    FM_CONTROL_BIN="$1/fakebin/fm-control" FM_CONTROL_LOG="$1/control.log" FM_HOME="$1/home" \
    bash -c '. "$1" && inbox_steer_check sess:fm-t1 t1' _ "$WATCH" >> "$LOG" 2>&1
}

dir=$(recover_case live-failed-recovery)
state="$dir/state"
first=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 'first steer needs recovery')
age_path "$first"
recover_check "$dir" 0
[ "$(grep -c ' t1 interrupt$' "$dir/control.log")" = 1 ] || { echo 'failed recovery was not attempted once' >&2; exit 1; }
[ "$(grep -c 'recovery interrupt failed' "$state/.wake-queue")" = 1 ] || { echo 'failed recovery did not alarm once' >&2; exit 1; }
[ ! -s "$dir/send.log" ] || { echo 'failed interrupt sent redirect' >&2; exit 1; }
[ "$(cat "$state/t1.inbox/.escalated")" = 001.msg ] || { echo 'terminal failure not marked escalated' >&2; exit 1; }
grep -qF 'unread steer 001.msg: first steer needs recovery' "$state/t1.status" || { echo 'failure omitted exact-text blocker' >&2; exit 1; }
recover_check "$dir" 0
[ "$(grep -c ' t1 interrupt$' "$dir/control.log")" = 1 ] || { echo 'failed recovery repeated interrupt' >&2; exit 1; }
[ "$(grep -c 'recovery interrupt failed' "$state/.wake-queue")" = 1 ] || { echo 'failed recovery repeated alarm' >&2; exit 1; }
{
  printf '\n\nSCENARIO: failed secondmate recovery alarms once and releases later steer\n'
  printf 'after_two_polls_interrupt_count=%s\n' "$(grep -c ' t1 interrupt$' "$dir/control.log")"
  printf 'after_two_polls_failure_wake_count=%s\n' "$(grep -c 'recovery interrupt failed' "$state/.wake-queue")"
  printf 'redirect_doorbells_after_failed_interrupt=%s\n' "$(wc -l < "$dir/send.log")"
  printf 'escalated_record=%s\n' "$(cat "$state/t1.inbox/.escalated")"
  printf '\nEXACT-TEXT BLOCKER\n'; cat "$state/t1.status"
  printf '\nFAILURE WAKE\n'; cat "$state/.wake-queue"
} >> "$LOG"
second=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 'later steer must advance')
age_path "$second"
recover_check "$dir" 1
[ "$(grep -cF 'Firstmate instruction waiting' "$dir/send.log")" = 1 ] || { echo 'later steer did not advance to ring' >&2; exit 1; }
[ "$(grep -c ' t1 interrupt$' "$dir/control.log")" = 1 ] || { echo 'later steer repeated old interrupt' >&2; exit 1; }
[ "$(grep -c 'recovery interrupt failed' "$state/.wake-queue")" = 1 ] || { echo 'later steer repeated old alarm' >&2; exit 1; }
{
  printf '\nAFTER A LATER UNREAD STEER\n'
  printf 'later_record=002.msg\nlater_doorbell_count=%s\n' "$(grep -cF 'Firstmate instruction waiting' "$dir/send.log")"
  printf 'total_interrupt_count=%s\n' "$(grep -c ' t1 interrupt$' "$dir/control.log")"
  printf 'failure_wake_count=%s\n' "$(grep -c 'recovery interrupt failed' "$state/.wake-queue")"
  printf '\nLATER DOORBELL\n'; cat "$dir/send.log"
  printf '\nRESULT: PASS - failed recovery alarms once without redirect; the next unread steer still advances\n'
} >> "$LOG"
