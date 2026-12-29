#!/usr/bin/env bash
# fm-fleet-snapshot.sh - structured fleet snapshot with observational caching.
#
# Output contract: `--json` prints one object with schema
# `fm-fleet-snapshot.v1`.
# The command does not acquire the session lock, drain wakes, arm watchers,
# mutate backlog state, or write reports. Its default ledger collector may
# atomically refresh parent-side cached copies of remote home summaries under
# state/secondmate-summary-cache, and its open-decision fold advances each
# task's persisted open-decisions cursor (fm-classify-lib.sh's
# status_open_decisions_incremental owns that file); those cached copies, the
# home-local observation lock/results, the per-task observation cache below, and
# the open-decisions cursor are its fleet-state writes. Run reads can also
# populate the status cache described in bin/fm-nm-run-lib.sh.
# Concurrent equivalent readers share the complete observation produced while
# they waited. Independent later calls compose a new snapshot. See "Per-task
# observation reuse" below for current_state and endpoint freshness. Worker-observing
# modes share one per-home collector lock, so heartbeat and summary readers
# cannot multiply per-task probes. Contribution-only inventory uses a separate
# flight and never waits for worker probes. Missing state stays observational,
# and when the state directory cannot hold or reclaim the lock (unwritable or
# full), a reader collects for itself without sharing.
# FM_SNAPSHOT_FLIGHT_WAIT, when a positive integer, bounds in seconds how long a
# reader waits for another pass to free the collector lock. A reader that
# neither shares a finished pass nor takes the lock by then exits 75 without
# output, so its caller can skip this cycle instead of counting a failure.
#
# Top-level fields:
#   schema: stable schema id.
#   generated: UTC observation time of the collected pass, shared by overlapping
#     equivalent readers without stamping old evidence as newly observed.
#   fm_home: resolved operational home.
#   session: {endpoint:{backend,target}} from state/.lock-session, the endpoint
#     recorded when the primary session took the lock.
#     Both fields stay "unknown" unless the sidecar is a regular file, its
#     worktree string equals this command's FM_HOME with one trailing slash
#     removed, and both tokens are non-empty and neither unknown nor illegal.
#     A refused sidecar is never replaced with a guessed pane.
#     That worktree comparison does not resolve symlinks.
#   roots: resolved root/config/data/state/projects directories.
#   backlog: {path,present,records[]} where records are ordered as written in
#     data/backlog.md and cover In flight, Queued, and Done.
#     Canonical tasks-axi rows are structured; free-form non-empty lines in
#     those sections are preserved as unstructured records.
#     Structured rows preserve captain-hold metadata such as hold_kind,
#     hold_reason, and hold_until when tasks-axi emits it. They also carry
#     normalized current_role, requires_child_metadata, blocked_by_ids,
#     unresolved_blocker_ids, captain_actionable, hold_set, hold_age_days,
#     and hold_bucket fields.
#     Repeated blocker tokens remain ordered; a blocker resolves only when its
#     structured record is Done, and missing ids stay open.
#     There is no separate decision type: any captain-held task is the same
#     primitive, whatever kind its row carries.
#     hold_bucket is the single classification for every captain hold, decided
#     only from structured fields - state, hold_kind, hold_until,
#     unresolved_blocker_ids, and the machine-written hold-set timestamp. No
#     hold reason or body prose is ever matched. The buckets are total and
#     mutually exclusive, so every captain hold lands in exactly one and none
#     can fall through: "blocked" when any blocker is unresolved, else "dated"
#     when hold_until is still in the future, else "aged" when an undated hold
#     is at least FM_SNAPSHOT_UNDATED_HOLD_AGE_DAYS old (default 14; legacy
#     unstamped holds fall back to `since`), else "live". A non-captain or Done
#     row carries null.
#     captain_actionable means "waiting on the captain now" and is exactly
#     hold_bucket == "live".
#     hold_age_days is the hold's age when computable, else null.
#     Aging is a projection safety net only: the durable deferral remains
#     re-holding with --until.
#     Renderers keep every non-live bucket out of the default Captain's Call,
#     project it as a Charted Next gate stating why, and disclose it in
#     omitted[]; --all-decisions reveals every captain hold available within the
#     bounded snapshot.
#   tasks[]: one row per task metadata record captured at snapshot start, sorted
#     by id. A record removed before capture is omitted. A dangling metadata
#     symlink leaves the inventory uncertain, so all three modes report the
#     path on stderr and fail. Home summaries require regular files and
#     reject symlinks for metadata and any status logs.
#     If a task changes generation during observation, its captured metadata remains
#     but mutable current-state, status, report, and endpoint evidence is discarded
#     rather than attributed to the replacement generation.
#     Local current_state is parsed from bin/fm-crew-state.sh <id> and preserves
#     state, source, detail, and raw line separately. Remote secondmate rows use
#     an explicit unknown value because their endpoint liveness belongs to
#     supervision rather than this snapshot path.
#     paths.status_log.last_event is historical wake-event data only, never
#     current state. age_seconds is null when the emission time is unknown;
#     fm-classify-lib.sh owns the optional emission-time field, and only the
#     age derived from it is published here. A future event time leaves that age
#     unknown rather than clamped to zero.
#     hints.open_decisions is the keyed open-decision set of the captured log,
#     folded once per task by snapshot_capture_open_decisions (byte for byte
#     fm-classify-lib.sh's authoritative status_open_decisions result), shared
#     with that task's crew-state read, and reconciled against current_state;
#     hints.pending_decision and hints.blocked_event are booleans derived from
#     that set.
#     endpoint.exists is the cheap local backend endpoint-presence read,
#     bounded by FM_SNAPSHOT_ENDPOINT_TIMEOUT (default 2 seconds); a probe
#     that hits the bound reports exists null (unknown), never a stall.
#     endpoint.agent_alive is populated for local secondmates only, where it is
#     useful return-channel supervision data; remote secondmates use "unknown"
#     without a probe, and other tasks use "not_checked".
#   scout_reports[]: present data/<id>/report.md pointers.
#   main_inventory: {valid,reason,orphan_in_flight[],unstructured_current_count} -
#     main-home current-inventory checks shared with secondmate_home_summary_json
#     (orphan structured in-flight ids with no state/<id>.meta, and unstructured
#     current backlog rows). Does not invent live tasks; meta remains truth for
#     workers. Bearings maps failures into omitted[] disclosure (and a Charted
#     Next gate line) rather than silent empty Underway.
#   secondmate_current: {records[],total,shown,truncated} - bounded current summaries
#     for registered secondmates, selected from validated structured state inside
#     each home with explicit provenance, freshness, endpoint evidence, and unknown
#     failure reasons. Parent status and bounded terminal evidence are historical,
#     untrusted supplements only and never override readable structured-home facts.
#     parent_event carries age_seconds from the task's paths.status_log.last_event
#     above. An unreadable-home fallback reports freshness.age_seconds from the
#     observed status file's mtime instead: freshness is how fresh this snapshot's
#     own observation is, never when a worker emitted the event.
#     Each structured-home record carries active_children, decisions_open, holds,
#     queued, landed, endpoints, counts, and omitted. provenance.summary_source
#     distinguishes "local-ledger", "remote-ledger", and "remote-ledger-cache";
#     freshness is "cached" only for the cache source, and observed_at/age_seconds
#     come from the selected summary's generation. Every successfully sampled home also carries
#     reconcile_inventory independently of projection trust.
#     Actionable captain holds appear in decisions_open; every captain hold remains
#     in the bounded queued inventory with its structured classification metadata.
#     Generated captain-hold rows in decisions_open and queued carry the full
#     question for presentation; their overview summary, reason, title, and
#     hold_reason fields stay bounded.
#     Before that queued bound is applied, non-captain-actionable rows are selected
#     ahead of captain-actionable rows so separately projected live decisions cannot
#     crowd Charted-Next-eligible work out of the summary. Each group is ordered by
#     filed date newest first, with undated rows stable at the end.
#     Structured-home input must declare the current home-summary and hold-classifier
#     schemas; a live ledger or cached copy missing either declaration or declaring
#     an unsupported version is unavailable even when it contains no captain holds.
#     These schemas also accept v1 summaries from older producers.
#     Only --secondmate-home-summary filters stale local ship and scout records.
#     The age threshold in fm-classify-lib.sh makes a record a candidate.
#     A recorded PR, a PR handoff in the latest done note, or an open decision
#     or blocker keeps it visible. A named target requires a missing verdict.
#     A probe error or timeout does not count as absence. Ships also require
#     the status-absent verdict from fm-crew-state.sh. Metadata and status
#     must still match the capture before omission. Every read the filter
#     uses answers present, absent, or unknown; only a proven absent may
#     omit, and an unknown or failed read keeps the record visible (or
#     fails the summary when the record itself cannot be captured).
#     Skipped IDs still satisfy the in-flight metadata check but contribute
#     no endpoint rows. A positive integer counts.skipped_stale requires exactly
#     one matching stale_tasks count in omitted[]. Zero or a missing legacy
#     counter requires no such entry. Bearings discloses skips per home.
#     With any skips, an unmatched keyed parent event is inconclusive because
#     the summary cannot establish that the corresponding child was absent.
#   secondmate_landed: {records[],truncated[],unreadable[],partial[]} - the
#     compatibility landed-work roll-up derived from secondmate_current. Readable
#     structured homes are partial, not unreadable, when an unavailable child state
#     or a backlog-vs-metadata inventory mismatch makes their summary incomplete;
#     they retain independently trustworthy structured surfaces. An inventory
#     mismatch also keeps the home's own current classification, which only an
#     unavailable child state or an untrustworthy backlog collapses to unknown.
#     Which closed rows a home contributes is bin/fm-landed-lib.sh's rule, shared
#     with the bearings projection so one Recently Landed section has one owner.
#   contributions: cached owned-contribution coverage; fm-contributions.sh owns it.
#   secondmate_guidance: return-channel action note for renderers and bearings.
#
# --contribution-input prints only the canonical backlog/tasks ownership pair,
# without worker observations or cross-home collection, for the home-local poll.
# Compatibility: JSON is the primary machine-readable surface.
# Human views must render this output instead of parsing state files again.
set -u

JSON_TRANSPORT_DIR=
cleanup_json_files() {
  [ -n "$JSON_TRANSPORT_DIR" ] || return 0
  rm -rf -- "$JSON_TRANSPORT_DIR"
}

_FS_DIR=${BASH_SOURCE[0]%/*}
[ "$_FS_DIR" != "${BASH_SOURCE[0]}" ] || _FS_DIR=.
case "$_FS_DIR" in
  /*)
    case "$_FS_DIR" in
      */.|*/..|*/./*|*/../*) SCRIPT_DIR="$(cd -- "$_FS_DIR" && pwd)" ;;
      *) SCRIPT_DIR=${_FS_DIR%/} ;;
    esac ;;
  *) SCRIPT_DIR="$(cd -- "$_FS_DIR" && pwd)" ;;
esac
unset _FS_DIR
FM_ROOT="${FM_ROOT_OVERRIDE:-${SCRIPT_DIR%/*}}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
PROJECTS="${FM_PROJECTS_OVERRIDE:-$FM_HOME/projects}"
BACKLOG="$DATA/backlog.md"
SNAPSHOT_NOW=${FM_SNAPSHOT_NOW:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}
SNAPSHOT_REUSE_CLOCK=$(date +%s)
if [ -n "${FM_SNAPSHOT_NOW_EPOCH:-}" ]; then
  SNAPSHOT_EPOCH=$FM_SNAPSHOT_NOW_EPOCH
else
  SNAPSHOT_EPOCH=$(date -u -j -f '%Y-%m-%dT%H:%M:%SZ' "$SNAPSHOT_NOW" +%s 2>/dev/null \
    || date -u -d "$SNAPSHOT_NOW" +%s 2>/dev/null \
    || date +%s)
fi
case "$SNAPSHOT_EPOCH" in ''|*[!0-9]*) SNAPSHOT_EPOCH=$(date +%s) ;; esac
# The observation date gates captain-hold deferral: a `hold-until` date still in
# the future keeps a captain hold out of captain_actionable until it is due
# (tasks-axi's own contract: the hold is inactive on and after that date).
SNAPSHOT_TODAY=${SNAPSHOT_NOW%%T*}
case "$SNAPSHOT_TODAY" in
  [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]) : ;;
  *) SNAPSHOT_TODAY=$(date -u +%Y-%m-%d) ;;
esac

# Cross-home bounds are explicit so one broken or unexpectedly large home cannot
# hang or explode the parent snapshot.
FM_SNAPSHOT_SECONDMATES=${FM_SNAPSHOT_SECONDMATES:-20}
FM_SNAPSHOT_CREW_STATE_TIMEOUT=${FM_SNAPSHOT_CREW_STATE_TIMEOUT:-10}
FM_SNAPSHOT_BUDGET=${FM_SNAPSHOT_BUDGET:-5}
FM_SNAPSHOT_CACHE_DIR=${FM_SNAPSHOT_CACHE_DIR:-$STATE/secondmate-summary-cache}
FM_SNAPSHOT_SECONDMATE_MAX_BYTES=${FM_SNAPSHOT_SECONDMATE_MAX_BYTES:-262144}
FM_SNAPSHOT_SECONDMATE_CHILDREN=${FM_SNAPSHOT_SECONDMATE_CHILDREN:-20}
FM_SNAPSHOT_SECONDMATE_QUEUED=${FM_SNAPSHOT_SECONDMATE_QUEUED:-20}
FM_SNAPSHOT_SECONDMATE_DECISIONS=${FM_SNAPSHOT_SECONDMATE_DECISIONS:-20}
FM_SNAPSHOT_ENDPOINT_TIMEOUT=${FM_SNAPSHOT_ENDPOINT_TIMEOUT:-2}
FM_SNAPSHOT_TERMINAL_LINES=${FM_SNAPSHOT_TERMINAL_LINES:-8}
FM_SNAPSHOT_TERMINAL_BYTES=${FM_SNAPSHOT_TERMINAL_BYTES:-4096}
FM_SNAPSHOT_TERMINAL_TIMEOUT=${FM_SNAPSHOT_TERMINAL_TIMEOUT:-2}
FM_SNAPSHOT_PARENT_ACTIVITY_LINES=${FM_SNAPSHOT_PARENT_ACTIVITY_LINES:-256}
FM_SNAPSHOT_PARENT_ACTIVITY_BYTES=${FM_SNAPSHOT_PARENT_ACTIVITY_BYTES:-65536}
FM_SNAPSHOT_PARENT_ACTIVITIES=${FM_SNAPSHOT_PARENT_ACTIVITIES:-20}
FM_SNAPSHOT_PARENT_ACTIVITY_TIMEOUT=${FM_SNAPSHOT_PARENT_ACTIVITY_TIMEOUT:-2}
FM_SNAPSHOT_REGISTRY_LINES=${FM_SNAPSHOT_REGISTRY_LINES:-256}
FM_SNAPSHOT_REGISTRY_BYTES=${FM_SNAPSHOT_REGISTRY_BYTES:-65536}
FM_SNAPSHOT_REGISTRY_RECORDS=${FM_SNAPSHOT_REGISTRY_RECORDS:-40}
FM_SNAPSHOT_REGISTRY_TIMEOUT=${FM_SNAPSHOT_REGISTRY_TIMEOUT:-2}
validate_positive_bound() {  # <name> <value>
  case "$2" in
    ''|*[!0-9]*|0)
      printf 'fm-fleet-snapshot: %s must be a positive integer\n' "$1" >&2
      exit 2
      ;;
  esac
}
case "$FM_SNAPSHOT_SECONDMATES" in
  ''|*[!0-9]*)
    echo "fm-fleet-snapshot: FM_SNAPSHOT_SECONDMATES must be a non-negative integer" >&2
    exit 2
    ;;
esac
validate_positive_bound FM_SNAPSHOT_CREW_STATE_TIMEOUT "$FM_SNAPSHOT_CREW_STATE_TIMEOUT"
[ -z "${FM_SNAPSHOT_LOCAL_READ_CONCURRENCY:-}" ] \
  || validate_positive_bound FM_SNAPSHOT_LOCAL_READ_CONCURRENCY "$FM_SNAPSHOT_LOCAL_READ_CONCURRENCY"
# Per-task observation reuse windows (see prefetch_task_observations): 0 turns
# reuse off, and the stale bound never sits below the fresh window.
FM_SNAPSHOT_REUSE_SECS=${FM_SNAPSHOT_REUSE_SECS:-30}
FM_SNAPSHOT_REUSE_MAX_SECS=${FM_SNAPSHOT_REUSE_MAX_SECS:-120}
case "$FM_SNAPSHOT_REUSE_SECS$FM_SNAPSHOT_REUSE_MAX_SECS" in
  *[!0-9]*)
    echo "fm-fleet-snapshot: FM_SNAPSHOT_REUSE_SECS and FM_SNAPSHOT_REUSE_MAX_SECS must be non-negative integers" >&2
    exit 2
    ;;
esac
FM_SNAPSHOT_REUSE_SECS=$((10#$FM_SNAPSHOT_REUSE_SECS))
FM_SNAPSHOT_REUSE_MAX_SECS=$((10#$FM_SNAPSHOT_REUSE_MAX_SECS))
[ "$FM_SNAPSHOT_REUSE_MAX_SECS" -ge "$FM_SNAPSHOT_REUSE_SECS" ] || FM_SNAPSHOT_REUSE_MAX_SECS=$FM_SNAPSHOT_REUSE_SECS
validate_positive_bound FM_SNAPSHOT_BUDGET "$FM_SNAPSHOT_BUDGET"
validate_positive_bound FM_SNAPSHOT_SECONDMATE_MAX_BYTES "$FM_SNAPSHOT_SECONDMATE_MAX_BYTES"
validate_positive_bound FM_SNAPSHOT_SECONDMATE_CHILDREN "$FM_SNAPSHOT_SECONDMATE_CHILDREN"
validate_positive_bound FM_SNAPSHOT_SECONDMATE_QUEUED "$FM_SNAPSHOT_SECONDMATE_QUEUED"
validate_positive_bound FM_SNAPSHOT_SECONDMATE_DECISIONS "$FM_SNAPSHOT_SECONDMATE_DECISIONS"
validate_positive_bound FM_SNAPSHOT_ENDPOINT_TIMEOUT "$FM_SNAPSHOT_ENDPOINT_TIMEOUT"
validate_positive_bound FM_SNAPSHOT_TERMINAL_LINES "$FM_SNAPSHOT_TERMINAL_LINES"
validate_positive_bound FM_SNAPSHOT_TERMINAL_BYTES "$FM_SNAPSHOT_TERMINAL_BYTES"
validate_positive_bound FM_SNAPSHOT_TERMINAL_TIMEOUT "$FM_SNAPSHOT_TERMINAL_TIMEOUT"
validate_positive_bound FM_SNAPSHOT_PARENT_ACTIVITY_LINES "$FM_SNAPSHOT_PARENT_ACTIVITY_LINES"
validate_positive_bound FM_SNAPSHOT_PARENT_ACTIVITY_BYTES "$FM_SNAPSHOT_PARENT_ACTIVITY_BYTES"
validate_positive_bound FM_SNAPSHOT_PARENT_ACTIVITIES "$FM_SNAPSHOT_PARENT_ACTIVITIES"
validate_positive_bound FM_SNAPSHOT_PARENT_ACTIVITY_TIMEOUT "$FM_SNAPSHOT_PARENT_ACTIVITY_TIMEOUT"
validate_positive_bound FM_SNAPSHOT_REGISTRY_LINES "$FM_SNAPSHOT_REGISTRY_LINES"
validate_positive_bound FM_SNAPSHOT_REGISTRY_BYTES "$FM_SNAPSHOT_REGISTRY_BYTES"
validate_positive_bound FM_SNAPSHOT_REGISTRY_RECORDS "$FM_SNAPSHOT_REGISTRY_RECORDS"
validate_positive_bound FM_SNAPSHOT_REGISTRY_TIMEOUT "$FM_SNAPSHOT_REGISTRY_TIMEOUT"
FM_SNAPSHOT_UNDATED_HOLD_AGE_DAYS=${FM_SNAPSHOT_UNDATED_HOLD_AGE_DAYS:-14}
case "$FM_SNAPSHOT_UNDATED_HOLD_AGE_DAYS" in
  ''|*[!0-9]*)
    echo "fm-fleet-snapshot: FM_SNAPSHOT_UNDATED_HOLD_AGE_DAYS must be a non-negative integer" >&2
    exit 2
    ;;
esac

# shellcheck source=bin/fm-backend.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-backend.sh"
# The classifier also loads fm_run_timed; reuse that bounded-execution owner.
# shellcheck source=bin/fm-classify-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR/fm-classify-lib.sh"
# shellcheck source=bin/fm-load-lib.sh
. "$SCRIPT_DIR/fm-load-lib.sh"

# Local read fan-out. An explicit FM_SNAPSHOT_LOCAL_READ_CONCURRENCY wins.
# Otherwise the default is the online CPU count (fm_load_cpus), never below 2,
# and 16 when that count is unreadable. Load average deliberately plays no part:
# a busy host still gets all its observations, only each pass, and the home's one
# detached refresh worker, never runs more of them at once than this. The
# resolved value lives outside
# the FM_SNAPSHOT_ namespace so it never splits the shared-observation view of
# overlapping readers.
if [ -n "${FM_SNAPSHOT_LOCAL_READ_CONCURRENCY:-}" ]; then
  SNAPSHOT_READ_CONCURRENCY=$FM_SNAPSHOT_LOCAL_READ_CONCURRENCY
else
  SNAPSHOT_READ_CONCURRENCY=$(fm_load_cpus 2>/dev/null) || SNAPSHOT_READ_CONCURRENCY=16
  [ "$SNAPSHOT_READ_CONCURRENCY" -ge 2 ] || SNAPSHOT_READ_CONCURRENCY=2
fi
# shellcheck source=bin/fm-merge-authority-lib.sh
. "$SCRIPT_DIR/fm-merge-authority-lib.sh"
# shellcheck source=bin/fm-nm-run-lib.sh
. "$SCRIPT_DIR/fm-nm-run-lib.sh"

usage() {
  cat <<'EOF'
usage: fm-fleet-snapshot.sh --json
       fm-fleet-snapshot.sh --secondmate-home-summary

Print a structured snapshot of the firstmate fleet.
JSON is the stable machine-readable output contract. Its only writes are
observational caches: the parent-side remote-summary cache under
FM_SNAPSHOT_CACHE_DIR, the home-local shared-observation lock and results that
overlapping equivalent readers share, the per-task observation cache under
state/.fleet-observation-cache, and the no-mistakes run status cache
(state/.nm-status-snapshot.json, or its per-user host-wide copy when one
database covers the read). It never writes backlog, status, or task records.

--contribution-input emits the canonical local backlog/tasks ownership pair only,
without worker observations or cross-home collection.

--secondmate-home-summary emits the bounded structured summary used after a
validated registered-home handoff. It is local-only, skips nested secondmate
aggregation, includes generated_epoch for freshness arithmetic, and marks
inventory contradictions or unavailable child state invalid.
It skips stale local child task records under bin/fm-classify-lib.sh's
FM_STALE_TASK_DAYS / fm_is_stale_task rule (endpoint dead or unknown, no
recorded PR, at least 3 days old; never kind=secondmate or remote tasks),
reports the skipped count in counts.skipped_stale, and discloses any non-zero
skip in omitted[] as {"surface":"stale_tasks","count":N}.
kind=secondmate meta records are not child inventory for unowned_current or
terminal_in_flight; they never have backlog rows.
Its invalidity object names the normalized failure kind and affected ids.
Actionable tasks-axi captain holds appear as decisions_open and stay visible in
queued with hold_reason, hold_kind, hold_until,
hold_bucket, hold_age_days, and plural blocker fields for downstream
projections. A captain hold is actionable only when every blocker is Done, any
hold-until date has arrived, and an undated hold remains below the aging threshold.
Cross-home collection uses FM_SNAPSHOT_SECONDMATES (default 20, 0 lifts the
count bound) and FM_SNAPSHOT_SECONDMATE_MAX_BYTES.
Every sampled remote home's state/home-summary.json is fetched concurrently
under one FM_SNAPSHOT_BUDGET (default 5 seconds), with a valid prior copy under
FM_SNAPSHOT_CACHE_DIR used when the live read fails, is invalid, or consumes the
budget. Every ledger and cached copy must declare the current hold-classifier
schema, even when it contains no captain holds; older summaries are rejected. A
home with neither a valid current ledger nor a valid current cached copy is
reported unreadable with the reason; collection never computes a summary in
that home.
Each local per-task current-state read is bounded by FM_SNAPSHOT_CREW_STATE_TIMEOUT
(default 10 seconds); a read that hits the bound reports state unknown. Local task
observations and task rows run concurrently, up to FM_SNAPSHOT_LOCAL_READ_CONCURRENCY
(default: the online CPU count, and at least 2), and a finished task frees
its slot at once. A local task whose metadata, status log, busy record and
generation (.busy-state, .busy-gen), turn-ended marker, recorded turn starts
(turn-start marker, steer records, and the inbox doorbell's .ring-state),
status classifier vocabulary, and FM_CREW_STATE_ settings are unchanged reuses
its last completed observation for FM_SNAPSHOT_REUSE_SECS (default 30; 0 turns
reuse off) and serves it while a detached refresh runs up to
FM_SNAPSHOT_REUSE_MAX_SECS (default 120). A ship task reuses only when its
branch and HEAD are unchanged and this pass's no-mistakes run batch for that
worktree is still valid and inside its capture window (FM_NM_SNAPSHOT_TTL) with
an unchanged run; otherwise it reads live. Reused rows keep the observed_at of
the pass that read them, and a row served past the fresh window is "stale".
FM_SNAPSHOT_STAGE_FD, when set,
names an open append descriptor that receives one stage-name and seconds-since-start
line per stage boundary.
Remote secondmate endpoint liveness is not probed by this command.
Each local per-task endpoint probe is bounded by FM_SNAPSHOT_ENDPOINT_TIMEOUT
(default 2 seconds); a probe that hits the bound reports endpoint unknown.
Terminal contradiction evidence uses
FM_SNAPSHOT_TERMINAL_LINES, FM_SNAPSHOT_TERMINAL_BYTES, and
FM_SNAPSHOT_TERMINAL_TIMEOUT and never becomes canonical current state.
Parent activity evidence uses FM_SNAPSHOT_PARENT_ACTIVITY_LINES,
FM_SNAPSHOT_PARENT_ACTIVITY_BYTES, FM_SNAPSHOT_PARENT_ACTIVITIES, and
FM_SNAPSHOT_PARENT_ACTIVITY_TIMEOUT, with truncation disclosed in the result.
The registered secondmate table uses FM_SNAPSHOT_REGISTRY_LINES,
FM_SNAPSHOT_REGISTRY_BYTES, FM_SNAPSHOT_REGISTRY_RECORDS, and
FM_SNAPSHOT_REGISTRY_TIMEOUT, with unavailability and truncation disclosed.
Every captain hold carries hold_bucket, decided only from structured fields and
never from hold reason or body prose: "blocked", "dated", "aged", or "live".
An undated hold ages once its hold-set timestamp is at least
FM_SNAPSHOT_UNDATED_HOLD_AGE_DAYS old (default 14; 0 ages every hold with a
non-negative computed age); legacy holds without a stamp fall back to their
since date, and re-holding with --until remains the durable deferral.
EOF
}

OUTPUT_MODE=json
case "${1:---json}" in
  --json) ;;
  --secondmate-home-summary) OUTPUT_MODE=secondmate-home-summary ;;
  --contribution-input) OUTPUT_MODE=contribution-input ;;
  -h|--help) usage; exit 0 ;;
  *) usage >&2; exit 2 ;;
esac

command -v jq >/dev/null 2>&1 || { echo "fm-fleet-snapshot: jq not found" >&2; exit 1; }

# Keep the public entrypoint single-flight, including callers outside a watcher.
# The collector itself owns the lock: there is no unlocked re-entry environment
# flag and no wrapper that can die while leaving an unowned collector running.
# Read header and body from one descriptor so publications cannot mix passes.
SNAPSHOT_FLIGHT_HELD=0
SNAPSHOT_FLIGHT_TMP=
snapshot_flight_finish() {  # <original-exit-status>
  local rc=$1 relay_rc=0
  [ "$SNAPSHOT_FLIGHT_HELD" -eq 1 ] || return "$rc"
  trap - EXIT
  # Only the relay owns the original stdout. A probe that detaches after
  # closing its standard streams cannot keep an extra capture descriptor alive.
  exec 1>/dev/null
  wait "$SNAPSHOT_FLIGHT_RELAY_PID" || relay_rc=$?
  # Relay status 3 means only the shared copy failed; the caller's output is
  # complete, so that pass is simply not shared.
  if [ "$relay_rc" -ne 0 ] && [ "$relay_rc" -ne 3 ] && [ "$rc" -lt 128 ]; then
    rc=1
  fi
  if [ "$rc" -lt 128 ] && [ "$relay_rc" -eq 0 ] && {
    printf '%s %s %s\n' "${SNAPSHOT_FLIGHT_TMP##*/}" "$SNAPSHOT_FLIGHT_VIEW" "$rc"
    cat "$SNAPSHOT_FLIGHT_TMP.body"
  } > "$SNAPSHOT_FLIGHT_TMP" 2>/dev/null && chmod 600 "$SNAPSHOT_FLIGHT_TMP" 2>/dev/null; then
    mv -f -- "$SNAPSHOT_FLIGHT_TMP" "$SNAPSHOT_FLIGHT_RESULT" 2>/dev/null || true
  fi
  rm -f -- "$SNAPSHOT_FLIGHT_TMP" "$SNAPSHOT_FLIGHT_TMP.body" "$SNAPSHOT_FLIGHT_TMP.pipe" 2>/dev/null || true
  fm_lock_release "$SNAPSHOT_FLIGHT_LOCK" 2>/dev/null || true
  exit "$rc"
}
# Copy stdin to the caller's stdout and to the shared body. A stdout failure
# exits 1; a failed body copy keeps relaying and exits 3.
snapshot_flight_relay() {  # <body-file>
  perl -e '
    my $keep = open(my $fh, ">", $ARGV[0]);
    my $buf;
    while (1) {
      my $n = sysread(STDIN, $buf, 65536);
      exit 1 unless defined $n;
      last unless $n;
      for (my $o = 0; $o < $n;) {
        my $w = syswrite(STDOUT, $buf, $n - $o, $o);
        exit 1 unless defined $w;
        $o += $w;
      }
      $keep = 0 if $keep && !print {$fh} $buf;
    }
    exit(($keep && close($fh)) ? 0 : 3);
  ' "$1"
}
# Set up the scratch body, pipe and relay. On failure nothing is redirected
# and no relay is left running.
snapshot_flight_start() {
  local redirected=1
  SNAPSHOT_FLIGHT_TMP=$(umask 077; mktemp "$STATE/.fleet-observation.XXXXXX" 2>/dev/null) || return 1
  (umask 077; set -o noclobber; : > "$SNAPSHOT_FLIGHT_TMP.body") 2>/dev/null || return 1
  mkfifo -m 600 "$SNAPSHOT_FLIGHT_TMP.pipe" 2>/dev/null || return 1
  # The temporary read/write opener makes startup nonblocking even if the
  # relay exits early. It is closed in both processes before any probes start.
  # A normal background relay can be waited for on stock macOS Bash 3.2 too.
  if [ "$snapshot_stage_fd" = 6 ]; then
    exec 7<> "$SNAPSHOT_FLIGHT_TMP.pipe" || return 1
    snapshot_flight_relay "$SNAPSHOT_FLIGHT_TMP.body" < "$SNAPSHOT_FLIGHT_TMP.pipe" 7>&- &
    SNAPSHOT_FLIGHT_RELAY_PID=$!
    exec > "$SNAPSHOT_FLIGHT_TMP.pipe" || redirected=0
    exec 7>&-
  else
    exec 6<> "$SNAPSHOT_FLIGHT_TMP.pipe" || return 1
    snapshot_flight_relay "$SNAPSHOT_FLIGHT_TMP.body" < "$SNAPSHOT_FLIGHT_TMP.pipe" 6>&- &
    SNAPSHOT_FLIGHT_RELAY_PID=$!
    exec > "$SNAPSHOT_FLIGHT_TMP.pipe" || redirected=0
    exec 6>&-
  fi
  [ "$redirected" -eq 1 ] && return 0
  wait "$SNAPSHOT_FLIGHT_RELAY_PID" || true
  return 1
}
if [ -d "$STATE" ]; then
  # shellcheck source=bin/fm-wake-lib.sh
  . "$SCRIPT_DIR/fm-wake-lib.sh"
  SNAPSHOT_FLIGHT_LOCK="$STATE/.fleet-observation.lock"
  if [ "$OUTPUT_MODE" = contribution-input ]; then
    SNAPSHOT_FLIGHT_LOCK="$STATE/.fleet-contribution-input.lock"
  fi
  SNAPSHOT_FLIGHT_RESULT="$STATE/.fleet-observation-$OUTPUT_MODE"
  if [ -L "$SNAPSHOT_FLIGHT_RESULT" ] || { [ -e "$SNAPSHOT_FLIGHT_RESULT" ] && [ ! -f "$SNAPSHOT_FLIGHT_RESULT" ]; }; then
    echo 'fm-fleet-snapshot: unsafe observation result path' >&2
    exit 1
  fi
  # Different roots, code installations or projection bounds are different
  # requests, even when they happen to use the same home and output mode.
  SNAPSHOT_FLIGHT_VIEW=$({
    printf '%s\n' "$SCRIPT_DIR" "$FM_ROOT" "$DATA" "$CONFIG" "$PROJECTS"
    for snapshot_var in ${!FM_SNAPSHOT_@} ${!FM_CLASSIFY_@} ${!FM_CAPTAIN_RE@}; do
      case "$snapshot_var" in (FM_SNAPSHOT_STAGE_FD|FM_SNAPSHOT_STAGE_BASE|FM_SNAPSHOT_FLIGHT_WAIT) continue ;; esac
      printf '%s=%s\n' "$snapshot_var" "${!snapshot_var}"
    done
    # One metadata process, not a process per historical task. A caller whose
    # authoritative local inputs changed during collection needs a fresh pass;
    # it must not share the earlier pass merely because its mode is the same.
    perl -e '
      my @dirs = @ARGV;
      while (defined(my $dir = shift @dirs)) {
        my $inbox = $dir =~ /\.inbox(?:\/handled)?\z/;
        # A symlinked inbox or handled directory holds no steer records, here
        # and in the observation key (snapshot_observation_key).
        next if $inbox && -l $dir;
        opendir(my $dh, $dir) or next;
        for my $name (sort readdir($dh)) {
          next if $name eq "." || $name eq "..";
          my $path = "$dir/$name";
          if ($dir eq $ARGV[0]) {
            if ($name =~ /\.inbox\z/) { push @dirs, $path, "$path/handled" if -d $path && !-l $path; next; }
            next if $name !~ /\.(?:meta|status|turn-ended|turn-start|busy-gen|busy-state)$/;
          } elsif ($inbox) {
            next unless $name =~ /\.msg\z/ || ($name eq ".ring-state" && $dir !~ /\/handled\z/);
          }
          my @s = lstat($path);
          print "$path\0", join(":", @s[0,1,2,7,9,10]), "\n" if @s;
        }
        closedir($dh);
      }
    ' "$STATE" "$DATA" "$CONFIG"
  } | cksum)
  SNAPSHOT_FLIGHT_VIEW=${SNAPSHOT_FLIGHT_VIEW// /-}
  SNAPSHOT_FLIGHT_BEFORE=
  if [ -f "$SNAPSHOT_FLIGHT_RESULT" ] && [ ! -L "$SNAPSHOT_FLIGHT_RESULT" ]; then
    IFS= read -r SNAPSHOT_FLIGHT_BEFORE < "$SNAPSHOT_FLIGHT_RESULT" || true
  fi
  snapshot_flight_read() {
    local header view rc
    [ -f "$SNAPSHOT_FLIGHT_RESULT" ] && [ ! -L "$SNAPSHOT_FLIGHT_RESULT" ] || return 1
    {
      IFS= read -r header || return 1
      [ "$header" != "$SNAPSHOT_FLIGHT_BEFORE" ] || return 1
      read -r _ view rc <<< "$header"
      [ "$view" = "$SNAPSHOT_FLIGHT_VIEW" ] || return 1
      case "$rc" in ''|*[!0-9]*) return 1 ;; esac
      cat || rc=1
      exit "$rc"
    } < "$SNAPSHOT_FLIGHT_RESULT"
  }
  trap 'snapshot_flight_finish "$?"' EXIT
  trap 'exit 129' HUP
  trap 'exit 130' INT
  trap 'exit 143' TERM
  # A failed acquire that leaves no lock path, or leaves a lock whose holder is
  # dead, means the lock cannot be created or reclaimed here (an unwritable or
  # full state directory). After a few spaced tries, collect without
  # single-flight, as an ordinary observational pass would.
  snapshot_flight_unlockable=0
  snapshot_flight_deadline=
  case "${FM_SNAPSHOT_FLIGHT_WAIT:-}" in
    ''|*[!0-9]*|0*) ;;
    *) snapshot_flight_deadline=$((SECONDS + FM_SNAPSHOT_FLIGHT_WAIT)) ;;
  esac
  while ! fm_lock_try_acquire "$SNAPSHOT_FLIGHT_LOCK"; do
    if { [ ! -e "$SNAPSHOT_FLIGHT_LOCK" ] && [ ! -L "$SNAPSHOT_FLIGHT_LOCK" ]; } \
      || [ -z "$FM_LOCK_HELD_PID" ] \
      || ! fm_lock_holder_alive "$SNAPSHOT_FLIGHT_LOCK" "$FM_LOCK_HELD_PID"; then
      snapshot_flight_unlockable=$((snapshot_flight_unlockable + 1))
      [ "$snapshot_flight_unlockable" -lt 5 ] || break
      sleep 0.2
      continue
    fi
    snapshot_flight_unlockable=0
    # Completed-result reads are builtin I/O until a result is ready. Retry
    # the identity-aware lock at most once per two seconds while it exists,
    # rather than making every waiting reader fork identity probes at 5 Hz.
    snapshot_flight_tick=0
    while [ "$snapshot_flight_tick" -lt 10 ]; do
      snapshot_flight_read || true
      [ -e "$SNAPSHOT_FLIGHT_LOCK" ] || [ -L "$SNAPSHOT_FLIGHT_LOCK" ] || break
      if [ -n "$snapshot_flight_deadline" ] && [ "$SECONDS" -ge "$snapshot_flight_deadline" ]; then
        echo 'fm-fleet-snapshot: another collection still holds the collector lock' >&2
        exit 75
      fi
      sleep 0.2
      snapshot_flight_tick=$((snapshot_flight_tick + 1))
    done
  done
  if [ "$snapshot_flight_unlockable" -lt 5 ]; then
    # A waiter can share a pass that finished before it acquired the lock.
    # Release this newly acquired lock if that read exits successfully or fails.
    trap 'rc=$?; fm_lock_release "$SNAPSHOT_FLIGHT_LOCK"; exit "$rc"' EXIT
    snapshot_flight_read || true
    snapshot_stage_fd=${FM_SNAPSHOT_STAGE_FD:-}
    snapshot_stage_fd=${snapshot_stage_fd#"${snapshot_stage_fd%%[!0]*}"}
    if snapshot_flight_start; then
      SNAPSHOT_FLIGHT_HELD=1
    else
      [ -z "$SNAPSHOT_FLIGHT_TMP" ] \
        || rm -f -- "$SNAPSHOT_FLIGHT_TMP" "$SNAPSHOT_FLIGHT_TMP.body" "$SNAPSHOT_FLIGHT_TMP.pipe" 2>/dev/null || true
      fm_lock_release "$SNAPSHOT_FLIGHT_LOCK" 2>/dev/null || true
    fi
    trap 'snapshot_flight_finish "$?"' EXIT
  fi
fi

# Stage timing: with FM_SNAPSHOT_STAGE_FD set to an open append descriptor, each
# stage boundary writes one "<stage>\t<seconds since start>" line to it, so a
# caller that kills a slow run can name the stage it was in. The caller owns the
# descriptor, so a stage file it already removed is never recreated, and a
# descriptor that is not open is ignored. FM_SNAPSHOT_STAGE_BASE, when set, is the
# caller's own elapsed seconds at launch and is added to every offset, so the
# caller's stages and these share one timeline.
# The stage report never changes the snapshot output.
SNAPSHOT_STAGE_START=$SECONDS
snapshot_stage() {  # <stage-name>
  case "${FM_SNAPSHOT_STAGE_FD:-}" in
    ''|*[!0-9]*) return 0 ;;
  esac
  { printf '%s\t%s\n' "$1" "$((SECONDS - SNAPSHOT_STAGE_START + ${FM_SNAPSHOT_STAGE_BASE:-0}))" \
      >&"$FM_SNAPSHOT_STAGE_FD"; } 2>/dev/null || true
}

