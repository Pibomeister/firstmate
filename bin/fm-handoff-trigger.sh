#!/usr/bin/env bash
# fm-handoff-trigger.sh - context trigger for a Claude primary session.
#
# Registered in tracked .claude/settings.json as a PostToolUse, a
# UserPromptSubmit, and a Stop command hook. When the session's context left before
# auto-compact falls to the configured percentage (default 15), the session
# receives ONE instruction, as hook additionalContext, once per context cycle.
# Compaction-first: auto-compaction is the routine reset on the same harness, so
# the instruction is normally a CAPTURE step - before any new work, file every
# piece of open work that lives only in the chat into its durable record, file
# anything new at once after that, then let auto-compaction run; it never asks
# for a successor and never gates a stop. A cycle ends in a
# planned FRESH START (a handoff written from the mission ledger with
# bin/fm-ledger.sh handoff, to a live successor the session launches with
# bin/fm-handoff-launch.sh; a second mate asks its parent to relaunch it with
# bin/fm-handoff-relaunch.sh request) only
# at the drift cap: once the transcript holds fresh-start-after compaction
# boundaries, or when the first context reading after the latest compaction is
# at or above fresh-start-context-tokens. fresh-start-after=0 restores a handoff
# every cycle. A handoff for a failed compaction, quota exhaustion, or a harness
# switch is a deliberate handoff the session or the captain starts on the same
# paths.
#
# CONTEXT LEFT. Claude Code does not hand hooks its own "% until auto-compact"
# figure, and the status line's context_window.remaining_percentage measures
# the full model window, not the auto-compact point (a 1M-token model with
# autoCompactWindow 250000 still reads about 78% remaining when it compacts).
# This hook therefore derives the figure the way Claude Code 2.1.314 does:
#   tokens      the last request's input + cache_read + cache_creation usage in
#               the session transcript (fm_warm_compact_context_tokens); none
#               until the first request after a compaction
#   compact-at  effective window minus Claude's 13000-token auto-compact buffer,
#               where effective window = autoCompactWindow - 20000 (the output
#               reserve); CLAUDE_AUTOCOMPACT_PCT_OVERRIDE, when set, lowers it
#               to that percentage of the effective window
#   left        (compact-at - tokens) * 100 / compact-at, floored, never < 0
# The window resolves as Claude Code's own resolver does. A usable
# CLAUDE_CODE_AUTO_COMPACT_WINDOW wins. Otherwise the settings layers are walked
# from highest precedence to lowest (the project's .claude/settings.local.json,
# its .claude/settings.json, then user settings under CLAUDE_CONFIG_DIR or
# ~/.claude), and the first layer that sets a modelSettings entry for the
# session's model or a top-level autoCompactWindow decides, the entry winning
# inside its layer. Per-model keys match on the canonical name, so dated and
# [1m] spellings are the same model. A settings value counts only as an integer
# from 100000 to 1000000 (or "auto" in a modelSettings entry); any other value
# counts as unset. Managed settings and a --settings launch flag are not visible
# here; a home that sets the window there, or wants a different point, pins
# compact-at-tokens in config/handoff-trigger.
# When nothing resolves (no autoCompactWindow, or "auto"), the auto-compact point
# depends on the model's window, which no hook input names, so the hook stays
# silent rather than guess. Claude also caps a configured window to the model's
# window, which the hook cannot see, so a home on a smaller-window model must pin
# compact-at-tokens.
# docs/verification/runtime-backends.md records the evidence.
#
# PUBLISHED POINT. On each PostToolUse or UserPromptSubmit run with a session
# id and a transcript, whatever percent-left says, the hook writes the point it
# resolved to state/compact-point as one line,
#   session=<id> compact_at=<tokens> at=<epoch> reset=compaction|handoff [cycle=<epoch>]
# with an atomic rename, so a reader outside the session (the watchdog, through
# bin/fm-context-reading-lib.sh) uses the same window and knows whether this
# cycle ends in auto-compaction or in a planned fresh start. A fresh start whose
# successor launch failed in this cycle, with this session still holding the
# lock, publishes reset=compaction, because auto-compaction is then its reset.
# A handoff reset whose fresh start already fired adds cycle=<epoch>, the
# trigger marker's epoch, which a failure record must not predate.
# A run that resolves no point removes a record that names its session. The
# record never changes this hook's own decision.
#
# CONFIG (config/handoff-trigger, optional; docs/configuration.md "Early
# handoff trigger" owns the schema). Absent means on at the defaults.
#   percent-left=<n>        fire at or below n% context left (default 15,
#                           0 turns the trigger off, 1-99 otherwise)
#   compact-at-tokens=<n>   the auto-compact point in tokens, overriding the
#                           value derived from Claude's settings
#   fresh-start-after=<n>   the drift cap in compactions (default 4; 0 hands
#                           off every cycle)
#   fresh-start-context-tokens=<n>
#                           a first reading after compaction at or above n
#                           makes the cycle a fresh start (default 135000;
#                           0 turns that reading off)
# Blank lines and lines starting with # are ignored; an unusable value keeps
# its default.
#
# SCOPE. Only a genuine primary checkout with its state dir (the
# fm_primary_scope_matches predicate the turn-end guard uses, so a marked
# secondmate home is included and a crew or scout worktree is inert). Grok and
# Cursor load this Claude settings file too; Grok is excluded by the settings
# entry and Cursor by its payload marker, because the trigger is Claude-only.
#
# ONCE PER CONTEXT CYCLE. A cycle is one session id plus the count of compact
# boundary records in its transcript, so a compaction re-arms the trigger. The
# first firing in a cycle creates state/.handoff-trigger.<session-id>.<count>
# with an exclusive create, so concurrent hook calls from parallel tool calls
# still fire once; the marker records mode=capture or mode=handoff, and a marker
# without a mode (written before compaction-first) counts as a handoff. The
# hook builds the whole instruction before that create and prints it right
# after, so a run Claude cancels at its hook timeout while it is still building
# leaves the firing to the next run. A firing also removes markers older than
# 30 days.
#
# RESTART GATE (Stop). A session is handing off once the trigger has fired a
# fresh start in its current context cycle, or once it ran `bin/fm-order.sh
# handoff --doc` (stow, a restart, a deliberate handoff, or a home with
# percent-left=0). A capture firing is not a handoff. On each Stop of a session
# handing off, the hook runs `bin/fm-order.sh gate`; when the recorded handoff
# document does not name every open captain order it blocks that stop (exit 2,
# the gate's verdict on stderr) so the session writes the orders into its
# handoff before it reports ready to restart. A session with a fresh-start
# firing in this cycle is also blocked until fm-handoff-lib.sh validates the completed successor's
# acknowledgement, digest, process instance and lock ownership. The completion
# record must be newer than this cycle's trigger marker. The successor confirms
# the handoff sha256 and stops on a mismatch. The lock transfers while this
# session is still alive, so no external exit is required. When the launcher
# records a failed launch for this session at or after this cycle's firing
# (state/.handoff-launch-failed, owned by bin/fm-handoff-lib.sh), the whole
# restart gate is released for the cycle once unacknowledged successor terminals
# are cleaned up: the session survived, keeps the lock, and keeps supervising,
# so it is no longer handing off. If failed-attempt cleanup recorded unclosed
# successor handles in state/.handoff-cleanup-failed for this cycle and live
# lock owner, Stop blocks once (respecting stop_hook_active and stop policy)
# naming those handles, and clears automatically once Orca confirms them gone.
# A later launch in the same cycle removes those records and the gate applies
# again. A second mate never launches its own
# successor: its trigger instruction has it run `bin/fm-handoff-relaunch.sh
# request <handoff file>`, which owns the durable request to its parent, and
# its stop is blocked until that script reports a request recorded at or after
# this cycle's firing.
# An ordinary stop is never gated.
# A stop that already follows a block (stop_hook_active) is allowed, so the
# gate blocks at most once per turn and never wedges the session. It cannot
# stop a human `/quit` or a crash, and it does not run for a non-Claude
# primary; bin/fm-order.sh owns the gate and its limits.
#
# Any failure to read the payload, transcript, or settings is silent: the hook
# never blocks a tool call or prompt and never prints anything but the one
# instruction.
#
# Usage: fm-handoff-trigger.sh            (hook mode: payload JSON on stdin)
#        fm-handoff-trigger.sh -h|--help
set -u

