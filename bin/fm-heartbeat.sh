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

_HB_DIR=${BASH_SOURCE[0]%/*}
[ "$_HB_DIR" != "${BASH_SOURCE[0]}" ] || _HB_DIR=.
case "$_HB_DIR" in
  /*)
    case "$_HB_DIR" in
      */.|*/..|*/./*|*/../*) SCRIPT_DIR="$(cd -- "$_HB_DIR" && pwd)" ;;
      *) SCRIPT_DIR=${_HB_DIR%/} ;;
    esac ;;
  *) SCRIPT_DIR="$(cd -- "$_HB_DIR" && pwd)" ;;
esac
unset _HB_DIR
FM_ROOT="${FM_ROOT_OVERRIDE:-${SCRIPT_DIR%/*}}"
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
# shellcheck source=bin/fm-warm-compact-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-warm-compact-lib.sh"
# Keep the SQLite status snapshot warm across the whole heartbeat pass
# (fleet-snapshot -> task rows -> ready-pr discovery) unless caller overrides.
export FM_NM_SNAPSHOT_TTL=${FM_NM_SNAPSHOT_TTL:-15}
# shellcheck source=bin/fm-nm-run-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-nm-run-lib.sh"
# shellcheck source=bin/fm-session-lock-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-session-lock-lib.sh"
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

if date -u -d '@0' +%s >/dev/null 2>&1; then
  heartbeat_iso_to_epoch() { date -u -d "$1" +%s 2>/dev/null; }
  heartbeat_epoch_to_iso() { date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null; }
else
  heartbeat_iso_to_epoch() { date -u -j -f '%Y-%m-%dT%H:%M:%SZ' "$1" +%s 2>/dev/null; }
  heartbeat_epoch_to_iso() { date -u -r "$1" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null; }
fi
if [ "$(TZ=UTC printf '%(%Y-%m-%dT%H:%M:%SZ)T' 0 2>/dev/null)" = '1970-01-01T00:00:00Z' ]; then
  heartbeat_epoch_to_iso() { TZ=UTC printf '%(%Y-%m-%dT%H:%M:%SZ)T\n' "$1" 2>/dev/null; }
  heartbeat_epoch_to_iso_into() { TZ=UTC printf -v "$1" '%(%Y-%m-%dT%H:%M:%SZ)T' "$2" 2>/dev/null; }
else
  heartbeat_epoch_to_iso_into() {
    local __he2i_var=$1 __he2i_out
    __he2i_out=$(heartbeat_epoch_to_iso "$2") || return 1
    printf -v "$__he2i_var" '%s' "$__he2i_out"
  }
fi

HEARTBEAT_NOW=${FM_HEARTBEAT_NOW:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}
HEARTBEAT_EPOCH=$(heartbeat_iso_to_epoch "$HEARTBEAT_NOW" || date +%s)

if stat -c %Y / >/dev/null 2>&1; then
  _HB_STAT_FLAVOR=gnu
  file_mtime() {
    local m
    m=$(stat -c %Y "$1" 2>/dev/null) || return 1
    case "$m" in ''|*[!0-9]*) return 1 ;; esac
    printf '%s\n' "$m"
  }
else
  _HB_STAT_FLAVOR=bsd
  file_mtime() {
    local m
    m=$(stat -f %m "$1" 2>/dev/null) || return 1
    case "$m" in ''|*[!0-9]*) return 1 ;; esac
    printf '%s\n' "$m"
  }
fi

heartbeat_json_str_into() {  # <out-var> <string> -> JSON-quoted string (Bash 3.2 safe)
  local LC_ALL=C __hjs_var=$1 __hjs_s=$2
  case "$__hjs_s" in
    *[$'\x01'-$'\x08'$'\x0b'$'\x0c'$'\x0e'-$'\x1f']*)
      __hjs_s=$(jq -Rn --arg s "$__hjs_s" '$s')
      printf -v "$__hjs_var" '%s' "$__hjs_s"
      return
      ;;
  esac
  __hjs_s=${__hjs_s//\\/\\\\}
  __hjs_s=${__hjs_s//\"/\\\"}
  __hjs_s=${__hjs_s//$'\n'/\\n}
  __hjs_s=${__hjs_s//$'\r'/\\r}
  __hjs_s=${__hjs_s//$'\t'/\\t}
  printf -v "$__hjs_var" '"%s"' "$__hjs_s"
}

heartbeat_json_str() {  # <string> -> JSON-quoted string (Bash 3.2 safe)
  local __hjs_out=''
  heartbeat_json_str_into __hjs_out "$1"
  printf '%s' "$__hjs_out"
}

heartbeat_unknown_into() {  # <out-var> <reason>
  local __hu_var=$1 __hu_j=''
  heartbeat_json_str_into __hu_j "$2"
  printf -v "$__hu_var" '{"unknown":true,"reason":%s}' "$__hu_j"
}

heartbeat_unknown() {  # <reason>
  local __hu_out=''
  heartbeat_unknown_into __hu_out "$1"
  printf '%s\n' "$__hu_out"
}

heartbeat_note_failure() {  # <reason>
  printf '%s\n' "$1" >> "$HEARTBEAT_WORK/failures" 2>/dev/null || true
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
    FM_NM_BATCH_OUT_DIR="$HEARTBEAT_WORK/nm-batch" \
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

# Combined single-pass transcript scan for last_turn + used_tokens (exact
# equivalent of tail -n 200 for last_turn and tail -n 400 for context tokens).
# Prints "<timestamp>\x1f<epoch-or-empty>\x1f<tokens-or-empty>".
# shellcheck disable=SC2329 # Invoked through heartbeat_local_read.
heartbeat_transcript_metrics() {  # <transcript>
  local transcript=$1
  [ -r "$transcript" ] || return 1
  tail -n 400 "$transcript" 2>/dev/null | jq -Rrs '
    (rtrimstr("\n") | split("\n")) as $lines
    | ($lines[-200:] | map(try fromjson catch empty | select(type == "object")
        | select((.type? == "turn_ended" or .type? == "assistant") and ((.timestamp | type) == "string") and (.timestamp != ""))
        | .timestamp) | last // "") as $ts
    | ($ts | if . == "" then ""
        else ((sub("\\.[^Z]*Z$"; "Z") | (try fromdateiso8601 catch "")) | tostring) end) as $epoch
    | ($lines | map(try fromjson catch empty | select(type == "object")
        | if .type? == "system" and .subtype? == "compact_boundary" then ""
          elif .type? == "assistant" and (.message | type) == "object" and (.message.usage | type) == "object" then
            ((.message.usage.input_tokens // 0) + (.message.usage.cache_read_input_tokens // 0) + (.message.usage.cache_creation_input_tokens // 0) | tostring)
          else empty end) | last // "") as $tok
    | "\($ts)\u001f\($epoch)\u001f\($tok)"
  ' 2>/dev/null
}

heartbeat_turn_json_from_metrics_into() {  # <out-var> <timestamp> <epoch-or-empty>
  local __htj_var=$1 __htj_line=$2 __htj_ts=$3 __htj_stamp __htj_age __htj_j=''
  if [ -z "$__htj_line" ]; then
    heartbeat_unknown_into "$__htj_var" "transcript had no readable turn boundary"
    return 0
  fi
  case "$__htj_ts" in
    ''|*[!0-9]*)
      __htj_stamp=${__htj_line%%.*}
      __htj_stamp=${__htj_stamp%Z}Z
      __htj_ts=$(heartbeat_iso_to_epoch "$__htj_stamp") || {
        heartbeat_unknown_into "$__htj_var" "transcript had no readable turn boundary"
        return 0
      }
      ;;
  esac
  __htj_age=$(( HEARTBEAT_EPOCH - __htj_ts ))
  [ "$__htj_age" -ge 0 ] || __htj_age=0
  heartbeat_json_str_into __htj_j "$__htj_line"
  printf -v "$__htj_var" '{"observed_at":%s,"age_seconds":%d,"source":"transcript"}' "$__htj_j" "$__htj_age"
}

heartbeat_turn_json_from_metrics() {  # <timestamp> <epoch-or-empty>
  local __htj_out=''
  heartbeat_turn_json_from_metrics_into __htj_out "$1" "$2"
  printf '%s\n' "$__htj_out"
}

# Only the pane's last lines, where the harness draws its status, so a mate
# quoting the phrase higher up in its output is not read as its own context.
# The percent parse is fm_context_footer_percent_from_text.
# shellcheck disable=SC2329 # Invoked through heartbeat_read.
heartbeat_pane_context_percent() {  # <backend> <target> [expected-label]
  local captured
  captured=$(fm_backend_capture "$1" "$2" 5 ${3:+"$3"} 2>/dev/null) || return 0
  case "$captured" in
    *"until auto-compact"*) ;;
    *) return 0 ;;
  esac
  printf '%s\n' "$captured" | awk 'NF' | tail -n 5 \
    | fm_context_footer_percent_from_text || true
}

# shellcheck disable=SC2329 # Invoked through heartbeat_read.
heartbeat_tmux_composer_and_context() {  # <target> [expected-label]
  local target=$1 label=${2:-} verdict=unknown pane='' percent='' plain=''
  fm_backend_source tmux || { printf 'unknown\t\n'; return 0; }
  fm_tmux_composer_state_into verdict pane "$target"
  if [ -z "$pane" ]; then
    pane=$(fm_backend_capture tmux "$target" 5 ${label:+"$label"} 2>/dev/null) || pane=''
  fi
  case "$pane" in
    *"until auto-compact"*)
      plain=$(printf '%s\n' "$pane" | fm_composer_strip_ansi)
      percent=$(printf '%s\n' "$plain" | awk 'NF' | tail -n 5 | fm_context_footer_percent_from_text || true)
      ;;
  esac
  printf '%s\t%s\n' "${verdict:-unknown}" "$percent"
}

heartbeat_context_json_into() {  # <out-var> <label> <transcript-or-empty> [backend] [target] [expected-label] [preloaded-percent-flag] [preloaded-percent] [preloaded-tokens-flag] [preloaded-tokens]
  local __hcj_var=$1 __hcj_label=$2 __hcj_tr=$3 __hcj_be=${4:-} __hcj_tgt=${5:-} __hcj_elbl=${6:-}
  local __hcj_pflag=${7:-} __hcj_pval=${8:-} __hcj_tflag=${9:-} __hcj_tval=${10:-}
  local __hcj_tokens='' __hcj_percent='' __hcj_reading='' __hcj_derived='' __hcj_why='no readable transcript' __hcj_sid=''
  if [ "$__hcj_tflag" = preloaded ]; then
    __hcj_tokens=$__hcj_tval
  else
    [ -z "$__hcj_tr" ] || __hcj_tokens=$(heartbeat_local_read "$__hcj_label context" fm_warm_compact_context_tokens "$__hcj_tr") || __hcj_tokens=
  fi
  if [ "$__hcj_pflag" = preloaded ]; then
    __hcj_percent=$__hcj_pval
  elif [ -n "$__hcj_be" ] && [ -n "$__hcj_tgt" ]; then
    __hcj_percent=$(heartbeat_read "$__hcj_label pane context" heartbeat_pane_context_percent "$__hcj_be" "$__hcj_tgt" "$__hcj_elbl") || __hcj_percent=
  fi
  # The derived reading comes from the shared context reading, which finds the
  # session's window by its id; a Claude transcript file is named for its session.
  if [ -n "$__hcj_tr" ]; then
    __hcj_why='transcript had no token usage'
    if [ -n "$__hcj_tokens" ]; then
      # That reading reads its window records under FM_HOME only, so a state or
      # config override would give a number from records this run does not use.
      if [ "$STATE" != "$FM_HOME/state" ] || [ "$CONFIG" != "$FM_HOME/config" ]; then
        __hcj_why='state or config directory override in use'
      else
        __hcj_why='no context window for this session'
        __hcj_sid=${__hcj_tr##*/}
        __hcj_sid=${__hcj_sid%.jsonl}
        __hcj_reading=$(heartbeat_local_read "$__hcj_label derived context" fm_context_reading "$FM_HOME" "$__hcj_sid" "$__hcj_tr" '' "$__hcj_tokens") || __hcj_reading=
        case "$__hcj_reading" in
          *' derived='[0-9]*' '*)
            __hcj_derived=${__hcj_reading#* derived=}
            __hcj_derived=${__hcj_derived%% *}
            case "$__hcj_derived" in *[!0-9]*) __hcj_derived='' ;; esac
            ;;
        esac
      fi
    fi
  fi
  local __hcj_used='' __hcj_rem='' __hcj_der=''
  case "$__hcj_tokens" in
    ''|*[!0-9]*) __hcj_used='{"unknown":true,"reason":"transcript had no token usage"}' ;;
    *) __hcj_used=$((10#$__hcj_tokens)) ;;
  esac
  if [ -z "$__hcj_percent" ]; then
    __hcj_rem='{"unknown":true,"reason":"harness showed no context text in its pane"}'
  else
    case "$__hcj_percent" in
      0|[1-9]|[1-9][0-9]|100) __hcj_rem="{\"percent\":$__hcj_percent,\"source\":\"terminal\"}" ;;
      *) __hcj_rem=$(jq -nc --arg p "$__hcj_percent" '{percent:($p | tonumber),source:"terminal"}') ;;
    esac
  fi
  case "$__hcj_derived" in
    ''|*[!0-9]*) heartbeat_unknown_into __hcj_der "$__hcj_why" ;;
    *) __hcj_der="{\"percent\":$((10#$__hcj_derived)),\"source\":\"transcript\"}" ;;
  esac
  printf -v "$__hcj_var" '{"used_tokens":%s,"remaining":%s,"derived":%s}' "$__hcj_used" "$__hcj_rem" "$__hcj_der"
}

