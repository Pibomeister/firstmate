# shellcheck shell=bash
# fm-lane-preflight-lib.sh - check a lane's agent-kit grant and declared access
# before bin/fm-spawn.sh launches it.
#
# Usage: . bin/fm-lane-preflight-lib.sh
#        fm_lane_preflight <task-id> <project-dir> <ship|scout> <backend> \
#          <grant-file-or-empty> <home> <config-dir> <state-dir> <data-dir> \
#          <delivery-mode> <spawn-command>
#
# Returns 0 when the lane may launch, 4 after reporting a missing prerequisite
# and attempting an external backlog hold, 5 when the backlog row is not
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
#   <project> ak-grant gate=<path> sha256=<hex> adapter=<identity> [margin=<whole minutes>]
#   <project> tool <label> <command...>
# where <project> is the project directory's basename (one word). A project
# with no line is not gated at all. Grants must cover super-align; margin
# defaults to 30. ak-grant has no default gate: gate= is the absolute path of
# the approved agent-kit ak-gate.mjs bundle, sha256= its 64 lowercase hex digit
# digest, and adapter= the approved fork/core/adapter identity (one word); a
# line missing any of them is malformed. A tool label is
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
#   The record also names project=. A recorded reservation is reused, never doubled; it must still be a pool
#   slot claimed by this task and clean. Spawn never issues a grant: without
#   one the hold carries the exact `bypass grant` command bound to that copy,
#   run from the home, writing under data/<task>/. With one, the grant chain
#   stops at its first unmet condition: no control characters in the path,
#   task_id is this task, worktree is the reserved copy, covers includes the
#   super-align entry phase, expires_at is later than now plus the margin, and
#   the pinned gate passes `bypass check --run lane-preflight-<task>` run from
#   the copy with AK_LIFECYCLE_POLICY unset and no --phase, so no phase use is
#   recorded on the worker's behalf. The pinned gate's digest is verified before
#   every check and before the hold names it in a grant command; a missing or
#   mismatched bundle fails the check and is never replaced by another copy. On
#   0, FM_LANE_GATE, FM_LANE_GATE_SHA256 and FM_LANE_ADAPTER name the verified
#   gate for the task record.
# - A publishing ship (no-mistakes or direct-PR) whose origin URL (raw config,
#   before insteadOf) is on github.com needs
#   `gh api repos/<owner>/<repo> --hostname github.com --jq .permissions.push`
#   to print true, regardless of an ambient GH_HOST.
# - Each tool probe must exit 0 within the timeout. The gh read and the
#   gate check share that bound; the pool lease is bounded at 120 seconds.
#
# On any failed prerequisite the task's backlog item gets an external hold
# (`tasks-axi hold --kind external`) naming the task, each missing check and
# its owner (supervisor for grants/reservations/runtime, captain for access),
# and repair, unhold and exact spawn commands. Only fixed check names and tool
# labels are reported, never probe commands or output. The same summary goes
# to stderr and state/<task>.status as
# `blocked [key=lane-preflight] [at=<epoch>]: <summary>` immediately, including
# when the backlog hold cannot be written (the summary then says NOT held).
# A successful fresh dispatch resolves this keyed blocker without closing
# unrelated decisions.
# A reservation is kept on every failure, because a grant may already name
# that copy; the hold names `fm-teardown.sh <task>`, which calls
# fm_lane_release to return a dropped lane's clean copy, its claim and record. A row that is not dispatchable is reported as 5 before any check,
# so the spawn refuses it exactly as it would without a declaration.

FM_LANE_PREFLIGHT_LIB_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=bin/fm-timeout-lib.sh
declare -F fm_exec_timed >/dev/null 2>&1 || . "$FM_LANE_PREFLIGHT_LIB_DIR/fm-timeout-lib.sh"
# shellcheck source=bin/fm-wake-lib.sh
declare -F fm_treehouse_slot_owner_claim >/dev/null 2>&1 || . "$FM_LANE_PREFLIGHT_LIB_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-tasks-axi-lib.sh
declare -F fm_tasks_axi_compatible >/dev/null 2>&1 || . "$FM_LANE_PREFLIGHT_LIB_DIR/fm-tasks-axi-lib.sh"
# shellcheck source=bin/fm-backlog-transition-lib.sh
declare -F fm_backlog_mutate >/dev/null 2>&1 || . "$FM_LANE_PREFLIGHT_LIB_DIR/fm-backlog-transition-lib.sh"
# shellcheck source=bin/fm-hold-reason-lib.sh
declare -F fm_hold_reason_encode >/dev/null 2>&1 || . "$FM_LANE_PREFLIGHT_LIB_DIR/fm-hold-reason-lib.sh"

