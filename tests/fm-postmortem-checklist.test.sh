#!/usr/bin/env bash
# Behavior tests for bin/fm-postmortem-checklist.sh: the overnight
# postmortem receipt checklist. One row per configured machine (default
# local; multi-host tests configure neutral names host-a, host-b, host-c,
# local); a row closes only when its artifact receipt verifies (path
# exists and its sha256 matches the recorded hash); unclosed rows stay
# open and are named, never silently absent.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

CHECKLIST="$ROOT/bin/fm-postmortem-checklist.sh"
TMP_ROOT=$(fm_test_tmproot fm-postmortem-checklist-tests)
NIGHT=2026-11-24

make_home() {  # <name> -> prints the home dir
  local dir="$TMP_ROOT/$1"
  mkdir -p "$dir/state" "$dir/artifacts" "$dir/config"
  printf 'host-a\nhost-b\nhost-c\nlocal\n' > "$dir/config/postmortem-machines"
  printf '%s\n' "$dir"
}

checklist() {  # <home> <args...>
  local home=$1
  shift
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" bash "$CHECKLIST" "$@"
}

sha_of() {  # <file>
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{print $1}'
  else
    sha256sum "$1" | awk '{print $1}'
  fi
}

seed_artifact() {  # <home> <machine> -> prints the artifact path
  local path="$1/artifacts/$2.md"
  printf '%s overnight postmortem\n' "$2" > "$path"
  printf '%s\n' "$path"
}

install_clock() {
  local h=$1
  export POSTMORTEM_REAL_DATE
  POSTMORTEM_REAL_DATE=$(command -v date)
  mkdir -p "$h/fakebin"
  cat > "$h/fakebin/date" <<'SH'
#!/bin/bash
case "$*" in
  +%s) printf '%s\n' "$POSTMORTEM_TEST_EPOCH" ;;
  +%F) python3 -c 'import datetime, os; print(datetime.datetime.fromtimestamp(int(os.environ["POSTMORTEM_TEST_EPOCH"])).date())' ;;
  *) exec "$POSTMORTEM_REAL_DATE" "$@" ;;
esac
SH
  chmod +x "$h/fakebin/date"
  export PATH="$h/fakebin:$PATH" POSTMORTEM_TEST_EPOCH
}

inbox_receipt() {
  local h=$1 epoch=$2 suffix=$3 directory=$4 machine=$5 path=$6 hash=$7
  mkdir -p "$h/state/inbox/$directory"
  printf 'id=%s-%s\n--\npostmortem-receipt\t%s\t%s\t%s\t%s\n' \
    "$epoch" "$suffix" "$NIGHT" "$machine" "$path" "$hash" > "$h/state/inbox/$directory/$epoch-$suffix.note"
}

test_missing_machine_is_named_open_and_bad_hash_stays_open() {
  local h out rc artifact
  h=$(make_home missing)
  out=$(checklist "$h" start --night "$NIGHT") || fail "start failed: $out"
  assert_contains "$out" "night=$NIGHT" "start did not name the night"
  # Re-starting the same night is idempotent.
  checklist "$h" start --night "$NIGHT" >/dev/null || fail "second start failed"
  assert_equals 1 "$(grep -c "opened" "$h/state/postmortem-checklist.tsv")" "a second start duplicated the checklist"

  artifact=$(seed_artifact "$h" host-a)
  out=$(checklist "$h" receipt --machine host-a --path "$artifact" --hash "$(sha_of "$artifact")" --night "$NIGHT") \
    || fail "the host-a receipt failed: $out"
  assert_contains "$out" $'host-a\tclosed\t' "a verified receipt did not close its row: $out"
  artifact=$(seed_artifact "$h" local)
  checklist "$h" receipt --machine local --path "$artifact" --hash "$(sha_of "$artifact")" --night "$NIGHT" >/dev/null \
    || fail "the local receipt failed"
  # host-b's artifact is present but its recorded hash is wrong.
  artifact=$(seed_artifact "$h" host-b)
  out=$(checklist "$h" receipt --machine host-b --path "$artifact" \
    --hash 0000000000000000000000000000000000000000000000000000000000000000 --night "$NIGHT") \
    || fail "the host-b receipt failed: $out"
  assert_contains "$out" $'host-b\topen\tartifact hash mismatch' "a bad hash did not stay open at receipt time: $out"
  # host-c records no receipt at all.

  set +e
  out=$(checklist "$h" check --night "$NIGHT")
  rc=$?
  set -e
  [ "$rc" -eq 1 ] || fail "check should exit 1 while any row is open (rc=$rc): $out"
  assert_contains "$out" $'host-a\tclosed\t' "the verified host-a row did not close: $out"
  assert_contains "$out" $'local\tclosed\t' "the verified local row did not close: $out"
  assert_contains "$out" $'host-b\topen\tartifact hash mismatch' "the bad-hash host-b row closed: $out"
  assert_contains "$out" $'host-c\topen\tno artifact receipt recorded' "the missing machine was silently absent: $out"

  out=$(checklist "$h" open --night "$NIGHT") || fail "open failed: $out"
  assert_contains "$out" "host-c" "open did not name the missing machine: $out"
  assert_contains "$out" "host-b" "open did not name the bad-hash machine: $out"
  assert_not_contains "$out" "host-a" "open listed a closed machine: $out"
  assert_not_contains "$out" "local" "open listed the closed local home: $out"
  pass "a missing machine is named open and a present artifact with a bad hash stays open"
}

test_all_closed_check_passes_and_missing_artifact_stays_open() {
  local h out rc artifact machine
  h=$(make_home closed)
  checklist "$h" start --night "$NIGHT" >/dev/null || fail "start failed"
  for machine in host-a host-b host-c local; do
    artifact=$(seed_artifact "$h" "$machine")
    checklist "$h" receipt --machine "$machine" --path "$artifact" --hash "$(sha_of "$artifact")" --night "$NIGHT" >/dev/null \
      || fail "the $machine receipt failed"
  done
  out=$(checklist "$h" check --night "$NIGHT") || fail "check should exit 0 when every row is closed: $out"
  assert_not_contains "$out" "open" "a fully closed checklist still reported an open row: $out"
  out=$(checklist "$h" open --night "$NIGHT") || fail "open failed on a closed checklist: $out"
  assert_equals "" "$out" "open printed rows for a fully closed checklist"

  # An artifact that disappears after its receipt reopens its row.
  rm "$h/artifacts/host-c.md"
  set +e
  out=$(checklist "$h" check --night "$NIGHT")
  rc=$?
  set -e
  [ "$rc" -eq 1 ] || fail "check should reopen a row whose artifact vanished (rc=$rc): $out"
  assert_contains "$out" $'host-c\topen\tartifact missing at recorded path' "a missing artifact did not reopen its row: $out"

  # An artifact changed after its receipt also reopens its row.
  artifact=$(seed_artifact "$h" host-c)
  checklist "$h" receipt --machine host-c --path "$artifact" --hash "$(sha_of "$artifact")" --night "$NIGHT" >/dev/null \
    || fail "the replacement host-c receipt failed"
  printf 'tampered\n' >> "$artifact"
  out=$(checklist "$h" open --night "$NIGHT") || fail "open failed after tampering: $out"
  assert_contains "$out" $'host-c\topen\tartifact hash mismatch' "a changed artifact did not reopen its row: $out"
  pass "check passes only when every row verifies, and missing or changed artifacts reopen their rows"
}

