---- MODULE fleet_lock_handoff ----
(***************************************************************************
 * Formal TLA+ specification of Firstmate's fleet-lock handoff, watchdog
 * restart, and durable order pickup/ack/finish protocols.
 *
 * Grounded directly in origin/main:
 *   - bin/fm-lock.sh (acquire, verify, phase-1/phase-2 rollback, refuse_live_owner)
 *   - bin/fm-session-lock-lib.sh (owner liveness, daemon Codex thread state,
 *     Orca endpoint absence proof)
 *   - bin/fm-handoff-lib.sh (pending claim, ack validation, transfer check)
 *   - bin/fm-handoff-launch.sh (claim creation, launch, timeout cleanup)
 *   - bin/fm-handoff-ack.sh (successor ack and nonce-bound lock transfer)
 *   - bin/fm-handoff-close.sh (predecessor self-exit endpoint close)
 *   - bin/fm-handoff-trigger.sh (Stop gate release on launch failure)
 *   - bin/fm-watchdog.sh (wd_read_owner, wd_restart_available, wd_restart_run)
 *   - bin/fm-order.sh (cmd_send, cmd_ack, cmd_verify, cmd_finish, cmd_sweep)
 *
 * Executable mirror (zero-dependency Python 3 bounded BFS checker):
 *   tools/formal/check_fleet_lock_handoff.py
 *
 * Configuration flags (see docs/formal/fleet_lock_handoff.cfg):
 *   FixFailedHandoffCleanup  - FALSE models current origin/main (Bug A);
 *                              TRUE closes orphaned failed successor panes
 *                              and enables voluntary idle lock release.
 *   FixWatchdogCloseEndpoint - FALSE models current origin/main (Bug B1/B2);
 *                              TRUE closes the predecessor endpoint by handle
 *                              and confirms endpoint absence before spawning
 *                              a watchdog restart successor.
 *   FixOrderAckLeaseSweep    - FALSE models current origin/main (Bug C);
 *                              TRUE records owner + lease on cmd_ack and
 *                              re-queues stale acked orders in cmd_sweep.
 *   EnforceHandoffNonce      - TRUE in both current and proposed modes;
 *                              FALSE is a safety negative control.
 ***************************************************************************)

CONSTANTS
  FixFailedHandoffCleanup,
  FixWatchdogCloseEndpoint,
  FixOrderAckLeaseSweep,
  EnforceHandoffNonce

VARIABLES
  predKind,
  predState,
  predEndpointOpen,
  lockOwner,
  claim,
  launchFailed,
  ack,
  succState,
  wdRestartRefused,
  orderState,
  orderActualOwner,
  orderRecordedOwner,
  orderLease,
  orderStalled,
  sweepRanWhileStalled,
  sweepEscalated

vars == <<
  predKind,
  predState,
  predEndpointOpen,
  lockOwner,
  claim,
  launchFailed,
  ack,
  succState,
  wdRestartRefused,
  orderState,
  orderActualOwner,
  orderRecordedOwner,
  orderLease,
  orderStalled,
  sweepRanWhileStalled,
  sweepEscalated
>>

PredKinds   == {"direct_pid", "daemon_codex"}
PredStates  == {"active", "handing_off", "idle", "retired", "dead"}
LockOwners  == {"none", "pred", "succ"}
Claims      == {"none", "live", "expired"}
Acks        == {"none", "valid"}
SuccStates  == {"absent", "spawned", "blocked_ro", "active"}
OrderStates == {"none", "pending", "acked_unfinished", "done", "parked"}
OrderLeases == {"none", "fresh", "stale"}

(* ---- Type invariant ---- *)