FM_LANE_HELD_EXIT=4

# Parse the project's declaration lines into FM_LANE_* globals. Returns 1 with
# a message on a malformed line, 0 otherwise; FM_LANE_DECLARED is 1 when the
# project has any line.
fm_lane_parse() {  # <config-dir> <project-name>
  local file="$1/lane-preflight" project=$2 line n=0 name req rest word label gate sha adapter margin
  local seen_ak_projects=$'\n' has_margin
  local -a words
  FM_LANE_DECLARED=0
  FM_LANE_AK=0
  FM_LANE_MARGIN=30
  FM_LANE_GATE=
  FM_LANE_GATE_SHA256=
  FM_LANE_ADAPTER=
  FM_LANE_TOOL_LABELS=()
  FM_LANE_TOOL_CMDS=()
  [ -e "$file" ] || [ -L "$file" ] || return 0
  [ ! -L "$file" ] && [ -f "$file" ] && [ -r "$file" ] || {
    echo "error: config/lane-preflight is not a readable regular file" >&2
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
        case "$seen_ak_projects" in
          *$'\n'"${name}"$'\n'*)
            echo "error: config/lane-preflight line $n: duplicate ak-grant declaration for $name" >&2
            return 1
            ;;
        esac
        seen_ak_projects="${seen_ak_projects}${name}"$'\n'
        read -ra words <<<"$rest"
        gate='' sha='' adapter='' margin='' has_margin=0
        for word in ${words[@]+"${words[@]}"}; do
          case "$word" in
            margin=*)
              if [ "$has_margin" = 1 ]; then
                echo "error: config/lane-preflight line $n: duplicate margin= option" >&2
                return 1
              fi
              margin=${word#margin=}
              case "$margin" in
                '' | *[!0-9]*) echo "error: config/lane-preflight line $n: margin must be whole minutes" >&2; return 1 ;;
              esac
              [ "${#margin}" -le 6 ] || { echo "error: config/lane-preflight line $n: margin is too large" >&2; return 1; }
              has_margin=1
              ;;
            gate=/*)
              if [ -n "$gate" ]; then
                echo "error: config/lane-preflight line $n: duplicate gate= option" >&2
                return 1
              fi
              gate=${word#gate=}
              case "$gate" in
                / | */ | *//* | */./* | */../* | */. | */.. | *[[:cntrl:]]*)
                  echo "error: config/lane-preflight line $n: gate must be a canonical absolute file path" >&2
                  return 1
                  ;;
              esac
              ;;
            gate=*) echo "error: config/lane-preflight line $n: gate must be an absolute path" >&2; return 1 ;;
            sha256=*)
              if [ -n "$sha" ]; then
                echo "error: config/lane-preflight line $n: duplicate sha256= option" >&2
                return 1
              fi
              sha=${word#sha256=}
              case "$sha" in
                *[!0-9a-f]*) sha= ;;
              esac
              [ "${#sha}" -eq 64 ] || { echo "error: config/lane-preflight line $n: sha256 must be 64 lowercase hex digits" >&2; return 1; }
              ;;
            adapter=?*)
              if [ -n "$adapter" ]; then
                echo "error: config/lane-preflight line $n: duplicate adapter= option" >&2
                return 1
              fi
              adapter=${word#adapter=}
              case "$adapter" in
                *[!A-Za-z0-9._/@:+-]*)
                  echo "error: config/lane-preflight line $n: adapter contains disallowed characters" >&2
                  return 1
                  ;;
              esac
              ;;
            *) echo "error: config/lane-preflight line $n: unknown ak-grant option '$word'" >&2; return 1 ;;
          esac
        done
        if [ -z "$gate" ] || [ -z "$sha" ] || [ -z "$adapter" ]; then
          echo "error: config/lane-preflight line $n: ak-grant needs the pinned gate=, sha256= and adapter=" >&2
          return 1
        fi
        if [ "$name" = "$project" ]; then
          FM_LANE_AK=1
          FM_LANE_GATE=$gate
          FM_LANE_GATE_SHA256=$sha
          FM_LANE_ADAPTER=$adapter
          if [ "$has_margin" = 1 ]; then
            FM_LANE_MARGIN=$((10#$margin))
          fi
        fi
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
  local id=$1 proj=$2 home=$3 state=$4 record="$4/$1.lane-reserve" wt='' status unpushed tmp
  FM_LANE_RESERVED_WT=
  if [ -e "$record" ] || [ -L "$record" ]; then
    if [ ! -f "$record" ] || [ -L "$record" ]; then
      FM_LANE_FAILURES+=("owner=supervisor; missing=readable reservation record; inspect the recorded lease")
      return 1
    fi
    wt=$(sed -n 's/^worktree=//p' "$record" | head -1)
    if [ -z "$wt" ]; then
      FM_LANE_FAILURES+=("owner=supervisor; missing=usable reservation record; inspect the recorded lease")
      return 1
    fi
  fi
  if [ -z "$wt" ]; then
    wt=$(cd "$proj" && fm_exec_timed 120 2 treehouse get --lease --lease-holder "$id" 2>/dev/null) || wt=
    wt=$(printf '%s\n' "$wt" | tail -1)
    if [ -z "$wt" ]; then
      FM_LANE_FAILURES+=("owner=supervisor; missing=pool reservation; repair the project treehouse pool")
      return 1
    fi
    # Persist the lease before checking membership or writing the slot claim.
    # A failure in either check must leave a path that a retry or teardown can
    # find, rather than taking a second invisible lease.
    tmp="$record.tmp.${BASHPID:-$$}"
    if ! { printf 'worktree=%s\nproject=%s\n' "$wt" "$proj" > "$tmp" && mv -f "$tmp" "$record"; }; then
      rm -f "$tmp"
      if fm_treehouse_pool_slot "$proj" "$wt" &&
        status=$(git -C "$wt" status --porcelain --untracked-files=all 2>/dev/null) && [ -z "$status" ] &&
        unpushed=$(git -C "$wt" log --oneline HEAD --not --exclude='no-mistakes/*' --remotes -- 2>/dev/null) && [ -z "$unpushed" ]; then
        (cd "$proj" && fm_exec_timed 120 2 treehouse return "$wt" --if-lease-holder "$id" --force) </dev/null >/dev/null 2>&1 || true
      fi
      FM_LANE_FAILURES+=("owner=supervisor; missing=reservation record; inspect the lease at $wt and repair the state directory")
      return 1
    fi
    if ! fm_treehouse_pool_slot "$proj" "$wt"; then
      FM_LANE_FAILURES+=("owner=supervisor; missing=pool slot membership; repair the treehouse pool reservation")
      return 1
    fi
    if ! fm_treehouse_slot_owner_claim "$wt" "$id" "$home"; then
      FM_LANE_FAILURES+=("owner=supervisor; missing=reservation claim; repair the treehouse reservation ownership")
      return 1
    fi
  fi
  if [ ! -d "$wt" ] || ! fm_treehouse_pool_slot "$proj" "$wt"; then
    FM_LANE_FAILURES+=("owner=supervisor; missing=pool slot membership; repair the recorded reservation")
    return 1
  fi
  fm_treehouse_slot_owner_state "$wt" "$id"
  if [ "$FM_TREEHOUSE_SLOT_OWNER" != mine ]; then
    FM_LANE_FAILURES+=("owner=supervisor; missing=reservation ownership; repair the recorded reservation claim")
    return 1
  fi
  if ! status=$(git -C "$wt" status --porcelain --untracked-files=all 2>/dev/null) || [ -n "$status" ]; then
    FM_LANE_FAILURES+=("owner=supervisor; missing=clean reservation; inspect and repair the reserved copy")
    return 1
  fi
  FM_LANE_RESERVED_WT=$wt
}

fm_lane_probe_bound() {
  local bound=${FM_LANE_PROBE_TIMEOUT:-30}
  case "$bound" in '' | 0* | *[!0-9]*) bound=30 ;; esac
  printf '%s\n' "$bound"
}

