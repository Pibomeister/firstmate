#!/usr/bin/env bash
# shellcheck disable=SC2034 # Probe/relaunch output globals are read by sourcing callers.
# fm-secondmate-liveness-lib.sh - shared persistent-secondmate endpoint liveness
# probing and recovery. bin/fm-bootstrap.sh owns the session-start sweep and
# bin/fm-watch.sh owns the ordinary-supervision poll tick; both drive this
# library so classification handling and the guarded relaunch path stay
# single-sourced here.
#
# A secondmate's recorded endpoint is the tmux window, herdr pane, T3 thread,
# or remote peer it runs in. Probing classifies that endpoint through the owning
# backend adapter's fm_backend_agent_state (local) or the remote control script's
# state verb (remote), which returns one of:
#
#   alive       - a primary-agent runtime is positively running
#   dead        - no agent remains in a pane, or T3 reports a failed run
#   missing     - the endpoint itself is gone
#   ambiguous   - backend inventory could not prove either way
#   unreadable  - backend state could not be retrieved or parsed
#   unverified  - the endpoint is recorded under a session this home does not
#                 own, so probing is not authorized
#
# Only `dead` and `missing` authorize recovery. The probe and recovery functions
# below own whether that means resuming the endpoint or proving its close before
# replacement; docs/t3code-backend.md owns T3's native status meanings.
# `ambiguous`, `unreadable`, and `unverified` leave the endpoint untouched -
# relaunching on inconclusive evidence could create a second endpoint beside a
# live one - and an unreachable remote host is never evidence of death, so a
# remote route is never replaced by a local endpoint.
#
# Replacement relaunch goes through `bin/fm-spawn.sh <id> --secondmate` with
# FM_SPAWN_NO_GUARD=1, the same guarded path every recovery uses. A local mate
# normally keeps its recorded backend. Automatic recovery of local tmux and
# Herdr mates requires active ledger work and uses tmux, leaving Herdr panes
# untouched. Explicit lifecycle restart keeps its original backend and scope.
# That path re-resolves placement from the
# task's own metadata and registry route, so a
# remote mate is relaunched on its recorded remote host through bin/fm-on.sh -
# never as a local replacement - behind fm-spawn's own readiness gate and
# per-task spawn lock.
#
# Modes:
#   full - session-start sweep: remote routes run the full readiness repair
#          sequence before probing, and an alive remote route is revalidated
#          (route readable, backend matches the recorded one) so the sweep
#          reports drift.
#   poll - watcher tick: remote routes take one read-only state probe per
#          check; repair still happens, but inside fm-spawn's launch gate only
#          when a relaunch is actually authorized.
#
# Concurrency: fm_secondmate_liveness_lock serializes probe+kill+relaunch per
# task across the bootstrap sweep and the watcher tick, so a concurrent
# relaunch can never be observed mid-flight as a dead endpoint and killed.
# A separate per-home lock serializes relaunches of different mates, since each
# fresh spawn owns the same task-set lock. The watcher uses its spawn timeout
# as the lock-wait bound; an untimed sweep defaults to 600 seconds.
# A relaunch also holds the mate's lifecycle lock (state/.control-<id>.lock,
# the one bin/fm-control.sh holds through every lifecycle action, and
# bin/fm-remote-secondmate-relaunch.sh and a fresh bin/fm-spawn.sh
# --secondmate spawn hold for theirs) from a re-read of the endpoint to the end
# of the respawn, so automatic recovery and a lifecycle action never act on one
# mate at once. The respawn it starts runs under this hold rather than taking
# the lock again. That lock is only tried, never waited on: a busy lock or a
# re-read that is no longer relaunchable defers the relaunch with nothing
# closed, and the next check decides again, except the t3code unproved-close
# re-read fm_secondmate_liveness_relaunch records as a failed attempt.
# Lock order is liveness, per-home relaunch, lifecycle; bin/fm-teardown.sh
# takes lifecycle before liveness, and both sides only try the second lock.
# The attempt ledger (.secondmate-relaunch-<id>, one line per attempt plus one
# per outcome) is both the durable relaunch record and the input to the
# watcher's relaunch bound; teardown removes it.

set -u