Inv_TypeOK ==
  /\ predKind \in PredKinds
  /\ predState \in PredStates
  /\ predEndpointOpen \in BOOLEAN
  /\ lockOwner \in LockOwners
  /\ claim \in Claims
  /\ launchFailed \in BOOLEAN
  /\ ack \in Acks
  /\ succState \in SuccStates
  /\ wdRestartRefused \in BOOLEAN
  /\ orderState \in OrderStates
  /\ orderActualOwner \in LockOwners
  /\ orderRecordedOwner \in LockOwners
  /\ orderLease \in OrderLeases
  /\ orderStalled \in BOOLEAN
  /\ sweepRanWhileStalled \in BOOLEAN
  /\ sweepEscalated \in BOOLEAN

(* ---- Helper predicates grounded in shell implementation ---- *)

(*
 * Mirrors fm_session_lock_recorded_owner_live (bin/fm-session-lock-lib.sh:755-784)
 * and fm_session_lock_codex_thread_state (L704-726) + endpoint absence proof
 * (fm_session_lock_endpoint_gone, L687-702):
 *   - direct_pid: alive while harness PID exists (active, handing_off, or idle).
 *   - daemon_codex: line-1 acquiring shell PID is already dead (L830-833);
 *     daemon thread status "active" is live; status "idle" stays live until
 *     the recorded endpoint is proven gone (~predEndpointOpen).
 *)
RecordedOwnerLive ==
  CASE lockOwner = "none" -> FALSE
    [] lockOwner = "succ" -> succState = "active"
    [] lockOwner = "pred" ->
         IF predKind = "direct_pid"
         THEN predState \in {"active", "handing_off", "idle"}
         ELSE \/ predState \in {"active", "handing_off"}
              \/ (predState = "idle" /\ predEndpointOpen)

(* Mirrors fm_handoff_can_transfer (bin/fm-handoff-lib.sh:193-204). *)
HandoffCanTransfer ==
  /\ lockOwner = "pred"
  /\ predKind = "direct_pid"
  /\ claim = "live"
  /\ ack = "valid"

(* Ground-truth: the session that actually acked the order actively holds the lock. *)
ActualOrderOwnerHoldingActive ==
  \/ (orderActualOwner = "pred" /\ lockOwner = "pred" /\ predState \in {"active", "handing_off"})
  \/ (orderActualOwner = "succ" /\ lockOwner = "succ" /\ succState = "active")

(* On-disk check used by proposed cmd_sweep: recorded owner actively holds the lock. *)
RecordedOrderOwnerHoldingActive ==
  \/ (orderRecordedOwner = "pred" /\ lockOwner = "pred" /\ predState \in {"active", "handing_off"})
  \/ (orderRecordedOwner = "succ" /\ lockOwner = "succ" /\ succState = "active")

(* ---- Initial state ---- *)

Init ==
  /\ predKind \in PredKinds
  /\ predState = "active"
  /\ predEndpointOpen = TRUE
  /\ lockOwner = "pred"
  /\ claim = "none"
  /\ launchFailed = FALSE
  /\ ack = "none"
  /\ succState = "absent"
  /\ wdRestartRefused = FALSE
  /\ orderState = "none"
  /\ orderActualOwner = "none"
  /\ orderRecordedOwner = "none"
  /\ orderLease = "none"
  /\ orderStalled = FALSE
  /\ sweepRanWhileStalled = FALSE
  /\ sweepEscalated = FALSE

(* ---- Lock, handoff, and watchdog transitions ---- *)

(*
 * bin/fm-handoff-launch.sh:145-147, 409-475: requires a live POSIX process anchor
 * (predKind = "direct_pid"), writes state/.handoff-pending, spawns successor pane.
 *)
PredStartHandoff ==
  /\ predKind = "direct_pid"
  /\ predState = "active"
  /\ lockOwner = "pred"
  /\ succState = "absent"
  /\ claim = "none"
  /\ predState' = "handing_off"
  /\ claim' = "live"
  /\ launchFailed' = FALSE
  /\ ack' = "none"
  /\ succState' = "spawned"
  /\ UNCHANGED <<predKind, predEndpointOpen, lockOwner, wdRestartRefused,
                 orderState, orderActualOwner, orderRecordedOwner, orderLease,
                 orderStalled, sweepRanWhileStalled, sweepEscalated>>