heartbeat_context_json() {  # <label> <transcript-or-empty> [backend] [target] [expected-label] [preloaded-percent-flag] [preloaded-percent] [preloaded-tokens-flag] [preloaded-tokens]
  local __hcj_out=''
  heartbeat_context_json_into __hcj_out "$@"
  printf '%s\n' "$__hcj_out"
}

heartbeat_captain_inbox_unread_age() {
  local age
  age=$(fm_captain_inbox_unread_age_seconds "$STATE/inbox")
  [ -n "$age" ] || { printf 'null\n'; return 0; }
  printf '%s\n' "$age"
}

# shellcheck disable=SC2329 # Invoked through heartbeat_read.
heartbeat_primary_writer_identity() {
  local pids='' anchor='' session=''
  pids=$(fm_harness_ancestry_pids) || pids=''
  anchor=$(fm_session_lock_anchor_pid "$pids") || anchor=''
  if [ -n "$pids" ] || [ -n "${CODEX_THREAD_ID:-}" ]; then
    session=$(fm_session_lock_trusted_session_id "$pids") || session=''
  fi
  printf '%s\t%s\n' "$anchor" "$session"
}

heartbeat_primary_json() {
  local backend target present composer=unknown session_id anchor_pid rc=0 transcript
  local turn_json context_json writer_anchor='' writer_session='' writer_pair='' unread_inbox_age
  local pane_pair='' pane_percent='' pane_preloaded='' _explicit_be=''
  _explicit_be=$(fm_backend_explicit_name 2>/dev/null) || _explicit_be=''
  if [ "$_explicit_be" = t3code ]; then
    backend=$(heartbeat_read "primary backend" discover_supervisor_backend) || backend=
    target=$(heartbeat_read "primary target" discover_supervisor_target) || target=
  else
    backend=$(discover_supervisor_backend 2>/dev/null) || backend=
    target=$(discover_supervisor_target 2>/dev/null) || target=
  fi
  present='{"unknown":true,"reason":"no supervisor endpoint discovered"}'
  if [ -n "$target" ] && [ -n "$backend" ]; then
    heartbeat_read "primary terminal" fm_backend_target_exists "$backend" "$target" >/dev/null || rc=$?
    if [ "$rc" -eq 0 ]; then
      present=true
    elif fm_timed_out "$rc"; then
      present='{"unknown":true,"reason":"terminal read timed out"}'
    else
      present=false
    fi
    if [ "$backend" = tmux ] && [ "$present" = true ]; then
      if pane_pair=$(heartbeat_read "primary composer" heartbeat_tmux_composer_and_context "$target"); then
        composer=${pane_pair%%$'\t'*}
        pane_percent=${pane_pair#*$'\t'}
        pane_preloaded=preloaded
      else
        composer=unknown
      fi
    else
      composer=$(heartbeat_read "primary composer" fm_backend_composer_state "$backend" "$target") || composer=unknown
    fi
  fi
  session_id=${HEARTBEAT_PRIMARY_SESSION_ID:-}
  if [ -z "$session_id" ]; then
    session_id=$(heartbeat_local_read "primary session" fm_session_lock_recorded_session_id "$STATE") || session_id=
  fi
  anchor_pid=
  if [ -f "$STATE/.lock" ] && [ -r "$STATE/.lock" ]; then
    IFS= read -r anchor_pid < "$STATE/.lock" || true
  fi
  # The terminal above is this writer's own; these name the session it runs in.
  if _fm_ps_use_proc; then
    if writer_pair=$(heartbeat_primary_writer_identity 2>/dev/null); then
      writer_anchor=${writer_pair%%$'\t'*}
      writer_session=${writer_pair#*$'\t'}
    fi
  elif writer_pair=$(heartbeat_read "primary writer identity" heartbeat_primary_writer_identity); then
    writer_anchor=${writer_pair%%$'\t'*}
    writer_session=${writer_pair#*$'\t'}
  fi
  transcript=
  local _pt_metrics='' _pt_ts='' _pt_epoch='' _pt_tok='' _pt_preloaded='' _pt_end=''
  if [ -n "${HEARTBEAT_BATCH_DIR:-}" ] && [ -f "$HEARTBEAT_BATCH_DIR/primary.tsv" ]; then
    IFS=$'\x1f' read -r transcript _pt_ts _pt_epoch _pt_tok _pt_end < "$HEARTBEAT_BATCH_DIR/primary.tsv" || true
    if [ -n "$transcript" ]; then
      heartbeat_turn_json_from_metrics_into turn_json "$_pt_ts" "$_pt_epoch"
      _pt_preloaded=preloaded
    else
      turn_json='{"unknown":true,"reason":"no transcript found"}'
    fi
  else
    [ -z "$session_id" ] || transcript=$(heartbeat_local_read "primary transcript" fm_warm_compact_engine_transcript "$session_id") || transcript=
    if [ -n "$transcript" ]; then
      if _pt_metrics=$(heartbeat_local_read "primary last turn" heartbeat_transcript_metrics "$transcript"); then
        IFS=$'\x1f' read -r _pt_ts _pt_epoch _pt_tok <<< "$_pt_metrics"
        heartbeat_turn_json_from_metrics_into turn_json "$_pt_ts" "$_pt_epoch"
        _pt_preloaded=preloaded
      else
        turn_json='{"unknown":true,"reason":"transcript had no readable turn boundary"}'
      fi
    else
      turn_json='{"unknown":true,"reason":"no transcript found"}'
    fi
  fi
  unread_inbox_age=$(heartbeat_captain_inbox_unread_age)
  if [ "$present" = true ]; then
    if [ "$pane_preloaded" = preloaded ]; then
      heartbeat_context_json_into context_json primary "$transcript" "" "" "" preloaded "$pane_percent" "$_pt_preloaded" "$_pt_tok"
    else
      heartbeat_context_json_into context_json primary "$transcript" "$backend" "$target" "" "" "" "$_pt_preloaded" "$_pt_tok"
    fi
  else
    heartbeat_context_json_into context_json primary "$transcript" "" "" "" "" "" "$_pt_preloaded" "$_pt_tok"
  fi
  local _pb_json='' _pt_json='' _ps_tid_json='' _ps_anc_json='' _ps_rec=false _pw_anc_json='' _pw_sid_json='' _pc_json=''
  if [ -n "$backend" ]; then
    heartbeat_json_str_into _pb_json "$backend"
  else
    _pb_json='{"unknown":true,"reason":"no supervisor backend discovered"}'
  fi
  if [ -n "$target" ]; then
    heartbeat_json_str_into _pt_json "$target"
  else
    _pt_json='{"unknown":true,"reason":"no supervisor target discovered"}'
  fi
  if [ -n "$session_id" ]; then
    heartbeat_json_str_into _ps_tid_json "$session_id"
    _ps_rec=true
  else
    _ps_tid_json='{"unknown":true,"reason":"no session recorded"}'
  fi
  case "$anchor_pid" in
    ''|*[!0-9]*) _ps_anc_json='{"unknown":true,"reason":"no lock anchor read"}' ;;
    *) _ps_anc_json=$((10#$anchor_pid)) ;;
  esac
  case "$writer_anchor" in
    ''|*[!0-9]*) _pw_anc_json='{"unknown":true,"reason":"writer runs in no harness session"}' ;;
    *) _pw_anc_json=$((10#$writer_anchor)) ;;
  esac
  if [ -n "$writer_session" ]; then
    heartbeat_json_str_into _pw_sid_json "$writer_session"
  else
    _pw_sid_json='{"unknown":true,"reason":"writer has no trusted session id"}'
  fi
  heartbeat_json_str_into _pc_json "${composer:-unknown}"
  printf '{"terminal":{"backend":%s,"target":%s,"present":%s},"session":{"trusted_id":%s,"anchor_pid":%s,"recorded":%s},"writer":{"anchor_pid":%s,"session_id":%s},"last_turn":%s,"unread_inbox_age_seconds":%s,"composer_state":%s,"context_left":%s}\n' \
    "$_pb_json" "$_pt_json" "$present" "$_ps_tid_json" "$_ps_anc_json" "$_ps_rec" \
    "$_pw_anc_json" "$_pw_sid_json" "$turn_json" "$unread_inbox_age" \
    "$_pc_json" "$context_json"
}

heartbeat_inbox_unhandled() {  # <task-id>
  local dir=$STATE/$1.inbox count=0 f
  if [ ! -d "$dir" ] || [ -L "$dir" ]; then
    heartbeat_unknown "no readable inbox directory"
    return 0
  fi
  for f in "$dir"/*.msg; do
    [ -f "$f" ] || continue
    count=$((count + 1))
  done
  printf '%s\n' "$count"
}

heartbeat_spawn_epoch_into() {  # <out-var> <spawn-gen>
  local __hse_var=$1 __hse_e
  case "$2" in s[0-9]*.*) ;; *) return 1 ;; esac
  __hse_e=${2#s}
  __hse_e=${__hse_e%%.*}
  case "$__hse_e" in *[!0-9]*) return 1 ;; esac
  printf -v "$__hse_var" '%s' "$__hse_e"
}

heartbeat_spawn_epoch() {  # <spawn-gen>
  local __hse_out=''
  heartbeat_spawn_epoch_into __hse_out "$1" || return 1
  printf '%s\n' "$__hse_out"
}

# Claude keeps a worktree's transcripts in a directory named after its path,
# with every non-alphanumeric byte replaced by a dash.
# Slots are reused and transcripts outlive them, so only one written since this
# task's spawn belongs to it. More than one qualifying file means another Claude
# session in the same directory and must not be attributed to this mate.
# shellcheck disable=SC2329 # Invoked through heartbeat_local_read.
heartbeat_worktree_transcript_info() {  # <worktree> <spawn-gen> -> "<mtime>\t<path>"
  local LC_ALL=C slug dir file m found='' found_m=0 spawn_epoch count=0
  local files=()
  spawn_epoch=$(heartbeat_spawn_epoch "$2") || return 1
  slug=${1//[^A-Za-z0-9]/-}
  dir="${CLAUDE_CONFIG_DIR:-$HOME/.claude}/projects/$slug"
  [ -d "$dir" ] || return 1
  for file in "$dir"/*.jsonl; do
    [ -f "$file" ] || continue
    files+=("$file")
  done
  [ "${#files[@]}" -gt 0 ] || return 1
  if [ "$_HB_STAT_FLAVOR" = gnu ]; then
    while IFS=$'\t' read -r m file; do
      case "$m" in ''|*[!0-9]*) continue ;; esac
      [ "$m" -ge "$spawn_epoch" ] || continue
      count=$((count + 1))
      found=$file
      found_m=$m
    done < <(stat -c $'%Y\t%n' -- "${files[@]}" 2>/dev/null)
  else
    while IFS=$'\t' read -r m file; do
      case "$m" in ''|*[!0-9]*) continue ;; esac
      [ "$m" -ge "$spawn_epoch" ] || continue
      count=$((count + 1))
      found=$file
      found_m=$m
    done < <(stat -f $'%m\t%N' -- "${files[@]}" 2>/dev/null)
  fi
  [ "$count" -gt 1 ] && return 2
  [ -n "$found" ] || return 1
  printf '%s\t%s\n' "$found_m" "$found"
}

heartbeat_last_output_json_into() {  # <out-var> <target-or-empty> <qualified-transcript-or-empty> <spawn-gen> <kind> [unknown-reason] [transcript-mtime] [preloaded-hash-flag] [preloaded-hash-mtime]
  local __hlo_var=$1 __hlo_target=$2 __hlo_tr=$3 __hlo_sgen=$4 __hlo_kind=$5 __hlo_ureason=${6:-} __hlo_tr_m=${7:-} __hlo_hpre=${8:-} __hlo_hm=${9:-}
  local __hlo_key __hlo_se='' __hlo_newest=0 __hlo_src='' __hlo_iso='' __hlo_age __hlo_m __hlo_j1='' __hlo_j2=''
  if [ -n "$__hlo_target" ] && [ "$__hlo_kind" != secondmate ] && heartbeat_spawn_epoch_into __hlo_se "$__hlo_sgen"; then
    if [ "$__hlo_hpre" = preloaded ]; then
      __hlo_m=${__hlo_hm:-0}
      case "$__hlo_m" in ''|*[!0-9]*) __hlo_m=0 ;; esac
      if [ "$__hlo_m" -ge "$__hlo_se" ] && [ "$__hlo_m" -gt "$__hlo_newest" ]; then
        __hlo_newest=$__hlo_m
        __hlo_src=terminal
      fi
    else
      __hlo_key=$(window_key "$__hlo_target")
      if [ -f "$STATE/.hash-$__hlo_key" ]; then
        __hlo_m=$(file_mtime "$STATE/.hash-$__hlo_key") || __hlo_m=0
        if [ "$__hlo_m" -ge "$__hlo_se" ] && [ "$__hlo_m" -gt "$__hlo_newest" ]; then
          __hlo_newest=$__hlo_m
          __hlo_src=terminal
        fi
      fi
    fi
  fi
  if [ -n "$__hlo_tr" ]; then
    case "$__hlo_tr_m" in
      ''|*[!0-9]*)
        if [ -f "$__hlo_tr" ]; then
          __hlo_m=$(file_mtime "$__hlo_tr") || __hlo_m=0
        else
          __hlo_m=0
        fi
        ;;
      *) __hlo_m=$__hlo_tr_m ;;
    esac
    if [ "$__hlo_m" -gt "$__hlo_newest" ]; then
      __hlo_newest=$__hlo_m
      __hlo_src=transcript
    fi
  fi
  if [ "$__hlo_newest" -eq 0 ]; then
    heartbeat_unknown_into "$__hlo_var" "${__hlo_ureason:-no terminal or transcript activity read since this spawn}"
    return 0
  fi
  heartbeat_epoch_to_iso_into __hlo_iso "$__hlo_newest" || __hlo_iso=$__hlo_newest
  __hlo_age=$(( HEARTBEAT_EPOCH - __hlo_newest ))
  [ "$__hlo_age" -ge 0 ] || __hlo_age=0
  heartbeat_json_str_into __hlo_j1 "$__hlo_iso"
  heartbeat_json_str_into __hlo_j2 "$__hlo_src"
  printf -v "$__hlo_var" '{"observed_at":%s,"age_seconds":%d,"source":%s}' "$__hlo_j1" "$__hlo_age" "$__hlo_j2"
}

heartbeat_last_output_json() {  # <target-or-empty> <qualified-transcript-or-empty> <spawn-gen> <kind> [unknown-reason] [transcript-mtime] [preloaded-hash-flag] [preloaded-hash-mtime]
  local __hlo_out=''
  heartbeat_last_output_json_into __hlo_out "$@"
  printf '%s\n' "$__hlo_out"
}

heartbeat_last_push_json() {  # <id> <worktree> <branch>
  local id=$1 wt=$2 branch=$3 remote sha
  if [ -z "$branch" ]; then
    heartbeat_unknown "branch unknown"
    return 0
  fi
  for remote in no-mistakes origin; do
    sha=$(heartbeat_local_read "task $id $remote ref" git -C "$wt" rev-parse --verify --quiet \
      "refs/remotes/$remote/$branch^{commit}") || sha=
    if [ -n "$sha" ]; then
      printf '{"sha":%s,"ref":%s}\n' \
        "$(heartbeat_json_str "$sha")" "$(heartbeat_json_str "$remote/$branch")"
      return 0
    fi
  done
  heartbeat_unknown "no local no-mistakes or origin ref for the branch"
}

heartbeat_no_mistakes_json() {  # <id> <worktree> <branch> <reason the worktree branch disqualifies the read, or empty> [<run id crew-state selected>] [<batch-key>] [<known-head-sha>]
  local id=$1 wt=$2 branch=$3 branch_problem=$4 snapshot_run=${5:-} batch_key=${6:-} known_sha=${7:-} out="" run_id="" rc=0 step active=false daemon=""
  local snap_file="" snap_loaded=0 snap_choice="" batch_ok=0 snap_head="" run_head=""
  if [ -n "$branch" ] && [ -z "$branch_problem" ] && [ "${FM_CREW_STATE_NO_SNAPSHOT:-0}" != 1 ]; then
    snap_file=$(fm_nm_status_snapshot_path "$STATE")
    if FM_NM_PRELOADED_DIR="${HEARTBEAT_NM_BATCH_DIR:-}" FM_NM_PRELOADED_KEY="$batch_key" \
      fm_nm_snapshot_load_worktree "$wt" "$branch" "$FM_HEARTBEAT_NM_TIMEOUT" 0 "$snap_file" </dev/null; then
      batch_ok=1
    fi
    if [ "$batch_ok" -eq 1 ]; then
      if [ -z "$NM_SNAPSHOT_SELECTED_ID" ] || ! fm_nm_run_is_active "$NM_SNAPSHOT_STATUS_OUT"; then
        snap_loaded=1
      else
        snap_head=$(fm_nm_strip_quotes "$(fm_nm_field "$NM_SNAPSHOT_STATUS_OUT" head_sha)")
        [ -n "$snap_head" ] || snap_head=$(fm_nm_strip_quotes "$(fm_nm_field "$NM_SNAPSHOT_STATUS_OUT" head)")
        if { [ -n "$known_sha" ] && [ -n "$snap_head" ] && [ "$snap_head" = "$known_sha" ]; } \
          || fm_run_timed_fn "$FM_HEARTBEAT_READ_TIMEOUT" fm_nm_head_matches_worktree "$wt" "$snap_head" 2>/dev/null </dev/null; then
          snap_loaded=1
        fi
      fi
    fi
  fi
  if [ "$snap_loaded" -eq 1 ]; then
    if [ -n "$snapshot_run" ]; then
      run_id=$snapshot_run
      if [ "$snapshot_run" = "$NM_SNAPSHOT_SELECTED_ID" ] && [ -n "$NM_SNAPSHOT_SELECTED_OUT" ]; then
        out=$NM_SNAPSHOT_SELECTED_OUT
      fi
    elif [ -z "$NM_SNAPSHOT_SELECTED_ID" ] \
      && [ "$(fm_nm_strip_quotes "$(fm_nm_field "$NM_SNAPSHOT_STATUS_OUT" current_branch)")" = "$branch" ] \
      && [ "$(fm_nm_strip_quotes "$(fm_nm_field "$NM_SNAPSHOT_STATUS_OUT" runs_on_current_branch)")" = 0 ]; then
      printf 'null\n'
      return 0
    else
      snap_choice=$(fm_nm_select_run "$branch" "$NM_SNAPSHOT_OVERVIEW_OUT" "$wt" "$FM_HEARTBEAT_NM_TIMEOUT")
      case "$snap_choice" in
        absent)
          printf 'null\n'
          return 0
          ;;
        selected\|*)
          run_id=${snap_choice#selected|}
          run_id=${run_id%%|*}
          if [ "$run_id" = "$NM_SNAPSHOT_SELECTED_ID" ] && [ -n "$NM_SNAPSHOT_SELECTED_OUT" ]; then
            out=$NM_SNAPSHOT_SELECTED_OUT
          fi
          ;;
        *)
          run_id=""
          ;;
      esac
    fi
  fi
  if [ -z "$run_id" ]; then
    if [ -n "$snapshot_run" ] && [ -n "$branch" ] && [ -z "$branch_problem" ]; then
      # Crew-state already proved the gate, the branch's runs, and the selection
      # in this pass; the id-addressed read below still re-checks id and branch.
      run_id=$snapshot_run
    else
      if ! run_id=$(heartbeat_select_run "$id" "$wt" "$branch" "$branch_problem"); then
        printf '%s\n' "$run_id"
        return 0
      fi
    fi
  fi
  if [ -z "$out" ]; then
    out=$(fm_nm_run_checked "$wt" "$FM_HEARTBEAT_NM_TIMEOUT" axi status --run "$run_id" </dev/null) || rc=$?
  fi
  if [ "$rc" -ne 0 ] || [ "$(fm_nm_strip_quotes "$(fm_nm_field "$out" id)")" != "$run_id" ] \
    || [ "$(fm_nm_strip_quotes "$(fm_nm_field "$out" branch)")" != "$branch" ]; then
    heartbeat_note_failure "task $id no-mistakes selected run $run_id unreadable"
    heartbeat_unknown "no-mistakes selected run unreadable"
    return 0
  fi
  if fm_nm_run_is_active "$out"; then
    daemon=$(fm_nm_daemon_answer_shared "$wt" "$FM_HEARTBEAT_NM_TIMEOUT" "$HEARTBEAT_NM_DAEMON" </dev/null)
    if [ "$daemon" = unanswered ]; then
      heartbeat_note_failure "task $id no-mistakes daemon status timed out"
    fi
  fi
  if ! fm_nm_run_is_pipeline_owned_active "$out" \
    && ! { fm_nm_run_is_executing "$out" && [ "$daemon" != down ]; }; then
    run_head=$(fm_nm_strip_quotes "$(fm_nm_field "$out" head_sha)")
    [ -n "$run_head" ] || run_head=$(fm_nm_strip_quotes "$(fm_nm_field "$out" head)")
    if { [ -z "$known_sha" ] || [ -z "$run_head" ] || [ "$run_head" != "$known_sha" ]; } \
      && ! heartbeat_read "task $id run head" fm_nm_head_matches_worktree "$wt" "$run_head"; then
      heartbeat_unknown "no-mistakes run code identity unverified"
      return 0
    fi
  fi
  step=$(fm_nm_table_column "$out" active_steps step | head -1)
  if [ "$daemon" = down ]; then
    active=$(heartbeat_unknown "no-mistakes daemon down; run record unverified")
  elif [ -n "$daemon" ]; then
    active=true
  fi
  local step_json=null
  [ -z "$step" ] || step_json=$(heartbeat_json_str "$step")
  printf '{"run_id":%s,"step":%s,"active":%s}\n' \
    "$(heartbeat_json_str "$run_id")" "$step_json" "$active"
}

# Select this task's run without the snapshot's answer. Prints the run id and
# returns 0, or prints the row's final JSON value and returns 1.
heartbeat_select_run() {  # <id> <worktree> <branch> <reason the worktree branch disqualifies the read, or empty>
  local id=$1 wt=$2 branch=$3 branch_problem=$4 out overview choice run_id rc=0
  out=$(fm_nm_run_checked "$wt" "$FM_HEARTBEAT_NM_TIMEOUT" axi status </dev/null) || rc=$?
  if [ "$(fm_nm_strip_quotes "$(fm_nm_field "$out" error)")" = "repo not initialized (run 'no-mistakes init' first)" ]; then
    heartbeat_unknown "repo has no gate"
    return 1
  fi
  if [ "$rc" -ne 0 ]; then
    heartbeat_note_failure "task $id no-mistakes status exit $rc"
    heartbeat_unknown "no-mistakes status read failed"
    return 1
  fi
  if [ -z "$branch" ]; then
    heartbeat_unknown "task records no branch"
    return 1
  fi
  if [ -n "$branch_problem" ]; then
    heartbeat_unknown "$branch_problem"
    return 1
  fi
  if [ "$(fm_nm_strip_quotes "$(fm_nm_field "$out" current_branch)")" = "$branch" ] \
    && [ "$(fm_nm_strip_quotes "$(fm_nm_field "$out" runs_on_current_branch)")" = 0 ]; then
    printf 'null\n'
    return 1
  fi
  overview=$(fm_nm_run_checked "$wt" "$FM_HEARTBEAT_NM_TIMEOUT" axi </dev/null) || rc=$?
  if [ "$rc" -ne 0 ]; then
    heartbeat_note_failure "task $id no-mistakes overview exit $rc"
    heartbeat_unknown "no-mistakes overview read failed"
    return 1
  fi
  choice=$(fm_nm_select_run "$branch" "$overview" "$wt" "$FM_HEARTBEAT_NM_TIMEOUT")
  case "$choice" in
    absent)
      printf 'null\n'
      return 1
      ;;
    selected\|*)
      run_id=${choice#selected|}
      run_id=${run_id%%|*}
      ;;
    *)
      heartbeat_note_failure "task $id no-mistakes run selection: ${choice#*|}"
      heartbeat_unknown "no-mistakes run selection: ${choice#*|}"
      return 1
      ;;
  esac
  printf '%s\n' "$run_id"
}

heartbeat_task_row_into() {  # <out-var> <x1f-extracted-task-fields-line> [batched]
  local __htr_out_var=$1
  local wt_branch wt_branch_rc branch_problem
  local task_fields=$2 is_batched=${3:-0} id wt branch backend target exists remote harness spawn_gen kind snapshot_run='' transcript=
  local terminal_json stage_json pr_head_json open_decisions_json
  local _b_tr_status='' _b_tr_path='' _b_tr_mtime='' _b_tr_ts='' _b_tr_ep='' _b_tr_tok=''
  local _b_hash_m='' _b_inbox='' _b_git_br='' _b_git_rc='' _b_git_sha='' _b_push_ref='' _b_push_sha=''
  local _b_pane_file='' _b_pane_cy='' _b_pane_tty='' _b_pane_cmd='' _b_pane_pct='' _b_pane_to='' _b_end=''
  local transcript_rc=0 ambiguous_transcript='' no_worktree='no worktree'
  local turn_json='' context_json='' output_json=''
  local pane_backend='' pane_target='' pane_label=''
  local session='' composer=unknown last_commit='' last_push='' nm_json='' sha='' tbase='' br_json=''
  local _tt_metrics='' _tt_ts='' _tt_epoch='' _tt_tok='' _tt_preloaded=''
  local _htr_j1='' _htr_j2='' _htr_id_j='' _htr_comp_j=''
  if [ "$is_batched" = 1 ]; then
    IFS=$'\x1f' read -r id wt branch backend target exists remote harness spawn_gen kind snapshot_run terminal_json stage_json pr_head_json open_decisions_json \
      _b_tr_status _b_tr_path _b_tr_mtime _b_tr_ts _b_tr_ep _b_tr_tok \
      _b_hash_m _b_inbox _b_git_br _b_git_rc _b_git_sha _b_push_ref _b_push_sha \
      _b_pane_file _b_pane_cy _b_pane_tty _b_pane_cmd _b_pane_pct _b_pane_to _b_end <<< "$task_fields"
  else
    IFS=$'\x1f' read -r id wt branch backend target exists remote harness spawn_gen kind snapshot_run terminal_json stage_json pr_head_json open_decisions_json <<< "$task_fields"
  fi
  [ -n "$id" ] || return 1
  if [ -n "$remote" ]; then
    wt=
    no_worktree='worktree is on remote host'
  fi
  local transcript_info='' transcript_mtime='' hash_pre_flag=''
  if [ "$is_batched" = 1 ]; then
    hash_pre_flag=preloaded
    if [ "$_b_tr_status" = ambiguous ]; then
      ambiguous_transcript='ambiguous transcript'
      transcript=
    elif [ "$_b_tr_status" = ok ] && [ -n "$_b_tr_path" ]; then
      transcript=$_b_tr_path
      transcript_mtime=$_b_tr_mtime
    fi
  elif [ "$harness" = claude ] && [ -n "$wt" ]; then
    transcript_info=$(heartbeat_local_read "task $id transcript" heartbeat_worktree_transcript_info "$wt" "$spawn_gen") || transcript_rc=$?
    if [ "$transcript_rc" -eq 2 ]; then
      ambiguous_transcript='ambiguous transcript'
      transcript=
    elif [ "$transcript_rc" -eq 0 ] && [ -n "$transcript_info" ]; then
      transcript_mtime=${transcript_info%%$'\t'*}
      transcript=${transcript_info#*$'\t'}
    fi
  fi
  if [ -n "$ambiguous_transcript" ]; then
    heartbeat_unknown_into session "$ambiguous_transcript"
    turn_json=$session
    heartbeat_last_output_json_into output_json "$target" "" "$spawn_gen" "$kind" "$ambiguous_transcript" "" "$hash_pre_flag" "$_b_hash_m"
  elif [ -n "$transcript" ]; then
    tbase=${transcript##*/}
    heartbeat_json_str_into _htr_j1 "${tbase%.jsonl}"
    session="{\"id\":$_htr_j1}"
    if [ "$is_batched" = 1 ]; then
      heartbeat_turn_json_from_metrics_into turn_json "$_b_tr_ts" "$_b_tr_ep"
      _tt_tok=$_b_tr_tok
      _tt_preloaded=preloaded
    elif _tt_metrics=$(heartbeat_local_read "task $id last turn" heartbeat_transcript_metrics "$transcript"); then
      IFS=$'\x1f' read -r _tt_ts _tt_epoch _tt_tok <<< "$_tt_metrics"
      heartbeat_turn_json_from_metrics_into turn_json "$_tt_ts" "$_tt_epoch"
      _tt_preloaded=preloaded
    else
      turn_json='{"unknown":true,"reason":"transcript had no readable turn boundary"}'
    fi
    heartbeat_last_output_json_into output_json "$target" "$transcript" "$spawn_gen" "$kind" "" "$transcript_mtime" "$hash_pre_flag" "$_b_hash_m"
  else
    session='{"unknown":true,"reason":"no readable session for this harness and worktree"}'
    turn_json='{"unknown":true,"reason":"no transcript found"}'
    heartbeat_last_output_json_into output_json "$target" "$transcript" "$spawn_gen" "$kind" "" "" "$hash_pre_flag" "$_b_hash_m"
  fi
  local pane_pair='' pane_percent='' pane_preloaded='' _ignored_pane=''
  if [ "$exists" = true ] && [ -z "$remote" ] && [ -n "$backend" ] && [ -n "$target" ]; then
    if [ "$backend" = tmux ]; then
      if [ "$is_batched" = 1 ] && [ "$_b_pane_to" = 1 ]; then
        heartbeat_note_failure "task $id composer timed out after ${FM_HEARTBEAT_READ_TIMEOUT}s"
        composer=unknown
        pane_percent=''
        pane_preloaded=preloaded
      elif [ "$is_batched" = 1 ] && [ -n "$_b_pane_file" ] && [ -r "$_b_pane_file" ]; then
        FM_TMUX_PRELOADED_TARGET="$target" \
        FM_TMUX_PRELOADED_PANE_FILE="$_b_pane_file" \
        FM_TMUX_PRELOADED_CURSOR_Y="$_b_pane_cy" \
        FM_TMUX_PRELOADED_TTY="$_b_pane_tty" \
        FM_TMUX_PRELOADED_CMD="$_b_pane_cmd" \
        fm_tmux_composer_state_into composer _ignored_pane "$target"
        composer=${composer:-unknown}
        pane_percent=$_b_pane_pct
        pane_preloaded=preloaded
      elif pane_pair=$(heartbeat_read "task $id composer" heartbeat_tmux_composer_and_context "$target" "fm-$id"); then
        composer=${pane_pair%%$'\t'*}
        pane_percent=${pane_pair#*$'\t'}
        pane_preloaded=preloaded
      else
        composer=unknown
      fi
    else
      composer=$(heartbeat_read "task $id composer" fm_backend_composer_state "$backend" "$target" "fm-$id") || composer=unknown
      pane_backend=$backend
      pane_target=$target
      pane_label=fm-$id
    fi
  fi
  if [ "$pane_preloaded" = preloaded ]; then
    heartbeat_context_json_into context_json "task $id" "$transcript" "" "" "" preloaded "$pane_percent" "$_tt_preloaded" "$_tt_tok"
  else
    heartbeat_context_json_into context_json "task $id" "$transcript" "$pane_backend" "$pane_target" "$pane_label" "" "" "$_tt_preloaded" "$_tt_tok"
  fi
  if [ -n "$ambiguous_transcript" ]; then
    context_json=$(printf '%s' "$context_json" | jq --arg reason "$ambiguous_transcript" '.used_tokens = {unknown:true,reason:$reason}')
  fi
  if [ -n "$wt" ] && [ -d "$wt" ]; then
    wt_branch_rc=0
    branch_problem=
    if [ "$is_batched" = 1 ]; then
      wt_branch=$_b_git_br
      case "$_b_git_rc" in ''|*[!0-9]*) wt_branch_rc=1 ;; *) wt_branch_rc=$_b_git_rc ;; esac
      sha=$_b_git_sha
    else
      wt_branch=$(heartbeat_local_read "task $id worktree branch" git -C "$wt" symbolic-ref --quiet --short HEAD) || wt_branch_rc=$?
      sha=$(heartbeat_local_read "task $id HEAD" git -C "$wt" rev-parse --verify HEAD) || sha=
    fi
    case "$wt_branch_rc" in
      0)
        if [ -n "$branch" ] && [ "$wt_branch" != "$branch" ]; then
          branch_problem="worktree is on branch $wt_branch; task records $branch"
        fi
        ;;
      1) ;;
      *)
        fm_timed_out "$wt_branch_rc" || heartbeat_note_failure "task $id worktree branch unreadable"
        branch_problem="worktree branch unread"
        ;;
    esac
    if [ -n "$sha" ]; then
      if [ -n "$branch_problem" ]; then
        heartbeat_unknown_into br_json "$branch_problem"
      elif [ -z "$branch" ]; then
        br_json=null
      else
        heartbeat_json_str_into br_json "$branch"
      fi
      heartbeat_json_str_into _htr_j1 "$sha"
      last_commit="{\"sha\":$_htr_j1,\"branch\":$br_json}"
    else
      heartbeat_note_failure "task $id git HEAD unreadable"
      last_commit='{"unknown":true,"reason":"git HEAD unreadable"}'
    fi
    if [ -n "$branch_problem" ]; then
      heartbeat_unknown_into last_push "$branch_problem"
    elif [ "$is_batched" = 1 ]; then
      if [ -z "$branch" ]; then
        last_push='{"unknown":true,"reason":"branch unknown"}'
      elif [ -n "$_b_push_sha" ] && [ -n "$_b_push_ref" ]; then
        heartbeat_json_str_into _htr_j1 "$_b_push_sha"
        heartbeat_json_str_into _htr_j2 "$_b_push_ref"
        last_push="{\"sha\":$_htr_j1,\"ref\":$_htr_j2}"
      else
        last_push='{"unknown":true,"reason":"no local no-mistakes or origin ref for the branch"}'
      fi
    else
      last_push=$(heartbeat_last_push_json "$id" "$wt" "$branch")
    fi
    nm_json=$(heartbeat_no_mistakes_json "$id" "$wt" "$branch" "$branch_problem" "$snapshot_run" "$id" "$sha")
  else
    heartbeat_unknown_into last_commit "$no_worktree"
    last_push=$last_commit
    nm_json=$last_commit
  fi
  local inbox_json=''
  if [ "$is_batched" = 1 ]; then
    if [ "$_b_inbox" = UNKNOWN ] || [ -z "$_b_inbox" ]; then
      inbox_json='{"unknown":true,"reason":"no readable inbox directory"}'
    else
      inbox_json=$_b_inbox
    fi
  else
    inbox_json=$(heartbeat_inbox_unhandled "$id")
  fi
  heartbeat_json_str_into _htr_id_j "$id"
  heartbeat_json_str_into _htr_comp_j "${composer:-unknown}"
  printf -v "$__htr_out_var" '{"id":%s,"terminal":%s,"session":%s,"last_turn":%s,"composer_state":%s,"context_left":%s,"stage":%s,"last_commit":%s,"last_push":%s,"pr_head":%s,"no_mistakes_run":%s,"last_output_time":%s,"open_asks":{"decisions":%s,"inbox_unhandled":%s}}' \
    "$_htr_id_j" "$terminal_json" "$session" "$turn_json" \
    "$_htr_comp_j" "$context_json" "$stage_json" \
    "$last_commit" "$last_push" "$pr_head_json" "$nm_json" "$output_json" \
    "$open_decisions_json" "$inbox_json"
}

