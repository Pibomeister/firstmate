#!/usr/bin/env bash
# Drive fm_pending_reply_tick, the call the watcher makes, against disposable
# homes. Nothing here is the operator's FM_HOME. Removed on exit.
set -u
set -m

ROOT="{run-worktree}"
EVID="~/.no-mistakes/evidence/01M8R3AZJ07D04YERJR327487A"
TRANSCRIPT="$EVID/tick-live-transcript.txt"
: > "$TRANSCRIPT"

LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-tick-live.XXXXXX")
LAB=$(cd -P -- "$LAB" && pwd -P)

log() {
  printf '%s\n' "$*" >> "$TRANSCRIPT"
  printf '%s\n' "$*" >&2
}

# Command substitutions inherit this trap and $$ on Bash 3.2. They also inherit
# CLEANUP_ARMED=0, so only the main shell's final exit removes the lab.
CLEANUP_ARMED=0
cleanup() {
  [ "${CLEANUP_ARMED:-0}" = 1 ] || return 0
  trap - EXIT INT TERM
  if [ -n "${LAB:-}" ] && [ -d "$LAB" ]; then
    pkill -TERM -f "$LAB/fakebin/fake-ssh" 2>/dev/null || true
    sleep 0.2
    pkill -KILL -f "$LAB/fakebin/fake-ssh" 2>/dev/null || true
    rm -rf "$LAB"
  fi
}
on_signal() { CLEANUP_ARMED=1; exit 130; }
trap cleanup EXIT
trap on_signal INT TERM

# shellcheck source=bin/fm-pending-reply-lib.sh
. "$ROOT/bin/fm-pending-reply-lib.sh"

FAILS=0
note_fail() { FAILS=$((FAILS + 1)); log "FAIL $*"; }
note_pass() { log "PASS $*"; }

cursor_of() {
  if [ -f "$1/.pending-reply-tick-cursor" ]; then
    IFS= read -r _c < "$1/.pending-reply-tick-cursor" || true
    printf '%s' "$_c"
  fi
}

record_count() {
  find "$1/pending-replies" -maxdepth 1 -type f ! -name '.*' 2>/dev/null | wc -l | tr -d ' '
}

sig_count() {
  find "$1/pending-replies" -maxdepth 1 -type f ! -name '.*' -exec grep -l '^parent_status_scan_signature=.' {} + 2>/dev/null \
    | wc -l | tr -d ' '
}

tick() {
  (trap - EXIT INT TERM; fm_pending_reply_tick "$1")
}

seed_local() { # <state> <count> <task>
  mkdir -p "$1/pending-replies"
  : >> "$1/$3.status"
  awk -v dir="$1/pending-replies" -v n="$2" -v task="$3" -v state="$1" 'BEGIN {
    for (i = 0; i < n; i++) {
      corr = sprintf("%016x", i); file = dir "/" corr
      printf "schema=fm-pending-reply.v1\ncorr_id=%s\ntask_id=%s\n", corr, task > file
      printf "parent_status=%s/%s.status\nphase=awaiting_report\n", state, task > file
      printf "created_epoch=1000\ndelivered_epoch=1001\nturn_seen_busy=0\ngrace_secs=99999\n" > file
      close(file)
    }
  }'
}

install_fake_ssh() {
  mkdir -p "$LAB/fakebin"
  cat > "$LAB/fakebin/fake-ssh" <<'SH'
#!/usr/bin/env bash
printf 'start %s\n' "$(date +%s)" >> "${FM_LIVE_SSH_LOG:?}"
secs=${FM_LIVE_SSH_SLEEP:-120}
end=$((SECONDS + secs))
while [ "$SECONDS" -lt "$end" ]; do
  sleep 0.2
done
SH
  chmod +x "$LAB/fakebin/fake-ssh"
}

seed_remote() { # <state> <count> <sleep> <ssh-log>
  local state=$1 count=$2 i corr task home data reg
  home="$LAB/home-remote"
  data="$home/data"
  mkdir -p "$state/pending-replies" "$data"
  reg="$data/secondmates.md"
  : > "$reg"
  export FM_HOME="$home" FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$data"
  export FM_SSH_BIN="$LAB/fakebin/fake-ssh" FM_LIVE_SSH_LOG="$4" FM_LIVE_SSH_SLEEP="$3"
  : > "$4"
  i=0
  while [ "$i" -lt "$count" ]; do
    corr=$(printf '%016x' "$i")
    task=$(printf 'rsm%02d' "$i")
    cat > "$state/pending-replies/$corr" <<EOF
schema=fm-pending-reply.v1
corr_id=$corr
task_id=$task
parent_status=$state/$task.status
phase=awaiting_report
created_epoch=1000
delivered_epoch=1001
turn_seen_busy=0
grace_secs=99999
EOF
    : >> "$state/$task.status"
    cat > "$state/$task.meta" <<EOF
window=remote:$task
endpoint_task_id=$task
worktree=/remote/$task
harness=claude
kind=secondmate
mode=secondmate
remote_host=hung
remote_root=/remote/root
remote_backend=herdr
remote_herdr_session=fm-remote
remote_target=fm-remote:w1:p1
home=/remote/$task-home
EOF
    printf -- '- %s - remote probe (host: hung; root: /remote/root; home: /remote/%s-home; scope: remote probes; projects: alpha; added 2026-11-12)\n' "$task" "$task" >> "$reg"
    i=$((i + 1))
  done
}

