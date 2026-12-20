#!/usr/bin/env bash
# Safe, home-scoped (re-)arm of the firstmate watcher, with honest verification.
#
# The watcher (bin/fm-watch.sh) blocks until it has an actionable wake to
# surface, then prints one reason line and exits. While state/.afk exists the
# daemon owns triage and the watcher exits on every wake for the daemon to
# classify. Reliability depends on arming through a mechanism that SURVIVES the
# call and NOTIFIES on exit, so firstmate must run this script as the harness's
# own tracked background task (e.g. run_in_background), or - for a Claude
# primary - inside the Stop asyncRewake hook's foreground process tree
# (bin/fm-claude-stop-autoarm.sh), where the harness owns the process group and
# the hook's exit-2 rewake is the notification. Run it as its own standalone
# background task, never bundled onto the tail of another command.
# NEVER fire it and forget with a shell `&` inside another call: that backgrounded
# child is reaped when the call returns, leaving NO watcher running and a false
# "already running" off the dying process. That exact mistake silently took
# supervision down for ~30 minutes.
# FM_WATCH_GROK_CONTINUITY=1 opts this arm into the Grok continuity in docs/watcher-continuity.md.
# --detach-hold is the one hook-owned exception. The Codex Stop hook calls it
# and then returns. It uses the same detached --grok-hold successor as Grok
# continuity (set -m, nohup, disown), refuses while state/.afk exists, attaches
# when a healthy watcher already holds this home's lock, and exits after that
# successor is confirmed. It is not a shell & from a model command. The hold has
# no doorbell: its wakes stay queued until the next captain message starts a turn.
# FM_WATCH_MANAGED_HOLD=1 is the watchdog's foreground-owner variant: its
# watcher remains this arm's child after a wake, with no detached successor.
# Any other arm attached to such a managed-hold holder prints
# `check: rearm-resurface` and exits 0 once main has pending wake rows (outside
# away mode) instead of following it forever; with FM_WATCH_PREDECESSOR_ARM_PID
# set it reports only rows newer than the highest one pending at attach. That
# report does not wait for a fresh beacon: while the live holder's beacon is
# stale past the grace but still short of the stall bound - the window where a
# re-arm can neither attach as healthy nor evict - the attached arm keeps
# checking the queue, and a fresh arm attaches to the stale holding watcher
# under the same not-stalled proof instead of spawning a child its lock would
# only refuse.
# On a harness with a PreToolUse-equivalent hook, bin/fm-arm-pretool-check.sh
# applies the command-position policy before the command runs; see
# docs/arm-pretool-check.md for the blessed tree and deny reason codes. It is a
# pre-execution seatbelt, not a substitute for the verification here.
#
# This script forks the watcher as a tracked child, then VERIFIES the outcome
# before it settles in. It confirms a watcher process is genuinely alive AND the
# liveness beacon (state/.last-watcher-beat) is fresh within FM_GUARD_GRACE (the
# single source of truth, shared with fm-watch.sh and fm-guard.sh), and prints
# exactly one unambiguous status line:
#   watcher: started pid=<N> (beacon fresh)              - it launched one and confirmed it
#   watcher: attached pid=<N> (beacon <age>s)            - a live+fresh successor holds the lock;
#                                                          this arm attaches and follows it
#   watcher: FAILED - no live watcher with a fresh beacon  - could not confirm one
#   watcher: FAILED - cycle ended without an actionable reason
#                                                        - a clean cycle ended with no wake and no
#                                                          verified healthy successor
#   watcher: FAILED - attached watcher pid=<N> stalled (beacon <age>s at or past hard bound <bound>s)
#                                                        - the followed holder is alive but its beacon
#                                                          reached the stall bound
#   watcher: FAILED - started watcher pid=<N> stalled (beacon <age>s at or past hard bound <bound>s)
#                                                        - this arm's own child stalled; the arm stopped
#                                                          it and everything it started
# It NEVER reports started/attached/healthy off a stale beacon or a dead/reused pid,
# with one exception: a fresh arm may attach to a live, identity-matched holding
# watcher (managed-hold, or Grok hold under continuity) whose beacon is stale
# but not stalled, because that holder never ends its cycle and the attached
# arm itself enforces the stall bound and the queue report above; the attached
# line still prints the real beacon age. Every other stale-beacon or dead-pid
# holder either self-heals (the fresh child steals the
# dead lock per the singleton self-eviction/steal path and is confirmed) or this
# returns the FAILED line. On started it waits the child while its beacon stays
# under fm_watcher_stall_bound and propagates the wake reason. That wait blocks
# on the child rather than polling it: the wake is seen the moment the child
# exits, and a side watchdog checks the stall bound every
# FM_ARM_STALL_CHECK_SECS whole seconds (default 5); a check that can prove
# the beacon younger than the bound with builtins forks nothing. On attached it
# stays live across identity-matched successors. Once
# attached, a stale beacon alone does not end the followed cycle: while that
# holder is alive and the lock still names it under the same identity, the arm
# keeps following it, as a started arm waits out a slow child, until the lock
# changes or the beacon reaches fm_watcher_stall_bound (bin/fm-wake-lib.sh), the
# age at which the watcher's own re-arm evicts it; there it fails with the
# stalled-holder line so its owner's retry replaces the holder. A cycle
# that ends with no reason line and no healthy successor is resolved against the
# watcher's identity-bound delivery record: a matching record reports that wake
# and exits 0 when cleanup succeeded; failed cleanup remains nonzero even
# when a reason was delivered. Neither is ever a clean empty completion. On FAILED it exits non-zero
# so the failure is loud. A live cycle already present means re-arm attaches - do
# not start a second watcher.
#
# Every observed watcher cycle appends one tab-separated lifecycle record to
# state/.watch-cycle-exits.log. The arm layer owns that bounded ledger; it records
# arm/watcher identities, timestamps, exit/signal classification, beacon age,
# lock identity before and after close, and successor disposition. The separate
# state/.watch-triage.log remains exclusively the watcher's absorbed-wake debug
# log and is never written here.
#
# --restart: stop ONLY this FM_HOME's watcher (the pid recorded in THIS home's
# state/.watch.lock) and own a fresh cycle, or attach if a verified live peer
# wins the singleton while the duplicate child stands down. It
# resolves and signals exactly that pid, so it can never touch another home's
# watcher. NEVER `pkill -f
# bin/fm-watch.sh`: that pattern matches every firstmate home's watcher
# (secondmate homes run the same script) and would kill siblings.
#
# --take-over <arm-pid>: own the cycle that arm <arm-pid> owns, for an owner
# that left a successor cycle running through main's turn and now parks again
# (bin/fm-supervision-host.sh). Only when this home's healthy watcher is that
# arm's own child, it stops that watcher by its locked identity: a cycle that
# delivered a reason before the stop landed reports it exactly as an attached
# arm would, and otherwise this arm owns a fresh cycle as a plain arm does.
# Recovery restoration follows docs/watcher-continuity.md "Generation reuse";
# an unconfirmed stop leaves downtime for the fresh cycle's recovery check.
# Any other watcher, or one that outlives the stop,
# is attached to exactly as a plain arm attaches.
#
# --stop: the same home-scoped stop without re-arming, for an owner that ends
# its own supervision cycle on purpose (the supervision host's park boundary,
# bin/fm-supervision-host.sh). The stopped watcher publishes downtime exactly
# as any watcher close does; prints "watcher: stopped pid=<N>" or
# "watcher: none running" and exits 0. A reason already delivered by that
# watcher is also printed. It exits 1 when the watcher outlived the stop or
# its matching stale lock shows that recovery cleanup failed.
#
# An arm whose ground is removed under it exits instead of polling on: when its
# own script file, the state directory, or an FM_HOME that existed at start no
# longer exists, it prints
# "watcher: FAILED - arm ground removed: <path> no longer exists" and exits 1.
# The check runs on every confirmation, successor, and attached poll, so the
# bound is one poll interval plus a 0.2s recheck that keeps a transient rename
# (a self-update rewriting this file) from counting as a removal. Sourcing
# bin/fm-wake-lib.sh creates a not-yet-existing state directory first, so only a
# deletion after start can trip it. The watcher's own home-gone exit
# (bin/fm-watch.sh) covers the cycle this arm waits on.
#
# An arm whose ground is removed under it exits instead of polling on: when its
# own script file, the state directory, or an FM_HOME that existed at start no
# longer exists, it prints
# "watcher: FAILED - arm ground removed: <path> no longer exists" and exits 1.
# The check runs on every confirmation, successor, and attached poll, so the
# bound is one poll interval plus a 0.2s recheck that keeps a transient rename
# (a self-update rewriting this file) from counting as a removal. Sourcing
# bin/fm-wake-lib.sh creates a not-yet-existing state directory first, so only a
# deletion after start can trip it. The watcher's own home-gone exit
# (bin/fm-watch.sh) covers the cycle this arm waits on.
#
# A copy of this script living under a disposable no-mistakes validation
# checkout (a path containing /.no-mistakes/worktrees/) refuses every mode
# outside a marked lab with
# "watcher: FAILED - refusing to arm from a disposable validation checkout" and
# exits 1 before touching any state: a watcher armed from there outlives the
# validation step, holds the real home's lock, and keeps writing that home's
# state from a checkout that is about to be deleted. A marked stock-layout lab
# home is disposable and permitted; ordinary tests use the sandbox bypass
# exported by tests/lib.sh.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/fm-gate-refuse-lib.sh
. "$SCRIPT_DIR/fm-gate-refuse-lib.sh"
if [ "${FM_GATE_REFUSE_BYPASS:-}" != 1 ]; then
  case "$SCRIPT_DIR/:$(cd "$SCRIPT_DIR" && pwd -P)/" in
    */.no-mistakes/worktrees/*)
      lab_root=$(cd -P -- "${FM_HOME:-/nonexistent}" 2>/dev/null && pwd -P || true)
      state_dir=${FM_STATE_OVERRIDE:-${STATE:-${FM_HOME:-}/state}}
      if [ -d "$state_dir" ]; then
        resolved_state=$(cd -P -- "$state_dir" 2>/dev/null && pwd -P || true)
      elif [ ! -e "$state_dir" ] && [ ! -L "$state_dir" ]; then
        resolved_state=$(cd -P -- "$(dirname -- "$state_dir")" 2>/dev/null && pwd -P)/$(basename -- "$state_dir")
      else
        resolved_state=
      fi
      case "$resolved_state" in "$lab_root"/*) state_in_lab=1 ;; *) state_in_lab=0 ;; esac
      if ! fm_gate_lab_permitted || [ "$state_in_lab" -ne 1 ]; then
        echo "watcher: FAILED - refusing to arm from a disposable validation checkout: $SCRIPT_DIR"
        exit 1
      fi ;;
  esac
fi
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"

# Home-local watcher tuning is independent of Relay's generated cadence
# artifact. Relay, when active, is sourced second so its required 30s cadence
# remains authoritative for an opted-in home.
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
# shellcheck source=/dev/null
[ -f "$CONFIG/watch.env" ] && . "$CONFIG/watch.env"
# shellcheck source=/dev/null
[ -f "$CONFIG/x-mode.env" ] && . "$CONFIG/x-mode.env"

WATCH="$SCRIPT_DIR/fm-watch.sh"
ARM_SCRIPT="$SCRIPT_DIR/${BASH_SOURCE[0]##*/}"
ARM_HOME_EXISTED=0
[ ! -d "$FM_HOME" ] || ARM_HOME_EXISTED=1
WATCH_LOCK="$STATE/.watch.lock"
BEAT="$STATE/.last-watcher-beat"
# "Fresh" reuses the guard's threshold so there is one definition of liveness.
GRACE=${FM_GUARD_GRACE:-300}
case "$GRACE" in
  ''|*[!0-9]*) GRACE=300 ;;
  *) GRACE=$((10#$GRACE)) ;;
esac
# How long to wait for a freshly forked watcher to acquire the lock and beat.
# The bound is a liveness backstop, not a fork-budget: watcher startup lock
# waits are bounded internally (FM_WATCHER_STARTUP_LOCK_BOUND), so host load
# stretching a fork-heavy start is a reason to wait longer, not to kill the
# child. It defaults to the guard grace so a watcher gets the same runway the
# guard already allows one beacon refresh to take, but never drops below the
# legacy budget - a zero grace means "beacons are never fresh", not "kill the
# child at once", and a child whose whole cycle is an immediate wake still has
# to reach its exit on a loaded host. Git Bash/MSYS pays a much higher fork
# cost while the watcher completes its required pre-lock migration, so the
# shorter legacy bound remains only as the successor-attach budget and as the
# documented floor for operators who want faster failure.
case "${OSTYPE:-}" in
  msys*|mingw*|cygwin*) ARM_CONFIRM_DEFAULT=30 ;;
  *) ARM_CONFIRM_DEFAULT=10 ;;
