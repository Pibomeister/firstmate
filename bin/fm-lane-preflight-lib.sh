# shellcheck shell=bash
# fm-lane-preflight-lib.sh - check a lane's agent-kit grant and declared access
# before bin/fm-spawn.sh launches it.
#
# Usage: . bin/fm-lane-preflight-lib.sh
#        fm_lane_preflight <task-id> <project-dir> <ship|scout> <backend> \
#          <grant-file-or-empty> <home> <config-dir> <state-dir> <data-dir>
#
# Returns 0 when the lane may launch, 4 after holding the task's backlog item
# because something it needs is missing, 5 when the backlog row is not
# dispatchable (the spawn reports its ordinary refusal), and 1 when the
# declaration is malformed, the backlog cannot be read, or --ak-grant is given
# for a project that declares no ak-grant (nothing is reserved or held).
# A relaunch keeps the grant: fm-spawn records it as ak_grant= in the task
# record and re-applies it without running this preflight again. On 0, FM_LANE_RESERVED_WT names the
# reserved copy the launch must adopt and FM_LANE_GRANT the grant file the
# worker runs under; both are empty for a project that does not declare
# ak-grant. bin/fm-spawn.sh calls this for a fresh ship or scout only, after its
# capacity gates and before it renders the launch brief or creates an endpoint,
# while it holds the Treehouse project lock on every backend that reserves a
# copy here (Orca and T3 Code never do); this library never takes that lock.
#
# Declaration: config/lane-preflight, captain-owned and optional. Blank lines and
# lines starting with # are ignored; every other line is
#   <project> ak-grant [phase=<bypass phase>] [margin=<whole minutes>]
#   <project> tool <label> <command...>
# where <project> is the project directory's basename (one word). A project
# with no line is not gated at all. phase defaults to super-align and must be a
# phase agent-kit's bypass grants cover; margin defaults to 30. A tool label is
# letters, digits, dot, dash or underscore, and its command runs through
# `bash -c` from the project clone in the supervisor's environment, bounded by
# FM_LANE_PROBE_TIMEOUT seconds (default 30); it proves the host has the
# access, not the worker's filtered environment.
#
# Checks, all run so one hold names everything missing:
# - ak-grant on a runtime where the spawn cannot adopt a reserved copy (Orca,
#   T3 Code) fails with that reason and reserves nothing.
# - ak-grant otherwise reserves one clean pool copy for the task: a durable
#   `treehouse get --lease --lease-holder <task>`, Firstmate's slot-owner claim
#   (bin/fm-wake-lib.sh), and state/<task>.lane-reserve recording worktree=.
#   A recorded reservation is reused, never doubled; it must still be a pool
#   slot claimed by this task and clean. Spawn never issues a grant: without
#   one the hold carries the exact `bypass grant` command bound to that copy,
#   run from the home, writing under data/<task>/. With one, the grant chain
#   stops at its first unmet condition: no control characters in the path,
#   task_id is this task, worktree is the reserved copy, covers includes the
#   phase, expires_at is later than now plus the margin, and the vendored
#   .cursor/bin/ak-gate.mjs (FM_LANE_AK_GATE overrides it) passes
#   `bypass check` run from the copy with AK_LIFECYCLE_POLICY unset and no
#   --phase, so no phase use is recorded on the worker's behalf.
# - A ship whose origin URL (raw config, before insteadOf) is on github.com
#   needs `gh api repos/<owner>/<repo> --jq .permissions.push` to print true.
# - Each tool probe must exit 0 within the timeout.
#
# On any failure the task's backlog item gets an external hold (`tasks-axi hold
# --kind external`) whose reason names each failed check by fixed wording,
# probe label and exit code or "timed out" - never probe command text or
# output - plus the resume action, and one `blocked:` line goes to stderr. The
# supervisor clears the hold once the missing piece is supplied and relays a
# captain-only piece to the captain. A held row is not dispatchable, so the
# lane resumes by releasing the hold and re-running the spawn. A reservation
# is kept on every failure, because a grant may already name that copy. A row
# that is not dispatchable is reported as 5 before any check, so the spawn
# refuses it exactly as it would without a declaration.

