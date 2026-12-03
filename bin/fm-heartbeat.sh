#!/usr/bin/env bash
# fm-heartbeat.sh - publish a bounded fleet heartbeat ledger for self-watching.
#
# Usage:
#   fm-heartbeat.sh --write  atomically write state/heartbeat.json (best-effort)
#
# Each run observes bin/fm-fleet-snapshot.sh --json under FM_HEARTBEAT_SNAPSHOT_TIMEOUT
# (default 120 seconds: the snapshot's own inner bounds - per-task crew-state
# reads in concurrency batches, secondmate collection, and per-task endpoint
# probes - sum past 30 seconds at fleet scale under load, and a 30-second
# budget made every loaded run publish an empty task list), enriches that
# snapshot with git, no-mistakes, inbox, terminal, and transcript facts, reads
# weekly model allowance left once from quota-axi, and never
# guesses: unread fields carry {unknown:true,reason}. Every primary and per-task
# read that can block has its own bound (FM_HEARTBEAT_READ_TIMEOUT, default 3
# seconds, and FM_HEARTBEAT_NM_TIMEOUT, default 2); a shell function that only
# reads local files, such as a transcript tail, runs without one, and a local
# git or file command keeps that bound in its lean form (heartbeat_local_read).
# FM_HEARTBEAT_QUOTA_TIMEOUT (default 10
# seconds) bounds that one quota-axi read. FM_HEARTBEAT_DEADLINE (default 240
# seconds) stops starting new task reads. A deadline hit or a TERM, INT, or HUP
# still publishes what was read, with unknown rows for the rest. A SIGKILL cannot
# publish; the next run sweeps what it left. All temp files live in one private
# state/.heartbeat-work.* directory, and the ledger is renamed from it.
#
# Top-level fields:
#   schema            stable id fm-heartbeat.v1
#   generated         UTC observation time for this execution
#   generated_epoch   Unix seconds for generated
#   published_epoch   Unix seconds stamped at the successful publication; the
#                     health verdict measures heartbeat age from this stamp
#   fm_home           resolved operational home
#   stale_after_secs  the stale bound: the watcher's configured cycle period
#                     (bin/fm-watch.sh), passed as FM_HEARTBEAT_CYCLE_SECS,
#                     scaled by this launch's load factor (see below),
#                     never the wake heartbeat cadence,
#                     plus the stale-grace-secs key of config/heartbeat
#                     (default 60; docs/configuration.md), plus one whole-run cap;
#                     null while the cycle period is missing or unusable.
#                     The whole-run cap is max(FM_HEARTBEAT_DEADLINE, FM_HEARTBEAT_SNAPSHOT_TIMEOUT)
#                     + FM_HEARTBEAT_DISCOVERY_TIMEOUT (default 60)
#                     + FM_HEARTBEAT_QUOTA_TIMEOUT + an overrun of
#                     17 * (max(READ, NM timeout) + 1) + 5 * (5 + 1) + 3
#                     seconds: an allowance of 17 bounded reads (more than the
#                     primary or the one task row in flight when the deadline
#                     passes now makes) for that row, each
#                     with the 1 s kill slack of bin/fm-timeout-lib.sh; the 5 s
#                     bound of the opt-in no-mistakes home resolver
#                     (bin/fm-nm-run-lib.sh fm_nm_bounded, a hard limit that
#                     kills a TERM-ignoring read), with its slack, for each of that
#                     row's up to 5 resolver calls (the 4 no-mistakes host
#                     reads and the state database lookup of an incomplete
#                     run table); and that slack on the snapshot, discovery
#                     and quota bounds. The watcher's independent ticker
#                     checks for relevant changes and idle deadlines independently
#                     of the watcher loop, and waits for an in-flight run before
#                     launching again. The bound allows for a collection run
#                     after the idle deadline, with the grace for polling slack.
#                     A dead publisher stamps nothing more and reads past the bound
#                     stale_after_secs after its last publication: that is the
#                     detection delay, plus the verdict reader's own cadence.
#                     With the defaults (DEADLINE 240, READ 3) the cap is 411 s,
#                     so without load throttling the watcher's default 300 s
#                     idle cycle and a 60 s grace give a 771 s delay.
#   throttled         true when this publication's stale_after_secs counted the
#                     host-load throttled cycle (see the throttle paragraph
#                     below), else false
#   snapshot          {ok, schema, generated, failure} for the fleet snapshot read
#   primary           supervising firstmate session (not a ship/scout task row)
#     terminal          {backend, target, present} from this writer's environment
#     session           {trusted_id, anchor_pid, recorded} read from the lock
#     writer            {anchor_pid, session_id}: the harness session this writer
#                       runs in, by the anchor and trusted-id rules bin/fm-lock.sh
#                       stamps the lock with; unknown outside any harness session,
#                       such as an away daemon in its own detached terminal
#     last_turn         {observed_at, age_seconds, source}
#     unread_inbox_age_seconds  age of the oldest pending captain inbox note
#                       (state/inbox/*.note), or null when none is pending, so
#                       an external leash can see an unread-note stall without
#                       reading the pane
#     composer_state    empty|pending|pending-unproven|unknown
#     context_left      {used_tokens, remaining, derived}; remaining is {percent, source}
#                       from the harness's own "N% until auto-compact" pane text, else
#                       unknown; derived is {percent, source} from the shared context
#                       reading (bin/fm-context-reading-lib.sh) of the transcript, else
#                       unknown, and always unknown while a state or config directory
#                       override is in use; no window size is ever assumed
#   tasks[]           one row per snapshot task id, sorted by id
#     id
#     terminal          {backend, target, exists} from snapshot endpoint
#                       (a remote task's worktree path names its own host, so it
#                       is never read here: session has no transcript, and
#                       last_commit, last_push and no_mistakes_run are unknown)
#     session           {id} from the worktree's one Claude transcript written since
#                       the spawn_gen epoch; unknown with no such transcript or epoch,
#                       and "ambiguous transcript" when more than one qualifies, which
#                       also blanks last_turn and used_tokens; context_left.remaining
#                       and a terminal last_output_time stay, and last_output_time
#                       reports the same reason only when no terminal marker qualifies
#     last_turn         as primary
#     composer_state    as primary; read only for a live local endpoint
#     context_left      as primary
#     stage             {state, source, detail} from snapshot current_state
#     last_commit       {sha, branch}; branch is unknown when the worktree left
#                       the recorded branch or its branch is unread
#     last_push         {sha, ref}: the local no-mistakes tracking ref, else origin;
#                       never a network read; unknown in the same branch cases
#     pr_head           string; null when the task records no PR
#     no_mistakes_run   {run_id, step, active} for the run the snapshot's crew-state
#                       read selected (the `run:` field of its run-step reading),
#                       else for the run fm_nm_select_run picks; either way one
#                       id-addressed read re-checks the run's id and branch and
#                       gives its step and head; the daemon answer that qualifies
#                       an active run is probed once per heartbeat run and
#                       shared with the snapshot's crew-state reads
#                       (fm_nm_daemon_answer_shared in bin/fm-nm-run-lib.sh);
#                       null when it finds no run on the branch; unknown, not a
#                       failure, in a repo with no gate or for a run that fails
#                       the fm-nm-run-lib.sh attribution rule; unknown when the
#                       worktree left the recorded branch; active is unknown
#                       for an active record whose daemon answered down
#     last_output_time  {observed_at, age_seconds, source}: terminal (the watcher's
#                       pane-change marker) or transcript, each only from since the
#                       spawn_gen epoch; a secondmate's marker is never read, since
#                       the watcher does not refresh it for that kind
#     open_asks         {decisions, inbox_unhandled}
#   ready_pr_discovery  bin/fm-ready-pr-discovery.sh --json: no-mistakes runs
#                     parked with a PR ready or at a gate in every registered
#                     repo, owned or orphan; {unknown:true,reason} when unread.
#   weekly_allowance  weekly model allowance left, not a trust score. No trust-score
#                     owner exists. {status:"ok",windows:[{provider,id,
#                     percent_remaining}]} when quota-axi names a weekly window,
#                     otherwise {unknown:true,reason}. A miss is not a failure.
#   failure           null only on a clean run, else {reason, count} naming every
#                     read that failed or timed out; absent evidence is not a failure
#
# FM_HEARTBEAT_SNAPSHOT_SCRIPT may name a replacement snapshot producer; tests
# use it to simulate slow reads without touching the real fleet snapshot.
# Independent --write triggers coalesce at a per-home nonblocking entry lock;
# only its holder collects, sweeps scratch, and publishes. Later triggers retry
# normally, including after a writer dies. The snapshot waits for the shared
# fleet collector lock for at most half of FM_HEARTBEAT_SNAPSHOT_TIMEOUT; if
# another collection still holds it (bin/fm-fleet-snapshot.sh exit 75), this
# run publishes nothing, rather than publishing a snapshot failure, and exits
# 75, so the last good ledger stays in place and the watcher's ticker retries
# such a launch at its next poll.
#
# bin/fm-watch.sh runs --write detached and single-flight from an independent
# ticker under the cadence owned by bin/fm-watch.sh's collection scheduling
# section, so no read here can hold a watcher poll and no watcher
# loop work can delay a launch.
#
# Host-load throttle (bin/fm-load-lib.sh owns the probe and multiplier):
# while the 1-minute load is above the throttle threshold, a launch more
# than one base cycle short of the throttled cycle interval after the
# previous publication's launch (its generated_epoch) exits 0 without
# publishing or starting a snapshot. stale_after_secs counts the throttled
# cycle and the ledger records that as throttled:true, and the guard skips
# only after such a publication, so the first launch under load still
# publishes the extended bound and the health verdict never reads the
# deliberate gap as a dead publisher. A calm load restores the ordinary
# cadence on the next launch. The load is read once per launch: the watcher
# passes the throttle factor it used for this launch's next idle due as
# FM_HEARTBEAT_LOAD_FACTOR, and both the guard and the stale bound use that
# factor; a direct invocation without it probes the load once at startup.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
PROJECTS="${FM_PROJECTS_OVERRIDE:-$FM_HOME/projects}"
LEDGER="$STATE/heartbeat.json"

FM_HEARTBEAT_SNAPSHOT_TIMEOUT=${FM_HEARTBEAT_SNAPSHOT_TIMEOUT:-120}
FM_HEARTBEAT_READ_TIMEOUT=${FM_HEARTBEAT_READ_TIMEOUT:-3}
FM_HEARTBEAT_NM_TIMEOUT=${FM_HEARTBEAT_NM_TIMEOUT:-2}
FM_HEARTBEAT_QUOTA_TIMEOUT=${FM_HEARTBEAT_QUOTA_TIMEOUT:-10}
FM_HEARTBEAT_DEADLINE=${FM_HEARTBEAT_DEADLINE:-240}
FM_HEARTBEAT_CONCURRENCY=${FM_HEARTBEAT_CONCURRENCY:-4}