FM_SM_LIVE_LIB_DIR=${BASH_SOURCE[0]%/*}
[ "$FM_SM_LIVE_LIB_DIR" != "${BASH_SOURCE[0]}" ] || FM_SM_LIVE_LIB_DIR=.
case "$FM_SM_LIVE_LIB_DIR" in
  /*)
    case "$FM_SM_LIVE_LIB_DIR" in
      */.|*/..|*/./*|*/../*) FM_SM_LIVE_LIB_DIR="$(CDPATH='' cd -- "$FM_SM_LIVE_LIB_DIR" && pwd -P)" ;;
      *) FM_SM_LIVE_LIB_DIR=${FM_SM_LIVE_LIB_DIR%/} ;;
    esac ;;
  *) FM_SM_LIVE_LIB_DIR="$(CDPATH='' cd -- "$FM_SM_LIVE_LIB_DIR" && pwd -P)" ;;
esac

# shellcheck source=bin/fm-backend.sh
. "$FM_SM_LIVE_LIB_DIR/fm-backend.sh"
# shellcheck source=bin/fm-remote-readiness-lib.sh
. "$FM_SM_LIVE_LIB_DIR/fm-remote-readiness-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$FM_SM_LIVE_LIB_DIR/fm-timeout-lib.sh"

# Per-task probe+kill+relaunch serialization. A busy lock means another
# supervisor (the other sweep, or a racing tick) is mid-episode on this mate;
# callers skip and let that episode finish rather than probe a moving target.
# The lock helpers live in bin/fm-wake-lib.sh, which creates the state
# directory when sourced; load it only when a lock is actually taken so that
# sourcing this library stays side-effect free for read-only bootstrap runs.
fm_sm_live_require_locks() {
  command -v fm_lock_try_acquire >/dev/null 2>&1 && return 0
  # shellcheck source=bin/fm-wake-lib.sh
  . "$FM_SM_LIVE_LIB_DIR/fm-wake-lib.sh"
}

fm_secondmate_liveness_lock() {  # <id>
  fm_sm_live_require_locks || return 1
  fm_lock_try_acquire "$STATE/.secondmate-liveness-$1.lock"
}

fm_secondmate_liveness_unlock() {  # <id>
  fm_sm_live_require_locks || return 0
  fm_lock_release "$STATE/.secondmate-liveness-$1.lock" 2>/dev/null || true
}

fm_sm_live_first_line() {
  printf '%s\n' "$1" | sed -n '1s/[[:space:]]\{1,\}/ /g;1p'
}

# One line per relaunch attempt and one per outcome, keyed by epoch, plus a
# `rearmed` row when a live probe lifts a parked mate. The watcher bound counts
# `attempt` rows inside its window and after the last `rearmed` row; the whole
# file is the durable per-mate relaunch record the captain can count to see
# frequency. Fails when the row cannot be appended.
fm_secondmate_liveness_ledger_add() {  # <id> <attempt|relaunched|failed|rearmed>
  printf '%s\t%s\n' "$(date +%s)" "$2" >> "$STATE/.secondmate-relaunch-$1" 2>/dev/null
}

# Count of attempt rows no older than <window-secs> that follow the last
# `rearmed` row. An absent ledger counts
# zero; an existing ledger that cannot be read fails rather than counting zero.
fm_secondmate_liveness_recent_attempts() {  # <id> <window-secs>
  local id=$1 window=$2 now cutoff ledger
  ledger="$STATE/.secondmate-relaunch-$id"
  if [ ! -e "$ledger" ] && [ ! -L "$ledger" ]; then
    printf '0\n'
    return 0
  fi
  now=$(date +%s)
  cutoff=$((now - window))
  awk -F '\t' -v cutoff="$cutoff" \
    '$2 == "rearmed" { n = 0; next } $1 ~ /^[0-9]+$/ && $1 >= cutoff && $2 == "attempt" { n++ } END { print n + 0 }' \
    "$ledger" 2>/dev/null
}

# A stopped Herdr server can retain its panes. Report only an explicit
# pane_not_found from the recorded local session, never a transport error.
fm_sm_live_report_ghost() {
  local meta=$1 target backend
  fm_backend_of_meta_into backend "$meta"
  [ "$backend" = herdr ] || return 0
  [ -z "$(fm_meta_get "$meta" remote_host)" ] || return 0
  target=$(fm_meta_get "$meta" window)
  fm_backend_source herdr && fm_backend_herdr_parse_target "$target" || return 0
  if [ "$(fm_run_timed_fn 5 fm_backend_herdr_pane_presence_state "$FM_BACKEND_HERDR_SESSION" "$FM_BACKEND_HERDR_PANE")" = dead ]; then
    printf 'SECONDMATE_LIVENESS: ghost Herdr pane: task=%s window=%s\n' "$2" "$target"
  fi
}

# Read the mate's own ledger, including its backend configuration. A held-only
# plan is parked. Missing or unreadable evidence never permits a launch.
fm_sm_live_active_work() {
  local meta=$1 id=$2 home plan
  # shellcheck source=bin/fm-secondmate-registry-lib.sh
  . "$FM_SM_LIVE_LIB_DIR/fm-secondmate-registry-lib.sh"
  secondmate_registry_line_for_id "${FM_DATA_OVERRIDE:-$FM_HOME/data}/secondmates.md" "$id" || return 1
  [ "$SECONDMATE_REGISTRY_REMOTE" = 0 ] || return 1
  home=$(fm_backend_meta_exact_value "$meta" home) || return 1
  [ -f "$meta" ] && [ ! -L "$meta" ] && [ "$(fm_backend_meta_exact_value "$meta" kind)" = secondmate ] || return 1
  [ "$home" -ef "$SECONDMATE_REGISTRY_HOME" ] && [ -d "$home/data" ] &&
    [ "$(cat "$home/.fm-secondmate-home" 2>/dev/null)" = "$id" ] || return 1
  plan=$(fm_run_timed 10 env FM_HOME="$home" FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    FM_STATE_OVERRIDE="$home/state" "$FM_SM_LIVE_LIB_DIR/fm-ledger.sh" plan --limit 1 2>/dev/null) || return 1
  grep -Eq '^project .+ active ready=' <<< "$plan"
}

# fm_secondmate_liveness_probe <meta> <id> <full|poll> [automatic=0]
#
# Read-only probe of one registered secondmate's recorded endpoint. Populates:
#
#   FM_SM_LIVE_STATUS  silent | alive | relaunchable | skipped; the relaunch
#                      below also sets deferred
#   FM_SM_LIVE_STATE   the raw classifier/state word
#   FM_SM_LIVE_KILL    1 when replacement requires closing a dead local pane
#                      or proving a missing T3 thread closed
#   FM_SM_LIVE_T3_TARGET  local T3 thread ID observed by this probe, else empty
#   FM_SM_LIVE_RESUME  1 when relaunch continues the endpoint in place instead
#                      of replacing it: a T3 thread whose last run failed is
#                      still readable and takes a new turn on its own
#                      transcript, so it is resumed, never replaced
#   FM_SM_LIVE_CAUSE   relaunch cause phrase, on relaunchable
#   FM_SM_LIVE_WHERE   backend=<b> or host=<h>, on relaunchable
#   FM_SM_LIVE_REASON  exact skip suffix, on skipped
#   FM_SM_LIVE_LINE    verbose already-live line body, on alive
#
# `silent` means no recorded endpoint or no confirmed active work for
# automatic recovery. Provisioning owns records without endpoints.
#
# The caller must hold fm_secondmate_liveness_lock for <id> whenever a
# relaunchable verdict could be acted on.
fm_secondmate_liveness_probe() {  # <meta> <id> <full|poll> [automatic=0]
  local meta=$1 id=$2 mode=$3
  FM_SM_LIVE_AUTOMATIC=${4:-0}
  FM_SM_LIVE_ROUTE=
  FM_SM_LIVE_STATUS=skipped FM_SM_LIVE_STATE=unknown FM_SM_LIVE_KILL=0 FM_SM_LIVE_RESUME=0
  FM_SM_LIVE_T3_TARGET=''
  FM_SM_LIVE_CAUSE='' FM_SM_LIVE_WHERE='' FM_SM_LIVE_REASON='' FM_SM_LIVE_LINE=''
  local window harness remote_host remote_rc out agent_state readiness_reason route_out remote_backend expected_remote_backend
  window=$(fm_meta_get "$meta" window)
  [ -n "$window" ] || { FM_SM_LIVE_STATUS=silent; return 0; }
  harness=$(fm_meta_get "$meta" harness)
  remote_host=$(fm_meta_get "$meta" remote_host)
  if [ -n "$remote_host" ]; then
    # A record written before rex existed carries no remote_backend; those
    # endpoints are herdr.
    expected_remote_backend=$(fm_meta_get "$meta" remote_backend)
    [ -n "$expected_remote_backend" ] || expected_remote_backend=herdr
    if [ "$mode" = full ]; then
      remote_rc=0
      fm_remote_readiness_ensure "$FM_SM_LIVE_LIB_DIR" "$id" "$expected_remote_backend" || remote_rc=$?
      if [ "$remote_rc" -eq 255 ]; then
        FM_SM_LIVE_REASON="remote host unavailable or endpoint state unknown; route preserved on $remote_host"
        return 0
      fi
      if [ "$remote_rc" -ne 0 ]; then
        readiness_reason=$(printf '%s\n' "$FM_REMOTE_READINESS_OUT" \
          | awk '/^check [^=]+=(fixable|human):|^action:|^error:/ { print; exit }')
        [ -n "$readiness_reason" ] || readiness_reason=$(fm_sm_live_first_line "$FM_REMOTE_READINESS_OUT")
        [ -n "$readiness_reason" ] || readiness_reason="unknown readiness failure"
        FM_SM_LIVE_REASON="remote readiness failed on $remote_host: $readiness_reason"
        return 0
      fi
    fi
    if out=$(FM_BLIP_READ=1 "$FM_SM_LIVE_LIB_DIR/fm-on.sh" "$id" fm-remote-secondmate-control.sh state "$id" < /dev/null 2>/dev/null); then
      remote_rc=0
    else
      remote_rc=$?
    fi
    if [ "$remote_rc" -eq 255 ]; then
      FM_SM_LIVE_REASON="remote host unavailable or endpoint state unknown; route preserved on $remote_host"
      return 0
    fi
    if [ "$remote_rc" -ne 0 ]; then
      FM_SM_LIVE_REASON="remote endpoint probe unreadable on $remote_host"
      return 0
    fi
    agent_state=$(printf '%s\n' "$out" | tail -1)
    FM_SM_LIVE_STATE=$agent_state
    case "$agent_state" in
      alive)
        if [ "$mode" = full ]; then
          if route_out=$(FM_BLIP_READ=1 "$FM_SM_LIVE_LIB_DIR/fm-on.sh" "$id" fm-remote-secondmate-control.sh route "$id" < /dev/null 2>/dev/null); then
            remote_rc=0
          else
            remote_rc=$?
          fi
          if [ "$remote_rc" -eq 255 ]; then
            FM_SM_LIVE_REASON="remote host unavailable or endpoint route unknown; route preserved on $remote_host"
            return 0
          fi
          if [ "$remote_rc" -ne 0 ]; then
            FM_SM_LIVE_REASON="alive remote endpoint route is unreadable on $remote_host; inspect and migrate or retire it explicitly"
            return 0
          fi
          remote_backend=$(printf '%s\n' "$route_out" | sed -n 's/^backend=//p' | tail -1)
          case "$remote_backend" in
            herdr | rex) ;;
            *)
              FM_SM_LIVE_REASON="alive remote endpoint is recorded on backend '${remote_backend:-missing}'; migrate or retire it explicitly"
              return 0
              ;;
          esac
          if [ "$remote_backend" != "$expected_remote_backend" ]; then
            FM_SM_LIVE_REASON="alive remote endpoint runs on backend '$remote_backend', but this home recorded '$expected_remote_backend'; migrate or retire it explicitly"
            return 0
          fi
        fi
        FM_SM_LIVE_STATUS=alive
        FM_SM_LIVE_LINE="remote secondmate $id already live (host=$remote_host)"
        ;;
      dead|missing)
        FM_SM_LIVE_STATUS=relaunchable
        FM_SM_LIVE_CAUSE="remote endpoint $agent_state on its configured host"
        FM_SM_LIVE_WHERE="host=$remote_host"
        ;;
      ambiguous|unreadable|unverified)
        FM_SM_LIVE_REASON="remote endpoint state is $agent_state on $remote_host"
        ;;
      *)
        FM_SM_LIVE_REASON="remote endpoint returned an invalid state"
        ;;
    esac
    return 0
  fi

  local backend target
  backend=$(fm_backend_of_meta "$meta")
  target=$(fm_backend_target_of_meta "$meta")
  [ -n "$target" ] || target="$window"
  [ "$backend" != t3code ] || FM_SM_LIVE_T3_TARGET=$target
  agent_state=$(fm_backend_agent_state "$backend" "$target" 2>/dev/null) || agent_state=unreadable
  case "$harness" in
    claude|codex|opencode|pi|pi-signed|grok|kimi|omp) ;;
    *)
      case "$agent_state" in dead|missing) agent_state=unverified-harness ;; esac
      ;;
  esac
  FM_SM_LIVE_STATE=$agent_state
  case "$agent_state" in
    alive)
      FM_SM_LIVE_STATUS=alive
      FM_SM_LIVE_LINE="secondmate $id already live (backend=$backend)"
      ;;
    dead|missing)
      FM_SM_LIVE_STATUS=relaunchable
      if [ "$agent_state" = dead ] && [ "$backend" = t3code ]; then
        FM_SM_LIVE_RESUME=1
        FM_SM_LIVE_CAUSE="a failed run on its still-readable T3 thread, resumed in place"
      elif [ "$agent_state" = dead ]; then
        FM_SM_LIVE_KILL=1
        FM_SM_LIVE_CAUSE="confirmed agent absence on existing endpoint"
      else
        # A T3 thread reads missing once archived, which T3 may still be
        # finishing; its idempotent kill re-proves the close before a
        # replacement thread is launched.
        [ "$backend" != t3code ] || FM_SM_LIVE_KILL=1
        FM_SM_LIVE_CAUSE="recorded endpoint confidently missing"
      fi
      if [ "$FM_SM_LIVE_AUTOMATIC" = 1 ] && { [ "$backend" = tmux ] || [ "$backend" = herdr ]; }; then
        # A missing Herdr registration alone cannot exclude a running
        # process. Require a shell-only pane before leaving one behind.
        if [ "$backend" = herdr ] && [ "$agent_state" = dead ]; then
          if ! fm_backend_source herdr || ! fm_backend_herdr_parse_target "$target" ||
            [ "$(fm_backend_herdr_pane_process_state "$FM_BACKEND_HERDR_SESSION" "$FM_BACKEND_HERDR_PANE")" != shell ]; then
            FM_SM_LIVE_STATUS=skipped
            FM_SM_LIVE_REASON="Herdr pane $target has no proven shell-only process tree"
            return 0
          fi
        fi
        if ! fm_sm_live_active_work "$meta" "$id"; then
          FM_SM_LIVE_STATUS=silent
          FM_SM_LIVE_REASON="no confirmed active work in the registered home"
          return 0
        fi
        FM_SM_LIVE_ROUTE=tmux
        if [ "$backend" = herdr ]; then
          FM_SM_LIVE_KILL=0
          FM_SM_LIVE_CAUSE="$FM_SM_LIVE_CAUSE on Herdr $target"
        fi
      fi
      FM_SM_LIVE_WHERE="backend=${FM_SM_LIVE_ROUTE:-$backend}"
      ;;
    ambiguous)
      FM_SM_LIVE_REASON="existing endpoint has ambiguous agent process (backend=$backend)"
      ;;
    unreadable)
      FM_SM_LIVE_REASON="endpoint probe unreadable (backend=$backend)"
      ;;
    unverified-harness)
      FM_SM_LIVE_REASON="recorded harness '$harness' is unverified for recovery (backend=$backend)"
      ;;
    *)
      FM_SM_LIVE_REASON="agent recovery classifier unverified (backend=$backend)"
      ;;
  esac
  return 0
}

# fm_secondmate_liveness_relaunch <meta> <id> [timeout-secs]
#
# Acts on a `relaunchable` probe verdict for <id>: takes the per-home relaunch
# lock and the mate's lifecycle lock, re-reads the endpoint under them, records
# the attempt, kills a confirmed-dead local endpoint if required
# (FM_SM_LIVE_KILL), runs the guarded spawn, then records its outcome.
# The kill and the spawn act only on that re-read, never on the caller's
# earlier probe. A busy lifecycle lock or a re-read that is not relaunchable
# is FM_SM_LIVE_STATUS=deferred with FM_SM_LIVE_REASON set and a return of 1:
# nothing is killed or spawned, no attempt is recorded, FM_SM_LIVE_STATE holds
# the re-read state when one was taken, and the caller treats it as a quiet
# wait for the next check, not as a failure.
# One exception applies when the probe found a missing T3 thread and the
# locked re-read finds that same thread unreadable. The read is the first
# step in proving closure, so record an attempt and a failed outcome without
# issuing a kill. An unreadable replacement still defers without spending
# the mate's relaunch budget.
# On t3code a close that cannot be proven stops there: the thread and its
# metadata stay as recorded, the verdict becomes skipped, and nothing is
# spawned, because a second thread beside a live one is the duplicate
# supervisor recovery must never create. Other backends keep their existing
# best-effort kill. FM_SM_LIVE_RESUME instead sends the endpoint's backend
# resume turn and spawns nothing.
# The header owns the lock-wait bounds. A positive timeout separately
# wraps the spawn in fm_run_timed so a watcher poll stays bounded; 124/137 mean
# the bound fired. Returns the spawn exit status; combined spawn output is in
# FM_SM_LIVE_OUT and the status in FM_SM_LIVE_RC. When the lock wait expires,
# the ledger cannot be read, or the attempt row cannot be appended, nothing is
# killed or spawned and no attempt is recorded: the verdict becomes
# FM_SM_LIVE_STATUS=skipped with FM_SM_LIVE_REASON set and this returns 1.
# Caller holds the liveness lock and owns reporting.
fm_secondmate_liveness_relaunch() {  # <meta> <id> [timeout-secs]
  local meta=$1 id=$2 timeout=${3:-} relaunch_lock control_lock wait_seconds recheck_reason rc=0
  local prior_status=$FM_SM_LIVE_STATUS prior_kill=$FM_SM_LIVE_KILL prior_target=$FM_SM_LIVE_T3_TARGET
  FM_SM_LIVE_OUT='' FM_SM_LIVE_RC=0
  if ! fm_secondmate_liveness_recent_attempts "$id" 0 >/dev/null; then
    FM_SM_LIVE_STATUS=skipped
    FM_SM_LIVE_REASON="relaunch ledger $STATE/.secondmate-relaunch-$id is unreadable; endpoint left $FM_SM_LIVE_STATE"
    FM_SM_LIVE_RC=1
    return 1
  fi
  fm_sm_live_require_locks || return 1
  relaunch_lock="$STATE/.secondmate-relaunch.lock"
  wait_seconds=${timeout:-600}
  if ! fm_lock_acquire_wait_bounded "$relaunch_lock" "$wait_seconds"; then
    FM_SM_LIVE_STATUS=skipped
    FM_SM_LIVE_REASON="another secondmate relaunch still owns the per-home relaunch lock after ${wait_seconds}s; endpoint left $FM_SM_LIVE_STATE"
    FM_SM_LIVE_RC=1
    return 1
  fi
  control_lock="$STATE/.control-$id.lock"
  if ! fm_lock_try_acquire "$control_lock"; then
    fm_lock_release "$relaunch_lock" || true
    FM_SM_LIVE_STATUS=deferred
    FM_SM_LIVE_REASON="another lifecycle action is running for $id; endpoint left $FM_SM_LIVE_STATE and nothing was closed"
    FM_SM_LIVE_RC=1
    return 1
  fi
  fm_secondmate_liveness_probe "$meta" "$id" poll "$FM_SM_LIVE_AUTOMATIC"
  if [ "$FM_SM_LIVE_STATUS" != relaunchable ]; then
    recheck_reason=$FM_SM_LIVE_REASON
    if [ "$prior_status" = relaunchable ] && [ "$prior_kill" = 1 ] \
      && [ -n "$prior_target" ] && [ "$FM_SM_LIVE_STATE" = unreadable ] \
      && [ "$FM_SM_LIVE_T3_TARGET" = "$prior_target" ]; then
      if ! fm_secondmate_liveness_ledger_add "$id" attempt; then
        fm_lock_release "$control_lock" || true
        fm_lock_release "$relaunch_lock" || true
        FM_SM_LIVE_STATUS=skipped
        FM_SM_LIVE_REASON="relaunch ledger $STATE/.secondmate-relaunch-$id is unwritable; endpoint left $FM_SM_LIVE_STATE"
        FM_SM_LIVE_RC=1
        return 1
      fi
      fm_secondmate_liveness_ledger_add "$id" failed || true
      FM_SM_LIVE_STATUS=skipped
      fm_lock_release "$control_lock" || true
      fm_lock_release "$relaunch_lock" || true
      FM_SM_LIVE_REASON="could not prove the old t3code endpoint $prior_target closed; it and its record are left in place, not replaced"
      FM_SM_LIVE_RC=1
      return 1
    fi
    fm_lock_release "$control_lock" || true
    fm_lock_release "$relaunch_lock" || true
    FM_SM_LIVE_STATUS=deferred
    FM_SM_LIVE_REASON="endpoint read '$FM_SM_LIVE_STATE' when re-read under its lifecycle lock${recheck_reason:+ ($recheck_reason)}; nothing was closed or relaunched"
    FM_SM_LIVE_RC=1
    return 1
  fi
  if ! fm_secondmate_liveness_ledger_add "$id" attempt; then
    fm_lock_release "$control_lock" || true
    fm_lock_release "$relaunch_lock" || true
    FM_SM_LIVE_STATUS=skipped
    FM_SM_LIVE_REASON="relaunch ledger $STATE/.secondmate-relaunch-$id is unwritable; endpoint left $FM_SM_LIVE_STATE"
    FM_SM_LIVE_RC=1
    return 1
  fi
  if [ "$FM_SM_LIVE_KILL" = 1 ]; then
    local backend target window
    backend=$(fm_backend_of_meta "$meta")
    target=$(fm_backend_target_of_meta "$meta")
    if [ -z "$target" ]; then
      window=$(fm_meta_get "$meta" window)
      target=$window
    fi
    if [ "$backend" != t3code ]; then
      if [ -n "$target" ]; then
        if [ "$backend" = rex ]; then
          local home
          home=$(fm_meta_get "$meta" home)
          [ -n "$home" ] || home=$(fm_meta_get "$meta" worktree)
          ( unset FM_ROOT_OVERRIDE; FM_HOME="$home" FM_ROOT="$home" STATE="$home/state" fm_backend_kill "$backend" "$target" ) 2>/dev/null || true
        else
          fm_backend_kill "$backend" "$target" 2>/dev/null || true
        fi
      fi
    elif [ -n "$target" ] && ! fm_backend_kill "$backend" "$target" 2>/dev/null; then
      fm_secondmate_liveness_ledger_add "$id" failed || true
      FM_SM_LIVE_STATUS=skipped
      fm_lock_release "$control_lock" || true
      fm_lock_release "$relaunch_lock" || true
      FM_SM_LIVE_REASON="could not prove the old $backend endpoint $target closed; it and its record are left in place, not replaced"
      FM_SM_LIVE_RC=1
      return 1
    fi
  fi
  if [ "$FM_SM_LIVE_RESUME" = 1 ]; then
    local target
    target=$(fm_backend_target_of_meta "$meta")
    if fm_backend_source t3code && FM_SM_LIVE_OUT=$(fm_backend_t3code_resume_failed "$target" 2>&1); then
      fm_secondmate_liveness_ledger_add "$id" relaunched || true
    else
      rc=$?
      FM_SM_LIVE_RC=$rc
      fm_secondmate_liveness_ledger_add "$id" failed || true
    fi
    fm_lock_release "$control_lock" || true
    fm_lock_release "$relaunch_lock" || true
    return "$rc"
  fi
  # A remote mate's backend is its host's, so it is never pinned from here.
  local -a respawn_args=("$id" --secondmate)
  [ -n "$(fm_meta_get "$meta" remote_host)" ] || respawn_args+=(--backend "${FM_SM_LIVE_ROUTE:-$(fm_backend_of_meta "$meta")}")
  if [ -n "$timeout" ]; then
    FM_SM_LIVE_OUT=$(FM_SPAWN_NO_GUARD=1 fm_run_timed "$timeout" "$FM_ROOT/bin/fm-spawn.sh" "${respawn_args[@]}" 2>&1) || rc=$?
  else
    FM_SM_LIVE_OUT=$(FM_SPAWN_NO_GUARD=1 "$FM_ROOT/bin/fm-spawn.sh" "${respawn_args[@]}" 2>&1) || rc=$?
  fi
  FM_SM_LIVE_RC=$rc
  if [ "$rc" -eq 0 ]; then
    fm_secondmate_liveness_ledger_add "$id" relaunched || true
  else
    fm_secondmate_liveness_ledger_add "$id" failed || true
  fi
  fm_lock_release "$control_lock" || true
  fm_lock_release "$relaunch_lock" || true
  return "$rc"
}