# Compute the digest of a gate bundle, including a private copy made for the
# check itself. A missing, symlinked, or unreadable file yields an empty digest.
fm_lane_gate_digest() {  # <path>
  local digest=''
  if [ ! -L "$1" ] && [ -f "$1" ] && [ -r "$1" ]; then
    if command -v shasum >/dev/null 2>&1; then
      digest=$(shasum -a 256 < "$1" 2>/dev/null | awk '{print $1}')
    else
      digest=$(sha256sum < "$1" 2>/dev/null | awk '{print $1}')
    fi
  fi
  printf '%s\n' "$digest"
}

# Verify the configured path before any reservation. The later execution uses
# its own verified copy, so changing the path during reservation cannot switch
# the bundle that checks the grant.
fm_lane_check_gate() {
  local digest
  digest=$(fm_lane_gate_digest "$FM_LANE_GATE")
  [ -n "$digest" ] && [ "$digest" = "$FM_LANE_GATE_SHA256" ] && return 0
  FM_LANE_FAILURES+=("owner=supervisor; missing=pinned agent-kit gate $FM_LANE_ADAPTER; restore the pinned gate bundle or update its pin in config/lane-preflight")
  return 1
}

# Sentinel return code for snapshot/copy/pin failure so ak-gate.mjs CLI/usage
# exit code 2 cannot masquerade as a pinned-bundle digest mismatch.
FM_LANE_GATE_PIN_RC=86

