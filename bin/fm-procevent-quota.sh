#!/usr/bin/env bash
# Quota-exhaustion and unused-allowance expiry process-event adapter.
#
# Usage:
#   fm-procevent-quota.sh arm [--interval <secs>] [--threshold <percent>] [--provider <provider>] [--expiry]
#   fm-procevent-quota.sh poll [--interval <secs>] [--threshold <percent>] [--provider <provider>] [--timeout <secs>] [--expiry]
#   fm-procevent-quota.sh classify <result-file>
#   fm-procevent-quota.sh terminal <result-file>
#   fm-procevent-quota.sh source-id [--expiry] [provider]
#   fm-procevent-quota.sh retire [--provider <provider>] [--expiry]
#
# arm        Register a recurring quota-axi --json poll that wakes firstmate
#            when the tracked provider's effectivePercentRemaining drops below
#            <threshold> (default 10%) or when its runway.status becomes
#            exhausted_now. --expiry additionally opts into unused-allowance
#            expiry on a SEPARATE source, never replacing the mid-task watch.
#            The condition is deterministic, the action is only
#            the durable `check: procevent:quota:<seq>` wake, and the watch is
#            registered through `bin/fm-procevent.sh register`.
# poll       The blocking child the generic runner executes; never run this
#            directly in a conversational turn. It polls `quota-axi --json`
#            until quota drops below the threshold, opt-in expiry fires,
#            invalid quota data stops
#            the watch, or three consecutive transient command failures stop
#            it. Missing or incompatible tools stop it immediately, and a
#            successful read resets the command-failure streak.
# classify   Print low, exhausted, expiring, error, or unknown.
# terminal   Every quota poll is terminal because the source fires at most once.
# source-id  Print the canonical source id.
# retire     Stop the aggregate watch, or the matching provider watch when
#            --provider is supplied, and retire the registration.
#
# The canonical source id is `quota` for the aggregate tracked provider.
# A provider named with --provider sets the tracked provider and the source id
# becomes `quota-<provider>`.
#
# Snapshots may be quota-axi schema 5 or 6 (bin/fm-quota-axi-lib.sh owns the
# validator). Both watches read every matching account row independently,
# without combining quotas. A --provider watch restricts those rows to the
# requested provider; details preserve each row's accountKey when present.
# A Cursor row is judged by its default model's rows (quota_provider_rows in
# bin/fm-quota-axi-lib.sh), so a low API pool or grok_bot never fires the watch.
# --expiry selects `quota-expiry` or `quota-expiry-<provider>` as the source id.
# It is one-shot and explicitly re-armed only for a later reset window, never
# automatically after an expiry capture. Leave the ordinary quota watch armed.
# On this source a snapshot no older than 15 minutes fires `expiring` when a
# fresh account has known positive headroom, positive quota-axi spendPriority,
# and through_reset runway. Reset times are joined from that account's windows
# using the scope's boundedBy, limitingWindowIds and runway.limitingWindowId;
# only windows with positive remaining allowance and a UTC resetsAt in the
# next hour qualify. Unbound, unknown, passed or unsupported resets never
# imply an opportunity. Exhaustion and low quota take precedence. The detail
# names the qualifying account, scope, windowId and resetsAt, not the tightest
# unrelated scope. Notices grant no task, spend, login or merge authority;
# process-event-sources owns handling and re-arm policy.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"

# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-procevent-lib.sh
. "$SCRIPT_DIR/fm-procevent-lib.sh"
# shellcheck source=bin/fm-quota-axi-lib.sh
. "$SCRIPT_DIR/fm-quota-axi-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"

DEFAULT_INTERVAL=60
DEFAULT_THRESHOLD=10
# Consecutive transient quota-axi read failures before poll goes terminal.
# Missing and incompatible tools bypass this budget. No config knob on purpose.
MAX_CONSECUTIVE_READ_FAILURES=3

SOURCE_ID_BASE=quota

CANONICAL_SOURCE_ID=
PROVIDER=
EXPIRY=0