case "${1:-}" in
  --write) ;;
  -h|--help)
    sed -n '2,${/^#/!q;p;}' "$0" | sed 's/^# \{0,1\}//'
    exit 0
    ;;
  *) sed -n '2,${/^#/!q;p;}' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2 ;;
esac

# A digit-only value reads as decimal even with leading zeros (08 is 8, never
# octal), so the run-cap arithmetic below cannot misread or reject it.
heartbeat_seconds() {  # <value> <default>
  case "$1" in ''|*[!0-9]*) printf '%s\n' "$2"; return ;; esac
  case "$((10#$1))" in 0) printf '%s\n' "$2" ;; *) printf '%s\n' "$((10#$1))" ;; esac
}
FM_HEARTBEAT_SNAPSHOT_TIMEOUT=$(heartbeat_seconds "$FM_HEARTBEAT_SNAPSHOT_TIMEOUT" 120)
FM_HEARTBEAT_READ_TIMEOUT=$(heartbeat_seconds "$FM_HEARTBEAT_READ_TIMEOUT" 3)
FM_HEARTBEAT_NM_TIMEOUT=$(heartbeat_seconds "$FM_HEARTBEAT_NM_TIMEOUT" 2)
FM_HEARTBEAT_QUOTA_TIMEOUT=$(heartbeat_seconds "$FM_HEARTBEAT_QUOTA_TIMEOUT" 10)
FM_HEARTBEAT_DEADLINE=$(heartbeat_seconds "$FM_HEARTBEAT_DEADLINE" 240)
FM_HEARTBEAT_CONCURRENCY=$(heartbeat_seconds "$FM_HEARTBEAT_CONCURRENCY" 4)

command -v jq >/dev/null 2>&1 || {
  echo 'fm-heartbeat: jq is required' >&2
  exit 1
}

# shellcheck source=bin/fm-timeout-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-timeout-lib.sh"
# shellcheck source=bin/fm-supervisor-target-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-supervisor-target-lib.sh"
# shellcheck source=bin/fm-backend.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-backend.sh"
# Pre-source default tmux backend first (which sources fm-session-lock-lib.sh
# and fm-tmux-lib.sh) so we never parse the 950-line session-lock lib twice.
fm_backend_source tmux >/dev/null 2>&1 || true
# shellcheck source=bin/fm-warm-compact-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-warm-compact-lib.sh"
# shellcheck source=bin/fm-nm-run-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-nm-run-lib.sh"
# shellcheck source=bin/fm-session-lock-lib.sh
# shellcheck disable=SC1091
declare -F fm_session_lock_anchor_pid >/dev/null 2>&1 || . "$SCRIPT_DIR/fm-session-lock-lib.sh"
# shellcheck source=bin/fm-classify-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-classify-lib.sh"
# shellcheck source=bin/fm-context-footer-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-context-footer-lib.sh"
# shellcheck source=bin/fm-context-reading-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-context-reading-lib.sh"
# The unread captain inbox age rule has one owner, shared with fm-inbox.sh.
# shellcheck source=bin/fm-captain-inbox-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-captain-inbox-lib.sh"
# Host-load throttling of this periodic publication; the library owns the
# probe, threshold, and interval multiplier.
# shellcheck source=bin/fm-load-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-load-lib.sh"
case "${FM_HEARTBEAT_LOAD_FACTOR:-}" in
  '' | 0* | *[!0-9]*) HEARTBEAT_LOAD_FACTOR=$(fm_load_factor) ;;
  *) HEARTBEAT_LOAD_FACTOR=$FM_HEARTBEAT_LOAD_FACTOR ;;
esac

# Select BSD vs GNU stat and date syntax once at startup.
if [ "$(uname -s 2>/dev/null || true)" = Darwin ]; then
  file_mtime() {
    local m
    m=$(/usr/bin/stat -f %m "$1" 2>/dev/null) || return 1
    case "$m" in ''|*[!0-9]*) return 1 ;; esac
    printf '%s\n' "$m"
  }
  # shellcheck disable=SC2329 # Invoked from heartbeat_worktree_transcript via heartbeat_local_read.
  file_mtime_size() {
    local m s
    IFS=' ' read -r m s <<< "$(/usr/bin/stat -f '%m %z' "$1" 2>/dev/null)" || return 1
    case "$m" in ''|*[!0-9]*) return 1 ;; esac
    case "$s" in ''|*[!0-9]*) return 1 ;; esac
    printf '%s %s\n' "$m" "$s"
  }
  heartbeat_iso_to_epoch() {
    date -u -j -f '%Y-%m-%dT%H:%M:%SZ' "$1" +%s 2>/dev/null
  }
else
  file_mtime() {
    local m
    m=$(stat -c %Y "$1" 2>/dev/null) || return 1
    case "$m" in ''|*[!0-9]*) return 1 ;; esac
    printf '%s\n' "$m"
  }
  # shellcheck disable=SC2329 # Invoked from heartbeat_worktree_transcript via heartbeat_local_read.
  file_mtime_size() {
    local m s
    IFS=' ' read -r m s <<< "$(stat -c '%Y %s' "$1" 2>/dev/null)" || return 1
    case "$m" in ''|*[!0-9]*) return 1 ;; esac
    case "$s" in ''|*[!0-9]*) return 1 ;; esac
    printf '%s %s\n' "$m" "$s"
  }
  heartbeat_iso_to_epoch() {
    date -u -d "$1" +%s 2>/dev/null
  }
fi

HEARTBEAT_NOW=${FM_HEARTBEAT_NOW:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}
HEARTBEAT_EPOCH=$(heartbeat_iso_to_epoch "$HEARTBEAT_NOW" || date +%s)

# Task transcript JSONL parsing can be deferred into the single fleet jq pass
# whenever per-task derived context percent cannot be computed in bash.
HEARTBEAT_NEED_TASK_DERIVED=0
if [ "$STATE" = "$FM_HOME/state" ] && [ "$CONFIG" = "$FM_HOME/config" ] \
  && { [ -f "$FM_HOME/state/compact-point" ] || [ -f "$FM_HOME/config/handoff-trigger" ]; }; then
  HEARTBEAT_NEED_TASK_DERIVED=1
fi