(* bin/fm-handoff-ack.sh:29-60: successor validates live claim and writes ack. *)
SuccWriteAck ==
  /\ succState = "spawned"
  /\ claim = "live"
  /\ ack = "none"
  /\ lockOwner = "pred"
  /\ ack' = "valid"
  /\ UNCHANGED <<predKind, predState, predEndpointOpen, lockOwner, claim,
                 launchFailed, succState, wdRestartRefused, orderState,
                 orderActualOwner, orderRecordedOwner, orderLease,
                 orderStalled, sweepRanWhileStalled, sweepEscalated>>

(* bin/fm-handoff-ack.sh:63 + bin/fm-lock.sh:423-550: verified live lock transfer. *)
SuccCommitHandoffTransfer ==
  /\ succState = "spawned"
  /\ HandoffCanTransfer
  /\ lockOwner' = "succ"
  /\ succState' = "active"
  /\ claim' = "none"
  /\ wdRestartRefused' = FALSE
  /\ UNCHANGED <<predKind, predState, predEndpointOpen, launchFailed, ack,
                 orderState, orderActualOwner, orderRecordedOwner, orderLease,
                 orderStalled, sweepRanWhileStalled, sweepEscalated>>

(*
 * bin/fm-lock.sh:301-313, 490, 159-164: endpoint publication fails before
 * state/.lock is written; phase-1 restore_uncommitted_lock_session restores
 * state/.lock-session and leaves predecessor holding state/.lock.
 *)
SuccHandoffEndpointPublishFail ==
  /\ succState = "spawned"
  /\ HandoffCanTransfer
  /\ ack' = "none"
  /\ succState' = "blocked_ro"
  /\ UNCHANGED <<predKind, predState, predEndpointOpen, lockOwner, claim,
                 launchFailed, wdRestartRefused, orderState, orderActualOwner,
                 orderRecordedOwner, orderLease, orderStalled,
                 sweepRanWhileStalled, sweepEscalated>>

(* bin/fm-handoff-launch.sh:311-322 + bin/fm-handoff-close.sh:277-291: self-exit. *)
PredCloseAfterTransfer ==
  /\ predState = "handing_off"
  /\ lockOwner = "succ"
  /\ succState = "active"
  /\ predEndpointOpen = TRUE
  /\ predState' = "dead"
  /\ predEndpointOpen' = FALSE
  /\ UNCHANGED <<predKind, lockOwner, claim, launchFailed, ack, succState,
                 wdRestartRefused, orderState, orderActualOwner,
                 orderRecordedOwner, orderLease, orderStalled,
                 sweepRanWhileStalled, sweepEscalated>>

(*
 * bin/fm-handoff-launch.sh:291-305, 501-505, 53-55: deadline or interrupt
 * expires .handoff-pending and writes .handoff-launch-failed.
 * In current mode (FixFailedHandoffCleanup = FALSE), the spawned Orca pane is
 * left open; in proposed mode (TRUE), cleanup closes the unacknowledged pane.
 *)
HandoffLaunchFailTimeout ==
  /\ predState = "handing_off"
  /\ lockOwner = "pred"
  /\ claim = "live"
  /\ claim' = "expired"
  /\ ack' = "none"
  /\ launchFailed' = TRUE
  /\ succState' = IF FixFailedHandoffCleanup THEN "absent" ELSE succState
  /\ UNCHANGED <<predKind, predState, predEndpointOpen, lockOwner,
                 wdRestartRefused, orderState, orderActualOwner,
                 orderRecordedOwner, orderLease, orderStalled,
                 sweepRanWhileStalled, sweepEscalated>>

(*
 * bin/fm-handoff-trigger.sh:251-253: marker_launch_failed releases Stop gate.
 * Current mode leaves predecessor idle while still holding state/.lock;
 * proposed mode keeps the surviving primary active after cleanup.
 *)
