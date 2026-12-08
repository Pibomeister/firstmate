#!/usr/bin/env python3
"""Zero-dependency bounded BFS model checker for Firstmate fleet-lock handoff,
watchdog restart, and durable order protocols.

Faithfully mirrors docs/formal/fleet_lock_handoff.tla and
docs/formal/fleet_lock_handoff.cfg (all 16 state variables, 24 actions,
7 state invariants, and 1 temporal action property) so the protocol can be
exhaustively checked on any host with Python 3 (without requiring Java/TLC).

Usage:
  python3 tools/formal/check_fleet_lock_handoff.py --mode current [--json]
  python3 tools/formal/check_fleet_lock_handoff.py --mode proposed [--json]
  python3 tools/formal/check_fleet_lock_handoff.py --mode controls [--json]
  python3 tools/formal/check_fleet_lock_handoff.py --mode all [--json]
"""

from __future__ import annotations

import argparse
from collections import deque
from dataclasses import asdict, dataclass, replace
import json
import sys
from typing import Callable


PRED_KINDS = ("direct_pid", "daemon_codex")
PRED_STATES = ("active", "handing_off", "idle", "retired", "dead")
LOCK_OWNERS = ("none", "pred", "succ")
CLAIMS = ("none", "live", "expired")
ACKS = ("none", "valid")
SUCC_STATES = ("absent", "spawned", "blocked_ro", "active")
ORDER_STATES = ("none", "pending", "acked_unfinished", "done", "parked")
ORDER_LEASES = ("none", "fresh", "stale")


@dataclass(frozen=True)
class ModelConfig:
    fix_failed_handoff_cleanup: bool
    fix_watchdog_close_endpoint: bool
    fix_order_ack_lease_sweep: bool
    enforce_handoff_nonce: bool = True
    pred_kinds: tuple[str, ...] = PRED_KINDS


@dataclass(frozen=True)
class State:
    pred_kind: str
    pred_state: str
    pred_endpoint_open: bool
    lock_owner: str
    claim: str
    launch_failed: bool
    ack: str
    succ_state: str
    wd_restart_refused: bool
    order_state: str
    order_actual_owner: str
    order_recorded_owner: str
    order_lease: str
    order_stalled: bool
    sweep_ran_while_stalled: bool
    sweep_escalated: bool


@dataclass(frozen=True)
class Transition:
    action: str
    source_ref: str
    detail: str
    next_state: State


def initial_states(cfg: ModelConfig) -> list[State]:
    return [
        State(
            pred_kind=kind,
            pred_state="active",
            pred_endpoint_open=True,
            lock_owner="pred",
            claim="none",
            launch_failed=False,
            ack="none",
            succ_state="absent",
            wd_restart_refused=False,
            order_state="none",
            order_actual_owner="none",
            order_recorded_owner="none",
            order_lease="none",
            order_stalled=False,
            sweep_ran_while_stalled=False,
            sweep_escalated=False,
        )
        for kind in cfg.pred_kinds
    ]


def recorded_owner_live(s: State) -> bool:
    """Mirror fm_session_lock_recorded_owner_live (bin/fm-session-lock-lib.sh:755-784)."""
    if s.lock_owner == "none":
        return False
    if s.lock_owner == "succ":
        return s.succ_state == "active"
    if s.pred_kind == "direct_pid":
        return s.pred_state in ("active", "handing_off", "idle")
    return s.pred_state in ("active", "handing_off") or (
        s.pred_state == "idle" and s.pred_endpoint_open
    )


def handoff_can_transfer(s: State) -> bool:
    """Mirror fm_handoff_can_transfer (bin/fm-handoff-lib.sh:193-204)."""
    return (
        s.lock_owner == "pred"
        and s.pred_kind == "direct_pid"
        and s.claim == "live"
        and s.ack == "valid"
    )


def actual_order_owner_holding_active(s: State) -> bool:
    return (
        (
            s.order_actual_owner == "pred"
            and s.lock_owner == "pred"
            and s.pred_state in ("active", "handing_off")
        )
        or (
            s.order_actual_owner == "succ"
            and s.lock_owner == "succ"
            and s.succ_state == "active"
        )
    )


def recorded_order_owner_holding_active(s: State) -> bool:
    return (
        (
            s.order_recorded_owner == "pred"
            and s.lock_owner == "pred"
            and s.pred_state in ("active", "handing_off")
        )
        or (
            s.order_recorded_owner == "succ"
            and s.lock_owner == "succ"
            and s.succ_state == "active"
        )
    )