case "${1:-}" in
  -h | --help) sed -n '2,${/^#/!q;p;}' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
esac

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"

FM_HANDOFF_PERCENT_DEFAULT=15
FM_HANDOFF_FRESH_AFTER_DEFAULT=4
FM_HANDOFF_FRESH_TOKENS_DEFAULT=135000

command -v jq >/dev/null 2>&1 || exit 0
PAYLOAD=$(cat 2>/dev/null) || exit 0
[ -n "$PAYLOAD" ] || exit 0

# shellcheck source=bin/fm-hook-host-lib.sh
. "$SCRIPT_DIR/fm-hook-host-lib.sh"
fm_hook_payload_is_foreign_host "$PAYLOAD" && exit 0

# shellcheck source=bin/fm-primary-scope-lib.sh
. "$SCRIPT_DIR/fm-primary-scope-lib.sh"
fm_primary_scope_matches "$FM_ROOT" "$STATE" || exit 0

# Read the threshold from config/handoff-trigger.
PERCENT=$FM_HANDOFF_PERCENT_DEFAULT
FRESH_AFTER=$FM_HANDOFF_FRESH_AFTER_DEFAULT
FRESH_TOKENS=$FM_HANDOFF_FRESH_TOKENS_DEFAULT
if [ -f "$CONFIG/handoff-trigger" ]; then
  while IFS= read -r line || [ -n "$line" ]; do
    key=${line%%=*}
    value=${line#*=}
    case "$value" in '' | *[!0-9]*) continue ;; esac
    case "$key" in
      percent-left) [ "${#value}" -le 2 ] && PERCENT=$((10#$value)) ;;
      fresh-start-after) [ "${#value}" -le 3 ] && FRESH_AFTER=$((10#$value)) ;;
      fresh-start-context-tokens) [ "${#value}" -le 7 ] && FRESH_TOKENS=$((10#$value)) ;;
    esac
  done < "$CONFIG/handoff-trigger"
fi

# publish_compact_point: write the point this run resolved, named for its
# session, to state/compact-point with an atomic rename, for readers outside the
# session (bin/fm-context-reading-lib.sh). A run that resolves no point
# withdraws its own session's record, so an outside reader never keeps a window
# this session no longer has.
publish_compact_point() {
  local record=$STATE/compact-point tmp
  [ -n "$SESSION_ID" ] || return 0
  case "$SESSION_ID" in *[!A-Za-z0-9_-]*) return 0 ;; esac
  if [ -z "$COMPACT_AT" ]; then
    [ "$(sed -n '1s/^session=\([^ ]*\) .*/\1/p' "$record" 2>/dev/null)" != "$SESSION_ID" ] || rm -f "$record"
    return 0
  fi
  tmp=$(mktemp "$record.XXXXXX" 2>/dev/null) || return 0
  if printf 'session=%s compact_at=%s at=%s%s\n' "$SESSION_ID" "$COMPACT_AT" "$(date +%s)" \
    "${RESET:+ reset=$RESET}${CYCLE:+ cycle=$CYCLE}" > "$tmp" && mv -f "$tmp" "$record"; then
    return 0
  fi
  rm -f "$tmp"
}

SESSION_ID=$(printf '%s' "$PAYLOAD" | jq -r '.session_id // empty | strings' 2>/dev/null)
TRANSCRIPT=$(printf '%s' "$PAYLOAD" | jq -r '.transcript_path // empty | strings' 2>/dev/null)
EVENT=$(printf '%s' "$PAYLOAD" | jq -r '.hook_event_name // empty | strings' 2>/dev/null)
case "$EVENT" in PostToolUse | UserPromptSubmit | Stop) ;; *) exit 0 ;; esac

# The trigger marker for this session's context cycle, or empty when the
# transcript cannot say which cycle this is. Count boundaries before reading
# tokens: a compaction landing between the two reads then leaves no usage to
# measure instead of pre-compaction usage in the new cycle.
MARKER=
BOUNDARIES=
if [ -n "$SESSION_ID" ] && [ -n "$TRANSCRIPT" ]; then
  BOUNDARIES=$(LC_ALL=C grep -c '"subtype":"compact_boundary"' "$TRANSCRIPT" 2>/dev/null)
  case "$BOUNDARIES" in
    '' | *[!0-9]*) BOUNDARIES= ;;
    *) MARKER="$STATE/.handoff-trigger.$(printf '%s' "$SESSION_ID" | tr -c 'A-Za-z0-9_-' '_').$BOUNDARIES" ;;
  esac