esac
CONFIRM_TIMEOUT=${FM_ARM_CONFIRM_TIMEOUT:-}
case "$CONFIRM_TIMEOUT" in
  ''|*[!0-9]*) CONFIRM_TIMEOUT=0 ;;
  *) CONFIRM_TIMEOUT=$((10#$CONFIRM_TIMEOUT)) ;;
esac
if [ "$CONFIRM_TIMEOUT" -le 0 ]; then
  CONFIRM_TIMEOUT=$GRACE
  [ "$CONFIRM_TIMEOUT" -gt "$ARM_CONFIRM_DEFAULT" ] || CONFIRM_TIMEOUT=$ARM_CONFIRM_DEFAULT
fi
# How long an attached arm may wait for a successor to prove itself after a
# delivery it confirmed. This budget is deliberately short and separate from
# CONFIRM_TIMEOUT: it answers "did the handoff land" for a watcher that is
# already known-live, not "may a cold start still be in flight", so it keeps
# the legacy fork-cost default even when the fresh-child backstop runs long.
SUCCESSOR_CONFIRM_TIMEOUT=${FM_ARM_SUCCESSOR_CONFIRM_TIMEOUT:-$ARM_CONFIRM_DEFAULT}
case "$SUCCESSOR_CONFIRM_TIMEOUT" in
  ''|*[!0-9]*) SUCCESSOR_CONFIRM_TIMEOUT=0 ;;
  *) SUCCESSOR_CONFIRM_TIMEOUT=$((10#$SUCCESSOR_CONFIRM_TIMEOUT)) ;;
esac
[ "$SUCCESSOR_CONFIRM_TIMEOUT" -gt 0 ] || SUCCESSOR_CONFIRM_TIMEOUT=$ARM_CONFIRM_DEFAULT
# Poll interval while attached to an existing healthy watcher.
ATTACH_POLL=${FM_ARM_ATTACH_POLL:-0.5}
# Whole seconds between stall checks while the arm waits on the watcher it
# started; that wait itself returns the moment the watcher exits.
STALL_CHECK=${FM_ARM_STALL_CHECK_SECS:-5}
case "$STALL_CHECK" in
  ''|*[!0-9]*) STALL_CHECK=5 ;;
  *) STALL_CHECK=$((10#$STALL_CHECK)) ;;
esac
[ "$STALL_CHECK" -gt 0 ] || STALL_CHECK=5
# The beacon age at which the watcher's own re-arm evicts a live holder; an
# attached arm follows a slow holder up to it (attach_and_wait).
STALL_BOUND=$(fm_watcher_stall_bound)
CYCLE_LOG="$STATE/.watch-cycle-exits.log"
CYCLE_LOG_LOCK="$STATE/.watch-cycle-exits.lock"
CYCLE_LOG_MAX_BYTES=${FM_WATCH_CYCLE_LOG_MAX_BYTES:-262144}
CYCLE_LOG_KEEP_LINES=${FM_WATCH_CYCLE_LOG_KEEP_LINES:-1000}
ARM_PID=${BASHPID:-$$}
case "$CYCLE_LOG_MAX_BYTES" in ''|*[!0-9]*|0) CYCLE_LOG_MAX_BYTES=262144 ;; esac
case "$CYCLE_LOG_KEEP_LINES" in ''|*[!0-9]*|0) CYCLE_LOG_KEEP_LINES=1000 ;; esac

