#!/usr/bin/env bash
# Re-drive two scenarios the first pass could not judge cleanly:
# selection time versus the record budget, and a quiet 2s remote observe.
set -u
ROOT="{run-worktree}"
EVID="~/.no-mistakes/evidence/01M8R3AZJ07D04YERJR327487A"
TRANSCRIPT="$EVID/tick-live-followup.txt"
: > "$TRANSCRIPT"
LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-tick-follow.XXXXXX")
LAB=$(cd -P -- "$LAB" && pwd -P)
CLEANUP_ARMED=0
cleanup() {
  [ "${CLEANUP_ARMED:-0}" = 1 ] || return 0
  if [ -d "${LAB:-}" ]; then
    pkill -TERM -f "$LAB/fake-ssh" 2>/dev/null || true
    rm -rf "$LAB"
  fi
}
trap cleanup EXIT
log() { printf '%s\n' "$*" | tee -a "$TRANSCRIPT" >&2; }
# shellcheck source=bin/fm-pending-reply-lib.sh
. "$ROOT/bin/fm-pending-reply-lib.sh"
FAILS=0

cursor_of() {
  if [ -f "$1/.pending-reply-tick-cursor" ]; then
    IFS= read -r _c < "$1/.pending-reply-tick-cursor" || true
    printf '%s' "$_c"
  fi
}
sig_count() {
  find "$1/pending-replies" -maxdepth 1 -type f ! -name '.*' -exec grep -l '^parent_status_scan_signature=.' {} + 2>/dev/null | wc -l | tr -d ' '
}
tick() { (fm_pending_reply_tick "$1"); }

log "follow-up lab=$LAB"

# Warm one record so the first lazy library load is not part of the measurement.
warm="$LAB/warm/state"
mkdir -p "$warm"
awk -v dir="$warm/pending-replies" -v state="$warm" 'BEGIN {
  system("mkdir -p " dir)
  file = dir "/0000000000000009"
  printf "schema=fm-pending-reply.v1\ncorr_id=0000000000000009\ntask_id=warm\n" > file
  printf "parent_status=%s/warm.status\nphase=awaiting_report\n", state > file
  printf "created_epoch=1000\ndelivered_epoch=1001\nturn_seen_busy=0\ngrace_secs=99999\n" > file
}'
: >> "$warm/warm.status"
export FM_PENDING_REPLY_TICK_BUDGET=30
start=$(date +%s)
tick "$warm"
warm_elapsed=$(( $(date +%s) - start ))
log "warm tick elapsed=${warm_elapsed}s serviced=$(sig_count "$warm")"

# Three open records alone, budget 2. This is the cost of the records themselves.
alone="$LAB/alone/state"
mkdir -p "$alone/pending-replies"
: >> "$alone/alone.status"
awk -v dir="$alone/pending-replies" -v state="$alone" 'BEGIN {
  for (i = 0; i < 3; i++) {
    corr = sprintf("%016x", i); file = dir "/" corr
    printf "schema=fm-pending-reply.v1\ncorr_id=%s\ntask_id=alone\n", corr > file
    printf "parent_status=%s/alone.status\nphase=awaiting_report\n", state > file
    printf "created_epoch=1000\ndelivered_epoch=1001\nturn_seen_busy=0\ngrace_secs=99999\n" > file
    close(file)
  }
}'
export FM_PENDING_REPLY_TICK_BUDGET=2
start=$(date +%s)
tick "$alone"
alone_elapsed=$(( $(date +%s) - start ))
alone_serviced=$(sig_count "$alone")
alone_cursor=$(cursor_of "$alone")
log "three records alone budget=2 elapsed=${alone_elapsed}s serviced=$alone_serviced cursor=${alone_cursor:-<absent>}"

# Listing of settled records must be slower than the record budget.
state="$LAB/select/state"
mkdir -p "$state/pending-replies"
: >> "$state/settled.status"
n=20000
awk -v dir="$state/pending-replies" -v n="$n" -v state="$state" 'BEGIN {
  for (i = 0; i < n; i++) {
    corr = sprintf("f%015x", i); file = dir "/" corr
    printf "schema=fm-pending-reply.v1\ncorr_id=%s\ntask_id=settled\nphase=resolved\n", corr > file
    printf "parent_status=%s/settled.status\n", state > file
    close(file)
  }
}'
export FM_PENDING_REPLY_TICK_BUDGET=2
start=$(date +%s)
tick "$state"
list_elapsed=$(( $(date +%s) - start ))
log "listing $n settled records took ${list_elapsed}s"
if [ "$alone_serviced" != 3 ] || [ "$list_elapsed" -le 2 ]; then
  log "FAIL could not separate record cost from listing (alone serviced=$alone_serviced listing=${list_elapsed}s)"
  FAILS=$((FAILS + 1))