fm_lane_run_pinned_gate() (  # <task-id> <grant-file> <copy> <timeout>
  local id=$1 grant=$2 wt=$3 bound=$4 snapshot digest rc=0
  [ ! -L "$FM_LANE_GATE" ] && [ -f "$FM_LANE_GATE" ] && [ -r "$FM_LANE_GATE" ] || return "$FM_LANE_GATE_PIN_RC"
  snapshot=$(umask 077; mktemp -d "${TMPDIR:-/tmp}/fm-lane-gate.XXXXXX") || return "$FM_LANE_GATE_PIN_RC"
  trap 'rm -f -- "$snapshot/ak-gate.mjs"; rmdir -- "$snapshot" 2>/dev/null || true' EXIT
  cp -- "$FM_LANE_GATE" "$snapshot/ak-gate.mjs" || return "$FM_LANE_GATE_PIN_RC"
  digest=$(fm_lane_gate_digest "$snapshot/ak-gate.mjs")
  [ "$digest" = "$FM_LANE_GATE_SHA256" ] || return "$FM_LANE_GATE_PIN_RC"
  CDPATH='' cd -- "$wt" || return 1
  # Run fm_exec_timed inside an inner subshell so its exec does not replace
  # this subshell and skip the EXIT trap that cleans up $snapshot.
  (
    unset AK_LIFECYCLE_POLICY AK_LIFECYCLE_SUPERVISOR AK_LIFECYCLE_SUPERVISOR_DECLARATION NODE_OPTIONS
    fm_exec_timed "$bound" 2 node "$snapshot/ak-gate.mjs" bypass check \
      --grant "$grant" --task "$id" --project "$wt" --run "lane-preflight-$id" </dev/null
  ) || rc=$?
  [ "$rc" -eq 0 ] && return 0
  return 1
)

# Parse an ISO-8601/RFC-3339 timestamp with explicit Z or +-HH:MM offset into
# whole epoch seconds using node's Date.parse (matching ak-gate.mjs on both
# Linux and macOS).
fm_lane_parse_iso_epoch() {  # <iso-timestamp>
  case "${1:-}" in
    [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T*) ;;
    *) return 1 ;;
  esac
  env -u NODE_OPTIONS node -e '
    const s = process.argv[1] || "";
    if (!/^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:\d{2})$/.test(s)) process.exit(1);
    const ms = Date.parse(s);
    if (!Number.isFinite(ms)) process.exit(1);
    process.stdout.write(String(Math.floor(ms / 1000)) + "\n");
  ' -- "$1" 2>/dev/null
}

