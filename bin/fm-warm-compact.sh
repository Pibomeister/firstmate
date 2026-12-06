#!/usr/bin/env bash
# fm-warm-compact.sh - check or run idle warm-cache compaction.
#
# Usage:
#   fm-warm-compact.sh [--dry-run] [--host captain|engine|secondmate]
#                      [--harness <name>]
#   fm-warm-compact.sh --help
#
# Off when config/warm-compact is absent. With --dry-run, prints the decision
# and does not compact, write a handoff, or launch a successor.
# --host engine is check-only: it never types /compact.
# docs/configuration.md "Warm-cache compaction" owns the gate and tunables.
# bin/fm-warm-compact-lib.sh owns the decision and the compact or handoff act.
#
# Output, one line:
#   warm-compact host=<captain|engine|secondmate> decision=<due|not-due|blocked>
#     reason=<token> action=<compact|handoff|none> [result=<sent|compacted|
#     launched|requested|dry-run|failed>]
# result is present only when this command acted or --dry-run named an act.
#
# --host defaults to secondmate in a marked second-mate home, else captain.
# --harness overrides detection of the lock holder's runtime. A missing lock
# or a lock pid that is not a verified harness is blocked (harness-unknown)
# and writes nothing.
# Test-only: FM_TEST_SEAM=1 enables FM_WARM_COMPACT_IDLE_SECONDS,
# FM_WARM_COMPACT_TRANSCRIPT, FM_WARM_COMPACT_BUSY, FM_WARM_COMPACT_COMPOSER,
# FM_WARM_COMPACT_NOW, FM_WARM_COMPACT_AUTHORIZED, and the handoff bin
# overrides owned by the lib.
set -eu
umask 077
case "${1:-}" in
  -h|--help) sed -n '2,${/^#/!q;p;}' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
esac
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
DRY=0
HOST=''
HARNESS=''
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY=1; shift ;;
    --host)
      [ $# -ge 2 ] || { printf 'usage: fm-warm-compact.sh [--dry-run] [--host captain|engine|secondmate] [--harness <name>]\n' >&2; exit 2; }
      case "$2" in
        captain | engine | secondmate) HOST=$2 ;;
        *) printf 'error: --host must be captain, engine, or secondmate\n' >&2; exit 2 ;;
      esac
      shift 2
      ;;
    --harness)
      [ $# -ge 2 ] || { printf 'usage: fm-warm-compact.sh [--dry-run] [--host captain|engine|secondmate] [--harness <name>]\n' >&2; exit 2; }
      HARNESS=$2
      shift 2
      ;;
    *) printf 'usage: fm-warm-compact.sh [--dry-run] [--host captain|engine|secondmate] [--harness <name>]\n' >&2; exit 2 ;;
  esac
done

# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-supervisor-target-lib.sh
. "$SCRIPT_DIR/fm-supervisor-target-lib.sh"
# shellcheck source=bin/fm-primary-scope-lib.sh
. "$SCRIPT_DIR/fm-primary-scope-lib.sh"
# shellcheck source=bin/fm-warm-compact-lib.sh
. "$SCRIPT_DIR/fm-warm-compact-lib.sh"

if [ -z "$HOST" ]; then
  if fm_root_is_secondmate_home "$FM_HOME"; then
    HOST=secondmate
  else
    HOST=captain
  fi
fi

enabled=0
if fm_warm_compact_config "$CONFIG"; then
  enabled=1
fi

idle=''
tokens=''
compacted=0
busy=unknown
composer=unknown
account=match
dispatches=0
auto=${FM_WARM_COMPACT_AUTO:-on}
transcript=''
backend=''
target=''
now=''
action=none
decision=not-due
reason=off
result=''
stamp=''

if [ "${FM_TEST_SEAM:-}" = 1 ]; then
  [ -z "${FM_WARM_COMPACT_TRANSCRIPT:-}" ] || transcript=$FM_WARM_COMPACT_TRANSCRIPT
  [ -z "${FM_WARM_COMPACT_NOW:-}" ] || now=$FM_WARM_COMPACT_NOW
fi

if [ "$HOST" = engine ]; then
  session=$(sed -n 's/^session=//p' "$STATE/.supervision-host-engine" 2>/dev/null | head -n 1 || true)
  [ -n "$transcript" ] || transcript=$(fm_warm_compact_engine_transcript "$session") || transcript=
  ended=$(sed -n 's/^ended=//p' "$STATE/.supervision-host-engine" 2>/dev/null | head -n 1 || true)
  case "$ended" in
    '' | *[!0-9]*) idle='' ;;
    *)
      [ -n "$now" ] || now=$(date +%s)
      if [ "$now" -ge "$ended" ]; then idle=$((now - ended)); else idle=''; fi
      ;;
  esac
  if [ "$(sed -n 's/^compacted=//p' "$STATE/.supervision-host-engine" 2>/dev/null | head -n 1)" = "$ended" ] \
    && [ -n "$ended" ]; then
    compacted=1
  fi
  busy=idle
  composer=empty
  HARNESS=${HARNESS:-claude}