# One join for classification and the result detail, keeping the firing scope
# and window identity identical in both public outputs.
# shellcheck disable=SC2016
EXPIRY_JQ='
  def expiry_epoch:
    if type == "string" then
      try (sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601) catch null
    else null end;
  def expiry_opportunities:
    now as $now |
    (.generatedAt | expiry_epoch) as $generated |
    select($generated != null and $generated >= ($now - 900) and $generated <= ($now + 60)) |
    .providers[]? |
    select(.state.status == "fresh" and .state.stale == false) as $p |
    quota_provider_rows($p)[] as $row |
    select($row.status == "known" and $row.effectivePercentRemaining > 0 and
      $row.runway.status == "through_reset" and
      ($row.selection.spendPriority | type) == "number" and $row.selection.spendPriority > 0) |
    (($row.boundedBy // []) + ($row.limitingWindowIds // []) +
      [$row.runway.limitingWindowId // empty] | unique)[] as $id |
    $p.windows[]? | select(.id == $id and (.percentRemaining | type) == "number" and .percentRemaining > 0) |
    (.resetsAt | expiry_epoch) as $reset |
    select($reset != null and $reset > $now and $reset <= ($now + 3600)) |
    {provider: $p.provider, accountKey: ($p.accountKey // null),
      best: ($row + {windowId: .id, resetsAt: .resetsAt})};
'

usage() {
  awk '
    NR == 1 { next }
    /^#/ { sub(/^# ?/, ""); print; next }
    { exit }
  ' "${BASH_SOURCE[0]}"
  exit 2
}
die() { printf 'error: %s\n' "$1" >&2; exit 1; }

resolve_provider() {
  local LC_ALL=C
  PROVIDER=${1:-}
  if [ -n "$PROVIDER" ]; then
    [[ "$PROVIDER" =~ ^[a-z0-9]+(-[a-z0-9]+)*$ ]] || die "invalid provider: $PROVIDER"
    CANONICAL_SOURCE_ID="$SOURCE_ID_BASE-$PROVIDER"
  else
    CANONICAL_SOURCE_ID=$SOURCE_ID_BASE
    PROVIDER=
  fi
  if [ "$EXPIRY" = 1 ]; then
    CANONICAL_SOURCE_ID="$SOURCE_ID_BASE-expiry${PROVIDER:+-$PROVIDER}"
  fi
  fm_procevent_source_id_valid "$CANONICAL_SOURCE_ID" || die "source id is not path-safe: $CANONICAL_SOURCE_ID"
}

positive_number() {
  local n=${1-}
  local LC_ALL=C
  [[ "$n" =~ ^[0-9]+(\.[0-9]+)?$ ]] || return 1
  [ "$n" != 0 ] && [[ ! "$n" =~ ^0+(\.0+)?$ ]]
}

positive_int() { case "${1-}" in ''|*[!0-9]*) return 1 ;; 0) return 1 ;; *) return 0 ;; esac }

valid_percent() {
  local n=${1-}
  local LC_ALL=C
  [[ "$n" =~ ^[0-9]+(\.[0-9]+)?$ ]] || return 1
  jq -en --arg n "$n" '($n | tonumber) <= 100' >/dev/null 2>&1
}

# quota_json [timeout]
# Run `quota-axi --json` bounded by the given timeout.
# Exit status: 0 prints JSON; 1 timed out; 2 missing; 3 incompatible; 4 other failure.
# A missing or incompatible quota-axi is an error condition, not a signal to fire.
# Callers tolerate a bounded streak of 1/4 before going terminal; 2/3 stay distinct.
# Each path probes --version once, validates that captured text through
# fm_quota_axi_version_compatible, then probes --json once.
# A slow or failing probe stays 1/4; "incompatible" is reserved for an actual
# unsupported or unparseable version string.
quota_json() {
  local timeout=${1:-} output rc=0
  if ! command -v quota-axi >/dev/null 2>&1; then
    return 2
  fi
  if [ -n "$timeout" ]; then
    rc=0
    output=$(fm_run_timed "$timeout" quota-axi --version 2>/dev/null </dev/null) || rc=$?
    if [ "$rc" -ne 0 ]; then
      if fm_timed_out "$rc"; then
        return 1
      fi
      return 4
    fi
    fm_quota_axi_version_compatible "$output" || return 3
    rc=0
    output=$(fm_run_timed "$timeout" quota-axi --json 2>/dev/null </dev/null) || rc=$?
    if [ "$rc" -ne 0 ]; then
      if fm_timed_out "$rc"; then
        return 1
      fi
      return 4
    fi
  else
    rc=0
    output=$(quota-axi --version 2>/dev/null </dev/null) || rc=$?
    [ "$rc" -eq 0 ] || return 4
    fm_quota_axi_version_compatible "$output" || return 3
    output=$(quota-axi --json 2>/dev/null </dev/null) || return 4
  fi
  printf '%s\n' "$output"
}

# condition_status <json> [provider] [threshold] [expiry=0|1]
# Print healthy, low, exhausted, expiring, or error for the applicable
# quota scope.
condition_status() {
  local json=$1 provider=${2:-} threshold=${3:-$DEFAULT_THRESHOLD} expiry=${4:-0}
  printf '%s\n' "$json" | fm_quota_json_valid || { printf 'error\n'; return; }
  printf '%s\n' "$json" | jq -r --arg provider "$provider" --arg threshold "$threshold" --arg expiry "$expiry" "$FM_QUOTA_ROW_JQ$EXPIRY_JQ"'
    def classify($availability):
      ($availability | map(select(.status == "known"))) as $known |
      if ($availability | length) == 0 then "error"
      elif any($availability[]; (.runway.status // "") == "exhausted_now") then "exhausted"
      elif ($known | length) == 0 then "healthy"
      elif any($known[]; .effectivePercentRemaining < ($threshold | tonumber)) then "low"
      else "healthy"
      end;
    .providers |= map(select($provider == "" or .provider == $provider)) |
    if (.providers | length) == 0 and $provider != "" then "error"
    elif ([.providers[]? | quota_provider_rows(.)[]] | length) == 0 then "healthy"
    else classify([.providers[]? | quota_provider_rows(.)[]]) as $status |
      if $expiry == "1" and $status == "healthy" and
        ([expiry_opportunities] | length) > 0
      then "expiring" else $status end
    end
  ' 2>/dev/null || printf 'error\n'
}

# details <json> [provider] [status]
# Print a one-line summary of the quota state for the result document.
details() {
  local json=$1 provider=${2:-} status=${3:-}
  printf '%s\n' "$json" | jq -c --arg provider "$provider" --arg status "$status" "$FM_QUOTA_ROW_JQ$EXPIRY_JQ"'
    def best_detail($availability):
      ($availability | map(select(.status == "known"))) as $known |
      ($availability | map(select((.runway.status // "") == "exhausted_now"))) as $exhausted |
      if ($exhausted | length) > 0 then ($exhausted | min_by(.effectivePercentRemaining // 101))
      elif ($known | length) > 0 then ($known | min_by(.effectivePercentRemaining))
      else null
      end;
    .providers |= map(select($provider == "" or .provider == $provider)) |
    if $status == "expiring" then
      [expiry_opportunities] as $opportunities |
      if ($opportunities | length) == 1 then $opportunities[0]
      else {provider: (if $provider == "" then "aggregate" else $provider end), summary: $opportunities} end
    else [.providers[]? |
      {provider}
      + (if has("accountKey") then {accountKey} else {} end)
      + {best: best_detail(quota_provider_rows(.))}
    ] as $summary |
    if $provider == "" or ($summary | length) > 1 then
      {
        provider: (if $provider == "" then "aggregate" else $provider end),
        summary: $summary
      }
    else
      $summary[0] // {provider: $provider, best: null}
    end end
  ' 2>/dev/null
}

cmd_source_id() {
  local provider=
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --expiry) EXPIRY=1; shift ;;
      -*) usage ;;
      *) [ -z "$provider" ] || usage; provider=$1; shift ;;
    esac
  done
  resolve_provider "$provider"
  printf '%s\n' "$CANONICAL_SOURCE_ID"
}

cmd_arm() {
  local interval=$DEFAULT_INTERVAL threshold=$DEFAULT_THRESHOLD
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --interval)  positive_number "${2-}" || die "--interval needs a positive number"; interval=$2; shift 2 ;;
      --threshold) valid_percent "${2-}" || die "--threshold needs a percent 0-100"; threshold=$2; shift 2 ;;
      --provider)  [ -n "${2-}" ] || die "--provider needs a value"; resolve_provider "$2"; shift 2 ;;
      --expiry) EXPIRY=1; shift ;;
      *) usage ;;
    esac
  done
  resolve_provider "$PROVIDER"
  fm_quota_axi_compatible 5 >/dev/null 2>&1 || die "quota-axi is missing or below the compatibility floor"
  local timeout
  timeout=$(perl -e 'print int($ARGV[0] * 0.8 + 0.5)' "$interval") || timeout=30
  [ "$timeout" -ge 5 ] || timeout=5
  local expiry_args=()
  [ "$EXPIRY" != 1 ] || expiry_args=(--expiry)
  "$SCRIPT_DIR/fm-procevent.sh" register quota "$CANONICAL_SOURCE_ID" \
    -- "$SCRIPT_DIR/fm-procevent-quota.sh" poll --interval "$interval" --threshold "$threshold" --provider "$PROVIDER" --timeout "$timeout" "${expiry_args[@]+"${expiry_args[@]}"}" || exit 1
  printf 'armed: %s\n' "$CANONICAL_SOURCE_ID"
  printf 'provider: %s\n' "${PROVIDER:-(aggregate)}"
  printf 'threshold: %s%%\n' "$threshold"
  printf 'interval: %ss\n' "$interval"
}

# For use inside the runner: parse the spec argv and run one condition evaluation.
# This is intentionally not the public `arm` path; the runner calls this command
# directly, so the argv must match the registration.
cmd_poll() {
  local interval=$DEFAULT_INTERVAL threshold=$DEFAULT_THRESHOLD timeout=
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --interval)  [ "$#" -ge 2 ] || die "--interval needs a positive number"; interval=$2; shift 2 ;;
      --threshold) [ "$#" -ge 2 ] || die "--threshold needs a percent 0-100"; threshold=$2; shift 2 ;;
      --provider)  [ "$#" -ge 2 ] || die "--provider needs a value"; PROVIDER=$2; shift 2 ;;
      --timeout)   [ "$#" -ge 2 ] || die "--timeout needs a positive integer"; timeout=$2; shift 2 ;;
      --expiry) EXPIRY=1; shift ;;
      *) usage ;;
    esac
  done
  positive_number "$interval" || die "--interval needs a positive number"
  valid_percent "$threshold" || die "--threshold needs a percent 0-100"
  [ -z "$timeout" ] || positive_int "$timeout" || die "--timeout needs a positive integer"
  resolve_provider "$PROVIDER"
  local json detail status polls=0 consecutive_failures=0 read_rc detail_msg
  while :; do
    polls=$((polls + 1))
    json=$(quota_json "${timeout:-}") && read_rc=0 || read_rc=$?
    if [ "$read_rc" -ne 0 ]; then
      consecutive_failures=$((consecutive_failures + 1))
      if [ "$read_rc" -ne 2 ] && [ "$read_rc" -ne 3 ] && \
         [ "$consecutive_failures" -lt "$MAX_CONSECUTIVE_READ_FAILURES" ]; then
        sleep "$interval"
        continue
      fi
      case "$read_rc" in
        1) detail_msg="${consecutive_failures} consecutive read failures; last quota-axi read timed out" ;;
        2) detail_msg="quota-axi is missing" ;;
        3) detail_msg="quota-axi is incompatible" ;;
        *) detail_msg="${consecutive_failures} consecutive read failures; last quota-axi read failed" ;;
      esac
      printf 'quota: %s\n' "$CANONICAL_SOURCE_ID"
      printf 'status: error\n'
      printf 'detail: %s\n' "$detail_msg"
      printf 'condition_polls: %s\n' "$polls"
      exit 0
    fi
    consecutive_failures=0
    status=$(condition_status "$json" "$PROVIDER" "$threshold" "$EXPIRY")
    case "$status" in
      healthy) sleep "$interval"; continue ;;
      low|exhausted|expiring) : ;;
      *) status=error ;;
    esac
    detail=$(details "$json" "$PROVIDER" "$status")
    printf 'quota: %s\n' "$CANONICAL_SOURCE_ID"
    printf 'status: %s\n' "$status"
    printf 'detail: %s\n' "$detail"
    printf 'condition_polls: %s\n' "$polls"
    exit 0
  done
}