def transitions(s: State, cfg: ModelConfig) -> list[Transition]:
    """Return deterministic outgoing transitions matching fleet_lock_handoff.tla."""
    out: list[Transition] = []

    # 1. PredStartHandoff (bin/fm-handoff-launch.sh:145-147, 409-475)
    if (
        s.pred_kind == "direct_pid"
        and s.pred_state == "active"
        and s.lock_owner == "pred"
        and s.succ_state == "absent"
        and s.claim == "none"
    ):
        out.append(
            Transition(
                action="PredStartHandoff",
                source_ref="bin/fm-handoff-launch.sh:145-147,409-475",
                detail="predecessor writes state/.handoff-pending and spawns successor pane",
                next_state=replace(
                    s,
                    pred_state="handing_off",
                    claim="live",
                    launch_failed=False,
                    ack="none",
                    succ_state="spawned",
                ),
            )
        )

    # 2. SuccWriteAck (bin/fm-handoff-ack.sh:29-60)
    if (
        s.succ_state == "spawned"
        and s.claim == "live"
        and s.ack == "none"
        and s.lock_owner == "pred"
    ):
        out.append(
            Transition(
                action="SuccWriteAck",
                source_ref="bin/fm-handoff-ack.sh:29-60",
                detail="successor validates live claim and writes data/handoff-ack-<nonce>.json",
                next_state=replace(s, ack="valid"),
            )
        )

    # 3. SuccCommitHandoffTransfer (bin/fm-handoff-ack.sh:63, bin/fm-lock.sh:423-550)
    if s.succ_state == "spawned" and handoff_can_transfer(s):
        out.append(
            Transition(
                action="SuccCommitHandoffTransfer",
                source_ref="bin/fm-handoff-ack.sh:63; bin/fm-lock.sh:423-550",
                detail="successor commits verified live lock transfer under claim and lease locks",
                next_state=replace(
                    s,
                    lock_owner="succ",
                    succ_state="active",
                    claim="none",
                    wd_restart_refused=False,
                ),
            )
        )

    # 4. SuccHandoffEndpointPublishFail (bin/fm-lock.sh:301-313, 490, 159-164)
    if s.succ_state == "spawned" and handoff_can_transfer(s):
        out.append(
            Transition(
                action="SuccHandoffEndpointPublishFail",
                source_ref="bin/fm-lock.sh:301-313,490,159-164",
                detail="endpoint publication fails before lock write; phase-1 restore leaves lock with pred",
                next_state=replace(
                    s,
                    ack="none",
                    succ_state="blocked_ro",
                ),
            )
        )

    # 5. PredCloseAfterTransfer (bin/fm-handoff-launch.sh:311-322, bin/fm-handoff-close.sh:277-291)
    if (
        s.pred_state == "handing_off"
        and s.lock_owner == "succ"
        and s.succ_state == "active"
        and s.pred_endpoint_open
    ):
        out.append(
            Transition(
                action="PredCloseAfterTransfer",
                source_ref="bin/fm-handoff-launch.sh:311-322; bin/fm-handoff-close.sh:277-291",
                detail="predecessor self-exits by closing its recorded endpoint",
                next_state=replace(s, pred_state="dead", pred_endpoint_open=False),
            )
        )

    # 6. HandoffLaunchFailTimeout (bin/fm-handoff-launch.sh:291-305, 501-505, 53-55)
    if s.pred_state == "handing_off" and s.lock_owner == "pred" and s.claim == "live":
        if cfg.fix_failed_handoff_cleanup:
            detail = (
                "handoff times out; cleanup deletes .handoff-pending, records .handoff-launch-failed, "
                "and closes the unacknowledged failed successor pane"
            )
            next_succ = "absent"
        else:
            detail = (
                "handoff times out; cleanup deletes .handoff-pending and records .handoff-launch-failed "
                "while leaving the spawned Orca successor pane open"
            )
            next_succ = s.succ_state
        out.append(
            Transition(
                action="HandoffLaunchFailTimeout",
                source_ref="bin/fm-handoff-launch.sh:291-305,501-505,53-55",
                detail=detail,
                next_state=replace(
                    s,
                    claim="expired",
                    ack="none",
                    launch_failed=True,
                    succ_state=next_succ,
                ),
            )
        )

    # 7. PredStopGateReleaseAfterLaunchFail (bin/fm-handoff-trigger.sh:251-253)
    if s.pred_state == "handing_off" and s.lock_owner == "pred" and s.launch_failed:
        if cfg.fix_failed_handoff_cleanup:
            out.append(
                Transition(
                    action="PredStopGateReleaseAfterLaunchFail",
                    source_ref="bin/fm-handoff-trigger.sh:251-253",
                    detail="Stop gate releases after failed-pane cleanup; surviving primary resumes active supervision",
                    next_state=replace(
                        s,
                        pred_state="active",
                        claim="none",
                        launch_failed=False,
                    ),
                )
            )
        else:
            out.append(
                Transition(
                    action="PredStopGateReleaseAfterLaunchFail",
                    source_ref="bin/fm-handoff-trigger.sh:251-253",
                    detail="marker_launch_failed releases Stop gate (exit 0); predecessor finishes turn and sits idle while keeping state/.lock",
                    next_state=replace(s, pred_state="idle"),
                )
            )

    # 8. PredVoluntaryRelinquish (proposed fm-lock.sh release)
    if (
        cfg.fix_failed_handoff_cleanup
        and s.pred_state in ("handing_off", "idle")
        and s.lock_owner == "pred"
    ):
        out.append(
            Transition(
                action="PredVoluntaryRelinquish",
                source_ref="proposed:bin/fm-lock.sh:release",
                detail="retiring predecessor voluntarily releases state/.lock and closes endpoint",
                next_state=replace(
                    s,
                    lock_owner="none",
                    pred_state="retired",
                    pred_endpoint_open=False,
                    claim="none",
                    launch_failed=False,
                    wd_restart_refused=False,
                ),
            )
        )

    # 9. PredGoIdle
    if s.pred_state == "active" and s.lock_owner == "pred" and s.succ_state == "absent":
        out.append(
            Transition(
                action="PredGoIdle",
                source_ref="bin/fm-session-lock-lib.sh:712-717",
                detail="primary finishes its turn and becomes idle with its terminal still open",
                next_state=replace(s, pred_state="idle"),
            )
        )

    # 10. PredResumeActive
    if s.pred_state == "idle" and s.lock_owner == "pred" and s.succ_state == "absent":
        if s.order_state == "acked_unfinished" and s.order_actual_owner == "pred":
            next_s = replace(
                s,
                pred_state="active",
                wd_restart_refused=False,
                order_stalled=False,
                order_lease="fresh" if cfg.fix_order_ack_lease_sweep else "none",
                sweep_ran_while_stalled=False,
                sweep_escalated=False,
            )
        else:
            next_s = replace(s, pred_state="active", wd_restart_refused=False)
        out.append(
            Transition(
                action="PredResumeActive",
                source_ref="bin/fm-session-lock-lib.sh:718-721",
                detail="idle primary receives a new wake/prompt and resumes active work",
                next_state=next_s,
            )
        )

    # 11. PredCrashDie
    if s.pred_state in ("active", "handing_off", "idle") and s.lock_owner == "pred":
        out.append(
            Transition(
                action="PredCrashDie",
                source_ref="bin/fm-session-lock-lib.sh:723,770",
                detail="predecessor harness exits and its terminal closes",
                next_state=replace(
                    s,
                    pred_state="dead",
                    pred_endpoint_open=False,
                    wd_restart_refused=False,
                ),
            )
        )

    # 12. WatchdogAttemptRestartIdlePred (bin/fm-watchdog.sh:416-444, 1429, 1541, 1550-1568)
    if (
        s.pred_state == "idle"
        and s.lock_owner == "pred"
        and s.succ_state == "absent"
        and s.claim != "live"
        and not s.wd_restart_refused
    ):
        if s.pred_kind == "direct_pid" or cfg.fix_watchdog_close_endpoint:
            ref = (
                "proposed:bin/fm-watchdog.sh:close_endpoint"
                if (s.pred_kind == "daemon_codex" and cfg.fix_watchdog_close_endpoint)
                else "bin/fm-watchdog.sh:1550-1568"
            )
            detail = (
                "watchdog closes predecessor endpoint by handle and confirms absence before spawning successor"
                if (s.pred_kind == "daemon_codex" and cfg.fix_watchdog_close_endpoint)
                else "watchdog kill -TERM terminates live direct-PID harness and spawns successor"
            )
            next_s = replace(
                s,
                pred_state="dead",
                pred_endpoint_open=False,
                succ_state="spawned",
                wd_restart_refused=False,
                claim="none",
                ack="none",
                launch_failed=False,
            )
        else:
            ref = "bin/fm-watchdog.sh:416-444,1429,1541"
            detail = (
                "wd_read_owner sets O_ALIVE=1 O_INSTANCE=mismatch (line-1 PID exited while "
                "fm_session_lock_recorded_owner_live returns HELD); wd_restart_available/wd_restart_run refuses restart"
            )
            next_s = replace(s, wd_restart_refused=True)
        out.append(
            Transition(
                action="WatchdogAttemptRestartIdlePred",
                source_ref=ref,
                detail=detail,
                next_state=next_s,
            )
        )

    # 13. ManualRecoveryLaunchAfterWdRefusal
    if (
        s.wd_restart_refused
        and s.pred_state == "idle"
        and s.lock_owner == "pred"
        and s.succ_state == "absent"
    ):
        out.append(
            Transition(
                action="ManualRecoveryLaunchAfterWdRefusal",
                source_ref="bin/fm-session-lock-lib.sh:687-717",
                detail="after watchdog refuses restart, operator launches fresh successor terminal while predecessor endpoint stays open",
                next_state=replace(s, succ_state="spawned"),
            )
        )

    # 14. SuccSessionStartAcquireLock (bin/fm-lock.sh:417-550)
    if s.succ_state == "spawned" and not handoff_can_transfer(s):
        if not recorded_owner_live(s):
            out.append(
                Transition(
                    action="SuccSessionStartAcquireLock",
                    source_ref="bin/fm-lock.sh:417-550",
                    detail="successor sees recorded owner not live and reclaims state/.lock",
                    next_state=replace(
                        s,
                        lock_owner="succ",
                        succ_state="active",
                        claim="none",
                        ack="none",
                        wd_restart_refused=False,
                    ),
                )
            )
        else:
            ref = (
                "bin/fm-session-lock-lib.sh:687-717; bin/fm-lock.sh:423-425"
                if s.pred_kind == "daemon_codex"
                else "bin/fm-session-lock-lib.sh:770; bin/fm-lock.sh:423-425"
            )
            detail = (
                "fm_session_lock_codex_thread_state sees idle + endpoint still open -> HELD; "
                "fm-lock.sh refuse_live_owner blocks successor read-only"
                if s.pred_kind == "daemon_codex"
                else "fm_session_lock_recorded_owner_live returns true for idle PID and no live claim; "
                "fm-lock.sh refuse_live_owner blocks successor read-only"
            )
            out.append(
                Transition(
                    action="SuccSessionStartAcquireLock",
                    source_ref=ref,
                    detail=detail,
                    next_state=replace(s, succ_state="blocked_ro"),
                )
            )

    # 15. SuccBlockedRetryAcquire
    if s.succ_state == "blocked_ro" and not recorded_owner_live(s):
        out.append(
            Transition(
                action="SuccBlockedRetryAcquire",
                source_ref="bin/fm-lock.sh:417-550",
                detail="previously blocked successor retries acquisition after lock becomes reclaimable",
                next_state=replace(
                    s,
                    lock_owner="succ",
                    succ_state="active",
                    claim="none",
                    ack="none",
                    wd_restart_refused=False,
                ),
            )
        )

    # 16. SuccUnauthorizedSteal (negative control only)
    if (
        not cfg.enforce_handoff_nonce
        and s.pred_state == "active"
        and s.lock_owner == "pred"
        and s.succ_state == "absent"
    ):
        out.append(
            Transition(
                action="SuccUnauthorizedSteal",
                source_ref="control:handoff_nonce_disabled",
                detail="negative control: successor steals lock from active predecessor without nonce",
                next_state=replace(s, lock_owner="succ", succ_state="active"),
            )
        )

    # 17. OrderSend (bin/fm-order.sh:476)
    if s.order_state == "none":
        out.append(
            Transition(
                action="OrderSend",
                source_ref="bin/fm-order.sh:476",
                detail="sender writes durable order to pending/",
                next_state=replace(
                    s,
                    order_state="pending",
                    order_actual_owner="none",
                    order_recorded_owner="none",
                    order_lease="none",
                    order_stalled=False,
                    sweep_ran_while_stalled=False,
                    sweep_escalated=False,
                ),
            )
        )

    # 18. OrderAckByPred (bin/fm-order.sh:643-661)
    if s.order_state == "pending" and s.lock_owner == "pred" and s.pred_state == "active":
        out.append(
            Transition(
                action="OrderAckByPred",
                source_ref="bin/fm-order.sh:643-661",
                detail=(
                    "predecessor acks order (pending -> acked/) recording owner=pred and fresh lease"
                    if cfg.fix_order_ack_lease_sweep
                    else "predecessor moves order pending -> acked/ with no owner session or lease recorded"
                ),
                next_state=replace(
                    s,
                    order_state="acked_unfinished",
                    order_actual_owner="pred",
                    order_recorded_owner="pred" if cfg.fix_order_ack_lease_sweep else "none",
                    order_lease="fresh" if cfg.fix_order_ack_lease_sweep else "none",
                    order_stalled=False,
                    sweep_ran_while_stalled=False,
                    sweep_escalated=False,
                ),
            )
        )

    # 19. OrderAckBySucc (bin/fm-order.sh:643-661)
    if s.order_state == "pending" and s.lock_owner == "succ" and s.succ_state == "active":
        out.append(
            Transition(
                action="OrderAckBySucc",
                source_ref="bin/fm-order.sh:643-661",
                detail=(
                    "active successor acks order (pending -> acked/) recording owner=succ and fresh lease"
                    if cfg.fix_order_ack_lease_sweep
                    else "active successor moves order pending -> acked/ with no owner session or lease recorded"
                ),
                next_state=replace(
                    s,
                    order_state="acked_unfinished",
                    order_actual_owner="succ",
                    order_recorded_owner="succ" if cfg.fix_order_ack_lease_sweep else "none",
                    order_lease="fresh" if cfg.fix_order_ack_lease_sweep else "none",
                    order_stalled=False,
                    sweep_ran_while_stalled=False,
                    sweep_escalated=False,
                ),
            )
        )

    # 20. OrderStall (bin/fm-order.sh:806-815)
    if (
        s.order_state == "acked_unfinished"
        and not actual_order_owner_holding_active(s)
        and not s.order_stalled
    ):
        out.append(
            Transition(
                action="OrderStall",
                source_ref="bin/fm-order.sh:806-815",
                detail="acked order stalls after owner leaves/idles; cmd_verify still exits 0 (acked)",
                next_state=replace(
                    s,
                    order_stalled=True,
                    order_lease="stale" if s.order_lease == "fresh" else s.order_lease,
                ),
            )
        )

    # 21. OrderSweepWhileActive (bin/fm-order.sh:961-998)
    if s.order_state == "acked_unfinished" and actual_order_owner_holding_active(s):
        if (
            cfg.fix_order_ack_lease_sweep
            and s.order_recorded_owner != "none"
            and s.order_lease == "stale"
            and not recorded_order_owner_holding_active(s)
        ):
            next_s = replace(s, sweep_escalated=True)
        else:
            next_s = s
        out.append(
            Transition(
                action="OrderSweepWhileActive",
                source_ref="bin/fm-order.sh:961-998",
                detail="cmd_sweep observes active owner with fresh lease and leaves acked order untouched",
                next_state=next_s,
            )
        )

    # 22. OrderSweepWhileStalled (bin/fm-order.sh:961-998)
    if s.order_state == "acked_unfinished" and s.order_stalled and not s.sweep_ran_while_stalled:
        if (
            cfg.fix_order_ack_lease_sweep
            and s.order_recorded_owner != "none"
            and s.order_lease == "stale"
            and not recorded_order_owner_holding_active(s)
        ):
            out.append(
                Transition(
                    action="OrderSweepWhileStalled",
                    source_ref="proposed:bin/fm-order.sh:cmd_sweep",
                    detail="cmd_sweep detects stale lease with inactive recorded owner and re-queues order to pending/",
                    next_state=replace(
                        s,
                        order_state="pending",
                        order_actual_owner="none",
                        order_recorded_owner="none",
                        order_lease="none",
                        order_stalled=False,
                        sweep_ran_while_stalled=False,
                        sweep_escalated=True,
                    ),
                )
            )
        else:
            out.append(
                Transition(
                    action="OrderSweepWhileStalled",
                    source_ref="bin/fm-order.sh:961-998",
                    detail="cmd_sweep L979 skips non-pending orders ([ $state = pending ] || continue); stalled acked order silently ignored",
                    next_state=replace(s, sweep_ran_while_stalled=True),
                )
            )

    # 23. OrderFinishByPred (bin/fm-order.sh:685-717)
    if (
        s.order_state == "acked_unfinished"
        and s.lock_owner == "pred"
        and s.pred_state in ("active", "handing_off")
    ):
        for terminal in ("done", "parked"):
            out.append(
                Transition(
                    action=f"OrderFinishByPred_{terminal}",
                    source_ref="bin/fm-order.sh:685-717",
                    detail=f"predecessor finishes acked order as {terminal}",
                    next_state=replace(
                        s,
                        order_state=terminal,
                        order_lease="none",
                        order_stalled=False,
                        sweep_ran_while_stalled=False,
                        sweep_escalated=False,
                    ),
                )
            )

    # 24. OrderFinishBySucc (bin/fm-order.sh:685-717)
    if (
        s.order_state == "acked_unfinished"
        and s.lock_owner == "succ"
        and s.succ_state == "active"
    ):
        for terminal in ("done", "parked"):
            out.append(
                Transition(
                    action=f"OrderFinishBySucc_{terminal}",
                    source_ref="bin/fm-order.sh:685-717",
                    detail=f"active successor finishes acked order as {terminal}",
                    next_state=replace(
                        s,
                        order_state=terminal,
                        order_lease="none",
                        order_stalled=False,
                        sweep_ran_while_stalled=False,
                        sweep_escalated=False,
                    ),
                )
            )

    return out