test_unknown_night_and_bad_input_are_refused() {
  local h out rc artifact machine
  h=$(make_home refused)
  set +e
  out=$(checklist "$h" check --night "$NIGHT" 2>&1)
  rc=$?
  set -e
  [ "$rc" -eq 2 ] || fail "check on an unopened night should exit 2 (rc=$rc): $out"
  assert_contains "$out" "no postmortem checklist for night $NIGHT" "an unopened night was not reported: $out"
  set +e
  out=$(checklist "$h" open --night "$NIGHT" 2>&1)
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fail "open on an unopened night should name missing machines (rc=$rc): $out"
  for machine in host-a host-b host-c local; do
    assert_contains "$out" "$machine" "unopened checklist hid $machine"
  done

  checklist "$h" start --night "$NIGHT" >/dev/null || fail "start failed"
  artifact=$(seed_artifact "$h" host-a)
  set +e
  out=$(checklist "$h" receipt --machine mainframe --path "$artifact" --hash "$(sha_of "$artifact")" --night "$NIGHT" 2>&1)
  rc=$?
  set -e
  [ "$rc" -eq 2 ] || fail "an unknown machine should be refused (rc=$rc): $out"
  set +e
  out=$(checklist "$h" receipt --machine host-a --path "$artifact" --hash deadbeef --night "$NIGHT" 2>&1)
  rc=$?
  set -e
  [ "$rc" -eq 2 ] || fail "a malformed hash should be refused (rc=$rc): $out"
  set +e
  out=$(checklist "$h" receipt --machine host-a --path "$artifact" --hash "$(sha_of "$artifact")" --night 24-11-2026 2>&1)
  rc=$?
  set -e
  [ "$rc" -eq 2 ] || fail "a malformed night should be refused (rc=$rc): $out"
  # None of the refused receipts was recorded: host-a is still open.
  out=$(checklist "$h" open --night "$NIGHT") || fail "open failed: $out"
  assert_contains "$out" $'host-a\topen\tno artifact receipt recorded' "a refused receipt was recorded anyway: $out"
  pass "an unopened night and malformed receipt input are refused without recording anything"
}

test_receipt_before_start_still_opens_the_night() {
  local h out artifact
  h=$(make_home early-receipt)
  artifact=$(seed_artifact "$h" host-b)
  checklist "$h" receipt --machine host-b --path "$artifact" --hash "$(sha_of "$artifact")" --night "$NIGHT" >/dev/null \
    || fail "an early receipt failed"
  out=$(checklist "$h" open --night "$NIGHT") || fail "open failed for an early-receipt night: $out"
  assert_contains "$out" $'host-a\topen\tno artifact receipt recorded' "an early receipt did not open the other rows: $out"
  assert_not_contains "$out" "host-b" "the early verified receipt did not close its row: $out"
  pass "a receipt recorded before start still opens the night with the other machines named open"
}

test_relative_receipts_survive_a_different_working_directory() {
  local h artifact hash out
  h=$(make_home relative)
  artifact=$(seed_artifact "$h" host-a)
  hash=$(sha_of "$artifact")
  (cd "$h" && checklist "$h" receipt --machine host-a --path artifacts/host-a.md --hash "$hash" --night "$NIGHT") >/dev/null \
    || fail "relative receipt failed"
  out=$(cd "$TMP_ROOT" && checklist "$h" check --night "$NIGHT") || :
  assert_contains "$out" $'host-a\tclosed\t' "changing directories reopened the artifact: $out"
  pass "relative receipts identify the same artifact from another directory"
}

test_unavailable_or_failed_hashing_keeps_every_machine_open() {
  local h machine artifact fakebin tool out rc
  h=$(make_home no-hash)
  for machine in host-a host-b host-c local; do
    artifact=$(seed_artifact "$h" "$machine")
    checklist "$h" receipt --machine "$machine" --path "$artifact" --hash "$(sha_of "$artifact")" --night "$NIGHT" >/dev/null \
      || fail "could not record $machine"
  done
  fakebin="$h/fakebin"
  mkdir -p "$fakebin"
  for tool in bash dirname awk cut tr date mkdir sed python3; do
    ln -s "$(command -v "$tool")" "$fakebin/$tool"
  done
  if out=$(PATH="$fakebin" checklist "$h" check --night "$NIGHT"); then
    rc=0
  else
    rc=$?
  fi
  assert_equals 1 "$rc" "missing SHA tools reported a complete checklist"
  for machine in host-a host-b host-c local; do
    assert_contains "$out" "$machine"$'\topen\tartifact hash verification failed' "hash failure hid $machine: $out"
  done
  out=$(PATH="$fakebin" checklist "$h" open --night "$NIGHT") || fail "open failed without SHA tools"
  for machine in host-a host-b host-c local; do
    assert_contains "$out" "$machine" "open hid unverified $machine"
  done
  cat > "$fakebin/shasum" <<'SH'
#!/bin/bash
printf '%064d  artifact\n' 0
exit 1
SH
  chmod +x "$fakebin/shasum"
  out=$(PATH="$fakebin" checklist "$h" receipt --machine host-a --path "$h/artifacts/host-a.md" \
    --hash 0000000000000000000000000000000000000000000000000000000000000000 --night "$NIGHT") || fail "receipt failed"
  assert_contains "$out" $'host-a\topen\tartifact hash verification failed' "a failed SHA command closed the row"
  pass "missing or failing SHA tools keep every affected machine named and open"
}

test_collection_creates_each_due_morning_and_reads_inbox_receipts() {
  local h out machine artifact hash since now rc old_path
  old_path=$PATH
  h=$(make_home collection)
  install_clock "$h"
  since=$(python3 -c 'import datetime as d; print(int(d.datetime(2026,11,22,20).timestamp()))')
  now=$(python3 -c 'import datetime as d; print(int(d.datetime(2026,11,24,7,45).timestamp()))')
  POSTMORTEM_TEST_EPOCH=$((now - 1))
  artifact=$(seed_artifact "$h" host-a)
  hash=$(sha_of "$artifact")
  inbox_receipt "$h" "$POSTMORTEM_TEST_EPOCH" host-a handled host-a "$artifact" "$hash"
  out=$(checklist "$h" collect --since "$since") || fail "early collection failed"
  assert_not_contains "$out" '2026-11-24:' "collection opened a morning before the morning cutoff"
  if checklist "$h" check --night "$NIGHT" >/dev/null 2>&1; then rc=0; else rc=$?; fi
  assert_equals 2 "$rc" "early collection created a future checklist"
  POSTMORTEM_TEST_EPOCH=$now
  out=$(checklist "$h" collect --since "$since") || fail "collection failed: $out"
  for machine in host-a host-b host-c local; do
    assert_contains "$out" "$machine"$'\topen\t2026-11-23: no artifact receipt recorded' "first morning hid $machine"
  done
  assert_contains "$out" $'host-c\topen\t2026-11-24: no artifact receipt recorded' "the morning cutoff hid a missing machine"
  assert_not_contains "$out" $'host-a\topen\t2026-11-24:' "handled inbox receipt was ignored"
  out=$(checklist "$h" open --night 2026-11-24) || fail "open failed"
  assert_not_contains "$out" $'host-a\topen' "open disagreed with collection about receipt"
  if out=$(checklist "$h" collect --until "$now" 2>&1); then rc=0; else rc=$?; fi
  assert_equals 2 "$rc" "collection accepted a historical clock override"
  export PATH="$old_path"
  unset POSTMORTEM_REAL_DATE POSTMORTEM_TEST_EPOCH
  pass "collection creates every due morning and consumes durable inbox receipts"
}