# Lifecycle writes are bounded and best-effort so an observability failure
# cannot stall an otherwise healthy watcher cycle. Take-over also uses the
# owner's row as stop evidence; missing evidence takes the safe recovery path
# (docs/watcher-continuity.md "Generation reuse").
#
# cycle_clean_to <var> <value>: store <value> in <var> with tabs, CRs, and
# newlines turned into spaces and cut to 512 characters. Builtins only, so a
# ledger row costs no fork per field.
cycle_clean_to() {
  local __cycle_clean=$2
  __cycle_clean=${__cycle_clean//$'\t'/ }
  __cycle_clean=${__cycle_clean//$'\r'/ }
  __cycle_clean=${__cycle_clean//$'\n'/ }
  printf -v "$1" '%s' "${__cycle_clean:0:512}"
}

# lock_snapshot_to <var>: "pid:<pid>|identity:<identity>" for this home's lock
# as it stands, each cleaned for the ledger. Both records are one line.
lock_snapshot_to() {
  local __lock_pid='' __lock_identity=''
  { IFS= read -r __lock_pid < "$WATCH_LOCK/pid"; } 2>/dev/null || true
  { IFS= read -r __lock_identity < "$WATCH_LOCK/pid-identity"; } 2>/dev/null || true
  cycle_clean_to __lock_pid "${__lock_pid:-none}"
  cycle_clean_to __lock_identity "${__lock_identity:-none}"
  printf -v "$1" 'pid:%s|identity:%s' "$__lock_pid" "$__lock_identity"
}

WATCH_DELIVERY_LOG="$STATE/.watch-deliveries.log"
WATCH_DELIVERY_LOCK="$STATE/.watch-deliveries.lock"

cycle_active=0
cycle_watcher_pid=none
cycle_watcher_identity=none
cycle_reason_emitted=0
cycle_origin=unknown
cycle_started_at=0
cycle_lock_before='pid:none|identity:none'

cycle_begin() {
  cycle_watcher_pid=$1
  cycle_origin=$2
  cycle_watcher_identity=$3
  cycle_reason_emitted=0
  fm_epoch_seconds_to cycle_started_at
  lock_snapshot_to cycle_lock_before
  cycle_active=1
}

cycle_refresh_lock_before() {
  [ "$cycle_active" -eq 1 ] || return 0
  if [ "$HEALTHY_PID" = "$cycle_watcher_pid" ] && [ -n "$HEALTHY_IDENTITY" ]; then
    cycle_watcher_identity=$HEALTHY_IDENTITY
  fi
  lock_snapshot_to cycle_lock_before
}

cycle_signal_name() {
  local rc=$1 signal_number
  case "$rc" in
    ''|*[!0-9]*) printf 'unknown'; return ;;
  esac
  [ "$rc" -gt 128 ] || { printf 'none'; return; }
  signal_number=$((rc - 128))
  kill -l "$signal_number" 2>/dev/null || printf '%s' "$signal_number"
}

cycle_log_append() {
  local exit_code=$1 signal=$2 reason=$3 successor=$4 ended_at beacon_age lock_after size tmp raw i
  local c_watcher c_origin c_exit c_signal c_reason c_before c_after c_successor
  [ "$cycle_active" -eq 1 ] || return 0
  fm_epoch_seconds_to ended_at
  beacon_age=$(fm_path_age "$BEAT")
  lock_snapshot_to lock_after
  cycle_clean_to c_watcher "$cycle_watcher_pid"
  cycle_clean_to c_origin "$cycle_origin"
  cycle_clean_to c_exit "$exit_code"
  cycle_clean_to c_signal "$signal"
  cycle_clean_to c_reason "$reason"
  cycle_clean_to c_before "$cycle_lock_before"
  cycle_clean_to c_after "$lock_after"
  cycle_clean_to c_successor "$successor"

  i=0
  while ! fm_lock_try_acquire "$CYCLE_LOG_LOCK"; do
    [ "$i" -lt 20 ] || return 0
    sleep 0.02
    i=$((i + 1))
  done
  printf 'arm_pid=%s\twatcher_pid=%s\torigin=%s\tstarted_at=%s\tended_at=%s\texit_code=%s\tsignal=%s\treason=%s\tbeacon_age=%s\tlock_before=%s\tlock_after=%s\tsuccessor=%s\n' \
    "$ARM_PID" "$c_watcher" "$c_origin" "$cycle_started_at" "$ended_at" \
    "$c_exit" "$c_signal" "$c_reason" "$beacon_age" "$c_before" "$c_after" \
    "$c_successor" >> "$CYCLE_LOG" 2>/dev/null || true

  size=$(wc -c < "$CYCLE_LOG" 2>/dev/null | tr -d '[:space:]')
  case "$size" in
    ''|*[!0-9]*) ;;
    *)
      if [ "$size" -ge "$CYCLE_LOG_MAX_BYTES" ]; then
        tmp="$CYCLE_LOG.tmp.$ARM_PID"
        raw="$tmp.raw"
        tail -n "$CYCLE_LOG_KEEP_LINES" "$CYCLE_LOG" 2>/dev/null \
          | tail -c "$CYCLE_LOG_MAX_BYTES" > "$raw" 2>/dev/null \
          && awk 'NR > 1 || /^arm_pid=/' "$raw" > "$tmp" 2>/dev/null \
          && mv -f "$tmp" "$CYCLE_LOG" 2>/dev/null
        rm -f "$tmp" "$raw" 2>/dev/null || true
      fi
      ;;
  esac
  fm_lock_release "$CYCLE_LOG_LOCK"
  cycle_active=0
}

# A persistent adapter passes the arm pid that just closed. Once this new arm
# verifies its watcher, update that predecessor's final record in place so the
# one-record-per-cycle ledger captures the actual successor outcome without an
# extra synthetic lifecycle row. A taking-over arm names itself instead, so its
# record of the cycle it took over names the cycle it started.
cycle_mark_predecessor_successor() {
  local successor=$1 predecessor=${2:-${FM_WATCH_PREDECESSOR_ARM_PID:-}} i tmp
  case "$predecessor" in
    ''|*[!0-9]*) return 0 ;;
  esac
  [ -f "$CYCLE_LOG" ] || return 0
  i=0
  while ! fm_lock_try_acquire "$CYCLE_LOG_LOCK"; do
    [ "$i" -lt 20 ] || return 0
    sleep 0.02
    i=$((i + 1))
  done
  tmp="$CYCLE_LOG.link.$ARM_PID"
  cycle_clean_to successor "$successor"
  awk -v target="arm_pid=$predecessor" -v replacement="successor=$successor" '
    {
      lines[NR] = $0
      count = split($0, fields, "\t")
      if (fields[1] == target) {
        for (i = 1; i <= count; i += 1) {
          if (fields[i] == "successor=none") last = NR
        }
      }
    }
    END {
      for (i = 1; i <= NR; i += 1) {
        if (i == last) sub(/\tsuccessor=none$/, "\t" replacement, lines[i])
        print lines[i]
      }
    }
  ' "$CYCLE_LOG" > "$tmp" 2>/dev/null && mv -f "$tmp" "$CYCLE_LOG" 2>/dev/null
  rm -f "$tmp" 2>/dev/null || true
  fm_lock_release "$CYCLE_LOG_LOCK"
}

watcher_pid_is_home_watcher() {
  local pid=$1 proc_root=${FM_PROC_ROOT_OVERRIDE:-/proc} args token env_lines live_home live_state live_root
  if [ -r "$proc_root/$pid/cmdline" ]; then
    args=$(tr '\000' ' ' < "$proc_root/$pid/cmdline" 2>/dev/null) || return 1
    [ -r "$proc_root/$pid/environ" ] || return 1
    env_lines=$(tr '\000' '\n' < "$proc_root/$pid/environ" 2>/dev/null) || return 1
    live_home=$(printf '%s\n' "$env_lines" | sed -n 's/^FM_HOME=//p')
    live_root=$(printf '%s\n' "$env_lines" | sed -n 's/^FM_ROOT_OVERRIDE=//p')
    live_state=$(printf '%s\n' "$env_lines" | sed -n 's/^FM_STATE_OVERRIDE=//p')
    live_home=${live_home:-${live_root:-$FM_WAKE_DEFAULT_ROOT}}
    live_state=${live_state:-$live_home/state}
    [ "$live_home" = "$FM_HOME" ] && [ "$live_state" = "$STATE" ] || return 1
  elif [ "$_FM_UNAME" = Darwin ]; then
    args=$(ps -ww -o args= -p "$pid" 2>/dev/null) || return 1
  else
    return 1
  fi
  [ -n "$args" ] || return 1
  for token in $args; do
    [ "$token" = "$WATCH" ] && return 0
  done
  return 1
}

EMPTY_IDENTITY_REPLACED_PID=
# Recovery and startup identity publication share the steal mutex. Without it,
# an arm could clear a holder whose identity became valid after its first read.
# The held helper binds an empty record to the lock owner's pid-start before
# trusting the command path (shared by homes on macOS); /proc also proves the
# effective home/state, including defaults. Capture identity before that proof
# and recheck it before stopping, then recheck the lock generation after marker
# publication so neither PID reuse nor a successor authorizes stale cleanup.
clear_stale_recorded_watcher_lock() {
  local rc
  EMPTY_IDENTITY_REPLACED_PID=
  fm_lock_acquire_wait_max "$WATCH_LOCK.steal" "$CONFIRM_TIMEOUT" || return 1
  clear_stale_recorded_watcher_lock_held
  rc=$?
  fm_lock_release "$WATCH_LOCK.steal"
  return "$rc"
}

