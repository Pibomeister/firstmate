# shellcheck shell=bash
# fm-health-lib.sh - shared predicates for a home's health.
# Usage: . bin/fm-health-lib.sh
#
# The caller has bin/fm-classify-lib.sh (the status_* wait readers) in scope.
#
# fm_health_open_work <home> [now] [state-dir]
#   0 when <home> has open work: an unresolved dispatch-log goal, or an
#   in-flight task not resting in a declared paused or captain-held wait.
#   A paused wait whose until time has passed is open again; [now] dates it
#   and defaults to the clock. [state-dir] defaults to <home>/state.
#   A goal is unresolved while its latest dispatch-log state is received or
#   queued. No arm applies a secondmate-home exclusion; a caller that wants
#   one adds it.
#
# fm_health_ak_learn_episode <runtime-dir> <now> <stale-secs>
#   Read the ak learn scheduled tick's health.json (agent-kit
#   src/learn/memory/health.ts owns its schema) and set FM_AK_LEARN_EPISODE and
#   FM_AK_LEARN_REASON, both empty when there is nothing to report:
#     alert:<failing_since>    the tick raised its consecutive-failure alert
#     stale:<last_tick_at>     no tick recorded for <stale-secs>
#     missing | unreadable     no usable health.json, though ak learn is set up
#   The episode id is stable for as long as one problem lasts, so a caller
#   dedupes on it. ak learn counts as set up when <runtime-dir> holds its
#   project registry (projects.json) or a health.json; anything else is silent.
#   A missing or half-written file is reported only once the registry or that
#   file is <stale-secs> old, so a new install or a write in progress is not an
#   alarm. Uses builtins only, except for one mtime read when health.json is
#   unusable; the caller has fm_path_mtime (bin/fm-wake-lib.sh) in scope.

fm_health_open_work() {
  local home=$1 now=${2:-} state meta task last until
  state=${3:-$home/state}
  # The goal rule twins fm_sup_open_goal (bin/fm-supervision-lib.sh), which adds
  # a secondmate-home exclusion; a change to either rule changes both.
  if [ -s "$state/dispatch-log.tsv" ] && awk -F '\t' '
    $3 == "received" || $3 == "queued" || $3 == "dispatched" || $3 == "blocked" { latest[$4] = $3 }
    END { for (goal in latest) if (latest[goal] == "received" || latest[goal] == "queued") exit 0; exit 1 }
  ' "$state/dispatch-log.tsv"; then
    return 0
  fi
  for meta in "$state"/*.meta; do
    [ -e "$meta" ] || continue
    task=${meta##*/}; task=${task%.meta}
    last=$(status_declared_wait_line "$state/$task.status")
    status_is_captain_held "$last" && continue
    if status_is_paused "$last" && until=$(status_paused_until "$last"); then
      [ -n "$now" ] || now=$(date +%s)
      [ "$now" -lt "$until" ] && continue
    elif status_is_paused "$last"; then
      continue
    fi
    return 0
  done
  return 1
}

# fm_health_iso_epoch <output-variable> <YYYY-MM-DDTHH:MM:SS...Z>: UTC epoch
# seconds without a date(1) fork. Nonzero when the text is not that shape.
fm_health_iso_epoch() {
  local re='^([0-9]{4})-([0-9]{2})-([0-9]{2})T([0-9]{2}):([0-9]{2}):([0-9]{2})(\.[0-9]+)?Z$'
  local y m d days
  [[ $2 =~ $re ]] || return 1
  y=$((10#${BASH_REMATCH[1]})) m=$((10#${BASH_REMATCH[2]})) d=$((10#${BASH_REMATCH[3]}))
  # Count years from March so the leap day falls last.
  [ "$m" -gt 2 ] || { y=$((y - 1)); m=$((m + 12)); }
  days=$((365 * y + y / 4 - y / 100 + y / 400 + (153 * (m - 3) + 2) / 5 + d - 719469))
  printf -v "$1" '%s' "$((days * 86400 + 10#${BASH_REMATCH[4]} * 3600 \
    + 10#${BASH_REMATCH[5]} * 60 + 10#${BASH_REMATCH[6]}))"
}

fm_health_ak_learn_episode() {
  local dir=$1 now=$2 stale=$3 file body='' ticked='' epoch failures since reason last_ok mtime state
  local iso='"([0-9TZ:.-]+)"'
  local ticked_re="\"last_tick_at\": *$iso" since_re="\"failing_since\": *$iso" ok_re="\"last_ok_at\": *$iso"
  local alert_re='"alert": *true' failures_re='"consecutive_failures": *([0-9]+)'
  local reason_re='"last_reason": *"([A-Za-z0-9_-]+)"'
  FM_AK_LEARN_EPISODE='' FM_AK_LEARN_REASON=''
  [ -n "$dir" ] || return 0
  file=$dir/health.json
  if [ -f "$file" ]; then
    # -d '' reads to end of file, where read returns nonzero with the text kept.
    { IFS= read -r -d '' -n 65536 body < "$file"; } 2>/dev/null || true
    state=unreadable
  elif [ -f "$dir/projects.json" ]; then
    file=$dir/projects.json
    state=missing
  else
    return 0
  fi
  [[ $body =~ $ticked_re ]] && ticked=${BASH_REMATCH[1]}
  if ! fm_health_iso_epoch epoch "$ticked"; then
    mtime=$(fm_path_mtime "$file") || return 0
    [ "$((now - mtime))" -ge "$stale" ] || return 0
    FM_AK_LEARN_EPISODE=$state
    FM_AK_LEARN_REASON="ak learn is set up but its health record is $state ($dir/health.json)"
    return 0
  fi
  last_ok=never
  [[ $body =~ $ok_re ]] && last_ok=${BASH_REMATCH[1]}
  if [[ $body =~ $alert_re ]]; then
    failures=unknown since=unknown reason=none
    [[ $body =~ $failures_re ]] && failures=${BASH_REMATCH[1]}
    [[ $body =~ $since_re ]] && since=${BASH_REMATCH[1]}
    [[ $body =~ $reason_re ]] && reason=${BASH_REMATCH[1]}
    FM_AK_LEARN_EPISODE=alert:$since
    FM_AK_LEARN_REASON="ak learn is failing: $failures consecutive failed ticks since $since (last reason: $reason); last ok: $last_ok"
  elif [ "$((now - epoch))" -ge "$stale" ]; then
    # shellcheck disable=SC2034 # Both outputs are read by the sourcing caller.
    FM_AK_LEARN_EPISODE=stale:$ticked
    # shellcheck disable=SC2034
    FM_AK_LEARN_REASON="ak learn has stopped ticking: last tick $ticked; last ok: $last_ok"
  fi
}