test_open_machines_survive_new_away_windows_and_later_mornings() {
  local h out artifact machine since old_path
  old_path=$PATH
  h=$(make_home retained)
  install_clock "$h"
  POSTMORTEM_TEST_EPOCH=$(python3 -c 'import datetime as d; print(int(d.datetime(2026,11,24,8).timestamp()))')
  for machine in host-a host-b local; do
    artifact=$(seed_artifact "$h" "$machine")
    checklist "$h" receipt --machine "$machine" --path "$artifact" --hash "$(sha_of "$artifact")" >/dev/null || fail "could not record $machine"
  done
  out=$(checklist "$h" collect) || fail "first return failed"
  assert_contains "$out" $'host-c\topen\t2026-11-24:' "first return hid the missing machine"
  since=$(python3 -c 'import datetime as d; print(int(d.datetime(2026,11,24,8,30).timestamp()))')
  POSTMORTEM_TEST_EPOCH=$((since + 1800))
  out=$(checklist "$h" collect --since "$since") || fail "second return failed"
  assert_contains "$out" $'host-c\topen\t2026-11-24:' "new away window hid an open machine"
  assert_equals 1 "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" "second return duplicated or reopened rows"
  POSTMORTEM_TEST_EPOCH=$(python3 -c 'import datetime as d; print(int(d.datetime(2026,11,25,9).timestamp()))')
  since=$((POSTMORTEM_TEST_EPOCH - 1800))
  out=$(checklist "$h" collect --since "$since") || fail "next morning failed"
  assert_contains "$out" $'host-c\topen\t2026-11-24:' "next morning hid an unresolved checklist"
  assert_contains "$out" $'host-a\topen\t2026-11-25:' "late away entry hid the current morning"
  artifact=$(seed_artifact "$h" host-c)
  checklist "$h" receipt --machine host-c --path "$artifact" --hash "$(sha_of "$artifact")" --night "$NIGHT" >/dev/null || fail "could not close old row"
  out=$(checklist "$h" collect --since "$since") || fail "collection after closure failed"
  assert_not_contains "$out" '2026-11-24:' "verified old checklist stayed open"
  export PATH="$old_path"
  unset POSTMORTEM_REAL_DATE POSTMORTEM_TEST_EPOCH
  pass "unresolved machines remain visible across away windows and mornings until verified"
}

test_receipt_conflicts_do_not_depend_on_scan_order() {
  local case_name h out artifact hash bad epoch rc receipt_hash base_path
  base_path=$PATH
  epoch=$(python3 -c 'import datetime as d; print(int(d.datetime(2026,11,24,8).timestamp()))')
  bad=0000000000000000000000000000000000000000000000000000000000000000
  for case_name in pending-za pending-az handled-good handled-bad ledger-good ledger-bad path; do
    h=$(make_home "conflict-$case_name")
    install_clock "$h"
    POSTMORTEM_TEST_EPOCH=$epoch
    artifact=$(seed_artifact "$h" host-a)
    hash=$(sha_of "$artifact")
    checklist "$h" start >/dev/null || fail "could not start checklist"
    case "$case_name" in
      pending-az)
        inbox_receipt "$h" "$epoch" a '' host-a "$artifact" "$hash"
        inbox_receipt "$h" "$epoch" z '' host-a "$artifact" "$bad" ;;
      pending-za)
        inbox_receipt "$h" "$epoch" z '' host-a "$artifact" "$hash"
        inbox_receipt "$h" "$epoch" a '' host-a "$artifact" "$bad" ;;
      handled-good)
        inbox_receipt "$h" "$epoch" good handled host-a "$artifact" "$hash"
        inbox_receipt "$h" "$epoch" bad '' host-a "$artifact" "$bad" ;;
      handled-bad)
        inbox_receipt "$h" "$epoch" good '' host-a "$artifact" "$hash"
        inbox_receipt "$h" "$epoch" bad handled host-a "$artifact" "$bad" ;;
      ledger-good)
        checklist "$h" receipt --machine host-a --path "$artifact" --hash "$hash" >/dev/null || fail "ledger receipt failed"
        inbox_receipt "$h" "$epoch" bad '' host-a "$artifact" "$bad" ;;
      ledger-bad)
        checklist "$h" receipt --machine host-a --path "$artifact" --hash "$bad" >/dev/null || fail "ledger receipt failed"
        inbox_receipt "$h" "$epoch" good '' host-a "$artifact" "$hash" ;;
      path)
        cp "$artifact" "$h/artifacts/other.md"
        inbox_receipt "$h" "$epoch" first '' host-a "$artifact" "$hash"
        inbox_receipt "$h" "$epoch" second '' host-a "$h/artifacts/other.md" "$hash" ;;
    esac
    if out=$(checklist "$h" check); then rc=0; else rc=$?; fi
    assert_equals 1 "$rc" "$case_name conflict reported complete"
    assert_contains "$out" $'host-a\topen\tartifact receipt could not be verified' "$case_name selected a receipt by scan order"
    out=$(checklist "$h" open) || fail "open failed"
    assert_contains "$out" $'host-a\topen\t' "$case_name hid the conflicting machine"
    receipt_hash=$hash
    [ "$case_name" != ledger-bad ] || receipt_hash=$bad
    out=$(checklist "$h" receipt --machine host-a --path "$artifact" --hash "$receipt_hash") || fail "receipt failed"
    assert_contains "$out" $'host-a\topen\t' "$case_name receipt ignored tied inbox evidence"
    out=$(checklist "$h" collect) || fail "collection failed"
    assert_contains "$out" $'host-a\topen\t2026-11-24:' "$case_name collection hid the conflict"
    POSTMORTEM_TEST_EPOCH=$((epoch + 1))
    out=$(checklist "$h" receipt --machine host-a --path "$artifact" --hash "$hash") || fail "newer receipt failed"
    assert_contains "$out" $'host-a\tclosed\t' "$case_name did not accept a strictly newer receipt"
    export PATH="$base_path"
  done
  unset POSTMORTEM_REAL_DATE POSTMORTEM_TEST_EPOCH
  pass "conflicting receipts stay open across filename orders, inbox locations, and ledger boundaries"
}

test_identical_ties_and_ordered_ledger_receipts_verify() {
  local h artifact hash out old_path
  old_path=$PATH
  h=$(make_home identical)
  install_clock "$h"
  POSTMORTEM_TEST_EPOCH=$(python3 -c 'import datetime as d; print(int(d.datetime(2026,11,24,8).timestamp()))')
  artifact=$(seed_artifact "$h" host-a)
  hash=$(sha_of "$artifact")
  checklist "$h" receipt --machine host-a --path "$artifact" --hash "$(printf '%064d' 0)" >/dev/null || fail "first ledger receipt failed"
  out=$(checklist "$h" receipt --machine host-a --path "$artifact" --hash "$hash") || fail "replacement receipt failed"
  assert_contains "$out" $'host-a\tclosed\t' "known ledger order was treated as ambiguous"
  inbox_receipt "$h" "$POSTMORTEM_TEST_EPOCH" a '' host-a "$artifact" "$hash"
  inbox_receipt "$h" "$POSTMORTEM_TEST_EPOCH" z handled host-a "$artifact" "$(printf '%s' "$hash" | tr 'a-f' 'A-F')"
  out=$(checklist "$h" open) || fail "open failed"
  assert_not_contains "$out" host-a "identical receipts were treated as conflicting"
  export PATH="$old_path"
  unset POSTMORTEM_REAL_DATE POSTMORTEM_TEST_EPOCH
  pass "identical receipt ties and known ledger order retain the successful path"
}

