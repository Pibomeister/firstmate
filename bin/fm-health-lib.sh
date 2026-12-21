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
# fm_health_ak_learn_episode <runtime-dir>
#   Read the ak learn scheduled tick's health.json (agent-kit
#   src/learn/memory/health.ts owns its schema) and set FM_AK_LEARN_EPISODE:
#     alert:<failing_since>    the tick raised its consecutive-failure alert;
#                              FM_AK_LEARN_REASON describes it
#     clear                    the record says no alert is raised
#     empty                    no readable record, which decides nothing
#   The episode id is stable for as long as one failing run lasts, so a caller
#   dedupes on it. Uses builtins only.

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

fm_health_ak_learn_episode() {
  local file=$1/health.json body='' failures=unknown since reason=none last_ok=never
  local iso='"([0-9TZ:.-]+)"'
  local since_re="\"failing_since\": *$iso" ok_re="\"last_ok_at\": *$iso"
  local alert_re='"alert": *(true|false)' failures_re='"consecutive_failures": *([0-9]+)'
  local reason_re='"last_reason": *"([A-Za-z0-9_-]+)"'
  FM_AK_LEARN_EPISODE='' FM_AK_LEARN_REASON=''
  [ -n "$1" ] && [ -f "$file" ] || return 0
  # -d '' reads to end of file, where read returns nonzero with the text kept.
  { IFS= read -r -d '' -n 65536 body < "$file"; } 2>/dev/null || true
  [[ $body =~ $alert_re ]] || return 0
  if [ "${BASH_REMATCH[1]}" = false ]; then
    FM_AK_LEARN_EPISODE=clear
    return 0
  fi
  [[ $body =~ $since_re ]] || return 0
  since=${BASH_REMATCH[1]}
  [[ $body =~ $failures_re ]] && failures=${BASH_REMATCH[1]}
  [[ $body =~ $reason_re ]] && reason=${BASH_REMATCH[1]}
  [[ $body =~ $ok_re ]] && last_ok=${BASH_REMATCH[1]}
  # shellcheck disable=SC2034 # Both outputs are read by the sourcing caller.
  FM_AK_LEARN_EPISODE=alert:$since
  # shellcheck disable=SC2034
  FM_AK_LEARN_REASON="ak learn is failing: $failures consecutive failed ticks since $since (last reason: $reason); last ok: $last_ok"
}