bool_json() {
  if [ "$1" = 1 ]; then printf 'true'; else printf 'false'; fi
}

snapshot_json_str_into() {  # <out-var> <string> -> JSON-quoted string (Bash 3.2 safe)
  local LC_ALL=C __sjs_out=$1 __sjs_s=$2
  case "$__sjs_s" in
    *[$'\x01'-$'\x08'$'\x0b'$'\x0c'$'\x0e'-$'\x1f']*)
      __sjs_s=$(jq -Rn --arg s "$__sjs_s" '$s')
      printf -v "$__sjs_out" '%s' "$__sjs_s"
      return
      ;;
  esac
  __sjs_s=${__sjs_s//\\/\\\\}
  __sjs_s=${__sjs_s//\"/\\\"}
  __sjs_s=${__sjs_s//$'\n'/\\n}
  __sjs_s=${__sjs_s//$'\r'/\\r}
  __sjs_s=${__sjs_s//$'\t'/\\t}
  printf -v "$__sjs_out" '"%s"' "$__sjs_s"
}

snapshot_json_str() {  # <string> -> JSON-quoted string (Bash 3.2 safe)
  local __sjs_val=''
  snapshot_json_str_into __sjs_val "$1"
  printf '%s' "$__sjs_val"
}

path_present_json() {  # <contract-path> [<observed-path>]
  local path=$1 observed=${2:-$1} present=false
  [ -e "$observed" ] && present=true
  printf '{"path":%s,"present":%s}\n' "$(snapshot_json_str "$path")" "$present"
}

# Task id of a <dir>/<id>.meta path into <out-var>: the bytes
# `basename <path> .meta` prints, without forking basename.
snapshot_meta_id_into() {  # <out-var> <meta-path>
  local __fm_smi_id=${2##*/}
  [ "$__fm_smi_id" = .meta ] || __fm_smi_id=${__fm_smi_id%.meta}
  printf -v "$1" '%s' "$__fm_smi_id"
}

last_nonempty_line() {  # <file>
  local line last=''
  [ -f "$1" ] || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      *[![:space:]]*) last=$line ;;
    esac
  done < "$1"
  [ -n "$last" ] || return 0
  printf '%s\n' "$last"
}

# A local crew-state read is bounded so one slow child cannot extend this
# snapshot without limit. Remote secondmate endpoint liveness is never read here.
# A local read that hits the bound folds to state unknown.
SNAPSHOT_CREW_STATE_LOADED=0
SNAPSHOT_TMUX_PANES_FILE=
SNAPSHOT_TMUX_TAIL40_DIR=
SNAPSHOT_GIT_PRELOAD_FILE=
crew_state_json() {  # <id> [<captured-meta>] [<captured-status>] [<captured-open-decisions>]
  local id=$1 captured_meta=${2:-} captured_status=${3:-} captured_open=${4:-} raw rest state source detail sep
  local js_state='' js_source='' js_detail='' js_raw=''
  local report='' cs_rc=0
  if [ -f "$SNAPSHOT_TASK_DIR/$id.candidate" ]; then report=--report-no-runs; fi
  if [ "$SNAPSHOT_CREW_STATE_LOADED" -eq 1 ]; then
    raw=$(
      FM_ROOT_OVERRIDE="$FM_ROOT" \
      FM_HOME="$FM_HOME" \
      FM_STATE_OVERRIDE="$STATE" \
      FM_CREW_STATE_META_OVERRIDE="$captured_meta" \
      FM_CREW_STATE_STATUS_OVERRIDE="$captured_status" \
      FM_CREW_STATE_OPEN_DECISIONS_OVERRIDE="$captured_open" \
      FM_DATA_OVERRIDE="$DATA" \
      FM_PROJECTS_OVERRIDE="$PROJECTS" \
      FM_CONFIG_OVERRIDE="$CONFIG" \
      FM_NM_PRELOADED_DIR="${SNAPSHOT_NM_BATCH_DIR:-}" \
      FM_NM_PRELOADED_KEY="$id" \
      FM_TMUX_PANES_PRELOAD_FILE="${SNAPSHOT_TMUX_PANES_FILE:-}" \
      FM_TMUX_TAIL40_PRELOAD_DIR="${SNAPSHOT_TMUX_TAIL40_DIR:-}" \
      FM_GIT_PRELOAD_FILE="${SNAPSHOT_GIT_PRELOAD_FILE:-}" \
      fm_run_timed_fn "$FM_SNAPSHOT_CREW_STATE_TIMEOUT" fm_crew_state_exec "$id" ${report:+"$report"} 2>/dev/null
    ) || cs_rc=$?
  else
    raw=$(
      fm_run_timed "$FM_SNAPSHOT_CREW_STATE_TIMEOUT" \
        env FM_ROOT_OVERRIDE="$FM_ROOT" \
        FM_HOME="$FM_HOME" \
        FM_STATE_OVERRIDE="$STATE" \
        FM_CREW_STATE_META_OVERRIDE="$captured_meta" \
        FM_CREW_STATE_STATUS_OVERRIDE="$captured_status" \
        FM_CREW_STATE_OPEN_DECISIONS_OVERRIDE="$captured_open" \
        FM_DATA_OVERRIDE="$DATA" \
        FM_PROJECTS_OVERRIDE="$PROJECTS" \
        FM_CONFIG_OVERRIDE="$CONFIG" \
        FM_NM_PRELOADED_DIR="${SNAPSHOT_NM_BATCH_DIR:-}" \
        FM_NM_PRELOADED_KEY="$id" \
        FM_TMUX_PANES_PRELOAD_FILE="${SNAPSHOT_TMUX_PANES_FILE:-}" \
        FM_TMUX_TAIL40_PRELOAD_DIR="${SNAPSHOT_TMUX_TAIL40_DIR:-}" \
        FM_GIT_PRELOAD_FILE="${SNAPSHOT_GIT_PRELOAD_FILE:-}" \
        "$SCRIPT_DIR/fm-crew-state.sh" "$id" ${report:+"$report"} 2>/dev/null
    ) || cs_rc=$?
  fi
  if [ -n "$report" ] && [ "$cs_rc" -eq 0 ] && [ "$raw" = status-absent ]; then
    : > "$SNAPSHOT_TASK_DIR/$id.stale" || return 1
    raw=''
  fi
  raw=${raw%%$'\n'*}
  sep=' · '
  state=unknown
  source=none
  detail=
  case "$raw" in
    state:\ *"$sep"source:\ *)
      rest=${raw#state: }
      state=${rest%%"$sep"source: *}
      rest=${rest#*"$sep"source: }
      case "$rest" in
        *"$sep"*) source=${rest%%"$sep"*}; detail=${rest#*"$sep"} ;;
        *) source=$rest ;;
      esac
      ;;
  esac
  snapshot_json_str_into js_state "$state"
  snapshot_json_str_into js_source "$source"
  snapshot_json_str_into js_detail "$detail"
  snapshot_json_str_into js_raw "$raw"
  printf '{"state":%s,"source":%s,"detail":%s,"raw":%s}\n' \
    "$js_state" "$js_source" "$js_detail" "$js_raw"
}

status_event_json_into() {  # <out-var> <observed-status-log> [<contract-path>]
  local __sej_out=$1 __sej_log=$2 __sej_path=${3:-$2} __sej_present=false __sej_raw='' __sej_verb='' __sej_note='' __sej_epoch=null __sej_age=null __sej_line
  local __sej_jp='' __sej_jv='' __sej_jn='' __sej_jr=''
  if [ -f "$__sej_log" ]; then
    __sej_present=true
    while IFS= read -r __sej_line || [ -n "$__sej_line" ]; do
      case "$__sej_line" in
        *[![:space:]]*) __sej_raw=$__sej_line ;;
      esac
    done < "$__sej_log"
    status_line_verb "$__sej_raw" __sej_verb
    status_line_note "$__sej_raw" __sej_note
    status_line_at_epoch "$__sej_raw" __sej_epoch || __sej_epoch=null
    if [ "$__sej_epoch" != null ] && [ "$__sej_epoch" -le "$SNAPSHOT_EPOCH" ]; then
      __sej_age=$((SNAPSHOT_EPOCH - __sej_epoch))
    fi
  fi
  snapshot_json_str_into __sej_jp "$__sej_path"
  snapshot_json_str_into __sej_jv "$__sej_verb"
  snapshot_json_str_into __sej_jn "$__sej_note"
  snapshot_json_str_into __sej_jr "$__sej_raw"
  printf -v "$__sej_out" '{"path":%s,"present":%s,"kind":"event_history","last_event":{"state":%s,"note":%s,"raw":%s,"age_seconds":%s}}' \
    "$__sej_jp" "$__sej_present" "$__sej_jv" "$__sej_jn" "$__sej_jr" "$__sej_age"
}

status_event_json() {  # <observed-status-log> [<contract-path>]
  local __sej_val=''
  status_event_json_into __sej_val "$1" "${2:-$1}"
  printf '%s\n' "$__sej_val"
}

first_pr_url_in_file() {  # <file>
  [ -f "$1" ] || return 1
  grep -Eo 'https?://[^[:space:])"]+/pull/[0-9]+' "$1" 2>/dev/null | head -1
}

# Isolate this read-only projection from the fleet collector's shell state.
backlog_json() (  # [<backlog-path>] - defaults to this home's $BACKLOG
  local backlog=${1:-$BACKLOG} raw
  if [ ! -f "$backlog" ]; then
    printf '{"path":%s,"present":false,"records":[]}\n' "$(snapshot_json_str "$backlog")"
    return 0
  fi

  set -o pipefail
  # shellcheck disable=SC2094
  raw=$(jq -Rn --arg path "$backlog" --arg today "$SNAPSHOT_TODAY" --arg now "$SNAPSHOT_NOW" \
    --argjson age_days "$FM_SNAPSHOT_UNDATED_HOLD_AGE_DAYS" '
    def trim: gsub("^[[:space:]]+|[[:space:]]+$"; "");
    def timestamp_epoch($d):
      if ($d | type) != "string" then null
      elif ($d | test("T")) then try ($d | fromdateiso8601) catch null
      else try (($d + "T00:00:00Z") | fromdateiso8601) catch null end;
    def days_between($from; $to):
      (timestamp_epoch($from)) as $a
      | (timestamp_epoch($to)) as $b
      | if $a == null or $b == null then null
        else (($b - $a) / 86400 | floor) end;
    def section_state:
      if . == "In flight" then "in_flight"
      elif . == "Queued" then "queued"
      elif . == "Done" then "done"
      else null end;
    def cap($rest; $re):
      (((($rest | capture($re)?) // {}) | .v) // null) as $v
      | if $v == null then null else ($v | trim) end;
    def metadata($rest; $key):
      cap($rest; ".*(?:\\(|,[[:space:]]*)" + $key + ":[[:space:]]*(?<v>[^,)]*)");
    # LOAD-BEARING, do not remove as a duplicate definition of the kind field.
    # tasks-axi 0.2.5 omits the (kind: ...) metadata when a title starts with
    # uppercase SCOUT or SHIP at a JavaScript word boundary (ASCII letters,
    # digits, and underscore are word characters), so those rows carry no
    # explicit kind to read. Without this fallback a scout whose title starts
    # with SCOUT reports kind null, its
    # recorded report stops counting as a delivery, and it drops out of Recently
    # Landed - the defect this selector exists to fix. Pinned by
    # the producer word-boundary regression in tests/fm-bearings-snapshot.test.sh.
    def kind_of($rest):
      metadata($rest; "kind") as $kind
      | if $kind != null then $kind
        elif ($rest | test("^SCOUT(?![A-Za-z0-9_])")) then "scout"
        elif ($rest | test("^SHIP(?![A-Za-z0-9_])")) then "ship"
        else null end;
    def hold_metadata($rest):
      cap($rest; ".*\\(hold:[[:space:]]*(?<v>[^)]*)");
    def metadata_word($rest; $key):
      cap($rest; ".*(?:\\(|,[[:space:]]*)" + $key + "[[:space:]]+(?<v>[^,)]*)");
    def url_pattern: "https?://[^[:space:])\"<>]+";
    def wrapped_url_pattern: "<?" + url_pattern + ">?";
    def links($rest): [$rest | scan(url_pattern)];
    def strip_trailing_metadata:
      reduce range(0; 20) as $_ (.;
        sub("[[:space:]]*\\([[:space:]]*(?:(?:repo|kind|priority|hold|hold-kind|hold-until):[[:space:]]*[^)]*|(?:since|merged|reported|done)[[:space:]]+[^)]*)[[:space:]]*\\)[[:space:]]*$"; ""));
    def strip_title_artifacts:
      sub("[[:space:]]+-[[:space:]]+data/[^[:space:])]+/report\\.md$"; "")
      | sub("[[:space:]]+data/[^[:space:])]+/report\\.md$"; "")
      | sub("[[:space:]]+-[[:space:]]+local main$"; "")
      | sub("[[:space:]]+local main$"; "")
      | sub("[[:space:]]+-[[:space:]]*$"; "");
    def clean_title:
      strip_trailing_metadata
      | strip_title_artifacts
      | gsub("[[:space:]]+"; " ")
      | trim;
    def title_of($rest):
      $rest
      | gsub(wrapped_url_pattern; "")
      | sub("[[:space:]]*blocked-by:[[:space:]]+[^[:space:])]+[[:space:]]+-[[:space:]]+.*$"; "")
      | gsub("[[:space:]]*blocked-by:[[:space:]]+[^[:space:]]+"; "")
      | clean_title;
    def blocked_by_ids($rest):
      [ $rest | scan("blocked-by:[[:space:]]+(?<id>[^[:space:])]+)") | .[0] ]
      | reduce .[] as $id ([]; if index($id) == null then . + [$id] else . end);
    def blocked_reason($rest):
      cap($rest; ".*blocked-by:[[:space:]]*[^[:space:])]+[[:space:]]+-[[:space:]]*(?<v>.*)$") as $reason
      | if $reason == null then null
        else ($reason | clean_title | if . == "" then null else . end)
        end;
    def local_note($rest):
      cap(($rest | strip_trailing_metadata); ".*(?:^|[[:space:]]+-[[:space:]]+|[[:space:]])(?<v>local main)$");
    def completion($rest):
      (metadata_word($rest; "merged")) as $merged
      | (metadata_word($rest; "reported")) as $reported
      | (metadata_word($rest; "done")) as $done
      | if $merged != null then {verb:"merged",date:$merged}
        elif $reported != null then {verb:"reported",date:$reported}
        elif $done != null then {verb:"done",date:$done}
        else {verb:null,date:null} end;
    def row_match($line):
      (($line | capture("^[-*][[:space:]]+\\[(?<check>[ xX])\\][[:space:]]+(?<id>[^[:space:]]+)[[:space:]]+-[[:space:]]+(?<rest>.*)$")?) //
       (($line | capture("^[-*][[:space:]]+\\*\\*(?<id>[^*]+)\\*\\*[[:space:]]+-[[:space:]]+(?<rest>.*)$")?)
        | if . == null then null else . + {check:" "} end));
    def structured_row($line):
      ($line | test("^[-*][[:space:]]+\\[[ xX]\\][[:space:]]+[^[:space:]]+[[:space:]]+-[[:space:]]+"))
      or ($line | test("^[-*][[:space:]]+\\*\\*[^*]+\\*\\*[[:space:]]+-[[:space:]]+"));
    def parse_row($line; $section; $order):
      row_match($line) as $m
      | if $m == null then
          {order:$order,state:$section,structured:false,id:null,raw:$line,body_lines:[],body_excerpt:null}
        else
          ($m.rest) as $rest
          | {order:$order,
             state:$section,
             structured:true,
             id:($m.id | trim),
             checked:($m.check | test("[xX]")),
             title:title_of($rest),
             repo:metadata($rest; "repo"),
             kind:kind_of($rest),
             priority:metadata($rest; "priority"),
             hold_reason:hold_metadata($rest),
             hold_kind:metadata($rest; "hold-kind"),
             hold_until:metadata($rest; "hold-until"),
             hold_set:null,
             blocked_by:cap($rest; ".*blocked-by:[[:space:]]*(?<v>[^[:space:])]+).*"),
             blocked_by_ids:blocked_by_ids($rest),
             blocked_reason:blocked_reason($rest),
             since:metadata_word($rest; "since"),
             merged:metadata_word($rest; "merged"),
             reported:metadata_word($rest; "reported"),
             done:metadata_word($rest; "done"),
             completion:completion($rest),
             links:links($rest),
             pr_url:((links($rest) | map(select(test("/pull/[0-9]+"))) | .[0]) // null),
             report_path:cap($rest; ".*(?<v>data/[^[:space:])]+/report\\.md).*"),
             local_note:local_note($rest),
             raw:$line,
             body_lines:[],
             body_excerpt:null}
        end;
    reduce inputs as $line
      ({path:$path,present:true,records:[],section:null,order:0};
       if ($line | test("^##[[:space:]]+")) then
         .section = (($line | sub("^##[[:space:]]+";"") | trim) | section_state)
       elif .section == null or ($line | trim) == "" then
         .
       elif structured_row($line) then
         .order += 1
         | .records += [parse_row($line; .section; .order)]
       elif ((.records | length) > 0 and (.records[-1].structured == true) and ($line | test("^[[:space:]]+"))) then
         ($line | trim) as $body
         | if $body == "" then .
           else .records[-1].body_lines += [$body] end
       else
         .order += 1
         | .records += [{order:.order,state:.section,structured:false,id:null,raw:$line,body_lines:[],body_excerpt:null}]
       end)
    | .records |= map(
        if (.body_lines | length) > 0 then
          .hold_set = cap(.body_lines[0]; "^Captain hold set:[[:space:]]*(?<v>[0-9]{4}-[0-9]{2}-[0-9]{2}(?:T[0-9]{2}:[0-9]{2}:[0-9]{2}Z)?)$")
          | .local_note = (.local_note
              // (if any(.body_lines[];
                    test("^Resolution recorded by fm-(captain|decision)-hold\\.$"))
                  then null
                  else cap(.body_lines[-1]; "^(?<v>local main)$")
                  end))
          | .body_excerpt = ((.body_lines | join(" "))[:240])
        else . end)
    | .records as $records
    | (reduce ($records[] | select(.structured)) as $record ({};
         .[$record.id] = ((.[$record.id] // true) and ($record.state == "done")))) as $resolved_ids
    | .records |= map(
        if .structured then
          . as $record
          | .unresolved_blocker_ids = [
              $record.blocked_by_ids[] as $blocker
              | select($resolved_ids[$blocker] != true)
              | $blocker
            ]
          | .current_role =
              (if .state == "in_flight" and .hold_reason != null and .hold_kind != null then "held"
               elif .state == "in_flight" and .kind == "program" then "program"
               elif .state == "in_flight" then "worker"
               elif .state == "queued" then "queued"
               else "done" end)
          | .requires_child_metadata = (.current_role == "worker")
          | .hold_age_days = days_between((.hold_set // .since); $now)
          | .hold_bucket =
              (if .hold_kind != "captain" or .hold_reason == null or .state == "done" then null
               elif (.unresolved_blocker_ids | length) > 0 then "blocked"
               elif .hold_until != null and .hold_until > $today then "dated"
               elif .hold_until == null and .hold_age_days != null
                    and .hold_age_days >= $age_days then "aged"
               else "live" end)
          | .captain_actionable = (.hold_bucket == "live")
        else . end)
    | del(.section,.order)
  ' < "$backlog") || return 1
  case "$raw" in
    *fm-hold-v1:*)
      # shellcheck source=bin/fm-hold-reason-lib.sh
      # shellcheck disable=SC1091
      declare -F fm_hold_reason_decode_stream >/dev/null 2>&1 || . "$SCRIPT_DIR/fm-hold-reason-lib.sh"
      printf '%s\n' "$raw" | fm_hold_reason_decode_stream json
      ;;
    *) printf '%s\n' "$raw" ;;
  esac
)

SNAPSHOT_TASK_DIR=
SNAPSHOT_TASK_METAS=()
SNAPSHOT_TASK_META_COUNT=0
SNAPSHOT_SKIPPED_STALE_COUNT=0
SNAPSHOT_SKIPPED_STALE_IDS=()

snapshot_task_cleanup() {
  [ -z "$SNAPSHOT_TASK_DIR" ] || rm -rf -- "$SNAPSHOT_TASK_DIR"
  SNAPSHOT_TASK_DIR=
  SNAPSHOT_TASK_METAS=()
  SNAPSHOT_TASK_META_COUNT=0
  SNAPSHOT_SKIPPED_STALE_COUNT=0
  SNAPSHOT_SKIPPED_STALE_IDS=()
  SNAPSHOT_TMUX_PANES_FILE=
  SNAPSHOT_TMUX_TAIL40_DIR=
}

# Sliding window over background jobs: a new job starts the moment any running
# job finishes, so one slow task never idles the other slots the way a
# wait-for-the-whole-batch barrier did. The window lives in the calling shell so
# `wait` can collect each exit status.
SNAPSHOT_WINDOW_PIDS=()
SNAPSHOT_WINDOW_RC=0

snapshot_window_reset() {
  SNAPSHOT_WINDOW_PIDS=()
  SNAPSHOT_WINDOW_RC=0
}

snapshot_window_reap() {  # [<max-running>] - reap finished jobs; block until fewer than <max-running> run
  local limit=${1:-1} pid kept running
  while :; do
    kept=()
    running=0
    for pid in ${SNAPSHOT_WINDOW_PIDS[@]+"${SNAPSHOT_WINDOW_PIDS[@]}"}; do
      if kill -0 "$pid" 2>/dev/null; then
        kept[${#kept[@]}]=$pid
        running=$((running + 1))
      else
        wait "$pid" || SNAPSHOT_WINDOW_RC=1
      fi
    done
    SNAPSHOT_WINDOW_PIDS=(${kept[@]+"${kept[@]}"})
    [ "$running" -ge "$limit" ] || return 0
    sleep 0.05
  done
}

snapshot_window_add() {  # <pid>
  SNAPSHOT_WINDOW_PIDS[${#SNAPSHOT_WINDOW_PIDS[@]}]=$1
}

snapshot_window_drain() {
  local pid
  for pid in ${SNAPSHOT_WINDOW_PIDS[@]+"${SNAPSHOT_WINDOW_PIDS[@]}"}; do
    wait "$pid" || SNAPSHOT_WINDOW_RC=1
  done
  SNAPSHOT_WINDOW_PIDS=()
  return "$SNAPSHOT_WINDOW_RC"
}

# 0 only when <path> is proven absent: its parent is a searchable directory
# and neither the name nor a symlink by that name is present. A failed test
# against an unsearchable parent proves nothing.
snapshot_path_absent_proven() {  # <path>
  local parent
  case "$1" in
    */*)
      parent=${1%/*}
      [ -n "$parent" ] || parent=/
      ;;
    *) parent=. ;;
  esac
  [ -d "$parent" ] && [ -x "$parent" ] || return 1
  [ ! -e "$1" ] && [ ! -L "$1" ]
}

# 0 only when <path> is a regular non-symlink file read to completion, so
# field readers over it cannot mistake a failed or partial read for an
# absent field.
snapshot_file_read_proven() {  # <path>
  [ -f "$1" ] && [ -r "$1" ] && [ ! -L "$1" ] || return 1
  cat -- "$1" >/dev/null 2>&1
}

snapshot_capture_optional() {  # <source> <destination>
  local source=$1 destination=$2
  if snapshot_path_absent_proven "$source"; then
    return 0
  fi
  [ -f "$source" ] || return 1
  cp -p -- "$source" "$destination" && return 0
  # Teardown may remove an optional observation after the existence check.
  if snapshot_path_absent_proven "$source"; then
    rm -f -- "$destination"
    return 0
  fi
  return 1
}

# Fold the captured status log's open decisions once per task per snapshot; the
# crew-state read and composition both consume this one result. The fold uses
# the live log's persisted cursor to read new bytes from the immutable capture.
# See status_open_decisions_incremental for reader overrides. The live log is
# append-only, so when its identity still matches the pre-copy identity, its
# first captured-size bytes are the capture. Anything
# that cannot prove that (a missing or changed file identity, a capture ending
# mid-line, a kind mismatch, a cursor past the capture, or any read failure)
# re-folds the capture itself. No capture means no fold file, and consumers fold
# as before.
snapshot_capture_open_decisions() {  # <status-log> <status-capture> <kind> <destination> [<pre-copy-ident>]
  local log=$1 capture=$2 kind=$3 destination=$4 pre_ident=${5:-} size='' log_kind='' want_kind='' last_byte=''
  [ -f "$capture" ] || return 0
  if [ -n "$pre_ident" ] && [ -f "$log" ] && [ -r "$log" ] && [ ! -L "$log" ]; then
    _fm_status_kind_into log_kind "$log"
    _fm_status_kind_into want_kind "$log" "$kind"
    if [ "$log_kind" = "$want_kind" ]; then
      if [ -n "${FM_STATUS_SIZE_READER:-}" ]; then
        size=$(_fm_status_file_size "$capture") || size=''
      elif _fm_status_stat_fields "$capture"; then
        size=$_FM_STAT_SIZE
      fi
      case "$size" in
        ''|*[!0-9]*) size='' ;;
        0) ;;
        *)
          { last_byte=$(LC_ALL=C tail -c 1 -- "$capture" 2>/dev/null && printf x); } 2>/dev/null
          [ "$last_byte" = $'\nx' ] || size=''
          ;;
      esac
      if [ -n "$size" ] \
         && status_open_decisions_incremental "$log" "$size" '' strict "$capture" "$pre_ident" > "$destination" 2>/dev/null; then
        return 0
      fi
    fi
  fi
  status_open_decisions "$capture" "$kind" > "$destination"
}

snapshot_mark_optional_present() {  # <source> <destination>
  local source=$1 destination=$2
  [ -f "$source" ] || return 0
  : > "$destination"
}

snapshot_task_generation_is_current() {  # <captured-meta> <id>
  local captured_meta=$1 id=$2 current_meta captured_gen current_gen captured_contents current_contents
  current_meta="$STATE/$id.meta"
  if [ -L "$current_meta" ] && { [ "$OUTPUT_MODE" = secondmate-home-summary ] || [ ! -e "$current_meta" ]; }; then
    return 1
  fi
  [ -f "$current_meta" ] && [ -r "$current_meta" ] && cat -- "$current_meta" >/dev/null 2>&1 || return 1
  snapshot_file_read_proven "$captured_meta" || return 1
  fm_meta_get_into captured_gen "$captured_meta" spawn_gen
  if [ -n "$captured_gen" ]; then
    fm_meta_get_into current_gen "$current_meta" spawn_gen
    [ "$current_gen" = "$captured_gen" ]
  else
    # Legacy metadata has no generation token. Exact equality is the strongest
    # available identity check and still detects ordinary teardown/relaunches.
    captured_contents=$(<"$captured_meta") || return 1
    current_contents=$(<"$current_meta") || return 1
    [ "$current_contents" = "$captured_contents" ]
  fi
}

# The endpoint probe is one bounded read: a backend CLI that hangs on a stale
# recorded handle (an Orca terminal from before a restart, a dead Herdr server)
# must report unknown, never stall this task's observation batch - and with it
# the whole snapshot - until an outer caller's budget kills the snapshot.
# shellcheck disable=SC2329 # Invoked through fm_run_timed_fn.
snapshot_endpoint_probe() {  # <backend> <target> <id> <kind>
  local backend=$1 target=$2 id=$3 kind=$4 exists=false alive=not_checked
  if fm_backend_target_exists "$backend" "$target" "fm-$id" >/dev/null 2>&1; then
    exists=true
  fi
  if [ "$kind" = secondmate ]; then
    alive=$(fm_backend_agent_alive "$backend" "$target" 2>/dev/null || printf unknown)
    [ -n "$alive" ] || alive=unknown
  fi
  printf 'endpoint_exists=%s\nagent_alive=%s\n' "$exists" "$alive"
}

# Per-task observation reuse. A task's current-state read and endpoint probe
# are the expensive part of a pass, and every caller in a home - the heartbeat
# ledger, the home-summary refresh, secondmate reconcile, fleet view, bearings -
# used to repeat them for every task on every call. Home summaries bypass
# observation lookup for tasks marked .stale or .candidate because cached
# rows cannot establish the omission conditions described in the header.
# A completed local
# observation is kept in the home-private state/.fleet-observation-cache/<id>.obs,
# keyed by code root, task id, captured metadata and status log, busy generation
# and record, turn-ended marker, the recorded turn starts the Codex classifier
# reads (fm_busy_codex_native_turn_state: the turn-start marker, the doorbell
# ladder's .ring-state, and every pending or handled steer record), the
# effective status classifier vocabulary (SNAPSHOT_CLASSIFIER_IDENTITY), and
# FM_CREW_STATE_ settings except the shared daemon answer. Ship tasks also
# require the actual branch and HEAD and a successful run batch that
# fm_nm_snapshot_load_worktree would accept for that worktree, branch, database,
# and runs limit; a lookup and a store each further require that batch to be
# inside its capture TTL, so a task reaching lookup after its batch expired
# reads live rather than matching an older verdict, and a live read whose batch
# expired before it is stored drops the entry instead of storing its verdict
# under the expired batch's key. Missing or mismatched
# inputs force a live read. The run key ignores parked duration and free-form
# activity text but retains the quiet/active distinction. A later pass whose key
# matches reuses it while it is at most FM_SNAPSHOT_REUSE_SECS old (default 30),
# and up to FM_SNAPSHOT_REUSE_MAX_SECS (default 120) serves it while the home's
# one detached worker refreshes every stale entry of the pass, under the same read
# fan-out limit as a pass. The worker may replace or remove only the entry
# selected by that pass, so a late refresh cannot undo a newer observation.
# FM_SNAPSHOT_REUSE_SECS=0 bypasses reuse and invalidates the prior entry
# after a live read. An endpoint probe that did not
# complete (it failed, hit its bound, or printed no answer) or a current state of
# unknown, which is also what a read that hit its bound reports, is never stored,
# a write is a same-directory temporary file renamed into place, and any
# unreadable, mismatched, or future-dated entry is a miss that falls back to the
# live read. Reused rows carry the observed_at of the pass that read
# them; inside the fresh window their freshness stays "fresh", and a row served
# while its refresh runs is "stale". The windows are measured on the real clock
# even when a caller pins FM_SNAPSHOT_NOW.
SNAPSHOT_REUSE_DIR="$STATE/.fleet-observation-cache"
SNAPSHOT_REUSE_LOCK="$SNAPSHOT_REUSE_DIR/.revalidate.lock"

# The effective status classifier vocabulary (bin/fm-classify-lib.sh) every
# current-state read of this pass applies, so a reading taken under one
# declared-wait, captain-held, or resolve verb, reserved key prefix set, or
# captain pattern is never served to a reader that would classify differently.
SNAPSHOT_CLASSIFIER_IDENTITY=
_fm_classifier_identity_into SNAPSHOT_CLASSIFIER_IDENTITY

# A ship task's reuse inputs: sets branch and head (the caller's) from the pass's
# git preload and confirms the pass's run batch for the task is one
# fm-crew-state.sh's read would accept (fm_nm_snapshot_preload_eligible) for
# that worktree, branch, database, and runs limit. <check-fresh>=1 also requires
# the batch to be inside its capture TTL. The key skips that test, so the key
# of a live read whose batch expired still matches its pre-read key; lookup and
# publication each require the batch to be fresh (snapshot_observation_batch_fresh)
# before they serve or store an observation under that key.
snapshot_observation_ship_batch() {  # <captured-meta> <id> <check-fresh>
  local wt runs_limit
  case "$2" in ''|*[!A-Za-z0-9_-]*) return 1 ;; esac
  [ -n "$SNAPSHOT_NM_BATCH_DIR" ] || return 1
  fm_meta_get_into wt "$1" worktree
  FM_GIT_PRELOAD_FILE=$SNAPSHOT_GIT_PRELOAD_FILE fm_nm_worktree_git_preloaded_into "$wt" branch head || return 1
  [ -n "$branch" ] && [ -n "$head" ] || return 1
  runs_limit=${FM_CREW_STATE_RUNS_LIMIT:-200}
  case "$runs_limit" in ''|*[!0-9]*) runs_limit=200 ;; esac
  fm_nm_snapshot_preload_eligible "$SNAPSHOT_NM_BATCH_DIR/$2" "$wt" "$branch" "$runs_limit" \
    "$(fm_nm_state_db "$wt")" "$3"
}

# 0 when a lookup may serve a stored observation: always for a task with no run
# batch, and for a ship task only while its batch is still eligible and fresh.
snapshot_observation_batch_fresh() {  # <captured-meta> <id>
  local kind branch='' head=''
  fm_meta_get_into kind "$1" kind
  [ "${kind:-ship}" != ship ] || snapshot_observation_ship_batch "$1" "$2" 1
}

snapshot_observation_key() {  # <captured-meta> <id> <captured-status>
  local kind branch='' head=''
  fm_meta_get_into kind "$1" kind
  if [ "${kind:-ship}" = ship ]; then
    snapshot_observation_ship_batch "$1" "$2" 0 || return 1
  fi
  perl -MDigest::MD5 -e '
    my ($root, $id, $meta, $status, $state, $runs, $branch, $head, $classifier) = @ARGV;
    my $d = Digest::MD5->new;
    $d->add("v3\0$root\0$id\0$branch\0$head\0classifier\0$classifier\0");
    for my $f ($meta, $status) {
      if (open(my $h, "<", $f)) { binmode $h; $d->addfile($h); $d->add("\0present\0"); }
      else { $d->add("\0absent\0"); }
    }
    for my $suffix (qw(busy-gen busy-state)) {
      my $path = "$state/$id.$suffix";
      $d->add("\0$suffix\0");
      next unless -e $path;
      -f $path or exit 1;
      open(my $h, "<", $path) or exit 1;
      my @identity = stat($h) or exit 1;
      $d->add(join(":", @identity[0, 1, 7, 9]), "\0");
      $d->addfile($h);
    }
    my @s = lstat("$state/$id.turn-ended");
    $d->add(@s ? join(":", @s[0, 1, 7, 9]) : "no-turn-marker");
    # Every recorded turn start fm_busy_codex_native_turn_state compares that
    # marker against: a typed steer touches only the turn-start marker, and a
    # doorbell adds a steer record and its ladder state.
    @s = lstat("$state/$id.turn-start");
    $d->add("\0turn-start\0", @s ? join(":", @s[0, 1, 7, 9]) : "none");
    for my $dir ("$state/$id.inbox", "$state/$id.inbox/handled") {
      $d->add("\0steers\0$dir\0");
      # As in the single-flight view, a symlinked inbox (and so its handled
      # directory) or handled directory holds no steer records.
      last if -l $dir;
      opendir(my $dh, $dir) or next;
      my @names = sort grep { /\.msg\z/ || ($_ eq ".ring-state" && $dir !~ m{/handled\z}) } readdir $dh;
      closedir $dh;
      for my $name (@names) {
        my @m = lstat("$dir/$name");
        $d->add("$name=", @m ? join(":", @m[0, 1, 7, 9]) : "gone", "\0");
      }
    }
    for my $part ($runs eq "" ? () : qw(status selected select ci_log)) {
      open(my $h, "<", "$runs.$part") or next;
      binmode $h;
      $d->add("\0run-$part\0");
      my $active = 0;
      while (my $line = <$h>) {
        $active = 0 if $line !~ /^ /;
        $line =~ s/parked \d+s/parked/ if $line =~ /^awaiting_agent:/;
        $line = "$1 " . ($2 =~ /quiet/ ? "quiet" : "active") . "\n" if $active && $line =~ /^(  [^,]*,[^,]*),(.*)/;
        $active = 1 if $line =~ /^active_steps\[/;
        $d->add($line);
      }
    }
    # The daemon answer a heartbeat pass probed once and lends its reads is a
    # shared probe result, not a different reading, so it stays out of the key.
    $d->add(join("\0", map { "$_=$ENV{$_}" } sort
      grep { /^FM_CREW_STATE_/ && $_ ne "FM_CREW_STATE_NM_DAEMON_OVERRIDE" } keys %ENV));
    print $d->hexdigest;
  ' "$SCRIPT_DIR" "$2" "$1" "$3" "$STATE" \
    "${SNAPSHOT_NM_BATCH_DIR:+$SNAPSHOT_NM_BATCH_DIR/$2}" "$branch" "$head" \
    "$SNAPSHOT_CLASSIFIER_IDENTITY" 2>/dev/null
}

# Sets reuse_verdict (fresh|stale|miss), and on a hit writes <current-file> and
# sets endpoint_exists, agent_alive, and reuse_observed in the caller.
snapshot_reuse_lookup() {  # <key> <id> <current-file>
  local key=$1 id=$2 current_file=$3 entry schema epoch iso entry_key exists alive age now token
  reuse_verdict=miss
  entry="$SNAPSHOT_REUSE_DIR/$id.obs"
  [ -f "$entry" ] && [ ! -L "$entry" ] || return 0
  {
    IFS=$'\t' read -r schema epoch iso entry_key token || return 0
    IFS=$'\t' read -r exists alive || return 0
    cat > "$current_file.reuse" || return 0
  } < "$entry"
  [ "$schema" = fm-fleet-observation.v2 ] && [ -n "$token" ] && [ "$entry_key" = "$key" ] && [ -s "$current_file.reuse" ] \
    || { rm -f -- "$current_file.reuse"; return 0; }
  case "$epoch" in ''|*[!0-9]*) rm -f -- "$current_file.reuse"; return 0 ;; esac
  case "$exists" in true|false|null) ;; *) rm -f -- "$current_file.reuse"; return 0 ;; esac
  case "$alive" in ''|*[!a-z_]*) rm -f -- "$current_file.reuse"; return 0 ;; esac
  now=$(date +%s) || return 0
  age=$((now - 10#$epoch))
  if [ "$age" -lt 0 ] || [ "$age" -gt "$FM_SNAPSHOT_REUSE_MAX_SECS" ]; then
    rm -f -- "$current_file.reuse"
    return 0
  fi
  if [ "$age" -gt "$FM_SNAPSHOT_REUSE_SECS" ]; then
    printf '%s\t%s\n' "$key" "$token" > "$SNAPSHOT_TASK_DIR/$id.selected" || return 0
  fi
  mv -f -- "$current_file.reuse" "$current_file" || return 0
  endpoint_exists=$exists
  agent_alive=$alive
  reuse_observed=$iso
  if [ "$age" -le "$FM_SNAPSHOT_REUSE_SECS" ]; then
    reuse_verdict=fresh
  else
    reuse_verdict=stale
  fi
}

# A live read replaces the task's entry. One that cannot be kept removes it, so
# no later pass serves an older observation this read contradicts.
snapshot_reuse_store() {  # <key> <id> <epoch> <iso> <current-file> <endpoint-exists> <agent-alive>
  local tmp='' selected=''
  if [ -n "${SNAPSHOT_REUSE_FORCE_LIVE:-}" ]; then
    selected="$SNAPSHOT_TASK_DIR/$2.selected"
  fi
  snapshot_reuse_stage "$@" || tmp=''
  snapshot_reuse_publish "$2" "$tmp" "$selected" "$1"
}

snapshot_reuse_publish() {
  local tmp=${2:-}
  [ -d "$SNAPSHOT_REUSE_DIR" ] && [ ! -L "$SNAPSHOT_REUSE_DIR" ] || return 0
  perl -MFcntl=:flock -e '
    my ($dir, $id, $tmp, $selected, $key) = @ARGV;
    open my $lock, "<", $dir or exit 1;
    flock $lock, LOCK_EX or exit 1;
    my $entry = "$dir/$id.obs";
    if ($selected ne "") {
      open my $s, "<", $selected or exit 1;
      my $expected = <$s>;
      exit 1 unless defined $expected && index($expected, "$key\t") == 0;
      exit 1 unless -f $entry && ! -l $entry;
      open my $h, "<", $entry or exit 1;
      my $header = <$h>;
      exit 1 unless defined $header && (split /\t/, $header, 4)[3] eq $expected;
    }
    exit 0 if $tmp ne "" && rename $tmp, $entry;
    unlink $entry;
    exit 1 if $tmp ne "";
  ' "$SNAPSHOT_REUSE_DIR" "$1" "$tmp" "${3:-}" "${4:-}" || { [ -z "$tmp" ] || rm -f -- "$tmp"; }
}

snapshot_reuse_stage() {  # <key> <id> <epoch> <iso> <current-file> <endpoint-exists> <agent-alive>
  [ -n "$3" ] || return 1
  case "$(< "$5")" in
    '{"state":"unknown",'*) return 1 ;;
    '{"state":'*'}') ;;
    *) return 1 ;;
  esac
  (umask 077; mkdir -p -- "$SNAPSHOT_REUSE_DIR") 2>/dev/null || return 1
  [ -d "$SNAPSHOT_REUSE_DIR" ] && [ ! -L "$SNAPSHOT_REUSE_DIR" ] || return 1
  tmp=$(umask 077; mktemp "$SNAPSHOT_REUSE_DIR/.obs.XXXXXX" 2>/dev/null) || return 1
  if { printf 'fm-fleet-observation.v2\t%s\t%s\t%s\t%s\n%s\t%s\n' "$3" "$4" "$1" "${tmp##*/}" "$6" "$7" && cat -- "$5"; } > "$tmp" 2>/dev/null; then
    return 0
  fi
  rm -f -- "$tmp"
  return 1
}

# Refresh every entry this pass served stale, for the next pass, in one detached
# worker per home: while one runs, later passes start none. Its streams are
# detached so no caller waits on it. The worker outlives this pass, so it gets
# private copies of the metadata and of the reads this pass already batched for
# those tasks.
snapshot_reuse_revalidate() {
  local index=0 id freshness work file holder=''
  local -a stale=() metas=() batched=()
  while [ "$index" -lt "$SNAPSHOT_TASK_META_COUNT" ]; do
    file=${SNAPSHOT_TASK_METAS[index]}
    index=$((index + 1))
    snapshot_meta_id_into id "$file"
    [ -f "$SNAPSHOT_TASK_DIR/$id.observed" ] || continue
    IFS=$'\t' read -r _ freshness < "$SNAPSHOT_TASK_DIR/$id.observed" || continue
    [ "$freshness" = stale ] || continue
    stale[${#stale[@]}]=$id
    metas[${#metas[@]}]=$file
    metas[${#metas[@]}]="$SNAPSHOT_TASK_DIR/$id.selected"
    if [ -f "$SNAPSHOT_TASK_DIR/$id.status" ]; then
      metas[${#metas[@]}]="$SNAPSHOT_TASK_DIR/$id.status"
    fi
    for file in "${SNAPSHOT_NM_BATCH_DIR:+$SNAPSHOT_NM_BATCH_DIR/$id}".* \
      "${SNAPSHOT_TMUX_TAIL40_DIR:+$SNAPSHOT_TMUX_TAIL40_DIR/$id}".tail40*; do
      case "$file" in /*) [ ! -f "$file" ] || batched[${#batched[@]}]=$file ;; esac
    done
  done
  [ "${#stale[@]}" -gt 0 ] || return 0
  [ ! -f "$SNAPSHOT_REUSE_LOCK/pid" ] || IFS= read -r holder < "$SNAPSHOT_REUSE_LOCK/pid" || true
  ! fm_lock_holder_alive "$SNAPSHOT_REUSE_LOCK" "$holder" || return 0
  work=$(umask 077; mktemp -d "${TMPDIR:-/tmp}/fm-fleet-revalidate.XXXXXX") || return 0
  if ! (umask 077; mkdir "$work/batched") || ! cp -p -- "${metas[@]}" "$work/" \
    || { [ "${#batched[@]}" -gt 0 ] && ! cp -- "${batched[@]}" "$work/batched/"; } \
    || { [ -n "$SNAPSHOT_TMUX_PANES_FILE" ] && ! cp -- "$SNAPSHOT_TMUX_PANES_FILE" "$work/tmux-panes.list"; } \
    || { [ -n "$SNAPSHOT_GIT_PRELOAD_FILE" ] && ! cp -- "$SNAPSHOT_GIT_PRELOAD_FILE" "$work/git-heads.tsv"; }; then
    rm -rf -- "$work"
    return 0
  fi
  # Bash 3.2 does not run the EXIT trap of a function started with `&` when
  # that function returns, so the worker would leak its lock and directory.
  # This subshell exits after the function, which runs that trap.
  (
    snapshot_reuse_refresh "$work" "${stale[@]}"
    exit 0
  ) </dev/null >/dev/null 2>&1 &
}

# The detached worker body. The caller starts it in the subshell above.
# Forced live reads run in its private directory, through the same window as a
# pass. Every entry keeps the stamp of the pass that started the worker, so an
# observation never looks newer than the batched reads it used. A failed lock
# claim removes the private directory before returning. After the reads finish,
# the worker removes that directory and releases the lock. The EXIT trap repeats
# that cleanup when the subshell exits. Bash 3.2 does not run an EXIT trap when
# a function started with `&` returns, so the caller uses a subshell and these
# returns clean up themselves.
snapshot_reuse_refresh() {  # <private-dir> <id>...
  local id
  SNAPSHOT_TASK_DIR=$1
  shift
  trap 'rm -rf -- "$SNAPSHOT_TASK_DIR"; fm_lock_release "$SNAPSHOT_REUSE_LOCK"' EXIT
  if ! fm_lock_try_acquire "$SNAPSHOT_REUSE_LOCK"; then
    rm -rf -- "$SNAPSHOT_TASK_DIR"
    return 0
  fi
  SNAPSHOT_REUSE_FORCE_LIVE=1
  SNAPSHOT_NM_BATCH_DIR=${SNAPSHOT_NM_BATCH_DIR:+$SNAPSHOT_TASK_DIR/batched}
  SNAPSHOT_TMUX_TAIL40_DIR=${SNAPSHOT_TMUX_TAIL40_DIR:+$SNAPSHOT_TASK_DIR/batched}
  SNAPSHOT_TMUX_PANES_FILE=${SNAPSHOT_TMUX_PANES_FILE:+$SNAPSHOT_TASK_DIR/tmux-panes.list}
  SNAPSHOT_GIT_PRELOAD_FILE=${SNAPSHOT_GIT_PRELOAD_FILE:+$SNAPSHOT_TASK_DIR/git-heads.tsv}
  snapshot_window_reset
  for id in "$@"; do
    snapshot_window_reap "$SNAPSHOT_READ_CONCURRENCY"
    prefetch_task_observations "$SNAPSHOT_TASK_DIR/$id.meta" "$id" &
    snapshot_window_add "$!"
  done
  snapshot_window_drain || true
  rm -rf -- "$SNAPSHOT_TASK_DIR"
  fm_lock_release "$SNAPSHOT_REUSE_LOCK"
}

# The cache holds one file per live task: entries of tasks whose metadata is gone
# are removed, as is a temporary file older than this pass, which only a killed
# writer leaves behind.
snapshot_reuse_prune() {
  local entry id
  [ -d "$SNAPSHOT_REUSE_DIR" ] && [ ! -L "$SNAPSHOT_REUSE_DIR" ] || return 0
  for entry in "$SNAPSHOT_REUSE_DIR"/*.obs "$SNAPSHOT_REUSE_DIR"/.obs.*; do
    id=${entry##*/}
    case "$id" in
      .obs.*) [ ! "$entry" -ot "$SNAPSHOT_TASK_DIR" ] || rm -f -- "$entry" ;;
      *) [ ! -f "$entry" ] || [ -L "$STATE/${id%.obs}.meta" ] || [ -e "$STATE/${id%.obs}.meta" ] || snapshot_reuse_publish "${id%.obs}" ;;
    esac
  done
}

prefetch_task_observations() {  # <meta> <id>
  local meta=$1 id=$2 remote_host='' current_file endpoint_file current_pid='' current_rc=0
  local status_log status_capture status_ident='' open_capture report_path report_capture
  local kind='' backend='' target='' endpoint_exists=null agent_alive=not_checked generation_current=1
  local reuse_key='' reuse_verdict=miss reuse_observed='' observe_epoch='' observe_iso=''
  fm_meta_get_into remote_host "$meta" remote_host
  fm_meta_get_into kind "$meta" kind
  [ -n "$kind" ] || kind=ship
  current_file="$SNAPSHOT_TASK_DIR/$id.json"
  endpoint_file="$SNAPSHOT_TASK_DIR/$id.endpoint"
  status_log="$STATE/$id.status"
  status_capture="$SNAPSHOT_TASK_DIR/$id.status"
  open_capture="$SNAPSHOT_TASK_DIR/$id.open-decisions"
  report_path="$DATA/$id/report.md"
  report_capture="$SNAPSHOT_TASK_DIR/$id.report"

  snapshot_task_generation_is_current "$meta" "$id" || generation_current=0
  if [ "$generation_current" = 1 ] && [ -z "${SNAPSHOT_REUSE_FORCE_LIVE:-}" ]; then
    if [ -f "$SNAPSHOT_TASK_DIR/$id.status-ident" ]; then
      IFS= read -r status_ident < "$SNAPSHOT_TASK_DIR/$id.status-ident" || status_ident=''
    fi
    snapshot_capture_open_decisions "$status_log" "$status_capture" "$kind" "$open_capture" "$status_ident" || current_rc=1
    snapshot_mark_optional_present "$report_path" "$report_capture" || current_rc=1
  fi

  if [ -n "$remote_host" ]; then
    printf '{"state":"unknown","source":"none","detail":"remote endpoint liveness not collected by fleet snapshot","raw":""}\n' \
      > "$current_file" || current_rc=1
    agent_alive=unknown
  elif [ "$generation_current" = 1 ]; then
    if [ "$FM_SNAPSHOT_REUSE_SECS" -gt 0 ] \
      && [ ! -f "$SNAPSHOT_TASK_DIR/$id.stale" ] \
      && [ ! -f "$SNAPSHOT_TASK_DIR/$id.candidate" ]; then
      reuse_key=$(snapshot_observation_key "$meta" "$id" "$status_capture") || reuse_key=
      [ -z "$reuse_key" ] || [ -n "${SNAPSHOT_REUSE_FORCE_LIVE:-}" ] \
        || ! snapshot_observation_batch_fresh "$meta" "$id" \
        || snapshot_reuse_lookup "$reuse_key" "$id" "$current_file"
    fi
  fi
  if [ "$reuse_verdict" != miss ]; then
    printf '%s\t%s\n' "$reuse_observed" "$reuse_verdict" > "$SNAPSHOT_TASK_DIR/$id.observed" || current_rc=1
  elif [ -n "$remote_host" ]; then
    :
  elif [ "$generation_current" = 1 ]; then
    if [ -f "$SNAPSHOT_TASK_DIR/$id.stale" ]; then
      printf '{"state":"unknown","source":"none","detail":"no live endpoint","raw":""}\n' > "$current_file" || current_rc=1
    else
      if [ -n "$reuse_key" ]; then
        observe_epoch=$SNAPSHOT_REUSE_CLOCK
        observe_iso=$SNAPSHOT_NOW
      fi
      crew_state_json "$id" "$meta" "$status_capture" "$open_capture" > "$current_file" &
      current_pid=$!
    fi
    fm_backend_of_meta_into backend "$meta"
    fm_backend_target_of_meta_into target "$meta" "$backend"
    if [ -n "$target" ]; then
      if [ -f "$SNAPSHOT_TASK_DIR/$id.candidate" ] || [ -f "$SNAPSHOT_TASK_DIR/$id.stale" ]; then
        endpoint_exists=false
      elif [ "$backend" = tmux ] && [ "$kind" != secondmate ] && [ -n "$SNAPSHOT_TMUX_PANES_FILE" ]; then
        local _pre_rc=0
        fm_tmux_preload_target_exists "$target" "$SNAPSHOT_TMUX_PANES_FILE" || _pre_rc=$?
        if [ "$_pre_rc" -eq 0 ]; then
          endpoint_exists=true
        elif [ "$_pre_rc" -eq 1 ]; then
          endpoint_exists=false
        fi
      fi
      if [ "$endpoint_exists" = null ]; then
        local probe_out='' probe_rc=0 probe_line
        probe_out=$(fm_run_timed_fn "$FM_SNAPSHOT_ENDPOINT_TIMEOUT" \
          snapshot_endpoint_probe "$backend" "$target" "$id" "$kind" 2>/dev/null) || probe_rc=$?
        [ "$probe_rc" -eq 0 ] || observe_epoch=
        if fm_timed_out "$probe_rc"; then
          endpoint_exists=null
          [ "$kind" != secondmate ] || agent_alive=unknown
        else
          while IFS= read -r probe_line; do
            case "$probe_line" in
              endpoint_exists=true|endpoint_exists=false) endpoint_exists=${probe_line#*=} ;;
              agent_alive=*) agent_alive=${probe_line#*=} ;;
            esac
          done <<EOF_PROBE
$probe_out
EOF_PROBE
          # A probe that ended cleanly without an answer did not complete.
          if [ "$endpoint_exists" = null ]; then
            observe_epoch=
            [ "$kind" != secondmate ] || agent_alive=unknown
          fi
        fi
      fi
    fi
  else
    printf '{"state":"unknown","source":"none","detail":"task generation changed during snapshot","raw":""}\n' \
      > "$current_file" || current_rc=1
    agent_alive=unknown
  fi

  [ -z "$current_pid" ] || wait "$current_pid" || current_rc=1
  # All mutable observations must belong to the metadata generation captured in
  # the manifest. If teardown/relaunch raced any read, discard the whole sample.
  if ! snapshot_task_generation_is_current "$meta" "$id"; then
    rm -f -- "$status_capture" "$open_capture" "$report_capture"
    printf '{"state":"unknown","source":"none","detail":"task generation changed during snapshot","raw":""}\n' \
      > "$current_file" || current_rc=1
    endpoint_exists=null
    agent_alive=unknown
  fi
  printf 'endpoint_exists=%s\nagent_alive=%s\n' "$endpoint_exists" "$agent_alive" > "$endpoint_file" || current_rc=1
  # The key of a ship task names its run batch, so a live read is stored under
  # it only while that batch is still eligible and fresh: a batch that expired
  # before the lookup, during the read, or before a detached refresh (which
  # skips the lookup) no longer describes the run the live read saw, and storing
  # that verdict under the batch's key would serve it to a later pass whose
  # fresh batch repeats the older run. Such a read drops any stored entry.
  if [ -n "$current_pid" ] && { [ -n "$reuse_key" ] || [ -f "$SNAPSHOT_REUSE_DIR/$id.obs" ]; }; then
    [ -n "$observe_epoch" ] && [ "$current_rc" -eq 0 ] && snapshot_task_generation_is_current "$meta" "$id" \
      && [ "$reuse_key" = "$(snapshot_observation_key "$meta" "$id" "$status_capture")" ] \
      && snapshot_observation_batch_fresh "$meta" "$id" || observe_epoch=
    snapshot_reuse_store "$reuse_key" "$id" "$observe_epoch" "$observe_iso" "$current_file" "$endpoint_exists" "$agent_alive"
  fi
  return "$current_rc"
}

SNAPSHOT_NM_BATCH_DIR=
SNAPSHOT_PRE_NM_BATCH_DIR=
snapshot_preload_nm_batch() {
  local idx=0 meta id kind wt branch remote db_path batch_in='' runs_limit
  SNAPSHOT_NM_BATCH_DIR=
  [ "${FM_CREW_STATE_NO_SNAPSHOT:-0}" != 1 ] || return 0
  fm_nm_snapshot_ttl_positive || return 0
  [ ! -f "$CONFIG/nm-home-resolver" ] || return 0
  [ -r "${FM_NM_SNAPSHOT_PY:-}" ] || return 0
  if [ -n "$SNAPSHOT_PRE_NM_BATCH_DIR" ] && [ -d "$SNAPSHOT_PRE_NM_BATCH_DIR" ] && [ ! -L "$SNAPSHOT_PRE_NM_BATCH_DIR" ]; then
    local pre_ok=1
    while [ "$idx" -lt "$SNAPSHOT_TASK_META_COUNT" ]; do
      meta=${SNAPSHOT_TASK_METAS[idx]}
      snapshot_meta_id_into id "$meta"
      fm_meta_get_into kind "$meta" kind
      [ -n "$kind" ] || kind=ship
      fm_meta_get_into remote "$meta" remote_host
      fm_meta_get_into wt "$meta" worktree
      fm_meta_get_into branch "$meta" branch
      if [ "$kind" = ship ] && [ -z "$remote" ] && [ -n "$wt" ] && [ -d "$wt" ] && [ -n "$branch" ]; then
        case "$id" in
          ''|*[!A-Za-z0-9_-]*) pre_ok=0; break ;;
        esac
        if [ ! -f "$SNAPSHOT_PRE_NM_BATCH_DIR/$id.ok" ] || [ -L "$SNAPSHOT_PRE_NM_BATCH_DIR/$id.ok" ]; then pre_ok=0; break; fi
      fi
      idx=$((idx + 1))
    done
    if [ "$pre_ok" -eq 1 ]; then
      SNAPSHOT_NM_BATCH_DIR=$SNAPSHOT_PRE_NM_BATCH_DIR
      return 0
    fi
    idx=0
  fi
  runs_limit=${FM_CREW_STATE_RUNS_LIMIT:-200}
  case "$runs_limit" in ''|*[!0-9]*) runs_limit=200 ;; esac
  while [ "$idx" -lt "$SNAPSHOT_TASK_META_COUNT" ]; do
    meta=${SNAPSHOT_TASK_METAS[idx]}
    snapshot_meta_id_into id "$meta"
    fm_meta_get_into kind "$meta" kind
    [ -n "$kind" ] || kind=ship
    fm_meta_get_into remote "$meta" remote_host
    fm_meta_get_into wt "$meta" worktree
    fm_meta_get_into branch "$meta" branch
    if [ "$kind" = ship ] && [ -z "$remote" ] && [ -n "$wt" ] && [ -d "$wt" ] && [ -n "$branch" ]; then
      case "$id" in ''|*[!A-Za-z0-9_-]*) idx=$((idx + 1)); continue ;; esac
      case "$wt$branch" in *$'\t'*|*$'\n'*|*$'\r'*) idx=$((idx + 1)); continue ;; esac
      db_path=$(fm_nm_state_db "$wt")
      case "$db_path" in *$'\t'*|*$'\n'*|*$'\r'*) idx=$((idx + 1)); continue ;; esac
      if [ -f "$db_path" ] && [ -r "$db_path" ]; then
        batch_in="${batch_in}${id}	${wt}	${branch}	${db_path}	${runs_limit}
"
      fi
    fi
    idx=$((idx + 1))
  done
  [ -n "$batch_in" ] || return 0
  if [ -n "${FM_NM_BATCH_OUT_DIR:-}" ] && [ ! -L "$FM_NM_BATCH_OUT_DIR" ]; then
    SNAPSHOT_NM_BATCH_DIR=$FM_NM_BATCH_OUT_DIR
  else
    SNAPSHOT_NM_BATCH_DIR=$SNAPSHOT_TASK_DIR/nm-batch
  fi
  fm_nm_snapshot_preload_batch "$FM_SNAPSHOT_CREW_STATE_TIMEOUT" "$STATE" "$SNAPSHOT_NM_BATCH_DIR" <<< "$batch_in"
}

SNAPSHOT_PRE_TMUX_PANES_FILE=
SNAPSHOT_PRE_TMUX_TAIL40_DIR=
SNAPSHOT_TMUX_SERVER_PID=
SNAPSHOT_ORCA_TERMINALS_FILE=
snapshot_preload_tmux_panes() {
  local idx=0 meta remote backend need_tmux=0 out_file="$SNAPSHOT_TASK_DIR/tmux-panes.list"
  SNAPSHOT_TMUX_PANES_FILE=
  SNAPSHOT_TMUX_TAIL40_DIR=
  SNAPSHOT_TMUX_SERVER_PID=
  if [ -n "$SNAPSHOT_PRE_TMUX_PANES_FILE" ] && [ -f "$SNAPSHOT_PRE_TMUX_PANES_FILE" ]; then
    SNAPSHOT_TMUX_PANES_FILE=$SNAPSHOT_PRE_TMUX_PANES_FILE
    [ -z "$SNAPSHOT_PRE_TMUX_TAIL40_DIR" ] || [ ! -d "$SNAPSHOT_PRE_TMUX_TAIL40_DIR" ] || SNAPSHOT_TMUX_TAIL40_DIR=$SNAPSHOT_PRE_TMUX_TAIL40_DIR
    return 0
  fi
  while [ "$idx" -lt "$SNAPSHOT_TASK_META_COUNT" ]; do
    meta=${SNAPSHOT_TASK_METAS[idx]}
    fm_meta_get_into remote "$meta" remote_host
    if [ -z "$remote" ]; then
      fm_backend_of_meta_into backend "$meta"
      if [ "$backend" = tmux ]; then
        need_tmux=1
        break
      fi
    fi
    idx=$((idx + 1))
  done
  [ "$need_tmux" -eq 1 ] || return 0
  local raw_file="$SNAPSHOT_TASK_DIR/tmux-panes.raw" list_rc=0
  local session window_id window_index pane_id pane_index window_name server_pid
  local pid_seen='' pid_mixed=0 rows=0 last_byte
  # tmux sanitizes the \x1f separator to "_" outside a UTF-8 locale, so the
  # inventory read pins a UTF-8 C locale for tmux itself even when the
  # caller runs under LC_ALL=C; messages stay in the C locale either way.
  fm_run_timed_cmd "$FM_SNAPSHOT_ENDPOINT_TIMEOUT" \
    env LC_ALL=C.UTF-8 tmux list-panes -a -F $'#{session_name}\x1f#{window_id}\x1f#{window_index}\x1f#{pane_id}\x1f#{pane_index}\x1f#{window_name}\x1f#{pid}' \
    > "$raw_file" 2>"$raw_file.err" || list_rc=$?
  if [ "$list_rc" -eq 0 ]; then
    [ ! -s "$raw_file.err" ] || return 0
    if [ -s "$raw_file" ]; then
      last_byte=$(tail -c 1 -- "$raw_file" 2>/dev/null) || return 0
      [ -z "$last_byte" ] || return 0
    fi
    : > "$out_file" || return 0
    while IFS=$'\x1f' read -r session window_id window_index pane_id pane_index window_name server_pid; do
      if ! _fm_tmux_preload_row_valid "$session" "$window_id" "$window_index" "$pane_id" "$pane_index" "$window_name"; then
        rm -f -- "$out_file"
        return 0
      fi
      case "$server_pid" in
        '') ;;
        0*|*[!0-9]*) pid_mixed=1 ;;
        *)
          if [ -z "$pid_seen" ]; then
            pid_seen=$server_pid
          elif [ "$pid_seen" != "$server_pid" ]; then
            pid_mixed=1
          fi
          ;;
      esac
      printf '%s\037%s\037%s\037%s\037%s\037%s\n' \
        "$session" "$window_id" "$window_index" "$pane_id" "$pane_index" "$window_name" >> "$out_file" || {
        rm -f -- "$out_file"
        return 0
      }
      rows=$((rows + 1))
    done < "$raw_file" || {
      rm -f -- "$out_file"
      return 0
    }
    [ "$rows" -gt 0 ] || {
      rm -f -- "$out_file"
      return 0
    }
    SNAPSHOT_TMUX_PANES_FILE=$out_file
    if [ "$OUTPUT_MODE" = secondmate-home-summary ] && [ "$pid_mixed" -eq 0 ] && [ -n "$pid_seen" ]; then
      SNAPSHOT_TMUX_SERVER_PID=$pid_seen
    fi
  elif [ "$list_rc" -eq 1 ] && [ "$OUTPUT_MODE" = secondmate-home-summary ] &&
      [ ! -s "$raw_file" ] && fm_backend_source tmux &&
      fm_backend_tmux_server_absent "$(<"$raw_file.err")"; then
    : > "$out_file" && SNAPSHOT_TMUX_PANES_FILE=$out_file
  fi
}

SNAPSHOT_PRE_GIT_FILE=
snapshot_preload_git_batch() {
  local idx=0 meta remote wt out_file="$SNAPSHOT_TASK_DIR/git-heads.tsv"
  local -a wts=()
  SNAPSHOT_GIT_PRELOAD_FILE=
  if [ -n "$SNAPSHOT_PRE_GIT_FILE" ] && [ -f "$SNAPSHOT_PRE_GIT_FILE" ]; then
    local pre_ok=1
    while [ "$idx" -lt "$SNAPSHOT_TASK_META_COUNT" ]; do
      meta=${SNAPSHOT_TASK_METAS[idx]}
      fm_meta_get_into remote "$meta" remote_host
      if [ -z "$remote" ]; then
        fm_meta_get_into wt "$meta" worktree
        if [ -n "$wt" ] && [ -d "$wt" ]; then
          local _found=0 _gl
          while IFS= read -r _gl || [ -n "$_gl" ]; do
            if [ "${_gl%%$'\t'*}" = "$wt" ]; then _found=1; break; fi
          done < "$SNAPSHOT_PRE_GIT_FILE"
          if [ "$_found" -eq 0 ]; then pre_ok=0; break; fi
        fi
      fi
      idx=$((idx + 1))
    done
    if [ "$pre_ok" -eq 1 ]; then
      SNAPSHOT_GIT_PRELOAD_FILE=$SNAPSHOT_PRE_GIT_FILE
      return 0
    fi
    idx=0
  fi
  [ -r "$SCRIPT_DIR/fm-cpu-helper.py" ] && command -v python3 >/dev/null 2>&1 || return 0
  while [ "$idx" -lt "$SNAPSHOT_TASK_META_COUNT" ]; do
    meta=${SNAPSHOT_TASK_METAS[idx]}
    fm_meta_get_into remote "$meta" remote_host
    if [ -z "$remote" ]; then
      fm_meta_get_into wt "$meta" worktree
      if [ -n "$wt" ] && [ -d "$wt" ]; then
        wts[${#wts[@]}]=$wt
      fi
    fi
    idx=$((idx + 1))
  done
  [ "${#wts[@]}" -gt 0 ] || return 0
  if fm_run_timed_cmd "$FM_SNAPSHOT_CREW_STATE_TIMEOUT" python3 "$SCRIPT_DIR/fm-cpu-helper.py" git-batch "$out_file" "${wts[@]}" 2>/dev/null && [ -f "$out_file" ]; then
    SNAPSHOT_GIT_PRELOAD_FILE=$out_file
  fi
}

snapshot_load_crew_state_lib() {
  local idx=0 meta remote need_local=0 cs_src=''
  [ "$SNAPSHOT_CREW_STATE_LOADED" -eq 0 ] || return 0
  while [ "$idx" -lt "$SNAPSHOT_TASK_META_COUNT" ]; do
    meta=${SNAPSHOT_TASK_METAS[idx]}
    fm_meta_get_into remote "$meta" remote_host
    if [ -z "$remote" ]; then
      need_local=1
      break
    fi
    idx=$((idx + 1))
  done
  [ "$need_local" -eq 1 ] || return 0
  if [ -f "$SCRIPT_DIR/fm-crew-state.sh" ] && [ -r "$SCRIPT_DIR/fm-crew-state.sh" ]; then
    cs_src=$(<"$SCRIPT_DIR/fm-crew-state.sh")
    case "$cs_src" in
      *FM_CREW_STATE_LIB_ONLY*)
        # shellcheck source=/dev/null # Analyzed separately as a canonical lint root.
        if FM_CREW_STATE_LIB_ONLY=1 . "$SCRIPT_DIR/fm-crew-state.sh" && declare -F fm_crew_state_exec >/dev/null 2>&1; then
          SNAPSHOT_CREW_STATE_LOADED=1
        fi
        ;;
    esac
  fi
}

snapshot_capture_meta_file() {  # <src-meta> <dest-meta> -> 0 ok, 2 unlinked, 1 error
  local meta=$1 captured_meta=$2
  if [ -L "$meta" ] && { [ "$OUTPUT_MODE" = secondmate-home-summary ] || [ ! -e "$meta" ]; }; then
    printf 'fm-fleet-snapshot: invalid symlinked metadata record: %s\n' "$meta" >&2
    rm -f -- "$captured_meta" "$captured_meta.copy-error"
    return 1
  fi
  if ! cp -p -- "$meta" "$captured_meta" 2>"$captured_meta.copy-error"; then
    # Teardown may unlink a task after the glob selected it but before cp opens
    # it. That task is no longer in the inventory; a dangling symlink or other
    # copy failure remains fatal rather than silently producing a partial snapshot.
    if snapshot_path_absent_proven "$meta"; then
      rm -f -- "$captured_meta" "$captured_meta.copy-error"
      return 2
    fi
    if [ -L "$meta" ]; then
      printf 'fm-fleet-snapshot: invalid symlinked metadata record: %s\n' "$meta" >&2
    fi
    cat "$captured_meta.copy-error" >&2
    rm -f -- "$captured_meta" "$captured_meta.copy-error"
    return 1
  fi
  if [ "$OUTPUT_MODE" = secondmate-home-summary ] && [ -L "$meta" ]; then
    printf 'fm-fleet-snapshot: invalid symlinked metadata record: %s\n' "$meta" >&2
    rm -f -- "$captured_meta" "$captured_meta.copy-error"
    return 1
  fi
  rm -f -- "$captured_meta.copy-error"
  return 0
}

# Pure-Bash fallback for stale-prescreen when python3 or fm-cpu-helper.py is
# unavailable. Uses bin/fm-classify-lib.sh's FM_STALE_TASK_DAYS /
# fm_is_stale_task / fm_task_age_from_epoch single owner.
snapshot_prescreen_stale_bash() {  # <out-tsv>
  local out_file=$1 meta id kind remote gen epoch mtime age pr backend target
  : > "$out_file" || return 1
  for meta in "$SNAPSHOT_TASK_DIR"/*.meta; do
    [ -L "$meta" ] || [ -e "$meta" ] || continue
    snapshot_meta_id_into id "$meta"
    snapshot_file_read_proven "$meta" || return 1
    fm_meta_get_into kind "$meta" kind
    [ -n "$kind" ] || kind=ship
    fm_meta_get_into remote "$meta" remote_host
    if [ "$kind" = secondmate ] || [ -n "$remote" ]; then
      printf 'keep\037%s\037\037\n' "$id" >> "$out_file"
      continue
    fi
    fm_meta_get_into gen "$meta" spawn_gen
    epoch=${gen#s}
    epoch=${epoch%%.*}
    case "$epoch" in ''|*[!0-9]*) epoch='' ;; esac
    if [ -z "$epoch" ]; then
      mtime=$(file_mtime_epoch "$meta")
      case "$mtime" in ''|*[!0-9]*) epoch='' ;; *) epoch=$mtime ;; esac
    fi
    fm_task_age_from_epoch "$SNAPSHOT_EPOCH" "$epoch" age
    if ! fm_is_stale_task unknown - "$age"; then
      printf 'keep\037%s\037\037\n' "$id" >> "$out_file"
      continue
    fi
    fm_meta_get_into pr "$meta" pr
    [ ! -L "$SNAPSHOT_TASK_DIR/$id.status" ] && { [ ! -e "$SNAPSHOT_TASK_DIR/$id.status" ] || [ -f "$SNAPSHOT_TASK_DIR/$id.status" ]; } || return 1
    [ -n "$pr" ] || status_latest_done_pr_into pr "$SNAPSHOT_TASK_DIR/$id.status" || return 1
    if [ -n "$pr" ]; then
      printf 'keep\037%s\037\037\n' "$id" >> "$out_file"
      continue
    fi
    fm_backend_of_meta_into backend "$meta"
    fm_backend_target_of_meta_into target "$meta" "$backend"
    if [ "$backend" = tmux ] && [ -z "$target" ]; then
      fm_meta_get_into target "$meta" tmux_window_id
    fi
    if [[ "$backend$target" == *[[:cntrl:]]* ]] || { [ "$backend" = orca ] && [[ "$target" == *[[:space:]]* ]]; }; then
      printf 'keep\037%s\037\037\n' "$id" >> "$out_file"
    elif [ -z "$target" ]; then
      printf 'stale_unknown\037%s\037%s\037\n' "$id" "$backend" >> "$out_file"
    else
      printf 'probe\037%s\037%s\037%s\n' "$id" "$backend" "$target" >> "$out_file"
    fi
  done
}

# 0 only when both identities are well-formed members of one identity
# family, so string inequality can prove the recorded process was replaced.
# A placeholder or cross-family value compares as different from everything
# and so proves nothing.
snapshot_tmux_identities_comparable() {  # <recorded> <current>
  [ -n "$1" ] && [ -n "$2" ] || return 1
  case " $1 " in *' ? '*) return 1 ;; esac
  case " $2 " in *' ? '*) return 1 ;; esac
  case "$1" in
    proc-starttime=*|linux-starttime=*)
      [ "${1%%=*}" = "${2%%=*}" ] || return 1
      case "$1" in *' cmdline-hex='*) ;; *) return 1 ;; esac
      case "$2" in *' cmdline-hex='*) ;; *) return 1 ;; esac
      ;;
    *)
      case "$2" in proc-starttime=*|linux-starttime=*) return 1 ;; esac
      ;;
  esac
  return 0
}

# Verify a recorded tmux server process is not still alive (either on an
# unlinked socket or behind a different server now answering on the socket)
# using read-only process inspection (no signals, no timeout wrappers).
# Returns 0 only on affirmative evidence that no conflicting live server
# identity remains (either the answering server has the same PID, a live procfs
# or ps enumeration that observes $$ omits spid, or spid is alive with a
# readable non-matching identity). Returns 1 on any incomplete, malformed,
# unreadable, indeterminate, or matching-live identity.
snapshot_tmux_recorded_server_gone() {  # <meta> <task-id> [live-server-pid]
  local meta=$1 id=$2 live_pid=${3:-} spid='' sident='' cur_ident='' proc_root
  local ps_out='' ps_err='' ps_rc=0 saw_self=0 saw_spid=0 p_tok ps_err_file cur_norm='' _tok_known=0
  snapshot_file_read_proven "$meta" || return 1
  fm_meta_get_into spid "$meta" tmux_server_pid
  fm_meta_get_into sident "$meta" tmux_server_identity
  if [ -z "$spid" ] && [ -z "$sident" ]; then
    return 0
  fi
  if [ -z "$spid" ] || [ -z "$sident" ]; then
    return 1
  fi
  case "$spid" in
    ''|0*|*[!0-9]*) return 1 ;;
  esac
  if [ -n "$live_pid" ] && [ "$live_pid" = "$spid" ]; then
    return 0
  fi
  declare -F fm_pid_identity >/dev/null 2>&1 || return 1
  proc_root=${FM_PROC_ROOT_OVERRIDE:-/proc}
  if [ -d "$proc_root/$spid" ]; then
    cur_ident=$(fm_pid_identity "$spid" 2>/dev/null) || return 1
    [ -n "$cur_ident" ] || return 1
    cur_norm=$(printf '%s' "$cur_ident" | tr '\t\n' '  ')
    snapshot_tmux_identities_comparable "$sident" "$cur_norm" || return 1
    [ "$cur_norm" != "$sident" ] || return 1
    return 0
  elif [ -r "$proc_root/$$/stat" ] && snapshot_path_absent_proven "$proc_root/$spid"; then
    return 0
  fi
  command -v ps >/dev/null 2>&1 || return 1
  ps_err_file="$SNAPSHOT_TASK_DIR/$id.ps.err"
  ps_out=$(LC_ALL=C ps -p "$$,$spid" -o pid= 2>"$ps_err_file") || ps_rc=$?
  ps_err=$(cat "$ps_err_file" 2>/dev/null || printf 'unreadable')
  rm -f -- "$ps_err_file"
  [ "$ps_rc" -eq 0 ] && [ -z "$ps_err" ] || return 1
  while IFS= read -r p_tok || [ -n "$p_tok" ]; do
    p_tok=${p_tok#"${p_tok%%[![:space:]]*}"}
    p_tok=${p_tok%"${p_tok##*[![:space:]]}"}
    [ -n "$p_tok" ] || continue
    case "$p_tok" in
      ''|*[!0-9]*) return 1 ;;
    esac
    _tok_known=0
    if [ "$p_tok" = "$$" ]; then saw_self=1; _tok_known=1; fi
    if [ "$p_tok" = "$spid" ]; then saw_spid=1; _tok_known=1; fi
    [ "$_tok_known" -eq 1 ] || return 1
  done <<EOF_PS
$ps_out
EOF_PS
  [ "$saw_self" -eq 1 ] || return 1
  if [ "$saw_spid" -eq 1 ]; then
    cur_ident=$(fm_pid_identity "$spid" 2>/dev/null) || return 1
    [ -n "$cur_ident" ] || return 1
    cur_norm=$(printf '%s' "$cur_ident" | tr '\t\n' '  ')
    snapshot_tmux_identities_comparable "$sident" "$cur_norm" || return 1
    [ "$cur_norm" != "$sident" ] || return 1
  fi
  return 0
}

# One fresh Orca inventory per pass. The reader runs detached into this
# pass's private files and the caller waits at most
# FM_SNAPSHOT_ENDPOINT_TIMEOUT for its completion marker; a slower reader
# is left running untouched and the inventory stays unknown, so no process
# is ever signalled to bound this read.
snapshot_preload_orca_terminals() {  # <prescreen-tsv>
  local prescreen_file=$1 bucket id backend target need_orca=0 out_file="$SNAPSHOT_TASK_DIR/orca-terminals.list"
  local rc_file="$SNAPSHOT_TASK_DIR/orca-terminals.rc" waited=0 max_wait
  SNAPSHOT_ORCA_TERMINALS_FILE=
  while IFS=$'\x1f' read -r bucket id backend target; do
    if [ "$bucket" = probe ] && [ "$backend" = orca ]; then
      need_orca=1
      break
    fi
  done < "$prescreen_file" || return 0
  [ "$need_orca" -eq 1 ] || return 0
  fm_backend_source orca || return 0
  rm -f -- "$out_file" "$rc_file" "$rc_file.tmp"
  (
    fm_orca_terminal_ids_fresh > "$out_file" 2>/dev/null
    printf '%s\n' "$?" > "$rc_file.tmp" 2>/dev/null
    mv -f -- "$rc_file.tmp" "$rc_file" 2>/dev/null || true
  ) </dev/null >/dev/null 2>&1 &
  max_wait=$((FM_SNAPSHOT_ENDPOINT_TIMEOUT * 20))
  while [ ! -f "$rc_file" ] && [ "$waited" -lt "$max_wait" ]; do
    sleep 0.05
    waited=$((waited + 1))
  done
  if [ -f "$rc_file" ] && [ "$(<"$rc_file")" = 0 ]; then
    SNAPSHOT_ORCA_TERMINALS_FILE=$out_file
  else
    rm -f -- "$out_file"
  fi
}

snapshot_check_stale_task() {
  local bucket=$1 id=$2 backend=$3 target=$4 kind='' decisions='' meta="$SNAPSHOT_TASK_DIR/$2.meta" rc=0 sock='' wid='' canon_sock='' addr_sock=''
  snapshot_file_read_proven "$meta" || return 0
  if [ "$backend" = tmux ]; then
    fm_meta_get_into sock "$meta" tmux_socket
    if [ -n "$sock" ]; then
      fm_backend_source tmux || return 0
      canon_sock=$(fm_backend_tmux_canonical_socket "$sock" 2>/dev/null) || return 0
      addr_sock=$(fm_backend_tmux_addressed_socket 2>/dev/null) || return 0
      [ -n "$canon_sock" ] && [ -n "$addr_sock" ] && [ "$canon_sock" = "$addr_sock" ] || return 0
    fi
    fm_meta_get_into wid "$meta" tmux_window_id
    if [ -n "$wid" ]; then
      case "$wid" in
        @[0-9]*)
          case "${wid#@}" in *[!0-9]*) return 0 ;; esac
          ;;
        *) return 0 ;;
      esac
    fi
    snapshot_tmux_recorded_server_gone "$meta" "$id" "$SNAPSHOT_TMUX_SERVER_PID" || return 0
  fi
  if [ "$bucket" = probe ]; then
    case "$backend" in
      tmux)
        [ -n "$SNAPSHOT_TMUX_PANES_FILE" ] || return 0
        rc=0
        fm_tmux_preload_target_exists "$target" "$SNAPSHOT_TMUX_PANES_FILE" || rc=$?
        [ "$rc" -eq 1 ] || return 0
        if [ -n "$wid" ] && [ "$wid" != "$target" ]; then
          rc=0
          fm_tmux_preload_target_exists "$wid" "$SNAPSHOT_TMUX_PANES_FILE" || rc=$?
          [ "$rc" -eq 1 ] || return 0
        fi
        ;;
      orca)
        [ -n "$SNAPSHOT_ORCA_TERMINALS_FILE" ] && [ -f "$SNAPSHOT_ORCA_TERMINALS_FILE" ] \
          && [ ! -L "$SNAPSHOT_ORCA_TERMINALS_FILE" ] && [ -r "$SNAPSHOT_ORCA_TERMINALS_FILE" ] || return 0
        rc=0
        grep -Fqx -- "$target" "$SNAPSHOT_ORCA_TERMINALS_FILE" >/dev/null 2>&1 || rc=$?
        [ "$rc" -eq 1 ] || return 0
        ;;
      *)
        return 0
        ;;
    esac
  fi
  fm_meta_get_into kind "$meta" kind
  status_open_decisions_into decisions "$SNAPSHOT_TASK_DIR/$id.status" "${kind:-ship}" || return 1
  [ -z "$decisions" ] || return 0
  case "${kind:-ship}" in
    ship) : > "$SNAPSHOT_TASK_DIR/$id.candidate" ;;
    scout) : > "$SNAPSHOT_TASK_DIR/$id.stale" ;;
  esac
}

snapshot_prescreen_stale_metas() {
  local prescreen_file="$SNAPSHOT_TASK_DIR/stale-prescreen.tsv"
  local bucket id backend target
  if [ -r "$SCRIPT_DIR/fm-cpu-helper.py" ] && command -v python3 >/dev/null 2>&1; then
    python3 "$SCRIPT_DIR/fm-cpu-helper.py" stale-prescreen \
      "$SNAPSHOT_TASK_DIR" "$SNAPSHOT_EPOCH" "$FM_STALE_TASK_DAYS" "$prescreen_file" || return 1
  else
    snapshot_prescreen_stale_bash "$prescreen_file" || return 1
  fi
  snapshot_preload_orca_terminals "$prescreen_file"

  snapshot_window_reset
  while IFS=$'\x1f' read -r bucket id backend target; do
    case "$bucket" in probe|stale_unknown) ;; *) continue ;; esac
    snapshot_window_reap "$SNAPSHOT_READ_CONCURRENCY"
    snapshot_check_stale_task "$bucket" "$id" "$backend" "$target" </dev/null &
    snapshot_window_add "$!"
  done < "$prescreen_file" || return 1
  snapshot_window_drain
}

snapshot_filter_stale_metas() {
  local meta id status_file captured meta_same status_same kind status_ident
  local -a retained=()
  for meta in ${SNAPSHOT_TASK_METAS[@]+"${SNAPSHOT_TASK_METAS[@]}"}; do
    snapshot_meta_id_into id "$meta"
    if [ -f "$SNAPSHOT_TASK_DIR/$id.stale" ]; then
      meta_same=0
      if [ ! -L "$STATE/$id.meta" ] && cmp -s "$meta" "$STATE/$id.meta"; then
        meta_same=1
      fi
      status_file="$STATE/$id.status"
      captured="$SNAPSHOT_TASK_DIR/$id.status"
      [ ! -L "$status_file" ] && { [ ! -e "$status_file" ] || [ -f "$status_file" ]; } || return 1
      status_same=0
      if { snapshot_path_absent_proven "$status_file" && snapshot_path_absent_proven "$captured"; } || cmp -s "$status_file" "$captured"; then
        status_same=1
      fi
      if [ "$meta_same" -eq 1 ] && [ "$status_same" -eq 1 ]; then
        SNAPSHOT_SKIPPED_STALE_IDS[SNAPSHOT_SKIPPED_STALE_COUNT]=$id
        SNAPSHOT_SKIPPED_STALE_COUNT=$((SNAPSHOT_SKIPPED_STALE_COUNT + 1))
        continue
      fi
      # The open-decisions fold and its pre-copy identity derive from the
      # captured status log, so discarding or replacing that capture must
      # discard or re-fold them too: a surviving fold of the pre-race log
      # would silently drop a status line appended during observation.
      if ! snapshot_task_generation_is_current "$meta" "$id"; then
        rm -f -- "$captured" "$SNAPSHOT_TASK_DIR/$id.open-decisions" "$SNAPSHOT_TASK_DIR/$id.status-ident" || return 1
      elif [ "$status_same" -eq 0 ]; then
        status_ident=''
        if [ -f "$status_file" ] && [ ! -L "$status_file" ]; then
          _fm_open_decisions_file_ident_into status_ident "$status_file" || status_ident=''
        fi
        rm -f -- "$captured" "$SNAPSHOT_TASK_DIR/$id.open-decisions" "$SNAPSHOT_TASK_DIR/$id.status-ident" || return 1
        snapshot_capture_optional "$status_file" "$captured" || return 1
        if ! snapshot_task_generation_is_current "$meta" "$id"; then
          rm -f -- "$captured" || return 1
        elif [ -f "$captured" ]; then
          fm_meta_get_into kind "$meta" kind
          snapshot_capture_open_decisions "$status_file" "$captured" "${kind:-ship}" \
            "$SNAPSHOT_TASK_DIR/$id.open-decisions" "$status_ident" || return 1
        fi
      fi
    fi
    retained+=("$meta")
  done
  SNAPSHOT_TASK_METAS=(${retained[@]+"${retained[@]}"})
  SNAPSHOT_TASK_META_COUNT=${#retained[@]}
}

snapshot_capture_tasks() {
  local meta captured_meta id cap_rc=0 status_file status_ident=''
  snapshot_task_cleanup
  SNAPSHOT_TASK_DIR=$(umask 077; mktemp -d "${TMPDIR:-/tmp}/fm-fleet-tasks.XXXXXX") || return 1
  if snapshot_path_absent_proven "$STATE"; then
    return 0
  fi
  if [ ! -d "$STATE" ] || [ ! -r "$STATE" ] || [ ! -x "$STATE" ]; then
    printf 'fm-fleet-snapshot: state directory is not listable: %s\n' "$STATE" >&2
    snapshot_task_cleanup
    return 1
  fi
  # Keep the metadata generation that selected each task beside its observations.
  # Publishers replace metadata atomically, so copying before workers start gives
  # composition one coherent task manifest even if publication or teardown races it.
  for meta in "$STATE"/*.meta; do
    [ -L "$meta" ] || [ -e "$meta" ] || continue
    if [ "$OUTPUT_MODE" = secondmate-home-summary ] && { [ -L "$meta" ] || [ ! -f "$meta" ]; }; then
      printf 'fm-fleet-snapshot: invalid metadata record: %s\n' "$meta" >&2
      snapshot_task_cleanup
      return 1
    fi
    snapshot_meta_id_into id "$meta"
    captured_meta="$SNAPSHOT_TASK_DIR/$id.meta"
    cap_rc=0
    snapshot_capture_meta_file "$meta" "$captured_meta" || cap_rc=$?
    if [ "$cap_rc" -eq 2 ]; then
      continue
    elif [ "$cap_rc" -ne 0 ]; then
      snapshot_task_cleanup
      return 1
    fi
    status_file="$STATE/$id.status"
    if [ "$OUTPUT_MODE" = secondmate-home-summary ]; then
      if [ -L "$status_file" ] || { [ -e "$status_file" ] && [ ! -f "$status_file" ]; }; then
        snapshot_task_cleanup
        return 1
      fi
    fi
    status_ident=''
    if [ -f "$STATE/$id.status" ] && [ ! -L "$STATE/$id.status" ]; then
      _fm_open_decisions_file_ident_into status_ident "$STATE/$id.status" || status_ident=''
      [ -z "$status_ident" ] || printf '%s\n' "$status_ident" > "$SNAPSHOT_TASK_DIR/$id.status-ident" || return 1
    fi
    if ! snapshot_capture_optional "$status_file" "$SNAPSHOT_TASK_DIR/$id.status"; then
      snapshot_task_cleanup
      return 1
    fi
    SNAPSHOT_TASK_METAS[SNAPSHOT_TASK_META_COUNT]=$captured_meta
    SNAPSHOT_TASK_META_COUNT=$((SNAPSHOT_TASK_META_COUNT + 1))
  done
}

# Current-state and endpoint reads are independent observations. Start each
# task's pair together so five local workers pay one slow no-mistakes response
# window rather than five in series, while every command bound remains owned by
# fm-timeout-lib.sh.
prefetch_task_current_states() {
  local meta id index=0 rc=0
  snapshot_preload_tmux_panes
  snapshot_preload_nm_batch
  snapshot_preload_git_batch
  if [ "$OUTPUT_MODE" = secondmate-home-summary ] && ! snapshot_prescreen_stale_metas; then
    snapshot_task_cleanup
    return 1
  fi
  snapshot_load_crew_state_lib
  snapshot_window_reset
  while [ "$index" -lt "$SNAPSHOT_TASK_META_COUNT" ]; do
    meta=${SNAPSHOT_TASK_METAS[index]}
    snapshot_meta_id_into id "$meta"
    snapshot_window_reap "$SNAPSHOT_READ_CONCURRENCY"
    prefetch_task_observations "$meta" "$id" &
    snapshot_window_add "$!"
    index=$((index + 1))
  done
  snapshot_window_drain || rc=1
  if [ "$rc" -eq 0 ] && [ "$OUTPUT_MODE" = secondmate-home-summary ]; then
    snapshot_filter_stale_metas || rc=1
  fi
  if [ "$rc" -ne 0 ]; then
    snapshot_task_cleanup
    return 1
  fi
  snapshot_reuse_prune
  snapshot_reuse_revalidate
}

# One task row, composed from the captured observations. It never touches
# shared state, so task_json_lines runs rows concurrently in subshells.
task_row_json() {  # <captured-meta>
  local meta=$1 original_meta id kind harness mode yolo project worktree home projects spawn_gen backend target status_log report_path
  local branch remote_host remote_root current_file endpoint_file observation_line
  local pr pr_source event_json current_json endpoint_exists agent_alive
  local current_state current_source report_present=false pr_from_status pr_head
  local open_decisions_tsv='' meta_present=false report_file_present=false worktree_present=false home_present=false
  local observed_at freshness

  snapshot_meta_id_into id "$meta"
  original_meta="$STATE/$id.meta"
  fm_meta_get_into kind "$meta" kind
  [ -n "$kind" ] || kind=ship
  fm_meta_get_into harness "$meta" harness
  fm_meta_get_into mode "$meta" mode
  fm_meta_get_into yolo "$meta" yolo
  fm_meta_get_into project "$meta" project
  fm_meta_get_into worktree "$meta" worktree
  fm_meta_get_into home "$meta" home
  fm_meta_get_into projects "$meta" projects
  fm_meta_get_into spawn_gen "$meta" spawn_gen
  fm_meta_get_into branch "$meta" branch
  fm_meta_get_into remote_host "$meta" remote_host
  fm_meta_get_into remote_root "$meta" remote_root
  if [ -n "$remote_host" ]; then
    fm_meta_get_into backend "$meta" remote_backend
    [ -n "$backend" ] || backend=unknown
    fm_meta_get_into target "$meta" remote_target
  else
    backend=$(fm_backend_of_meta "$meta")
    target=$(fm_backend_target_of_meta "$meta")
  fi
  status_log="$SNAPSHOT_TASK_DIR/$id.status"
  report_path="$SNAPSHOT_TASK_DIR/$id.report"
  fm_meta_get_into pr "$meta" pr
  fm_meta_get_into pr_head "$meta" pr_head
  pr_source=meta
  if [ -z "$pr" ]; then
    pr_from_status=$(first_pr_url_in_file "$status_log" || true)
    pr=$pr_from_status
    pr_source=status_event
  fi
  if [ -z "$pr" ]; then
    pr_source=absent
  fi

  current_file="$SNAPSHOT_TASK_DIR/$id.json"
  current_json=$(<"$current_file") || {
    return 1
  }
  event_json=$(status_event_json "$status_log" "$STATE/$id.status")
  case "$current_json" in
    '{"state":"'*'","source":"'*'","detail":'*)
      local _cj_rest=${current_json#'{"state":"'}
      current_state=${_cj_rest%%'","source":"'*}
      _cj_rest=${_cj_rest#*'","source":"'}
      current_source=${_cj_rest%%'","detail":'*}
      ;;
    *)
      read -r current_state current_source < <(
        printf '%s' "$current_json" | jq -r '[.state // "", .source // ""] | @tsv'
      )
      ;;
  esac

  # Durable keyed open-decision set: the WHOLE status stream's fold
  # (snapshot_capture_open_decisions, else status_open_decisions) so a later
  # unrelated event can never mask a still-open captain decision. The set is derived purely from the
  # keyed fold - never from report bodies or decision-like prose - and then
  # reconciled against the crew LIFECYCLE, which only clears a stale decision the
  # crew has provably moved past. Two lifecycle signals clear it, neither of which
  # reads any report content:
  #   - a live activity read (run-step or busy pane) that is working/done, so a
  #     crew that resumed past a gate is not still reported as parked; and
  #   - a TERMINAL done/failed state on a single-owner task (scout or ship), whose
  #     deliverable is its report or PR, so a COMPLETED scout surfaces only as a
  #     report POINTER, never as a reopened pending decision.
  # Secondmates are excluded from lifecycle clearing: they are persistent and
  # multiplex many concerns onto one stream, so activity on one concern must
  # never clear another concern's keyed decision. A parked/blocked state, or a
  # non-authoritative status-log/none read on a still-live task, keeps the fold's
  # open decision surfacing.
  if [ -f "$SNAPSHOT_TASK_DIR/$id.open-decisions" ] && [ -r "$SNAPSHOT_TASK_DIR/$id.open-decisions" ] \
     && [ ! -L "$SNAPSHOT_TASK_DIR/$id.open-decisions" ] \
     && { open_decisions_tsv=$(<"$SNAPSHOT_TASK_DIR/$id.open-decisions"); } 2>/dev/null; then
    :
  else
    status_open_decisions_into open_decisions_tsv "$status_log" "$kind"
  fi
  if [ "$kind" != secondmate ] && \
     { { { [ "$current_source" = run-step ] || [ "$current_source" = pane ]; } \
         && [ "$current_state" != parked ] && [ "$current_state" != blocked ]; } \
       || { [ "$current_state" = "done" ] || [ "$current_state" = "failed" ]; }; }; then
    open_decisions_tsv=""
  fi

  endpoint_exists=null
  agent_alive=not_checked
  endpoint_file="$SNAPSHOT_TASK_DIR/$id.endpoint"
  while IFS= read -r observation_line || [ -n "$observation_line" ]; do
    case "$observation_line" in
      endpoint_exists=*) endpoint_exists=${observation_line#*=} ;;
      agent_alive=*) agent_alive=${observation_line#*=} ;;
    esac
  done < "$endpoint_file" || {
    return 1
  }
  [ -f "$report_path" ] && report_present=true
  observed_at=$SNAPSHOT_NOW
  freshness=fresh
  if [ -f "$SNAPSHOT_TASK_DIR/$id.observed" ]; then
    IFS=$'\t' read -r observed_at freshness < "$SNAPSHOT_TASK_DIR/$id.observed" || return 1
  fi
  # Path objects keep path_present_json's {path,present} shape; the row's one
  # jq call builds them, and the open-decision rows and their flags, instead
  # of one jq process each.
  [ -e "$meta" ] && meta_present=true
  [ -e "$report_path" ] && report_file_present=true
  if [ -n "$worktree" ] && [ -e "$worktree" ]; then worktree_present=true; fi
  if [ -n "$home" ] && [ -n "$remote_host" ]; then
    home_present=null
  elif [ -n "$home" ] && [ -e "$home" ]; then
    home_present=true
  fi

  jq -n \
    --arg id "$id" \
    --arg kind "$kind" \
    --arg harness "$harness" \
    --arg mode "$mode" \
    --arg yolo "$yolo" \
    --arg branch "$branch" \
    --arg project "$project" \
    --arg worktree "$worktree" \
    --arg home "$home" \
    --arg projects "$projects" \
    --arg spawn_gen "$spawn_gen" \
    --arg backend "$backend" \
    --arg target "$target" \
    --arg remote_host "$remote_host" \
    --arg remote_root "$remote_root" \
    --arg pr "$pr" \
    --arg pr_source "$pr_source" \
    --arg pr_head "$pr_head" \
    --arg agent_alive "$agent_alive" \
    --arg observed_at "$observed_at" \
    --arg freshness "$freshness" \
    --argjson current_state "$current_json" \
    --arg meta_file "$original_meta" \
    --argjson meta_present "$meta_present" \
    --argjson status_log "$event_json" \
    --arg report_file "$DATA/$id/report.md" \
    --argjson report_file_present "$report_file_present" \
    --argjson worktree_present "$worktree_present" \
    --argjson home_present "$home_present" \
    --argjson endpoint_exists "$endpoint_exists" \
    --arg open_decisions_tsv "$open_decisions_tsv" \
    --argjson report_present "$report_present" \
    '($open_decisions_tsv
      | [ splits("\n") | select(length > 0)
          | (capture("^(?<key>[^\t]*)\t(?<verb>[^\t]*)\t(?<summary>.*)$")?)
          | select(. != null) ]) as $open_decisions
    | {
      id:$id,
      kind:$kind,
      harness:($harness // ""),
      mode:($mode // ""),
      yolo:($yolo // ""),
      branch:($branch | if . == "" then null else . end),
      project:($project // ""),
      spawn_gen:($spawn_gen | if . == "" then null else . end),
      backend:$backend,
      remote:(if $remote_host == "" then null else {host:$remote_host,root:$remote_root} end),
      paths:{
        meta:{path:$meta_file,present:$meta_present},
        status_log:$status_log,
        worktree:{path:($worktree | if . == "" then null else . end),present:$worktree_present},
        home:{path:($home | if . == "" then null else . end),present:$home_present},
        report:{path:$report_file,present:$report_file_present}
      },
      secondmate_projects:($projects | if . == "" then [] else split(",") | map(gsub("^[[:space:]]+|[[:space:]]+$"; "")) | map(select(. != "")) end),
      current_state:($current_state + {observed_at:$observed_at,freshness:$freshness}),
      endpoint:{target:($target | if . == "" then null else . end),exists:$endpoint_exists,agent_alive:$agent_alive,
        status:(if $endpoint_exists == false then "absent"
                elif $agent_alive == "alive" or $agent_alive == "dead" then $agent_alive
                else "unknown" end),
        observed_at:$observed_at,freshness:$freshness},
      pr:{url:($pr | if . == "" then null else . end),source:$pr_source,head:($pr_head | if . == "" then null else . end)},
      hints:{
        pending_decision:any($open_decisions[]; .verb == "needs-decision"),
        blocked_event:any($open_decisions[]; .verb == "blocked"),
        open_decisions:$open_decisions,
        scout_report_present:$report_present,
        last_event_text:($status_log.last_event.raw // "")
      },
      actions:(
        if $kind == "secondmate" then
          {send:"bin/fm-send.sh fm-\($id) \u0027<request>\u0027",
           watch:"read status/doc return channel; do not routinely fm-peek a secondmate for answers",
           return_channel_note:"Secondmate answers come back through status/doc paths after a marked fm-send request."}
        else
          {watch:"bin/fm-peek.sh fm-\($id)",
           steer:"bin/fm-send.sh fm-\($id) \u0027<instruction>\u0027",
           return_channel_note:null}
        end)
    }'
}

# Rows are composed concurrently, up to FM_SNAPSHOT_LOCAL_READ_CONCURRENCY, as the
# serial per-task composition dominated refresh time on a loaded host. Each row
# lands in its own file under rows/, apart from the per-task observation files
# that share the task id as a prefix, and the sort by id keeps the output order
# deterministic.
write_tasks_manifest() {  # <manifest-path>
  local manifest=$1 meta id index=0
  local kind='' remote_host='' backend='' target='' status_log event_json='' open_decisions_tsv='' sep=''
  local js_state='' js_data='' js_tdir='' js_now='' js_id='' js_meta='' js_be='' js_tgt='' js_od=''
  snapshot_json_str_into js_state "$STATE"
  snapshot_json_str_into js_data "$DATA"
  snapshot_json_str_into js_tdir "$SNAPSHOT_TASK_DIR"
  snapshot_json_str_into js_now "$SNAPSHOT_NOW"
  {
    printf '{"state":%s,"data":%s,"task_dir":%s,"observed_at":%s,"tasks":[' \
      "$js_state" "$js_data" "$js_tdir" "$js_now"
    while [ "$index" -lt "$SNAPSHOT_TASK_META_COUNT" ]; do
      meta=${SNAPSHOT_TASK_METAS[index]}
      index=$((index + 1))
      snapshot_meta_id_into id "$meta"
      fm_meta_get_into kind "$meta" kind
      [ -n "$kind" ] || kind=ship
      fm_meta_get_into remote_host "$meta" remote_host
      if [ -n "$remote_host" ]; then
        fm_meta_get_into backend "$meta" remote_backend
        [ -n "$backend" ] || backend=unknown
        fm_meta_get_into target "$meta" remote_target
      else
        fm_backend_of_meta_into backend "$meta"
        fm_backend_target_of_meta_into target "$meta" "$backend"
      fi
      status_log="$SNAPSHOT_TASK_DIR/$id.status"
      status_event_json_into event_json "$status_log" "$STATE/$id.status"
      if [ -f "$SNAPSHOT_TASK_DIR/$id.open-decisions" ] && [ -r "$SNAPSHOT_TASK_DIR/$id.open-decisions" ] \
         && [ ! -L "$SNAPSHOT_TASK_DIR/$id.open-decisions" ] \
         && { open_decisions_tsv=$(<"$SNAPSHOT_TASK_DIR/$id.open-decisions"); } 2>/dev/null; then
        :
      else
        status_open_decisions_into open_decisions_tsv "$status_log" "$kind"
      fi
      snapshot_json_str_into js_id "$id"
      snapshot_json_str_into js_meta "$meta"
      snapshot_json_str_into js_be "$backend"
      snapshot_json_str_into js_tgt "$target"
      snapshot_json_str_into js_od "$open_decisions_tsv"
      printf '%s{"id":%s,"captured_meta":%s,"backend":%s,"target":%s,"event":%s,"open_decisions_tsv":%s}' \
        "$sep" "$js_id" "$js_meta" "$js_be" "$js_tgt" "$event_json" "$js_od"
      sep=','
    done
    printf ']}\n'
  } > "$manifest"
}

_snapshot_jq_is_real() {
  local jq_bin sig=''
  jq_bin=$(command -v jq 2>/dev/null) || return 1
  [ -f "$jq_bin" ] && [ -r "$jq_bin" ] || return 1
  IFS= read -r -n 2 sig < "$jq_bin" 2>/dev/null || true
  [ "$sig" != '#!' ]
}

task_json_lines() {
  local meta id index=0 rc=0
  if [ "$SNAPSHOT_TASK_META_COUNT" -eq 0 ]; then
    printf '[]\n'
    return 0
  fi
  if [ -r "$SCRIPT_DIR/fm-cpu-helper.py" ] && command -v python3 >/dev/null 2>&1 && _snapshot_jq_is_real; then
    local manifest="$SNAPSHOT_TASK_DIR/tasks-manifest.json" tasks_out="$SNAPSHOT_TASK_DIR/tasks-assembled.json"
    write_tasks_manifest "$manifest"
    if python3 "$SCRIPT_DIR/fm-cpu-helper.py" assemble-tasks "$manifest" "$tasks_out" 2>/dev/null && [ -f "$tasks_out" ]; then
      cat "$tasks_out"
      return 0
    fi
  fi
  index=0
  local -a row_files=()
  mkdir -p "$SNAPSHOT_TASK_DIR/rows" || { snapshot_task_cleanup; return 1; }
  snapshot_window_reset
  while [ "$index" -lt "$SNAPSHOT_TASK_META_COUNT" ]; do
    meta=${SNAPSHOT_TASK_METAS[index]}
    index=$((index + 1))
    snapshot_meta_id_into id "$meta"
    row_files[${#row_files[@]}]="$SNAPSHOT_TASK_DIR/rows/$id.json"
    snapshot_window_reap "$SNAPSHOT_READ_CONCURRENCY"
    task_row_json "$meta" > "$SNAPSHOT_TASK_DIR/rows/$id.json" &
    snapshot_window_add "$!"
  done
  snapshot_window_drain || rc=1
  if [ "$rc" -ne 0 ]; then
    snapshot_task_cleanup
    return 1
  fi
  if [ "${#row_files[@]}" -eq 0 ]; then
    jq -n '[]'
  else
    jq -s 'sort_by(.id)' "${row_files[@]}" || { snapshot_task_cleanup; return 1; }
  fi
}

# Main-home current-inventory validity: same orphan / unstructured-current checks
# used by secondmate_home_summary_json, without inventing live task rows.
# Meta inventory remains the sole source of live workers; this object only
# discloses backlog↔task inconsistency for renderers (Bearings omitted/gates).
main_inventory_json() {  # <backlog-json-file> <tasks-json-file>
  jq -n \
    --slurpfile backlog "$1" \
    --slurpfile tasks "$2" '
    ($backlog[0]) as $backlog
    | ($tasks[0]) as $tasks
    | ([ $backlog.records[]?
       | select((.state == "in_flight" or .state == "queued") and (.structured | not)) ]) as $unstructured_current
    | ([ $backlog.records[]?
         | select(.state == "in_flight" and .structured and .requires_child_metadata) ]) as $owned_in_flight
    | ([ $owned_in_flight[]
         | select(.id as $id | [$tasks[].id] | index($id) | not)
         | .id ]) as $orphan_in_flight
    | (($unstructured_current | length) == 0
       and ($orphan_in_flight | length) == 0) as $valid
    | (if ($unstructured_current | length) > 0 then "unstructured current backlog row"
       elif ($orphan_in_flight | length) > 0 then "in-flight backlog item has no child metadata"
       else null end) as $reason
    | {
        valid:$valid,
        reason:$reason,
        orphan_in_flight:$orphan_in_flight,
        unstructured_current_count:($unstructured_current | length)
      }'
}

# Project one home's canonical structured inventory into the bounded shape a
# validated parent read needs.
# This mode never reads parent events or terminal text and never aggregates
# nested secondmates.
secondmate_home_summary_json() {  # <backlog-json-file> <tasks-json-file> <skipped-stale-ids-json-file>
  # shellcheck source=bin/fm-landed-lib.sh
  # shellcheck disable=SC1091
  [ -n "${FM_LANDED_JQ_DEFS:-}" ] || . "$SCRIPT_DIR/fm-landed-lib.sh"
  jq -n \
    --arg generated "$SNAPSHOT_NOW" \
    --argjson generated_epoch "$SNAPSHOT_EPOCH" \
    --arg home "$FM_HOME" \
    --argjson child_n "$FM_SNAPSHOT_SECONDMATE_CHILDREN" \
    --argjson queued_n "$FM_SNAPSHOT_SECONDMATE_QUEUED" \
    --argjson decisions_n "$FM_SNAPSHOT_SECONDMATE_DECISIONS" \
    --argjson landed_n "$FM_SNAPSHOT_SECONDMATE_LANDED_PER_HOME" \
    --argjson skipped_stale "$SNAPSHOT_SKIPPED_STALE_COUNT" \
    --slurpfile backlog "$1" \
    --slurpfile tasks "$2" \
    --slurpfile skipped_stale_ids "$3" \
    --slurpfile contributions "$CONTRIBUTIONS_JSON_FILE" "$FM_LANDED_JQ_DEFS"'
    ($backlog[0]) as $backlog
    | ($tasks[0]) as $tasks
    | ($skipped_stale_ids[0]) as $skipped_ids
    | def trunc($n):
      tostring | gsub("\\s+"; " ")
      | if length > $n then .[:$n] + "…" else . end;
    def filed_epoch:
      (.since // null) as $filed
      | if ($filed | type) != "string" then null
        elif ($filed | test("T")) then try ($filed | fromdateiso8601) catch null
        else try (($filed + "T00:00:00Z") | fromdateiso8601) catch null end;
    def newest_filed_first:
      to_entries
      | sort_by((.value | filed_epoch) as $epoch
          | if $epoch == null then [1, 0, .key] else [0, -$epoch, .key] end)
      | map(.value);
    ([ $backlog.records[]?
       | select((.state == "in_flight" or .state == "queued") and (.structured | not)) ]) as $unstructured_current
    | ([ $backlog.records[]? | select(.state == "in_flight" and .structured) ]) as $owned_in_flight
    | ([ $backlog.records[]?
         | select(.structured and
             (.hold_bucket != null or .state == "queued" or
              (.state == "in_flight" and .current_role == "held"
               and (.id as $id
                    | any($tasks[]; .id == $id and .current_state.state == "working") | not)))) ]) as $queued_all
    | ([ $queued_all[]
         | select(.captain_actionable == true)
         | {id,key:.id,verb:"captain-hold",summary:(.title | trunc(160)),
            reason:(.hold_reason | trunc(160)),
             question:(.title + ": " + .hold_reason),
            hold_until:(.hold_until // null),
            hold_bucket:(.hold_bucket // null),
            hold_age_days:(.hold_age_days // null),source:"backlog"} ]) as $captain_holds_all
    | ([ $backlog.records[]? | select(landed_record)
         | {id:(.id | trunc(120)),title:(.title | trunc(120)),
            kind:((.kind // null) | if . == null then null else trunc(40) end),
            hold_kind:((.hold_kind // null) | if . == null then null else trunc(40) end),
            pr_url:((.pr_url // null) | if . == null then null else trunc(500) end),
            report_path:((.report_path // null) | if . == null then null else trunc(500) end),
            local_note:((.local_note // null) | if . == null then null else trunc(120) end),completion} ]
       | sort_by([(.completion.date // ""), .id]) | reverse) as $landed_all
    | ([ $tasks[] | select(.current_state.state == "unknown") ]) as $unknown_children
    | ([ $owned_in_flight[]
         | select(.requires_child_metadata)
         | select(.id as $id | ([$tasks[].id] + $skipped_ids) | index($id) | not) ]) as $orphan_in_flight
    | ([ $tasks[]
         | select(.kind != "secondmate")
         | select(.id as $id | [$owned_in_flight[].id] | index($id) | not)
         | {id,state:.current_state.state} ]) as $unowned_children
    | ([ $owned_in_flight[] as $work
         | $tasks[]
         | select(.kind != "secondmate")
         | select(.id == $work.id and (.current_state.state == "done" or .current_state.state == "failed"))
         | {id,state:.current_state.state} ]) as $terminal_in_flight
    | ([if $backlog.present != true then
          {kind:"missing_backlog",ids:[],reason:"missing structured backlog"}
        else empty end,
        if ($unstructured_current | length) > 0 then
          {kind:"unstructured_current",ids:[],reason:"unstructured current backlog row"}
        else empty end,
        if ($orphan_in_flight | length) > 0 then
          {kind:"orphan_in_flight",ids:($orphan_in_flight | map(.id)),
           reason:("in-flight backlog item has no child metadata: " + ($orphan_in_flight | map(.id) | join(", ")))}
        else empty end,
        if ($unowned_children | length) > 0 then
          {kind:"unowned_current",ids:($unowned_children | map(.id)),
           reason:("live child state has no in-flight backlog item: " +
                   ($unowned_children | map(.id + "=" + .state) | join(", ")))}
        else empty end,
        if ($terminal_in_flight | length) > 0 then
          {kind:"terminal_in_flight",ids:($terminal_in_flight | map(.id)),
           reason:("in-flight backlog item has terminal child state: " +
                   ($terminal_in_flight | map(.id + "=" + .state) | join(", ")))}
        else empty end]) as $strict_invalidities
    | ([ $owned_in_flight[] as $work
         | select($work.current_role != "program")
         | $tasks[]
         | select(.id == $work.id and .current_state.state == "working")
         | {id,kind,state:.current_state.state,
            repo:(($work.repo // .project // null) | if . == null then null else trunc(120) end),
            name:(($work.title // null) | if . == null then null else trunc(70) end),
            source:.current_state.source,
            doing:((.current_state.detail // "") | trunc(120))} ]) as $active_all
    | ($captain_holds_all
       + ([ $tasks[] as $t | ($t.hints.open_decisions // [])[]
            | {id:$t.id,key,verb,summary:(.summary | trunc(160)),reason:null,source:"status"} ])) as $decisions_all
    | ([ $queued_all[]
         | select((.unresolved_blocker_ids | length) > 0 or (.hold_reason != null and .hold_kind != null))
         | {id:(.id | trunc(120)),title:(.title | trunc(90)),
            blocked_by:((.unresolved_blocker_ids | join(",")) | if . == "" then null else trunc(120) end),
            blocked_by_ids:(.blocked_by_ids | map(trunc(120))),
            unresolved_blocker_ids:(.unresolved_blocker_ids | map(trunc(120))),
            reason:((.hold_reason // .blocked_reason // "blocked") | trunc(120)),source:"backlog"} ]
       + [ $owned_in_flight[] as $work
           | $tasks[]
           | select(.id == $work.id and (.current_state.state == "parked" or .current_state.state == "paused" or .current_state.state == "blocked"))
           | select(($work.hold_reason != null and $work.hold_kind != null) | not)
           | {id,title:((.backlog.title // .id) | trunc(90)),blocked_by:null,
              blocked_by_ids:[],unresolved_blocker_ids:[],
              reason:((.current_state.detail // .current_state.state) | trunc(120)),source:"child-state"} ]) as $holds_all
    | ($backlog.present == true
       and ($unstructured_current | length) == 0
       and ($unknown_children | length) == 0
       and ($orphan_in_flight | length) == 0
       and ($unowned_children | length) == 0
       and ($terminal_in_flight | length) == 0) as $valid
    | (if ($strict_invalidities | length) > 0 then $strict_invalidities[0].reason
       elif ($unknown_children | length) > 0 then
         "child current state unavailable: " + ($unknown_children | map(.id) | join(", "))
       else null end) as $reason
    | (if ($strict_invalidities | length) > 0 then $strict_invalidities[0] | del(.reason)
       elif ($unknown_children | length) > 0 then {kind:"child_current_unavailable",ids:($unknown_children | map(.id))}
       else {kind:null,ids:[]} end) as $invalidity
    | (if ($valid | not)
          and (($unknown_children | length) > 0
               or (["orphan_in_flight","unowned_current","terminal_in_flight"]
                   | index($invalidity.kind) | not))
       then "unknown"
       elif any($decisions_all[]; .verb == "needs-decision" or .verb == "captain-hold") then "captain_decision"
       elif ($active_all | length) > 0 then "active_child_work"
       elif ($holds_all | length) > 0 then "externally_held"
       else "no_active_work" end) as $state
    | {
        schema:"fm-secondmate-home-summary.v1",
        hold_classifier_schema:"fm-captain-hold-buckets.v1",
        contributions:$contributions[0],
        generated:$generated,
        generated_epoch:$generated_epoch,
        home:$home,
        valid:$valid,
        reason:$reason,
        invalidity:$invalidity,
        state:$state,
        active_children:$active_all[:$child_n],
        decisions_open:$decisions_all[:$decisions_n],
        holds:$holds_all[:$queued_n],
        queued:([$queued_all[] | {id:(.id | trunc(120)),title:(.title | trunc(120)),
          question:(if .hold_kind == "captain" then (.title + ": " + .hold_reason) else null end),
          blocked_by:((.blocked_by // null) | if . == null then null else trunc(120) end),
          blocked_by_ids:((.blocked_by_ids // []) | map(trunc(120))),
          unresolved_blocker_ids:((.unresolved_blocker_ids // []) | map(trunc(120))),
          blocked_reason:((.blocked_reason // null) | if . == null then null else trunc(160) end),
          hold_reason:((.hold_reason // null) | if . == null then null else trunc(160) end),
          hold_kind:((.hold_kind // null) | if . == null then null else trunc(40) end),
          hold_until:((.hold_until // null) | if . == null then null else trunc(40) end),
          hold_bucket:(.hold_bucket // null),
          hold_age_days:(.hold_age_days // null),
          captain_actionable:(.captain_actionable // false),
          repo:((.repo // null) | if . == null then null else trunc(120) end),
          kind:((.kind // null) | if . == null then null else trunc(40) end),
          since:((.since // null) | if . == null then null else trunc(40) end)}]
          | ((map(select(.captain_actionable != true)) | newest_filed_first)
             + (map(select(.captain_actionable == true)) | newest_filed_first))
          | .[:$queued_n]),
        landed:(if $landed_n == 0 then $landed_all else $landed_all[:$landed_n] end),
        endpoints:([$tasks[] | {id,state:.current_state.state,source:.current_state.source,
          endpoint:(.endpoint + {target:((.endpoint.target // null) | if . == null then null else trunc(240) end)})}][:$child_n]),
        counts:{
          active_children:($active_all | length),
          decisions_open:($decisions_all | length),
          holds:($holds_all | length),
          queued:($queued_all | length),
          landed:($landed_all | length),
          endpoints:($tasks | length),
          skipped_stale:$skipped_stale
        },
        omitted:[
          (if ($active_all | length) > $child_n then {surface:"active_children",count:(($active_all | length) - $child_n)} else empty end),
          (if ($decisions_all | length) > $decisions_n then {surface:"decisions_open",count:(($decisions_all | length) - $decisions_n)} else empty end),
          (if ($queued_all | length) > $queued_n then {surface:"queued",count:(($queued_all | length) - $queued_n)} else empty end),
          (if ($tasks | length) > $child_n then {surface:"endpoints",count:(($tasks | length) - $child_n)} else empty end),
          (if $landed_n > 0 and ($landed_all | length) > $landed_n then {surface:"landed",count:(($landed_all | length) - $landed_n)} else empty end),
          (if $skipped_stale > 0 then {surface:"stale_tasks",count:$skipped_stale} else empty end)
        ]
      }'
}

# Current registered-secondmate aggregation.
# The validated home summary is canonical.
# Parent status and bounded terminal capture remain untrusted supplemental evidence
# with explicit provenance, and can only produce a contradiction or unknown fallback.
FM_SNAPSHOT_SECONDMATE_LANDED_PER_HOME=${FM_SNAPSHOT_SECONDMATE_LANDED_PER_HOME:-10}
case "$FM_SNAPSHOT_SECONDMATE_LANDED_PER_HOME" in ''|*[!0-9]*) FM_SNAPSHOT_SECONDMATE_LANDED_PER_HOME=10 ;; esac

# GNU stat treats -f as a filesystem-report command, so a BSD-first fallback can
# pollute arithmetic input before failing. Select the platform syntax once.
if [ "$(uname 2>/dev/null || true)" = Darwin ]; then
  SNAPSHOT_STAT_STYLE=bsd
  file_mtime_epoch() { /usr/bin/stat -f '%m' "$1" 2>/dev/null || true; }
  file_mode_octal() { /usr/bin/stat -f '%Lp' "$1" 2>/dev/null || true; }
else
  SNAPSHOT_STAT_STYLE=gnu
  file_mtime_epoch() { stat -c '%Y' "$1" 2>/dev/null || true; }
  file_mode_octal() { stat -c '%a' "$1" 2>/dev/null || true; }
fi

registry_secondmates_json() {
  local reg="$DATA/secondmates.md" out rc reason mode script parse_filter output_filter
  if [ ! -f "$reg" ]; then
    jq -n --arg path "$reg" --arg observed "$SNAPSHOT_NOW" \
      '{present:false,available:true,complete:true,reason:null,provenance:"registered-table",path:$path,freshness:{status:"fresh",observed_at:$observed},records:[],input_truncated:false,records_truncated:false,reasons:[],lines_in_window:0,records_in_window:0}'
    return 0
  fi
  mode=$(file_mode_octal "$reg")
  if [ -z "$mode" ] || [ $((8#$mode & 0444)) -eq 0 ]; then
    jq -n --arg path "$reg" --arg observed "$SNAPSHOT_NOW" \
      --arg reason "registered secondmate table is unreadable" \
      '{present:true,available:false,complete:false,reason:$reason,provenance:"registered-table",path:$path,freshness:{status:"unavailable",observed_at:$observed},records:[],input_truncated:false,records_truncated:false,reasons:[$reason],lines_in_window:0,records_in_window:0}'
    return 0
  fi
  script=$(cat <<'BASH'
    f=$1
    max_lines=$2
    max_bytes=$3
    max_records=$4
    path=$5
    observed=$6
    parse_filter=$7
    output_filter=$8
    content=$(LC_ALL=C head -c "$((max_bytes + 1))" "$f" || exit 3; printf "\036") || exit 3
    content=${content%$'\036'}
    bytes=$(printf "%s" "$content" | LC_ALL=C wc -c | tr -d " ")
    byte_truncated=false
    if [ "$bytes" -gt "$max_bytes" ]; then
      byte_truncated=true
      content=$(printf "%s" "$content" | LC_ALL=C head -c "$max_bytes")
      complete=${content%$'\n'*}
      if [ "$complete" != "$content" ]; then
        content=$complete
      else
        content=
      fi
    fi
    if [ -n "$content" ]; then
      lines=$(printf "%s\n" "$content" | awk "END {print NR}")
    else
      lines=0
    fi
    line_truncated=false
    if [ "$lines" -gt "$max_lines" ]; then line_truncated=true; fi
    window=$(printf "%s\n" "$content" | LC_ALL=C head -n "$max_lines") || exit 3
    if [ -n "$window" ]; then
      lines_in_window=$(printf "%s\n" "$window" | awk "END {print NR}")
    else
      lines_in_window=0
    fi
    records=$(printf "%s\n" "$window" | jq -Rn "$parse_filter") || exit 3
    records_in_window=$(printf "%s" "$records" | jq "length") || exit 3
    records_truncated=false
    if [ "$records_in_window" -gt "$max_records" ]; then records_truncated=true; fi
    printf "%s" "$records" | jq \
      --arg path "$path" --arg observed "$observed" \
      --argjson byte_truncated "$byte_truncated" \
      --argjson line_truncated "$line_truncated" \
      --argjson records_truncated "$records_truncated" \
      --argjson lines_in_window "$lines_in_window" \
      --argjson records_in_window "$records_in_window" \
      --argjson max_records "$max_records" "$output_filter"
BASH
  )
  parse_filter=$(cat <<'JQ'
      [ inputs
        | select(startswith("- "))
        | (capture("^- (?<id>[^[:space:]]+)")?) as $id
        | select($id != null)
        | ([capture("^.*\\(host:[[:space:]]*(?<host>[^;)]*);[[:space:]]*root:[[:space:]]*(?<root>[^;)]*);[[:space:]]*home:[[:space:]]*(?<home>[^;)]*);[[:space:]]*scope:[[:space:]]*.*;[[:space:]]*projects:[[:space:]]*[^;)]*;[[:space:]]*added[[:space:]]+[0-9]{4}-[0-9]{2}-[0-9]{2}\\)[[:space:]]*$")?][0] // null) as $remote
        | ([capture("^.*\\(home:[[:space:]]*(?<home>[^;)]*);[[:space:]]*scope:[[:space:]]*.*;[[:space:]]*projects:[[:space:]]*[^;)]*;[[:space:]]*added[[:space:]]+[0-9]{4}-[0-9]{2}-[0-9]{2}\\)[[:space:]]*$")?][0] // null) as $local
        | ($local // $remote) as $route
        | (($local == null) and ($remote != null)) as $is_remote
        | {id:$id.id,home:($route.home // null),host:(if $is_remote then $remote.host else null end),root:(if $is_remote then $remote.root else null end),
           remote:$is_remote,registered:true,
           registry_error:(if $route == null or ($route.home | length) == 0 then "registry entry has no home" else null end)} ]
      | group_by(.id)
      | map(if length > 1 then .[0] + {registry_error:"duplicate secondmate id in registry"} else .[0] end)
JQ
  )
  output_filter=$(cat <<'JQ'
      {present:true,available:true,reason:null,provenance:"registered-table",path:$path,
       freshness:{status:"fresh",observed_at:$observed},
       records:(if length > $max_records then .[:$max_records] else . end),
       input_truncated:($byte_truncated or $line_truncated),records_truncated:$records_truncated,
       complete:(($byte_truncated or $line_truncated or $records_truncated) | not),
       reasons:[
         (if $byte_truncated then "byte_limit" else empty end),
         (if $line_truncated then "line_limit" else empty end),
         (if $records_truncated then "record_limit" else empty end)
       ],lines_in_window:$lines_in_window,records_in_window:$records_in_window}
JQ
  )
  out=$(fm_run_timed "$FM_SNAPSHOT_REGISTRY_TIMEOUT" bash -c "$script" \
    fm-secondmate-registry "$reg" "$FM_SNAPSHOT_REGISTRY_LINES" \
    "$FM_SNAPSHOT_REGISTRY_BYTES" "$FM_SNAPSHOT_REGISTRY_RECORDS" "$reg" "$SNAPSHOT_NOW" \
    "$parse_filter" "$output_filter" 2>/dev/null)
  rc=$?
  if [ "$rc" -eq 0 ] && printf '%s' "$out" | jq -e '
    .available == true and (.records | type) == "array"
  ' >/dev/null 2>&1; then
    printf '%s' "$out"
    return 0
  fi
  [ "$rc" -eq 124 ] && reason="registered secondmate table read timed out" \
    || reason="registered secondmate table is unreadable"
  jq -n --arg path "$reg" --arg observed "$SNAPSHOT_NOW" --arg reason "$reason" \
    '{present:true,available:false,complete:false,reason:$reason,provenance:"registered-table",path:$path,freshness:{status:"unavailable",observed_at:$observed},records:[],input_truncated:false,records_truncated:false,reasons:[$reason],lines_in_window:0,records_in_window:0}'
}

# The remote ledger collector is the one cross-home read path used by the
# default snapshot. It writes every remote result to a private file, launches
# all sampled homes together, and places the whole collector process group under
# fm-timeout-lib's single fleet-wide deadline. A timed-out child therefore cannot
# survive the snapshot and convoy a later read.
SNAPSHOT_COLLECT_DIR=
SNAPSHOT_SUMMARY_FILTER=
SNAPSHOT_CACHE_AVAILABLE=0
SNAPSHOT_COLLECTION_TIMED_OUT=0

summary_file_read() {  # <file> <expected-home> <output-file>
  local file=$1 home=$2 output=$3 captured bytes rc
  [ -f "$file" ] && [ ! -L "$file" ] || return 1
  captured=$(umask 077; mktemp "$SNAPSHOT_COLLECT_DIR/.selected-summary.XXXXXX") || return 1
  if ! LC_ALL=C head -c "$((FM_SNAPSHOT_SECONDMATE_MAX_BYTES + 1))" "$file" > "$captured"; then
    rm -f -- "$captured"
    return 1
  fi
  bytes=$(LC_ALL=C wc -c < "$captured" | tr -d ' ')
  case "$bytes" in
    ''|*[!0-9]*) rm -f -- "$captured"; return 1 ;;
  esac
  if [ "$bytes" -gt "$FM_SNAPSHOT_SECONDMATE_MAX_BYTES" ] \
    || ! jq -e -s --arg home "$home" -f "$SNAPSHOT_SUMMARY_FILTER" "$captured" >/dev/null 2>&1; then
    rm -f -- "$captured"
    return 1
  fi
  jq -c -s '.[0]' "$captured" > "$output"
  rc=$?
  rm -f -- "$captured"
  if [ "$rc" -ne 0 ]; then
    rm -f -- "$output"
    return "$rc"
  fi
  return 0
}


summary_file_oversized() {  # <file>
  local bytes
  [ -f "$1" ] && [ ! -L "$1" ] || return 1
  bytes=$(LC_ALL=C wc -c < "$1" | tr -d ' ')
  case "$bytes" in ''|*[!0-9]*) return 1 ;; esac
  [ "$bytes" -gt "$FM_SNAPSHOT_SECONDMATE_MAX_BYTES" ]
}

snapshot_cache_prepare() {
  local mode
  SNAPSHOT_CACHE_AVAILABLE=0
  if [ -e "$FM_SNAPSHOT_CACHE_DIR" ] || [ -L "$FM_SNAPSHOT_CACHE_DIR" ]; then
    [ -d "$FM_SNAPSHOT_CACHE_DIR" ] && [ ! -L "$FM_SNAPSHOT_CACHE_DIR" ] || return 1
    mode=$(file_mode_octal "$FM_SNAPSHOT_CACHE_DIR")
    case "$mode" in ''|*[!0-7]*) return 1 ;; esac
    [ $((8#$mode & 077)) -eq 0 ] || return 1
  else
    [ -d "$(dirname "$FM_SNAPSHOT_CACHE_DIR")" ] || return 1
    (umask 077; mkdir "$FM_SNAPSHOT_CACHE_DIR") 2>/dev/null || return 1
  fi
  SNAPSHOT_CACHE_AVAILABLE=1
}

snapshot_route_cache_path() {  # <id> <host> <home>
  local id=$1 host=$2 home=$3 key
  [ "$SNAPSHOT_CACHE_AVAILABLE" -eq 1 ] || return 1
  case "$id" in ''|.*|*[!A-Za-z0-9._-]*) return 1 ;; esac
  if command -v shasum >/dev/null 2>&1; then
    key=$(printf '%s\n%s\n%s\n' "$id" "$host" "$home" | shasum -a 256 | awk '{print $1}') || return 1
  elif command -v sha256sum >/dev/null 2>&1; then
    key=$(printf '%s\n%s\n%s\n' "$id" "$host" "$home" | sha256sum | awk '{print $1}') || return 1
  else
    return 1
  fi
  case "$key" in ''|*[!A-Fa-f0-9]*) return 1 ;; esac
  [ "${#key}" -eq 64 ] || return 1
  printf '%s/%s.json\n' "$FM_SNAPSHOT_CACHE_DIR" "$key"
}

snapshot_cache_store() {  # <summary-json-file> <destination>
  local summary_file=$1 destination=$2 tmp
  [ "$SNAPSHOT_CACHE_AVAILABLE" -eq 1 ] || return 1
  case "$destination" in "$FM_SNAPSHOT_CACHE_DIR"/*) ;; *) return 1 ;; esac
  [ ! -L "$destination" ] || return 1
  tmp=$(umask 077; mktemp "$FM_SNAPSHOT_CACHE_DIR/.summary.XXXXXX") || return 1
  if cp -- "$summary_file" "$tmp" && chmod 600 "$tmp" && mv -f -- "$tmp" "$destination"; then
    return 0
  fi
  rm -f -- "$tmp"
  return 1
}

prepare_remote_summary_collection() {  # <sampled-row-json-lines>
  local rows=$1 manifest collector row id home host cache_path remote_rows rc slot=0
  SNAPSHOT_COLLECT_DIR=$(umask 077; mktemp -d "${TMPDIR:-/tmp}/fm-fleet-ledgers.XXXXXX") || return 1
  SNAPSHOT_SUMMARY_FILTER="$SNAPSHOT_COLLECT_DIR/summary-filter.jq"
  cat > "$SNAPSHOT_SUMMARY_FILTER" <<'JQ'
length == 1 and (.[0] |
  .schema == "fm-secondmate-home-summary.v1"
  and .hold_classifier_schema == "fm-captain-hold-buckets.v1"
  and .home == $home
  and (.generated | type) == "string"
  and (.generated_epoch | type) == "number" and .generated_epoch >= 0 and (.generated_epoch | floor) == .generated_epoch
  and (.valid | type) == "boolean" and (.state | type) == "string"
  and (.invalidity | type) == "object" and (.invalidity.ids | type) == "array"
  and (.active_children | type) == "array" and (.decisions_open | type) == "array"
  and (.holds | type) == "array" and (.queued | type) == "array"
  and (.landed | type) == "array" and (.endpoints | type) == "array"
  and (.counts | type) == "object" and (.omitted | type) == "array"
  and ((if (.counts | has("skipped_stale")) then .counts.skipped_stale else 0 end) as $ss
    | ($ss | type) == "number" and $ss >= 0 and ($ss | floor) == $ss
    and ([.omitted[] | select(.surface == "stale_tasks") | .count]
         == (if $ss > 0 then [$ss] else [] end)))
)
JQ
  snapshot_cache_prepare || true
  manifest="$SNAPSHOT_COLLECT_DIR/manifest.jsonl"
  : > "$manifest"
  remote_rows=$(printf '%s\n' "$rows" | jq -c '
    select(.registered == true and .remote == true and (.registry_error // "") == "")
    | select((.id | type) == "string" and (.id | test("^[A-Za-z0-9][A-Za-z0-9._-]*$")))
    | select((.host | type) == "string" and (.host | length) > 0 and (.host | test("[[:cntrl:]]") | not))
    | select((.home | type) == "string" and (.home | startswith("/")) and (.home | test("[[:cntrl:]]") | not))') || return 1
  while IFS= read -r row; do
    [ -n "$row" ] || continue
    id=$(printf '%s' "$row" | jq -r '.id')
    home=$(printf '%s' "$row" | jq -r '.home')
    host=$(printf '%s' "$row" | jq -r '.host')
    cache_path=$(snapshot_route_cache_path "$id" "$host" "$home" 2>/dev/null || true)
    slot=$((slot + 1))
    jq -cn --arg id "$id" --arg home "$home" --arg cache "$cache_path" --argjson slot "$slot" \
      '{id:$id,home:$home,cache:$cache,slot:$slot}' >> "$manifest" || return 1
  done <<EOF
$remote_rows
EOF
  [ -s "$manifest" ] || return 0

  collector="$SNAPSHOT_COLLECT_DIR/collect.sh"
  cat > "$collector" <<'BASH'
#!/usr/bin/env bash
set -u
script_dir=$1
manifest=$2
out_dir=$3
filter=$4
max_bytes=$5

valid_summary() {  # <file> <home>
  local file=$1 home=$2 bytes
  [ -f "$file" ] && [ ! -L "$file" ] || return 1
  bytes=$(LC_ALL=C wc -c < "$file" | tr -d ' ')
  case "$bytes" in ''|*[!0-9]*) return 1 ;; esac
  [ "$bytes" -le "$max_bytes" ] || return 1
  jq -e -s --arg home "$home" -f "$filter" "$file" >/dev/null 2>&1
}

bounded_collect() {  # <output> <error> <command...>
  local output=$1 error=$2 producer_rc bytes
  shift 2
  "$@" 2> "$error" | LC_ALL=C head -c "$((max_bytes + 1))" > "$output"
  producer_rc=${PIPESTATUS[0]}
  bytes=$(LC_ALL=C wc -c < "$output" | tr -d ' ')
  case "$bytes" in ''|*[!0-9]*) return 1 ;; esac
  [ "$bytes" -le "$max_bytes" ] || return 75
  return "$producer_rc"
}

collect_one() {  # <manifest-row>
  local row=$1 id home cache slot fetch status
  id=$(printf '%s' "$row" | jq -r '.id') || return
  home=$(printf '%s' "$row" | jq -r '.home') || return
  cache=$(printf '%s' "$row" | jq -r '.cache') || return
  slot=$(printf '%s' "$row" | jq -r '.slot') || return
  fetch="$out_dir/$slot.fetch"
  status="$out_dir/$slot.status"
  if bounded_collect "$fetch" "$out_dir/$slot.fetch.err" \
      env FM_BLIP_READ=1 "$script_dir/fm-on.sh" "$id" fm-remote-file.sh get state/home-summary.json "$max_bytes" \
      && valid_summary "$fetch" "$home"; then
    printf 'fresh\n' > "$status"
    return
  fi
  if [ -n "$cache" ] && valid_summary "$cache" "$home"; then
    printf 'cached\n' > "$status"
    return
  fi
  printf 'failed\n' > "$status"
}

while IFS= read -r row; do
  [ -n "$row" ] || continue
  collect_one "$row" &
done < "$manifest"
wait
BASH
  chmod 700 "$collector"
  SNAPSHOT_COLLECTION_TIMED_OUT=0
  if fm_run_timed "$FM_SNAPSHOT_BUDGET" bash "$collector" \
      "$SCRIPT_DIR" "$manifest" "$SNAPSHOT_COLLECT_DIR" "$SNAPSHOT_SUMMARY_FILTER" \
      "$FM_SNAPSHOT_SECONDMATE_MAX_BYTES"; then
    :
  else
    rc=$?
    [ "$rc" -eq 124 ] && SNAPSHOT_COLLECTION_TIMED_OUT=1
  fi
  return 0
}

snapshot_summary_age() {  # <summary-json-file>
  local generated age
  generated=$(jq -r '.generated_epoch' "$1" 2>/dev/null || true)
  case "$generated" in ''|*[!0-9]*) printf 'null\n'; return ;; esac
  age=$((SNAPSHOT_EPOCH - generated))
  [ "$age" -lt 0 ] && age=0
  printf '%s\n' "$age"
}

snapshot_collection_cleanup() {
  [ -z "$SNAPSHOT_COLLECT_DIR" ] || rm -rf -- "$SNAPSHOT_COLLECT_DIR"
  SNAPSHOT_COLLECT_DIR=
  SNAPSHOT_SUMMARY_FILTER=
}
snapshot_cleanup() {
  snapshot_task_cleanup
  snapshot_collection_cleanup
  cleanup_json_files
}
trap 'rc=$?; snapshot_cleanup; snapshot_flight_finish "$rc"' EXIT

bounded_parent_activities_json() {  # <status-file>
  local f=$1 out rc reason script
  if [ ! -f "$f" ]; then
    jq -n '{records:[],available:true,input_truncated:false,retained_truncated:false,reasons:[],lines_in_window:0,records_in_window:0}'
    return 0
  fi
  script=$(cat <<'BASH'
    classify=$1
    f=$2
    max_lines=$3
    max_bytes=$4
    max_records=$5
    stat_style=$6
    . "$classify"
    if [ "$stat_style" = bsd ]; then
      size=$(/usr/bin/stat -f "%z" "$f" 2>/dev/null) || exit 3
    else
      size=$(stat -c "%s" "$f" 2>/dev/null) || exit 3
    fi
    content=$(LC_ALL=C tail -c "$max_bytes" "$f") || exit 3
    byte_truncated=false
    if [ "$size" -gt "$max_bytes" ]; then
      byte_truncated=true
      complete=${content#*$'\n'}
      if [ "$complete" != "$content" ]; then
        content=$complete
      else
        content=
      fi
    fi
    if [ -n "$content" ]; then
      lines_in_chunk=$(printf "%s\n" "$content" | awk "END {print NR}")
    else
      lines_in_chunk=0
    fi
    line_truncated=false
    if [ "$lines_in_chunk" -gt "$max_lines" ]; then line_truncated=true; fi
    window=$(printf "%s\n" "$content" | LC_ALL=C tail -n "$max_lines") || exit 3
    if [ -n "$window" ]; then
      lines_in_window=$(printf "%s\n" "$window" | awk "END {print NR}")
    else
      lines_in_window=0
    fi
    records=$(printf "%s\n" "$window" | status_open_activities - \
      | jq -R -s '[splits("\n") | select(length > 0)
          | (capture("^(?<key>[^\t]*)\t(?<verb>[^\t]*)\t(?<summary>.*)$")?)
          | select(. != null)]') || exit 3
    records_in_window=$(printf "%s" "$records" | jq "length") || exit 3
    retained_truncated=false
    if [ "$records_in_window" -gt "$max_records" ]; then retained_truncated=true; fi
    printf "%s" "$records" | jq \
      --argjson byte_truncated "$byte_truncated" \
      --argjson line_truncated "$line_truncated" \
      --argjson retained_truncated "$retained_truncated" \
      --argjson lines_in_window "$lines_in_window" \
      --argjson records_in_window "$records_in_window" \
      --argjson max_records "$max_records" '
        {records:(if length > $max_records then .[-$max_records:] else . end),
         available:true,
         input_truncated:($byte_truncated or $line_truncated),
         retained_truncated:$retained_truncated,
         reasons:[
           (if $byte_truncated then "byte_limit" else empty end),
           (if $line_truncated then "line_limit" else empty end),
           (if $retained_truncated then "activity_limit" else empty end)
         ],
         lines_in_window:$lines_in_window,
         records_in_window:$records_in_window}'
BASH
  )
  out=$(fm_run_timed "$FM_SNAPSHOT_PARENT_ACTIVITY_TIMEOUT" bash -c "$script" \
    fm-parent-activities "$SCRIPT_DIR/fm-classify-lib.sh" "$f" \
    "$FM_SNAPSHOT_PARENT_ACTIVITY_LINES" "$FM_SNAPSHOT_PARENT_ACTIVITY_BYTES" \
    "$FM_SNAPSHOT_PARENT_ACTIVITIES" "$SNAPSHOT_STAT_STYLE" 2>/dev/null)
  rc=$?
  if [ "$rc" -eq 0 ] && printf '%s' "$out" | jq -e '
    (.records | type) == "array" and (.available | type) == "boolean"
  ' >/dev/null 2>&1; then
    printf '%s' "$out"
    return 0
  fi
  [ "$rc" -eq 124 ] && reason="timeout" || reason="read_failed"
  jq -n --arg reason "$reason" \
    '{records:[],available:false,input_truncated:false,retained_truncated:false,reasons:[$reason],lines_in_window:0,records_in_window:0}'
}

terminal_evidence_json() {  # <parent-task-json> <event-note> <evidence-contradicts>
  local task=$1 note=$2 evidence_contradicts=$3 backend target exists expected out rc clean bytes lines seen=false contradiction=false reason='' remote_host id captured_meta
  backend=$(printf '%s' "$task" | jq -r '.backend // ""')
  target=$(printf '%s' "$task" | jq -r '.endpoint.target // ""')
  exists=$(printf '%s' "$task" | jq -r '.endpoint.exists // "unknown"')
  remote_host=$(printf '%s' "$task" | jq -r '.remote.host // ""')
  id=$(printf '%s' "$task" | jq -r '.id // ""')
  if [ -n "$remote_host" ]; then
    jq -n --arg observed "$SNAPSHOT_NOW" --arg reason "remote terminal evidence is not collected by the primary" \
      '{provenance:"remote-direct-report-terminal",trust:"untrusted-supplement",captured:false,observed_at:$observed,freshness:"not-collected",reason:$reason,lines:0,bytes:0,event_note_seen:false,contradiction:false}'
    return 0
  fi
  expected="fm-$id"
  if [ -z "$target" ] || [ "$exists" = false ]; then
    [ "$exists" = false ] && reason="recorded endpoint is absent" || reason="no recorded endpoint"
    jq -n --arg observed "$SNAPSHOT_NOW" --arg reason "$reason" \
      '{provenance:"parent-direct-report-terminal",trust:"untrusted-supplement",captured:false,observed_at:$observed,freshness:"unknown",reason:$reason,lines:0,bytes:0,event_note_seen:false,contradiction:false}'
    return 0
  fi
  captured_meta="$SNAPSHOT_TASK_DIR/$id.meta"
  if [ ! -f "$captured_meta" ] || ! snapshot_task_generation_is_current "$captured_meta" "$id"; then
    jq -n --arg observed "$SNAPSHOT_NOW" \
      '{provenance:"parent-direct-report-terminal",trust:"untrusted-supplement",captured:false,observed_at:$observed,freshness:"unknown",reason:"task generation changed during snapshot",lines:0,bytes:0,event_note_seen:false,contradiction:false}'
    return 0
  fi
  # shellcheck disable=SC2016 # Positional parameters expand inside the child bash, not here.
  out=$(fm_run_timed "$FM_SNAPSHOT_TERMINAL_TIMEOUT" bash -c \
    '. "$1"; fm_backend_capture "$2" "$3" "$4" "$5" | LC_ALL=C head -c "$6"; rc=${PIPESTATUS[0]}; [ "$rc" -eq 141 ] && rc=0; exit "$rc"' \
    fm-terminal-capture "$SCRIPT_DIR/fm-backend.sh" "$backend" "$target" "$FM_SNAPSHOT_TERMINAL_LINES" "$expected" "$FM_SNAPSHOT_TERMINAL_BYTES" 2>/dev/null)
  rc=$?
  if [ "$rc" -ne 0 ]; then
    [ "$rc" -eq 124 ] && reason="terminal capture timed out" || reason="terminal capture unavailable"
    jq -n --arg observed "$SNAPSHOT_NOW" --arg reason "$reason" \
      '{provenance:"parent-direct-report-terminal",trust:"untrusted-supplement",captured:false,observed_at:$observed,freshness:"unknown",reason:$reason,lines:0,bytes:0,event_note_seen:false,contradiction:false}'
    return 0
  fi
  if ! snapshot_task_generation_is_current "$captured_meta" "$id"; then
    jq -n --arg observed "$SNAPSHOT_NOW" \
      '{provenance:"parent-direct-report-terminal",trust:"untrusted-supplement",captured:false,observed_at:$observed,freshness:"unknown",reason:"task generation changed during snapshot",lines:0,bytes:0,event_note_seen:false,contradiction:false}'
    return 0
  fi
  clean=$(printf '%s' "$out" | tail -n "$FM_SNAPSHOT_TERMINAL_LINES" | LC_ALL=C head -c "$FM_SNAPSHOT_TERMINAL_BYTES")
  if command -v perl >/dev/null 2>&1; then
    clean=$(printf '%s' "$clean" | perl -pe 's/\e\[[0-?]*[ -\/]*[@-~]//g; s/[^\x09\x0A\x0D\x20-\x7E]//g')
  else
    clean=$(printf '%s' "$clean" | LC_ALL=C tr -cd '\11\12\15\40-\176')
  fi
  bytes=$(printf '%s' "$clean" | LC_ALL=C wc -c | tr -d ' ')
  if [ -n "$clean" ]; then
    lines=$(printf '%s\n' "$clean" | wc -l | tr -d ' ')
  else
    lines=0
  fi
  if [ -n "$note" ]; then
    case "$clean" in *"$note"*) seen=true ;; esac
  fi
  if [ "$seen" = true ] && [ "$evidence_contradicts" = true ]; then contradiction=true; fi
  jq -n \
    --arg observed "$SNAPSHOT_NOW" \
    --argjson lines "$lines" \
    --argjson bytes "$bytes" \
    --argjson seen "$seen" \
    --argjson contradiction "$contradiction" \
    '{provenance:"parent-direct-report-terminal",trust:"untrusted-supplement",captured:true,observed_at:$observed,freshness:"fresh",reason:null,lines:$lines,bytes:$bytes,event_note_seen:$seen,contradiction:$contradiction}'
}

parent_evidence_reconciliation_json() {  # <summary-json-file> <activities-json> <decisions-json>
  jq -n --slurpfile summary "$1" --argjson activities "$2" --argjson decisions "$3" '
    ($summary[0]) as $summary
    | (($summary.counts.skipped_stale // 0) == 0) as $no_skipped_stale
    |
    def keyed: . != null and . != "" and . != "default";
    def result($e; $matches; $complete; $surface):
      $e + {
        verdict:(if ($e.key | keyed | not) then "inconclusive"
                 elif ($matches | length) > 0 then "corroborates"
                 elif $complete then "contradicts"
                 else "inconclusive" end),
        compared_to:$surface,
        matched:(if ($e.key | keyed) then ($matches[0] // null) else null end)
      };
    ([ $activities[] as $e
       | if $e.verb == "working" then
           ([ $summary.active_children[]
              | select(if ($e.key | keyed) then .id == $e.key else true end)
              | {surface:"active_children",id,key:null,verb:"working"}]) as $matches
           | result($e; $matches;
               ($no_skipped_stale and $summary.counts.active_children == ($summary.active_children | length));
               "active_children")
         elif $e.verb == "paused" then
           ([ $summary.holds[]
              | select(if ($e.key | keyed) then .id == $e.key or .blocked_by == $e.key else true end)
              | {surface:"holds",id,key:(.blocked_by // null),verb:"paused"}]) as $matches
           | result($e; $matches;
               ($no_skipped_stale and $summary.counts.holds == ($summary.holds | length));
               "holds")
         else
           $e + {verdict:"inconclusive",compared_to:null,matched:null}
         end ]) as $activity_results
    | ([ $decisions[] as $e
         | if $e.verb == "needs-decision" then
             ([ $summary.decisions_open[]
                | select(.verb == "needs-decision")
                | select(if ($e.key | keyed) then .key == $e.key else true end)
                | {surface:"decisions_open",id,key,verb}]) as $matches
             | result($e; $matches;
                 ($no_skipped_stale and $summary.counts.decisions_open == ($summary.decisions_open | length));
                 "decisions_open")
           elif $e.verb == "blocked" then
             ([ $summary.decisions_open[]
                | select(.verb == "blocked")
                | select(if ($e.key | keyed) then .key == $e.key or .id == $e.key else true end)
                | {surface:"decisions_open",id,key,verb}]
              + [ $summary.holds[]
                  | select(if ($e.key | keyed) then .id == $e.key or .blocked_by == $e.key else true end)
                  | {surface:"holds",id,key:(.blocked_by // null),verb:"blocked"}]) as $matches
             | result($e; $matches;
                 ($no_skipped_stale
                  and $summary.counts.decisions_open == ($summary.decisions_open | length)
                  and $summary.counts.holds == ($summary.holds | length));
                 "decisions_open_or_holds")
           else
             $e + {verdict:"inconclusive",compared_to:null,matched:null}
           end ]) as $decision_results
    | {provenance:"parent-status-keyed-fold",trust:"untrusted-supplement",
       activities:$activity_results,decisions:$decision_results,
       contradiction:any(($activity_results + $decision_results)[]; .verdict == "contradicts"),
       inconclusive:any(($activity_results + $decision_results)[]; .verdict == "inconclusive")}'
}

secondmate_current_json() {  # <parent-tasks-json-file> <output-file>
  local tasks_file=$1 output_file=$2 registry_file union_file records_file rows total_registered total shown truncated
  local row id home host remote registered registry_error task sampled_spawn_gen status_file status_observation_file event_raw event_note event_age observed_epoch observed_age
  local activity_scan activities decisions reconciliation provenance freshness reason summary_file summary_sampled summary_valid summary_invalidity state terminal terminal_contradiction contradiction
  local summary_source summary_age summary_observed summary_freshness cache_path collection_status collection_slot summary_index=0
  local seen_homes=''
  if [ ! -f "$DATA/secondmates.md" ]; then
    local _sm_idx=0 _sm_kind _sm_any=0
    while [ "$_sm_idx" -lt "$SNAPSHOT_TASK_META_COUNT" ]; do
      fm_meta_get_into _sm_kind "${SNAPSHOT_TASK_METAS[_sm_idx]}" kind
      if [ "$_sm_kind" = secondmate ]; then _sm_any=1; break; fi
      _sm_idx=$((_sm_idx + 1))
    done
    if [ "$_sm_any" -eq 0 ]; then
      printf '{"registry":{"present":false,"available":true,"complete":true,"reason":null,"provenance":"registered-table","path":%s,"freshness":{"status":"fresh","observed_at":%s},"records":[],"input_truncated":false,"records_truncated":false,"reasons":[],"lines_in_window":0,"records_in_window":0},"records":[],"total_registered":0,"total":0,"shown":0,"truncated":0}\n' \
        "$(snapshot_json_str "$DATA/secondmates.md")" "$(snapshot_json_str "$SNAPSHOT_NOW")" > "$output_file"
      return 0
    fi
  fi
  registry_file="$JSON_TRANSPORT_DIR/secondmate-registry.json"
  union_file="$JSON_TRANSPORT_DIR/secondmate-union.json"
  records_file="$JSON_TRANSPORT_DIR/secondmate-records.jsonl"
  registry_secondmates_json > "$registry_file" || return 1
  jq -n --slurpfile registry "$registry_file" --slurpfile tasks "$tasks_file" '
    ($registry[0]) as $registry
    |
    ($tasks[0]) as $tasks
    |
    ($registry.records // []) as $registered
    | (($registered | map(.id)) // []) as $registered_ids
    | ([ $registered[] as $r
         | $r + {parent_task:([$tasks[] | select(.id == $r.id)][0] // null)} ]
       + [ $tasks[] | select(.kind == "secondmate") as $t
           | select(($registered_ids | index($t.id)) == null)
           | {id:$t.id,home:($t.paths.home.path // null),
              registered:(if $registry.complete == true then false else null end),
              registry_error:(if $registry.complete == true
                              then "secondmate metadata is not registered"
                              else "secondmate registration is unknown because the registry read is incomplete or unavailable" end),
              parent_task:$t} ])
    | sort_by(.id)
    | {registry:$registry,records:.}' > "$union_file" || return 1
  total_registered=$(jq '[.records[] | select(.registered)] | length' "$union_file")
  total=$(jq '.records | length' "$union_file")
  rows=$(jq -c --argjson cap "$FM_SNAPSHOT_SECONDMATES" '(if $cap == 0 then .records else .records[:$cap] end)[]' "$union_file")
  shown=$(printf '%s\n' "$rows" | grep -c . || true)
  truncated=$((total - shown))
  : > "$records_file"
  if [ -n "$rows" ]; then
    prepare_remote_summary_collection "$rows" || return 1
  fi

  while IFS= read -r row; do
    [ -n "$row" ] || continue
    id=$(printf '%s' "$row" | jq -r '.id')
    home=$(printf '%s' "$row" | jq -r '.home // ""')
    host=$(printf '%s' "$row" | jq -r '.host // ""')
    remote=$(printf '%s' "$row" | jq -r '.remote // false')
    registered=$(printf '%s' "$row" | jq -r '.registered')
    registry_error=$(printf '%s' "$row" | jq -r '.registry_error // ""')
    task=$(printf '%s' "$row" | jq -c '.parent_task // {}')
    sampled_spawn_gen=$(printf '%s' "$task" | jq -r '.spawn_gen // ""')
    status_file=$(printf '%s' "$task" | jq -r '.paths.status_log.path // ""')
    status_observation_file=
    if [ -n "$status_file" ]; then status_observation_file="$SNAPSHOT_TASK_DIR/$id.status"; fi
    event_raw=$(printf '%s' "$task" | jq -r '.paths.status_log.last_event.raw // ""')
    event_note=$(printf '%s' "$task" | jq -r '.paths.status_log.last_event.note // ""')
    activity_scan=$(bounded_parent_activities_json "$status_observation_file")
    activities=$(printf '%s' "$activity_scan" | jq -c '.records')
    decisions=$(printf '%s' "$task" | jq -c '.hints.open_decisions // []')
    event_age=$(printf '%s' "$task" | jq -r '.paths.status_log.last_event.age_seconds // "null"')
    observed_epoch=$(file_mtime_epoch "$status_observation_file")
    observed_age=null
    if [ -n "$observed_epoch" ]; then
      observed_age=$((SNAPSHOT_EPOCH - observed_epoch))
      [ "$observed_age" -lt 0 ] && observed_age=0
    fi

    reason=$registry_error
    summary_index=$((summary_index + 1))
    summary_file="$SNAPSHOT_COLLECT_DIR/selected-summary-$summary_index.json"
    printf '{}\n' > "$summary_file" || return 1
    summary_sampled=false
    summary_valid=false
    if [ -z "$reason" ] && [ -z "$home" ]; then reason="no recorded secondmate home"; fi
    if [ -z "$reason" ]; then
      case "$home" in
        /*) : ;;
        *) reason="invalid home: registered path is not absolute" ;;
      esac
    fi
    if [ -z "$reason" ]; then
      if [ "$remote" = true ]; then
        [ -n "$host" ] || reason="invalid remote route: missing SSH host"
        case " $seen_homes " in
          *" $host:$home "*) reason="invalid home: duplicate resolved remote route" ;;
          *) seen_homes="$seen_homes $host:$home" ;;
        esac
      else
        # shellcheck source=bin/fm-ff-lib.sh
        # shellcheck disable=SC1091
        declare -F validate_secondmate_home >/dev/null 2>&1 || . "$SCRIPT_DIR/fm-ff-lib.sh"
        if ! validate_secondmate_home "$id" "$home" 2>/dev/null; then
          reason="invalid home: $VALIDATION_ERROR"
        else
          home=$VALIDATED_HOME
          case " $seen_homes " in
            *" local:$home "*) reason="invalid home: duplicate resolved home route" ;;
            *) seen_homes="$seen_homes local:$home" ;;
          esac
        fi
      fi
    fi
    summary_source=
    summary_age=0
    summary_observed=$SNAPSHOT_NOW
    summary_freshness=fresh
    if [ -z "$reason" ]; then
      if [ "$remote" = true ]; then
        cache_path=$(snapshot_route_cache_path "$id" "$host" "$home" 2>/dev/null || true)
        collection_slot=$(jq -r --arg id "$id" 'select(.id == $id) | .slot' "$SNAPSHOT_COLLECT_DIR/manifest.jsonl" 2>/dev/null | head -1)
        collection_status=$(cat "$SNAPSHOT_COLLECT_DIR/$collection_slot.status" 2>/dev/null || true)
        if summary_file_read "$SNAPSHOT_COLLECT_DIR/$collection_slot.fetch" "$home" "$summary_file"; then
          summary_source='remote-ledger'
          [ -z "$cache_path" ] || snapshot_cache_store "$summary_file" "$cache_path" || true
        elif [ -n "$cache_path" ] && summary_file_read "$cache_path" "$home" "$summary_file"; then
          summary_source='remote-ledger-cache'
          summary_freshness=cached
        elif summary_file_oversized "$SNAPSHOT_COLLECT_DIR/$collection_slot.fetch"; then
          reason="structured home ledger exceeded byte limit and no valid cached copy is available"
        elif [ "$SNAPSHOT_COLLECTION_TIMED_OUT" -eq 1 ] && [ -z "$collection_status" ]; then
          reason="structured home ledger collection timed out and no valid cached copy is available"
        else
          reason="structured home ledger is missing, unreadable, or invalid and no valid cached copy is available"
        fi
      elif summary_file_read "$home/state/home-summary.json" "$home" "$summary_file"; then
        summary_source='local-ledger'
      elif summary_file_oversized "$home/state/home-summary.json"; then
        reason="structured home ledger exceeded byte limit"
      else
        reason="structured home ledger is missing, unreadable, or invalid"
      fi
      if [ -z "$reason" ]; then
        summary_age=$(snapshot_summary_age "$summary_file")
        summary_observed=$(jq -r '.generated' "$summary_file")
      fi
    fi
    if [ -z "$reason" ]; then
      summary_sampled=true
      summary_valid=$(jq -r '.valid' "$summary_file")
      if [ "$summary_valid" != true ]; then
        summary_invalidity=$(jq -r '.invalidity.kind // "unknown"' "$summary_file")
        case "$summary_invalidity" in
          child_current_unavailable|orphan_in_flight|unowned_current|terminal_in_flight) : ;;
          *) reason="structured home state invalid" ;;
        esac
      fi
    fi

    if [ -z "$reason" ]; then
      state=$(jq -r '.state' "$summary_file")
      reconciliation=$(parent_evidence_reconciliation_json "$summary_file" "$activities" "$decisions")
      contradiction=$(printf '%s' "$reconciliation" | jq -r '.contradiction')
      terminal_contradiction=$(printf '%s' "$reconciliation" | jq -r --arg note "$event_note" '
        any(.activities[]; .verdict == "contradicts" and .summary == $note)')
      if [ "$terminal_contradiction" = true ]; then
        terminal=$(terminal_evidence_json "$task" "$event_note" true)
      else
        terminal=$(jq -n --arg observed "$SNAPSHOT_NOW" \
          '{provenance:"parent-direct-report-terminal",trust:"untrusted-supplement",captured:false,observed_at:$observed,freshness:"not-collected",reason:"no useful contradiction check",lines:0,bytes:0,event_note_seen:false,contradiction:false}')
      fi
      if printf '%s' "$terminal" | jq -e '.contradiction == true' >/dev/null; then contradiction=true; fi
      jq -n \
        --arg id "$id" --arg home "$home" --arg host "$host" --argjson remote "$remote" --arg state "$state" --arg observed "$summary_observed" \
        --arg summary_source "$summary_source" --arg summary_freshness "$summary_freshness" --argjson summary_age "$summary_age" \
        --arg spawn_gen "$sampled_spawn_gen" \
        --argjson registered "$registered" --slurpfile summary "$summary_file" --argjson summary_valid "$summary_valid" --argjson decisions "$decisions" \
        --argjson activities "$activities" --argjson activity_scan "$activity_scan" \
        --argjson reconciliation "$reconciliation" --argjson terminal "$terminal" --argjson contradiction "$contradiction" \
        --arg event_raw "$event_raw" --arg event_note "$event_note" --argjson event_age "$event_age" '
        ($summary[0]) as $summary
        |
        {id:$id,home:$home,host:($host | if . == "" then null else . end),remote:$remote,registered:$registered,
         spawn_gen:($spawn_gen | if . == "" then null else . end),
         current:{state:$state,reason:(if $summary_valid then null else "structured home state invalid: " + ($summary.reason // "unknown reason") end)},invalidity:$summary.invalidity,
         reconcile_inventory:$summary.invalidity,
         provenance:{selected:"structured-home",structured_home:$home,summary_source:$summary_source,summary_valid:$summary_valid,
           trust:(if $summary_valid then "complete" else "partial-structured" end),parent_event_role:"historical-only"},
         freshness:{status:$summary_freshness,observed_at:$observed,age_seconds:$summary_age},
         active_children:$summary.active_children,
         decisions_open:$summary.decisions_open,holds:$summary.holds,queued:$summary.queued,
         contributions:($summary.contributions // null),
         landed:$summary.landed,endpoints:$summary.endpoints,counts:$summary.counts,omitted:$summary.omitted,
         parent_event:{raw:$event_raw,note:$event_note,age_seconds:$event_age,open_activities:$activities,open_decisions:$decisions,activity_scan:$activity_scan,reconciliation:$reconciliation},
         terminal_evidence:$terminal,contradiction:$contradiction}' >> "$records_file" || return 1
    else
      if [ -n "$event_raw" ]; then
        provenance='parent-event-fallback'
        freshness=historical-event
      else
        provenance=unknown
        freshness=unknown
      fi
      if [ -n "$event_raw" ]; then
        terminal=$(terminal_evidence_json "$task" "$event_note" false)
      else
        terminal=$(jq -n --arg observed "$SNAPSHOT_NOW" \
          '{provenance:"parent-direct-report-terminal",trust:"untrusted-supplement",captured:false,observed_at:$observed,freshness:"not-collected",reason:"no parent event to compare",lines:0,bytes:0,event_note_seen:false,contradiction:false}')
      fi
      jq -n \
        --arg id "$id" --arg home "$home" --arg host "$host" --argjson remote "$remote" --arg reason "$reason" --arg observed "$SNAPSHOT_NOW" \
        --arg spawn_gen "$sampled_spawn_gen" \
        --arg provenance "$provenance" --arg freshness "$freshness" --arg event_raw "$event_raw" --arg event_note "$event_note" \
        --argjson registered "$registered" --argjson event_age "$event_age" --argjson observed_age "$observed_age" --argjson activities "$activities" --argjson activity_scan "$activity_scan" \
        --argjson decisions "$decisions" --argjson terminal "$terminal" --slurpfile summary "$summary_file" --argjson summary_sampled "$summary_sampled" '
        ($summary[0]) as $summary
        |
        {id:$id,home:($home | if . == "" then null else . end),host:($host | if . == "" then null else . end),remote:$remote,registered:$registered,
         spawn_gen:($spawn_gen | if . == "" then null else . end),
         current:{state:"unknown",reason:(if $summary_sampled then "structured home state invalid: " + ($summary.reason // "unknown reason") else $reason end)},invalidity:null,
         reconcile_inventory:(if $summary_sampled then $summary.invalidity else null end),
         provenance:{selected:$provenance,structured_home:($home | if . == "" then null else . end),parent_event_role:"fallback-only-not-current"},
         freshness:{status:$freshness,observed_at:$observed,age_seconds:$observed_age},
         active_children:[],decisions_open:[],holds:[],queued:[],landed:[],endpoints:[],counts:{active_children:0,decisions_open:0,holds:0,queued:0,landed:0,endpoints:0},omitted:[],
         parent_event:{raw:$event_raw,note:$event_note,age_seconds:$event_age,open_activities:$activities,open_decisions:$decisions,activity_scan:$activity_scan},
         terminal_evidence:$terminal,contradiction:false}' >> "$records_file" || return 1
    fi
  done <<EOF
$rows
EOF
  snapshot_collection_cleanup
  jq -s \
    --slurpfile registry "$registry_file" \
    --argjson total_registered "$total_registered" \
    --argjson total "$total" \
    --argjson shown "$shown" \
    --argjson truncated "$truncated" \
    '{registry:$registry[0],records:.,total_registered:$total_registered,total:$total,shown:$shown,truncated:$truncated}' \
    "$records_file" > "$output_file"
}

secondmate_landed_from_current_json() {  # <secondmate-current-json-file> <output-file>
  if [ -f "$1" ]; then
    local _raw
    _raw=$(< "$1")
    case "$_raw" in
      *'"records":[],"total_registered":0,"total":0,"shown":0,"truncated":0}')
        printf '{"records":[],"truncated":[],"unreadable":[],"partial":[]}\n' > "$2"
        return 0
        ;;
    esac
  fi
  jq -n --slurpfile current "$1" '
    ($current[0]) as $current
    |
    {records:[ $current.records[]
      | select(.provenance.selected == "structured-home") as $mate
      | $mate.landed[]
      | . + {home:$mate.home,home_id:$mate.id}],
     truncated:[ $current.records[]
       | select(.provenance.selected == "structured-home" and (.counts.landed > (.landed | length)))
       | .home],
     unreadable:[ $current.records[]
       | select(.current.state == "unknown" and .provenance.selected != "structured-home")
       | .home // ("<" + .id + ": unavailable>")],
     partial:[ $current.records[]
       | select(.provenance.selected == "structured-home" and .provenance.trust == "partial-structured")
       | .home // ("<" + .id + ": partial>")]}
    | .records |= sort_by([(.completion.date // ""), .id]) | .records |= reverse' > "$2"
}

scout_report_lines() {
  local found
  if [ ! -d "$DATA" ]; then
    printf '[]\n'
    return 0
  fi
  # find prints each match as <data>/<id>/report.md, so the id is the
  # second-to-last path component.
  found=$(LC_ALL=C find "$DATA" -mindepth 2 -maxdepth 2 -type f -name report.md -print)
  if [ -z "$found" ]; then
    printf '[]\n'
    return 0
  fi
  printf '%s\n' "$found" \
    | sort \
    | jq -R -n '[inputs | {id:(split("/") | .[-2]), path:.}] | sort_by(.id)'
}

JSON_TRANSPORT_DIR=$(umask 077; mktemp -d "${TMPDIR:-/tmp}/fm-fleet-snapshot.XXXXXX") \
  || { echo "fm-fleet-snapshot: temporary transport directory creation failed" >&2; exit 1; }
BACKLOG_JSON_FILE="$JSON_TRANSPORT_DIR/backlog.json"
TASKS_JSON_FILE="$JSON_TRANSPORT_DIR/tasks.json"
MAIN_INVENTORY_JSON_FILE="$JSON_TRANSPORT_DIR/main-inventory.json"
SCOUT_REPORTS_JSON_FILE="$JSON_TRANSPORT_DIR/scout-reports.json"
SECONDMATE_CURRENT_JSON_FILE="$JSON_TRANSPORT_DIR/secondmate-current.json"
SECONDMATE_LANDED_JSON_FILE="$JSON_TRANSPORT_DIR/secondmate-landed.json"

snapshot_stage backlog
if [ "$OUTPUT_MODE" != contribution-input ]; then
  snapshot_capture_tasks || { echo "fm-fleet-snapshot: task capture failed" >&2; exit 1; }
fi
_backlog_inited=0
if [ -r "$SCRIPT_DIR/fm-cpu-helper.py" ] && command -v python3 >/dev/null 2>&1; then
  if [ "$OUTPUT_MODE" = contribution-input ] || [ "$OUTPUT_MODE" = secondmate-home-summary ]; then
    if python3 "$SCRIPT_DIR/fm-cpu-helper.py" snapshot-init \
        "$BACKLOG" "$SNAPSHOT_TODAY" "$SNAPSHOT_NOW" "$FM_SNAPSHOT_UNDATED_HOLD_AGE_DAYS" \
        "$BACKLOG_JSON_FILE" 2>/dev/null && [ -f "$BACKLOG_JSON_FILE" ]; then
      _backlog_inited=1
    fi
  else
    _prep_cfg="$JSON_TRANSPORT_DIR/prep-cfg.json"
    _pre_git="$JSON_TRANSPORT_DIR/git-heads.tsv"
    _pre_panes="$JSON_TRANSPORT_DIR/tmux-panes.list"
    _pre_tail_dir="$JSON_TRANSPORT_DIR/tmux-tail40"
    _pre_nm_dir=''
    if [ "${FM_CREW_STATE_NO_SNAPSHOT:-0}" != 1 ] \
      && fm_nm_snapshot_ttl_positive \
      && [ ! -f "$CONFIG/nm-home-resolver" ] \
      && [ -r "${FM_NM_SNAPSHOT_PY:-}" ]; then
      if [ -n "${FM_NM_BATCH_OUT_DIR:-}" ] && [ ! -L "$FM_NM_BATCH_OUT_DIR" ]; then
        _pre_nm_dir=$FM_NM_BATCH_OUT_DIR
      else
        _pre_nm_dir="$JSON_TRANSPORT_DIR/nm-batch"
      fi
    fi
    _pre_runs_limit=${FM_CREW_STATE_RUNS_LIMIT:-200}
    case "$_pre_runs_limit" in ''|*[!0-9]*) _pre_runs_limit=200 ;; esac
    _pre_pane_t=${FM_CREW_STATE_PANE_TIMEOUT:-3}
    case "$_pre_pane_t" in ''|*[!0-9]*|0) _pre_pane_t=3 ;; esac
    [ "$_pre_pane_t" -le "$FM_SNAPSHOT_CREW_STATE_TIMEOUT" ] || _pre_pane_t=$FM_SNAPSHOT_CREW_STATE_TIMEOUT
    _wt_json='' _wt_sep=''
    _nm_lines_json='' _nm_sep='' _nm_db=''
    _tmux_tgts_json='' _tmux_sep=''
    _need_pre_tmux=0
    _init_rem='' _init_wt='' _init_id='' _init_kind='' _init_br='' _init_be='' _init_tgt='' _js_tmp='' _js_tmp2=''
    for _init_meta in ${SNAPSHOT_TASK_METAS[@]+"${SNAPSHOT_TASK_METAS[@]}"}; do
      snapshot_meta_id_into _init_id "$_init_meta"
      fm_meta_get_into _init_rem "$_init_meta" remote_host
      [ -z "$_init_rem" ] || continue
      fm_meta_get_into _init_kind "$_init_meta" kind
      [ -n "$_init_kind" ] || _init_kind=ship
      fm_meta_get_into _init_wt "$_init_meta" worktree
      fm_meta_get_into _init_br "$_init_meta" branch
      if [ -n "$_init_wt" ] && [ -d "$_init_wt" ]; then
        snapshot_json_str_into _js_tmp "$_init_wt"
        _wt_json="${_wt_json}${_wt_sep}${_js_tmp}"
        _wt_sep=','
        if [ -n "$_pre_nm_dir" ] && [ "$_init_kind" = ship ] && [ -n "$_init_br" ]; then
          case "$_init_id" in
            ''|*[!A-Za-z0-9_-]*) ;;
            *)
              case "$_init_wt$_init_br" in
                *$'\t'*|*$'\n'*|*$'\r'*) ;;
                *)
                  _init_db=$(fm_nm_state_db "$_init_wt")
                  case "$_init_db" in
                    *$'\t'*|*$'\n'*|*$'\r'*) ;;
                    *)
                      if [ -f "$_init_db" ] && [ -r "$_init_db" ]; then
                        snapshot_json_str_into _js_tmp "${_init_id}	${_init_wt}	${_init_br}	${_init_db}	${_pre_runs_limit}"
                        _nm_lines_json="${_nm_lines_json}${_nm_sep}${_js_tmp}"
                        # One batch, one snapshot file: several databases in one
                        # batch keep the per-home file (an empty database path).
                        [ -n "$_nm_sep" ] || _nm_db=$_init_db
                        [ "$_nm_db" = "$_init_db" ] || _nm_db=''
                        _nm_sep=','
                      fi
                      ;;
                  esac
                  ;;
              esac
              ;;
          esac
        fi
      fi
      fm_backend_of_meta_into _init_be "$_init_meta"
      if [ "$_init_be" = tmux ]; then
        _need_pre_tmux=1
        fm_backend_target_of_meta_into _init_tgt "$_init_meta" "$_init_be"
        if [ -n "$_init_tgt" ]; then
          snapshot_json_str_into _js_tmp "$_init_id"
          snapshot_json_str_into _js_tmp2 "$_init_tgt"
          _tmux_tgts_json="${_tmux_tgts_json}${_tmux_sep}{\"id\":${_js_tmp},\"target\":${_js_tmp2}}"
          _tmux_sep=','
        fi
      fi
    done
    _js_bl='' _js_td='' _js_nw='' _js_ob='' _js_og='' _js_nm_sc='' _js_nm_sf='' _js_nm_od='' _js_tp='' _js_tt=''
    snapshot_json_str_into _js_bl "$BACKLOG"
    snapshot_json_str_into _js_td "$SNAPSHOT_TODAY"
    snapshot_json_str_into _js_nw "$SNAPSHOT_NOW"
    snapshot_json_str_into _js_ob "$BACKLOG_JSON_FILE"
    snapshot_json_str_into _js_og "$_pre_git"
    _nm_block='null'
    if [ -n "$_nm_lines_json" ]; then
      snapshot_json_str_into _js_nm_sc "$FM_NM_SNAPSHOT_PY"
      snapshot_json_str_into _js_nm_sf "$(fm_nm_status_snapshot_path "$STATE" "$_nm_db")"
      snapshot_json_str_into _js_nm_od "$_pre_nm_dir"
      _nm_block="{\"script\":${_js_nm_sc},\"snapshot_file\":${_js_nm_sf},\"schema_ver\":${FM_NM_SNAPSHOT_SCHEMA_VERSION},\"user_ver\":${FM_NM_SQLITE_USER_VERSION},\"ttl\":\"${FM_NM_SNAPSHOT_TTL}\",\"out_dir\":${_js_nm_od},\"lines\":[${_nm_lines_json}]}"
    fi
    _tmux_block='null'
    if [ "$_need_pre_tmux" -eq 1 ]; then
      snapshot_json_str_into _js_tp "$_pre_panes"
      snapshot_json_str_into _js_tt "$_pre_tail_dir"
      _tmux_block="{\"out_panes\":${_js_tp},\"tail40_dir\":${_js_tt},\"endpoint_timeout\":${FM_SNAPSHOT_ENDPOINT_TIMEOUT},\"pane_timeout\":${_pre_pane_t},\"targets\":[${_tmux_tgts_json}]}"
    fi
    printf '{"backlog_path":%s,"today":%s,"now":%s,"age_days":%d,"deadline_secs":%d,"out_backlog":%s,"out_git":%s,"worktrees":[%s],"nm_batch":%s,"tmux":%s}\n' \
      "$_js_bl" "$_js_td" "$_js_nw" "$FM_SNAPSHOT_UNDATED_HOLD_AGE_DAYS" "$FM_SNAPSHOT_CREW_STATE_TIMEOUT" \
      "$_js_ob" "$_js_og" "$_wt_json" "$_nm_block" "$_tmux_block" > "$_prep_cfg"
    if fm_run_timed_cmd "$FM_SNAPSHOT_CREW_STATE_TIMEOUT" python3 "$SCRIPT_DIR/fm-cpu-helper.py" snapshot-prep "$_prep_cfg" 2>/dev/null \
        && [ -f "$BACKLOG_JSON_FILE" ]; then
      _backlog_inited=1
      [ ! -f "$_pre_git" ] || SNAPSHOT_PRE_GIT_FILE=$_pre_git
      [ -z "$_pre_nm_dir" ] || [ ! -d "$_pre_nm_dir" ] || SNAPSHOT_PRE_NM_BATCH_DIR=$_pre_nm_dir
      [ ! -f "$_pre_panes" ] || SNAPSHOT_PRE_TMUX_PANES_FILE=$_pre_panes
      [ ! -d "$_pre_tail_dir" ] || SNAPSHOT_PRE_TMUX_TAIL40_DIR=$_pre_tail_dir
    fi
  fi
fi
if [ "$_backlog_inited" -eq 0 ]; then
  BACKLOG_JSON=$(backlog_json) || { echo "fm-fleet-snapshot: backlog read failed" >&2; exit 1; }
  printf '%s\n' "$BACKLOG_JSON" > "$BACKLOG_JSON_FILE" \
    || { echo "fm-fleet-snapshot: temporary backlog file write failed" >&2; exit 1; }
fi
contribution_tasks_json() {
  local meta record id merge_authority kind='' pr='' pr_head='' out='[' sep=''
  local js_id='' js_kind='' js_pr='' js_head='' js_ma=''
  local resolved_ma=0 cached_ma=unknown
  local -a metas=()
  if [ "$OUTPUT_MODE" = secondmate-home-summary ]; then
    metas=(${SNAPSHOT_TASK_METAS[@]+"${SNAPSHOT_TASK_METAS[@]}"})
  else
    if snapshot_path_absent_proven "$STATE"; then
      metas=()
    else
      [ -d "$STATE" ] && [ -r "$STATE" ] && [ -x "$STATE" ] || return 1
      metas=("$STATE"/*.meta)
    fi
  fi
  for meta in ${metas[@]+"${metas[@]}"}; do
    snapshot_meta_id_into id "$meta"
    for record in "$meta" "$STATE/$id.meta"; do
      if [ -L "$record" ]; then
        [ -e "$record" ] && continue 2
        printf 'fm-fleet-snapshot: invalid symlinked metadata record: %s\n' "$record" >&2
        return 1
      fi
      if snapshot_path_absent_proven "$record"; then
        continue 2
      fi
      [ -f "$record" ] && [ -r "$record" ] || return 1
    done
    # Merge authority is a home-level posture (state/.afk-contract); resolve it
    # once per pass rather than re-validating the away record for every task.
    if [ "$resolved_ma" -eq 0 ]; then
      if fm_merge_authority_resolve "$FM_HOME" "$STATE" "$meta" "$id"; then
        cached_ma=$FM_MERGE_AUTHORITY
      else
        cached_ma=unknown
      fi
      resolved_ma=1
    fi
    merge_authority=$cached_ma
    fm_meta_get_into kind "$meta" kind
    fm_meta_get_into pr "$meta" pr
    fm_meta_get_into pr_head "$meta" pr_head
    snapshot_json_str_into js_id "$id"
    snapshot_json_str_into js_kind "$kind"
    snapshot_json_str_into js_pr "$pr"
    snapshot_json_str_into js_head "$pr_head"
    snapshot_json_str_into js_ma "$merge_authority"
    out="${out}${sep}{\"id\":${js_id},\"kind\":${js_kind},\"pr\":{\"url\":${js_pr},\"head\":${js_head}},\"merge_authority\":${js_ma}}"
    sep=','
  done
  printf '%s]\n' "$out"
}

if [ "$OUTPUT_MODE" = contribution-input ]; then
  # Reuse the canonical backlog parser, without observing workers or other homes.
  # The backlog JSON can exceed Linux MAX_ARG_STRLEN (128 KiB) as one --argjson
  # argument, so both documents ride temp files via --slurpfile instead of argv.
  contribution_tasks=$(contribution_tasks_json) || { echo "fm-fleet-snapshot: contribution task read failed" >&2; exit 1; }
  printf '%s' "$contribution_tasks" > "$JSON_TRANSPORT_DIR/contrib-tasks.json" || { echo "fm-fleet-snapshot: contribution tasks write failed" >&2; exit 1; }
  jq -n --slurpfile backlog "$BACKLOG_JSON_FILE" --slurpfile tasks "$JSON_TRANSPORT_DIR/contrib-tasks.json" '{backlog:$backlog[0],tasks:$tasks[0]}' || { echo "fm-fleet-snapshot: contribution input assembly failed" >&2; exit 1; }
  exit 0
fi
snapshot_stage task-observation
prefetch_task_current_states || { echo "fm-fleet-snapshot: task observation failed" >&2; exit 1; }

_has_secondmates=0
if [ -f "$DATA/secondmates.md" ]; then
  _has_secondmates=1
else
  _sm_i=0
  _sm_k=''
  while [ "$_sm_i" -lt "$SNAPSHOT_TASK_META_COUNT" ]; do
    fm_meta_get_into _sm_k "${SNAPSHOT_TASK_METAS[_sm_i]}" kind
    if [ "$_sm_k" = secondmate ]; then _has_secondmates=1; break; fi
    _sm_i=$((_sm_i + 1))
  done
fi

_merged_manifest=''
snapshot_stage task-rows
if [ "$OUTPUT_MODE" = json ] && [ "$_has_secondmates" -eq 0 ] \
    && [ -r "$SCRIPT_DIR/fm-cpu-helper.py" ] && command -v python3 >/dev/null 2>&1 && _snapshot_jq_is_real; then
  _merged_manifest="$SNAPSHOT_TASK_DIR/tasks-manifest.json"
  write_tasks_manifest "$_merged_manifest"
else
  TASKS_JSON=$(task_json_lines) || { echo "fm-fleet-snapshot: task snapshot failed" >&2; exit 1; }
  printf '%s\n' "$TASKS_JSON" > "$TASKS_JSON_FILE" \
    || { echo "fm-fleet-snapshot: temporary task file write failed" >&2; exit 1; }
fi

snapshot_stage contributions
CONTRIBUTIONS_JSON_FILE="$JSON_TRANSPORT_DIR/contributions.json"
CONTRIBUTION_TASKS_JSON=$(contribution_tasks_json) \
  || { echo "fm-fleet-snapshot: contribution task read failed" >&2; exit 1; }
{
  printf '{"backlog":'
  cat "$BACKLOG_JSON_FILE"
  printf ',"tasks":%s}\n' "$CONTRIBUTION_TASKS_JSON"
} > "$JSON_TRANSPORT_DIR/contribution-input.json" \
  || { echo "fm-fleet-snapshot: contribution input staging failed" >&2; exit 1; }
FM_CONTRIBUTIONS_NOW="$SNAPSHOT_NOW" FM_CONTRIBUTIONS_NOW_EPOCH="$SNAPSHOT_EPOCH" \
  "$SCRIPT_DIR/fm-contributions.sh" snapshot \
  "$JSON_TRANSPORT_DIR/contribution-input.json" > "$CONTRIBUTIONS_JSON_FILE" \
  || { echo "fm-fleet-snapshot: contribution coverage unavailable" >&2; exit 1; }

snapshot_stage summary
if [ "$OUTPUT_MODE" = secondmate-home-summary ]; then
  SKIPPED_STALE_IDS_JSON_FILE="$JSON_TRANSPORT_DIR/skipped-stale-ids.json"
  {
    _ss_sep=''
    _ss_idx=0
    _ss_js=''
    printf '['
    while [ "$_ss_idx" -lt "$SNAPSHOT_SKIPPED_STALE_COUNT" ]; do
      snapshot_json_str_into _ss_js "${SNAPSHOT_SKIPPED_STALE_IDS[_ss_idx]}"
      printf '%s%s' "$_ss_sep" "$_ss_js"
      _ss_sep=','
      _ss_idx=$((_ss_idx + 1))
    done
    printf ']\n'
  } > "$SKIPPED_STALE_IDS_JSON_FILE" || { echo "fm-fleet-snapshot: temporary skipped-stale file write failed" >&2; exit 1; }
  secondmate_home_summary_json "$BACKLOG_JSON_FILE" "$TASKS_JSON_FILE" "$SKIPPED_STALE_IDS_JSON_FILE" \
    || { echo "fm-fleet-snapshot: secondmate home summary failed" >&2; exit 1; }
  exit 0
fi

session_backend=unknown
session_target=unknown
session_side="$STATE/.lock-session"
if [ -f "$session_side" ] && [ ! -L "$session_side" ]; then
  session_backend_raw=''
  session_target_raw=''
  session_worktree=''
  while IFS= read -r _ss_line || [ -n "$_ss_line" ]; do
    case "$_ss_line" in
      backend=*)  session_backend_raw="${session_backend_raw:+$session_backend_raw$'\n'}${_ss_line#backend=}" ;;
      terminal=*) session_target_raw="${session_target_raw:+$session_target_raw$'\n'}${_ss_line#terminal=}" ;;
      worktree=*) session_worktree="${session_worktree:+$session_worktree$'\n'}${_ss_line#worktree=}" ;;
    esac
  done < "$session_side"
  if [ "$session_worktree" = "${FM_HOME%/}" ]; then
    case "$session_backend_raw" in
      ''|unknown|*[!A-Za-z0-9_-]*) ;;
      *)
        case "$session_target_raw" in
          ''|unknown|*[!A-Za-z0-9_.:%-]*) ;;
          *)
            session_backend=$session_backend_raw
            session_target=$session_target_raw
            ;;
        esac
        ;;
    esac
  fi
fi

if [ -n "$_merged_manifest" ]; then
  FINAL_CFG_FILE="$JSON_TRANSPORT_DIR/final-cfg.json"
  printf '{"generated":%s,"fm_home":%s,"session_backend":%s,"session_target":%s,"fm_root":%s,"state":%s,"data":%s,"config":%s,"projects":%s,"backlog_file":%s,"tasks_manifest_file":%s,"contributions_file":%s,"secondmate_current_file":"","secondmate_landed_file":""}\n' \
    "$(snapshot_json_str "$SNAPSHOT_NOW")" "$(snapshot_json_str "$FM_HOME")" \
    "$(snapshot_json_str "$session_backend")" "$(snapshot_json_str "$session_target")" \
    "$(snapshot_json_str "$FM_ROOT")" "$(snapshot_json_str "$STATE")" \
    "$(snapshot_json_str "$DATA")" "$(snapshot_json_str "$CONFIG")" "$(snapshot_json_str "$PROJECTS")" \
    "$(snapshot_json_str "$BACKLOG_JSON_FILE")" "$(snapshot_json_str "$_merged_manifest")" \
    "$(snapshot_json_str "$CONTRIBUTIONS_JSON_FILE")" > "$FINAL_CFG_FILE"
  if python3 "$SCRIPT_DIR/fm-cpu-helper.py" assemble-final "$FINAL_CFG_FILE" 2>/dev/null; then
    exit 0
  fi
  TASKS_JSON=$(task_json_lines) || { echo "fm-fleet-snapshot: task snapshot failed" >&2; exit 1; }
  printf '%s\n' "$TASKS_JSON" > "$TASKS_JSON_FILE" \
    || { echo "fm-fleet-snapshot: temporary task file write failed" >&2; exit 1; }
fi

secondmate_current_json "$TASKS_JSON_FILE" "$SECONDMATE_CURRENT_JSON_FILE" \
  || { echo "fm-fleet-snapshot: registered secondmate aggregation failed" >&2; exit 1; }
secondmate_landed_from_current_json "$SECONDMATE_CURRENT_JSON_FILE" "$SECONDMATE_LANDED_JSON_FILE" \
  || { echo "fm-fleet-snapshot: secondmate landed projection failed" >&2; exit 1; }

if [ -r "$SCRIPT_DIR/fm-cpu-helper.py" ] && command -v python3 >/dev/null 2>&1 && _snapshot_jq_is_real; then
  FINAL_CFG_FILE="$JSON_TRANSPORT_DIR/final-cfg.json"
  printf '{"generated":%s,"fm_home":%s,"session_backend":%s,"session_target":%s,"fm_root":%s,"state":%s,"data":%s,"config":%s,"projects":%s,"backlog_file":%s,"tasks_file":%s,"contributions_file":%s,"secondmate_current_file":%s,"secondmate_landed_file":%s}\n' \
    "$(snapshot_json_str "$SNAPSHOT_NOW")" "$(snapshot_json_str "$FM_HOME")" \
    "$(snapshot_json_str "$session_backend")" "$(snapshot_json_str "$session_target")" \
    "$(snapshot_json_str "$FM_ROOT")" "$(snapshot_json_str "$STATE")" \
    "$(snapshot_json_str "$DATA")" "$(snapshot_json_str "$CONFIG")" "$(snapshot_json_str "$PROJECTS")" \
    "$(snapshot_json_str "$BACKLOG_JSON_FILE")" "$(snapshot_json_str "$TASKS_JSON_FILE")" \
    "$(snapshot_json_str "$CONTRIBUTIONS_JSON_FILE")" \
    "$(snapshot_json_str "$SECONDMATE_CURRENT_JSON_FILE")" \
    "$(snapshot_json_str "$SECONDMATE_LANDED_JSON_FILE")" > "$FINAL_CFG_FILE"
  if python3 "$SCRIPT_DIR/fm-cpu-helper.py" assemble-final "$FINAL_CFG_FILE" 2>/dev/null; then
    exit 0
  fi
fi

scout_report_lines > "$SCOUT_REPORTS_JSON_FILE" \
  || { echo "fm-fleet-snapshot: scout report snapshot failed" >&2; exit 1; }
main_inventory_json "$BACKLOG_JSON_FILE" "$TASKS_JSON_FILE" > "$MAIN_INVENTORY_JSON_FILE" \
  || { echo "fm-fleet-snapshot: main inventory summary failed" >&2; exit 1; }

jq -n \
  --arg generated "$SNAPSHOT_NOW" \
  --arg fm_home "$FM_HOME" \
  --arg session_backend "$session_backend" \
  --arg session_target "$session_target" \
  --arg fm_root "$FM_ROOT" \
  --arg state "$STATE" \
  --arg data "$DATA" \
  --arg config "$CONFIG" \
  --arg projects "$PROJECTS" \
  --slurpfile backlog "$BACKLOG_JSON_FILE" \
  --slurpfile tasks "$TASKS_JSON_FILE" \
  --slurpfile main_inventory "$MAIN_INVENTORY_JSON_FILE" \
  --slurpfile contributions "$CONTRIBUTIONS_JSON_FILE" \
  --slurpfile scout_reports "$SCOUT_REPORTS_JSON_FILE" \
  --slurpfile secondmate_current "$SECONDMATE_CURRENT_JSON_FILE" \
  --slurpfile secondmate_landed "$SECONDMATE_LANDED_JSON_FILE" \
  '($backlog[0]) as $backlog
   | ($tasks[0]) as $tasks
   | ($main_inventory[0]) as $main_inventory
   | ($scout_reports[0]) as $scout_reports
   | ($secondmate_current[0]) as $secondmate_current
   | ($secondmate_landed[0]) as $secondmate_landed
   | def backlog_by_id($id): ($backlog.records[]? | select(.structured == true and .id == $id) | .) // null;
   def task_by_id($id): ($tasks[]? | select(.id == $id) | .) // null;
   def report_kind($id): (task_by_id($id).kind // backlog_by_id($id).kind // "scout");
   {
     schema:"fm-fleet-snapshot.v1",
     generated:$generated,
     fm_home:$fm_home,
     session:{endpoint:{backend:$session_backend,target:$session_target}},
     roots:{fm_root:$fm_root,state:$state,data:$data,config:$config,projects:$projects},
     backlog:$backlog,
     tasks:($tasks | map(. + {backlog:backlog_by_id(.id)})),
     main_inventory:$main_inventory,
     contributions:$contributions[0],
     scout_reports:($scout_reports | map(. + {kind:report_kind(.id)})),
     secondmate_current:$secondmate_current,
     secondmate_landed:$secondmate_landed,
     secondmate_guidance:{
       note:"For kind=secondmate, bearings selects validated structured state from that registered home; parent events and bounded terminal evidence are fallback-only supplements and never current-state authority."
     }
   }'