test_calendar_dates_are_validated_and_invalid_history_is_isolated() {
  local h artifact hash invalid action out rc before old_path
  old_path=$PATH
  h=$(make_home calendar)
  install_clock "$h"
  POSTMORTEM_TEST_EPOCH=$(python3 -c 'import datetime as d; print(int(d.datetime(2026,11,24,8).timestamp()))')
  artifact=$(seed_artifact "$h" host-a)
  hash=$(sha_of "$artifact")
  checklist "$h" receipt --machine host-a --path "$artifact" --hash "$hash" >/dev/null || fail "valid receipt failed"
  before=$(cat "$h/state/postmortem-checklist.tsv")
  for invalid in 2026-11-31 2026-02-29 1900-02-29 0000-01-01 2026-00-01 2026-01-00 2026-13-01; do
    for action in start receipt check open; do
      if [ "$action" = receipt ]; then
        if out=$(checklist "$h" receipt --machine host-a --path "$artifact" --hash "$hash" --night "$invalid" 2>&1); then rc=0; else rc=$?; fi
      else
        if out=$(checklist "$h" "$action" --night "$invalid" 2>&1); then rc=0; else rc=$?; fi
      fi
      assert_equals 2 "$rc" "$action accepted invalid calendar date $invalid: $out"
    done
  done
  assert_equals "$before" "$(cat "$h/state/postmortem-checklist.tsv")" "invalid input changed the ledger"
  for valid in 2000-02-29 2024-02-29 2026-11-30; do
    checklist "$h" start --night "$valid" >/dev/null || fail "Gregorian date $valid was refused"
  done
  printf '2026-11-31\t-\topened\t\t\t%s\n2026-02-29\thost-a\treceipt\t%s\t%s\t%s\n' \
    "$POSTMORTEM_TEST_EPOCH" "$artifact" "$hash" "$POSTMORTEM_TEST_EPOCH" >> "$h/state/postmortem-checklist.tsv"
  out=$(checklist "$h" collect) || fail "invalid legacy dates stopped collection: $out"
  assert_contains "$out" $'host-c\topen\t2026-11-24:' "invalid history hid a valid morning"
  assert_not_contains "$out" $'host-a\topen\t2026-11-24:' "invalid history lost a valid receipt"
  assert_not_contains "$out" '2026-11-31:' "invalid legacy morning was collected"
  assert_not_contains "$out" '2026-02-29:' "invalid legacy receipt was collected"
  export PATH="$old_path"
  unset POSTMORTEM_REAL_DATE POSTMORTEM_TEST_EPOCH
  pass "Gregorian input validation rejects impossible dates and isolates invalid legacy rows"
}