clear_stale_recorded_watcher_lock_held() {
  local lock_home lock_path lock_identity lock_pid current_identity lock_start owner
  owner=$(fm_lock_link_owner "$WATCH_LOCK" 2>/dev/null || true)
  lock_home=$(cat "$WATCH_LOCK/fm-home" 2>/dev/null || true)
  lock_path=$(cat "$WATCH_LOCK/watcher-path" 2>/dev/null || true)
  lock_identity=$(cat "$WATCH_LOCK/pid-identity" 2>/dev/null || true)
  lock_pid=$(cat "$WATCH_LOCK/pid" 2>/dev/null || true)
  lock_start=$(cat "$WATCH_LOCK/pid-start" 2>/dev/null || true)
  [ "$lock_home" = "$FM_HOME" ] || return 0
  [ "$lock_path" = "$WATCH" ] || return 0
  if [ -n "$lock_identity" ]; then
    fm_lock_holder_alive "$WATCH_LOCK" "$lock_pid" && return 0
  else
    case "$lock_pid" in ''|*[!0-9]*) return 0 ;; esac
    fm_pid_alive "$lock_pid" || return 0
    [ -n "$owner" ] && [ -n "$lock_start" ] || return 1
    current_identity=$(fm_pid_identity "$lock_pid" 2>/dev/null) || return 1
    [ -n "$current_identity" ] || return 1
    [ "$(fm_pid_start_time "$lock_pid" 2>/dev/null)" = "$lock_start" ] || return 1
    watcher_pid_is_home_watcher "$lock_pid" || return 1
    fm_lock_points_to_owner "$WATCH_LOCK" "$owner" || return 0
    [ -z "$(cat "$WATCH_LOCK/pid-identity" 2>/dev/null || true)" ] || return 0
    [ "$(fm_pid_identity "$lock_pid" 2>/dev/null)" = "$current_identity" ] || return 1
    fm_watcher_stop_tree "$lock_pid" "$current_identity" 5 || true
    fm_pid_alive "$lock_pid" && return 1
    EMPTY_IDENTITY_REPLACED_PID=$lock_pid
  fi
  fm_recovery_transition "$STATE/.watcher-down" publish downtime || return 1
  if [ -n "$owner" ]; then
    fm_lock_points_to_owner "$WATCH_LOCK" "$owner" || return 0
  else
    [ ! -L "$WATCH_LOCK" ] || return 0
  fi
  [ "$(cat "$WATCH_LOCK/pid" 2>/dev/null || true)" = "$lock_pid" ] || return 0
  [ "$(cat "$WATCH_LOCK/pid-start" 2>/dev/null || true)" = "$lock_start" ] || return 0
  [ "$(cat "$WATCH_LOCK/pid-identity" 2>/dev/null || true)" = "$lock_identity" ] || return 0
  fm_lock_holder_alive "$WATCH_LOCK" "$lock_pid" && return 0
  fm_lock_remove_path "$WATCH_LOCK"
}

# A watcher is "healthy" iff the lock names a live process that is genuinely THIS
# home's watcher (the identity match guards against a recycled/reused pid) AND the
# liveness beacon is fresh within GRACE. Sets HEALTHY_PID on success. This is the
# single honesty gate: a dead pid, a reused pid, or a stale beacon all fail it, so
# this script can never report a watcher that is not really there.
HEALTHY_PID=
HEALTHY_IDENTITY=
healthy_watcher() {
  HEALTHY_PID=
  HEALTHY_IDENTITY=
  fm_watcher_healthy "$STATE" "$WATCH" "$GRACE" "$FM_HOME" || return 1
  HEALTHY_PID=$FM_WATCHER_HEALTHY_PID
  HEALTHY_IDENTITY=$FM_WATCHER_HEALTHY_IDENTITY
}

report_attached() {
  local age
  age=$(fm_path_age "$BEAT")
  echo "watcher: attached pid=$HEALTHY_PID (beacon ${age}s)"
}

# The stale-beacon counterpart of healthy_watcher for holding watchers only:
# the lock names a live, identity-matched managed-hold watcher (or, under Grok
# continuity, a Grok holding watcher) that has not reached the stall bound
# (fm_watcher_stalled owns that two-age proof). Such a holder never ends its
# cycle on a wake, so freshness is the wrong attach gate for it - the arm that
# attaches enforces the stall bound itself and reports queued work the holder
# cannot (attach_and_wait). Outside away mode only, and never for the
# watchdog's own managed-hold arm, which owns a fresh child instead of
# following a peer. Sets HEALTHY_PID and HEALTHY_IDENTITY like healthy_watcher.
stale_holding_watcher() {
  local pid identity
  HEALTHY_PID=
  HEALTHY_IDENTITY=
  [ ! -e "$STATE/.afk" ] || return 1
  [ "${FM_WATCH_MANAGED_HOLD:-}" != 1 ] || return 1
  pid=$(cat "$WATCH_LOCK/pid" 2>/dev/null || true)
  fm_pid_alive "$pid" || return 1
  fm_managed_holding_watcher "$pid" || {
    [ "${FM_WATCH_GROK_CONTINUITY:-}" = 1 ] && fm_grok_holding_watcher "$pid"
  } || return 1
  fm_watcher_lock_matches_pid "$STATE" "$WATCH" "$pid" "$FM_HOME" || return 1
  identity=$FM_WATCHER_MATCHED_IDENTITY
  fm_watcher_stalled "$STATE" "$WATCH" "$pid" "$FM_HOME" 0 && return 1
  HEALTHY_PID=$pid
  HEALTHY_IDENTITY=$identity
}

# Header, "arm ground removed". Sets ARM_GROUND_MISSING to the first missing
# path and succeeds only when it is still missing after the 0.2s recheck.
ARM_GROUND_MISSING=
arm_ground_missing_now() {
  ARM_GROUND_MISSING=
  if [ ! -e "$ARM_SCRIPT" ]; then
    ARM_GROUND_MISSING=$ARM_SCRIPT
  elif [ ! -d "$STATE" ]; then
    ARM_GROUND_MISSING=$STATE
  elif [ "$ARM_HOME_EXISTED" -eq 1 ] && [ ! -d "$FM_HOME" ]; then
    ARM_GROUND_MISSING=$FM_HOME
  fi
  [ -n "$ARM_GROUND_MISSING" ]
}

arm_ground_gone() {
  arm_ground_missing_now || return 1
  sleep 0.2
  arm_ground_missing_now
}

fail_arm_ground_gone() {
  cycle_log_append unknown unknown arm-ground-removed none
  echo "watcher: FAILED - arm ground removed: $ARM_GROUND_MISSING no longer exists"
  return 1
}

# Give a successor the same bounded confirmation window used for a fresh child.
# Adapter-owned continuations normally win immediately, but the bound avoids a
# false failure when process-close delivery and lock publication cross briefly.
wait_for_healthy_successor() {
  local deadline
  # date(1) exposes whole seconds. Add one rounding second so a timeout of one
  # second cannot collapse to a few milliseconds when called near a boundary.
  deadline=$(( $(date +%s) + SUCCESSOR_CONFIRM_TIMEOUT + 1 ))
  while :; do
    healthy_watcher && return 0
    arm_ground_gone && return 1
    [ "$(date +%s)" -ge "$deadline" ] && return 1
    sleep 0.2
  done
}

fail_unexplained_cycle() {
  echo "watcher: FAILED - cycle ended without an actionable reason"
  return 1
}

watcher_cleanup_complete() {
  local pid=$1 identity=$2
  fm_pid_alive "$pid" && return 0
  [ -n "$identity" ] && [ "$identity" != none ] || return 0
  [ "$(cat "$WATCH_LOCK/pid" 2>/dev/null)" = "$pid" ] || return 0
  [ "$(cat "$WATCH_LOCK/pid-identity" 2>/dev/null)" = "$identity" ] || return 0
  [ "$(cat "$WATCH_LOCK/fm-home" 2>/dev/null)" = "$FM_HOME" ] || return 0
  [ "$(cat "$WATCH_LOCK/watcher-path" 2>/dev/null)" = "$WATCH" ] || return 0
  echo "watcher: recovery state could not be persisted; retaining stale lock evidence" >&2
  return 1
}

# Read the reason the current cycle's watcher recorded in the bounded
# terminal-delivery ledger it publishes before releasing its lock. Sets
# DELIVERED_REASON; fails when no record matches the cycle's pid and identity.
DELIVERED_REASON=
cycle_delivered_reason() {
  local i clean_identity record_pid record_identity record_reason
  DELIVERED_REASON=
  clean_identity=$(printf '%s' "$cycle_watcher_identity" | tr '\t\r\n' '   ')
  i=0
  while ! fm_lock_try_acquire "$WATCH_DELIVERY_LOCK"; do
    [ "$i" -lt 20 ] || return 1
    sleep 0.02
    i=$((i + 1))
  done
  if [ -f "$WATCH_DELIVERY_LOG" ]; then
    while IFS=$'\t' read -r record_pid record_identity record_reason; do
      if [ "$record_pid" = "$cycle_watcher_pid" ] && [ "$record_identity" = "$clean_identity" ]; then
        DELIVERED_REASON=$record_reason
      fi
    done < "$WATCH_DELIVERY_LOG"
  fi
  fm_lock_release "$WATCH_DELIVERY_LOCK"
  [ -n "$DELIVERED_REASON" ]
}

consume_cycle_delivery() {
  local pending_signal='' saved_traps rc=1
  [ "$cycle_reason_emitted" -eq 0 ] || return 0
  saved_traps=$(trap -p HUP TERM INT)
  trap 'pending_signal=HUP' HUP
  trap 'pending_signal=TERM' TERM
  trap 'pending_signal=INT' INT
  if cycle_delivered_reason; then
    cycle_reason_emitted=1
    printf '%s\n' "$DELIVERED_REASON"
    rc=0
  fi
  eval "$saved_traps"
  [ -z "$pending_signal" ] || kill -s "$pending_signal" "$ARM_PID"
  return "$rc"
}

# Close a cycle whose reason line this arm could not read against that ledger.
close_unobserved_cycle() {
  local rc=0
  watcher_cleanup_complete "$cycle_watcher_pid" "$cycle_watcher_identity" || rc=1
  if consume_cycle_delivery; then
    return "$rc"
  fi
  [ "$rc" -eq 0 ] || return 1
  fail_unexplained_cycle
  return 1
}

