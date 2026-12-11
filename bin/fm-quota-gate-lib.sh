#!/usr/bin/env bash
# fm-quota-gate-lib.sh - the pre-dispatch quota and roster check that runs
# before a merge-review seat call and before every `ak council run`.
#
# Sourced, never executed. Shared by bin/fm-merge-review.sh and
# bin/fm-watch.sh so both council call sites use one check.
#
#   fm_quota_seat_usable <harness> [model]
#       Reads quota-axi for <harness> as the provider. Returns 1 only when the
#       reading proves the seat absent (notSetUp) or exhausted: 0% effective
#       remaining in the all_models scope or in the model:<model> scope. Any
#       other model's scope is ignored. A missing tool, a failed or timed-out
#       read, or an answer that cannot be parsed is disclosed on stderr and
#       returns 0. The read is bounded by FM_QUOTA_GATE_TIMEOUT seconds
#       (default 20) and reuses a reading younger than five minutes, so seats
#       started together make one vendor read.
#
#   fm_quota_council_usable <roster>
#       Reads only the seat harness (the base name of each launcher's
#       command[0]) and model (requested) of an AgentKit council roster.
#       Checks each seat `ak council run` dispatches to: both pair seats and
#       the veto. A seat's launchers are tried in chain order, so a later
#       launcher is checked only when every earlier one is proven unusable,
#       and a seat refuses only when every launcher in its chain does.
#       Returns 1 when a dispatched seat refuses; a roster that cannot be read
#       is disclosed and returns 0.

# shellcheck source=bin/fm-timeout-lib.sh
command -v fm_run_timed >/dev/null 2>&1 || . "$(dirname "${BASH_SOURCE[0]}")/fm-timeout-lib.sh"

fm_quota_seat_usable() {  # <harness> [model]
  local provider=$1 model=${2:-} out status
  case "$provider" in
    '' | *[!a-z0-9-]*)
      printf 'quota check: no quota provider for seat harness "%s"; proceeding (disclosed)\n' "$provider" >&2
      return 0 ;;
  esac
  if ! command -v quota-axi >/dev/null 2>&1 || ! command -v jq >/dev/null 2>&1; then
    printf 'quota check: quota-axi or jq unavailable for %s; proceeding (disclosed)\n' "$provider" >&2
    return 0
  fi
  out=$(fm_run_timed "${FM_QUOTA_GATE_TIMEOUT:-20}" quota-axi --json --max-age 5m --provider "$provider" < /dev/null 2>/dev/null) || {
    printf 'quota check: quota read failed for %s; proceeding (disclosed)\n' "$provider" >&2
    return 0
  }
  status=$(printf '%s' "$out" | jq -r --arg p "$provider" --arg m "$model" '
    (.providers // [] | map(select(.provider == $p)) | first) as $r
    | if $r == null then "unknown"
      elif ($r.notSetUp // false) == true then "absent"
      elif ([($r.quotaSemantics.effectiveAvailability // [])[]
              | select(.scope == "all_models" or ($m != "" and .scope == ("model:" + $m)))
              | .effectivePercentRemaining | select(type == "number")]
            | length > 0 and min <= 0) then "exhausted"
      else "ok" end' 2>/dev/null) || status=unknown
  case "$status" in
    absent)
      printf 'quota check: seat %s is not on the roster (not set up); refusing dispatch\n' "$provider" >&2
      return 1 ;;
    exhausted)
      printf 'quota check: seat %s%s has proven exhausted quota (0%% remaining); refusing dispatch\n' "$provider" "${model:+ ($model)}" >&2
      return 1 ;;
    ok) return 0 ;;
    *)
      printf 'quota check: quota unknown for %s; proceeding (disclosed)\n' "$provider" >&2
      return 0 ;;
  esac
}

fm_quota_council_usable() {  # <roster>
  local roster=$1 rows tab seat harness model cur='' cur_ok=1 refused=0
  tab=$(printf '\t')
  if ! command -v jq >/dev/null 2>&1 || ! rows=$(jq -r '
      [(.pair // [])[], .veto] | map(select(. != null))[]
      | .seat as $s | .chain[]
      | [$s, ((.command // [""])[0] | split("/") | last), (.requested // "")] | @tsv' "$roster" 2>/dev/null); then
    printf 'quota check: the council roster cannot be read; proceeding (disclosed)\n' >&2
    return 0
  fi
  if [ -z "$rows" ]; then
    printf 'quota check: the council roster names no seat; proceeding (disclosed)\n' >&2
    return 0
  fi
  while IFS="$tab" read -r seat harness model; do
    if [ "$seat" != "$cur" ]; then
      if [ -n "$cur" ] && [ "$cur_ok" = 0 ]; then
        printf 'quota check: council seat %s has no usable launcher; refusing the council\n' "$cur" >&2
        refused=1
      fi
      cur=$seat
      cur_ok=0
    fi
    [ "$cur_ok" = 0 ] || continue
    fm_quota_seat_usable "$harness" "$model" && cur_ok=1
  done <<EOF
$rows
EOF
  if [ "$cur_ok" = 0 ]; then
    printf 'quota check: council seat %s has no usable launcher; refusing the council\n' "$cur" >&2
    refused=1
  fi
  [ "$refused" = 0 ]
}