# Check the supplied grant (its path already screened for control characters)
# against the reserved copy; the chain stops at the first unmet condition. Appends to FM_LANE_FAILURES and returns 1 on failure.
fm_lane_check_grant() {  # <task-id> <grant-file> <copy>
  local id=$1 grant=$2 wt=$3 bound fields g_task g_wt g_exp g_has_align exp_s now_s gate_rc=0
  case "$grant" in /*) ;; *) grant="$PWD/$grant" ;; esac
  if [ -L "$grant" ] || [ ! -f "$grant" ] || [ ! -r "$grant" ] ||
    ! fields=$(jq -r -e -s '
      if length != 1 or (.[0] | type != "object") then error("not a single JSON object") else .[0] end
      | (.task_id // "") as $t
      | (.worktree // "") as $w
      | (.expires_at // "") as $e
      | if ($t | type != "string") or ($w | type != "string") or ($e | type != "string")
           or ($t | test("[[:cntrl:]]")) or ($w | test("[[:cntrl:]]")) or ($e | test("[[:cntrl:]]"))
        then error("invalid field")
        else
          [ $t, $w, $e, (if ((.covers | type == "array") and any(.covers[]; . == "super-align")) then "1" else "0" end) ]
          | join("\u001f")
        end
    ' < "$grant" 2>/dev/null); then
    FM_LANE_FAILURES+=("owner=supervisor; missing=readable agent-kit grant; issue a readable grant")
    return 1
  fi
  IFS=$'\x1f' read -r g_task g_wt g_exp g_has_align <<<"$fields"
  if [ "$g_task" != "$id" ]; then
    FM_LANE_FAILURES+=("owner=supervisor; missing=agent-kit grant task binding; issue a grant for this task")
    return 1
  fi
  if [ -z "$g_wt" ]; then
    FM_LANE_FAILURES+=("owner=supervisor; missing=agent-kit grant worktree binding; issue a grant bound to the reserved copy")
    return 1
  fi
  if [ "$(fm_lane_real "$g_wt")" != "$(fm_lane_real "$wt")" ]; then
    FM_LANE_FAILURES+=("owner=supervisor; missing=agent-kit grant worktree binding; issue a grant bound to the reserved copy")
    return 1
  fi
  if [ "$g_has_align" != 1 ]; then
    FM_LANE_FAILURES+=("owner=supervisor; missing=agent-kit grant super-align coverage; issue a grant covering super-align")
    return 1
  fi
  now_s=$(date +%s)
  if ! exp_s=$(fm_lane_parse_iso_epoch "$g_exp"); then
    FM_LANE_FAILURES+=("owner=supervisor; missing=agent-kit grant expiry; issue a grant with a valid expiry")
    return 1
  fi
  if [ "$exp_s" -le $((now_s + FM_LANE_MARGIN * 60)) ]; then
    FM_LANE_FAILURES+=("owner=supervisor; missing=agent-kit grant expiry margin; issue a fresh grant")
    return 1
  fi
  bound=$(fm_lane_probe_bound)
  fm_lane_run_pinned_gate "$id" "$grant" "$wt" "$bound" >/dev/null 2>&1 || gate_rc=$?
  case "$gate_rc" in
    0) ;;
    "$FM_LANE_GATE_PIN_RC")
      FM_LANE_GATE_PIN_FAILED=1
      FM_LANE_FAILURES+=("owner=supervisor; missing=pinned agent-kit gate $FM_LANE_ADAPTER; restore the pinned gate bundle or update its pin in config/lane-preflight")
      return 1
      ;;
    *)
      FM_LANE_FAILURES+=("owner=supervisor; missing=agent-kit bypass check; repair the supervisor-issued grant")
      return 1
      ;;
  esac
  FM_LANE_GRANT=$grant
}

fm_lane_check_push() {  # <project-dir>
  local url scheme host slug out owner repo
  url=$(git -C "$1" config --get remote.origin.url 2>/dev/null) || return 0
  case "$url" in
    *://*)
      scheme=$(printf '%s' "${url%%://*}" | tr '[:upper:]' '[:lower:]')
      case "$scheme" in
        https | http | ssh | git) url=${url#*://} ;;
        *) return 0 ;;
      esac
      ;;
    /*) return 0 ;;
    *@*:*)
      host=${url%%:*}
      slug=${url#*:}
      url="$host/$slug"
      ;;
    *) return 0 ;;
  esac
  case "$url" in
    */*) ;;
    *) return 0 ;;
  esac
  host=${url%%/*}
  host=${host##*@}
  host=${host%%:*}
  host=$(printf '%s' "$host" | tr '[:upper:]' '[:lower:]')
  host=${host%.}
  host=${host#www.}
  [ "$host" = github.com ] || return 0
  slug=${url#*/}
  slug=${slug%/}
  slug=${slug%.git}
  owner=${slug%%/*}
  repo=${slug#*/}
  if [ -z "$owner" ] || [ -z "$repo" ] || [ "$owner/$repo" != "$slug" ] ||
    [ "$owner" = . ] || [ "$owner" = .. ] || [ "$repo" = . ] || [ "$repo" = .. ] ||
    [[ "$owner" == *[!A-Za-z0-9._-]* ]] || [[ "$repo" == *[!A-Za-z0-9._-]* ]]; then
    FM_LANE_FAILURES+=("owner=captain; missing=repository push permission; grant repository access to the gh account this host uses")
    return 0
  fi
  out=$(fm_exec_timed "$(fm_lane_probe_bound)" 2 gh api "repos/$slug" --hostname "$host" --jq .permissions.push 2>/dev/null </dev/null) || out=
  [ "$out" = true ] && return 0
  FM_LANE_FAILURES+=("owner=captain; missing=repository push permission; grant repository access to the gh account this host uses")
}