# True while <pid> is alive and this home's watcher lock still names it under
# the identity this arm's current cycle attached to, whatever its beacon age.
attached_holder_live() {
  local pid=$1 lock_pid
  lock_pid=$(cat "$WATCH_LOCK/pid" 2>/dev/null || true)
  [ "$lock_pid" = "$pid" ] || return 1
  fm_pid_alive "$pid" || return 1
  fm_watcher_lock_matches_pid "$STATE" "$WATCH" "$pid" "$FM_HOME" || return 1
  [ "$FM_WATCHER_MATCHED_IDENTITY" = "$cycle_watcher_identity" ]
}


# Grok arms can report queued work while their tagged holding watcher stays live.
# Stay alive across identity-matched healthy holders. If one cycle ends, attach
# to a verified successor. With no successor, report the wake that cycle durably
# delivered, or fail loudly - never a clean empty completion that an adapter could
# mistake for a no-op.
# A stale beacon alone does not end the followed cycle: while the holder is alive
# and the lock still names it under the same identity, it is a slow cycle, which
# a started arm tolerates by waiting on its child, so this arm keeps following it
# (still reporting queued work itself when the holder is a holding watcher).
# Only at the stall bound, where the watcher's own re-arm evicts a live holder,
# does it fail with the typed stalled-holder line so its owner's retry replaces it.
# A Grok arm can report queued work without ending its tagged holding watcher.
# The watchdog's managed-hold watcher never ends its cycle on a wake either, so
# an arm attached to one (the Claude Stop hook's foreground arm, or a supervision
# host cycle) reports main's queued rows the same way, outside away mode and
# never as the watchdog's own managed-hold arm. Any pending main row counts,
# an unsequenced one included, because only a main drain retires it. A handling
# successor (FM_WATCH_PREDECESSOR_ARM_PID set) reports only rows newer than the
# highest main row queued when it attached: its predecessor already delivered
# those, and the next foreground arm still reports any row it skips. The check
# runs on every attached poll, fresh beacon or stale-but-not-stalled alike:
# gating it on freshness left the grace-to-stall-bound window with no reporter
# at all, since a re-arm can neither attach there nor evict the holder.
attached_holding_resurface() {  # <attached-pid> <actor> <managed-floor>
  local attached_pid=$1 actor=$2 managed_floor=$3
  if [ "${FM_WATCH_GROK_CONTINUITY:-}" = 1 ] && [ ! -e "$STATE/.afk" ] \
    && fm_grok_holding_watcher "$attached_pid" \
    && [ "$(fm_wake_actor_pending_count "$actor")" -gt 0 ]; then
    cycle_log_append 0 none attached-delivered-wake "attached:$attached_pid"
    printf '%s\n' 'check: rearm-resurface'
    return 0
  fi
  if [ "${FM_WATCH_MANAGED_HOLD:-}" != 1 ] && [ ! -e "$STATE/.afk" ] \
    && fm_managed_holding_watcher "$attached_pid" \
    && [ "$(fm_wake_actor_pending_count main)" -gt 0 ] \
    && { [ -z "${FM_WATCH_PREDECESSOR_ARM_PID:-}" ] \
      || [ "$(fm_wake_main_max_seq)" -gt "$managed_floor" ]; }; then
    cycle_log_append 0 none attached-delivered-wake "attached:$attached_pid"
    printf '%s\n' 'check: rearm-resurface'
    return 0
  fi
  return 1
}

attach_and_wait() {
  local attached_pid=$1 age successor actor=main managed_floor=0
  trap 'handle_attached_signal HUP 129' HUP
  trap 'handle_attached_signal TERM 143' TERM
  trap 'handle_attached_signal INT 130' INT
  if [ "${FM_WATCH_GROK_CONTINUITY:-}" = 1 ]; then
    # shellcheck source=bin/fm-lease-lib.sh
    . "$SCRIPT_DIR/fm-lease-lib.sh"
    actor=$(fm_lease_actor 2>/dev/null) || actor=main
  fi
  if [ -n "${FM_WATCH_PREDECESSOR_ARM_PID:-}" ]; then
    managed_floor=$(fm_wake_main_max_seq)
  fi
  while :; do
    if arm_ground_gone; then
      fail_arm_ground_gone
      return 1
    fi
    if healthy_watcher; then
      if [ "$HEALTHY_PID" != "$attached_pid" ] || [ "$HEALTHY_IDENTITY" != "$cycle_watcher_identity" ]; then
        cycle_log_append unknown unknown lock-replaced "attached:$HEALTHY_PID"
        attached_pid=$HEALTHY_PID
        cycle_begin "$attached_pid" attached "$HEALTHY_IDENTITY"
        report_attached
      fi
      attached_holding_resurface "$attached_pid" "$actor" "$managed_floor" && return 0
      sleep "$ATTACH_POLL"
      continue
    fi
    if attached_holder_live "$attached_pid"; then
      age=$(fm_path_age "$BEAT")
      if [ "$age" -lt "$STALL_BOUND" ]; then
        attached_holding_resurface "$attached_pid" "$actor" "$managed_floor" && return 0
        sleep "$ATTACH_POLL"
        continue
      fi
      cycle_log_append unknown unknown attached-holder-stalled none
      consume_cycle_delivery || true
      echo "watcher: FAILED - attached watcher pid=$attached_pid stalled (beacon ${age}s at or past hard bound ${STALL_BOUND}s)"
      return 1
    fi
    if ! watcher_cleanup_complete "$cycle_watcher_pid" "$cycle_watcher_identity"; then
      consume_cycle_delivery || true
      cycle_log_append 1 none attached-cleanup-failed none
      return 1
    fi
    if wait_for_healthy_successor; then
      cycle_log_append unknown unknown attached-cycle-ended "attached:$HEALTHY_PID"
      attached_pid=$HEALTHY_PID
      cycle_begin "$attached_pid" attached "$HEALTHY_IDENTITY"
      report_attached
      continue
    fi
    if [ -n "$ARM_GROUND_MISSING" ]; then
      fail_arm_ground_gone
      return 1
    fi
    if close_unobserved_cycle; then
      successor=none
      if start_grok_continuity_successor; then
        successor="started:$GROK_SUCCESSOR_PID"
      fi
      cycle_log_append unknown unknown attached-delivered-wake "$successor"
      return 0
    fi
    cycle_log_append unknown unknown attached-cycle-ended none
    return 1
  done
}

# shellcheck disable=SC2329 # Invoked indirectly by the signal traps below.
handle_attached_signal() {
  local signal=$1 rc=$2
  trap '' HUP TERM INT
  # An interrupted handover snapshot may still own locks its watcher needs
  # for cleanup, including a lock just transferred by the bounded helper.
  # That helper keeps running in the background, so it can still hand a lock
  # over after this release; the wait below releases again on every poll, and
  # fm_lock_release only ever removes a lock this arm owns.
  fm_lock_release "$STATE/.watcher-down.lock"
  fm_lock_release "$FM_WAKE_QUEUE_LOCK"
  cycle_log_append "$rc" "$signal" arm-interrupted none
  if [ "$cycle_origin" = attached ]; then
    if attached_holder_live "$cycle_watcher_pid"; then
      kill -TERM "$cycle_watcher_pid" 2>/dev/null || true
    fi
    while fm_pid_alive "$cycle_watcher_pid" \
      && [ "$(fm_pid_identity "$cycle_watcher_pid" 2>/dev/null)" = "$cycle_watcher_identity" ]; do
      sleep 0.1
      fm_lock_release "$STATE/.watcher-down.lock"
      fm_lock_release "$FM_WAKE_QUEUE_LOCK"
    done
    watcher_cleanup_complete "$cycle_watcher_pid" "$cycle_watcher_identity" || true
    consume_cycle_delivery || true
  fi
  exit "$rc"
}

trap 'handle_attached_signal HUP 129' HUP
trap 'handle_attached_signal TERM 143' TERM
trap 'handle_attached_signal INT 130' INT

watch_output_has_wake() {
  local out=$1
  grep -Eq '^(signal:|stale:|check:|heartbeat($|:))' "$out" 2>/dev/null
}

# Detach a handling watcher that holds the lock before this arm returns a wake.
# Its internal argument lets attached Grok arms recognize the persistent holder.
# Grok notifies only when this arm exits, so the successor is not this arm's
# tracked child and must survive this process exiting. Sets GROK_SUCCESSOR_PID.
GROK_SUCCESSOR_PID=
start_grok_continuity_successor() {
  local pid deadline monitor_was_on=0
  GROK_SUCCESSOR_PID=
  [ "${FM_WATCH_GROK_CONTINUITY:-}" = 1 ] || return 1
  [ -e "$STATE/.afk" ] && return 1
  case $- in *m*) monitor_was_on=1 ;; esac
  set -m 2>/dev/null || true
  FM_WATCH_HANDLING_SUCCESSOR=1 FM_WATCH_GROK_HOLD=1 \
    nohup "$WATCH" --grok-hold >/dev/null 2>&1 </dev/null &
  pid=$!
  disown "$pid" 2>/dev/null || true
  [ "$monitor_was_on" -eq 1 ] || set +m 2>/dev/null || true
  deadline=$(( $(date +%s) + CONFIRM_TIMEOUT + 1 ))
  while :; do
    if healthy_watcher; then
      if [ "$HEALTHY_PID" != "$pid" ]; then
        kill -TERM "$pid" 2>/dev/null || true
      fi
      GROK_SUCCESSOR_PID=$HEALTHY_PID
      return 0
    fi
    fm_pid_alive "$pid" || return 1
    [ "$(date +%s)" -ge "$deadline" ] && break
    sleep 0.2
  done
  kill -TERM "$pid" 2>/dev/null || true
  return 1
}