fi
# marker_launch_failed: this cycle fired a fresh start whose successor launch
# then failed while this session kept the lock (bin/fm-handoff-lib.sh owns the
# record and fm_handoff_launch_failed_since), so the cycle no longer hands off.
marker_epoch() {
  [ -n "$MARKER" ] && [ -f "$MARKER" ] || return 1
  sed -n '1s/^\([0-9][0-9]*\) .*/\1/p' "$MARKER" 2>/dev/null | grep .
}
marker_launch_failed() {
  local at
  [ -e "$STATE/.handoff-launch-failed" ] || return 1
  at=$(marker_epoch) || return 1
  # shellcheck source=bin/fm-handoff-lib.sh
  . "$SCRIPT_DIR/fm-handoff-lib.sh"
  fm_handoff_launch_failed_since "$STATE" "$at"
}
# orca_handle_confirmed_gone: 0 only when Orca proves <handle> is absent or
# closed (connected=false, writable=false). Any read error stays conservative.
orca_handle_confirmed_gone() { # <handle>
  local handle=$1 out='' rc=0
  case "$handle" in
    ''|-*|none|unknown|*[!A-Za-z0-9_.:%-]*) return 1 ;;
  esac
  command -v orca >/dev/null 2>&1 || return 1
  if ! declare -F fm_run_timed >/dev/null 2>&1; then
    # shellcheck source=bin/fm-timeout-lib.sh
    . "$SCRIPT_DIR/fm-timeout-lib.sh"
  fi
  out=$(FM_ORCA_CLI_CACHE=0 fm_run_timed 2 orca terminal show --terminal "$handle" --json 2>/dev/null) || rc=$?
  [ -n "$out" ] || return 1
  if printf '%s' "$out" | jq -e '.ok == false and ((.error.code // "") == "terminal_handle_stale" or (.error.code // "") == "selector_not_found")' >/dev/null 2>&1; then
    return 0
  fi
  [ "$rc" -eq 0 ] || return 1
  printf '%s' "$out" | jq -e --arg h "$handle" '
    .ok != false and ((.result.terminal // .terminal // .) |
      type == "object" and .handle == $h and .connected == false and .writable == false)' >/dev/null 2>&1
}
# marker_cleanup_failed: true when a failed launch in this cycle left one or
# more unacknowledged successor handles that could not be closed while this
# session still holds state/.lock. Clears the sidecar once all handles are gone.
CLEANUP_FAILED_HANDLES=
marker_cleanup_failed() {
  local record="$STATE/.handoff-cleanup-failed" at line current_line='' pid backend handles rest h remaining=''
  local shape='^at=([0-9]+) pid=([0-9]+) nonce=(none|[a-f0-9]+) backend=(orca|tmux) handles=([A-Za-z0-9_.:%][A-Za-z0-9_.:%-]*(,[A-Za-z0-9_.:%][A-Za-z0-9_.:%-]*)*) reason=[A-Za-z0-9_.:-]+$'
  CLEANUP_FAILED_HANDLES=
  [ -f "$record" ] && [ ! -L "$record" ] || return 1
  at=$(marker_epoch) || return 1
  IFS= read -r line < "$record" || [ -n "$line" ] || return 1
  [[ $line =~ $shape ]] || return 1
  pid=${BASH_REMATCH[2]}
  backend=${BASH_REMATCH[4]}
  handles=${BASH_REMATCH[5]}
  [ "$pid" != 0 ] && [ "$pid" = "$(cat "$STATE/.lock" 2>/dev/null)" ] || return 1
  [ "${BASH_REMATCH[1]}" -ge "$at" ] || return 1
  kill -0 "$pid" 2>/dev/null || return 1
  rest=$handles
  while [ -n "$rest" ]; do
    case "$rest" in
      *,*) h=${rest%%,*}; rest=${rest#*,} ;;
      *) h=$rest; rest= ;;
    esac
    [ -n "$h" ] || continue
    if [ "$backend" = orca ] && orca_handle_confirmed_gone "$h"; then
      continue
    fi
    remaining="${remaining:+$remaining,}$h"
  done
  if [ -z "$remaining" ]; then
    if [ -f "$record" ] && [ ! -L "$record" ]; then
      IFS= read -r current_line < "$record" || current_line=
      [ "$current_line" != "$line" ] || rm -f "$record" 2>/dev/null || true
    fi
    return 1
  fi
  CLEANUP_FAILED_HANDLES=$remaining
  return 0
}
if [ "$EVENT" = Stop ]; then
  # Shared quota/park policy also covers this parallel Stop writer.
  # shellcheck source=bin/fm-stop-policy-lib.sh
  . "$SCRIPT_DIR/fm-stop-policy-lib.sh"
  # Enforce the restart gate only on a session that is handing off: the
  # trigger fired a fresh start in this cycle, or this session recorded a
  # handoff document (bin/fm-order.sh handing-off), which also covers
  # percent-left=0. A capture firing is not a handoff. Another session's
  # handoff record in the same home never gates this stop.
  HANDOFF_MARKER=
  if [ -n "$MARKER" ] && [ -e "$MARKER" ]; then
    case "$(sed -n 's/.* mode=\([a-z]*\).*/\1/p' "$MARKER" 2>/dev/null)" in
      capture) ;;
      *) HANDOFF_MARKER=1 ;;
    esac
  fi
  # A failed successor launch releases this cycle's whole restart gate once
  # unacknowledged successor terminals are cleaned up: the surviving session
  # keeps supervising, so it is not handing off any more. If cleanup failed to
  # close a spawned successor terminal, block once naming the remaining handles.
  if [ -n "$HANDOFF_MARKER" ] && marker_launch_failed; then
    if ! marker_cleanup_failed; then
      exit 0
    fi
    [ "$(printf '%s' "$PAYLOAD" | jq -r '.stop_hook_active // false' 2>/dev/null)" != true ] || exit 0
    fm_stop_policy_allows_stop "$PAYLOAD" charge && exit 0
    printf 'Firstmate restart gate: the failed successor launch could not close unacknowledged terminal handle(s): %s. Close them (for example: orca terminal close --terminal <handle>) before going idle so no orphaned successor stalls read-only against state/.lock, or retry bin/fm-handoff-launch.sh.\n' \
      "$CLEANUP_FAILED_HANDLES" >&2
    exit 2
  fi
  [ -n "$HANDOFF_MARKER" ] ||
    FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" "$SCRIPT_DIR/fm-order.sh" handing-off 2>/dev/null || exit 0
  [ "$(printf '%s' "$PAYLOAD" | jq -r '.stop_hook_active // false' 2>/dev/null)" != true ] || exit 0
  GATE_RC=0
  GATE_OUT=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" "$SCRIPT_DIR/fm-order.sh" gate 2>/dev/null) || GATE_RC=$?
  if [ "$GATE_RC" -eq 3 ]; then
    fm_stop_policy_allows_stop "$PAYLOAD" charge && exit 0
    printf 'Firstmate restart gate: this session is handing off, but its handoff does not list every open captain order. %s