fm_lane_check_tools() {  # <project-dir>
  local i rc bound
  [ "${#FM_LANE_TOOL_LABELS[@]}" -gt 0 ] || return 0
  bound=$(fm_lane_probe_bound)
  for i in "${!FM_LANE_TOOL_LABELS[@]}"; do
    rc=0
    (cd "$1" && fm_exec_timed "$bound" 2 bash -c "${FM_LANE_TOOL_CMDS[$i]}") \
      </dev/null >/dev/null 2>&1 || rc=$?
    [ "$rc" -eq 0 ] && continue
    if fm_timed_out "$rc"; then
      FM_LANE_FAILURES+=("owner=captain; missing=tool ${FM_LANE_TOOL_LABELS[$i]} timed out; grant the declared tool access")
    else
      FM_LANE_FAILURES+=("owner=captain; missing=tool ${FM_LANE_TOOL_LABELS[$i]} failed; grant the declared tool access")
    fi
  done
}

# shellcheck disable=SC2034 # FM_LANE_RESERVED_WT and FM_LANE_GRANT are output globals read by fm-spawn.sh.
fm_lane_preflight() {  # <task-id> <project-dir> <kind> <backend> <grant> <home> <config> <state> <data> <mode> <spawn-command>
  local id=$1 proj=$2 kind=$3 backend=$4 grant=$5 home=$6 config=$7 state=$8 data=$9
  local mode=${10} spawn_command=${11} reason held_note='' item grant_usable gate_ok=0 applies
  local grant_command='' resume_grant unhold_command stored_reason drop_command=''
  FM_LANE_RESERVED_WT=
  FM_LANE_GRANT=
  FM_LANE_GATE_PIN_FAILED=0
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
        FM_LANE_FAILURES+=("owner=supervisor; missing=pool-backed runtime; select a runtime supporting reserved copies")
        ;;
      *)
        grant_usable=1
        case "$grant" in
          *[[:cntrl:]]*)
            FM_LANE_FAILURES+=("owner=supervisor; missing=plain agent-kit grant path; supply the grant at the resume path")
            grant_usable=0
            ;;
        esac
        if fm_lane_check_gate; then
          gate_ok=1
        else
          FM_LANE_GATE_PIN_FAILED=1
        fi
        if fm_lane_reserve "$id" "$proj" "$home" "$state" && [ "$grant_usable" = 1 ] && [ "$gate_ok" = 1 ]; then
          if [ -z "$grant" ]; then
            FM_LANE_FAILURES+=("owner=supervisor; missing=agent-kit grant; issue the supervisor grant")
          else
            fm_lane_check_grant "$id" "$grant" "$FM_LANE_RESERVED_WT" || true
          fi
        fi
        ;;
    esac
  fi
  if [ "$kind" = ship ]; then
    case "$mode" in no-mistakes | direct-PR) fm_lane_check_push "$proj" ;; esac
  fi
  fm_lane_check_tools "$proj"
  [ "${#FM_LANE_FAILURES[@]}" -gt 0 ] || return 0
  if [ "$FM_LANE_AK" = 1 ]; then
    resume_grant=${FM_LANE_GRANT:-$data/$id/ak-grant.json}
    printf -v resume_grant '%q' "$resume_grant"
    spawn_command="$spawn_command --ak-grant $resume_grant"
    if [ -z "$FM_LANE_GRANT" ] && [ -n "$FM_LANE_RESERVED_WT" ] && [ "$gate_ok" = 1 ] && [ "$FM_LANE_GATE_PIN_FAILED" != 1 ]; then
      if [ "$(fm_lane_gate_digest "$FM_LANE_GATE")" = "$FM_LANE_GATE_SHA256" ]; then
        printf -v grant_command 'node %q bypass grant --task %q --by <supervisor> --reason <why> --out %s --project %q --worktree %q' \
          "$FM_LANE_GATE" "$id" "$resume_grant" "$proj" "$FM_LANE_RESERVED_WT"
      else
        FM_LANE_FAILURES+=("owner=supervisor; missing=pinned agent-kit gate $FM_LANE_ADAPTER; restore the pinned gate bundle or update its pin in config/lane-preflight")
      fi
    fi
    if [ -f "$state/$id.lane-reserve" ]; then
      printf -v drop_command 'FM_HOME=%q FM_STATE_OVERRIDE=%q %q %q' \
        "$home" "$state" "$FM_LANE_PREFLIGHT_LIB_DIR/fm-teardown.sh" "$id"
    fi
  fi
  printf -v unhold_command 'FM_HOME=%q FM_DATA_OVERRIDE=%q %q unhold %q' \
    "$home" "$data" "$FM_LANE_PREFLIGHT_LIB_DIR/fm-tasks-axi.sh" "$id"
  reason="lane preflight: task $id;"
  for item in "${FM_LANE_FAILURES[@]}"; do
    reason="$reason $item;"
  done
  [ -z "$grant_command" ] || reason="$reason issue or repair grant: $grant_command;"
  [ -z "$drop_command" ] || reason="$reason if dropped, release the reserved copy: $drop_command;"
  reason="$reason resume: $unhold_command; $spawn_command"
  reason=$(printf '%s' "$reason" | tr '\n\r\t' '   ')
  if [ "$applies" = 0 ]; then
    if ! stored_reason=$(fm_hold_reason_encode "$reason") ||
      ! fm_backlog_mutate "$data" hold "$id" --reason "$stored_reason" --kind external >/dev/null 2>&1; then
      held_note="; owner=supervisor; missing=backlog hold; the backlog item is NOT held; repair backlog hold access, then $spawn_command"
    fi
  else
    held_note="; owner=supervisor; missing=tasks-axi backlog hold; the backlog item is NOT held; record the hold manually, then $spawn_command"
  fi
  FM_LANE_RESERVED_WT=
  FM_LANE_GRANT=
  printf 'blocked [key=lane-preflight] [at=%s]: %s%s\n' "$(date +%s)" "$reason" "$held_note" >> "$state/$id.status"
  printf 'blocked: task %s was not launched - %s%s\n' "$id" "$reason" "$held_note" >&2
  return "$FM_LANE_HELD_EXIT"
}