PredStopGateReleaseAfterLaunchFail ==
  /\ predState = "handing_off"
  /\ lockOwner = "pred"
  /\ launchFailed = TRUE
  /\ IF FixFailedHandoffCleanup
     THEN /\ predState' = "active"
          /\ claim' = "none"
          /\ launchFailed' = FALSE
     ELSE /\ predState' = "idle"
          /\ UNCHANGED <<claim, launchFailed>>
  /\ UNCHANGED <<predKind, predEndpointOpen, lockOwner, ack, succState,
                 wdRestartRefused, orderState, orderActualOwner,
                 orderRecordedOwner, orderLease, orderStalled,
                 sweepRanWhileStalled, sweepEscalated>>

(*
 * Proposed fix: explicit voluntary lock release (absent in bin/fm-lock.sh:64-68)
 * when a predecessor retires instead of continuing active supervision.
 *)
PredVoluntaryRelinquish ==
  /\ FixFailedHandoffCleanup
  /\ predState \in {"handing_off", "idle"}
  /\ lockOwner = "pred"
  /\ lockOwner' = "none"
  /\ predState' = "retired"
  /\ predEndpointOpen' = FALSE
  /\ claim' = "none"
  /\ launchFailed' = FALSE
  /\ wdRestartRefused' = FALSE
  /\ UNCHANGED <<predKind, ack, succState, orderState, orderActualOwner,
                 orderRecordedOwner, orderLease, orderStalled,
                 sweepRanWhileStalled, sweepEscalated>>

(* Normal turn end: primary becomes idle while waiting between wakes. *)
PredGoIdle ==
  /\ predState = "active"
  /\ lockOwner = "pred"
  /\ succState = "absent"
  /\ predState' = "idle"
  /\ UNCHANGED <<predKind, predEndpointOpen, lockOwner, claim, launchFailed,
                 ack, succState, wdRestartRefused, orderState,
                 orderActualOwner, orderRecordedOwner, orderLease,
                 orderStalled, sweepRanWhileStalled, sweepEscalated>>

(* Idle primary receives a new wake/prompt and resumes active execution. *)
PredResumeActive ==
  /\ predState = "idle"
  /\ lockOwner = "pred"
  /\ succState = "absent"
  /\ predState' = "active"
  /\ wdRestartRefused' = FALSE
  /\ IF orderState = "acked_unfinished" /\ orderActualOwner = "pred"
     THEN /\ orderStalled' = FALSE
          /\ orderLease' = IF FixOrderAckLeaseSweep THEN "fresh" ELSE "none"
          /\ sweepRanWhileStalled' = FALSE
          /\ sweepEscalated' = FALSE
     ELSE UNCHANGED <<orderLease, orderStalled, sweepRanWhileStalled, sweepEscalated>>
  /\ UNCHANGED <<predKind, predEndpointOpen, lockOwner, claim, launchFailed,
                 ack, succState, orderState, orderActualOwner, orderRecordedOwner>>

(* Predecessor process crashes or exits and its endpoint closes. *)
PredCrashDie ==
  /\ predState \in {"active", "handing_off", "idle"}
  /\ lockOwner = "pred"
  /\ predState' = "dead"
  /\ predEndpointOpen' = FALSE
  /\ wdRestartRefused' = FALSE
  /\ UNCHANGED <<predKind, lockOwner, claim, launchFailed, ack, succState,
                 orderState, orderActualOwner, orderRecordedOwner, orderLease,
                 orderStalled, sweepRanWhileStalled, sweepEscalated>>

