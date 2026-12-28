#!/usr/bin/env bash
# Concurrent staging must reserve distinct numbers until claim expiry.
set -u
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
TMP_ROOT=$(fm_test_tmproot fm-remote-job-claim-retention)
trap 'rm -rf -- "$TMP_ROOT"' EXIT
export FM_REMOTE_JOB_STATE_ROOT="$TMP_ROOT/state"
. "$ROOT/bin/fm-remote-job-lib.sh"

mkdir -p "$TMP_ROOT/account"
fm_remote_job_prepare_state "$TMP_ROOT/account" || fail "$FM_REMOTE_JOB_ERROR"
for name in 0 notes 1x .private 1 00 01; do
  mkdir "$FM_REMOTE_JOB_SEQ_CLAIMS/$name"
  fm_touch_epoch 946684800 "$FM_REMOTE_JOB_SEQ_CLAIMS/$name"
done
mkdir "$FM_REMOTE_JOB_SEQ_CLAIMS/2"
# Pin the sweep clock so claims can sit on either side of the whole-second
# cutoff without racing a real second boundary.
NOW=$(command date +%s)
date() {
  if [ "$*" = '+%s' ]; then printf '%s\n' "$NOW"; else command date "$@"; fi
}
touch_frac() { # <epoch> <fraction> <path>
  local stamp
  stamp=$(TZ=UTC0 command date -d "@$1" +%Y-%m-%dT%H:%M:%S 2>/dev/null) \
    || stamp=$(TZ=UTC0 command date -r "$1" +%Y-%m-%dT%H:%M:%S 2>/dev/null) \
    || fail "touch_frac: date(1) accepted neither -d @<epoch> nor -r <epoch>"
  touch -d "$stamp.$2Z" "$3" || fail "touch_frac: touch -d $stamp.$2Z failed"
}
CUTOFF=$((NOW - FM_REMOTE_JOB_SEQ_CLAIM_REAP_SECONDS))
for spec in 3:$CUTOFF:0 4:$CUTOFF:5 5:$((CUTOFF + 1)):0 6:$((CUTOFF + 1)):5; do
  IFS=: read -r name epoch frac <<< "$spec"
  mkdir "$FM_REMOTE_JOB_SEQ_CLAIMS/$name"
  touch_frac "$epoch" "$frac" "$FM_REMOTE_JOB_SEQ_CLAIMS/$name"
done
fm_remote_job_reap_stale "$TMP_ROOT/account" || fail "claim sweep failed"
for name in 0 notes 1x .private 2 5 6; do
  assert_present "$FM_REMOTE_JOB_SEQ_CLAIMS/$name" "ineligible or fresh claim $name was reaped"
done
for name in 1 00 01 3 4; do
  assert_absent "$FM_REMOTE_JOB_SEQ_CLAIMS/$name" "expired eligible claim $name survived"
done
pass "claim sweep preserves numeric-name eligibility and whole-second expiry"

check_staged_claims() (
  local mode=$1 i pid expected
  local -a pids=()
  FM_REMOTE_JOB_STATE="$TMP_ROOT/$mode"
  FM_REMOTE_JOB_SEQ_CLAIMS="$FM_REMOTE_JOB_STATE/.seq-claims"
  mkdir -p "$FM_REMOTE_JOB_SEQ_CLAIMS" || exit 1
  cd "$FM_REMOTE_JOB_STATE" || exit 1
  if [ "$mode" = false-success ]; then
    # Model a utility reporting success to every contender for directory 1.
    mkdir() {
      if [ "$*" = "$FM_REMOTE_JOB_SEQ_CLAIMS/1" ]; then
        command mkdir -p "$@"
      else
        command mkdir "$@"
      fi
    }
    # Keep the allocation hint at zero so even late arrivals contend.
    fm_remote_job_advance_seq_hint() { :; }
  fi
  mkdir stage-{1..20} || exit 1
  for i in {1..20}; do
    fm_remote_job_next_seq "stage-$i" "job-$i" > "out-$i" &
    pids+=("$!")
  done
  for pid in "${pids[@]}"; do wait "$pid" || exit 1; done
  expected=$(printf '%s\n' {1..20})
  assert_equals "$expected" "$(sort -n out-*)" "$mode returned sequence numbers"
  assert_equals "$expected" "$(sort -n job-*/seq)" "$mode published sequence numbers"
  set -- .seq-claims/*
  assert_equals 20 "$#" "$mode retained unexpected claim entries"
  for i in {1..20}; do
    [ -d ".seq-claims/$i" ] || fail "$mode missing claim $i"
    cmp -s "out-$i" "job-$i/seq" || fail "$mode job $i published the wrong number"
  done
)
for mode in native false-success; do
  check_staged_claims "$mode" || fail "$mode concurrent staging failed"
  pass "$mode concurrent staging reserved distinct sequence numbers"
done