heartbeat_task_row() {  # <x1f-extracted-task-fields-line> [batched]
  local __htr_out=''
  heartbeat_task_row_into __htr_out "$@" || return 1
  printf '%s\n' "$__htr_out"
}

heartbeat_preload_nm_batch() {
  local batch_in='' id wt branch _b _t _e remote _rest db_path fields_file="$HEARTBEAT_WORK/task-fields"
  HEARTBEAT_NM_BATCH_DIR=""
  [ "${FM_CREW_STATE_NO_SNAPSHOT:-0}" != 1 ] || return 0
  fm_nm_snapshot_ttl_positive || return 0
  [ -r "${FM_NM_SNAPSHOT_PY:-}" ] || return 0
  [ ! -f "$CONFIG/nm-home-resolver" ] || return 0
  if [ -n "${HEARTBEAT_BATCH_DIR:-}" ] && [ -f "$HEARTBEAT_BATCH_DIR/tasks.tsv" ]; then
    fields_file="$HEARTBEAT_BATCH_DIR/tasks.tsv"
  fi
  [ -f "$fields_file" ] || return 0
  HEARTBEAT_NM_BATCH_DIR="$HEARTBEAT_WORK/nm-batch"
  while IFS=$'\x1f' read -r id wt branch _b _t _e remote _rest; do
    [ "$SECONDS" -lt "$FM_HEARTBEAT_DEADLINE" ] || return 0
    if [ -n "$id" ] && [ -z "$remote" ] && [ -n "$wt" ] && [ -d "$wt" ] && [ -n "$branch" ]; then
      if [ -f "$HEARTBEAT_NM_BATCH_DIR/$id.ok" ]; then
        continue
      fi
      db_path=$(fm_nm_state_db "$wt")
      if [ -f "$db_path" ] && [ -r "$db_path" ]; then
        batch_in="${batch_in}${id}	${wt}	${branch}	${db_path}	50
"
      fi
    fi
  done < "$fields_file"
  [ -n "$batch_in" ] || return 0
  fm_nm_snapshot_preload_batch "$FM_HEARTBEAT_NM_TIMEOUT" "$STATE" "$HEARTBEAT_NM_BATCH_DIR" <<< "$batch_in"
}