# ---- Invariants (1-to-1 with docs/formal/fleet_lock_handoff.tla) ----

def inv_type_ok(s: State) -> bool:
    return (
        s.pred_kind in PRED_KINDS
        and s.pred_state in PRED_STATES
        and isinstance(s.pred_endpoint_open, bool)
        and s.lock_owner in LOCK_OWNERS
        and s.claim in CLAIMS
        and isinstance(s.launch_failed, bool)
        and s.ack in ACKS
        and s.succ_state in SUCC_STATES
        and isinstance(s.wd_restart_refused, bool)
        and s.order_state in ORDER_STATES
        and s.order_actual_owner in LOCK_OWNERS
        and s.order_recorded_owner in LOCK_OWNERS
        and s.order_lease in ORDER_LEASES
        and isinstance(s.order_stalled, bool)
        and isinstance(s.sweep_ran_while_stalled, bool)
        and isinstance(s.sweep_escalated, bool)
    )


def inv_mutual_exclusion(s: State) -> bool:
    return not (s.pred_state == "active" and s.succ_state == "active")


def inv_active_implies_lock_owner(s: State) -> bool:
    pred_ok = (s.pred_state != "active") or (s.lock_owner == "pred")
    succ_ok = (s.succ_state != "active") or (s.lock_owner == "succ")
    return pred_ok and succ_ok