watch_output_reason_type() {
  local out=$1 line
  line=$(grep -E '^(signal:|stale:|check:|heartbeat($|:))' "$out" 2>/dev/null | head -1 || true)
  case "$line" in
    signal:*) printf 'actionable-signal' ;;
    stale:*) printf 'actionable-stale' ;;
    check:*) printf 'actionable-check' ;;
    heartbeat*) printf 'actionable-heartbeat' ;;
    *) printf 'none' ;;
  esac
}

consume_child_output() {
  local out=$child_out pending_signal='' saved_traps
  saved_traps=$(trap -p HUP TERM INT)
  trap 'pending_signal=HUP' HUP
  trap 'pending_signal=TERM' TERM
  trap 'pending_signal=INT' INT
  [ -s "$out" ] && cat "$out"
  [ -z "$out" ] || rm -f "$out" 2>/dev/null || true
  child_out=
  eval "$saved_traps"
  [ -z "$pending_signal" ] || kill -s "$pending_signal" "$ARM_PID"
  return 0
}

handling_successor_generation() {
  [ -n "${FM_WATCH_PREDECESSOR_ARM_PID:-}" ] || return 0
  fm_recovery_marker_snapshot "$STATE/.watcher-down" || return 1
  case "$FM_RECOVERY_MARKER_TOKEN" in
    pending:downtime:*|pending:handling:*|announced:downtime:*|announced:handling:*) printf '%s' "${FM_RECOVERY_MARKER_TOKEN##*:}" ;;
    acked:*|'') ;;
    *) return 1 ;;
  esac
}

mode=arm
handling_generation=
handling_watcher_pid=
take_over_arm_pid=
case "${1:-}" in
  ''|arm|--arm) mode=arm ;;
  --restart) mode=restart ;;
  --stop) mode=stop ;;
  --take-over)
    mode=take-over
    take_over_arm_pid=${2:-}
    case "$take_over_arm_pid" in ''|*[!0-9]*) echo "watcher: invalid take-over arm pid" >&2; exit 2 ;; esac
    [ "$#" -eq 2 ] || { echo "watcher: unexpected take-over arguments" >&2; exit 2; }
    ;;
  --handling-delivered)
    mode=handling-delivered
    handling_generation=${2:-}
    [ "${3:-}" = --watcher-pid ] || { echo "watcher: invalid handling delivery confirmation" >&2; exit 2; }
    handling_watcher_pid=${4:-}
    case "$handling_generation" in ''|*[!A-Za-z0-9._-]*) echo "watcher: invalid recovery generation" >&2; exit 2 ;; esac
    case "$handling_watcher_pid" in ''|*[!0-9]*) echo "watcher: invalid successor watcher pid" >&2; exit 2 ;; esac
    [ "$#" -eq 4 ] || { echo "watcher: unexpected handling delivery arguments" >&2; exit 2; }
    ;;
  --detach-hold)
    mode=detach-hold
    [ "$#" -eq 1 ] || { echo "watcher: unexpected detach-hold arguments" >&2; exit 2; }
    ;;
  *) echo "usage: $(basename "$0") [--restart | --stop | --detach-hold | --take-over ARM_PID | --handling-delivered GENERATION --watcher-pid PID]" >&2; exit 2 ;;
esac

# Hook-owned detach. Confirm the hold, then return. Do not enter the tracked
# attach loop: the caller is a turn-end hook that must exit.
if [ "$mode" = detach-hold ]; then
  if [ -e "$STATE/.afk" ]; then
    echo "watcher: FAILED - away mode owns supervision" >&2
    exit 1
  fi
  if healthy_watcher; then
    report_attached
    exit 0
  fi
  # The empty-identity recovery the plain arm path below performs: a detached
  # hold started over that lock would only be refused by its live holder.
  if [ -e "$WATCH_LOCK/pid" ] \
    && [ -z "$(cat "$WATCH_LOCK/pid-identity" 2>/dev/null || true)" ]; then
    if ! clear_stale_recorded_watcher_lock; then
      echo "watcher: FAILED - empty-identity watcher lock could not be recovered safely"
      exit 1
    fi
  fi
  FM_WATCH_GROK_CONTINUITY=1
  export FM_WATCH_GROK_CONTINUITY
  if start_grok_continuity_successor; then
    echo "watcher: started pid=$GROK_SUCCESSOR_PID"
    exit 0
  fi
  echo "watcher: FAILED - no live watcher with a fresh beacon"
  exit 1
fi

if [ "$mode" = handling-delivered ]; then
  fm_pid_alive "$handling_watcher_pid" \
    && fm_watcher_lock_matches_pid "$STATE" "$WATCH" "$handling_watcher_pid" "$FM_HOME" \
    && fm_recovery_marker_begin_handling "$STATE/.watcher-down" "$handling_generation"
  exit $?
fi

# Home-scoped stop: only the watcher pid recorded in THIS home's lock. Waits
# for it to actually exit, so a fresh watcher either takes a released lock or
# reclaims a now-dead-pid stale lock instead of seeing the dying one as a live
# holder and no-opping. Sets STOPPED_PID to the pid it stopped.
STOPPED_PID=
stop_home_watcher() {
  local lock_pid identity rc=0
  lock_pid=$(cat "$WATCH_LOCK/pid" 2>/dev/null || true)
  if ! fm_pid_alive "$lock_pid"; then
    if [ "$mode" = stop ] && [ -n "$lock_pid" ]; then
      identity=$(cat "$WATCH_LOCK/pid-identity" 2>/dev/null || true)
      if ! watcher_cleanup_complete "$lock_pid" "$identity"; then
        cycle_begin "$lock_pid" attached "$identity"
        consume_cycle_delivery || true
        return 1
      fi
    fi
    return 0
  fi
  if ! fm_watcher_lock_matches_pid "$STATE" "$WATCH" "$lock_pid" "$FM_HOME"; then
    if ! clear_stale_recorded_watcher_lock; then
      echo "watcher: FAILED - stale watcher recovery state could not be persisted" >&2
      return 1
    fi
    if [ -n "$EMPTY_IDENTITY_REPLACED_PID" ]; then
      STOPPED_PID=$EMPTY_IDENTITY_REPLACED_PID
      return 0
    fi
    fm_watcher_lock_matches_pid "$STATE" "$WATCH" "$lock_pid" "$FM_HOME" || return 0
  fi
  identity=$FM_WATCHER_MATCHED_IDENTITY
  fm_watcher_stop_tree "$lock_pid" "$identity" 5 || true
  STOPPED_PID=$lock_pid
  if fm_pid_alive "$lock_pid"; then
    echo "watcher: FAILED - pid=$lock_pid did not stop"
    return 1
  fi
  watcher_cleanup_complete "$lock_pid" "$identity" || rc=1
  if [ "$mode" = stop ] || [ "$rc" -ne 0 ]; then
    cycle_begin "$lock_pid" attached "$identity"
    consume_cycle_delivery || true
  fi
  [ "$mode" != stop ] || return "$rc"
  return 0
}

if [ "$mode" = restart ]; then
  stop_home_watcher || exit 1
fi

if [ "$mode" = stop ]; then
  stop_home_watcher || exit 1
  if [ -n "$STOPPED_PID" ] && fm_pid_alive "$STOPPED_PID"; then
    echo "watcher: FAILED - pid=$STOPPED_PID did not stop"
    exit 1
  elif [ -n "$STOPPED_PID" ]; then
    echo "watcher: stopped pid=$STOPPED_PID"
  else
    echo "watcher: none running"
  fi
  exit 0
fi