# Release the reservation of a held lane that never launched: return its clean
# copy with no commits absent from remotes under the Treehouse project lock,
# drop this task's claim, and remove state/<task>.lane-reserve. A copy with
# unlanded work, a live task record, or unsafe pool/slot ownership is refused
# and its reservation record is kept.
fm_lane_release() {  # <task-id> <state-dir>
  local id=$1 state=$2 record="$2/$1.lane-reserve" wt proj wt_now proj_now lock status unpushed rc=0
  if [ ! -f "$record" ] || [ -L "$record" ]; then
    echo "error: task $id has no lane reservation to release" >&2
    return 1
  fi
  wt=$(sed -n 's/^worktree=//p' "$record" | head -1)
  proj=$(sed -n 's/^project=//p' "$record" | head -1)
  if [ -z "$wt" ] || [ -z "$proj" ] || ! lock=$(fm_treehouse_project_lock_path "$proj"); then
    echo "error: $record does not name a usable copy and project; nothing was changed" >&2
    return 1
  fi
  fm_lock_try_acquire "$lock" || {
    echo "REFUSED: another Treehouse slot allocation or return is in progress for $proj; nothing was changed" >&2
    return 1
  }
  # shellcheck disable=SC2034 # Read by fm-teardown.sh's EXIT lock cleanup when called from teardown.
  TREEHOUSE_PROJECT_LOCK=$lock
  # shellcheck disable=SC2034
  TREEHOUSE_PROJECT_LOCK_HELD=1
  if [ -e "$state/$id.meta" ] || [ -L "$state/$id.meta" ] ||
    [ -e "$state/$id.backlog-close" ] || [ -L "$state/$id.backlog-close" ]; then
    echo "REFUSED: task $id now has a live task or backlog-close record; nothing was changed" >&2
    rc=1
  elif [ ! -f "$record" ] || [ -L "$record" ]; then
    echo "error: task $id's lane reservation record disappeared or became unsafe; nothing was changed" >&2
    rc=1
  else
    wt_now=$(sed -n 's/^worktree=//p' "$record" | head -1)
    proj_now=$(sed -n 's/^project=//p' "$record" | head -1)
    fm_treehouse_slot_owner_state "$wt" "$id"
    if [ "$wt_now" != "$wt" ] || [ "$proj_now" != "$proj" ] || ! fm_treehouse_pool_slot "$proj" "$wt" ||
      { [ "$FM_TREEHOUSE_SLOT_OWNER" != mine ] && [ "$FM_TREEHOUSE_SLOT_OWNER" != absent ]; }; then
      echo "REFUSED: task $id's recorded lease $wt has unsafe pool membership or slot ownership; its record is kept" >&2
      rc=1
    elif ! status=$(git -C "$wt" status --porcelain --untracked-files=all 2>/dev/null) || [ -n "$status" ]; then
      echo "REFUSED: task $id's reserved copy $wt is dirty or could not be inspected; preserve its work first; nothing was changed" >&2
      rc=1
    elif ! unpushed=$(git -C "$wt" log --oneline HEAD --not --exclude='no-mistakes/*' --remotes -- 2>/dev/null) || [ -n "$unpushed" ]; then
      echo "REFUSED: task $id's reserved copy $wt has commits not on a remote or could not be inspected; preserve its work first; nothing was changed" >&2
      rc=1
    elif ! (CDPATH='' cd -- "$proj" && fm_exec_timed 120 2 treehouse return "$wt" --if-lease-holder "$id" --force) </dev/null >/dev/null 2>&1; then
      echo "error: could not return task $id's reserved copy $wt; its claim and record are kept" >&2
      rc=1
    else
      fm_treehouse_slot_owner_release "$wt" "$id"
    fi
  fi
  if [ "$rc" -eq 0 ] && ! rm -f -- "$record"; then
    echo "error: could not remove $record" >&2
    rc=1
  fi
  fm_lock_release "$lock" || true
  # shellcheck disable=SC2034 # Read by fm-teardown.sh's EXIT lock cleanup when called from teardown.
  TREEHOUSE_PROJECT_LOCK_HELD=0
  [ "$rc" -ne 0 ] || echo "teardown: released task $id's lane reservation $wt"
  return "$rc"
}
