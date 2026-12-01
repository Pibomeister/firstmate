#!/usr/bin/env bash
# Quiet machine: 3 records cost about 5s. A 40000-record listing costs more
# than a budget of 8. All 3 open records must still be serviced.
set -u
ROOT="{run-worktree}"
OUT="~/.no-mistakes/evidence/01M8R3AZJ07D04YERJR327487A/tick-live-selection-quiet.txt"
: > "$OUT"
log() { printf '%s\n' "$*" | tee -a "$OUT" >&2; }
. "$ROOT/bin/fm-pending-reply-lib.sh"
LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-tick-sel.XXXXXX")
CLEANUP_ARMED=0
cleanup() {
  [ "${CLEANUP_ARMED:-0}" = 1 ] || return 0
  rm -rf "$LAB"
}
trap cleanup EXIT
state="$LAB/state"
mkdir -p "$state/pending-replies"
: >> "$state/settled.status"
: >> "$state/open3.status"
n=40000
log "creating $n"
awk -v dir="$state/pending-replies" -v n="$n" -v state="$state" 'BEGIN {
  for (i = 0; i < n; i++) {
    c = sprintf("f%015x", i); f = dir "/" c
    printf "schema=fm-pending-reply.v1\ncorr_id=%s\ntask_id=settled\nphase=resolved\nparent_status=%s/settled.status\n", c, state > f
    close(f)
  }
}'
export FM_PENDING_REPLY_TICK_BUDGET=8
s=$(date +%s)
fm_pending_reply_tick "$state"
list_elapsed=$(( $(date +%s) - s ))
log "listing $n took ${list_elapsed}s"
if [ "$list_elapsed" -le 8 ]; then
  log "FAIL listing ${list_elapsed}s did not exceed budget 8"
  CLEANUP_ARMED=1
  exit 1
fi
awk -v d="$state/pending-replies" -v s="$state" 'BEGIN {
  for (i = 0; i < 3; i++) {
    c = sprintf("%016x", i); f = d "/" c
    printf "schema=fm-pending-reply.v1\ncorr_id=%s\ntask_id=open3\nparent_status=%s/open3.status\nphase=awaiting_report\ncreated_epoch=1000\ndelivered_epoch=1001\nturn_seen_busy=0\ngrace_secs=99999\n", c, s > f
    close(f)
  }
}'
s=$(date +%s)
fm_pending_reply_tick "$state"
elapsed=$(( $(date +%s) - s ))
serviced=$(find "$state/pending-replies" -maxdepth 1 -type f -name '0000*' -exec grep -l '^parent_status_scan_signature=.' {} + 2>/dev/null | wc -l | tr -d ' ')
if [ -f "$state/.pending-reply-tick-cursor" ]; then cursor=$(head -1 "$state/.pending-reply-tick-cursor"); else cursor="<absent>"; fi
log "budget=8 listing=${list_elapsed}s combined=${elapsed}s serviced=$serviced cursor=$cursor"
if [ "$serviced" = 3 ] && [ "$cursor" = "<absent>" ]; then
  log "PASS listing slower than budget 8 still serviced all 3 open records"
  CLEANUP_ARMED=1
  exit 0
fi
log "FAIL serviced=$serviced cursor=$cursor"
CLEANUP_ARMED=1
exit 1