# Pure-bash TOON scalar extraction & quote stripping (avoids sed/head/awk forks).
heartbeat_nm_field() {  # <toon-output> <key>
  local key=$2 line
  while IFS= read -r line; do
    line=${line#"${line%%[![:space:]]*}"}
    case "$line" in
      "$key:"*)
        line=${line#"$key:"}
        line=${line#"${line%%[![:space:]]*}"}
        printf '%s' "$line"
        return 0
        ;;
    esac
  done <<EOF_HBNM
$1
EOF_HBNM
}

heartbeat_nm_strip_quotes() {  # <value>
  local s=${1:-}
  s=${s#"${s%%[![:space:]]*}"}
  s=${s%"${s##*[![:space:]]}"}
  case "$s" in
    \"*\\*\") s=$(fm_nm_toon_read "$s") ;;
    \"*\") s=${s#\"}; s=${s%\"} ;;
  esac
  s=${s#"${s%%[![:space:]]*}"}
  s=${s%"${s##*[![:space:]]}"}
  printf '%s' "$s"
}

HEARTBEAT_FAILURES_FILE=
heartbeat_note_failure() {  # <reason>
  local dest=${HEARTBEAT_FAILURES_FILE:-$HEARTBEAT_WORK/failures}
  printf '%s\n' "$1" >> "$dest" 2>/dev/null || true
}

# Run one read under its own bound. Stdout and status are the read's own; a hit
# bound is also recorded as a failure.
heartbeat_read() {  # <label> <function-or-command> [args...]
  local label=$1 rc=0
  shift
  fm_run_timed_fn "$FM_HEARTBEAT_READ_TIMEOUT" "$@" 2>/dev/null </dev/null || rc=$?
  if fm_timed_out "$rc"; then
    heartbeat_note_failure "$label timed out after ${FM_HEARTBEAT_READ_TIMEOUT}s"
  fi
  return "$rc"
}

# The cheap path for a read that cannot block: a function here only reads
# local files (a transcript tail, the lock sidecar, a directory listing) and
# runs in a plain subshell with no watchdog; an external program (git
# rev-parse or symbolic-ref on the local worktree, sed on a local file) keeps
# the same bound through bin/fm-timeout-lib.sh's lean fm_run_timed_cmd.
# Anything that can block - a terminal backend, no-mistakes, the forge, a
# process walk, or a function that runs git - goes through heartbeat_read.
heartbeat_local_read() {  # <label> <function-or-command> [args...]
  local label=$1 rc=0
  shift
  if declare -F "$1" >/dev/null; then
    ( "$@" ) 2>/dev/null </dev/null || rc=$?
    return "$rc"
  fi
  fm_run_timed_cmd "$FM_HEARTBEAT_READ_TIMEOUT" "$@" 2>/dev/null </dev/null || rc=$?
  if fm_timed_out "$rc"; then
    heartbeat_note_failure "$label timed out after ${FM_HEARTBEAT_READ_TIMEOUT}s"
  fi
  return "$rc"
}

# The background job plus wait lets a TERM reach the trap at once. A stopped run
# leaves the job to end at its own bound, which removes its own temp file.
# Exit 75 means another collection still held the shared collector lock after
# the bounded wait; the caller publishes nothing (see the header).
heartbeat_read_snapshot() {  # <dest-file>
  local dest=$1 err=$HEARTBEAT_WORK/snapshot.err rc reason snapshot_sh
  snapshot_sh="${FM_HEARTBEAT_SNAPSHOT_SCRIPT:-$SCRIPT_DIR/fm-fleet-snapshot.sh}"
  fm_run_timed "$FM_HEARTBEAT_SNAPSHOT_TIMEOUT" env \
    FM_ROOT_OVERRIDE="$FM_ROOT" FM_HOME="$FM_HOME" \
    FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" \
    FM_CONFIG_OVERRIDE="$CONFIG" FM_PROJECTS_OVERRIDE="$PROJECTS" \
    FM_SNAPSHOT_NOW="$HEARTBEAT_NOW" FM_SNAPSHOT_NOW_EPOCH="$HEARTBEAT_EPOCH" \
    FM_SNAPSHOT_FLIGHT_WAIT=$(((FM_HEARTBEAT_SNAPSHOT_TIMEOUT + 1) / 2)) \
    FM_CREW_STATE_NM_DAEMON_OVERRIDE="$HEARTBEAT_NM_DAEMON" \
    FM_CREW_STATE_NM_ABSENT_OVERRIDE="$HEARTBEAT_NM_ABSENT" \
    "$snapshot_sh" --json > "$dest" 2>"$err" </dev/null &
  if wait "$!"; then
    return 0
  else
    rc=$?
  fi
  [ "$rc" -ne 75 ] || return 75
  if fm_timed_out "$rc"; then
    reason="snapshot timed out after ${FM_HEARTBEAT_SNAPSHOT_TIMEOUT}s"
  else
    reason=$(tail -n 1 "$err" 2>/dev/null | tr '\t\r\n' '   ' | cut -c1-300)
    [ -n "$reason" ] || reason="snapshot exit $rc"
  fi
  HEARTBEAT_SNAPSHOT_FAILURE=$reason
  return 1
}

# Single-pass transcript extraction for both last turn timestamp (within last
# 200 lines) and context token usage (within last 400 lines). Prints two lines:
# line 1 = last turn timestamp (or empty), line 2 = used tokens (or empty).
# shellcheck disable=SC2329 # Invoked through heartbeat_local_read.
heartbeat_transcript_facts() {  # <transcript>
  [ -r "$1" ] || return 1
  tail -n 400 "$1" 2>/dev/null | jq -R -s -r '
    split("\n")
    | (if length > 0 and last == "" then .[:-1] else . end)
    | (
        (.[-200:] | [ .[] | fromjson? | select(type == "object")
          | select(.type == "turn_ended" or .type == "assistant")
          | .timestamp // empty
          | select((type == "string") and test("[^[:space:]]"))
        ] | last) // ""
      ) as $turn
    | (
        [ .[] | fromjson? | select(type == "object")
          | if .type == "system" and .subtype == "compact_boundary" then ""
            elif .type == "assistant" and (.message.usage | type) == "object" then
              ((.message.usage.input_tokens // 0)
                + (.message.usage.cache_read_input_tokens // 0)
                + (.message.usage.cache_creation_input_tokens // 0)) | tostring
            else empty end
        ] | last // ""
      ) as $tokens
    | "\($turn)\n\($tokens)"
  ' 2>/dev/null
}

# Only the pane's last lines, where the harness draws its status, so a mate
# quoting the phrase higher up in its output is not read as its own context.
# The percent parse is fm_context_footer_percent_from_text.
# shellcheck disable=SC2329 # Invoked through heartbeat_read.
heartbeat_pane_context_percent() {  # <backend> <target> [expected-label]
  fm_backend_capture "$1" "$2" 5 ${3:+"$3"} 2>/dev/null \
    | awk 'NF { a[n++] = $0 } END { s = n > 5 ? n - 5 : 0; for (i = s; i < n; i++) print a[i] }' \
    | fm_context_footer_percent_from_text || true
}

# Combined bounded pane read for a live local task: collects both composer state
# and pane context footer percentage under one fm_run_timed_fn watchdog.
# shellcheck disable=SC2329 # Invoked through heartbeat_read.
heartbeat_task_pane_read() {  # <backend> <target> [expected-label]
  local composer percent
  composer=$(fm_backend_composer_state "$1" "$2" ${3:+"$3"}) || composer=unknown
  percent=$(heartbeat_pane_context_percent "$1" "$2" ${3:+"$3"}) || percent=
  printf '%s\n%s\n' "${composer:-unknown}" "$percent"
}

heartbeat_derived_context_from_tokens() {  # <label> <session-id> <tokens>
  local label=$1 sess_id=$2 tokens=$3 window left
  case "$tokens" in ''|*[!0-9]*) return 1 ;; esac
  [ -f "$FM_HOME/state/compact-point" ] || [ -f "$FM_HOME/config/handoff-trigger" ] || return 1
  window=$(heartbeat_local_read "$label derived context" fm_context_window_for_session "$FM_HOME" "$sess_id") || return 1
  case "$window" in ''|0*|*[!0-9]*) return 1 ;; esac
  left=$(((window - tokens) * 100 / window))
  [ "$left" -ge 0 ] || left=0
  printf '%s\n' "$left"
}

heartbeat_captain_inbox_unread_age() {
  local age
  age=$(fm_captain_inbox_unread_age_seconds "$STATE/inbox")
  [ -n "$age" ] || { printf 'null\n'; return 0; }
  printf '%s\n' "$age"
}

# Single ancestry walk for both writer anchor pid and trusted session id.
# shellcheck disable=SC2329 # Invoked through heartbeat_read.
heartbeat_primary_writer_identity() {
  local pids='' anchor='' session=''
  pids=$(fm_harness_ancestry_pids) || pids=''
  if [ -n "$pids" ]; then
    if session=$(fm_session_lock_trusted_claude_session_id "$pids" 2>/dev/null) \
      && fm_harness_pid_listed "$CLAUDE_PID" "$pids"; then
      anchor=$CLAUDE_PID
    else
      anchor=$(_fm_harness_outermost_pid "$pids")
      if [ -z "$session" ]; then
        session=$(fm_session_lock_trusted_codex_session_id 2>/dev/null) || session=''
      fi
    fi
  elif session=$(fm_session_lock_trusted_codex_session_id 2>/dev/null); then
    anchor=$$
  fi
  printf '%s\n%s\n' "$anchor" "$session"
}

heartbeat_primary_json() {
  local backend target present='{"unknown":true,"reason":"no supervisor endpoint discovered"}'
  local composer=unknown session_id='' anchor_pid='' rc=0 transcript=''
  local writer_id_out='' writer_anchor='' writer_session='' unread_inbox_age
  local turn_ts='' used_tokens='' facts='' percent='' derived='' derived_why='no readable transcript' sess_id=''
  backend=$(heartbeat_read "primary backend" discover_supervisor_backend) || backend=
  target=$(heartbeat_read "primary target" discover_supervisor_target) || target=
  if [ -n "$target" ] && [ -n "$backend" ]; then
    heartbeat_read "primary terminal" fm_backend_target_exists "$backend" "$target" >/dev/null || rc=$?
    if [ "$rc" -eq 0 ]; then
      present=true
    elif fm_timed_out "$rc"; then
      present='{"unknown":true,"reason":"terminal read timed out"}'
    else
      present=false
    fi
    composer=$(heartbeat_read "primary composer" fm_backend_composer_state "$backend" "$target") || composer=unknown
    if [ "$present" = true ]; then
      percent=$(heartbeat_read "primary pane context" heartbeat_pane_context_percent "$backend" "$target") || percent=
    fi
  fi
  if [ -f "$STATE/.lock-session" ] && [ ! -L "$STATE/.lock-session" ]; then
    { IFS= read -r session_id || [ -n "$session_id" ]; } 2>/dev/null < "$STATE/.lock-session" || session_id=''
    case "$session_id" in *$'\r'*) session_id='' ;; esac
  fi
  if [ -f "$STATE/.lock" ]; then
    { IFS= read -r anchor_pid || [ -n "$anchor_pid" ]; } 2>/dev/null < "$STATE/.lock" || anchor_pid=''
  fi
  # The terminal above is this writer's own; these name the session it runs in.
  writer_id_out=$(heartbeat_read "primary writer anchor" heartbeat_primary_writer_identity) || writer_id_out=''
  if [ -n "$writer_id_out" ]; then
    {
      IFS= read -r writer_anchor || true
      IFS= read -r writer_session || true
    } <<EOF_WIDENT
$writer_id_out
EOF_WIDENT
  fi
  [ -z "$session_id" ] || transcript=$(heartbeat_local_read "primary transcript" fm_warm_compact_engine_transcript "$session_id") || transcript=
  if [ -n "$transcript" ]; then
    facts=$(heartbeat_local_read "primary transcript facts" heartbeat_transcript_facts "$transcript") || facts=''
    if [ -n "$facts" ]; then
      {
        IFS= read -r turn_ts || true
        IFS= read -r used_tokens || true
      } <<EOF_PFACTS
$facts
EOF_PFACTS
    fi
    derived_why='transcript had no token usage'
    if [ -n "$used_tokens" ]; then
      if [ "$STATE" != "$FM_HOME/state" ] || [ "$CONFIG" != "$FM_HOME/config" ]; then
        derived_why='state or config directory override in use'
      else
        derived_why='no context window for this session'
        sess_id=${transcript##*/}
        sess_id=${sess_id%.jsonl}
        derived=$(heartbeat_derived_context_from_tokens primary "$sess_id" "$used_tokens") || derived=
      fi
    fi
  fi
  unread_inbox_age=$(heartbeat_captain_inbox_unread_age)
  jq -nc \
    --argjson epoch "$HEARTBEAT_EPOCH" \
    --arg backend "$backend" \
    --arg target "$target" \
    --argjson present "$present" \
    --arg composer "$composer" \
    --arg trusted "$session_id" \
    --arg anchor "$anchor_pid" \
    --arg writer_anchor "$writer_anchor" \
    --arg writer_session "$writer_session" \
    --arg transcript "$transcript" \
    --arg turn_ts "$turn_ts" \
    --arg used "$used_tokens" \
    --arg percent "$percent" \
    --arg derived "$derived" \
    --arg derived_why "$derived_why" \
    --argjson unread_inbox_age_seconds "$unread_inbox_age" \
    'def u(r): {unknown:true,reason:r};
    (if $turn_ts == "" then null
     else (($turn_ts | split(".")[0] | sub("Z$"; "") + "Z") | try fromdateiso8601 catch null)
     end) as $turn_epoch
    | {
      terminal:{
        backend:(if $backend == "" then u("no supervisor backend discovered") else $backend end),
        target:(if $target == "" then u("no supervisor target discovered") else $target end),
        present:$present
      },
      session:{
        trusted_id:(if $trusted == "" then u("no session recorded") else $trusted end),
        anchor_pid:(if ($anchor | test("^[0-9]+$")) then ($anchor | tonumber) else u("no lock anchor read") end),
        recorded:($trusted != "")
      },
      writer:{
        anchor_pid:(if ($writer_anchor | test("^[0-9]+$")) then ($writer_anchor | tonumber) else u("writer runs in no harness session") end),
        session_id:(if $writer_session == "" then u("writer has no trusted session id") else $writer_session end)
      },
      last_turn:(
        if $transcript == "" then u("no transcript found")
        elif $turn_epoch != null then
          {observed_at:$turn_ts,
           age_seconds:(if ($epoch - $turn_epoch) < 0 then 0 else ($epoch - $turn_epoch) end),
           source:"transcript"}
        else u("transcript had no readable turn boundary") end
      ),
      unread_inbox_age_seconds:$unread_inbox_age_seconds,
      composer_state:(if $composer == "" then "unknown" else $composer end),
      context_left:{
        used_tokens:(if ($used | test("^[0-9]+$")) then ($used | tonumber) else u("transcript had no token usage") end),
        remaining:(if $percent == "" then u("harness showed no context text in its pane")
          else {percent:($percent | tonumber),source:"terminal"} end),
        derived:(if ($derived | test("^[0-9]+$")) then {percent:($derived | tonumber),source:"transcript"} else u($derived_why) end)
      }
    }'
}

heartbeat_spawn_epoch() {  # <spawn-gen>
  local epoch
  case "$1" in s[0-9]*.*) ;; *) return 1 ;; esac
  epoch=${1#s}
  epoch=${epoch%%.*}
  case "$epoch" in *[!0-9]*) return 1 ;; esac
  printf '%s\n' "$epoch"
}

# Claude keeps a worktree's transcripts in a directory named after its path,
# with every non-alphanumeric byte replaced by a dash.
# Slots are reused and transcripts outlive them, so only one written since this
# task's spawn belongs to it. More than one qualifying file means another Claude
# session in the same directory and must not be attributed to this mate.
# shellcheck disable=SC2329 # Invoked through heartbeat_local_read.
heartbeat_worktree_transcript() {  # <worktree> <spawn-gen>
  local slug file ms m s found='' found_mtime='' found_size='' spawn_epoch count=0 LC_ALL=C
  spawn_epoch=$(heartbeat_spawn_epoch "$2") || return 1
  slug=${1//[!A-Za-z0-9]/-}
  for file in "${CLAUDE_CONFIG_DIR:-$HOME/.claude}/projects/$slug"/*.jsonl; do
    [ -f "$file" ] || continue
    ms=$(file_mtime_size "$file") || continue
    m=${ms%% *}
    s=${ms#* }
    [ "$m" -ge "$spawn_epoch" ] || continue
    count=$((count + 1))
    found=$file
    found_mtime=$m
    found_size=$s
  done
  [ "$count" -gt 1 ] && return 2
  [ -n "$found" ] || return 1
  printf '%s\t%s\t%s\n' "$found_mtime" "$found_size" "$found"
}

heartbeat_last_output_fields() {  # <target-or-empty> <qualified-transcript-or-empty> <spawn-gen> <kind> [unknown-reason] [transcript-mtime]
  local target=$1 transcript=$2 spawn_gen=$3 kind=$4 key spawn_epoch m transcript_mtime=${6:-}
  HB_OUT_NEWEST=0
  HB_OUT_SOURCE=''
  HB_OUT_REASON=${5:-no terminal or transcript activity read since this spawn}
  if [ -n "$target" ] && [ "$kind" != secondmate ] && spawn_epoch=$(heartbeat_spawn_epoch "$spawn_gen"); then
    key=$(window_key "$target")
    m=$(file_mtime "$STATE/.hash-$key") || m=0
    if [ "$m" -ge "$spawn_epoch" ] && [ "$m" -gt "$HB_OUT_NEWEST" ]; then
      HB_OUT_NEWEST=$m
      HB_OUT_SOURCE=terminal
    fi
  fi
  if [ -n "$transcript" ]; then
    case "$transcript_mtime" in
      ''|*[!0-9]*)
        m=$(file_mtime "$transcript") || m=0
        ;;
      *)
        m=$transcript_mtime
        ;;
    esac
    if [ "$m" -gt "$HB_OUT_NEWEST" ]; then
      HB_OUT_NEWEST=$m
      HB_OUT_SOURCE=transcript
    fi
  fi
}

heartbeat_last_push_fields() {  # <id> <worktree> <branch>
  local id=$1 wt=$2 branch=$3 refs_out ref_name obj_type obj_sha deref_type deref_sha r_sha
  local nm_sha='' orig_sha=''
  HB_PUSH_SHA=''
  HB_PUSH_REF=''
  HB_PUSH_REASON=''
  if [ -z "$branch" ]; then
    HB_PUSH_REASON='branch unknown'
    return 0
  fi
  refs_out=$(heartbeat_local_read "task $id push refs" git -C "$wt" for-each-ref \
    --format='%(refname) %(objecttype) %(objectname) %(*objecttype) %(*objectname)' \
    "refs/remotes/no-mistakes/$branch" "refs/remotes/origin/$branch") || refs_out=
  while IFS=' ' read -r ref_name obj_type obj_sha deref_type deref_sha; do
    [ -n "$ref_name" ] || continue
    r_sha=
    if [ "$obj_type" = commit ]; then
      r_sha=$obj_sha
    elif [ "$deref_type" = commit ]; then
      r_sha=$deref_sha
    fi
    [ -n "$r_sha" ] || continue
    if [ "$ref_name" = "refs/remotes/no-mistakes/$branch" ]; then
      nm_sha=$r_sha
    elif [ "$ref_name" = "refs/remotes/origin/$branch" ]; then
      orig_sha=$r_sha
    fi
  done <<EOF_PUSH_REFS
$refs_out
EOF_PUSH_REFS
  if [ -n "$nm_sha" ]; then
    HB_PUSH_SHA=$nm_sha
    HB_PUSH_REF="no-mistakes/$branch"
  elif [ -n "$orig_sha" ]; then
    HB_PUSH_SHA=$orig_sha
    HB_PUSH_REF="origin/$branch"
  else
    HB_PUSH_REASON='no local no-mistakes or origin ref for the branch'
  fi
}

# Serialize the one shared no-mistakes daemon probe across concurrent task
# workers so an empty shared cache triggers at most one `daemon status` call.
# Uses bash `set -C` (kernel O_CREAT|O_EXCL) rather than external `mkdir`,
# because uutils coreutils 0.10.0 `mkdir` is non-atomic under concurrent races.
heartbeat_nm_daemon_answer() (  # <worktree>
  wt=$1
  lock="$HEARTBEAT_WORK/nm-daemon.lock"
  waited=0
  max_wait=$(((FM_HEARTBEAT_NM_TIMEOUT + 3) * 50))
  acquired=0
  trap '[ "$acquired" -eq 0 ] || rm -f -- "$lock" 2>/dev/null || true' EXIT
  trap 'exit 143' TERM
  trap 'exit 130' INT
  trap 'exit 129' HUP
  while :; do
    if (set -C; : > "$lock") 2>/dev/null; then
      acquired=1
      break
    fi
    [ "$waited" -lt "$max_wait" ] || break
    sleep 0.02
    waited=$((waited + 1))
  done
  ans=$(fm_nm_daemon_answer_shared "$wt" "$FM_HEARTBEAT_NM_TIMEOUT" "$HEARTBEAT_NM_DAEMON" </dev/null)
  if [ "$acquired" -ne 0 ]; then
    rm -f -- "$lock" 2>/dev/null || true
    acquired=0
  fi
  printf '%s\n' "$ans"
)

heartbeat_nm_branch_absent_cached() {  # <worktree> <branch>
  local target="$1"$'\t'"$2" line
  [ -n "${HEARTBEAT_NM_ABSENT:-}" ] && [ -s "$HEARTBEAT_NM_ABSENT" ] || return 1
  while IFS= read -r line; do
    [ "$line" != "$target" ] || return 0
  done < "$HEARTBEAT_NM_ABSENT"
  return 1
}

heartbeat_no_mistakes_fields() {  # <id> <worktree> <branch> <branch-problem> [<snapshot-run>]
  local id=$1 wt=$2 branch=$3 branch_problem=$4 snapshot_run=${5:-} out run_id rc=0 step active=false daemon=''
  HB_NM_KIND='unknown'
  HB_NM_RUN_ID=''
  HB_NM_STEP=''
  HB_NM_ACTIVE='false'
  HB_NM_ACTIVE_REASON=''
  HB_NM_REASON=''
  if [ -n "$snapshot_run" ] && [ -n "$branch" ] && [ -z "$branch_problem" ]; then
    run_id=$snapshot_run
  elif [ -n "$branch" ] && [ -z "$branch_problem" ] && heartbeat_nm_branch_absent_cached "$wt" "$branch"; then
    HB_NM_KIND='null'
    return 0
  else
    if ! heartbeat_select_run_fields "$id" "$wt" "$branch" "$branch_problem"; then
      return 0
    fi
    run_id=$HB_NM_RUN_ID
  fi
  out=$(fm_nm_run_checked "$wt" "$FM_HEARTBEAT_NM_TIMEOUT" axi status --run "$run_id" </dev/null) || rc=$?
  if [ "$rc" -ne 0 ] || [ "$(heartbeat_nm_strip_quotes "$(heartbeat_nm_field "$out" id)")" != "$run_id" ] \
    || [ "$(heartbeat_nm_strip_quotes "$(heartbeat_nm_field "$out" branch)")" != "$branch" ]; then
    heartbeat_note_failure "task $id no-mistakes selected run $run_id unreadable"
    HB_NM_KIND='unknown'
    HB_NM_REASON='no-mistakes selected run unreadable'
    return 0
  fi
  if fm_nm_run_is_active "$out"; then
    daemon=$(heartbeat_nm_daemon_answer "$wt")
    if [ "$daemon" = unanswered ]; then
      heartbeat_note_failure "task $id no-mistakes daemon status timed out"
    fi
  fi
  if ! fm_nm_run_is_pipeline_owned_active "$out" \
    && ! { fm_nm_run_is_executing "$out" && [ "$daemon" != down ]; } \
    && ! heartbeat_read "task $id run head" fm_nm_head_matches_worktree "$wt" \
      "$(heartbeat_nm_strip_quotes "$(heartbeat_nm_field "$out" head)")"; then
    HB_NM_KIND='unknown'
    HB_NM_REASON='no-mistakes run code identity unverified'
    return 0
  fi
  step=''
  case "$out" in *active_steps*) step=$(fm_nm_table_column "$out" active_steps step | head -1) ;; esac
  if [ "$daemon" = down ]; then
    active='unknown'
    HB_NM_ACTIVE_REASON='no-mistakes daemon down; run record unverified'
  elif [ -n "$daemon" ]; then
    active='true'
  fi
  HB_NM_KIND='ok'
  HB_NM_RUN_ID=$run_id
  HB_NM_STEP=$step
  HB_NM_ACTIVE=$active
}

heartbeat_select_run_fields() {  # <id> <worktree> <branch> <branch-problem>
  local id=$1 wt=$2 branch=$3 branch_problem=$4 out overview choice run_id rc=0
  out=$(fm_nm_run_checked "$wt" "$FM_HEARTBEAT_NM_TIMEOUT" axi status </dev/null) || rc=$?
  if [ "$(heartbeat_nm_strip_quotes "$(heartbeat_nm_field "$out" error)")" = "repo not initialized (run 'no-mistakes init' first)" ]; then
    HB_NM_KIND='unknown'
    HB_NM_REASON='repo has no gate'
    return 1
  fi
  if [ "$rc" -ne 0 ]; then
    heartbeat_note_failure "task $id no-mistakes status exit $rc"
    HB_NM_KIND='unknown'
    HB_NM_REASON='no-mistakes status read failed'
    return 1
  fi
  if [ -z "$branch" ]; then
    HB_NM_KIND='unknown'
    HB_NM_REASON='task records no branch'
    return 1
  fi
  if [ -n "$branch_problem" ]; then
    HB_NM_KIND='unknown'
    HB_NM_REASON=$branch_problem
    return 1
  fi
  if [ "$(heartbeat_nm_strip_quotes "$(heartbeat_nm_field "$out" current_branch)")" = "$branch" ] \
    && [ "$(heartbeat_nm_strip_quotes "$(heartbeat_nm_field "$out" runs_on_current_branch)")" = 0 ]; then
    HB_NM_KIND='null'
    return 1
  fi
  overview=$(fm_nm_run_checked "$wt" "$FM_HEARTBEAT_NM_TIMEOUT" axi </dev/null) || rc=$?
  if [ "$rc" -ne 0 ]; then
    heartbeat_note_failure "task $id no-mistakes overview exit $rc"
    HB_NM_KIND='unknown'
    HB_NM_REASON='no-mistakes overview read failed'
    return 1
  fi
  choice=$(fm_nm_select_run "$branch" "$overview" "$wt" "$FM_HEARTBEAT_NM_TIMEOUT")
  case "$choice" in
    absent)
      HB_NM_KIND='null'
      return 1
      ;;
    selected\|*)
      run_id=${choice#selected|}
      run_id=${run_id%%|*}
      ;;
    *)
      heartbeat_note_failure "task $id no-mistakes run selection: ${choice#*|}"
      HB_NM_KIND='unknown'
      HB_NM_REASON="no-mistakes run selection: ${choice#*|}"
      return 1
      ;;
  esac
  HB_NM_RUN_ID=$run_id
  return 0
}

# Collect one task's enriched facts into 28 NUL-delimited fields (zero per-task
# jq assembly forks; heartbeat_merge_task_outputs builds all rows in one jq call).
heartbeat_task_row_nul() {  # <id> <wt> <branch> <backend> <target> <exists> <remote> <harness> <spawn-gen> <kind> <snapshot-run> <task-json>
  local id=$1 wt=$2 branch=$3 backend=$4 target=$5 exists=$6 remote=$7 harness=$8 spawn_gen=$9 kind=${10} snapshot_run=${11} task_json=${12}
  local wt_branch wt_branch_rc branch_problem=''
  local transcript='' transcript_entry='' transcript_mtime='' transcript_size='' transcript_rc=0 ambiguous_transcript='' no_worktree='no worktree'
  local sess_id='' turn_ts='' used_tokens='' facts='' transcript_tail=''
  local composer=unknown percent='' pane_out=''
  local derived='' derived_why='no readable transcript'
  local commit_sha='' commit_reason=$no_worktree
  local refs_out='' ref_name obj_type obj_sha deref_type deref_sha r_sha nm_sha='' orig_sha=''
  local -a ref_args=()
  local inbox_dir=$STATE/$id.inbox inbox_count=0 f
  local HB_OUT_NEWEST=0 HB_OUT_SOURCE='' HB_OUT_REASON=''
  local HB_PUSH_SHA='' HB_PUSH_REF='' HB_PUSH_REASON=$no_worktree
  local HB_NM_KIND='unknown' HB_NM_RUN_ID='' HB_NM_STEP='' HB_NM_ACTIVE='false' HB_NM_ACTIVE_REASON='' HB_NM_REASON=$no_worktree

  if [ -n "$remote" ]; then
    wt=
    no_worktree='worktree is on remote host'
    commit_reason=$no_worktree
    HB_PUSH_REASON=$no_worktree
    HB_NM_REASON=$no_worktree
  fi
  if [ "$harness" = claude ] && [ -n "$wt" ]; then
    transcript_entry=$(heartbeat_local_read "task $id transcript" heartbeat_worktree_transcript "$wt" "$spawn_gen") || transcript_rc=$?
    if [ "$transcript_rc" -eq 2 ]; then
      ambiguous_transcript='ambiguous transcript'
      transcript=
    elif [ -n "$transcript_entry" ]; then
      IFS=$'\t' read -r transcript_mtime transcript_size transcript <<< "$transcript_entry"
    fi
  fi
  if [ -n "$ambiguous_transcript" ]; then
    heartbeat_last_output_fields "$target" "" "$spawn_gen" "$kind" "$ambiguous_transcript"
  elif [ -n "$transcript" ]; then
    sess_id=${transcript##*/}
    sess_id=${sess_id%.jsonl}
    if [ "$HEARTBEAT_NEED_TASK_DERIVED" -eq 1 ]; then
      facts=$(heartbeat_local_read "task $id transcript facts" heartbeat_transcript_facts "$transcript") || facts=''
      if [ -n "$facts" ]; then
        {
          IFS= read -r turn_ts || true
          IFS= read -r used_tokens || true
        } <<EOF_FACTS
$facts
EOF_FACTS
      fi
    elif [ -r "$transcript" ]; then
      if [ -n "$transcript_size" ] && [ "$transcript_size" -le 262144 ]; then
        { IFS= read -r -d '' transcript_tail || true; } 2>/dev/null < "$transcript" || transcript_tail=''
      else
        transcript_tail=$(tail -n 400 "$transcript" 2>/dev/null || true)
      fi
    fi
    heartbeat_last_output_fields "$target" "$transcript" "$spawn_gen" "$kind" "" "$transcript_mtime"
  else
    heartbeat_last_output_fields "$target" "" "$spawn_gen" "$kind"
  fi
  if [ "$exists" = true ] && [ -z "$remote" ] && [ -n "$backend" ] && [ -n "$target" ]; then
    pane_out=$(heartbeat_read "task $id pane" heartbeat_task_pane_read "$backend" "$target" "fm-$id") || pane_out=''
    if [ -n "$pane_out" ]; then
      {
        IFS= read -r composer || true
        IFS= read -r percent || true
      } <<EOF_PANE
$pane_out
EOF_PANE
    fi
    [ -n "$composer" ] || composer=unknown
  fi
  if [ -n "$transcript" ]; then
    if [ "$HEARTBEAT_NEED_TASK_DERIVED" -eq 1 ]; then
      derived_why='transcript had no token usage'
      if [ -n "$used_tokens" ]; then
        derived_why='no context window for this session'
        derived=$(heartbeat_derived_context_from_tokens "task $id" "$sess_id" "$used_tokens") || derived=
      fi
    elif [ "$STATE" != "$FM_HOME/state" ] || [ "$CONFIG" != "$FM_HOME/config" ]; then
      derived_why='state or config directory override in use'
    else
      derived_why='no context window for this session'
    fi
  fi
  if [ -n "$wt" ] && [ -d "$wt" ]; then
    wt_branch_rc=0
    branch_problem=''
    wt_branch=$(heartbeat_local_read "task $id worktree branch" git -C "$wt" symbolic-ref --quiet --short HEAD) || wt_branch_rc=$?
    case "$wt_branch_rc" in
      0)
        if [ -n "$branch" ] && [ "$wt_branch" != "$branch" ]; then
          branch_problem="worktree is on branch $wt_branch; task records $branch"
        fi
        ;;
      1) ;;
      *)
        fm_timed_out "$wt_branch_rc" || heartbeat_note_failure "task $id worktree branch unreadable"
        branch_problem='worktree branch unread'
        ;;
    esac
    if [ "$wt_branch_rc" -eq 0 ] && [ -n "$wt_branch" ]; then
      ref_args=("refs/heads/$wt_branch")
      if [ -z "$branch_problem" ] && [ -n "$branch" ]; then
        ref_args[${#ref_args[@]}]="refs/remotes/no-mistakes/$branch"
        ref_args[${#ref_args[@]}]="refs/remotes/origin/$branch"
      fi
      refs_out=$(heartbeat_local_read "task $id git refs" git -C "$wt" for-each-ref \
        --format='%(refname) %(objecttype) %(objectname) %(*objecttype) %(*objectname)' \
        "${ref_args[@]}") || refs_out=
      while IFS=' ' read -r ref_name obj_type obj_sha deref_type deref_sha; do
        [ -n "$ref_name" ] || continue
        r_sha=
        if [ "$obj_type" = commit ]; then
          r_sha=$obj_sha
        elif [ "$deref_type" = commit ]; then
          r_sha=$deref_sha
        fi
        [ -n "$r_sha" ] || continue
        if [ "$ref_name" = "refs/heads/$wt_branch" ]; then
          commit_sha=$r_sha
        elif [ -n "$branch" ] && [ "$ref_name" = "refs/remotes/no-mistakes/$branch" ]; then
          nm_sha=$r_sha
        elif [ -n "$branch" ] && [ "$ref_name" = "refs/remotes/origin/$branch" ]; then
          orig_sha=$r_sha
        fi
      done <<EOF_TASK_REFS
$refs_out
EOF_TASK_REFS
      if [ -z "$commit_sha" ]; then
        heartbeat_note_failure "task $id git HEAD unreadable"
        commit_reason='git HEAD unreadable'
      fi
      if [ -n "$branch_problem" ]; then
        HB_PUSH_SHA=''
        HB_PUSH_REF=''
        HB_PUSH_REASON=$branch_problem
      elif [ -z "$branch" ]; then
        HB_PUSH_SHA=''
        HB_PUSH_REF=''
        HB_PUSH_REASON='branch unknown'
      elif [ -n "$nm_sha" ]; then
        HB_PUSH_SHA=$nm_sha
        HB_PUSH_REF="no-mistakes/$branch"
        HB_PUSH_REASON=''
      elif [ -n "$orig_sha" ]; then
        HB_PUSH_SHA=$orig_sha
        HB_PUSH_REF="origin/$branch"
        HB_PUSH_REASON=''
      else
        HB_PUSH_SHA=''
        HB_PUSH_REF=''
        HB_PUSH_REASON='no local no-mistakes or origin ref for the branch'
      fi
    else
      commit_sha=$(heartbeat_local_read "task $id HEAD" git -C "$wt" rev-parse --verify HEAD) || commit_sha=
      if [ -z "$commit_sha" ]; then
        heartbeat_note_failure "task $id git HEAD unreadable"
        commit_reason='git HEAD unreadable'
      fi
      if [ -n "$branch_problem" ]; then
        HB_PUSH_SHA=''
        HB_PUSH_REF=''
        HB_PUSH_REASON=$branch_problem
      else
        heartbeat_last_push_fields "$id" "$wt" "$branch"
      fi
    fi
    heartbeat_no_mistakes_fields "$id" "$wt" "$branch" "$branch_problem" "$snapshot_run"
  fi
  if [ ! -d "$inbox_dir" ] || [ -L "$inbox_dir" ]; then
    inbox_count='unknown'
  else
    for f in "$inbox_dir"/*.msg; do
      [ -f "$f" ] || continue
      inbox_count=$((inbox_count + 1))
    done
  fi
  printf '%s\0' \
    "$task_json" "$ambiguous_transcript" "$transcript" "$sess_id" "$turn_ts" "$used_tokens" "$percent" \
    "$derived" "$derived_why" "${composer:-unknown}" "$branch" "$branch_problem" "$commit_sha" "$commit_reason" \
    "$HB_PUSH_SHA" "$HB_PUSH_REF" "$HB_PUSH_REASON" "$HB_NM_KIND" "$HB_NM_RUN_ID" "$HB_NM_STEP" \
    "$HB_NM_ACTIVE" "$HB_NM_ACTIVE_REASON" "$HB_NM_REASON" "$HB_OUT_NEWEST" "$HB_OUT_SOURCE" "$HB_OUT_REASON" \
    "$inbox_count" "$transcript_tail"
}

HEARTBEAT_TASK_PIDS=()
HEARTBEAT_AUX_PIDS=()
HEARTBEAT_TASK_STOPPED=0

heartbeat_stop_workers() {
  local pid any_alive=0
  for pid in ${HEARTBEAT_TASK_PIDS[@]+"${HEARTBEAT_TASK_PIDS[@]}"} ${HEARTBEAT_AUX_PIDS[@]+"${HEARTBEAT_AUX_PIDS[@]}"}; do
    if kill -TERM "$pid" 2>/dev/null; then
      any_alive=1
    fi
  done
  if [ "$any_alive" -eq 1 ]; then
    sleep 0.05
  fi
  for pid in ${HEARTBEAT_TASK_PIDS[@]+"${HEARTBEAT_TASK_PIDS[@]}"} ${HEARTBEAT_AUX_PIDS[@]+"${HEARTBEAT_AUX_PIDS[@]}"}; do
    if kill -0 "$pid" 2>/dev/null; then
      kill -KILL "$pid" 2>/dev/null || true
    fi
    wait "$pid" 2>/dev/null || true
  done
  HEARTBEAT_TASK_PIDS=()
  HEARTBEAT_AUX_PIDS=()
}

heartbeat_merge_task_outputs() {
  local f nul_all="$HEARTBEAT_WORK/rows.nul"
  : > "$nul_all"
  for f in "$HEARTBEAT_WORK"/row.*.nul; do
    [ -f "$f" ] || continue
    cat "$f" >> "$nul_all" 2>/dev/null || true
    rm -f -- "$f" 2>/dev/null || true
  done
  if [ -s "$nul_all" ]; then
    jq -R -s -c --argjson epoch "$HEARTBEAT_EPOCH" '
      def u(r): {unknown:true,reason:r};
      def parse_tail($raw):
        ($raw | split("\n") | (if length > 0 and last == "" then .[:-1] else . end)) as $lines
        | {
            turn:(($lines[-200:] | [ .[] | fromjson? | select(type == "object")
              | select(.type == "turn_ended" or .type == "assistant")
              | .timestamp // empty
              | select((type == "string") and test("[^[:space:]]"))
            ] | last) // ""),
            used:([ $lines[-400:][] | fromjson? | select(type == "object")
              | if .type == "system" and .subtype == "compact_boundary" then ""
                elif .type == "assistant" and (.message.usage | type) == "object" then
                  ((.message.usage.input_tokens // 0)
                    + (.message.usage.cache_read_input_tokens // 0)
                    + (.message.usage.cache_creation_input_tokens // 0)) | tostring
                else empty end
            ] | last // "")
          };
      split("\u0000")[:-1] as $f
      | range(0; ($f | length); 28) as $i
      | ($f[$i:$i+28]) as $r
      | ($r[0] | fromjson) as $t
      | (if $r[27] != "" then parse_tail($r[27]) else {turn:$r[4], used:$r[5]} end) as $tf
      | ($tf.turn) as $turn_ts
      | ($tf.used) as $used_tokens
      | (if $turn_ts == "" then null
         else (($turn_ts | split(".")[0] | sub("Z$"; "") + "Z") | try fromdateiso8601 catch null)
         end) as $turn_epoch
      | ($r[23] | tonumber) as $newest
      | {
        id:$t.id,
        terminal:{
          backend:($t.backend // u("no backend recorded")),
          target:($t.endpoint.target // u("no endpoint recorded")),
          exists:(if ($t.endpoint.exists | type) == "boolean" then $t.endpoint.exists else u("endpoint not read") end)
        },
        session:(
          if $r[1] != "" then u($r[1])
          elif $r[3] != "" then {id:$r[3]}
          else u("no readable session for this harness and worktree") end
        ),
        last_turn:(
          if $r[1] != "" then u($r[1])
          elif $r[2] == "" then u("no transcript found")
          elif $turn_epoch != null then
            {observed_at:$turn_ts,
             age_seconds:(if ($epoch - $turn_epoch) < 0 then 0 else ($epoch - $turn_epoch) end),
             source:"transcript"}
          else u("transcript had no readable turn boundary") end
        ),
        composer_state:(if $r[9] == "" then "unknown" else $r[9] end),
        context_left:{
          used_tokens:(
            if $r[1] != "" then u($r[1])
            elif ($used_tokens | test("^[0-9]+$")) then ($used_tokens | tonumber)
            else u("transcript had no token usage") end
          ),
          remaining:(
            if $r[6] == "" then u("harness showed no context text in its pane")
            else {percent:($r[6] | tonumber),source:"terminal"} end
          ),
          derived:(
            if ($r[7] | test("^[0-9]+$")) then {percent:($r[7] | tonumber),source:"transcript"}
            elif $r[2] != "" and (($used_tokens | test("^[0-9]+$")) | not) then u("transcript had no token usage")
            else u($r[8]) end
          )
        },
        stage:{state:($t.current_state.state // "unknown"),source:($t.current_state.source // "unknown"),detail:($t.current_state.detail // null)},
        last_commit:(
          if $r[12] != "" then
            {sha:$r[12],
             branch:(if $r[11] != "" then u($r[11])
                     elif $r[10] == "" then null
                     else $r[10] end)}
          else u($r[13]) end
        ),
        last_push:(
          if $r[14] != "" then {sha:$r[14],ref:$r[15]}
          else u($r[16]) end
        ),
        pr_head:($t.pr.head // (if $t.pr.url then u("PR head not recorded") else null end)),
        no_mistakes_run:(
          if $r[17] == "null" then null
          elif $r[17] == "ok" then
            {run_id:$r[18],
             step:(if $r[19] == "" then null else $r[19] end),
             active:(if $r[20] == "true" then true
                     elif $r[20] == "false" then false
                     else u($r[21]) end)}
          else u($r[22]) end
        ),
        last_output_time:(
          if $newest > 0 then
            {observed_at:($newest | todateiso8601),
             age_seconds:(if ($epoch - $newest) < 0 then 0 else ($epoch - $newest) end),
             source:$r[24]}
          else u($r[25]) end
        ),
        open_asks:{
          decisions:($t.hints.open_decisions // u("open decisions not read")),
          inbox_unhandled:(if ($r[26] | test("^[0-9]+$")) then ($r[26] | tonumber) else u("no readable inbox directory") end)
        }
      }
    ' "$nul_all" >> "$HEARTBEAT_WORK/rows" 2>/dev/null || heartbeat_note_failure "task rows could not be assembled"
    rm -f -- "$nul_all" 2>/dev/null || true
  fi
  for f in "$HEARTBEAT_WORK"/failures.*; do
    [ -f "$f" ] || continue
    cat "$f" >> "$HEARTBEAT_WORK/failures" 2>/dev/null || true
    rm -f -- "$f" 2>/dev/null || true
  done
}

heartbeat_task_window_reap() {  # <max-running>
  local limit=$1 pid kept running
  while :; do
    if [ "$SECONDS" -ge "$FM_HEARTBEAT_DEADLINE" ]; then
      HEARTBEAT_TASK_STOPPED=1
      return 1
    fi
    kept=()
    running=0
    for pid in ${HEARTBEAT_TASK_PIDS[@]+"${HEARTBEAT_TASK_PIDS[@]}"}; do
      if kill -0 "$pid" 2>/dev/null; then
        kept[${#kept[@]}]=$pid
        running=$((running + 1))
      else
        wait "$pid" 2>/dev/null || true
      fi
    done
    HEARTBEAT_TASK_PIDS=(${kept[@]+"${kept[@]}"})
    [ "$running" -ge "$limit" ] || return 0
    sleep 0.05
  done
}

heartbeat_collect_tasks() {
  local line idx=0 id wt branch backend target exists remote harness spawn_gen kind snapshot_run task_json
  HEARTBEAT_TASK_PIDS=()
  HEARTBEAT_TASK_STOPPED=0
  [ -f "$HEARTBEAT_WORK/task-lines" ] || return 0
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    if ! heartbeat_task_window_reap "$FM_HEARTBEAT_CONCURRENCY"; then
      break
    fi
    IFS=$'\x1f' read -r id wt branch backend target exists remote harness spawn_gen kind snapshot_run task_json <<< "$line"
    idx=$((idx + 1))
    (
      HEARTBEAT_FAILURES_FILE="$HEARTBEAT_WORK/failures.task-$idx"
      if heartbeat_task_row_nul "$id" "$wt" "$branch" "$backend" "$target" "$exists" "$remote" "$harness" "$spawn_gen" "$kind" "$snapshot_run" "$task_json" \
          > "$HEARTBEAT_WORK/row.$idx.nul.tmp" </dev/null; then
        mv -f "$HEARTBEAT_WORK/row.$idx.nul.tmp" "$HEARTBEAT_WORK/row.$idx.nul"
      else
        rm -f -- "$HEARTBEAT_WORK/row.$idx.nul.tmp" 2>/dev/null || true
        heartbeat_note_failure "a task row could not be assembled"
      fi
    ) </dev/null &
    HEARTBEAT_TASK_PIDS[${#HEARTBEAT_TASK_PIDS[@]}]=$!
  done < "$HEARTBEAT_WORK/task-lines"
  if [ "$HEARTBEAT_TASK_STOPPED" -eq 0 ]; then
    heartbeat_task_window_reap 1 || true
  fi
  if [ "$HEARTBEAT_TASK_STOPPED" -ne 0 ]; then
    heartbeat_stop_workers
    heartbeat_note_failure "deadline of ${FM_HEARTBEAT_DEADLINE}s hit before every task was read"
  fi
  heartbeat_merge_task_outputs
}

# Rows the run did not finish come from the snapshot with every read unknown, so
# a stopped run still lists each task it was told about.
# One quota-axi read. A miss stays unknown and is not a heartbeat failure.
# The figure is weekly model allowance left. No trust-score owner exists.
heartbeat_weekly_allowance() {
  local raw status=0 parsed
  raw=$(fm_run_timed "$FM_HEARTBEAT_QUOTA_TIMEOUT" quota-axi --json </dev/null 2>/dev/null) || status=$?
  if [ "$status" -ne 0 ] || [ -z "$raw" ]; then
    printf '{"unknown":true,"reason":"quota-axi could not be read"}\n'
    return 0
  fi
  parsed=$(printf '%s\n' "$raw" | jq -c '
    if type != "object" then
      {unknown:true, reason:"quota-axi output was not readable"}
    else
      ([.providers[]? as $p
        | ($p.windows // [])[]?
        | select((((.id // "") | ascii_downcase | test("week|seven_day"))
            or ((.kind // "") == "weekly")))
        | . as $w
        | (if ($w.percentRemaining | type) == "number" then $w.percentRemaining
           elif ($w.percent_remaining | type) == "number" then $w.percent_remaining
           elif ($w.percentUsed | type) == "number" then (100 - $w.percentUsed)
           else null end) as $left
        | select($left != null)
        | {provider: ($p.id // $p.name // $p.provider // "unknown"),
           id: ($w.id // "unknown"),
           percent_remaining: $left}
      ]) as $windows
      | if ($windows | length) == 0 then
          {unknown:true, reason:"no weekly model allowance window"}
        else
          {status:"ok", windows:$windows}
        end
    end
  ' 2>/dev/null) || parsed=
  if [ -z "$parsed" ]; then
    printf '{"unknown":true,"reason":"quota-axi output was not readable"}\n'
    return 0
  fi
  printf '%s\n' "$parsed"
}

heartbeat_rpd_is_builtin() {
  local _l2=''
  [ -x "$SCRIPT_DIR/fm-ready-pr-discovery.sh" ] || return 1
  { IFS= read -r _ && IFS= read -r _l2; } 2>/dev/null < "$SCRIPT_DIR/fm-ready-pr-discovery.sh" || return 1
  case "$_l2" in '# fm-ready-pr-discovery.sh - '*) return 0 ;; esac
  return 1
}

# Read-only ready-PR discovery across every registered repo (bin/fm-ready-pr-discovery.sh).
# A failure or timeout stays an explicit unknown, never a silent empty list.
heartbeat_ready_pr_discovery() {
  local out rc=0 bound parsed
  if [ ! -f "$DATA/projects.md" ] && heartbeat_rpd_is_builtin; then
    printf '{"schema":"fm-ready-pr-discovery.v1","generated_epoch":%s,"runs":[],"unreadable":[],"warnings":[]}\n' "$HEARTBEAT_EPOCH"
    return 0
  fi
  bound=$(heartbeat_seconds "${FM_HEARTBEAT_DISCOVERY_TIMEOUT:-}" 60)
  # The inner budget stops discovery starting new repos or runs before the outer bound
  # fires, so a slow fleet yields partial results instead of no field at all.
  out=$(fm_run_timed "$bound" \
    env FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" \
    FM_PROJECTS_OVERRIDE="$PROJECTS" FM_READY_PR_NOW="$HEARTBEAT_EPOCH" \
    FM_READY_PR_TIMEOUT=$((bound - 5)) \
    "$SCRIPT_DIR/fm-ready-pr-discovery.sh" --json </dev/null 2>/dev/null) || rc=$?
  parsed=
  if [ "$rc" -eq 0 ] && [ -n "$out" ]; then
    parsed=$(printf '%s' "$out" | jq -c 'if .schema == "fm-ready-pr-discovery.v1" then . else error("bad") end' 2>/dev/null) || parsed=
  fi
  if [ -z "$parsed" ]; then
    heartbeat_note_failure "ready-pr discovery unreadable"
    printf '{"unknown":true,"reason":"ready-pr discovery unreadable"}\n'
    return 0
  fi
  printf '%s\n' "$parsed"
}

heartbeat_publish() {
  local tmp=$HEARTBEAT_WORK/heartbeat.json weekly ready_pr
  local cycle=${FM_HEARTBEAT_CYCLE_SECS:-} grace stale_after=null run_cap lead read discovery published
  local stretched throttled=false
  # HB-3 stale bound: the cycle period the watcher passed plus the FQ-5 grace
  # plus one whole-run cap (see the header). With no usable cycle period
  # the bound is null. Under host-load throttling the true launch
  # interval is the throttled one, so the cycle enters the bound throttled
  # too.
  grace=$(_fm_context_config_value "$CONFIG/heartbeat" stale-grace-secs zero-ok) || grace=60
  case "$cycle" in '' | 0* | *[!0-9]*) cycle= ;; esac
  if [ -n "$cycle" ]; then
    stretched=$((cycle * HEARTBEAT_LOAD_FACTOR))
    [ "$stretched" = "$cycle" ] || throttled=true
    cycle=$stretched
  fi
  lead=$FM_HEARTBEAT_DEADLINE
  [ "$FM_HEARTBEAT_SNAPSHOT_TIMEOUT" -le "$lead" ] || lead=$FM_HEARTBEAT_SNAPSHOT_TIMEOUT
  read=$FM_HEARTBEAT_READ_TIMEOUT
  [ "$FM_HEARTBEAT_NM_TIMEOUT" -le "$read" ] || read=$FM_HEARTBEAT_NM_TIMEOUT
  discovery=$(heartbeat_seconds "${FM_HEARTBEAT_DISCOVERY_TIMEOUT:-}" 60)
  run_cap=$((lead + discovery + FM_HEARTBEAT_QUOTA_TIMEOUT + 17 * (read + 1) + 5 * (5 + 1) + 3))
  [ -z "$cycle" ] || stale_after=$((cycle + grace + run_cap))
  if [ -s "$HEARTBEAT_WORK/ready_pr.json" ]; then
    ready_pr=$(<"$HEARTBEAT_WORK/ready_pr.json")
  else
    ready_pr=$(heartbeat_ready_pr_discovery) || ready_pr='{"unknown":true,"reason":"ready-pr discovery unreadable"}'
  fi
  case "$ready_pr" in
    '{'*'}') ;;
    *) ready_pr='{"unknown":true,"reason":"ready-pr discovery unreadable"}' ;;
  esac
  if [ -s "$HEARTBEAT_WORK/weekly.json" ]; then
    weekly=$(<"$HEARTBEAT_WORK/weekly.json")
  else
    weekly=$(heartbeat_weekly_allowance) || weekly='{"unknown":true,"reason":"quota-axi could not be read"}'
  fi
  case "$weekly" in
    '{'*'}') ;;
    *) weekly='{"unknown":true,"reason":"quota-axi could not be read"}' ;;
  esac
  # The publication stamp: the health verdict measures age from here, while
  # generated stays the observation time.
  published=$(date +%s)
  if [ "$SNAPSHOT_OK" = true ]; then
    if jq -n \
      --arg generated "$HEARTBEAT_NOW" \
      --argjson generated_epoch "$HEARTBEAT_EPOCH" \
      --arg fm_home "$FM_HOME" \
      --argjson stale_after "$stale_after" \
      --argjson published_epoch "$published" \
      --argjson throttled "$throttled" \
      --argjson primary "$PRIMARY_JSON" \
      --argjson weekly "$weekly" \
      --argjson ready_pr "$ready_pr" \
      --slurpfile snapshot "$SNAPSHOT_FILE" \
      --slurpfile rows "$HEARTBEAT_WORK/rows" \
      --rawfile failures "$HEARTBEAT_WORK/failures" \
      'def u: {unknown:true,reason:"heartbeat stopped before this task was read"};
      ($snapshot[0]) as $snap
      | ($rows | map(.id)) as $seen
      | (($snap.tasks // [])
         | map(select(.id as $id | $seen | index($id) | not)
           | {id:.id,terminal:u,session:u,last_turn:u,composer_state:"unknown",context_left:u,
              stage:{state:(.current_state.state // "unknown"),source:(.current_state.source // "unknown"),detail:(.current_state.detail // null)},
              last_commit:u,last_push:u,pr_head:u,no_mistakes_run:u,last_output_time:u,
              open_asks:{decisions:u,inbox_unhandled:u}})
         | ($rows + .) | sort_by(.id)) as $tasks
      | ($failures | split("\n") | map(select(. != ""))) as $f
      | {schema:"fm-heartbeat.v1",generated:$generated,generated_epoch:$generated_epoch,
         published_epoch:$published_epoch,fm_home:$fm_home,stale_after_secs:$stale_after,throttled:$throttled,
         snapshot:{ok:true,schema:$snap.schema,generated:($snap.generated // null),failure:null},
         primary:$primary,tasks:$tasks,weekly_allowance:$weekly,ready_pr_discovery:$ready_pr,
         failure:(if ($f | length) == 0 then null else {reason:($f[:10] | join("; ")),count:($f | length)} end)}' > "$tmp" \
      && chmod 600 "$tmp" \
      && mv -f "$tmp" "$LEDGER"; then
      return 0
    fi
  else
    if jq -n \
      --arg generated "$HEARTBEAT_NOW" \
      --argjson generated_epoch "$HEARTBEAT_EPOCH" \
      --arg fm_home "$FM_HOME" \
      --argjson stale_after "$stale_after" \
      --argjson published_epoch "$published" \
      --argjson throttled "$throttled" \
      --arg snapshot_failure "${HEARTBEAT_SNAPSHOT_FAILURE:-snapshot not read}" \
      --argjson primary "$PRIMARY_JSON" \
      --argjson weekly "$weekly" \
      --argjson ready_pr "$ready_pr" \
      --rawfile failures "$HEARTBEAT_WORK/failures" \
      '($failures | split("\n") | map(select(. != ""))) as $f
      | {schema:"fm-heartbeat.v1",generated:$generated,generated_epoch:$generated_epoch,
         published_epoch:$published_epoch,fm_home:$fm_home,stale_after_secs:$stale_after,throttled:$throttled,
         snapshot:{ok:false,schema:null,generated:null,failure:{reason:$snapshot_failure}},
         primary:$primary,tasks:[],weekly_allowance:$weekly,ready_pr_discovery:$ready_pr,
         failure:(if ($f | length) == 0 then null else {reason:($f[:10] | join("; ")),count:($f | length)} end)}' > "$tmp" \
      && chmod 600 "$tmp" \
      && mv -f "$tmp" "$LEDGER"; then
      return 0
    fi
  fi
  echo "fm-heartbeat: could not write $LEDGER" >&2
}

# shellcheck disable=SC2329 # Registered by the signal trap below.
heartbeat_on_signal() {
  trap '' TERM INT HUP
  heartbeat_stop_workers
  if [ -s "$HEARTBEAT_WORK/primary.json" ]; then
    PRIMARY_JSON=$(<"$HEARTBEAT_WORK/primary.json")
  fi
  heartbeat_merge_task_outputs
  heartbeat_note_failure "heartbeat stopped by a signal before every read finished"
  heartbeat_publish
  exit 0
}

# Load throttle: while the host load is above the bin/fm-load-lib.sh
# threshold, a publication launched less than the throttled cycle interval
# ago is still fresh enough, so this launch publishes nothing and exits 0 -
# the snapshot fan-out it would have started is exactly the churn being
# relieved. The guard skips only after a publication whose stale bound
# already counted the throttled cycle (throttled:true), so the first launch
# under load publishes that extended bound. Age is measured between
# launches, from the prior ledger's
# generated_epoch, and the guard skips only while that age is more than one
# base cycle short of the throttled interval, so a launch paced about one
# throttled interval after the prior one publishes even when startup
# latency shifts either stamp by a few seconds. The guard needs the
# watcher-passed cycle and a readable prior generated_epoch; without either
# it never skips, and a calm load never skips, so the ordinary cadence returns as soon as the load falls back.
heartbeat_throttle_skip() {
  local cycle=${FM_HEARTBEAT_CYCLE_SECS:-} launched effective
  case "$cycle" in '' | 0* | *[!0-9]*) return 1 ;; esac
  [ "$HEARTBEAT_LOAD_FACTOR" -gt 1 ] || return 1
  [ -f "$LEDGER" ] || return 1
  launched=$(jq -r 'select(.throttled == true) | .generated_epoch // empty' "$LEDGER" 2>/dev/null) || return 1
  case "$launched" in ''|*[!0-9]*) return 1 ;; esac
  effective=$((cycle * HEARTBEAT_LOAD_FACTOR))
  [ $((HEARTBEAT_EPOCH - launched)) -lt $((effective - cycle)) ]
}

if [ ! -d "$STATE" ]; then
  echo "fm-heartbeat: no state directory at $STATE; nothing published" >&2
  exit 0
fi
if heartbeat_throttle_skip; then
  exit 0
fi
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
HEARTBEAT_LOCK="$STATE/.heartbeat-refresh.lock"
fm_lock_try_acquire "$HEARTBEAT_LOCK" || exit 0
trap 'fm_lock_release "$HEARTBEAT_LOCK"' EXIT
# Only abandoned publisher directories need stat calls. Walking every historical
# task/marker here multiplies metadata I/O on large homes for no useful evidence.
fm_epoch_seconds_to heartbeat_cleanup_now
for heartbeat_old_work in "$STATE"/.heartbeat-work.*; do
  [ -d "$heartbeat_old_work" ] && [ ! -L "$heartbeat_old_work" ] || continue
  heartbeat_old_mtime=$(fm_path_mtime "$heartbeat_old_work") || continue
  # shellcheck disable=SC2154 # fm_epoch_seconds_to assigns its named output.
  if [ $(((heartbeat_cleanup_now - heartbeat_old_mtime) / 60)) -gt 10 ]; then
    rm -rf -- "$heartbeat_old_work" 2>/dev/null || true
  fi
done
HEARTBEAT_WORK=$(mktemp -d "$STATE/.heartbeat-work.XXXXXX" 2>/dev/null) || {
  echo "fm-heartbeat: cannot create a work directory in $STATE; nothing published" >&2
  exit 0
}
trap 'rm -rf "$HEARTBEAT_WORK"; fm_lock_release "$HEARTBEAT_LOCK"' EXIT
: > "$HEARTBEAT_WORK/failures"
: > "$HEARTBEAT_WORK/rows"
# One no-mistakes daemon answer for the whole run: the snapshot's crew-state
# children and every task row share it (fm_nm_daemon_answer_shared).
HEARTBEAT_NM_DAEMON=$HEARTBEAT_WORK/nm-daemon-answer
: > "$HEARTBEAT_NM_DAEMON"
HEARTBEAT_NM_ABSENT=$HEARTBEAT_WORK/nm-absent-branches
: > "$HEARTBEAT_NM_ABSENT"

SNAPSHOT_FILE=$HEARTBEAT_WORK/snapshot.json
SNAPSHOT_OK=false
HEARTBEAT_SNAPSHOT_FAILURE=
PRIMARY_JSON='{"terminal":{"unknown":true,"reason":"primary session not read"},"session":{"unknown":true,"reason":"primary session not read"},"last_turn":{"unknown":true,"reason":"primary session not read"},"composer_state":"unknown","context_left":{"unknown":true,"reason":"primary session not read"}}'
trap heartbeat_on_signal TERM INT HUP

if heartbeat_read_snapshot "$SNAPSHOT_FILE"; then
  snapshot_rc=0
else
  snapshot_rc=$?
fi
[ "$snapshot_rc" -ne 75 ] || exit 75
if [ "$snapshot_rc" -eq 0 ]; then
  if jq -r '
    if .schema != "fm-fleet-snapshot.v1" then error("bad schema")
    else
      .tasks[]? | [
        ((.id // "") | tostring | gsub("[\r\n\u001f]"; "")),
        ((.paths.worktree.path // "") | tostring | gsub("[\r\n\u001f]"; "")),
        ((.branch // "") | tostring | gsub("[\r\n\u001f]"; "")),
        ((.backend // "") | tostring | gsub("[\r\n\u001f]"; "")),
        ((.endpoint.target // "") | tostring | gsub("[\r\n\u001f]"; "")),
        (if .endpoint.exists == true then "true" elif .endpoint.exists == false then "false" else "" end),
        ((.remote.host // "") | tostring | gsub("[\r\n\u001f]"; "")),
        ((.harness // "") | tostring | gsub("[\r\n\u001f]"; "")),
        ((.spawn_gen // "") | tostring | gsub("[\r\n\u001f]"; "")),
        ((.kind // "") | tostring | gsub("[\r\n\u001f]"; "")),
        (if .current_state.source == "run-step" then
           ((.current_state.detail // "") | split(" · ")
             | if length > 1 and (last | startswith("pr=")) then .[:-1] else . end
             | last // "")
           | if test("^run: [0-9A-Za-z]+$") then sub("^run: "; "") else "" end
         else "" end),
        tojson
      ] | join("\u001f")
    end
  ' "$SNAPSHOT_FILE" > "$HEARTBEAT_WORK/task-lines" 2>/dev/null; then
    SNAPSHOT_OK=true
  else
    rm -f -- "$HEARTBEAT_WORK/task-lines" 2>/dev/null || true
    HEARTBEAT_SNAPSHOT_FAILURE='snapshot returned malformed JSON'
  fi
fi
[ "$SNAPSHOT_OK" = true ] || heartbeat_note_failure "snapshot: ${HEARTBEAT_SNAPSHOT_FAILURE:-read failed}"

# Overlap independent post-snapshot reads (primary session, ready-PR discovery,
# weekly allowance) concurrently with per-task enrichment. Launched strictly after
# snapshot so a TERM during snapshot leaves primary as unread/unknown.
HEARTBEAT_AUX_PIDS=()
(
  HEARTBEAT_FAILURES_FILE="$HEARTBEAT_WORK/failures.primary"
  if p_out=$(heartbeat_primary_json </dev/null); then
    printf '%s\n' "$p_out" > "$HEARTBEAT_WORK/primary.json.tmp" \
      && mv -f "$HEARTBEAT_WORK/primary.json.tmp" "$HEARTBEAT_WORK/primary.json"
  else
    heartbeat_note_failure "primary session row could not be assembled"
  fi
) </dev/null &
primary_pid=$!
HEARTBEAT_AUX_PIDS[${#HEARTBEAT_AUX_PIDS[@]}]=$primary_pid

ready_pr_pid=''
if [ ! -f "$DATA/projects.md" ] && heartbeat_rpd_is_builtin; then
  printf '{"schema":"fm-ready-pr-discovery.v1","generated_epoch":%s,"runs":[],"unreadable":[],"warnings":[]}\n' \
    "$HEARTBEAT_EPOCH" > "$HEARTBEAT_WORK/ready_pr.json"
else
  (
    HEARTBEAT_FAILURES_FILE="$HEARTBEAT_WORK/failures.ready_pr"
    if rp_out=$(heartbeat_ready_pr_discovery </dev/null); then
      printf '%s\n' "$rp_out" > "$HEARTBEAT_WORK/ready_pr.json.tmp" \
        && mv -f "$HEARTBEAT_WORK/ready_pr.json.tmp" "$HEARTBEAT_WORK/ready_pr.json"
    fi
  ) </dev/null &
  ready_pr_pid=$!
  HEARTBEAT_AUX_PIDS[${#HEARTBEAT_AUX_PIDS[@]}]=$ready_pr_pid
fi

(
  if wk_out=$(heartbeat_weekly_allowance </dev/null); then
    printf '%s\n' "$wk_out" > "$HEARTBEAT_WORK/weekly.json.tmp" \
      && mv -f "$HEARTBEAT_WORK/weekly.json.tmp" "$HEARTBEAT_WORK/weekly.json"
  fi
) </dev/null &
weekly_pid=$!
HEARTBEAT_AUX_PIDS[${#HEARTBEAT_AUX_PIDS[@]}]=$weekly_pid

[ "$SNAPSHOT_OK" != true ] || heartbeat_collect_tasks

wait "$primary_pid" 2>/dev/null || true
[ -z "$ready_pr_pid" ] || wait "$ready_pr_pid" 2>/dev/null || true
wait "$weekly_pid" 2>/dev/null || true
HEARTBEAT_AUX_PIDS=()
if [ -s "$HEARTBEAT_WORK/primary.json" ]; then
  PRIMARY_JSON=$(<"$HEARTBEAT_WORK/primary.json")
fi
heartbeat_merge_task_outputs

trap '' TERM INT HUP
heartbeat_publish
exit 0