FM_LANE_PREFLIGHT_LIB_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=bin/fm-timeout-lib.sh
declare -F fm_exec_timed >/dev/null 2>&1 || . "$FM_LANE_PREFLIGHT_LIB_DIR/fm-timeout-lib.sh"
# shellcheck source=bin/fm-wake-lib.sh
declare -F fm_treehouse_slot_owner_claim >/dev/null 2>&1 || . "$FM_LANE_PREFLIGHT_LIB_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-tasks-axi-lib.sh
declare -F fm_tasks_axi_compatible >/dev/null 2>&1 || . "$FM_LANE_PREFLIGHT_LIB_DIR/fm-tasks-axi-lib.sh"
# shellcheck source=bin/fm-backlog-transition-lib.sh
declare -F fm_backlog_mutate >/dev/null 2>&1 || . "$FM_LANE_PREFLIGHT_LIB_DIR/fm-backlog-transition-lib.sh"

FM_LANE_HELD_EXIT=4
FM_LANE_BYPASS_PHASES=" super-align super-bound super-review:full super-review:readiness super-ship "

# Parse the project's declaration lines into FM_LANE_* globals. Returns 1 with
# a message on a malformed line, 0 otherwise; FM_LANE_DECLARED is 1 when the
# project has any line.
fm_lane_parse() {  # <config-dir> <project-name>
  local file="$1/lane-preflight" project=$2 line n=0 name req rest word label
  local -a words
  FM_LANE_DECLARED=0
  FM_LANE_AK=0
  FM_LANE_PHASE=super-align
  FM_LANE_MARGIN=30
  FM_LANE_TOOL_LABELS=()
  FM_LANE_TOOL_CMDS=()
  [ -e "$file" ] || return 0
  [ -f "$file" ] && [ -r "$file" ] || {
    echo "error: config/lane-preflight is not a readable file" >&2
    return 1
  }
  while IFS= read -r line || [ -n "$line" ]; do
    n=$((n + 1))
    line=${line%$'\r'}
    read -r name req rest <<<"$line"
    case "$name" in '' | '#'*) continue ;; esac
    if [ -z "$req" ]; then
      echo "error: config/lane-preflight line $n names no requirement" >&2
      return 1
    fi
    case "$req" in
      ak-grant)
        read -ra words <<<"$rest"
        for word in ${words[@]+"${words[@]}"}; do
          case "$word" in
            phase=*)
              case "$FM_LANE_BYPASS_PHASES" in
                *" ${word#phase=} "*) ;;
                *) echo "error: config/lane-preflight line $n: phase must be one of$FM_LANE_BYPASS_PHASES" >&2; return 1 ;;
              esac
              ;;
            margin=*)
              case "${word#margin=}" in
                '' | *[!0-9]*) echo "error: config/lane-preflight line $n: margin must be whole minutes" >&2; return 1 ;;
              esac
              ;;
            *) echo "error: config/lane-preflight line $n: unknown ak-grant option '$word'" >&2; return 1 ;;
          esac
          [ "$name" = "$project" ] || continue
          case "$word" in
            phase=*) FM_LANE_PHASE=${word#phase=} ;;
            margin=*) FM_LANE_MARGIN=$((10#${word#margin=})) ;;
          esac
        done
        [ "$name" = "$project" ] && FM_LANE_AK=1
        ;;
      tool)
        read -r label rest <<<"$rest"
        case "$label" in
          '' | *[!A-Za-z0-9._-]*) echo "error: config/lane-preflight line $n: tool needs a label of letters, digits, dot, dash or underscore" >&2; return 1 ;;
        esac
        [ -n "$rest" ] || { echo "error: config/lane-preflight line $n: tool $label has no command" >&2; return 1; }
        if [ "$name" = "$project" ]; then
          FM_LANE_TOOL_LABELS+=("$label")
          FM_LANE_TOOL_CMDS+=("$rest")
        fi
        ;;
      *)
        echo "error: config/lane-preflight line $n: unknown requirement '$req' (expected ak-grant or tool)" >&2
        return 1
        ;;
    esac
    [ "$name" = "$project" ] && FM_LANE_DECLARED=1
  done < "$file"
  return 0
}