' \
      "$(printf '%s' "$GATE_OUT" | tr '\n' ' ')" >&2
    exit 2
  fi
  # Successor gate: only a fresh-start firing in this cycle owes a successor;
  # a capture firing or a handoff recorded for stow does not. A second mate
  # owes its parent a recorded relaunch request instead.
  if [ -n "$HANDOFF_MARKER" ] && fm_root_is_secondmate_home "$FM_ROOT"; then
    FIRED_AT=$(marker_epoch) || exit 0
    if ! FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" "$SCRIPT_DIR/fm-handoff-relaunch.sh" requested "$FIRED_AT" 2>/dev/null; then
      fm_stop_policy_allows_stop "$PAYLOAD" charge && exit 0
      printf '%s\n' 'Firstmate restart gate: this second mate fired a planned fresh start, but no relaunch request is recorded for it. Run bin/fm-handoff-relaunch.sh request <handoff document path>; it asks the parent once, on the parent channel, to relaunch this second mate. Then end this turn and wait.' >&2
      exit 2
    fi
  elif [ -n "$HANDOFF_MARKER" ]; then
    LAUNCH="$STATE/.handoff-successor"
    # shellcheck source=bin/fm-session-lock-lib.sh
    . "$SCRIPT_DIR/fm-session-lock-lib.sh"
    # shellcheck source=bin/fm-handoff-lib.sh
    . "$SCRIPT_DIR/fm-handoff-lib.sh"
    if [ "$MARKER" -nt "$LAUNCH" ] || ! fm_handoff_completed "$LAUNCH"; then
      fm_stop_policy_allows_stop "$PAYLOAD" charge && exit 0
      printf '%s\n' 'Firstmate restart gate: no verified successor acknowledgement and lock transfer is recorded in state/.handoff-successor. Run bin/fm-handoff-launch.sh <handoff document path>. A live PID alone does not clear this gate. The successor confirms the handoff sha256 and stops on a mismatch. The lock transfers while this session is still alive, so do not wait for an external exit.' >&2
      exit 2
    fi
  fi
  exit 0