def inv_no_idle_predecessor_blocks_successor(s: State) -> bool:
    return not (
        s.pred_state == "idle"
        and s.lock_owner == "pred"
        and s.succ_state == "blocked_ro"
    )


def inv_watchdog_can_recover_idle_daemon(s: State) -> bool:
    return not (
        s.pred_kind == "daemon_codex"
        and s.pred_state == "idle"
        and s.lock_owner == "pred"
        and s.wd_restart_refused
    )


def inv_no_acked_order_black_hole(s: State) -> bool:
    return not (
        s.order_state == "acked_unfinished"
        and s.order_stalled
        and s.sweep_ran_while_stalled
        and not s.sweep_escalated
    )


def inv_no_false_escalation_of_active_order(s: State) -> bool:
    return not (
        s.order_state == "acked_unfinished"
        and actual_order_owner_holding_active(s)
        and s.sweep_escalated
    )


STATE_INVARIANTS: tuple[tuple[str, Callable[[State], bool]], ...] = (
    ("Inv_TypeOK", inv_type_ok),
    ("Inv_MutualExclusion", inv_mutual_exclusion),
    ("Inv_ActiveImpliesLockOwner", inv_active_implies_lock_owner),
    ("Inv_NoIdlePredecessorBlocksSuccessor", inv_no_idle_predecessor_blocks_successor),
    ("Inv_WatchdogCanRecoverIdleDaemon", inv_watchdog_can_recover_idle_daemon),
    ("Inv_NoAckedOrderBlackHole", inv_no_acked_order_black_hole),
    ("Inv_NoFalseEscalationOfActiveOrder", inv_no_false_escalation_of_active_order),
)