# stdout: serviced <TAB> cursor|ABSENT <TAB> elapsed
run_slow_budget() { # <budget> <count> <sleep>
  local budget=$1 count=$2 sleep_s=$3
  local state="$LAB/budget-$budget/state" sshlog="$LAB/budget-$budget-ssh.log" err="$LAB/budget-$budget.err"
  local start elapsed cursor serviced
  mkdir -p "$state"
  install_fake_ssh
  seed_remote "$state" "$count" "$sleep_s" "$sshlog"
  export FM_PENDING_REPLY_TICK_BUDGET="$budget" FM_PENDING_REPLY_OBSERVE_BUDGET=20
  start=$(date +%s)
  tick "$state" 2>"$err" || true
  elapsed=$(( $(date +%s) - start ))
  cursor=$(cursor_of "$state")
  serviced=$(sig_count "$state")
  log "budget=$budget records=$count sleep=${sleep_s}s elapsed=${elapsed}s serviced=$serviced cursor=${cursor:-<absent>} store=$(record_count "$state")"
  if [ -s "$err" ]; then
    log "budget=$budget stderr: $(tr '\n' ' ' < "$err" | cut -c1-400)"
  fi
  printf '%s\t%s\t%s\n' "$serviced" "${cursor:-ABSENT}" "$elapsed"
}

log "lab=$LAB"
log "bash=$(bash --version | head -1)"
log "library=$ROOT/bin/fm-pending-reply-lib.sh"
log "The watcher calls fm_pending_reply_tick on the parent state directory."

# --- 1. rotation -------------------------------------------------------------
log ""
log "=== scenario: budget 0 rotates one record per pass and a finished pass clears the cursor ==="
state="$LAB/rotate/state"
mkdir -p "$state"
seed_local "$state" 4 rot
export FM_PENDING_REPLY_TICK_BUDGET=0
unset FM_PENDING_REPLY_OBSERVE_BUDGET || true
before=$(record_count "$state")
tick "$state"
c1=$(cursor_of "$state")
tick "$state"
c2=$(cursor_of "$state")
export FM_PENDING_REPLY_TICK_BUDGET=600
tick "$state"
c3=$(cursor_of "$state")
export FM_PENDING_REPLY_TICK_BUDGET=0
tick "$state"
c4=$(cursor_of "$state")
after=$(record_count "$state")
log "cursors: first=$c1 second=$c2 after-complete=${c3:-<absent>} next=$c4 records=$before->$after"
if [ "$before" = 4 ] && [ "$after" = 4 ] \
  && [ "$c1" = 0000000000000000 ] && [ "$c2" = 0000000000000001 ] \
  && [ -z "$c3" ] && [ "$c4" = 0000000000000000 ]; then
  note_pass "budget 0 rotates, a finished pass clears the cursor, and no record is deleted"
else
  note_fail "rotation: first=$c1 second=$c2 after-complete=${c3:-<absent>} next=$c4 records=$before->$after"
fi

# --- 2. kill mid-record ------------------------------------------------------
log ""
log "=== scenario: a killed pass is not first again, and the record remains ==="
state="$LAB/kill/state"
mkdir -p "$state"
install_fake_ssh
sshlog="$LAB/kill-ssh.log"
seed_remote "$state" 3 30 "$sshlog"
export FM_PENDING_REPLY_TICK_BUDGET=60 FM_PENDING_REPLY_OBSERVE_BUDGET=20
before=$(record_count "$state")
(trap - EXIT INT TERM; fm_pending_reply_tick "$state") &
tpid=$!
deadline=$((SECONDS + 20))
while [ "$SECONDS" -lt "$deadline" ]; do
  if [ -s "$sshlog" ] && [ -n "$(cursor_of "$state")" ]; then
    break
  fi
  sleep 0.1