# Stop the watcher the named arm owns, by its locked identity, and wait for it
# to exit (header, --take-over). Returns 3 after printing the reason that cycle
# delivered before the stop landed, 0 once it stopped without delivering, and
# 1 when it was not stopped (its handover state was unreadable, or it outlived
# the stop), which leaves it to the plain attach below.
take_over_cycle() {  # <watcher-pid> <identity>
  local pid=$1 i owner_signal
  cycle_begin "$pid" attached "$2"
  fm_recovery_marker_handover_snapshot "$STATE/.watcher-down" || return 1
  if attached_holder_live "$pid"; then
    fm_watcher_stop_tree "$pid" "$2" 5 || true
  fi
  if fm_pid_alive "$pid"; then
    return 1
  fi
  if ! watcher_cleanup_complete "$pid" "$cycle_watcher_identity"; then
    consume_cycle_delivery || true
    cycle_log_append 1 none taken-over-cleanup-failed none
    exit 1
  fi
  if consume_cycle_delivery; then
    cycle_log_append unknown unknown taken-over-delivered-wake none
    return 3
  fi
  # Only the owner can wait on this watcher and distinguish our TERM from a
  # self-exit that raced the stop. Give its post-wait ledger append a short bound.
  i=0
  owner_signal=
  while [ "$i" -lt 50 ]; do
    owner_signal=$(awk -F '\t' -v arm="$take_over_arm_pid" -v watcher="$pid" '
      $1 == "arm_pid=" arm && $2 == "watcher_pid=" watcher { signal = $7 }
      END { sub(/^signal=/, "", signal); print signal }
    ' "$CYCLE_LOG" 2>/dev/null || true)
    [ -z "$owner_signal" ] || break
    sleep 0.02
    i=$((i + 1))
  done
  if [ "$owner_signal" = TERM ]; then
    fm_recovery_marker_handover_restore "$STATE/.watcher-down" \
      "$FM_RECOVERY_HANDOVER_TOKEN" "$FM_RECOVERY_HANDOVER_SEQ" || true
    cycle_log_append unknown unknown taken-over none
  else
    cycle_log_append unknown unknown taken-over-unconfirmed-stop none
  fi
  return 0
}

TAKEN_OVER=0
if [ "$mode" = take-over ]; then
  mode=arm
  if healthy_watcher \
    && [ "$(ps -o ppid= -p "$HEALTHY_PID" 2>/dev/null | tr -d ' ')" = "$take_over_arm_pid" ]; then
    take_over_cycle "$HEALTHY_PID" "$HEALTHY_IDENTITY"
    case $? in
      0) TAKEN_OVER=1 ;;
      3) exit 0 ;;
    esac
  fi
fi

# If a genuinely live+fresh watcher already holds the lock, do not start a second
# one - attach to that cycle and wait until it ends so the harness notify fires
# then, not as an immediate empty wake. (--restart skips this: it just stopped
# this home's watcher and wants a fresh one.)
if [ "$mode" = arm ] && healthy_watcher; then
  cycle_mark_predecessor_successor "attached:$HEALTHY_PID"
  cycle_begin "$HEALTHY_PID" attached "$HEALTHY_IDENTITY"
  report_attached
  attach_and_wait "$HEALTHY_PID"
  exit $?
fi

# The same attach for a holding watcher whose beacon is already stale but not
# stalled (stale_holding_watcher): spawning a child here would only be refused
# by that live holder, leaving queued work with no reporter until eviction.
if [ "$mode" = arm ] && stale_holding_watcher; then
  cycle_mark_predecessor_successor "attached:$HEALTHY_PID"
  cycle_begin "$HEALTHY_PID" attached "$HEALTHY_IDENTITY"
  report_attached
  attach_and_wait "$HEALTHY_PID"
  exit $?
fi

# An empty pid-identity fails health checks but pid-liveness keeps a fresh child
# out. Use the shared recovery boundary before launching another child; it also
# preserves a holder that completes identity publication during this race.
if [ "$mode" = arm ] && [ -e "$WATCH_LOCK/pid" ] \
  && [ -z "$(cat "$WATCH_LOCK/pid-identity" 2>/dev/null || true)" ]; then
  if ! clear_stale_recorded_watcher_lock; then
    echo "watcher: FAILED - empty-identity watcher lock could not be recovered safely"
    exit 1
  fi
fi

# Start a watcher as a tracked child and confirm it before settling in. The child
# stays our child for its whole life: we wait on it, so killing this arm (the
# harness-tracked task) tears the watcher down too, and the watcher's eventual
# wake exit propagates out so the harness re-notifies firstmate.
child=
child_out=
OWNED_STALL_WATCHDOG=
OWNED_STALL_MARK=
# stop_owned_stall_watchdog: end the side watchdog wait_owned_child starts.
stop_owned_stall_watchdog() {
  [ -n "$OWNED_STALL_WATCHDOG" ] || return 0
  kill "$OWNED_STALL_WATCHDOG" 2>/dev/null || true
  wait "$OWNED_STALL_WATCHDOG" 2>/dev/null || true
  OWNED_STALL_WATCHDOG=
  [ -z "$OWNED_STALL_MARK" ] || rm -f "$OWNED_STALL_MARK.ref" 2>/dev/null || true
}

cleanup_child() {
  stop_owned_stall_watchdog
  [ -z "$OWNED_STALL_MARK" ] || rm -f "$OWNED_STALL_MARK" 2>/dev/null || true
  if [ -n "$child" ] && fm_pid_alive "$child"; then
    if fm_watcher_lock_matches_pid "$STATE" "$WATCH" "$child" "$FM_HOME"; then
      cycle_watcher_identity=$FM_WATCHER_MATCHED_IDENTITY
    fi
    fm_watcher_stop_tree "$child" "" 5 || true
  fi
}

# The watcher installs its EXIT cleanup trap immediately after claiming the
# singleton and publishes its home-bound lock identity right after that. TERM
# before that identity is complete can still land mid-claim - abandoning the
# steal mutex or a startup lock - so a stop is forwarded only once the
# identity matches the child (the startup safe point) or once the state
# directory holding those locks is gone; otherwise this waits for the child to
# exit on its own. No deadline overrides it; startup identity-publication
# failure exits through the child's cleanup rather than stranding this wait.
term_child_at_safe_point() {
  # The cheap gate reads only files the child itself writes after its trap
  # installs: the claimed pid plus all three identity records. The full
  # fm_watcher_lock_matches_pid proof (a ps-backed identity compare) is not
  # needed here - our own child pid cannot be recycled while it still lives -
  # and would add a ps fork per iteration on a host that is already loaded.
  while fm_pid_alive "$child"; do
    if [ ! -d "$STATE" ]; then
      kill -TERM "$child" 2>/dev/null || true
      break
    fi
    if [ "$(cat "$WATCH_LOCK/pid" 2>/dev/null || true)" = "$child" ] \
      && [ -s "$WATCH_LOCK/fm-home" ] \
      && [ -s "$WATCH_LOCK/watcher-path" ] \
      && [ -s "$WATCH_LOCK/pid-identity" ]; then
      kill -TERM "$child" 2>/dev/null || true
      break
    fi
    sleep 0.1
  done
  wait "$child" 2>/dev/null
}

# shellcheck disable=SC2329 # Invoked indirectly by the signal traps below.
handle_arm_signal() {
  local signal=$1 rc=$2
  trap '' HUP TERM INT
  if [ -n "$child" ] && fm_pid_alive "$child"; then
    # Wait for startup to publish its home-bound lock identity before
    # forwarding TERM, so stale-lock acquisition can finish without abandoning
    # the steal mutex. Never wait past the startup confirmation deadline.
    while fm_pid_alive "$child"; do
      if fm_watcher_lock_matches_pid "$STATE" "$WATCH" "$child" "$FM_HOME" \
        || [ "$(date +%s)" -ge "$deadline" ]; then
        [ -z "$FM_WATCHER_MATCHED_IDENTITY" ] || cycle_watcher_identity=$FM_WATCHER_MATCHED_IDENTITY
        # The tree stop is bounded (TERM, then KILL after its grace), so a
        # watcher wedged in a blocking write cannot hold this handler forever.
        cleanup_child
        break
      fi
      sleep 0.02
    done
    wait "$child" 2>/dev/null || true
  fi
  consume_child_output
  watcher_cleanup_complete "$cycle_watcher_pid" "$cycle_watcher_identity" || rc=1
  cycle_log_append "$rc" "$signal" arm-interrupted none
  cleanup_child
  exit "$rc"
}

trap 'handle_arm_signal HUP 129' HUP
trap 'handle_arm_signal TERM 143' TERM
trap 'handle_arm_signal INT 130' INT

child_out=$(mktemp "$STATE/.watch-arm-output.XXXXXX") || {
  echo "watcher: FAILED - no live watcher with a fresh beacon"
  exit 1
}
# date(1) exposes whole seconds. Keep the configured confirmation budget from
# collapsing when startup begins just before the next second boundary.
deadline=$(( $(date +%s) + CONFIRM_TIMEOUT + 1 ))
if [ "${FM_WATCH_MANAGED_HOLD:-}" = 1 ]; then
  FM_WATCH_MANAGED_HOLD=1 "$WATCH" --managed-hold >"$child_out" &
elif [ -n "${FM_WATCH_PREDECESSOR_ARM_PID:-}" ]; then
  FM_WATCH_HANDLING_SUCCESSOR=1 "$WATCH" >"$child_out" &
else
  "$WATCH" >"$child_out" &
fi
child=$!
cycle_begin "$child" started "$(fm_pid_identity "$child" 2>/dev/null || true)"
child_done=0