def state_diff(prev: State, curr: State) -> dict[str, object]:
    p = asdict(prev)
    c = asdict(curr)
    return {k: c[k] for k in c if c[k] != p[k]}


def reconstruct_trace(
    target: State,
    parent: dict[State, tuple[State, Transition] | None],
) -> list[dict[str, object]]:
    chain: list[tuple[State, Transition | None]] = []
    cur: State | None = target
    while cur is not None:
        link = parent[cur]
        if link is None:
            chain.append((cur, None))
            cur = None
        else:
            prev_state, trans = link
            chain.append((cur, trans))
            cur = prev_state
    chain.reverse()

    steps: list[dict[str, object]] = []
    for idx, (st, trans) in enumerate(chain):
        if trans is None:
            steps.append(
                {
                    "step": 0,
                    "action": "Init",
                    "source_ref": "docs/formal/fleet_lock_handoff.tla:Init",
                    "detail": f"initial active primary (pred_kind={st.pred_kind}, lock_owner={st.lock_owner})",
                    "state": asdict(st),
                }
            )
        else:
            prev_st = chain[idx - 1][0]
            steps.append(
                {
                    "step": idx,
                    "action": trans.action,
                    "source_ref": trans.source_ref,
                    "detail": trans.detail,
                    "changes": state_diff(prev_st, st),
                    "state": asdict(st),
                }
            )
    return steps