fm_lane_real() {  # <path>
  (CDPATH='' cd -- "$1" 2>/dev/null && pwd -P) || printf '%s\n' "$1"
}

# Validate the recorded reservation, or take a new one when none is recorded.
# Sets FM_LANE_RESERVED_WT; appends to FM_LANE_FAILURES and returns 1 when the
# copy cannot be used.
fm_lane_reserve() {  # <task-id> <project-dir> <home> <state-dir>
  local id=$1 proj=$2 home=$3 state=$4 record="$4/$1.lane-reserve" wt='' status tmp
  FM_LANE_RESERVED_WT=
  if [ -f "$record" ] && [ ! -L "$record" ]; then
    wt=$(sed -n 's/^worktree=//p' "$record" | head -1)
  fi
  if [ -z "$wt" ]; then
    wt=$(cd "$proj" && treehouse get --lease --lease-holder "$id" 2>/dev/null) || wt=
    wt=$(printf '%s\n' "$wt" | tail -1)
    if [ -z "$wt" ]; then
      FM_LANE_FAILURES+=("agent-kit grant: could not reserve a pool copy for this lane; check the project's treehouse pool, then re-run the spawn")
      return 1
    fi
    if ! fm_treehouse_pool_slot "$proj" "$wt"; then
      FM_LANE_FAILURES+=("agent-kit grant: the pool lease returned $wt, which is not a pool slot of this project; it may stay leased, release it with treehouse return --force $wt from $proj")
      return 1
    fi
    if ! fm_treehouse_slot_owner_claim "$wt" "$id" "$home"; then
      FM_LANE_FAILURES+=("agent-kit grant: could not claim reserved copy $wt for this task; it stays leased, release it with treehouse return --force $wt from $proj")
      return 1
    fi
    tmp="$record.tmp.${BASHPID:-$$}"
    if ! { printf 'worktree=%s\n' "$wt" > "$tmp" && mv -f "$tmp" "$record"; }; then
      rm -f "$tmp"
      FM_LANE_FAILURES+=("agent-kit grant: could not record reserved copy $wt; it stays leased and claimed, release it with treehouse return --force $wt from $proj")
      return 1
    fi
  fi
  if [ ! -d "$wt" ] || ! fm_treehouse_pool_slot "$proj" "$wt"; then
    FM_LANE_FAILURES+=("agent-kit grant: reserved copy $wt is no longer a pool slot; remove state/$id.lane-reserve to reserve a new copy, then re-run the spawn")
    return 1
  fi
  fm_treehouse_slot_owner_state "$wt" "$id"
  if [ "$FM_TREEHOUSE_SLOT_OWNER" != mine ]; then
    FM_LANE_FAILURES+=("agent-kit grant: reserved copy $wt is claimed by another task or unreadable; remove state/$id.lane-reserve to reserve a new copy, then re-run the spawn")
    return 1
  fi
  if ! status=$(git -C "$wt" status --porcelain --untracked-files=all 2>/dev/null) || [ -n "$status" ]; then
    FM_LANE_FAILURES+=("agent-kit grant: reserved copy $wt is not clean; inspect and clean it, then re-run the spawn")
    return 1
  fi
  FM_LANE_RESERVED_WT=$wt
}