(*
 * bin/fm-watchdog.sh:416-444 (wd_read_owner), L1429 (wd_restart_available),
 * L1541, L1550-1568 (wd_restart_run):
 *   - For direct_pid: O_ALIVE=1 and O_INSTANCE=match; wd_restart_run kills
 *     O_LOCK_PID with SIGTERM (L1550-1558) and launches a successor (L1560-1568).
 *   - For daemon_codex in current mode (FixWatchdogCloseEndpoint = FALSE):
 *     line-1 acquiring PID already exited (bin/fm-session-lock-lib.sh:830-833),
 *     but fm_session_lock_recorded_owner_live returns HELD while idle + open
 *     endpoint (L712-717). wd_read_owner (L436-438) forces O_ALIVE=1 and
 *     O_INSTANCE=mismatch, so wd_restart_available (L1429) and wd_restart_run
 *     (L1541) refuse the restart (wdRestartRefused' = TRUE), leaving the idle
 *     daemon primary wedged without spawning a successor.
 *   - For daemon_codex in proposed mode (FixWatchdogCloseEndpoint = TRUE):
 *     watchdog closes the recorded predecessor endpoint by handle and verifies
 *     fm_session_lock_endpoint_gone before spawning the successor.
 *)
WatchdogAttemptRestartIdlePred ==
  /\ predState = "idle"
  /\ lockOwner = "pred"
  /\ succState = "absent"
  /\ claim /= "live"
  /\ ~wdRestartRefused
  /\ IF predKind = "direct_pid" \/ FixWatchdogCloseEndpoint
     THEN /\ predState' = "dead"
          /\ predEndpointOpen' = FALSE
          /\ succState' = "spawned"
          /\ wdRestartRefused' = FALSE
          /\ claim' = "none"
          /\ ack' = "none"
          /\ launchFailed' = FALSE
     ELSE /\ wdRestartRefused' = TRUE
          /\ UNCHANGED <<predState, predEndpointOpen, succState,
                         claim, ack, launchFailed>>
  /\ UNCHANGED <<predKind, lockOwner, orderState, orderActualOwner,
                 orderRecordedOwner, orderLease, orderStalled,
                 sweepRanWhileStalled, sweepEscalated>>

(*
 * After watchdog refuses to restart an idle daemon_codex primary, an operator
 * launches a fresh successor terminal while the predecessor endpoint is still open.
 *)
ManualRecoveryLaunchAfterWdRefusal ==
  /\ wdRestartRefused = TRUE
  /\ predState = "idle"
  /\ lockOwner = "pred"
  /\ succState = "absent"
  /\ succState' = "spawned"
  /\ UNCHANGED <<predKind, predState, predEndpointOpen, lockOwner, claim,
                 launchFailed, ack, wdRestartRefused, orderState,
                 orderActualOwner, orderRecordedOwner, orderLease,
                 orderStalled, sweepRanWhileStalled, sweepEscalated>>

(*
 * bin/fm-lock.sh:417-550: spawned successor runs fm-session-start.sh -> fm-lock.sh
 * without a valid live handoff claim/ack. Reclaims if ~RecordedOwnerLive;
 * otherwise refuse_live_owner (L423-425, L454-456) traps successor read-only.
 *)
SuccSessionStartAcquireLock ==
  /\ succState = "spawned"
  /\ ~HandoffCanTransfer
  /\ IF ~RecordedOwnerLive
     THEN /\ lockOwner' = "succ"
          /\ succState' = "active"
          /\ claim' = "none"
          /\ ack' = "none"
          /\ wdRestartRefused' = FALSE
     ELSE /\ succState' = "blocked_ro"
          /\ UNCHANGED <<lockOwner, claim, ack, wdRestartRefused>>
  /\ UNCHANGED <<predKind, predState, predEndpointOpen, launchFailed,
                 orderState, orderActualOwner, orderRecordedOwner, orderLease,
                 orderStalled, sweepRanWhileStalled, sweepEscalated>>

(* Blocked successor retries acquisition once the lock becomes reclaimable. *)
SuccBlockedRetryAcquire ==
  /\ succState = "blocked_ro"
  /\ ~RecordedOwnerLive
  /\ lockOwner' = "succ"
  /\ succState' = "active"
  /\ claim' = "none"
  /\ ack' = "none"
  /\ wdRestartRefused' = FALSE
  /\ UNCHANGED <<predKind, predState, predEndpointOpen, launchFailed,
                 orderState, orderActualOwner, orderRecordedOwner, orderLease,
                 orderStalled, sweepRanWhileStalled, sweepEscalated>>

(* Negative control only: unauthorized lock steal when EnforceHandoffNonce = FALSE. *)
SuccUnauthorizedSteal ==
  /\ ~EnforceHandoffNonce
  /\ predState = "active"
  /\ lockOwner = "pred"
  /\ succState = "absent"
  /\ lockOwner' = "succ"
  /\ succState' = "active"
  /\ UNCHANGED <<predKind, predState, predEndpointOpen, claim, launchFailed,
                 ack, wdRestartRefused, orderState, orderActualOwner,
                 orderRecordedOwner, orderLease, orderStalled,
                 sweepRanWhileStalled, sweepEscalated>>

(* ---- Durable order transitions (bin/fm-order.sh) ---- *)

(* bin/fm-order.sh:476 (cmd_send): create durable order in pending/. *)
OrderSend ==
  /\ orderState = "none"
  /\ orderState' = "pending"
  /\ orderActualOwner' = "none"
  /\ orderRecordedOwner' = "none"
  /\ orderLease' = "none"
  /\ orderStalled' = FALSE
  /\ sweepRanWhileStalled' = FALSE
  /\ sweepEscalated' = FALSE
  /\ UNCHANGED <<predKind, predState, predEndpointOpen, lockOwner, claim,
                 launchFailed, ack, succState, wdRestartRefused>>

(*
 * bin/fm-order.sh:643-661 (cmd_ack): predecessor moves pending -> acked/.
 * Current mode records neither owner session nor lease; proposed mode binds
 * orderRecordedOwner = "pred" and orderLease = "fresh".
 *)
OrderAckByPred ==
  /\ orderState = "pending"
  /\ lockOwner = "pred"
  /\ predState = "active"
  /\ orderState' = "acked_unfinished"
  /\ orderActualOwner' = "pred"
  /\ orderRecordedOwner' = IF FixOrderAckLeaseSweep THEN "pred" ELSE "none"
  /\ orderLease' = IF FixOrderAckLeaseSweep THEN "fresh" ELSE "none"
  /\ orderStalled' = FALSE
  /\ sweepRanWhileStalled' = FALSE
  /\ sweepEscalated' = FALSE
  /\ UNCHANGED <<predKind, predState, predEndpointOpen, lockOwner, claim,
                 launchFailed, ack, succState, wdRestartRefused>>

(* bin/fm-order.sh:643-661 (cmd_ack): active successor moves pending -> acked/. *)
OrderAckBySucc ==
  /\ orderState = "pending"
  /\ lockOwner = "succ"
  /\ succState = "active"
  /\ orderState' = "acked_unfinished"
  /\ orderActualOwner' = "succ"
  /\ orderRecordedOwner' = IF FixOrderAckLeaseSweep THEN "succ" ELSE "none"
  /\ orderLease' = IF FixOrderAckLeaseSweep THEN "fresh" ELSE "none"
  /\ orderStalled' = FALSE
  /\ sweepRanWhileStalled' = FALSE
  /\ sweepEscalated' = FALSE
  /\ UNCHANGED <<predKind, predState, predEndpointOpen, lockOwner, claim,
                 launchFailed, ack, succState, wdRestartRefused>>

(*
 * Time elapses while an acked-unfinished order's actual owner is no longer
 * actively holding the fleet lock (idle, retired, dead, or superseded).
 * In current mode, bin/fm-order.sh:806-815 (cmd_verify) still exits 0 ("acked")
 * and no lease metadata exists; in proposed mode, the fresh lease expires to stale.
 *)
OrderStall ==
  /\ orderState = "acked_unfinished"
  /\ ~ActualOrderOwnerHoldingActive
  /\ ~orderStalled
  /\ orderStalled' = TRUE
  /\ orderLease' = IF orderLease = "fresh" THEN "stale" ELSE orderLease
  /\ UNCHANGED <<predKind, predState, predEndpointOpen, lockOwner, claim,
                 launchFailed, ack, succState, wdRestartRefused, orderState,
                 orderActualOwner, orderRecordedOwner,
                 sweepRanWhileStalled, sweepEscalated>>

(*
 * bin/fm-order.sh:961-998 (cmd_sweep) running while an acked order is still
 * actively worked: leaves the order untouched (no false escalation or duplicate).
 *)
OrderSweepWhileActive ==
  /\ orderState = "acked_unfinished"
  /\ ActualOrderOwnerHoldingActive
  /\ IF FixOrderAckLeaseSweep
        /\ orderRecordedOwner /= "none"
        /\ orderLease = "stale"
        /\ ~RecordedOrderOwnerHoldingActive
     THEN /\ sweepEscalated' = TRUE
     ELSE UNCHANGED <<sweepEscalated>>
  /\ UNCHANGED <<predKind, predState, predEndpointOpen, lockOwner, claim,
                 launchFailed, ack, succState, wdRestartRefused, orderState,
                 orderActualOwner, orderRecordedOwner, orderLease,
                 orderStalled, sweepRanWhileStalled>>

(*
 * bin/fm-order.sh:961-998 (cmd_sweep) running while an acked order is stalled:
 *   - Current mode (FixOrderAckLeaseSweep = FALSE): L979 skips every non-pending
 *     order (`[ "$state" = pending ] || continue`); order remains acked_unfinished
 *     with sweepRanWhileStalled = TRUE and sweepEscalated = FALSE.
 *   - Proposed mode (FixOrderAckLeaseSweep = TRUE): inspects on-disk metadata
 *     (orderRecordedOwner /= "none" /\ orderLease = "stale" /\ ~RecordedOrderOwnerHoldingActive)
 *     and recovers the stranded order by re-queuing it to pending/ with
 *     sweepEscalated = TRUE so the active primary or successor can pick it up.
 *)
OrderSweepWhileStalled ==
  /\ orderState = "acked_unfinished"
  /\ orderStalled = TRUE
  /\ ~sweepRanWhileStalled
  /\ IF FixOrderAckLeaseSweep
        /\ orderRecordedOwner /= "none"
        /\ orderLease = "stale"
        /\ ~RecordedOrderOwnerHoldingActive
     THEN /\ orderState' = "pending"
          /\ orderActualOwner' = "none"
          /\ orderRecordedOwner' = "none"
          /\ orderLease' = "none"
          /\ orderStalled' = FALSE
          /\ sweepRanWhileStalled' = FALSE
          /\ sweepEscalated' = TRUE
     ELSE /\ sweepRanWhileStalled' = TRUE
          /\ UNCHANGED <<orderState, orderActualOwner, orderRecordedOwner,
                         orderLease, orderStalled, sweepEscalated>>
  /\ UNCHANGED <<predKind, predState, predEndpointOpen, lockOwner, claim,
                 launchFailed, ack, succState, wdRestartRefused>>

(* bin/fm-order.sh:685-717 (cmd_finish): predecessor completes order as done/parked. *)
OrderFinishByPred ==
  /\ orderState = "acked_unfinished"
  /\ lockOwner = "pred"
  /\ predState \in {"active", "handing_off"}
  /\ orderState' \in {"done", "parked"}
  /\ orderLease' = "none"
  /\ orderStalled' = FALSE
  /\ sweepRanWhileStalled' = FALSE
  /\ sweepEscalated' = FALSE
  /\ UNCHANGED <<predKind, predState, predEndpointOpen, lockOwner, claim,
                 launchFailed, ack, succState, wdRestartRefused,
                 orderActualOwner, orderRecordedOwner>>

(* bin/fm-order.sh:685-717 (cmd_finish): active successor completes order as done/parked. *)
OrderFinishBySucc ==
  /\ orderState = "acked_unfinished"
  /\ lockOwner = "succ"
  /\ succState = "active"
  /\ orderState' \in {"done", "parked"}
  /\ orderLease' = "none"
  /\ orderStalled' = FALSE
  /\ sweepRanWhileStalled' = FALSE
  /\ sweepEscalated' = FALSE
  /\ UNCHANGED <<predKind, predState, predEndpointOpen, lockOwner, claim,
                 launchFailed, ack, succState, wdRestartRefused,
                 orderActualOwner, orderRecordedOwner>>

(* ---- Next-state relation and specification ---- *)

Next ==
  \/ PredStartHandoff
  \/ SuccWriteAck
  \/ SuccCommitHandoffTransfer
  \/ SuccHandoffEndpointPublishFail
  \/ PredCloseAfterTransfer
  \/ HandoffLaunchFailTimeout
  \/ PredStopGateReleaseAfterLaunchFail
  \/ PredVoluntaryRelinquish
  \/ PredGoIdle
  \/ PredResumeActive
  \/ PredCrashDie
  \/ WatchdogAttemptRestartIdlePred
  \/ ManualRecoveryLaunchAfterWdRefusal
  \/ SuccSessionStartAcquireLock
  \/ SuccBlockedRetryAcquire
  \/ SuccUnauthorizedSteal
  \/ OrderSend
  \/ OrderAckByPred
  \/ OrderAckBySucc
  \/ OrderStall
  \/ OrderSweepWhileActive
  \/ OrderSweepWhileStalled
  \/ OrderFinishByPred
  \/ OrderFinishBySucc

Spec == Init /\ [][Next]_vars

(* ---- Safety, liveness-boundary, and action invariants ---- *)

(* Safety 1: Predecessor and successor are never simultaneously active. *)
Inv_MutualExclusion ==
  ~(predState = "active" /\ succState = "active")

(* Safety 2: Every active primary session holds the authoritative fleet lock. *)
Inv_ActiveImpliesLockOwner ==
  /\ (predState = "active" => lockOwner = "pred")
  /\ (succState = "active" => lockOwner = "succ")

(*
 * Liveness boundary 1 (Bugs A & B2): An idle predecessor holding state/.lock
 * must never trap a spawned successor in blocked_ro.
 *)
Inv_NoIdlePredecessorBlocksSuccessor ==
  ~(predState = "idle" /\ lockOwner = "pred" /\ succState = "blocked_ro")

(*
 * Liveness boundary 2 (Bug B1): Watchdog restart of an idle daemon_codex
 * primary must not refuse on line-1 PID instance mismatch while the endpoint
 * keeps the lock held.
 *)
Inv_WatchdogCanRecoverIdleDaemon ==
  ~(predKind = "daemon_codex"
    /\ predState = "idle"
    /\ lockOwner = "pred"
    /\ wdRestartRefused)

(*
 * Liveness boundary 3 (Bug C): A stalled acked-unfinished order whose owner is
 * no longer actively holding the lock must not be silently ignored by sweep.
 *)
Inv_NoAckedOrderBlackHole ==
  ~(orderState = "acked_unfinished"
    /\ orderStalled
    /\ sweepRanWhileStalled
    /\ ~sweepEscalated)

(*
 * Safety 3: Sweep must never escalate an acked order whose actual owner is
 * actively holding the fleet lock.
 *)
Inv_NoFalseEscalationOfActiveOrder ==
  ~(orderState = "acked_unfinished"
    /\ ActualOrderOwnerHoldingActive
    /\ sweepEscalated)

(* Action property: terminal order states (done, parked) never regress. *)
Prop_OrderTerminalMonotonic ==
  [][orderState \in {"done", "parked"} => orderState' = orderState]_vars

====