fi
# first_reading_after_compaction: the first assistant context reading after the
# latest compaction boundary, from the lines just after it.
first_reading_after_compaction() {
  local last
  last=$(LC_ALL=C grep -n '"subtype":"compact_boundary"' "$TRANSCRIPT" 2>/dev/null | tail -n 1 | cut -d: -f1)
  case "$last" in '' | *[!0-9]*) return 1 ;; esac
  sed -n "$((last + 1)),$((last + 400))p" "$TRANSCRIPT" 2>/dev/null | jq -R -r '
      fromjson? | select(.type == "assistant") | .message.usage // empty
      | select(type == "object")
      | (.input_tokens // 0) + (.cache_read_input_tokens // 0) + (.cache_creation_input_tokens // 0)
    ' 2>/dev/null | head -n 1
}

# The cycle's mode: capture (auto-compaction is the reset) or handoff (a planned
# fresh start), with the reason a fresh start gives.
MODE=
REASON=
POST_TOKENS=
# A home with the trigger off (percent-left=0) gets no capture, so it publishes
# no reset and keeps the watchdog's low-context restart.
if [ -n "$BOUNDARIES" ] && [ "$PERCENT" -gt 0 ]; then
  MODE=capture
  if [ "$FRESH_AFTER" -eq 0 ]; then
    MODE=handoff
    REASON="this home hands off every context cycle (fresh-start-after=0)"
  elif [ "$BOUNDARIES" -ge "$FRESH_AFTER" ]; then
    MODE=handoff
    REASON="the drift cap is reached after ${BOUNDARIES} compactions on this harness (fresh-start-after=${FRESH_AFTER})"
  elif [ "$BOUNDARIES" -ge 1 ] && [ "$FRESH_TOKENS" -gt 0 ]; then
    POST_TOKENS=$(first_reading_after_compaction) || POST_TOKENS=
    case "$POST_TOKENS" in '' | *[!0-9]*) POST_TOKENS= ;; esac
    if [ -n "$POST_TOKENS" ] && [ "$POST_TOKENS" -ge "$FRESH_TOKENS" ]; then
      MODE=handoff
      REASON="the latest compaction left ${POST_TOKENS} tokens right after compaction, at or above ${FRESH_TOKENS}, so each cycle is getting shorter"
    fi
  fi
