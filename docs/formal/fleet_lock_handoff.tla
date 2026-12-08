---- MODULE fleet_lock_handoff ----
(***************************************************************************
 * Formal TLA+ specification of Firstmate's fleet-lock handoff, watchdog
 * restart, and durable order pickup/ack/finish protocols.
 *
 * Grounded directly in origin/main:
 *   - bin/fm-lock.sh (acquire, verify, rollback, refuse_live_owner)
 *   - bin/fm-session-lock-lib.sh (owner liveness, daemon Codex thread state,
 *     Orca endpoint absence proof)
 *   - bin/fm-handoff-lib.sh (pending claim, ack validation, transfer check)
 *   - bin/fm-handoff-launch.sh (claim creation, launch, timeout cleanup)
 *   - bin/fm-handoff-ack.sh (successor ack and nonce-bound lock transfer)
 *   - bin/fm-handoff-close.sh (predecessor self-exit endpoint close)
 *   - bin/fm-handoff-trigger.sh (Stop gate release on launch failure)
 *   - bin/fm-watchdog.sh (wd_restart_run kill-TERM + successor spawn)
 *   - bin/fm-order.sh (send, ack, verify, finish, sweep)
 *
 * Executable mirror (zero-dependency Python 3 bounded BFS checker):
 *   tools/formal/check_fleet_lock_handoff.py
 *
 * Configuration flags (see docs/formal/fleet_lock_handoff.cfg):
 *   FixFailedHandoffCleanup  - FALSE models current origin/main (Bug A);
 *                              TRUE closes orphaned failed successor panes
 *                              and enables voluntary idle lock release.
 *   FixWatchdogCloseEndpoint - FALSE models current origin/main (Bug B);
 *                              TRUE closes the predecessor endpoint before
 *                              spawning a watchdog restart successor.
 *   FixOrderAckLeaseSweep    - FALSE models current origin/main (Bug C);
 *                              TRUE binds acked orders to owner + lease and
 *                              escalates stale acked orders in sweep.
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
  orderState,
  orderOwner,
  orderLease,
  sweepCheckedStale,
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
  orderState,
  orderOwner,
  orderLease,
  sweepCheckedStale,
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
  /\ orderState \in OrderStates
  /\ orderOwner \in LockOwners
  /\ orderLease \in OrderLeases
  /\ sweepCheckedStale \in BOOLEAN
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
  /\ claim = "live"
  /\ ack = "valid"

(* True while the session that acked the order actively holds the fleet lock. *)
OrderOwnerHoldingActive ==
  \/ (orderOwner = "pred" /\ lockOwner = "pred" /\ predState \in {"active", "handing_off"})
  \/ (orderOwner = "succ" /\ lockOwner = "succ" /\ succState = "active")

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
  /\ orderState = "none"
  /\ orderOwner = "none"
  /\ orderLease = "none"
  /\ sweepCheckedStale = FALSE
  /\ sweepEscalated = FALSE

(* ---- Lock and handoff transitions ---- *)

(* bin/fm-handoff-launch.sh:409-475: write .handoff-pending and spawn successor. *)
PredStartHandoff ==
  /\ predState = "active"
  /\ lockOwner = "pred"
  /\ succState = "absent"
  /\ claim = "none"
  /\ predState' = "handing_off"
  /\ claim' = "live"
  /\ launchFailed' = FALSE
  /\ ack' = "none"
  /\ succState' = "spawned"
  /\ UNCHANGED <<predKind, predEndpointOpen, lockOwner, orderState,
                 orderOwner, orderLease, sweepCheckedStale, sweepEscalated>>

(* bin/fm-handoff-ack.sh:29-60: successor validates live claim and writes ack. *)
SuccWriteAck ==
  /\ succState = "spawned"
  /\ claim = "live"
  /\ ack = "none"
  /\ lockOwner = "pred"
  /\ ack' = "valid"
  /\ UNCHANGED <<predKind, predState, predEndpointOpen, lockOwner, claim,
                 launchFailed, succState, orderState, orderOwner,
                 orderLease, sweepCheckedStale, sweepEscalated>>

(* bin/fm-handoff-ack.sh:63 + bin/fm-lock.sh:423-550: verified live lock transfer. *)
SuccCommitHandoffTransfer ==
  /\ succState = "spawned"
  /\ HandoffCanTransfer
  /\ lockOwner' = "succ"
  /\ succState' = "active"
  /\ claim' = "none"
  /\ UNCHANGED <<predKind, predState, predEndpointOpen, launchFailed, ack,
                 orderState, orderOwner, orderLease,
                 sweepCheckedStale, sweepEscalated>>

(*
 * bin/fm-lock.sh:301-313, 166-171: endpoint publication fails during handoff,
 * restore_uncommitted_lock_session rolls state/.lock back to predecessor.
 *)
SuccHandoffEndpointPublishFail ==
  /\ succState = "spawned"
  /\ HandoffCanTransfer
  /\ ack' = "none"
  /\ succState' = "blocked_ro"
  /\ UNCHANGED <<predKind, predState, predEndpointOpen, lockOwner, claim,
                 launchFailed, orderState, orderOwner, orderLease,
                 sweepCheckedStale, sweepEscalated>>

(* bin/fm-handoff-launch.sh:311-322 + bin/fm-handoff-close.sh:277-291: self-exit. *)
PredCloseAfterTransfer ==
  /\ predState = "handing_off"
  /\ lockOwner = "succ"
  /\ succState = "active"
  /\ predEndpointOpen = TRUE
  /\ predState' = "dead"
  /\ predEndpointOpen' = FALSE
  /\ UNCHANGED <<predKind, lockOwner, claim, launchFailed, ack, succState,
                 orderState, orderOwner, orderLease,
                 sweepCheckedStale, sweepEscalated>>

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
                 orderState, orderOwner, orderLease,
                 sweepCheckedStale, sweepEscalated>>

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
                 orderState, orderOwner, orderLease,
                 sweepCheckedStale, sweepEscalated>>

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
  /\ UNCHANGED <<predKind, ack, succState, orderState, orderOwner,
                 orderLease, sweepCheckedStale, sweepEscalated>>

(* Normal turn end: primary becomes idle while waiting between wakes. *)
PredGoIdle ==
  /\ predState = "active"
  /\ lockOwner = "pred"
  /\ succState = "absent"
  /\ predState' = "idle"
  /\ UNCHANGED <<predKind, predEndpointOpen, lockOwner, claim, launchFailed,
                 ack, succState, orderState, orderOwner, orderLease,
                 sweepCheckedStale, sweepEscalated>>

(* Idle primary receives a new wake/prompt and resumes active execution. *)
PredResumeActive ==
  /\ predState = "idle"
  /\ lockOwner = "pred"
  /\ succState = "absent"
  /\ predState' = "active"
  /\ IF orderState = "acked_unfinished" /\ orderOwner = "pred"
     THEN /\ orderLease' = "fresh"
          /\ sweepCheckedStale' = FALSE
          /\ sweepEscalated' = FALSE
     ELSE UNCHANGED <<orderLease, sweepCheckedStale, sweepEscalated>>
  /\ UNCHANGED <<predKind, predEndpointOpen, lockOwner, claim, launchFailed,
                 ack, succState, orderState, orderOwner>>

(* Predecessor process crashes or exits and its endpoint closes. *)
PredCrashDie ==
  /\ predState \in {"active", "handing_off", "idle"}
  /\ lockOwner = "pred"
  /\ predState' = "dead"
  /\ predEndpointOpen' = FALSE
  /\ UNCHANGED <<predKind, lockOwner, claim, launchFailed, ack, succState,
                 orderState, orderOwner, orderLease,
                 sweepCheckedStale, sweepEscalated>>

(*
 * bin/fm-watchdog.sh:1550-1568 (wd_restart_run):
 *   - Current mode sends kill -TERM to line-1 O_LOCK_PID and spawns successor.
 *     For direct_pid this stops the harness; for daemon_codex line-1 is the
 *     already-dead acquiring tool-shell PID (bin/fm-session-lock-lib.sh:830-833),
 *     so kill -TERM is a no-op and predEndpointOpen stays TRUE.
 *   - Proposed mode (FixWatchdogCloseEndpoint = TRUE) closes the predecessor
 *     endpoint and verifies endpoint absence before launching the successor.
 *)
WatchdogRestartIdlePred ==
  /\ predState = "idle"
  /\ lockOwner = "pred"
  /\ succState = "absent"
  /\ claim /= "live"
  /\ IF FixWatchdogCloseEndpoint \/ predKind = "direct_pid"
     THEN /\ predState' = "dead"
          /\ predEndpointOpen' = FALSE
     ELSE /\ predState' = "idle"
          /\ predEndpointOpen' = predEndpointOpen
  /\ succState' = "spawned"
  /\ claim' = "none"
  /\ ack' = "none"
  /\ launchFailed' = FALSE
  /\ UNCHANGED <<predKind, lockOwner, orderState, orderOwner, orderLease,
                 sweepCheckedStale, sweepEscalated>>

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
     ELSE /\ succState' = "blocked_ro"
          /\ UNCHANGED <<lockOwner, claim, ack>>
  /\ UNCHANGED <<predKind, predState, predEndpointOpen, launchFailed,
                 orderState, orderOwner, orderLease,
                 sweepCheckedStale, sweepEscalated>>

(* Blocked successor retries acquisition once the lock becomes reclaimable. *)
SuccBlockedRetryAcquire ==
  /\ succState = "blocked_ro"
  /\ ~RecordedOwnerLive
  /\ lockOwner' = "succ"
  /\ succState' = "active"
  /\ claim' = "none"
  /\ ack' = "none"
  /\ UNCHANGED <<predKind, predState, predEndpointOpen, launchFailed,
                 orderState, orderOwner, orderLease,
                 sweepCheckedStale, sweepEscalated>>

(* Negative control only: unauthorized lock steal when EnforceHandoffNonce = FALSE. *)
SuccUnauthorizedSteal ==
  /\ ~EnforceHandoffNonce
  /\ predState = "active"
  /\ lockOwner = "pred"
  /\ succState = "absent"
  /\ lockOwner' = "succ"
  /\ succState' = "active"
  /\ UNCHANGED <<predKind, predState, predEndpointOpen, claim, launchFailed,
                 ack, orderState, orderOwner, orderLease,
                 sweepCheckedStale, sweepEscalated>>

(* ---- Durable order transitions (bin/fm-order.sh) ---- *)

(* bin/fm-order.sh send: create durable order in pending/. *)
OrderSend ==
  /\ orderState = "none"
  /\ orderState' = "pending"
  /\ orderOwner' = "none"
  /\ orderLease' = "none"
  /\ sweepCheckedStale' = FALSE
  /\ sweepEscalated' = FALSE
  /\ UNCHANGED <<predKind, predState, predEndpointOpen, lockOwner, claim,
                 launchFailed, ack, succState>>

(* bin/fm-order.sh:643-661 (cmd_ack): predecessor moves pending -> acked. *)
OrderAckByPred ==
  /\ orderState = "pending"
  /\ lockOwner = "pred"
  /\ predState = "active"
  /\ orderState' = "acked_unfinished"
  /\ orderOwner' = "pred"
  /\ orderLease' = "fresh"
  /\ sweepCheckedStale' = FALSE
  /\ sweepEscalated' = FALSE
  /\ UNCHANGED <<predKind, predState, predEndpointOpen, lockOwner, claim,
                 launchFailed, ack, succState>>

(* bin/fm-order.sh:643-661 (cmd_ack): active successor moves pending -> acked. *)
OrderAckBySucc ==
  /\ orderState = "pending"
  /\ lockOwner = "succ"
  /\ succState = "active"
  /\ orderState' = "acked_unfinished"
  /\ orderOwner' = "succ"
  /\ orderLease' = "fresh"
  /\ sweepCheckedStale' = FALSE
  /\ sweepEscalated' = FALSE
  /\ UNCHANGED <<predKind, predState, predEndpointOpen, lockOwner, claim,
                 launchFailed, ack, succState>>

(*
 * Time elapses while an acked-unfinished order's owner is no longer actively
 * holding the fleet lock (idle, retired, dead, or superseded).
 * In current mode, bin/fm-order.sh:806-815 (cmd_verify) still exits 0 ("acked").
 *)
OrderAckLeaseExpire ==
  /\ orderState = "acked_unfinished"
  /\ orderLease = "fresh"
  /\ ~OrderOwnerHoldingActive
  /\ orderLease' = "stale"
  /\ UNCHANGED <<predKind, predState, predEndpointOpen, lockOwner, claim,
                 launchFailed, ack, succState, orderState, orderOwner,
                 sweepCheckedStale, sweepEscalated>>

(*
 * bin/fm-order.sh:961-998 (cmd_sweep):
 *   - Current mode (FixOrderAckLeaseSweep = FALSE): L979 skips every non-pending
 *     order (`[ "$state" = pending ] || continue`), leaving sweepEscalated FALSE.
 *   - Proposed mode (TRUE): sweep inspects stale acked-unfinished orders whose
 *     owner is idle/dead/changed and escalates or re-surfaces them.
 *)
OrderSweep ==
  /\ orderState = "acked_unfinished"
  /\ orderLease = "stale"
  /\ ~sweepCheckedStale
  /\ sweepCheckedStale' = TRUE
  /\ sweepEscalated' = FixOrderAckLeaseSweep
  /\ UNCHANGED <<predKind, predState, predEndpointOpen, lockOwner, claim,
                 launchFailed, ack, succState, orderState, orderOwner,
                 orderLease>>

(* bin/fm-order.sh:685-717 (cmd_finish): predecessor completes order as done/parked. *)
OrderFinishByPred ==
  /\ orderState = "acked_unfinished"
  /\ lockOwner = "pred"
  /\ predState \in {"active", "handing_off"}
  /\ orderState' \in {"done", "parked"}
  /\ orderLease' = "none"
  /\ sweepCheckedStale' = FALSE
  /\ sweepEscalated' = FALSE
  /\ UNCHANGED <<predKind, predState, predEndpointOpen, lockOwner, claim,
                 launchFailed, ack, succState, orderOwner>>

(* bin/fm-order.sh:685-717 (cmd_finish): active successor completes order as done/parked. *)
OrderFinishBySucc ==
  /\ orderState = "acked_unfinished"
  /\ lockOwner = "succ"
  /\ succState = "active"
  /\ orderState' \in {"done", "parked"}
  /\ orderLease' = "none"
  /\ sweepCheckedStale' = FALSE
  /\ sweepEscalated' = FALSE
  /\ UNCHANGED <<predKind, predState, predEndpointOpen, lockOwner, claim,
                 launchFailed, ack, succState, orderOwner>>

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
  \/ WatchdogRestartIdlePred
  \/ SuccSessionStartAcquireLock
  \/ SuccBlockedRetryAcquire
  \/ SuccUnauthorizedSteal
  \/ OrderSend
  \/ OrderAckByPred
  \/ OrderAckBySucc
  \/ OrderAckLeaseExpire
  \/ OrderSweep
  \/ OrderFinishByPred
  \/ OrderFinishBySucc

Spec == Init /\ [][Next]_vars

(* ---- Safety and liveness-boundary invariants ---- *)

(* Safety 1: Predecessor and successor are never simultaneously active. *)
Inv_MutualExclusion ==
  ~(predState = "active" /\ succState = "active")

(* Safety 2: Every active primary session holds the authoritative fleet lock. *)
Inv_ActiveImpliesLockOwner ==
  /\ (predState = "active" => lockOwner = "pred")
  /\ (succState = "active" => lockOwner = "succ")

(*
 * Liveness boundary 1 (Bugs A & B): An idle predecessor holding state/.lock
 * must never trap a spawned successor in blocked_ro.
 *)
Inv_NoIdlePredecessorBlocksSuccessor ==
  ~(predState = "idle" /\ lockOwner = "pred" /\ succState = "blocked_ro")

(*
 * Liveness boundary 2 (Bug C): A stale acked-unfinished order whose owner is
 * no longer actively holding the lock must not be silently ignored by sweep.
 *)
Inv_NoAckedOrderBlackHole ==
  ~(orderState = "acked_unfinished"
    /\ orderLease = "stale"
    /\ sweepCheckedStale
    /\ ~sweepEscalated)

====