# Check the supplied grant (its path already screened for control characters)
# against the reserved copy; the chain stops at the first unmet condition. Appends to FM_LANE_FAILURES and returns 1 on failure.
fm_lane_check_grant() {  # <task-id> <grant-file> <copy>
  local id=$1 grant=$2 wt=$3 gate fields g_task g_wt g_exp g_covers exp_s now_s
  case "$grant" in /*) ;; *) grant="$PWD/$grant" ;; esac
  if [ ! -f "$grant" ] || [ ! -r "$grant" ] ||
    ! fields=$(jq -r '[(.task_id // ""), (.worktree // ""), (.expires_at // ""), ((.covers // []) | join(" "))] | join("\u001f")' "$grant" 2>/dev/null); then
    FM_LANE_FAILURES+=("agent-kit grant: $grant is not a readable grant file")
    return 1
  fi
  IFS=$'\x1f' read -r g_task g_wt g_exp g_covers <<<"$fields"
  if [ "$g_task" != "$id" ]; then
    FM_LANE_FAILURES+=("agent-kit grant: $grant is for another task; issue one for $id")
    return 1
  fi
  if [ -z "$g_wt" ]; then
    FM_LANE_FAILURES+=("agent-kit grant: $grant names no worktree; issue one bound to $wt")
    return 1
  fi
  if [ "$(fm_lane_real "$g_wt")" != "$(fm_lane_real "$wt")" ]; then
    FM_LANE_FAILURES+=("agent-kit grant: $grant names another worktree; issue one bound to $wt")
    return 1
  fi
  case " $g_covers " in
    *" $FM_LANE_PHASE "*) ;;
    *)
      FM_LANE_FAILURES+=("agent-kit grant: $grant does not cover $FM_LANE_PHASE")
      return 1
      ;;
  esac
  now_s=$(date +%s)
  if ! exp_s=$(date -u -d "$g_exp" +%s 2>/dev/null) &&
    ! exp_s=$(date -u -j -f '%Y-%m-%dT%H:%M:%S' "${g_exp%%.*}" +%s 2>/dev/null); then
    FM_LANE_FAILURES+=("agent-kit grant: $grant has an unreadable expires_at")
    return 1
  fi
  if [ "$exp_s" -le $((now_s + FM_LANE_MARGIN * 60)) ]; then
    FM_LANE_FAILURES+=("agent-kit grant: $grant expires at $g_exp, within the ${FM_LANE_MARGIN}m margin; issue a fresh one")
    return 1
  fi
  gate=${FM_LANE_AK_GATE:-$FM_LANE_PREFLIGHT_LIB_DIR/../.cursor/bin/ak-gate.mjs}
  if ! (cd "$wt" && env -u AK_LIFECYCLE_POLICY node "$gate" bypass check \
    --grant "$grant" --task "$id" --project "$wt") >/dev/null 2>&1; then
    FM_LANE_FAILURES+=("agent-kit grant: bypass check refused $grant from $wt; run that check from the copy to see why")
    return 1
  fi
  FM_LANE_GRANT=$grant
}

fm_lane_check_push() {  # <project-dir>
  local url slug out
  url=$(git -C "$1" config --get remote.origin.url 2>/dev/null) || return 0
  case "$url" in
    git@github.com:*) url="ssh://git@github.com/${url#git@github.com:}" ;;
  esac
  case "$url" in
    https://* | http://* | ssh://*) url=${url#*://} ;;
    *) return 0 ;;
  esac
  url=${url#*@}
  url=${url#www.}
  case "$url" in
    github.com/*) slug=${url#github.com/} ;;
    *) return 0 ;;
  esac
  slug=${slug%/}
  slug=${slug%.git}
  out=$(gh api "repos/$slug" --jq .permissions.push 2>/dev/null) || out=
  [ "$out" = true ] && return 0
  FM_LANE_FAILURES+=("repo access: no push permission on github.com/$slug for the gh account this host uses")
}

fm_lane_check_tools() {  # <project-dir>
  local i rc bound=${FM_LANE_PROBE_TIMEOUT:-30}
  case "$bound" in '' | 0* | *[!0-9]*) bound=30 ;; esac
  for i in "${!FM_LANE_TOOL_LABELS[@]}"; do
    rc=0
    (cd "$1" && fm_exec_timed "$bound" 2 bash -c "${FM_LANE_TOOL_CMDS[$i]}") \
      </dev/null >/dev/null 2>&1 || rc=$?
    [ "$rc" -eq 0 ] && continue
    if fm_timed_out "$rc"; then
      FM_LANE_FAILURES+=("tool ${FM_LANE_TOOL_LABELS[$i]}: timed out after ${bound}s")
    else
      FM_LANE_FAILURES+=("tool ${FM_LANE_TOOL_LABELS[$i]}: exit $rc")
    fi
  done
}

# shellcheck disable=SC2034 # FM_LANE_RESERVED_WT and FM_LANE_GRANT are output globals read by fm-spawn.sh.
fm_lane_preflight() {  # <task-id> <project-dir> <kind> <backend> <grant> <home> <config> <state> <data>
  local id=$1 proj=$2 kind=$3 backend=$4 grant=$5 home=$6 config=$7 state=$8 data=$9
  local reason held_note='' item gate grant_usable applies
  FM_LANE_RESERVED_WT=
  FM_LANE_GRANT=
  FM_LANE_FAILURES=()
  fm_lane_parse "$config" "$(basename "$proj")" || return 1
  if [ -n "$grant" ] && [ "$FM_LANE_AK" != 1 ]; then
    echo "error: --ak-grant was given, but config/lane-preflight declares no ak-grant for $(basename "$proj")" >&2
    return 1
  fi
  [ "$FM_LANE_DECLARED" = 1 ] || return 0
  applies=0
  fm_backlog_transition_applies "$config" "$data" "$kind" 2>/dev/null || applies=$?
  case "$applies" in
    0)
      if ! fm_backlog_row_probe "$data" "$id" 2>/dev/null; then
        echo "error: task $id's backlog item could not be read before the lane preflight (${FM_BACKLOG_ROW_ERROR:-${FM_BACKLOG_ROW_RESULT:-unreadable}})" >&2
        return 1
      fi
      fm_backlog_row_dispatchable "$FM_BACKLOG_ROW_STATE" || return 5
      ;;
    1) ;;
    *)
      echo "error: task $id's backlog cannot be read before the lane preflight (${FM_BACKLOG_TRANSITION_ERROR:-inaccessible})" >&2
      return 1
      ;;
  esac
  if [ "$FM_LANE_AK" = 1 ]; then
    case "$backend" in
      orca | t3code)
        FM_LANE_FAILURES+=("agent-kit grant: adopting a reserved copy is not supported on this runtime [$backend]; dispatch this lane on a pool-backed runtime")
        ;;
      *)
        grant_usable=1
        case "$grant" in
          *[[:cntrl:]]*)
            FM_LANE_FAILURES+=("agent-kit grant: the --ak-grant path contains control characters; pass a plain path")
            grant_usable=0
            ;;
        esac
        if fm_lane_reserve "$id" "$proj" "$home" "$state" && [ "$grant_usable" = 1 ]; then
          if [ -z "$grant" ]; then
            gate="$FM_LANE_PREFLIGHT_LIB_DIR/../.cursor/bin/ak-gate.mjs"
            FM_LANE_FAILURES+=("agent-kit grant missing: from $home run node $gate bypass grant --task $id --by <supervisor> --reason <why> --out $data/$id/ak-grant.json --project $proj --worktree $FM_LANE_RESERVED_WT, then release this hold and re-run the spawn with --ak-grant $data/$id/ak-grant.json; to abandon the lane instead, run treehouse return --force $FM_LANE_RESERVED_WT from $proj and remove $state/$id.lane-reserve")
          else
            fm_lane_check_grant "$id" "$grant" "$FM_LANE_RESERVED_WT" || true
          fi
        fi
        ;;
    esac
  fi
  [ "$kind" != ship ] || fm_lane_check_push "$proj"
  fm_lane_check_tools "$proj"
  [ "${#FM_LANE_FAILURES[@]}" -gt 0 ] || return 0
  reason="lane preflight:"
  for item in "${FM_LANE_FAILURES[@]}"; do
    reason="$reason $item;"
  done
  reason=${reason%;}
  reason=${reason//(/[}
  reason=${reason//)/]}
  reason=$(printf '%s' "$reason" | tr '\n\r\t' '   ')
  if [ "$applies" = 0 ]; then
    fm_backlog_mutate "$data" hold "$id" --reason "$reason" --kind external ||
      held_note="; the backlog item is NOT held: ${FM_BACKLOG_TRANSITION_ERROR:-tasks-axi hold failed}"
  else
    held_note="; the backlog item is NOT held: this home's backlog is not managed by tasks-axi"
  fi
  FM_LANE_RESERVED_WT=
  FM_LANE_GRANT=
  printf 'blocked: task %s was not launched - %s%s\n' "$id" "$reason" "$held_note" >&2
  return "$FM_LANE_HELD_EXIT"
}