fi

# The published reset: a fresh start whose launch failed in this cycle falls
# back to auto-compaction, the reset the surviving session now gets.
# A handoff reset names its cycle by the marker's epoch once the fresh start
# fired, so a reader judges a failure record against the cycle, not against
# when this run happened to publish.
RESET=
CYCLE=
case "$MODE" in
  capture) RESET=compaction ;;
  handoff)
    RESET=handoff
    if marker_launch_failed; then RESET=compaction; else CYCLE=$(marker_epoch) || CYCLE=; fi ;;
esac

# shellcheck source=bin/fm-compact-point-lib.sh
. "$SCRIPT_DIR/fm-compact-point-lib.sh"
COMPACT_AT=
[ -z "$SESSION_ID" ] || [ -z "$TRANSCRIPT" ] ||
  COMPACT_AT=$(fm_compact_at_tokens "$TRANSCRIPT" "$CONFIG/handoff-trigger") || COMPACT_AT=
publish_compact_point

[ "$PERCENT" -gt 0 ] || exit 0
[ -n "$MARKER" ] || exit 0
[ -e "$MARKER" ] && exit 0
[ -n "$COMPACT_AT" ] || exit 0

# shellcheck source=bin/fm-warm-compact-lib.sh
. "$SCRIPT_DIR/fm-warm-compact-lib.sh"
TOKENS=$(fm_warm_compact_context_tokens "$TRANSCRIPT") || exit 0
case "$TOKENS" in '' | *[!0-9]*) exit 0 ;; esac