cmd_classify() {
  local file=${1-} status
  [ -n "$file" ] || usage
  [ -f "$file" ] || die "result file does not exist: $file"
  status=$(awk '
    $0 == "output:" { exit }
    /^status: / { sub(/^status: /, ""); print; exit }
  ' "$file")
  case "$status" in
    low|exhausted|expiring|error) printf '%s\n' "$status" ;;
    *) printf 'unknown\n' ;;
  esac
}

cmd_terminal() {
  local file=${1-}
  [ -n "$file" ] || usage
  [ -f "$file" ] || die "result file does not exist: $file"
  [ "$(cmd_classify "$file")" != unknown ]
}

cmd_retire() {
  local id provider=
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --provider) [ -n "${2-}" ] || die "--provider needs a value"; provider=$2; shift 2 ;;
      --expiry) EXPIRY=1; shift ;;
      -*) usage ;;
      *) [ -z "$provider" ] || usage; provider=$1; shift ;;
    esac
  done
  resolve_provider "$provider"
  id=$CANONICAL_SOURCE_ID
  "$SCRIPT_DIR/fm-procevent.sh" retire "$id"
}

case "${1-}" in
  arm)       shift; cmd_arm "$@" ;;
  poll)      shift; cmd_poll "$@" ;;
  classify)  shift; cmd_classify "$@" ;;
  terminal)  shift; cmd_terminal "$@" ;;
  source-id) shift; cmd_source_id "$@" ;;
  retire)    shift; cmd_retire "$@" ;;
  ''|-h|--help|help) usage ;;
  *) die "unknown command: $1" ;;
esac