else
  if [ -z "$transcript" ]; then
    sid=$(head -n 1 "$STATE/.lock-session" 2>/dev/null || true)
    transcript=$(fm_warm_compact_engine_transcript "$sid") || transcript=
  fi
  if [ "${FM_TEST_SEAM:-}" = 1 ] && [ -n "${FM_WARM_COMPACT_IDLE_SECONDS:-}" ]; then
    idle=$FM_WARM_COMPACT_IDLE_SECONDS
  else
    idle=$(fm_warm_compact_idle_seconds "$transcript" "$now") || idle=
  fi
  if [ "${FM_TEST_SEAM:-}" = 1 ] && [ -n "${FM_WARM_COMPACT_BUSY:-}" ]; then
    busy=$FM_WARM_COMPACT_BUSY
    composer=${FM_WARM_COMPACT_COMPOSER:-unknown}
  else
    if target=$(discover_supervisor_target 2>/dev/null) && backend=$(discover_supervisor_backend 2>/dev/null); then
      busy=$(fm_backend_busy_state "$backend" "$target" 2>/dev/null || printf unknown)
      composer=$(fm_backend_composer_state "$backend" "$target" 2>/dev/null || printf unknown)
    fi
  fi
  if [ -z "$HARNESS" ]; then
    lock_pid=$(cat "$STATE/.lock" 2>/dev/null || true)
    HARNESS=$(fm_warm_compact_lock_harness "$lock_pid")
  elif ! fm_warm_compact_harness_known "$HARNESS"; then
    HARNESS=unknown
  fi
  account=$(fm_warm_compact_account_match "$CONFIG" "$HARNESS" "$transcript")
  dispatches=$(fm_warm_compact_dispatches_open "$STATE")
  stamp=$(fm_warm_compact_last_stamp "$transcript") || stamp=
  if [ -n "$stamp" ] && fm_warm_compact_episode_done "$STATE" "$stamp"; then
    compacted=1
  fi
fi

tokens=$(fm_warm_compact_context_tokens "$transcript") || tokens=

pair=$(fm_warm_compact_decide "$enabled" "$idle" "$tokens" "$compacted" \
  "${FM_WARM_COMPACT_IDLE:-0}" "${FM_WARM_COMPACT_DEADLINE:-0}" "${FM_WARM_COMPACT_MIN:-0}" \
  "$busy" "$composer" "$account" "$dispatches" "$auto")
decision=${pair%%$'\t'*}
reason=${pair#*$'\t'}

if [ "$decision" = due ]; then
  action=$(fm_warm_compact_action "$HARNESS" "$HOST")
  if [ "$action" = unknown ]; then
    decision=blocked
    reason='harness-unknown'
    action=none
  elif [ "$HOST" = engine ] && [ "$DRY" = 0 ]; then
    action=none
  elif [ "$action" = compact ]; then
    if [ "$DRY" = 1 ]; then
      result='dry-run'
    else
      if [ -z "$backend" ] || [ -z "$target" ]; then
        if target=$(discover_supervisor_target 2>/dev/null) && backend=$(discover_supervisor_backend 2>/dev/null); then
          :
        else
          result=failed
        fi
      fi
      if [ -z "$result" ]; then
        if [ "$(fm_backend_busy_state "$backend" "$target" 2>/dev/null || printf unknown)" != idle ] \
          || [ "$(fm_backend_composer_state "$backend" "$target" 2>/dev/null || printf unknown)" != empty ]; then
          decision=blocked
          reason=busy
          action=none
        elif [ "$(fm_backend_send_text_submit "$backend" "$target" /compact 3 0.4 0.4 2>/dev/null)" = empty ]; then
          result=sent
        else
          result=failed
        fi
      fi
    fi
  else
    export FM_HOME STATE
    result=$(fm_warm_compact_handoff "$HOST" "$DRY")
    if [ "$result" = unauthorized ]; then
      decision=blocked
      reason=unauthorized
      action=none
      result=''
    fi
  fi
fi

case "$result" in
  sent | failed | launched | requested)
    if [ -n "$stamp" ]; then
      fm_warm_compact_episode_mark "$STATE" "$stamp" || true
    fi
    ;;
esac

if [ "$decision" = due ] && [ -n "$result" ]; then
  fm_warm_compact_line "$HOST" "$decision" "$reason" "$action" "$result"
else
  fm_warm_compact_line "$HOST" "$decision" "$reason" "$action"
fi