else
  awk -v dir="$state/pending-replies" -v state="$state" 'BEGIN {
    for (i = 0; i < 3; i++) {
      corr = sprintf("%016x", i); file = dir "/" corr
      printf "schema=fm-pending-reply.v1\ncorr_id=%s\ntask_id=open3\n", corr > file
      printf "parent_status=%s/open3.status\nphase=awaiting_report\n", state > file
      printf "created_epoch=1000\ndelivered_epoch=1001\nturn_seen_busy=0\ngrace_secs=99999\n" > file
      close(file)
    }
  }'
  : >> "$state/open3.status"
  start=$(date +%s)
  tick "$state"
  elapsed=$(( $(date +%s) - start ))
  serviced=$(sig_count "$state")
  cursor=$(cursor_of "$state")
  log "listing ${list_elapsed}s then 3 open records, budget 2: elapsed=${elapsed}s serviced=$serviced cursor=${cursor:-<absent>}"
  if [ "$serviced" = 3 ] && [ -z "$cursor" ]; then
    log "PASS a listing slower than the budget still serviced every open record"
  else
    log "FAIL selection spent the budget: serviced=$serviced cursor=${cursor:-<absent>} elapsed=${elapsed}s"
    FAILS=$((FAILS + 1))
  fi
fi

# Quiet hung-remote bound, one record, observe budget 2, ssh sleeps 60.
mkdir -p "$LAB/bin"
cat > "$LAB/fake-ssh" <<'SH'
#!/usr/bin/env bash
printf 'start %s\n' "$(date +%s)" >> "${FM_LIVE_SSH_LOG:?}"
end=$((SECONDS + ${FM_LIVE_SSH_SLEEP:-60}))
while [ "$SECONDS" -lt "$end" ]; do sleep 0.2; done
SH
chmod +x "$LAB/fake-ssh"
hstate="$LAB/hung/state"
hhome="$LAB/hung-home"
mkdir -p "$hstate/pending-replies" "$hhome/data"
sshlog="$LAB/hung-ssh.log"
: > "$sshlog"
cat > "$hstate/pending-replies/0000000000000001" <<EOF
schema=fm-pending-reply.v1
corr_id=0000000000000001
task_id=rsm01
parent_status=$hstate/rsm01.status
phase=awaiting_report
created_epoch=1000
delivered_epoch=1001
turn_seen_busy=0
grace_secs=99999
EOF
: >> "$hstate/rsm01.status"
cat > "$hstate/rsm01.meta" <<EOF
window=remote:rsm01
endpoint_task_id=rsm01
worktree=/remote/rsm01
harness=claude
kind=secondmate
mode=secondmate
remote_host=hung
remote_root=/remote/root
remote_backend=herdr
remote_herdr_session=fm-remote
remote_target=fm-remote:w1:p1
home=/remote/rsm01-home
EOF
printf -- '- rsm01 - remote probe (host: hung; root: /remote/root; home: /remote/rsm01-home; scope: remote probes; projects: alpha; added 2026-11-12)\n' > "$hhome/data/secondmates.md"
export FM_HOME="$hhome" FM_STATE_OVERRIDE="$hstate" FM_DATA_OVERRIDE="$hhome/data"
export FM_SSH_BIN="$LAB/fake-ssh" FM_LIVE_SSH_LOG="$sshlog" FM_LIVE_SSH_SLEEP=60
export FM_PENDING_REPLY_TICK_BUDGET=30 FM_PENDING_REPLY_OBSERVE_BUDGET=2
start=$(date +%s)
tick "$hstate"
elapsed=$(( $(date +%s) - start ))
starts=$(wc -l < "$sshlog" | tr -d ' ')
log "quiet observe-budget=2 elapsed=${elapsed}s ssh-starts=$starts"
if [ "$starts" -ge 1 ] && [ "$elapsed" -le 8 ]; then
  log "PASS a quiet 2s observe budget returned in ${elapsed}s while ssh was set to sleep 60"
else
  log "FAIL quiet observe budget elapsed=${elapsed}s ssh-starts=$starts"
  FAILS=$((FAILS + 1))
fi

log "follow-up failures=$FAILS"
CLEANUP_ARMED=1
exit "$FAILS"