owned_child_finished() {
  local rc=$1 signal reason_type status successor failure_reported=0
  signal=$(cycle_signal_name "$rc")
  if ! watcher_cleanup_complete "$cycle_watcher_pid" "$cycle_watcher_identity"; then
    [ "$rc" -ne 0 ] || rc=1
    failure_reported=1
  fi
  if [ "$rc" -eq 0 ] && watch_output_has_wake "$child_out"; then
    reason_type=$(watch_output_reason_type "$child_out")
    successor=none
    if start_grok_continuity_successor; then
      successor="started:$GROK_SUCCESSOR_PID"
    fi
    cycle_log_append "$rc" "$signal" "$reason_type" "$successor"
    consume_child_output
    child=
    return 0
  fi

  if [ "$rc" -eq 0 ]; then
    if wait_for_healthy_successor; then
      cycle_log_append "$rc" "$signal" unexpected-clean-exit "attached:$HEALTHY_PID"
      consume_child_output
      child=
      cycle_mark_predecessor_successor "attached:$HEALTHY_PID"
      report_attached
      cycle_begin "$HEALTHY_PID" attached "$HEALTHY_IDENTITY"
      attach_and_wait "$HEALTHY_PID"
      return $?
    fi
    consume_child_output
    child=
    child_out=
    if [ -n "$ARM_GROUND_MISSING" ]; then
      fail_arm_ground_gone
      return 1
    fi
    if close_unobserved_cycle; then
      cycle_log_append "$rc" "$signal" clean-exit-delivered-wake none
      return 0
    fi
    cycle_log_append "$rc" "$signal" unexpected-clean-exit none
    return 1
  fi

  reason_type="nonzero-exit"
  [ "$signal" = none ] || reason_type="signal-exit"
  cycle_log_append "$rc" "$signal" "$reason_type" none
  grep -q '^watcher: FAILED' "$child_out" 2>/dev/null && failure_reported=1
  consume_child_output
  if [ "$failure_reported" -eq 0 ]; then
    echo "watcher: FAILED - watcher cycle exited $rc without an actionable reason"
  fi
  child=
  status=$rc
  [ "$status" -gt 0 ] || status=1
  return "$status"
}

# owned_stall_watchdog <mark>: runs in its own subshell beside the arm's wait on
# the watcher it started. It tests that watcher against the stall bound, then
# again every STALL_CHECK seconds; on a stall it records the beacon age in
# <mark> and sends the arm ALRM. It ends with the watcher or the arm, or on
# TERM, and signals nothing but the arm.
# Each check first tries to prove, with builtins only, that the beacon is
# younger than the stall bound. The watchdog writes a witness file,
# <mark>.ref (a real write, so its mtime is the write time on every
# filesystem), and notes $SECONDS; a beacon that is newer than the witness
# right now (`test -nt`) was written after it. While that witness is less than
# the bound old, fm_watcher_stalled could only answer "not stalled", so the
# check skips it. Any other check - no witness yet, a beacon not newer than it
# (a same-second write, a quiet watcher, or a beacon moved back in time), or a
# witness near the bound - runs fm_watcher_stalled exactly as before, so the
# stall verdict and its timing are unchanged while a healthy wait forks only
# its sleep. The witness is renewed once it is half the bound old; the next
# beacon write proves freshness against the new one.
owned_stall_watchdog() {
  local mark=$1 nap='' ref="$1.ref" ref_at='' now
  trap - HUP INT ALRM
  trap '[ -z "$nap" ] || kill "$nap" 2>/dev/null; rm -f "$ref" 2>/dev/null; exit 0' TERM
  while fm_pid_alive "$child" && fm_pid_alive "$ARM_PID"; do
    now=$SECONDS
    # +1 covers the whole-second truncation of both clocks.
    if [ -z "$ref_at" ] || [ ! -e "$ref" ] || [ ! "$BEAT" -nt "$ref" ] \
      || [ $((now - ref_at + 1)) -ge "$STALL_BOUND" ]; then
      if fm_watcher_stalled "$STATE" "$WATCH" "$child" "$FM_HOME" 0 own; then
        printf '%s\n' "$FM_WATCHER_STALL_AGE" > "$mark"
        rm -f "$ref" 2>/dev/null
        kill -ALRM "$ARM_PID" 2>/dev/null
        exit 0
      fi
    fi
    if [ -z "$ref_at" ] || [ $((now - ref_at)) -ge $((STALL_BOUND / 2)) ]; then
      if printf '%s\n' "$now" > "$ref" 2>/dev/null; then
        ref_at=$now
      else
        ref_at=
      fi
    fi
    sleep "$STALL_CHECK" &
    nap=$!
    wait "$nap"
    nap=
  done
  rm -f "$ref" 2>/dev/null
  exit 0
}

# wait_owned_child: wait for the started watcher, but stop it (and everything
# under it) once its beacon reaches the stall bound while it still holds this
# home's lock, exactly as the attached path gives up on a stalled holder.
# The arm blocks in one `wait`, so it spends nothing while the watcher runs and
# sees a wake the moment the watcher exits; only the side watchdog above
# checks the stall bound, which interrupts that wait with ALRM.
# Returns the watcher's exit status, or exits the arm with a typed FAILED line.
wait_owned_child() {
  local age mark rc
  mark="${child_out:-$STATE/.watch-arm-output.$ARM_PID}.stall"
  rm -f "$mark"
  OWNED_STALL_MARK=$mark
  # Installed before the watchdog starts, so its ALRM can never find the
  # default action (which would end the arm).
  trap 'OWNED_STALL_SIGNALLED=1' ALRM
  owned_stall_watchdog "$mark" &
  OWNED_STALL_WATCHDOG=$!
  while :; do
    OWNED_STALL_SIGNALLED=0
    rc=0
    wait "$child" || rc=$?
    # The watchdog writes its mark before it signals, so only the mark means a
    # stall. Any other ALRM interrupts the wait without ending the watcher.
    [ ! -s "$mark" ] || break
    if [ "$OWNED_STALL_SIGNALLED" != 1 ] || [ "$rc" -le 128 ] || ! fm_pid_alive "$child"; then
      break
    fi
  done
  stop_owned_stall_watchdog
  trap - ALRM
  if [ -s "$mark" ]; then
    age=$(cat "$mark" 2>/dev/null)
    rm -f "$mark"
    OWNED_STALL_MARK=
    trap - HUP TERM INT
    cycle_log_append unknown unknown started-holder-stalled none
    consume_child_output
    cleanup_child
    wait "$child" 2>/dev/null || true
    echo "watcher: FAILED - started watcher pid=$child stalled (beacon ${age}s at or past hard bound ${STALL_BOUND}s)"
    exit 1
  fi
  rm -f "$mark"
  OWNED_STALL_MARK=
  return "$rc"
}

# Verify the outcome: poll until this child is the confirmed healthy watcher, or
# until some other watcher legitimately holds the singleton (a startup race), or
# until the child gives up. Only then print the honest line.
while :; do
  if healthy_watcher; then
    if [ "$HEALTHY_PID" = "$child" ]; then
      if grep -q '^watcher: replaced stalled pid ' "$child_out" 2>/dev/null; then
        # The child evicted a live holder whose beacon stalled past the hard
        # bound (bin/fm-watch.sh evict_stalled_holder). Ledger that as its own
        # row - lock_before still names the evicted holder - then reopen this
        # cycle so its ordinary close row follows as usual.
        cycle_log_append 0 none stalled-holder-replaced "started:$child"
        cycle_begin "$child" started "$HEALTHY_IDENTITY"
      fi
      cycle_refresh_lock_before
      if ! handling_generation=$(handling_successor_generation); then
        cleanup_child
        wait "$child" 2>/dev/null || true
        consume_child_output
        cycle_log_append 1 none handling-handoff-failed none
        echo "watcher: FAILED - established successor could not inspect handling state"
        exit 1
      fi
      cycle_mark_predecessor_successor "started:$child"
      [ "$TAKEN_OVER" -eq 0 ] || cycle_mark_predecessor_successor "started:$child" "$ARM_PID"
      if [ -n "$handling_generation" ]; then
        echo "watcher: started pid=$child (beacon fresh) recovery-generation=$handling_generation"
      else
        echo "watcher: started pid=$child (beacon fresh)"
      fi
      wait_owned_child
      rc=$?
      owned_child_finished "$rc"
      exit $?
    fi
    # Another watcher won the singleton; our child stood down.
    wait "$child"
    rc=$?
    owned_child_finished "$rc"
    exit $?
  fi
  if [ "$child_done" -eq 0 ] && ! fm_pid_alive "$child"; then
    wait "$child"
    rc=$?
    child_done=1
    owned_child_finished "$rc"
    exit $?
  fi
  if arm_ground_gone; then
    cleanup_child
    wait "$child" 2>/dev/null || true
    fail_arm_ground_gone
    exit 1
  fi
  [ "$(date +%s)" -ge "$deadline" ] && break
  sleep 0.2
done

cleanup_child
wait "$child" 2>/dev/null
rc=$?
consume_child_output
cycle_log_append "$rc" "$(cycle_signal_name "$rc")" confirmation-timeout none
echo "watcher: FAILED - no live watcher with a fresh beacon"
exit 1