test_receipt_inputs_are_read_once_per_command() {
  local h night machine artifact hash epoch directory out action old_path
  old_path=$PATH
  h=$(make_home reads)
  install_clock "$h"
  epoch=$(python3 -c 'import datetime as d; print(int(d.datetime(2026,11,24,8).timestamp()))')
  POSTMORTEM_TEST_EPOCH=$epoch
  for night in 2026-11-22 2026-11-23 2026-11-24; do
    checklist "$h" start --night "$night" >/dev/null || fail "could not start $night"
    NIGHT=$night
    for machine in host-a host-b host-c local; do
      [ "$night/$machine" != 2026-11-22/host-c ] || continue
      artifact="$h/artifacts/$night-$machine.md"
      printf '%s %s postmortem\n' "$night" "$machine" > "$artifact"
      hash=$(sha_of "$artifact")
      [ "$night/$machine" != 2026-11-23/host-b ] || hash=$(printf '%064d' 0)
      directory=''
      [ "$machine" != local ] || directory=handled
      inbox_receipt "$h" "$epoch" "$night-$machine" "$directory" "$machine" "$artifact" "$hash"
    done
  done
  NIGHT=2026-11-24
  printf 'id=%s-noise\n--\nordinary inbox note\n' "$epoch" > "$h/state/inbox/$epoch-noise.note"
  export POSTMORTEM_READ_HOME="$h" POSTMORTEM_READ_LOG="$h/reads.log" POSTMORTEM_REAL_AWK POSTMORTEM_REAL_PYTHON
  POSTMORTEM_REAL_AWK=$(command -v awk)
  POSTMORTEM_REAL_PYTHON=$(command -v python3)
  cat > "$h/fakebin/awk" <<'SH'
#!/bin/bash
for arg in "$@"; do
  case "$arg" in
    "$POSTMORTEM_READ_HOME"/state/inbox/*.note|"$POSTMORTEM_READ_HOME"/state/postmortem-checklist.tsv)
      printf '%s\n' "$arg" >> "$POSTMORTEM_READ_LOG" ;;
  esac
done
exec "$POSTMORTEM_REAL_AWK" "$@"
SH
  cat > "$h/fakebin/python3" <<'SH'
#!/bin/bash
exec "$POSTMORTEM_REAL_PYTHON" -c '
import os, sys
log = open(os.environ["POSTMORTEM_READ_LOG"], "a")
home = os.environ["POSTMORTEM_READ_HOME"]
def record(event, args):
    if event == "open" and isinstance(args[0], str) and (args[1] == "r" or (args[1] is None and isinstance(args[2], int) and (args[2] & os.O_ACCMODE) == os.O_RDONLY)):
        path = args[0]
        if path == home + "/state/postmortem-checklist.tsv" or ("/" not in path and path.endswith(".note")):
            log.write(path + "\n")
            log.flush()
sys.addaudithook(record)
if sys.argv[1] == "-":
    code = sys.stdin.read()
    sys.argv = sys.argv[1:]
else:
    assert sys.argv[1] == "-c"
    code = sys.argv[2]
    sys.argv = ["-c", *sys.argv[3:]]
exec(compile(code, "<receipt-read-probe>", "exec"))
' "$@"
SH
  chmod +x "$h/fakebin/awk" "$h/fakebin/python3"
  for action in check open receipt collect; do
    : > "$POSTMORTEM_READ_LOG"
    if [ "$action" = receipt ]; then
      artifact="$h/artifacts/2026-11-24-host-a.md"
      hash=$(sha_of "$artifact")
      out=$(checklist "$h" receipt --machine host-a --path "$artifact" --hash "$hash") || fail "receipt failed: $out"
      assert_contains "$out" $'host-a\tclosed\t' "new receipt was absent from the invocation snapshot"
    else
      out=$(checklist "$h" "$action") || fail "$action failed: $out"
      case "$action" in
        check) assert_contains "$out" $'host-a\tclosed\t' "current morning did not verify" ;;
        open) assert_equals '' "$out" "closed current morning was reopened" ;;
        collect)
          assert_contains "$out" $'host-c\topen\t2026-11-22: no artifact receipt recorded' "snapshot skipped the missing machine"
          assert_contains "$out" $'host-b\topen\t2026-11-23: artifact hash mismatch' "snapshot skipped the bad hash"
          assert_equals 2 "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" "snapshot lost or duplicated historical rows" ;;
      esac
    fi
    if ! "$POSTMORTEM_REAL_PYTHON" - "$h" "$POSTMORTEM_READ_LOG" <<'PYCHECK'
import collections
import sys
from pathlib import Path

home, log = map(Path, sys.argv[1:])
notes = {path.name for path in (home / "state/inbox").glob("*.note")} | {path.name for path in (home / "state/inbox/handled").glob("*.note")}
assert len(notes) == 12
expected = notes | {str(home / "state/postmortem-checklist.tsv")}
reads = collections.Counter(log.read_text().splitlines())
assert set(reads) == expected, (set(reads), expected)
assert all(reads[path] == 1 for path in expected), reads
PYCHECK
    then
      fail "$action re-read or skipped receipt inputs"
    fi
  done
  export PATH="$old_path"
  unset POSTMORTEM_REAL_DATE POSTMORTEM_TEST_EPOCH POSTMORTEM_READ_HOME POSTMORTEM_READ_LOG POSTMORTEM_REAL_AWK POSTMORTEM_REAL_PYTHON
  pass "each command reads every ledger and inbox input once while preserving historical verification"
}

test_acknowledgement_during_receipt_read_preserves_other_rows() {
  local action h artifact hash machine out rc base_path
  base_path=$PATH
  for action in check open receipt collect; do
    h=$(make_home "ack-$action")
    install_clock "$h"
    POSTMORTEM_TEST_EPOCH=$(python3 -c 'import datetime as d; print(int(d.datetime(2026,11,24,8).timestamp()))')
    checklist "$h" start >/dev/null || fail "could not start checklist"
    for machine in host-a host-b host-c local; do
      artifact=$(seed_artifact "$h" "$machine")
      hash=$(sha_of "$artifact")
      [ "$machine" != host-b ] || hash=$(printf '%064d' 0)
      inbox_receipt "$h" "$POSTMORTEM_TEST_EPOCH" "$machine" '' "$machine" "$artifact" "$hash"
    done
    mkdir -p "$h/state/inbox/handled"
    export POSTMORTEM_ACK_PENDING="$h/state/inbox/$POSTMORTEM_TEST_EPOCH-host-a.note"
    export POSTMORTEM_ACK_HANDLED="$h/state/inbox/handled/$POSTMORTEM_TEST_EPOCH-host-a.note"
    export POSTMORTEM_REAL_PYTHON
    POSTMORTEM_REAL_PYTHON=$(command -v python3)
    cat > "$h/fakebin/python3" <<'SH'
#!/bin/bash
exec "$POSTMORTEM_REAL_PYTHON" -c '
import os, sys
pending = os.environ["POSTMORTEM_ACK_PENDING"]
handled = os.environ["POSTMORTEM_ACK_HANDLED"]
moved = False
def acknowledge(event, args):
    global moved
    if not moved and event == "open" and args[0] == os.path.basename(pending) and (args[1] == "r" or (args[1] is None and isinstance(args[2], int) and (args[2] & os.O_ACCMODE) == os.O_RDONLY)):
        moved = True
        os.replace(pending, handled)
sys.addaudithook(acknowledge)
if sys.argv[1] == "-":
    code = sys.stdin.read()
    sys.argv = sys.argv[1:]
else:
    assert sys.argv[1] == "-c"
    code = sys.argv[2]
    sys.argv = ["-c", *sys.argv[3:]]
exec(compile(code, "<acknowledgement-race>", "exec"))
' "$@"
SH
    chmod +x "$h/fakebin/python3"
    if [ "$action" = receipt ]; then
      artifact="$h/artifacts/local.md"
      hash=$(sha_of "$artifact")
      if out=$(checklist "$h" receipt --machine local --path "$artifact" --hash "$hash" 2>&1); then rc=0; else rc=$?; fi
    else
      if out=$(checklist "$h" "$action" 2>&1); then rc=0; else rc=$?; fi
    fi
    [ ! -e "$POSTMORTEM_ACK_PENDING" ] && [ -f "$POSTMORTEM_ACK_HANDLED" ] || fail "$action did not exercise the acknowledgement race"
    assert_not_contains "$out" Traceback "$action aborted the receipt snapshot: $out"
    if [ "$action" = check ]; then
      assert_equals 1 "$rc" "check should still report the bad-hash machine"
      assert_contains "$out" $'host-a\tclosed\t' "the moved receipt was lost: $out"
      assert_contains "$out" $'host-c\tclosed\t' "acknowledgement invalidated another machine: $out"
    else
      assert_equals 0 "$rc" "$action failed during acknowledgement: $out"
    fi
    if [ "$action" = receipt ]; then
      assert_contains "$out" $'local\tclosed\t' "acknowledgement invalidated the new receipt: $out"
    else
      assert_contains "$out" 'artifact hash mismatch' "$action hid the independent bad hash: $out"
      assert_not_contains "$out" $'host-a\topen\t' "$action reopened the acknowledged machine: $out"
      assert_not_contains "$out" $'host-c\topen\t' "$action reopened an unrelated machine: $out"
    fi
    export PATH="$base_path"
  done
  unset POSTMORTEM_REAL_DATE POSTMORTEM_TEST_EPOCH POSTMORTEM_ACK_PENDING POSTMORTEM_ACK_HANDLED POSTMORTEM_REAL_PYTHON
  pass "acknowledgement between listing and reading preserves receipt verification for every command"
}

test_security_and_since_bounds_are_enforced() {
  local h out rc artifact hash link fifo big old_path ledger_count bad_since h2 h3
  old_path=$PATH
  h=$(make_home security-bounds)
  install_clock "$h"
  POSTMORTEM_TEST_EPOCH=$(python3 -c 'import datetime as d; print(int(d.datetime(2026,11,24,8).timestamp()))')

  # Invalid --since values exit 2 cleanly without tracebacks or ledger writes.
  for bad_since in abc -1 99999999999999999; do
    if out=$(checklist "$h" collect --since "$bad_since" 2>&1); then rc=0; else rc=$?; fi
    assert_equals 2 "$rc" "collect accepted bad --since $bad_since: $out"
    assert_not_contains "$out" Traceback "bad --since $bad_since leaked a Python traceback: $out"
  done
  [ ! -e "$h/state/postmortem-checklist.tsv" ] || fail "rejected --since arguments created a ledger"

  # Future --since (clock skew) still opens today's due morning checklist.
  out=$(checklist "$h" collect --since "$((POSTMORTEM_TEST_EPOCH + 172800))") || fail "future --since failed: $out"
  assert_contains "$out" $'host-a\topen\t2026-11-24: no artifact receipt recorded' "future --since skipped today's due checklist: $out"

  # --since 0 is bounded to at most 31 days of backfill (never decades).
  out=$(checklist "$h" collect --since 0) || fail "bounded --since 0 failed: $out"
  ledger_count=$(wc -l < "$h/state/postmortem-checklist.tsv" | tr -d ' ')
  [ "$ledger_count" -le 32 ] || fail "--since 0 backfilled $ledger_count nights instead of bounding lookback"

  # Symlink, FIFO, oversized file, and .. paths never close a row or hang.
  artifact=$(seed_artifact "$h" host-a)
  hash=$(sha_of "$artifact")
  link="$h/artifacts/symlink.md"
  ln -s "$artifact" "$link"
  out=$(checklist "$h" receipt --machine host-a --path "$link" --hash "$hash" --night "$NIGHT") || fail "symlink receipt crashed: $out"
  assert_contains "$out" $'host-a\topen\t' "symlink artifact closed its row: $out"

  fifo="$h/artifacts/pipe.md"
  mkfifo "$fifo"
  out=$(checklist "$h" receipt --machine host-b --path "$fifo" --hash "$(printf '%064d' 0)" --night "$NIGHT") || fail "fifo receipt crashed: $out"
  assert_contains "$out" $'host-b\topen\t' "FIFO artifact closed its row: $out"

  big="$h/artifacts/big.md"
  python3 - "$big" <<'PYBIG'
import sys
with open(sys.argv[1], "wb") as f:
    f.truncate(17 * 1024 * 1024)
PYBIG
  out=$(checklist "$h" receipt --machine host-c --path "$big" --hash "$(printf '%064d' 0)" --night "$NIGHT") || fail "oversized receipt crashed: $out"
  assert_contains "$out" $'host-c\topen\t' "oversized artifact closed its row: $out"

  if out=$(checklist "$h" receipt --machine local --path "$h/artifacts/../artifacts/host-a.md" --hash "$hash" --night "$NIGHT" 2>&1); then rc=0; else rc=$?; fi
  assert_equals 2 "$rc" "receipt accepted a .. path segment: $out"

  # Symlink ledger fails closed on read and write.
  h2=$(make_home symlink-ledger)
  printf '2026-11-24\t-\topened\t\t\t%s\n' "$POSTMORTEM_TEST_EPOCH" > "$h2/real-ledger.tsv"
  ln -s "$h2/real-ledger.tsv" "$h2/state/postmortem-checklist.tsv"
  if out=$(checklist "$h2" collect 2>&1); then rc=0; else rc=$?; fi
  [ "$rc" -ne 0 ] || fail "collect accepted a symlink ledger: $out"
  if out=$(checklist "$h2" start --night 2026-11-25 2>&1); then rc=0; else rc=$?; fi
  [ "$rc" -ne 0 ] || fail "start appended to a symlink ledger: $out"

  # Unreadable inbox directory fails closed (only when not running as root).
  if [ "$(id -u)" -ne 0 ]; then
    h3=$(make_home unreadable-inbox)
    mkdir -p "$h3/state/inbox"
    chmod 000 "$h3/state/inbox"
    if out=$(checklist "$h3" collect 2>&1); then rc=0; else rc=$?; fi
    chmod 700 "$h3/state/inbox"
    [ "$rc" -ne 0 ] || fail "collect silently ignored an unreadable inbox directory: $out"
  fi

  export PATH="$old_path"
  unset POSTMORTEM_REAL_DATE POSTMORTEM_TEST_EPOCH
  pass "security guards enforce --since bounds, non-symlink/regular/sized artifacts, and fail-closed state reads"
}


test_path_blocklist_refuses_normalized_and_symlink_proc_targets() {
  local h out target proc_hash
  h=$(make_home path-blocklist)
  checklist "$h" start --night "$NIGHT" >/dev/null || fail "start failed"

  # Double-slash and /./proc forms must be refused as invalid artifact targets.
  if [ -r /proc/self/cmdline ]; then
    for target in //proc/self/cmdline /./proc/self/cmdline; do
      out=$(checklist "$h" receipt --machine local --path "$target" --hash "$(printf '%064d' 0)" --night "$NIGHT") \
        || fail "receipt crashed on $target: $out"
      assert_contains "$out" $'local\topen\tinvalid artifact target' "$target bypassed the path blocklist: $out"
    done
  fi

  # Static /proc file with its real hash must never close a row via //proc, /./proc, or a parent symlink.
  ln -s /proc "$h/proc-link"
  if [ -r /proc/sys/kernel/ostype ]; then
    proc_hash=$(sha_of /proc/sys/kernel/ostype)
    for target in //proc/sys/kernel/ostype /./proc/sys/kernel/ostype "$h/proc-link/sys/kernel/ostype"; do
      out=$(checklist "$h" receipt --machine local --path "$target" --hash "$proc_hash" --night "$NIGHT") \
        || fail "receipt crashed on $target: $out"
      assert_contains "$out" $'local\topen\tinvalid artifact target' "$target bypassed the path blocklist: $out"
    done
  fi

  # A parent-dir symlink into /proc must be refused as invalid target even for a missing child.
  out=$(checklist "$h" receipt --machine local --path "$h/proc-link/definitely-missing-file" --hash "$(printf '%064d' 0)" --night "$NIGHT") \
    || fail "receipt crashed on parent symlink into /proc: $out"
  assert_contains "$out" $'local\topen\tinvalid artifact target' "parent-dir symlink into /proc was not refused as invalid target: $out"

  # Portable /dev check via //dev and parent-dir symlink to /dev.
  ln -s /dev "$h/dev-link"
  for target in //dev/null /./dev/null "$h/dev-link/null"; do
    out=$(checklist "$h" receipt --machine local --path "$target" --hash "$(printf '%064d' 0)" --night "$NIGHT") \
      || fail "receipt crashed on $target: $out"
    assert_contains "$out" $'local\topen\tinvalid artifact target' "$target bypassed the /dev blocklist: $out"
  done
  pass "normalized paths and parent/target symlinks into /proc and /dev are refused as invalid artifact targets"
}

test_state_reads_and_appends_refuse_fifos_symlinks_and_races() {
  local h out rc artifact hash epoch old_path reader_pid
  old_path=$PATH
  epoch=$(python3 -c 'import datetime as d; print(int(d.datetime(2026,11,24,8).timestamp()))')

  # FIFO ledger must fail closed promptly on read (collect) and append (start, receipt) without hanging.
  h=$(make_home fifo-ledger)
  mkfifo "$h/state/postmortem-checklist.tsv"
  if out=$(timeout 5 env FM_HOME="$h" FM_STATE_OVERRIDE="$h/state" bash "$CHECKLIST" collect 2>&1); then rc=0; else rc=$?; fi
  [ "$rc" -ne 0 ] && [ "$rc" -ne 124 ] || fail "collect did not cleanly refuse a FIFO ledger (rc=$rc): $out"
  if out=$(timeout 5 env FM_HOME="$h" FM_STATE_OVERRIDE="$h/state" bash "$CHECKLIST" start --night "$NIGHT" 2>&1); then rc=0; else rc=$?; fi
  [ "$rc" -ne 0 ] && [ "$rc" -ne 124 ] || fail "start did not cleanly refuse a FIFO ledger (rc=$rc): $out"
  artifact=$(seed_artifact "$h" local)
  hash=$(sha_of "$artifact")
  # Even with an active FIFO reader, append must refuse without writing any bytes.
  : > "$h/fifo-captured"
  (cat "$h/state/postmortem-checklist.tsv" > "$h/fifo-captured") &
  reader_pid=$!
  sleep 0.1
  if out=$(timeout 5 env FM_HOME="$h" FM_STATE_OVERRIDE="$h/state" bash "$CHECKLIST" receipt --machine local --path "$artifact" --hash "$hash" --night "$NIGHT" 2>&1); then rc=0; else rc=$?; fi
  kill "$reader_pid" 2>/dev/null || true
  wait "$reader_pid" 2>/dev/null || true
  [ "$rc" -ne 0 ] && [ "$rc" -ne 124 ] || fail "receipt did not cleanly refuse a FIFO ledger with reader (rc=$rc): $out"
  [ ! -s "$h/fifo-captured" ] || fail "receipt wrote bytes to a FIFO ledger"

  # FIFO and symlink inbox notes must fail closed promptly without hanging.
  h=$(make_home fifo-inbox)
  mkdir -p "$h/state/inbox"
  mkfifo "$h/state/inbox/$epoch-fifo.note"
  if out=$(timeout 5 env FM_HOME="$h" FM_STATE_OVERRIDE="$h/state" bash "$CHECKLIST" collect 2>&1); then rc=0; else rc=$?; fi
  [ "$rc" -ne 0 ] && [ "$rc" -ne 124 ] || fail "collect did not cleanly refuse a FIFO inbox note (rc=$rc): $out"
  rm -f "$h/state/inbox/$epoch-fifo.note"
  printf 'id=%s-real\n--\nordinary\n' "$epoch" > "$h/real.note"
  ln -s "$h/real.note" "$h/state/inbox/$epoch-link.note"
  if out=$(timeout 5 env FM_HOME="$h" FM_STATE_OVERRIDE="$h/state" bash "$CHECKLIST" collect 2>&1); then rc=0; else rc=$?; fi
  [ "$rc" -ne 0 ] && [ "$rc" -ne 124 ] || fail "collect did not cleanly refuse a symlink inbox note (rc=$rc): $out"

  # Eliminate lstat-then-open race: swapping ledger to a symlink or FIFO right at open must fail closed without hanging.
  for swap_kind in symlink fifo; do
    h=$(make_home "read-race-$swap_kind")
    install_clock "$h"
    POSTMORTEM_TEST_EPOCH=$epoch
    printf '2026-11-24\t-\topened\t\t\t%s\n' "$epoch" > "$h/state/postmortem-checklist.tsv"
    printf '2026-11-24\t-\topened\t\t\t%s\n' "$epoch" > "$h/target.tsv"
    export POSTMORTEM_RACE_PATH="$h/state/postmortem-checklist.tsv"
    export POSTMORTEM_RACE_TARGET="$h/target.tsv"
    export POSTMORTEM_RACE_KIND="$swap_kind"
    export POSTMORTEM_REAL_PYTHON
    POSTMORTEM_REAL_PYTHON=$(command -v python3)
    cat > "$h/fakebin/python3" <<'SH'
#!/bin/bash
exec "$POSTMORTEM_REAL_PYTHON" -c '
import os, sys
race_path = os.environ["POSTMORTEM_RACE_PATH"]
race_target = os.environ["POSTMORTEM_RACE_TARGET"]
race_kind = os.environ["POSTMORTEM_RACE_KIND"]
swapped = False
def hook(event, args):
    global swapped
    if not swapped and event == "open" and args[0] == race_path:
        is_read = args[1] == "r" or (args[1] is None and isinstance(args[2], int) and (args[2] & os.O_ACCMODE) == os.O_RDONLY)
        if is_read:
            swapped = True
            tmp = race_path + ".swap"
            if race_kind == "symlink":
                os.symlink(race_target, tmp)
            else:
                os.mkfifo(tmp)
            os.replace(tmp, race_path)
sys.addaudithook(hook)
if sys.argv[1] == "-":
    code = sys.stdin.read()
    sys.argv = sys.argv[1:]
else:
    assert sys.argv[1] == "-c"
    code = sys.argv[2]
    sys.argv = ["-c", *sys.argv[3:]]
exec(compile(code, "<state-read-race>", "exec"))
' "$@"
SH
    chmod +x "$h/fakebin/python3"
    if out=$(timeout 5 env FM_HOME="$h" FM_STATE_OVERRIDE="$h/state" bash "$CHECKLIST" collect 2>&1); then rc=0; else rc=$?; fi
    export PATH="$old_path"
    [ "$rc" -ne 0 ] && [ "$rc" -ne 124 ] || fail "collect did not refuse a $swap_kind swapped in at open (rc=$rc): $out"
  done
  # Eliminate check-then-append race: swapping ledger to symlink or FIFO right at open(O_WRONLY) must refuse without writing.
  for swap_kind in symlink fifo; do
    h=$(make_home "append-race-$swap_kind")
    install_clock "$h"
    POSTMORTEM_TEST_EPOCH=$epoch
    : > "$h/state/postmortem-checklist.tsv"
    : > "$h/target.tsv"
    export POSTMORTEM_RACE_PATH="$h/state/postmortem-checklist.tsv"
    export POSTMORTEM_RACE_TARGET="$h/target.tsv"
    export POSTMORTEM_RACE_KIND="$swap_kind"
    export POSTMORTEM_REAL_PYTHON
    POSTMORTEM_REAL_PYTHON=$(command -v python3)
    cat > "$h/fakebin/python3" <<'SH'
#!/bin/bash
exec "$POSTMORTEM_REAL_PYTHON" -c '
import os, sys
race_path = os.environ["POSTMORTEM_RACE_PATH"]
race_target = os.environ["POSTMORTEM_RACE_TARGET"]
race_kind = os.environ["POSTMORTEM_RACE_KIND"]
swapped = False
def hook(event, args):
    global swapped
    if not swapped and event == "open" and args[0] == race_path:
        is_write = args[1] is None and isinstance(args[2], int) and (args[2] & os.O_ACCMODE) == os.O_WRONLY
        if is_write:
            swapped = True
            tmp = race_path + ".swap"
            if race_kind == "symlink":
                os.symlink(race_target, tmp)
            else:
                os.mkfifo(tmp)
            os.replace(tmp, race_path)
sys.addaudithook(hook)
if sys.argv[1] == "-":
    code = sys.stdin.read()
    sys.argv = sys.argv[1:]
else:
    assert sys.argv[1] == "-c"
    code = sys.argv[2]
    sys.argv = ["-c", *sys.argv[3:]]
exec(compile(code, "<state-append-race>", "exec"))
' "$@"
SH
    chmod +x "$h/fakebin/python3"
    if out=$(timeout 5 env FM_HOME="$h" FM_STATE_OVERRIDE="$h/state" bash "$CHECKLIST" start --night "$NIGHT" 2>&1); then rc=0; else rc=$?; fi
    export PATH="$old_path"
    [ "$rc" -ne 0 ] && [ "$rc" -ne 124 ] || fail "start did not refuse a $swap_kind swapped in at append open (rc=$rc): $out"
    [ ! -s "$h/target.tsv" ] || fail "start wrote into symlink target during append race"
  done

  # State reads bound size in bytes (not characters): 8,388,609 2-byte UTF-8 chars (> 16 MiB) must fail closed.
  h=$(make_home utf8-byte-bound)
  mkdir -p "$h/state/inbox"
  python3 - "$h/state/inbox/$epoch-big.note" <<'PYUTF8'
import sys
with open(sys.argv[1], "wb") as fh:
    chunk = b"\xc3\xa9" * 65536
    for _ in range(128):
        fh.write(chunk)
    fh.write(b"\xc3\xa9\n")
PYUTF8
  if out=$(timeout 5 env FM_HOME="$h" FM_STATE_OVERRIDE="$h/state" bash "$CHECKLIST" collect 2>&1); then rc=0; else rc=$?; fi
  [ "$rc" -ne 0 ] && [ "$rc" -ne 124 ] || fail "collect accepted a multi-byte UTF-8 note exceeding MAX_STATE_BYTES (rc=$rc): $out"

  unset POSTMORTEM_REAL_DATE POSTMORTEM_TEST_EPOCH POSTMORTEM_RACE_PATH POSTMORTEM_RACE_TARGET POSTMORTEM_RACE_KIND POSTMORTEM_REAL_PYTHON
  pass "state reads and appends refuse FIFOs, symlinks, open-time swaps, and oversized byte inputs without hanging"
}

test_inbox_swapped_for_symlink_mid_scan_reads_only_the_verified_directory() {
  local h artifact hash out rc old_path
  old_path=$PATH
  h=$(make_home inbox-dir-swap)
  printf 'local\n' > "$h/config/postmortem-machines"
  install_clock "$h"
  POSTMORTEM_TEST_EPOCH=$(python3 -c 'import datetime as d; print(int(d.datetime(2026,11,24,8).timestamp()))')
  checklist "$h" start >/dev/null || fail "could not start checklist"
  artifact=$(seed_artifact "$h" local)
  hash=$(sha_of "$artifact")
  inbox_receipt "$h" "$POSTMORTEM_TEST_EPOCH" local '' local "$artifact" "$(printf '%064d' 0)"
  mkdir -p "$h/foreign"
  printf 'id=%s-local\n--\npostmortem-receipt\t%s\tlocal\t%s\t%s\n' \
    "$POSTMORTEM_TEST_EPOCH" "$NIGHT" "$artifact" "$hash" > "$h/foreign/$POSTMORTEM_TEST_EPOCH-local.note"
  export POSTMORTEM_SWAP_INBOX="$h/state/inbox" POSTMORTEM_SWAP_FOREIGN="$h/foreign"
  export POSTMORTEM_SWAP_NOTE="$POSTMORTEM_TEST_EPOCH-local.note" POSTMORTEM_REAL_PYTHON
  POSTMORTEM_REAL_PYTHON=$(command -v python3)
  cat > "$h/fakebin/python3" <<'SH'
#!/bin/bash
exec "$POSTMORTEM_REAL_PYTHON" -c '
import os, sys
swap_inbox = os.environ["POSTMORTEM_SWAP_INBOX"]
swap_foreign = os.environ["POSTMORTEM_SWAP_FOREIGN"]
swap_note = os.environ["POSTMORTEM_SWAP_NOTE"]
swap_done = False
def hook(event, args):
    global swap_done
    if not swap_done and event == "open" and isinstance(args[0], str) and os.path.basename(args[0]) == swap_note:
        swap_done = True
        os.rename(swap_inbox, swap_inbox + ".orig")
        os.symlink(swap_foreign, swap_inbox)
sys.addaudithook(hook)
if sys.argv[1] == "-":
    code = sys.stdin.read()
    sys.argv = sys.argv[1:]
else:
    assert sys.argv[1] == "-c"
    code = sys.argv[2]
    sys.argv = ["-c", *sys.argv[3:]]
exec(compile(code, "<inbox-dir-swap>", "exec"))
' "$@"
SH
  chmod +x "$h/fakebin/python3"
  if out=$(checklist "$h" check 2>&1); then rc=0; else rc=$?; fi
  export PATH="$old_path"
  unset POSTMORTEM_SWAP_INBOX POSTMORTEM_SWAP_FOREIGN POSTMORTEM_SWAP_NOTE POSTMORTEM_REAL_PYTHON POSTMORTEM_REAL_DATE POSTMORTEM_TEST_EPOCH
  [ -L "$h/state/inbox" ] || fail "the inbox directory swap was not exercised: $out"
  assert_not_contains "$out" Traceback "inbox swap aborted the scan: $out"
  assert_equals 1 "$rc" "check closed a row from a foreign directory: $out"
  assert_contains "$out" $'local\topen\tartifact hash mismatch' "a receipt was read through the swapped inbox: $out"
  pass "an inbox swapped for a symlink mid-scan reads notes only from the verified directory"
}

test_configurable_host_roster_via_env_and_config() {
  local h out rc artifact machine
  # Default unconfigured home falls back to neutral local only.
  h=$(make_home roster-default)
  rm -f "$h/config/postmortem-machines"
  out=$(env -u FM_POSTMORTEM_MACHINES FM_HOME="$h" FM_STATE_OVERRIDE="$h/state" bash "$CHECKLIST" start --night "$NIGHT") \
    || fail "default start failed: $out"
  assert_equals "night=$NIGHT machines=local" "$out" "unconfigured roster did not default to local"
  out=$(env -u FM_POSTMORTEM_MACHINES FM_HOME="$h" FM_STATE_OVERRIDE="$h/state" bash "$CHECKLIST" open --night "$NIGHT") \
    || fail "default open failed: $out"
  assert_equals $'local\topen\tno artifact receipt recorded' "$out" "unconfigured open did not list local only"

  # Config file $FM_HOME/config/postmortem-machines configures neutral host names.
  h=$(make_home roster-config)
  mkdir -p "$h/config"
  printf '# fleet roster\n\nhost-a\nhost-b, local\n' > "$h/config/postmortem-machines"
  out=$(env -u FM_POSTMORTEM_MACHINES FM_HOME="$h" FM_STATE_OVERRIDE="$h/state" bash "$CHECKLIST" start --night "$NIGHT") \
    || fail "config start failed: $out"
  assert_equals "night=$NIGHT machines=host-a host-b local" "$out" "config roster did not load host-a host-b local"
  for machine in host-a host-b local; do
    artifact=$(seed_artifact "$h" "$machine")
    env -u FM_POSTMORTEM_MACHINES FM_HOME="$h" FM_STATE_OVERRIDE="$h/state" bash "$CHECKLIST" receipt \
      --machine "$machine" --path "$artifact" --hash "$(sha_of "$artifact")" --night "$NIGHT" >/dev/null \
      || fail "receipt failed for configured machine $machine"
  done
  out=$(env -u FM_POSTMORTEM_MACHINES FM_HOME="$h" FM_STATE_OVERRIDE="$h/state" bash "$CHECKLIST" check --night "$NIGHT") \
    || fail "check failed for configured roster: $out"

  # FM_POSTMORTEM_MACHINES env overrides config/postmortem-machines.
  out=$(FM_POSTMORTEM_MACHINES="host-a local" FM_HOME="$h" FM_STATE_OVERRIDE="$h/state" bash "$CHECKLIST" start --night 2026-11-25) \
    || fail "env override start failed: $out"
  assert_equals "night=2026-11-25 machines=host-a local" "$out" "FM_POSTMORTEM_MACHINES did not override config"
  out=$(FM_POSTMORTEM_MACHINES="host-a local" FM_HOME="$h" FM_STATE_OVERRIDE="$h/state" bash "$CHECKLIST" open --night 2026-11-25) \
    || fail "env override open failed: $out"
  assert_contains "$out" $'host-a\topen\t' "env roster missed host-a"
  assert_contains "$out" $'local\topen\t' "env roster missed local"
  assert_not_contains "$out" "host-b" "env roster did not override config host-b"

  # Symlink, FIFO, and invalid names in roster config fail closed without hanging.
  h=$(make_home roster-unsafe)
  mkdir -p "$h/config"
  printf 'host-a\n' > "$h/real-machines"
  rm -f "$h/config/postmortem-machines"
  ln -s "$h/real-machines" "$h/config/postmortem-machines"
  if out=$(env -u FM_POSTMORTEM_MACHINES timeout 5 env FM_HOME="$h" FM_STATE_OVERRIDE="$h/state" bash "$CHECKLIST" open --night "$NIGHT" 2>&1); then rc=0; else rc=$?; fi
  [ "$rc" -ne 0 ] && [ "$rc" -ne 124 ] || fail "symlink config/postmortem-machines was not refused (rc=$rc): $out"
  rm -f "$h/config/postmortem-machines"
  mkfifo "$h/config/postmortem-machines"
  if out=$(env -u FM_POSTMORTEM_MACHINES timeout 5 env FM_HOME="$h" FM_STATE_OVERRIDE="$h/state" bash "$CHECKLIST" open --night "$NIGHT" 2>&1); then rc=0; else rc=$?; fi
  [ "$rc" -ne 0 ] && [ "$rc" -ne 124 ] || fail "FIFO config/postmortem-machines was not refused cleanly (rc=$rc): $out"
  if out=$(FM_POSTMORTEM_MACHINES="host/bad" FM_HOME="$h" FM_STATE_OVERRIDE="$h/state" bash "$CHECKLIST" open --night "$NIGHT" 2>&1); then rc=0; else rc=$?; fi
  assert_equals 2 "$rc" "invalid machine name in FM_POSTMORTEM_MACHINES was not refused: $out"
  pass "host roster defaults to local, reads config/postmortem-machines and FM_POSTMORTEM_MACHINES, and fails closed on unsafe inputs"
}

test_path_blocklist_refuses_normalized_and_symlink_proc_targets
test_state_reads_and_appends_refuse_fifos_symlinks_and_races
test_configurable_host_roster_via_env_and_config
test_inbox_swapped_for_symlink_mid_scan_reads_only_the_verified_directory
test_security_and_since_bounds_are_enforced
test_acknowledgement_during_receipt_read_preserves_other_rows
test_calendar_dates_are_validated_and_invalid_history_is_isolated
test_receipt_inputs_are_read_once_per_command
test_relative_receipts_survive_a_different_working_directory
test_unavailable_or_failed_hashing_keeps_every_machine_open
test_collection_creates_each_due_morning_and_reads_inbox_receipts
test_open_machines_survive_new_away_windows_and_later_mornings
test_receipt_conflicts_do_not_depend_on_scan_order
test_identical_ties_and_ordered_ledger_receipts_verify
test_missing_machine_is_named_open_and_bad_hash_stays_open
test_all_closed_check_passes_and_missing_artifact_stays_open
test_unknown_night_and_bad_input_are_refused
test_receipt_before_start_still_opens_the_night

echo "all fm-postmortem-checklist tests passed"