def run_bfs(cfg: ModelConfig) -> dict[str, object]:
    inits = initial_states(cfg)
    queue: deque[tuple[State, int]] = deque()
    parent: dict[State, tuple[State, Transition] | None] = {}

    for st in inits:
        parent[st] = None
        queue.append((st, 0))

    shortest_violations: dict[str, list[dict[str, object]]] = {}
    transition_violations: dict[str, list[dict[str, object]]] = {}
    transitions_checked = 0
    max_depth = 0
    requeue_recovery_witness: list[dict[str, object]] | None = None

    while queue:
        st, depth = queue.popleft()
        if depth > max_depth:
            max_depth = depth

        for inv_name, inv_fn in STATE_INVARIANTS:
            if inv_name not in shortest_violations and not inv_fn(st):
                shortest_violations[inv_name] = reconstruct_trace(st, parent)

        if (
            requeue_recovery_witness is None
            and st.order_state == "pending"
            and st.sweep_escalated
            and st.lock_owner == "succ"
            and st.succ_state == "active"
        ):
            requeue_recovery_witness = reconstruct_trace(st, parent)

        for tr in transitions(st, cfg):
            transitions_checked += 1
            nxt = tr.next_state

            # Temporal action property: Prop_OrderTerminalMonotonic
            if (
                st.order_state in ("done", "parked")
                and nxt.order_state != st.order_state
                and "Prop_OrderTerminalMonotonic" not in transition_violations
            ):
                trace = reconstruct_trace(st, parent)
                trace.append(
                    {
                        "step": len(trace),
                        "action": tr.action,
                        "source_ref": tr.source_ref,
                        "detail": tr.detail,
                        "changes": state_diff(st, nxt),
                        "state": asdict(nxt),
                    }
                )
                transition_violations["Prop_OrderTerminalMonotonic"] = trace

            if nxt not in parent:
                parent[nxt] = (st, tr)
                queue.append((nxt, depth + 1))

    all_violations = {**shortest_violations, **transition_violations}
    property_names = [name for name, _ in STATE_INVARIANTS] + ["Prop_OrderTerminalMonotonic"]
    properties_passed = [name for name in property_names if name not in all_violations]

    return {
        "config": asdict(cfg),
        "states_visited": len(parent),
        "transitions_checked": transitions_checked,
        "max_depth": max_depth,
        "properties_checked": len(property_names),
        "properties_passed": properties_passed,
        "violation_count": len(all_violations),
        "order_requeue_recovery_reachable": requeue_recovery_witness is not None,
        "violations": {
            name: {
                "steps": len(trace) - 1,
                "actions": [entry["action"] for entry in trace[1:]],
                "trace": trace,
            }
            for name, trace in sorted(all_violations.items())
        },
    }