LEFT=$(fm_compact_left_percent "$TOKENS" "$COMPACT_AT")
[ "$LEFT" -le "$PERCENT" ] || exit 0

# Build the whole instruction before the claim below (ONCE PER CONTEXT CYCLE).
find "$STATE" -maxdepth 1 -name '.handoff-trigger.*' -type f -mtime +30 -exec rm -f {} + 2>/dev/null

if [ "$MODE" = capture ]; then
  MESSAGE="Firstmate context capture, from this home's tracked Claude hook: about ${LEFT}% of context is left before auto-compact (${TOKENS} of ${COMPACT_AT} tokens). Auto-compaction is this session's routine reset, so do not hand off or launch a successor unless a compaction fails, for a quota limit or a harness switch, or when the captain asks for a handoff, and do not run /compact by hand. Capture first, before you start any new work: file every piece of open work that lives only in this chat into its durable record: every open ask, approved proposal, and captain order with no backlog item yet as its own item with bin/fm-ledger.sh intake, each item's note brought current, new captain goals in the dispatch log (bin/fm-dispatch-log.sh), and pending captain calls as holds (bin/fm-captain-hold.sh); route durable knowledge as the stow skill describes. After that, file anything new at once, so the ledger stays current until the compaction lands. After compaction the re-entry card lists open orders, decisions, overdue goals, and workers; drain the wake queue and run bin/fm-crew-state.sh before acting on any PR, worker, or decision fact the summary carries, because the summary can be stale. Compactions so far: ${BOUNDARIES}; a planned fresh start comes after ${FRESH_AFTER}. This instruction fires once per context cycle."