heartbeat_collect_tasks() {
  local line row use_batch=0 fields_file="$HEARTBEAT_WORK/task-fields"
  if [ -n "${HEARTBEAT_BATCH_DIR:-}" ] && [ -f "$HEARTBEAT_BATCH_DIR/tasks.tsv" ]; then
    use_batch=1
    fields_file="$HEARTBEAT_BATCH_DIR/tasks.tsv"
    [ ! -f "$HEARTBEAT_BATCH_DIR/git-heads.tsv" ] || FM_GIT_PRELOAD_FILE="$HEARTBEAT_BATCH_DIR/git-heads.tsv"
    fm_backend_source tmux >/dev/null 2>&1 || true
  else
    jq -r '
      def u(r): {unknown:true,reason:r};
      .tasks[]? | [
        (.id // ""),
        (.paths.worktree.path // ""),
        (.branch // ""),
        (.backend // ""),
        (.endpoint.target // ""),
        (if .endpoint.exists == null then "" else (.endpoint.exists | tostring) end),
        (.remote.host // ""),
        (.harness // ""),
        (.spawn_gen // ""),
        (.kind // ""),
        (if .current_state.source == "run-step" then
          ((.current_state.detail // "") | split(" · ")
            | if length > 1 and (last | startswith("pr=")) then .[:-1] else . end
            | last // "")
          | if test("^run: [0-9A-Za-z]+$") then sub("^run: "; "") else "" end
        else "" end),
        ({
          backend:(.backend // u("no backend recorded")),
          target:(.endpoint.target // u("no endpoint recorded")),
          exists:(if (.endpoint.exists | type) == "boolean" then .endpoint.exists else u("endpoint not read") end)
        } | tojson),
        ({state:(.current_state.state // "unknown"),source:(.current_state.source // "unknown"),detail:(.current_state.detail // null)} | tojson),
        ((.pr.head // (if .pr.url then u("PR head not recorded") else null end)) | tojson),
        ((.hints.open_decisions // u("open decisions not read")) | tojson)
      ] | map(gsub("[\r\n\t\u001f]"; " ")) | join("\u001f")
    ' "$SNAPSHOT_FILE" > "$fields_file" 2>/dev/null || return 0
  fi
  heartbeat_preload_nm_batch
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    if [ "$SECONDS" -ge "$FM_HEARTBEAT_DEADLINE" ]; then
      heartbeat_note_failure "deadline of ${FM_HEARTBEAT_DEADLINE}s hit before every task was read"
      return 0
    fi
    row=''
    if heartbeat_task_row_into row "$line" "$use_batch" </dev/null; then
      printf '%s\n' "$row" >> "$HEARTBEAT_WORK/rows"
    else
      heartbeat_note_failure "a task row could not be assembled"
    fi
  done < "$fields_file"
}

# Rows the run did not finish come from the snapshot with every read unknown, so
# a stopped run still lists each task it was told about.
# One quota-axi read. A miss stays unknown and is not a heartbeat failure.
# The figure is weekly model allowance left. No trust-score owner exists.
heartbeat_parse_weekly_allowance() {
  local parsed
  parsed=$(jq -c '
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

heartbeat_weekly_allowance() {
  local raw status=0
  raw=$(fm_run_timed "$FM_HEARTBEAT_QUOTA_TIMEOUT" quota-axi --json </dev/null 2>/dev/null) || status=$?
  if [ "$status" -ne 0 ] || [ -z "$raw" ]; then
    printf '{"unknown":true,"reason":"quota-axi could not be read"}\n'
    return 0
  fi
  printf '%s\n' "$raw" | heartbeat_parse_weekly_allowance
}

# Read-only ready-PR discovery across every registered repo (bin/fm-ready-pr-discovery.sh).
# A failure or timeout stays an explicit unknown, never a silent empty list.
heartbeat_ready_pr_discovery() {
  local out rc=0 bound
  bound=$(heartbeat_seconds "${FM_HEARTBEAT_DISCOVERY_TIMEOUT:-}" 60)
  # The inner budget stops discovery starting new repos or runs before the outer bound
  # fires, so a slow fleet yields partial results instead of no field at all.
  out=$(fm_run_timed "$bound" \
    env FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" \
    FM_PROJECTS_OVERRIDE="$PROJECTS" FM_READY_PR_NOW="$HEARTBEAT_EPOCH" \
    FM_READY_PR_TIMEOUT=$((bound - 5)) \
    FM_NM_PASS_SNAPSHOT_FILE="$(fm_nm_status_snapshot_path "$STATE")" \
    "$SCRIPT_DIR/fm-ready-pr-discovery.sh" --json </dev/null 2>/dev/null) || rc=$?
  local compact
  if [ "$rc" -ne 0 ] || [ -z "$out" ] \
    || ! compact=$(printf '%s' "$out" | jq -ce 'if .schema == "fm-ready-pr-discovery.v1" then . else error end' 2>/dev/null); then
    heartbeat_note_failure "ready-pr discovery unreadable"
    printf '{"unknown":true,"reason":"ready-pr discovery unreadable"}\n'
    return 0
  fi
  printf '%s\n' "$compact"
}

heartbeat_publish() {
  local snapshot_meta tmp=$HEARTBEAT_WORK/heartbeat.json weekly ready_pr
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
  ready_pr=$(heartbeat_ready_pr_discovery) || ready_pr='{"unknown":true,"reason":"ready-pr discovery unreadable"}'
  case "$ready_pr" in
    '{'*'}') ;;
    *) ready_pr='{"unknown":true,"reason":"ready-pr discovery unreadable"}' ;;
  esac
  local weekly_rc=1 weekly_raw=''
  if [ "${HEARTBEAT_STOPPED:-0}" -eq 0 ] && [ -n "${HEARTBEAT_WEEKLY_PID:-}" ]; then
    weekly_rc=0
    wait "$HEARTBEAT_WEEKLY_PID" 2>/dev/null || weekly_rc=$?
    HEARTBEAT_WEEKLY_PID=
    if [ "$weekly_rc" -eq 0 ] && [ -n "${HEARTBEAT_WEEKLY_FILE:-}" ] && [ -s "$HEARTBEAT_WEEKLY_FILE.raw" ]; then
      weekly_raw="$HEARTBEAT_WEEKLY_FILE.raw"
    fi
  elif [ "${HEARTBEAT_STOPPED:-0}" -eq 0 ]; then
    weekly_raw="$HEARTBEAT_WORK/weekly-sync.raw"
    if ! fm_run_timed "$FM_HEARTBEAT_QUOTA_TIMEOUT" quota-axi --json </dev/null >"$weekly_raw" 2>/dev/null; then
      weekly_raw=''
    fi
  fi
  if [ -r "$SCRIPT_DIR/fm-cpu-helper.py" ] && command -v python3 >/dev/null 2>&1; then
    printf '%s\n' "$PRIMARY_JSON" > "$HEARTBEAT_WORK/primary.json"
    printf '%s\n' "$ready_pr" > "$HEARTBEAT_WORK/ready_pr.json"
    local _pub_stopped=false
    [ "${HEARTBEAT_STOPPED:-0}" -eq 0 ] || _pub_stopped=true
    local _pj_gen='' _pj_home='' _pj_sf='' _pj_sfail='' _pj_pf='' _pj_rf='' _pj_rpf='' _pj_wf='' _pj_ff='' _pj_lp=''
    heartbeat_json_str_into _pj_gen "$HEARTBEAT_NOW"
    heartbeat_json_str_into _pj_home "$FM_HOME"
    heartbeat_json_str_into _pj_sf "$SNAPSHOT_FILE"
    heartbeat_json_str_into _pj_sfail "${HEARTBEAT_SNAPSHOT_FAILURE:-snapshot not read}"
    heartbeat_json_str_into _pj_pf "$HEARTBEAT_WORK/primary.json"
    heartbeat_json_str_into _pj_rf "$HEARTBEAT_WORK/rows"
    heartbeat_json_str_into _pj_rpf "$HEARTBEAT_WORK/ready_pr.json"
    heartbeat_json_str_into _pj_wf "$weekly_raw"
    heartbeat_json_str_into _pj_ff "$HEARTBEAT_WORK/failures"
    heartbeat_json_str_into _pj_lp "$LEDGER"
    printf '{"generated":%s,"generated_epoch":%d,"fm_home":%s,"stale_after_secs":%s,"throttled":%s,"snapshot_ok":%s,"snapshot_file":%s,"snapshot_failure":%s,"primary_file":%s,"rows_file":%s,"ready_pr_file":%s,"weekly_raw_file":%s,"stopped":%s,"failures_file":%s,"ledger_path":%s}\n' \
      "$_pj_gen" "$HEARTBEAT_EPOCH" "$_pj_home" "$stale_after" "$throttled" \
      "$SNAPSHOT_OK" "$_pj_sf" "$_pj_sfail" "$_pj_pf" "$_pj_rf" "$_pj_rpf" \
      "$_pj_wf" "$_pub_stopped" "$_pj_ff" "$_pj_lp" > "$HEARTBEAT_WORK/publish-cfg.json"
    if python3 "$SCRIPT_DIR/fm-cpu-helper.py" heartbeat-publish "$HEARTBEAT_WORK/publish-cfg.json" 2>/dev/null; then
      return 0
    fi
  fi
  if [ -n "$weekly_raw" ] && [ -s "$weekly_raw" ]; then
    weekly=$(heartbeat_parse_weekly_allowance < "$weekly_raw") || weekly='{"unknown":true,"reason":"quota-axi could not be read"}'
  else
    weekly='{"unknown":true,"reason":"quota-axi could not be read"}'
  fi
  case "$weekly" in
    '{'*'}') ;;
    *) weekly='{"unknown":true,"reason":"quota-axi could not be read"}' ;;
  esac
  if [ "$SNAPSHOT_OK" = true ]; then
    snapshot_meta=$(jq -c '{ok:true,schema:.schema,generated:(.generated // null),failure:null}' "$SNAPSHOT_FILE")
    jq -s --slurpfile snapshot "$SNAPSHOT_FILE" '
      def u: {unknown:true,reason:"heartbeat stopped before this task was read"};
      . as $rows | ($rows | map(.id)) as $seen
      | ($snapshot[0].tasks // [])
      | map(select(.id as $id | $seen | index($id) | not)
        | {id:.id,terminal:u,session:u,last_turn:u,composer_state:"unknown",context_left:u,
           stage:{state:(.current_state.state // "unknown"),source:(.current_state.source // "unknown"),detail:(.current_state.detail // null)},
           last_commit:u,last_push:u,pr_head:u,no_mistakes_run:u,last_output_time:u,
           open_asks:{decisions:u,inbox_unhandled:u}})
      | ($rows + .) | sort_by(.id)
    ' "$HEARTBEAT_WORK/rows" > "$HEARTBEAT_WORK/tasks" 2>/dev/null || printf '[]\n' > "$HEARTBEAT_WORK/tasks"
  else
    snapshot_meta=$(jq -n --arg reason "${HEARTBEAT_SNAPSHOT_FAILURE:-snapshot not read}" \
      '{ok:false,schema:null,generated:null,failure:{reason:$reason}}')
    printf '[]\n' > "$HEARTBEAT_WORK/tasks"
  fi
  # The publication stamp: the health verdict measures age from here, while
  # generated stays the observation time.
  published=$(date +%s)
  if jq -n \
    --arg generated "$HEARTBEAT_NOW" \
    --argjson generated_epoch "$HEARTBEAT_EPOCH" \
    --arg fm_home "$FM_HOME" \
    --argjson stale_after "$stale_after" \
    --argjson published_epoch "$published" \
    --argjson throttled "$throttled" \
    --argjson snapshot "$snapshot_meta" \
    --argjson primary "$PRIMARY_JSON" \
    --argjson weekly "$weekly" \
    --argjson ready_pr "$ready_pr" \
    --slurpfile tasks "$HEARTBEAT_WORK/tasks" \
    --rawfile failures "$HEARTBEAT_WORK/failures" \
    '($failures | split("\n") | map(select(. != ""))) as $f
    | {schema:"fm-heartbeat.v1",generated:$generated,generated_epoch:$generated_epoch,
       published_epoch:$published_epoch,fm_home:$fm_home,stale_after_secs:$stale_after,throttled:$throttled,
       snapshot:$snapshot,primary:$primary,tasks:$tasks[0],weekly_allowance:$weekly,ready_pr_discovery:$ready_pr,
       failure:(if ($f | length) == 0 then null else {reason:($f[:10] | join("; ")),count:($f | length)} end)}' > "$tmp" \
    && chmod 600 "$tmp" \
    && mv -f "$tmp" "$LEDGER"; then
    return 0
  fi
  echo "fm-heartbeat: could not write $LEDGER" >&2
}

# shellcheck disable=SC2329 # Registered by the signal trap below.
heartbeat_stop_weekly() {
  if [ -n "${HEARTBEAT_WEEKLY_PID:-}" ]; then
    kill "$HEARTBEAT_WEEKLY_PID" 2>/dev/null || true
    wait "$HEARTBEAT_WEEKLY_PID" 2>/dev/null || true
    HEARTBEAT_WEEKLY_PID=
  fi
}

# shellcheck disable=SC2329 # Registered by the signal trap below.
heartbeat_on_signal() {
  trap '' TERM INT HUP
  HEARTBEAT_STOPPED=1
  heartbeat_stop_weekly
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
HEARTBEAT_WEEKLY_PID=
HEARTBEAT_WEEKLY_FILE=$HEARTBEAT_WORK/weekly.json
HEARTBEAT_STOPPED=0
trap 'heartbeat_stop_weekly; rm -rf "$HEARTBEAT_WORK"; fm_lock_release "$HEARTBEAT_LOCK"' EXIT
: > "$HEARTBEAT_WORK/failures"
: > "$HEARTBEAT_WORK/rows"
# One no-mistakes daemon answer for the whole run: the snapshot's crew-state
# children and every task row share it (fm_nm_daemon_answer_shared).
HEARTBEAT_NM_DAEMON=$HEARTBEAT_WORK/nm-daemon-answer
: > "$HEARTBEAT_NM_DAEMON"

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
  if jq -e '.schema == "fm-fleet-snapshot.v1"' "$SNAPSHOT_FILE" >/dev/null 2>&1; then
    SNAPSHOT_OK=true
  else
    HEARTBEAT_SNAPSHOT_FAILURE='snapshot returned malformed JSON'
  fi
fi
[ "$SNAPSHOT_OK" = true ] || heartbeat_note_failure "snapshot: ${HEARTBEAT_SNAPSHOT_FAILURE:-read failed}"

# Overlap quota-axi --json (low CPU, network wall latency, zero no-mistakes
# interaction) with primary, task collection, and ready-pr discovery, after
# fleet-snapshot's parallel fan-out finishes to avoid CPU contention.
# Exec fm_exec_timed directly in the backgrounded subshell (or trap
# fm_cancel_bash_timeout under the bash fallback) so heartbeat_stop_weekly
# forwards TERM/INT/HUP cleanly across Bash 3.2, perl, external timeout, and
# bash fallback mechanisms with no orphan quota-axi children.
if [ "${FM_TIMEOUT_MECHANISM_OVERRIDE:-}" != bash ] \
  && { command -v perl >/dev/null 2>&1 || fm_external_timeout_path >/dev/null 2>&1; }; then
  (
    fm_exec_timed "$FM_HEARTBEAT_QUOTA_TIMEOUT" 1 quota-axi --json
  ) > "$HEARTBEAT_WEEKLY_FILE.raw" 2>/dev/null </dev/null &
else
  (
    trap 'fm_cancel_bash_timeout; exit 143' TERM INT HUP
    fm_run_timed "$FM_HEARTBEAT_QUOTA_TIMEOUT" quota-axi --json
  ) > "$HEARTBEAT_WEEKLY_FILE.raw" 2>/dev/null </dev/null &
fi
HEARTBEAT_WEEKLY_PID=$!

HEARTBEAT_PRIMARY_SESSION_ID=$(fm_session_lock_recorded_session_id "$STATE" 2>/dev/null || true)
HEARTBEAT_BATCH_DIR=
if [ -r "$SCRIPT_DIR/fm-cpu-helper.py" ] && command -v python3 >/dev/null 2>&1; then
  _bj_cd='' _bj_st='' _bj_sid='' _bj_sf=''
  heartbeat_json_str_into _bj_cd "${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
  heartbeat_json_str_into _bj_st "$STATE"
  heartbeat_json_str_into _bj_sid "$HEARTBEAT_PRIMARY_SESSION_ID"
  heartbeat_json_str_into _bj_sf "$SNAPSHOT_FILE"
  printf '{"claude_dir":%s,"state":%s,"read_timeout":%d,"primary_session_id":%s,"snapshot_ok":%s,"snapshot_file":%s}\n' \
    "$_bj_cd" "$_bj_st" "$FM_HEARTBEAT_READ_TIMEOUT" "$_bj_sid" "$SNAPSHOT_OK" "$_bj_sf" > "$HEARTBEAT_WORK/hb-batch-cfg.json"
  if python3 "$SCRIPT_DIR/fm-cpu-helper.py" heartbeat-batch "$HEARTBEAT_WORK/hb-batch-cfg.json" "$HEARTBEAT_WORK/hb-batch" 2>/dev/null \
    && [ -f "$HEARTBEAT_WORK/hb-batch/primary.tsv" ]; then
    HEARTBEAT_BATCH_DIR="$HEARTBEAT_WORK/hb-batch"
  fi
fi

if primary=$(heartbeat_primary_json); then
  PRIMARY_JSON=$primary
else
  heartbeat_note_failure "primary session row could not be assembled"
fi
[ "$SNAPSHOT_OK" != true ] || heartbeat_collect_tasks

trap '' TERM INT HUP
heartbeat_publish
exit 0