def run_current_report() -> dict[str, object]:
    full_cfg = ModelConfig(
        fix_failed_handoff_cleanup=False,
        fix_watchdog_close_endpoint=False,
        fix_order_ack_lease_sweep=False,
        enforce_handoff_nonce=True,
    )
    full = run_bfs(full_cfg)

    bug_a_res = run_bfs(
        ModelConfig(
            fix_failed_handoff_cleanup=False,
            fix_watchdog_close_endpoint=False,
            fix_order_ack_lease_sweep=False,
            enforce_handoff_nonce=True,
            pred_kinds=("direct_pid",),
        )
    )
    bug_b_res = run_bfs(
        ModelConfig(
            fix_failed_handoff_cleanup=False,
            fix_watchdog_close_endpoint=False,
            fix_order_ack_lease_sweep=False,
            enforce_handoff_nonce=True,
            pred_kinds=("daemon_codex",),
        )
    )

    scenarios = {
        "bug_a_failed_handoff_stop_release": {
            "invariant": "Inv_NoIdlePredecessorBlocksSuccessor",
            "pred_kind": "direct_pid",
            "reproduced": "Inv_NoIdlePredecessorBlocksSuccessor" in bug_a_res["violations"],
            "counterexample": bug_a_res["violations"].get("Inv_NoIdlePredecessorBlocksSuccessor"),
        },
        "bug_b1_daemon_watchdog_restart_refused": {
            "invariant": "Inv_WatchdogCanRecoverIdleDaemon",
            "pred_kind": "daemon_codex",
            "reproduced": "Inv_WatchdogCanRecoverIdleDaemon" in bug_b_res["violations"],
            "counterexample": bug_b_res["violations"].get("Inv_WatchdogCanRecoverIdleDaemon"),
        },
        "bug_b2_daemon_manual_successor_blocked": {
            "invariant": "Inv_NoIdlePredecessorBlocksSuccessor",
            "pred_kind": "daemon_codex",
            "reproduced": "Inv_NoIdlePredecessorBlocksSuccessor" in bug_b_res["violations"],
            "counterexample": bug_b_res["violations"].get("Inv_NoIdlePredecessorBlocksSuccessor"),
        },
        "bug_c_acked_order_black_hole": {
            "invariant": "Inv_NoAckedOrderBlackHole",
            "pred_kind": "any",
            "reproduced": "Inv_NoAckedOrderBlackHole" in full["violations"],
            "counterexample": full["violations"].get("Inv_NoAckedOrderBlackHole"),
        },
    }

    return {
        "mode": "current",
        "full_model": full,
        "scenarios": scenarios,
    }


def run_proposed_report() -> dict[str, object]:
    cfg = ModelConfig(
        fix_failed_handoff_cleanup=True,
        fix_watchdog_close_endpoint=True,
        fix_order_ack_lease_sweep=True,
        enforce_handoff_nonce=True,
    )
    res = run_bfs(cfg)
    return {
        "mode": "proposed",
        "verified": res["violation_count"] == 0 and res["order_requeue_recovery_reachable"],
        "full_model": res,
    }


def run_controls_report() -> dict[str, object]:
    controls = [
        (
            "omit_fix_1_failed_handoff_cleanup",
            ModelConfig(
                fix_failed_handoff_cleanup=False,
                fix_watchdog_close_endpoint=True,
                fix_order_ack_lease_sweep=True,
                enforce_handoff_nonce=True,
                pred_kinds=("direct_pid",),
            ),
            "Inv_NoIdlePredecessorBlocksSuccessor",
        ),
        (
            "omit_fix_2_watchdog_close_endpoint",
            ModelConfig(
                fix_failed_handoff_cleanup=True,
                fix_watchdog_close_endpoint=False,
                fix_order_ack_lease_sweep=True,
                enforce_handoff_nonce=True,
                pred_kinds=("daemon_codex",),
            ),
            "Inv_WatchdogCanRecoverIdleDaemon",
        ),
        (
            "omit_fix_3_order_ack_lease_sweep",
            ModelConfig(
                fix_failed_handoff_cleanup=True,
                fix_watchdog_close_endpoint=True,
                fix_order_ack_lease_sweep=False,
                enforce_handoff_nonce=True,
            ),
            "Inv_NoAckedOrderBlackHole",
        ),
        (
            "omit_handoff_nonce_enforcement",
            ModelConfig(
                fix_failed_handoff_cleanup=True,
                fix_watchdog_close_endpoint=True,
                fix_order_ack_lease_sweep=True,
                enforce_handoff_nonce=False,
            ),
            "Inv_MutualExclusion",
        ),
    ]

    results: dict[str, object] = {}
    all_caught = True
    for name, cfg, expected_inv in controls:
        res = run_bfs(cfg)
        caught = expected_inv in res["violations"]
        all_caught = all_caught and caught
        results[name] = {
            "expected_invariant": expected_inv,
            "caught": caught,
            "states_visited": res["states_visited"],
            "violations_found": sorted(res["violations"].keys()),
            "counterexample": res["violations"].get(expected_inv),
        }

    return {
        "mode": "controls",
        "all_controls_caught": all_caught,
        "controls": results,
    }