else
  MESSAGE="Firstmate planned fresh start, from this home's tracked Claude hook: about ${LEFT}% of context is left before auto-compact (${TOKENS} of ${COMPACT_AT} tokens), and ${REASON}, so this cycle ends in a handoff to a fresh session instead of another compaction. Capture first, because the limit can land at any point: file every open ask, approved proposal, and captain order that has no backlog item yet as its own item with bin/fm-ledger.sh intake, bring each item's note current, and persist every decision and piece of durable knowledge this session holds (the stow skill covers this). Then write a new handoff with bin/fm-ledger.sh handoff --doc <new handoff file> --note-file <short note of what is in flight right now>: it adds that note to the ledger plan, never continues an earlier handoff, and records the document with bin/fm-order.sh handoff --doc. If bin/fm-ledger.sh cannot read the backlog, do not skip the handoff: write a new handoff document yourself with the in-flight note, the open work, and bin/fm-dispatch-log.sh open, record it with bin/fm-order.sh handoff --doc <that file>, and say in it that the ledger was unreadable. A fact that arrives after you record the document goes into its durable record, never an addendum file, because the successor reads only the hashed document and re-checks live records at pickup."
  if fm_root_is_secondmate_home "$FM_ROOT"; then
    MESSAGE="$MESSAGE This is a second mate, so never launch your own successor: run bin/fm-handoff-relaunch.sh request <handoff file>, which asks your parent once, on the parent channel, to relaunch you from that document and keeps the request open there until the relaunch is done. A relaunch request written as ordinary status text is not that record. Then end this turn and wait."
  else
    MESSAGE="$MESSAGE Launch your successor with bin/fm-handoff-launch.sh <handoff file>. Run it with the Bash tool's run_in_background=true, because a foreground tool timeout cannot cover its setup plus the ten-minute protocol deadline, and collect the launcher's exit status and output before reporting readiness. It requires the successor to read the document, write its nonce-bound acknowledgement with bin/fm-handoff-ack.sh, and take the session lock before state/.handoff-successor clears this turn's gate. The successor confirms the handoff sha256 and stops on a mismatch. The lock transfers while this session is still alive, so do not wait for an external exit. The successor then runs bin/fm-session-start.sh. After verified transfer, end this turn and retire the predecessor session. If both attempts fail within ten minutes, the launcher emits handoff_failed; report that failure instead of claiming readiness. A failure with reason=unresolved is not final: a later handoff_ack with reason=lock_transferred for the same nonce means the transfer committed."
  fi
  MESSAGE="$MESSAGE Do not run /compact instead. This instruction fires once per context cycle."
  # Durable captain orders are part of the handoff: name each open order and the
  # command that writes them into the handoff document (bin/fm-order.sh owns the
  # list and the restart gate this hook enforces on Stop).
  ORDERS=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" "$SCRIPT_DIR/fm-order.sh" pickup 2>/dev/null \
    | awk '/^  [0-9]+-[0-9a-f]+ / && $3 ~ /^kind=/ { printf "%s%s (%s)", sep, $1, $2; sep = ", " }')
  if [ -n "$ORDERS" ]; then
    MESSAGE="$MESSAGE Open captain orders that your handoff must list: ${ORDERS}. File each order that is not a hold as its own ledger item with bin/fm-ledger.sh intake --source order:<id>; bin/fm-ledger.sh handoff then writes them into your handoff document through bin/fm-order.sh handoff --doc, and this session cannot end its handoff turn until bin/fm-order.sh gate passes."
  fi
fi
OUTPUT=$(jq -n --arg event "$EVENT" --arg context "$MESSAGE" \
  '{hookSpecificOutput: {hookEventName: $event, additionalContext: $context}}') || exit 0
CLAIM="$(date +%s) tokens=$TOKENS compact_at=$COMPACT_AT mode=$MODE"

# Claim the one firing for this context cycle and print it at once, with only
# builtins between the two; a concurrent call that loses the claim exits.
set -o noclobber
{ printf '%s\n' "$CLAIM" > "$MARKER"; } 2>/dev/null || exit 0
printf '%s\n' "$OUTPUT"
