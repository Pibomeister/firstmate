#!/usr/bin/env bash
# Listing must be slower than the record budget, and the budget must be
# larger than one record, so a cut means the listing spent the budget.
set -u
ROOT="{run-worktree}"
OUT="~/.no-mistakes/evidence/01M8R3AZJ07D04YERJR327487A/tick-live-selection.txt"
: > "$OUT"
LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-tick-select.XXXXXX")
LAB=$(cd -P -- "$LAB" && pwd -P)
CLEANUP_ARMED=0
cleanup() {
  [ "${CLEANUP_ARMED:-0}" = 1 ] || return 0
  rm -rf "$LAB"
}
trap cleanup EXIT
log() { printf '%s\n' "$*" | tee -a "$OUT" >&2; }
. "$ROOT/bin/fm-pending-reply-lib.sh"

sig_count() {
  find "$1/pending-replies" -maxdepth 1 -type f ! -name '.*' -exec grep -l '^parent_status_scan_signature=.' {} + 2>/dev/null | wc -l | tr -d ' '
}
cursor_of() {
  if [ -f "$1/.pending-reply-tick-cursor" ]; then
    IFS= read -r _c < "$1/.pending-reply-tick-cursor" || true
    printf '%s' "$_c"
  fi
}

# Same-shell ticks, so a library sourced during the first record stays sourced.
one="$LAB/one/state"
mkdir -p "$one/pending-replies"
: >> "$one/one.status"
awk -v d="$one/pending-replies" -v s="$one" 'BEGIN {
  for (i = 0; i < 3; i++) {
    c = sprintf("%016x", i); f = d "/" c
    printf "schema=fm-pending-reply.v1\ncorr_id=%s\ntask_id=one\nparent_status=%s/one.status\nphase=awaiting_report\ncreated_epoch=1000\ndelivered_epoch=1001\nturn_seen_busy=0\ngrace_secs=99999\n", c, s > f
    close(f)
  }
}'
export FM_PENDING_REPLY_TICK_BUDGET=30
start=$(date +%s)
fm_pending_reply_tick "$one"
log "warm 3 records budget 30: elapsed=$(( $(date +%s) - start ))s serviced=$(sig_count "$one")"

two="$LAB/two/state"
mkdir -p "$two/pending-replies"
: >> "$two/two.status"
awk -v d="$two/pending-replies" -v s="$two" 'BEGIN {
  for (i = 0; i < 3; i++) {
    c = sprintf("%016x", i); f = d "/" c
    printf "schema=fm-pending-reply.v1\ncorr_id=%s\ntask_id=two\nparent_status=%s/two.status\nphase=awaiting_report\ncreated_epoch=1000\ndelivered_epoch=1001\nturn_seen_busy=0\ngrace_secs=99999\n", c, s > f
    close(f)
  }
}'
export FM_PENDING_REPLY_TICK_BUDGET=8
start=$(date +%s)
fm_pending_reply_tick "$two"
log "3 records budget 8: elapsed=$(( $(date +%s) - start ))s serviced=$(sig_count "$two") cursor=$(cursor_of "$two")"

state="$LAB/big/state"
mkdir -p "$state/pending-replies"
: >> "$state/settled.status"
n=25000
awk -v dir="$state/pending-replies" -v n="$n" -v state="$state" 'BEGIN {
  for (i = 0; i < n; i++) {
    c = sprintf("f%015x", i); f = dir "/" c
    printf "schema=fm-pending-reply.v1\ncorr_id=%s\ntask_id=settled\nphase=resolved\nparent_status=%s/settled.status\n", c, state > f
    close(f)
  }
}'
export FM_PENDING_REPLY_TICK_BUDGET=8
start=$(date +%s)
fm_pending_reply_tick "$state"
list_elapsed=$(( $(date +%s) - start ))
log "listing $n settled records took ${list_elapsed}s"

if [ "$list_elapsed" -le 8 ]; then
  log "FAIL listing ${list_elapsed}s is not slower than budget 8"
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
: >> "$state/open3.status"
export FM_PENDING_REPLY_TICK_BUDGET=8
start=$(date +%s)
fm_pending_reply_tick "$state"
elapsed=$(( $(date +%s) - start ))
serviced=$(sig_count "$state")
cursor=$(cursor_of "$state")
log "after a ${list_elapsed}s listing, budget 8: elapsed=${elapsed}s serviced=$serviced cursor=${cursor:-<absent>} records=$(find "$state/pending-replies" -maxdepth 1 -type f ! -name '.*' | wc -l | tr -d ' ')"
if [ "$serviced" = 3 ] && [ -z "$cursor" ]; then
  log "PASS listing slower than the budget still serviced every open record"
  CLEANUP_ARMED=1
  exit 0
fi
log "FAIL serviced=$serviced cursor=${cursor:-<absent>}"
CLEANUP_ARMED=1
exit 1