def format_trace_text(title: str, inv: str, ce: dict[str, object] | None) -> str:
    if ce is None:
        return f"  [NONE] {title} ({inv}): no counterexample found"
    lines = [f"  [COUNTEREXAMPLE] {title} ({inv}, {ce['steps']} steps):"]
    for entry in ce["trace"]:
        step = entry["step"]
        action = entry["action"]
        ref = entry["source_ref"]
        detail = entry["detail"]
        if step == 0:
            lines.append(f"    {step}. {action}: {detail}")
        else:
            changes = ", ".join(f"{k}={v}" for k, v in entry["changes"].items())
            lines.append(f"    {step}. {action} [{ref}] -> {changes}")
            lines.append(f"       {detail}")
    return "\n".join(lines)


def print_text_report(payload: dict[str, object]) -> None:
    mode = payload["mode"]
    if mode == "current":
        fm = payload["full_model"]
        print(
            f"MODE=current states={fm['states_visited']} "
            f"transitions={fm['transitions_checked']} max_depth={fm['max_depth']} "
            f"violations={fm['violation_count']}"
        )
        for name, sc in payload["scenarios"].items():
            print(format_trace_text(name, sc["invariant"], sc["counterexample"]))
    elif mode == "proposed":
        fm = payload["full_model"]
        print(
            f"MODE=proposed verified={payload['verified']} states={fm['states_visited']} "
            f"transitions={fm['transitions_checked']} max_depth={fm['max_depth']} "
            f"properties_passed={len(fm['properties_passed'])}/{fm['properties_checked']} "
            f"order_requeue_recovery_reachable={fm['order_requeue_recovery_reachable']} "
            f"violations={fm['violation_count']}"
        )
        for inv, ce in fm["violations"].items():
            print(format_trace_text("proposed_violation", inv, ce))
    elif mode == "controls":
        print(f"MODE=controls all_controls_caught={payload['all_controls_caught']}")
        for name, ctrl in payload["controls"].items():
            status = "CAUGHT" if ctrl["caught"] else "MISSED"
            ce = ctrl["counterexample"]
            steps = ce["steps"] if ce else "-"
            print(
                f"  [{status}] {name}: expected={ctrl['expected_invariant']} "
                f"steps={steps} states={ctrl['states_visited']}"
            )
    elif mode == "all":
        print_text_report(payload["current"])
        print_text_report(payload["proposed"])
        print_text_report(payload["controls"])


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Bounded BFS model checker for Firstmate fleet-lock handoff and order protocols."
    )
    parser.add_argument(
        "--mode",
        choices=("current", "proposed", "controls", "all"),
        default="all",
        help="Model mode to check (default: all).",
    )
    parser.add_argument(
        "--json",
        action="store_true",
        help="Emit deterministic JSON output.",
    )
    parser.add_argument(
        "--fail-on-violation",
        action="store_true",
        help="In --mode current, exit 1 if any invariant violation is found.",
    )
    args = parser.parse_args(argv)

    if args.mode == "current":
        payload = run_current_report()
        rc = 1 if (args.fail_on_violation and payload["full_model"]["violation_count"] > 0) else 0
    elif args.mode == "proposed":
        payload = run_proposed_report()
        rc = 0 if payload["verified"] else 1
    elif args.mode == "controls":
        payload = run_controls_report()
        rc = 0 if payload["all_controls_caught"] else 1
    else:
        curr = run_current_report()
        prop = run_proposed_report()
        ctrl = run_controls_report()
        all_bugs_reproduced = all(sc["reproduced"] for sc in curr["scenarios"].values())
        ok = all_bugs_reproduced and prop["verified"] and ctrl["all_controls_caught"]
        payload = {
            "mode": "all",
            "ok": ok,
            "current": curr,
            "proposed": prop,
            "controls": ctrl,
        }
        rc = 0 if ok else 1

    if args.json:
        print(json.dumps(payload, indent=2, sort_keys=True))
    else:
        print_text_report(payload)
    return rc


if __name__ == "__main__":
    sys.exit(main())