done
killed_cursor=$(cursor_of "$state")
kill -TERM -- "-$tpid" 2>/dev/null || kill -TERM "$tpid" 2>/dev/null || true
wait "$tpid" 2>/dev/null || true
pkill -TERM -f "$LAB/fakebin/fake-ssh" 2>/dev/null || true
sleep 0.3
pkill -KILL -f "$LAB/fakebin/fake-ssh" 2>/dev/null || true
export FM_LIVE_SSH_SLEEP=0 FM_PENDING_REPLY_TICK_BUDGET=0 FM_PENDING_REPLY_OBSERVE_BUDGET=5
: > "$sshlog"
tick "$state"
c_next=$(cursor_of "$state")
tick "$state"
c_third=$(cursor_of "$state")
tick "$state"
c_wrap=$(cursor_of "$state")
after=$(record_count "$state")
log "killed-cursor=${killed_cursor:-<absent>} next=${c_next:-<absent>} third=${c_third:-<absent>} wrap=${c_wrap:-<absent>} records=$before->$after"
if [ "$before" = 3 ] && [ "$after" = 3 ] \
  && [ "$killed_cursor" = 0000000000000000 ] \
  && [ "$c_next" = 0000000000000001 ] \
  && [ "$c_third" = 0000000000000002 ] \
  && [ "$c_wrap" = 0000000000000000 ]; then
  note_pass "a killed record stays on disk and is not first on the next pass"
else
  note_fail "kill resume: killed=${killed_cursor:-<absent>} next=${c_next:-<absent>} third=${c_third:-<absent>} wrap=${c_wrap:-<absent>} records=$before->$after"
fi

# --- 3. hung remote ----------------------------------------------------------
log ""
log "=== scenario: a hung remote observation cannot hold the tick ==="
install_fake_ssh
state="$LAB/hung2/state"
mkdir -p "$state"
sshlog="$LAB/hung2-ssh.log"
seed_remote "$state" 1 120 "$sshlog"
export FM_PENDING_REPLY_TICK_BUDGET=30 FM_PENDING_REPLY_OBSERVE_BUDGET=2
start=$(date +%s)
tick "$state"
elapsed=$(( $(date +%s) - start ))
starts=$(wc -l < "$sshlog" | tr -d ' ')
left=$(record_count "$state")
log "observe-budget=2 elapsed=${elapsed}s ssh-starts=$starts records=$left"
hung_ok=1
if [ "$left" != 1 ] || [ "$starts" -lt 1 ] || [ "$elapsed" -ge 15 ]; then
  hung_ok=0
  note_fail "2s observe budget: elapsed=${elapsed}s ssh-starts=$starts records=$left"
fi

state="$LAB/hung0/state"
mkdir -p "$state"
sshlog="$LAB/hung0-ssh.log"
seed_remote "$state" 1 120 "$sshlog"
export FM_PENDING_REPLY_OBSERVE_BUDGET=0
start=$(date +%s)
tick "$state"
elapsed=$(( $(date +%s) - start ))
starts=$(wc -l < "$sshlog" | tr -d ' ')
left=$(record_count "$state")
log "observe-budget=0 elapsed=${elapsed}s ssh-starts=$starts records=$left"
if [ "$left" != 1 ] || [ "$starts" -lt 1 ] || [ "$elapsed" -lt 10 ] || [ "$elapsed" -gt 45 ]; then
  hung_ok=0
  note_fail "zero observe budget: elapsed=${elapsed}s ssh-starts=$starts records=$left (fallback is 20s, hang is 120s)"
fi
if [ "$hung_ok" = 1 ]; then
  note_pass "a hung remote observe stops at 2s, and a zero budget uses the 20s fallback"
fi

# --- 4. leading-zero budgets -------------------------------------------------
log ""
log "=== scenario: a leading-zero tick budget still cuts the pass ==="
for b in 08 09 010 00; do
  if [ 8 -ge "$b" ]; then ge8=yes; else ge8=no; fi
  if [ 10 -ge "$b" ]; then ge10=yes; else ge10=no; fi
  log "bracket probe: [ 8 -ge $b ]=$ge8 [ 10 -ge $b ]=$ge10"
done

