#!/usr/bin/env bash
# Verify the TLA+ fleet-lock handoff / order spec and its zero-dep Python BFS
# model checker: shortest counterexample traces for current-code bugs, 0-violation
# exhaustive verification for the proposed fix, and negative controls.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

if ! command -v python3 >/dev/null 2>&1; then
  printf 'skip: python3 not found\n'
  exit 0
fi

CHECKER="$ROOT/tools/formal/check_fleet_lock_handoff.py"
TLA_SPEC="$ROOT/docs/formal/fleet_lock_handoff.tla"
TLA_CFG="$ROOT/docs/formal/fleet_lock_handoff.cfg"

test_tla_spec_and_cfg_structure() {
  [ -f "$TLA_SPEC" ] || fail "missing TLA+ spec: $TLA_SPEC"
  [ -f "$TLA_CFG" ] || fail "missing TLC cfg: $TLA_CFG"
  [ -f "$CHECKER" ] || fail "missing Python BFS checker: $CHECKER"

  python3 -m py_compile "$CHECKER" || fail "py_compile failed for $CHECKER"

  python3 -c '
import sys
from pathlib import Path

tla = Path(sys.argv[1]).read_text(encoding="utf-8")
cfg = Path(sys.argv[2]).read_text(encoding="utf-8")

assert "---- MODULE fleet_lock_handoff ----" in tla, "missing TLA+ module header"
assert "\n====\n" in tla or tla.endswith("\n===="), "missing TLA+ module footer"

constants = [
    "FixFailedHandoffCleanup",
    "FixWatchdogCloseEndpoint",
    "FixOrderAckLeaseSweep",
    "EnforceHandoffNonce",
]
invariants = [
    "Inv_TypeOK",
    "Inv_MutualExclusion",
    "Inv_ActiveImpliesLockOwner",
    "Inv_NoIdlePredecessorBlocksSuccessor",
    "Inv_NoAckedOrderBlackHole",
]
for sym in constants + invariants:
    assert sym in tla, f"missing {sym} in .tla"
    assert sym in cfg, f"missing {sym} in .cfg"
assert "SPECIFICATION Spec" in cfg, "missing SPECIFICATION Spec in .cfg"
' "$TLA_SPEC" "$TLA_CFG" || fail "TLA+ spec/cfg structure check failed"

  pass "TLA+ spec, TLC cfg, and Python model checker declare aligned constants and invariants"
}

test_current_mode_reproduces_bug_traces() {
  local json_out rc=0

  json_out=$(python3 "$CHECKER" --mode current --json) \
    || fail "--mode current --json exited non-zero"

  python3 -c '
import json, sys

doc = json.loads(sys.argv[1])
assert doc["mode"] == "current"
fm = doc["full_model"]
assert fm["states_visited"] > 100
assert fm["violation_count"] == 2
assert sorted(fm["violations"].keys()) == [
    "Inv_NoAckedOrderBlackHole",
    "Inv_NoIdlePredecessorBlocksSuccessor",
]
for safety_inv in (
    "Inv_TypeOK",
    "Inv_MutualExclusion",
    "Inv_ActiveImpliesLockOwner",
    "Inv_OrderTerminalMonotonic",
):
    assert safety_inv in fm["invariants_passed"], f"unexpected safety failure: {safety_inv}"

sc = doc["scenarios"]

bug_a = sc["bug_a_failed_handoff_stop_release"]
assert bug_a["reproduced"] is True
assert bug_a["counterexample"]["steps"] == 4
assert bug_a["counterexample"]["actions"] == [
    "PredStartHandoff",
    "HandoffLaunchFailTimeout",
    "PredStopGateReleaseAfterLaunchFail",
    "SuccSessionStartAcquireLock",
]

bug_b = sc["bug_b_daemon_watchdog_idle_lock"]
assert bug_b["reproduced"] is True
assert bug_b["counterexample"]["steps"] == 3
assert bug_b["counterexample"]["actions"] == [
    "PredGoIdle",
    "WatchdogRestartIdlePred",
    "SuccSessionStartAcquireLock",
]

bug_c = sc["bug_c_acked_order_black_hole"]
assert bug_c["reproduced"] is True
assert bug_c["counterexample"]["steps"] == 5
assert bug_c["counterexample"]["actions"] == [
    "OrderSend",
    "OrderAckByPred",
    "PredGoIdle",
    "OrderAckLeaseExpire",
    "OrderSweep",
]
' "$json_out" || fail "--mode current counterexample assertions failed"

  python3 "$CHECKER" --mode current --fail-on-violation >/dev/null 2>&1 || rc=$?
  expect_code 1 "$rc" "--mode current --fail-on-violation must exit 1 on reproduced bugs"

  pass "current mode deterministically reproduces shortest Bug A (4), Bug B (3), and Bug C (5) traces"
}

test_proposed_mode_verifies_zero_violations() {
  local json_out

  json_out=$(python3 "$CHECKER" --mode proposed --json) \
    || fail "--mode proposed --json exited non-zero"

  python3 -c '
import json, sys

doc = json.loads(sys.argv[1])
assert doc["mode"] == "proposed"
assert doc["verified"] is True
fm = doc["full_model"]
assert fm["states_visited"] >= 200
assert fm["violation_count"] == 0
assert fm["violations"] == {}
assert fm["invariants_checked"] == 6
assert len(fm["invariants_passed"]) == 6
' "$json_out" || fail "--mode proposed verification assertions failed"

  pass "proposed mode exhaustively verifies 0 violations across all 6 invariants"
}

test_negative_controls_catch_omitted_fixes() {
  local json_out

  json_out=$(python3 "$CHECKER" --mode controls --json) \
    || fail "--mode controls --json exited non-zero"

  python3 -c '
import json, sys

doc = json.loads(sys.argv[1])
assert doc["mode"] == "controls"
assert doc["all_controls_caught"] is True
expected = {
    "omit_fix_1_failed_handoff_cleanup": "Inv_NoIdlePredecessorBlocksSuccessor",
    "omit_fix_2_watchdog_close_endpoint": "Inv_NoIdlePredecessorBlocksSuccessor",
    "omit_fix_3_order_ack_lease_sweep": "Inv_NoAckedOrderBlackHole",
    "omit_handoff_nonce_enforcement": "Inv_MutualExclusion",
}
for name, inv in expected.items():
    entry = doc["controls"][name]
    assert entry["caught"] is True, f"control not caught: {name}"
    assert entry["expected_invariant"] == inv
    assert entry["counterexample"] is not None
' "$json_out" || fail "--mode controls assertions failed"

  pass "negative controls catch every omitted fix and disabled nonce safety guard"
}

test_all_mode_deterministic_json() {
  local run1 run2

  run1=$(python3 "$CHECKER" --mode all --json) \
    || fail "first --mode all --json run failed"
  run2=$(python3 "$CHECKER" --mode all --json) \
    || fail "second --mode all --json run failed"
  [ "$run1" = "$run2" ] || fail "--mode all --json output was not byte-for-byte deterministic"

  pass "--mode all --json exits 0 and emits byte-for-byte deterministic output"
}

fm_test_run \
  test_tla_spec_and_cfg_structure \
  test_current_mode_reproduces_bug_traces \
  test_proposed_mode_verifies_zero_violations \
  test_negative_controls_catch_omitted_fixes \
  test_all_mode_deterministic_json