result=$(run_slow_budget 08 12 3)
serviced=${result%%$'\t'*}
rest=${result#*$'\t'}
cursor=${rest%%$'\t'*}
elapsed=${rest#*$'\t'}
if [ "$serviced" -lt 12 ] && [ "$cursor" != ABSENT ] && [ "$elapsed" -lt 25 ]; then
  note_pass "tick budget 08 cut the pass (serviced $serviced of 12 in ${elapsed}s, cursor $cursor)"
else
  note_fail "tick budget 08 serviced=$serviced cursor=$cursor elapsed=${elapsed}s of 12 records at 3s"
fi

result=$(run_slow_budget 010 20 1)
serviced=${result%%$'\t'*}
rest=${result#*$'\t'}
cursor=${rest%%$'\t'*}
elapsed=${rest#*$'\t'}
if [ "$serviced" -lt 20 ] && [ "$cursor" != ABSENT ] && [ "$elapsed" -lt 20 ]; then
  note_pass "tick budget 010 cut the pass (serviced $serviced of 20 in ${elapsed}s, cursor $cursor)"
else
  note_fail "tick budget 010 serviced=$serviced cursor=$cursor elapsed=${elapsed}s of 20 records at 1s"
fi

# --- 5. selection is outside the budget --------------------------------------
log ""
log "=== scenario: listing and selection do not spend the record budget ==="
unset FM_SSH_BIN FM_LIVE_SSH_SLEEP FM_LIVE_SSH_LOG || true
export FM_PENDING_REPLY_TICK_BUDGET=1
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
start=$(date +%s)
tick "$state"
control=$(( $(date +%s) - start ))
log "settled-only listing of $n records took ${control}s"
if [ "$control" -lt 2 ]; then
  note_fail "listing $n settled records took ${control}s, which is not longer than budget 1"
else
  seed_local "$state" 3 open3
  start=$(date +%s)
  tick "$state"
  elapsed=$(( $(date +%s) - start ))
  serviced=$(sig_count "$state")
  cursor=$(cursor_of "$state")
  left=$(record_count "$state")
  log "with 3 open records: elapsed=${elapsed}s serviced=$serviced cursor=${cursor:-<absent>} records=$left"
  if [ "$left" = $((n + 3)) ] && [ "$serviced" = 3 ] && [ -z "$cursor" ]; then
    note_pass "a ${control}s listing with budget 1 still serviced all 3 open records and deleted none"
  else
    note_fail "selection: listing ${control}s budget 1 serviced $serviced cursor=${cursor:-<absent>} records=$left"
  fi
fi

# --- 6. failed scan ----------------------------------------------------------
log ""
log "=== scenario: an unreadable status log is not cached as no reply ==="
home="$LAB/scan-home"
state="$home/state"
mkdir -p "$state"
export FM_HOME="$home" FM_PENDING_REPLY_NOW=5000 FM_PENDING_REPLY_GRACE_SECS=99999
corr=$(fm_pending_reply_create "$home" "$state" scan "please report")
fm_pending_reply_mark_delivered "$state" "$corr"
status="$state/scan.status"
printf 'done [corr=%sff]: longer token\n' "$corr" > "$status"
chmod 000 "$status"
rec=$(fm_pending_reply_path "$state" "$corr")
resolved_early=0
fm_pending_reply_try_resolve "$state" "$corr" && resolved_early=1
cached=$(fm_pending_reply_get "$rec" parent_status_scan_signature)
phase=$(fm_pending_reply_get "$rec" phase)
chmod 644 "$status"
printf 'done [corr=%s]: the report\n' "$corr" >> "$status"
retried=0
fm_pending_reply_try_resolve "$state" "$corr" && retried=1
phase2=$(fm_pending_reply_get "$rec" phase)
via=$(fm_pending_reply_get "$rec" resolved_via)
log "unreadable: resolved_early=$resolved_early cached=${cached:-<empty>} phase=$phase retry=$retried phase2=$phase2 via=$via"
if [ "$resolved_early" = 0 ] && [ -z "$cached" ] && [ "$phase" = awaiting_report ] \
  && [ "$retried" = 1 ] && [ "$phase2" = resolved ] && [ -n "$via" ]; then
  note_pass "a failed status scan is not cached, the retry resolves, and a longer token did not"
else
  note_fail "scan: early=$resolved_early cached=${cached:-<empty>} phase=$phase retry=$retried phase2=$phase2 via=$via"
fi

# --- 7. one-key decision -----------------------------------------------------
log ""
log "=== scenario: one-key lookup matches the whole-log fold, and a symlink records nothing ==="
home="$LAB/decision-home"
state="$home/state"
mkdir -p "$state"
export FM_HOME="$home"
logf="$state/hibit.status"
own=pending-reply-00000000000000aa
other=pending-reply-00000000000000bb
: > "$logf"
decision_ok=1
while IFS= read -r line; do
  printf '%s\n' "$line" >> "$logf"
  for key in "$own" "$other" default; do
    want=$(status_open_decisions "$logf" | awk -F '\t' -v k="$key" '$1 == k')
    got=$(fm_pending_reply_open_decision "$logf" "$key") || { decision_ok=0; log "lookup failed for $key after $line"; }
    if [ "$got" != "$want" ]; then
      decision_ok=0
      log "mismatch after '$line' key=$key lookup='$got' fold='$want'"
    fi
  done
done <<EOF
blocked [key=$own] [at=1790000000]: pending-reply-missed: task=hibit pending-reply-id=00000000000000aa request=one
blocked [key=$other]: pending-reply-delivery-unknown: task=hibit pending-reply-id=00000000000000bb request=two
blocked [key=$own]: an unrelated takeover of a reserved key
done: shipped
blocked [key=$own]: pending-reply-missed: after done
EOF

export FM_PENDING_REPLY_NOW=6000 FM_PENDING_REPLY_GRACE_SECS=0
: > "$home/real.status"
rm -f "$state/hibit.status"
ln -s "$home/real.status" "$state/hibit.status"
closing=$(fm_pending_reply_create "$home" "$state" hibit "close later")
closing_rec=$(fm_pending_reply_path "$state" "$closing")
fm_pending_reply_mark_delivered "$state" "$closing"
fm_pending_reply_set "$closing_rec" recovery_delivery_outcome failed
fm_pending_reply_set "$closing_rec" escalated_epoch 4800
fm_pending_reply_set "$closing_rec" phase resolved
payload=$(fm_pending_reply_escalation_payload "$closing_rec" recovery-delivery)
printf 'blocked [key=pending-reply-%s]: %s\n' "$closing" "$payload" >> "$home/real.status"
symlink_close=0
fm_pending_reply_close_escalation "$state" "$closing" && symlink_close=1
closed_epoch=$(fm_pending_reply_get "$closing_rec" escalation_closed_epoch)
retrying=$(fm_pending_reply_create "$home" "$state" hibit "escalate later")
retry_rec=$(fm_pending_reply_path "$state" "$retrying")
fm_pending_reply_mark_delivered "$state" "$retrying"
fm_pending_reply_set "$retry_rec" recovery_delivery_outcome failed
fm_pending_reply_set "$retry_rec" escalated_epoch 4800
fm_pending_reply_set "$retry_rec" phase recovery_failed
printf 'blocked [key=pending-reply-%s]: %s\n' "$retrying" "$(fm_pending_reply_escalation_payload "$retry_rec" recovery-delivery)" >> "$home/real.status"
symlink_escalate=0
fm_pending_reply_maybe_escalate "$state" "$retrying" && symlink_escalate=1
dupes=$(grep -cF "blocked [key=pending-reply-$retrying]" "$home/real.status" || true)
retry_phase=$(fm_pending_reply_get "$retry_rec" phase)
rm -f "$state/hibit.status"
mv "$home/real.status" "$state/hibit.status"
retry_close=0
fm_pending_reply_close_escalation "$state" "$closing" && retry_close=1
retry_closed=$(fm_pending_reply_get "$closing_rec" escalation_closed_epoch)
retry_escalate=0
fm_pending_reply_maybe_escalate "$state" "$retrying" && retry_escalate=1
final_phase=$(fm_pending_reply_get "$retry_rec" phase)
final_dupes=$(grep -cF "blocked [key=pending-reply-$retrying]" "$state/hibit.status" || true)
close_line=0
grep -Fq "resolved [key=pending-reply-$closing]" "$state/hibit.status" && close_line=1
log "symlink_close=$symlink_close closed_epoch=${closed_epoch:-<empty>} symlink_escalate=$symlink_escalate dupes=$dupes retry_phase=$retry_phase"
log "retry_close=$retry_close retry_closed=${retry_closed:-<empty>} retry_escalate=$retry_escalate final_phase=$final_phase final_dupes=$final_dupes close_line=$close_line decision_ok=$decision_ok"
if [ "$decision_ok" = 1 ] && [ "$symlink_close" = 0 ] && [ -z "$closed_epoch" ] \
  && [ "$symlink_escalate" = 0 ] && [ "$dupes" = 1 ] && [ "$retry_phase" = recovery_failed ] \
  && [ "$retry_close" = 1 ] && [ -n "$retry_closed" ] && [ "$close_line" = 1 ] \
  && [ "$retry_escalate" = 1 ] && [ "$final_phase" = escalated ] && [ "$final_dupes" = 1 ]; then
  note_pass "one-key lookup matches the fold; a symlink records nothing and the retry does"
else
  note_fail "decision lookup or symlink retry did not match the fold"
fi

log ""
log "failures=$FAILS"
CLEANUP_ARMED=1
exit "$FAILS"
