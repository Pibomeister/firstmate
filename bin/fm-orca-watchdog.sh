#!/usr/bin/env bash
# fm-orca-watchdog.sh - an out-of-Orca watchdog for Orca-scheduled supervision
# rounds, run by a launchd LaunchAgent on macOS.
#
# Orca runs the scheduled supervision rounds itself, so when Orca hangs every
# round silently fails to launch and nothing inside Orca can notice. This
# script runs outside Orca, every 5 minutes, and does four things:
#
#   1. Health. It asks `orca automations runs --id <id> --limit 20 --json` for
#      each configured automation, each call under a hard bound. The fleet is
#      healthy when any configured automation has a run with status
#      `completed` whose finish time (outputSnapshot.capturedAt, else
#      launchedAt, else dispatchedAt) is within the last ROUND_WINDOW seconds
#      (default 2700 = 45 min).
#   2. Alert. When unhealthy, or when the CLI does not answer, it alerts:
#      a macOS notification always, plus a bot-to-bot message through
#      ~/bin/b2b.mjs when B2B_PEER is configured (that relay does not need
#      Orca). `orca slack post` only works from a bot's own chat or run, so a
#      LaunchAgent cannot post to Slack through Orca. Alerts repeat at most
#      every ALERT_REPEAT seconds (default 3600) while unhealthy, and one
#      recovery notice follows when health returns.
#   3. Restart. Two CLI timeouts at least HANG_GAP seconds apart (default
#      240) restart Orca. A closer timeout does not move the last counted
#      timeout. One timeout only alerts. A fast CLI failure only
#      alerts and resets that streak, whether Orca's main process is running
#      or absent. The restart is a graceful quit, then TERM and KILL of the
#      recorded main process after QUIT_GRACE seconds, then reopen. Guards:
#      at most one restart per RESTART_MIN_GAP seconds (default 7200); never
#      when the last round seen finished within ROUND_WINDOW; never while the
#      kill switch file exists; never in --dry-run (which also keeps its own
#      state file). The restart time is recorded before acting, so an
#      interrupted restart still counts against the 2-hour limit.
#      A failed state write aborts the restart. TERM and KILL require the
#      recorded PID and a non-empty matching process start-time token.
#   4. Snapshot. Before an unhealthy alert or a restart attempt, it writes
#      one host snapshot under
#      ~/Library/Logs/fm-orca-watchdog-snapshots (override with
#      FM_ORCA_WD_SNAPSHOT_DIR). The file holds uptime and load, vm_stat,
#      memory_pressure, the top 25 processes by CPU, the top 25 by memory,
#      process counts for claude, agy, droid, codex, no-mistakes, fm-watch,
#      node and bun, and free disk. Each of those commands has its own
#      5-second bound. A count uses the command name. fm-watch also counts
#      when that name is fm-watch.sh, or when bash, sh, or zsh is running a
#      script named fm-watch or fm-watch.sh. Argument vectors are not written.
#      A failure or a timeout writes a FAILED marker and the
#      snapshot continues. The directory keeps the last 20 snapshots. A
#      healthy tick writes none. A suppressed repeat alert writes none unless
#      a restart is attempted.
#      --dry-run logs snapshot-skipped and writes none. The decision line
#      records the snapshot path.
#
# Every tick writes one decision line, and every action one more line, to the
# log (default ~/Library/Logs/fm-orca-watchdog.log).
#
# Usage:
#   fm-orca-watchdog.sh tick [--dry-run]
#   fm-orca-watchdog.sh install --automation <id> [--automation <id>]...
#                               [--b2b-peer <alias> --b2b-home <dir>]
#   fm-orca-watchdog.sh uninstall
#   fm-orca-watchdog.sh status
#
# install copies this script and its two libraries to
# <state-dir>/bin, writes <state-dir>/config, writes the LaunchAgent plist
# ~/Library/LaunchAgents/<label>.plist (StartInterval 300) and loads it with
# launchctl bootstrap. The plist preserves the resolved state, log, snapshot
# and kill-switch paths. uninstall unloads and removes the plist and the copied
# scripts; it keeps the log, config and state.
#
# Config (<state-dir>/config, KEY=value lines, parsed, never sourced):
#   AUTOMATIONS   space-separated automation ids (required)
#   ORCA_BIN      absolute orca CLI path (install records `command -v orca`)
#   B2B_PEER      optional b2b alias to alert, with B2B_HOME and NODE_BIN
#
# Environment (path overrides above also persist at install):
#   FM_ORCA_WD_STATE_DIR  state dir (default ~/Library/Application Support/fm-orca-watchdog)
#   FM_ORCA_WD_LOG        log file
#   FM_ORCA_WD_SNAPSHOT_DIR  host snapshot directory
#   FM_ORCA_WD_KILL_SWITCH  restart kill switch file (default <state-dir>/no-restart)
#   FM_ORCA_WD_NOW        fake clock, epoch seconds
#   FM_ORCA_WD_TIMEOUT    CLI bound in seconds (default 30)
#   FM_ORCA_WD_APPCTL     command run as `<cmd> <verb>` instead of the real app
#                         control (verbs: pid, quit, term <identity>,
#                         kill <identity>, alive <identity>, open); pid emits
#                         "<pid> <start-time>" as the identity; tests use this
#                         override so nothing restarts
#   FM_ORCA_WD_NOTIFY     command run as `<cmd> <title> <text>` instead of the
#                         real alert channels
#   FM_ORCA_WD_LAUNCHCTL  launchctl stand-in for install tests
#   FM_ORCA_WD_AGENTS_DIR LaunchAgents dir stand-in for install tests
#
# Exit status: 0 after a tick that ran, 2 on usage or config errors.

set -u

FM_ORCA_WD_SELF_DIR=$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; CDPATH='' cd -- "$d" && pwd)
# shellcheck source=bin/fm-timeout-lib.sh
. "$FM_ORCA_WD_SELF_DIR/fm-timeout-lib.sh"

LABEL=com.firstmate.orca-watchdog
APP_BUNDLE_ID=com.stablyai.orca
APP_MAIN=/Applications/Orca.app/Contents/MacOS/Orca
STATE_DIR=${FM_ORCA_WD_STATE_DIR:-$HOME/Library/Application Support/fm-orca-watchdog}
LOG=${FM_ORCA_WD_LOG:-$HOME/Library/Logs/fm-orca-watchdog.log}
SNAPSHOT_DIR=${FM_ORCA_WD_SNAPSHOT_DIR:-$HOME/Library/Logs/fm-orca-watchdog-snapshots}
KILL_SWITCH=${FM_ORCA_WD_KILL_SWITCH:-$STATE_DIR/no-restart}
CLI_TIMEOUT=${FM_ORCA_WD_TIMEOUT:-30}
SNAPSHOT_BOUND=5
SNAPSHOT_KEEP=20
ROUND_WINDOW=${FM_ORCA_WD_ROUND_WINDOW:-2700}
ALERT_REPEAT=${FM_ORCA_WD_ALERT_REPEAT:-3600}
HANG_GAP=${FM_ORCA_WD_HANG_GAP:-240}
RESTART_MIN_GAP=${FM_ORCA_WD_RESTART_MIN_GAP:-7200}
QUIT_GRACE=${FM_ORCA_WD_QUIT_GRACE:-60}
TERM_GRACE=${FM_ORCA_WD_TERM_GRACE:-10}
DRY_RUN=

usage() {
  sed -n '/^# Usage:/,/^# install copies/p' "${BASH_SOURCE[0]}" | sed '$d; s/^# \{0,1\}//'
}

die() {
  printf 'fm-orca-watchdog: %s\n' "$1" >&2
  exit 2
}

now_epoch() {
  if [ -n "${FM_ORCA_WD_NOW:-}" ]; then
    printf '%s\n' "$FM_ORCA_WD_NOW"
  else
    date +%s
  fi
}

stamp() {  # the fake clock when set, else the wall clock at this line
  if [ -n "${FM_ORCA_WD_NOW:-}" ]; then
    date -r "$FM_ORCA_WD_NOW" '+%Y-%m-%dT%H:%M:%S%z' 2>/dev/null || date -d "@$FM_ORCA_WD_NOW" '+%Y-%m-%dT%H:%M:%S%z'
  else
    date '+%Y-%m-%dT%H:%M:%S%z'
  fi
}

log_line() {  # <text>
  mkdir -p "$(dirname "$LOG")" || return 0
  printf '%s %s%s\n' "$(stamp)" "${DRY_RUN:+[dry-run] }" "$1" >> "$LOG"
  local lines
  lines=$(wc -l < "$LOG" 2>/dev/null | tr -d ' ')
  if [ "${lines:-0}" -gt 5000 ]; then
    tail -n 2000 "$LOG" > "$LOG.tmp.$$" && mv "$LOG.tmp.$$" "$LOG"
  fi
}

# --- small key=value state and config files ----------------------------------

kv_get() {  # <file> <key>
  [ -f "$1" ] || return 0
  awk -v k="$2" 'index($0, k "=") == 1 { v = substr($0, length(k) + 2) } END { if (v != "") print v }' "$1"
}

# A dry run keeps its own state file, seeded from the live one, so it can
# follow a hang streak without changing what the live agent decides next.
state_file() {
  if [ -n "$DRY_RUN" ]; then
    printf '%s/state.dry-run' "$STATE_DIR"
  else
    printf '%s/state' "$STATE_DIR"
  fi
}

state_get() {  # <key>
  kv_get "$(state_file)" "$1"
}

state_set() {  # <key> <value>
  local file tmp rc=0
  file=$(state_file)
  mkdir -p "$STATE_DIR" || return 1
  tmp="$file.tmp.$$"
  if {
    if [ -f "$file" ]; then
      grep -v "^$1=" "$file"
      rc=$?
    fi
    [ "$rc" -le 1 ] && printf '%s=%s\n' "$1" "$2"
  } > "$tmp"; then
    mv "$tmp" "$file" && return 0
  fi
  rm -f "$tmp"
  return 1
}

config_get() {  # <key>
  kv_get "$STATE_DIR/config" "$1"
}

# --- app control: the only code that touches the real Orca process -----------

appctl() {  # <verb> [pid-identity]
  local p lstart ident pid expected current
  if [ -n "${FM_ORCA_WD_APPCTL:-}" ]; then
    "$FM_ORCA_WD_APPCTL" "$@"
    return
  fi
  case "$1" in
    pid)
      # The main app process only, never its helpers or the terminal daemon.
      # Prints "<pid> <start-time>" so a later signal can check identity.
      ps -axo pid=,args= | awk -v main="$APP_MAIN" '{ pid = $1; sub(/^[ \t]*[0-9]+[ \t]+/, ""); if ($0 == main || index($0, main " ") == 1) { print pid; exit } }' \
        | while read -r p; do
            lstart=$(ps -p "$p" -o lstart= 2>/dev/null | tr -s ' ' '_')
            if [ -n "${lstart//[[:space:]_]/}" ]; then
              printf '%s %s\n' "$p" "$lstart"
            fi
          done
      ;;
    alive)
      ident=${2:-}
      case "$ident" in
        *' '*) ;;
        *) return 1 ;;
      esac
      pid=${ident%% *}
      expected=${ident#* }
      [ -n "$pid" ] && [ -n "${expected//[[:space:]_]/}" ] || return 1
      current=$(ps -p "$pid" -o lstart= 2>/dev/null | tr -s ' ' '_')
      [ -n "${current//[[:space:]_]/}" ] && [ "$current" = "$expected" ]
      ;;
    quit)
      fm_run_timed 20 osascript -e "tell application id \"$APP_BUNDLE_ID\" to quit" >/dev/null 2>&1
      ;;
    term)
      appctl alive "$2" && kill -TERM "${2%% *}" 2>/dev/null
      ;;
    kill)
      appctl alive "$2" && kill -KILL "${2%% *}" 2>/dev/null
      ;;
    open)
      fm_run_timed 30 open -b "$APP_BUNDLE_ID" >/dev/null 2>&1
      ;;
    *) return 2 ;;
  esac
}

wait_gone() {  # <pid-identity> <seconds>
  local deadline=$(( $(date +%s) + $2 ))
  while appctl alive "$1"; do
    [ "$(date +%s)" -lt "$deadline" ] || return 1
    sleep 2
  done
  return 0
}

# --- alerting -----------------------------------------------------------------

notify() {  # <title> <text>
  if [ -n "${FM_ORCA_WD_NOTIFY:-}" ]; then
    "$FM_ORCA_WD_NOTIFY" "$1" "$2"
    return
  fi
  local text=${2//\"/\'} title=${1//\"/\'} peer b2b_home node
  if fm_run_timed 10 osascript -e "display notification \"$text\" with title \"$title\" sound name \"Sosumi\"" >/dev/null 2>&1; then
    log_line "alert-sent channel=macos"
  else
    log_line "alert-failed channel=macos"
  fi
  peer=$(config_get B2B_PEER)
  if [ -n "$peer" ]; then
    b2b_home=$(config_get B2B_HOME)
    node=$(config_get NODE_BIN)
    if B2B_HOME="$b2b_home" fm_run_timed 30 "${node:-node}" "$HOME/bin/b2b.mjs" send "$peer" "$title: $2" >/dev/null 2>&1; then
      log_line "alert-sent channel=b2b peer=$peer"
    else
      log_line "alert-failed channel=b2b peer=$peer"
    fi
  fi
}

# --- health query -----------------------------------------------------------

# Prints the epoch seconds of the newest completed run in the JSON on stdin,
# or "none". Exits 1 when the JSON is not a run list.
latest_completed() {
  python3 -I -c '
import json, sys
try:
    runs = json.load(sys.stdin)["result"]["runs"]
except Exception:
    sys.exit(1)
best = None
for r in runs:
    if r.get("status") != "completed":
        continue
    snap = r.get("outputSnapshot") or {}
    t = snap.get("capturedAt") or r.get("launchedAt") or r.get("dispatchedAt")
    if isinstance(t, (int, float)) and (best is None or t > best):
        best = t
print(int(best // 1000) if best is not None else "none")
'
}

# Sets QUERY_RESULT to ok, timeout or error, and LAST_ROUND to the newest
# completed round across the configured automations (empty when none).
query_rounds() {
  local id out rc t orca saw_timeout=0 saw_error=0 fresh=0
  orca=$(config_get ORCA_BIN)
  orca=${orca:-orca}
  QUERY_RESULT=ok
  LAST_ROUND=
  for id in $AUTOMATIONS; do
    out=$(fm_run_timed "$CLI_TIMEOUT" "$orca" automations runs --id "$id" --limit 20 --json </dev/null 2>/dev/null)
    rc=$?
    if fm_timed_out "$rc"; then
      saw_timeout=1
      continue
    fi
    if [ "$rc" -ne 0 ] || ! t=$(printf '%s' "$out" | latest_completed); then
      saw_error=1
      continue
    fi
    if [ "$t" = none ]; then
      continue
    fi
    if [ -z "$LAST_ROUND" ] || [ "$t" -gt "$LAST_ROUND" ]; then
      LAST_ROUND=$t
    fi
    if [ $(( NOW - t )) -lt "$ROUND_WINDOW" ]; then
      fresh=1
    fi
  done
  if [ "$fresh" -eq 1 ]; then
    QUERY_RESULT=ok
  elif [ "$saw_timeout" -eq 1 ]; then
    QUERY_RESULT=timeout
  elif [ "$saw_error" -eq 1 ]; then
    QUERY_RESULT=error
  fi
}

# --- one tick -----------------------------------------------------------------

note_hang_tick() {
  local last streak update_last=0
  last=$(state_get last_timeout)
  streak=$(state_get timeout_streak)
  streak=${streak:-0}
  if [ "$streak" -lt 1 ]; then
    streak=1
    update_last=1
  elif [ -z "$last" ]; then
    update_last=1
  elif [ $(( NOW - last )) -ge "$HANG_GAP" ]; then
    streak=$(( streak + 1 ))
    update_last=1
  fi
  state_set timeout_streak "$streak"
  if [ "$update_last" -eq 1 ]; then
    state_set last_timeout "$NOW"
  fi
  printf '%s\n' "$streak"
}

restart_orca() {  # <reason>
  local ident
  if ! state_set last_restart "$NOW"; then
    log_line "restart-aborted reason=$1 error=state-write-failed"
    return 1
  fi
  ident=$(appctl pid)
  log_line "restart-begin reason=$1 main=${ident:-absent}"
  if [ -n "$ident" ]; then
    appctl quit
    if ! wait_gone "$ident" "$QUIT_GRACE"; then
      log_line "restart-quit-timeout grace=${QUIT_GRACE}s action=term"
      appctl term "$ident"
      if ! wait_gone "$ident" "$TERM_GRACE"; then
        log_line "restart-term-timeout grace=${TERM_GRACE}s action=kill"
        appctl kill "$ident"
        wait_gone "$ident" 5 || log_line "restart-kill-failed main=$ident"
      fi
    fi
  fi
  if appctl open; then
    log_line "restart-done reopened=yes"
  else
    log_line "restart-done reopened=failed"
  fi
}

# Decide whether a restart is allowed; prints the blocking guard or nothing.
restart_block() {
  local last_restart last_round
  if [ -e "$KILL_SWITCH" ]; then
    printf 'kill-switch'
    return
  fi
  last_restart=$(state_get last_restart)
  if [ -n "$last_restart" ] && [ $(( NOW - last_restart )) -lt "$RESTART_MIN_GAP" ]; then
    printf 'restarted-%ss-ago' "$(( NOW - last_restart ))"
    return
  fi
  last_round=$(state_get last_round)
  if [ -n "$last_round" ] && [ $(( NOW - last_round )) -lt "$ROUND_WINDOW" ]; then
    printf 'round-finished-%ss-ago' "$(( NOW - last_round ))"
    return
  fi
  [ -z "$DRY_RUN" ] || printf 'dry-run'
}

# 0 when an unhealthy alert would be sent or, in --dry-run, logged as skipped.
alert_pending() {
  local alerting last_alert
  alerting=$(state_get alerting)
  last_alert=$(state_get last_alert)
  if [ "$alerting" = 1 ] && [ -n "$last_alert" ] && [ $(( NOW - last_alert )) -lt "$ALERT_REPEAT" ]; then
    return 1
  fi
  return 0
}

snap_section() {  # <title> <max-lines> <command...>
  local title=$1 max=$2 out rc=0
  shift 2
  printf '== %s ==\n' "$title"
  out=$(fm_run_timed "$SNAPSHOT_BOUND" "$@" </dev/null 2>&1) || rc=$?
  if [ "$rc" -ne 0 ]; then
    if fm_timed_out "$rc"; then
      printf 'FAILED timed-out\n'
    else
      printf 'FAILED exit=%s\n' "$rc"
    fi
  fi
  if [ -n "$out" ]; then
    if [ "$max" -gt 0 ]; then
      printf '%s\n' "$out" | head -n "$max"
    else
      printf '%s\n' "$out"
    fi
  fi
}

snap_process_counts() {
  local out rc=0
  printf '== process-counts ==\n'
  out=$(fm_run_timed "$SNAPSHOT_BOUND" ps -axww -o args= </dev/null 2>&1) || rc=$?
  if [ "$rc" -ne 0 ]; then
    if fm_timed_out "$rc"; then
      printf 'FAILED timed-out\n'
    else
      printf 'FAILED exit=%s\n' "$rc"
    fi
  fi
  printf '%s\n' "$out" | awk '
function base(p, s) {
  s = p
  sub(/.*\//, "", s)
  return s
}
BEGIN {
  n = split("claude agy droid codex no-mistakes fm-watch node bun", names, " ")
  for (i = 1; i <= n; i++) count[names[i]] = 0
}
NF == 0 { next }
{
  cmd = base($1)
  if (cmd == "fm-watch.sh") cmd = "fm-watch"
  if (cmd in count) {
    count[cmd]++
    next
  }
  if (cmd != "bash" && cmd != "sh" && cmd != "zsh") next
  for (i = 2; i <= NF; i++) {
    if ($i ~ /^-/) continue
    script = base($i)
    if (script == "fm-watch" || script == "fm-watch.sh") count["fm-watch"]++
    break
  }
}
END {
  for (i = 1; i <= n; i++) print names[i], count[names[i]]
}
'
}

write_snapshot() {
  snap_section uptime 0 uptime
  snap_section vm_stat 0 vm_stat
  snap_section memory_pressure 0 memory_pressure
  snap_section ps-cpu 26 ps -axro pid,pcpu,pmem,rss,comm
  snap_section ps-mem 26 ps -axmo pid,pmem,pcpu,rss,comm
  snap_process_counts
  snap_section disk 0 df -h
  return 0
}

prune_snapshots() {
  local dir=$1
  [ -d "$dir" ] || return 0
  find "$dir" -maxdepth 1 -type f -name 'snapshot-*' | sort \
    | awk -v keep="$SNAPSHOT_KEEP" '{ lines[NR] = $0 } END { for (i = 1; i <= NR - keep; i++) print lines[i] }' \
    | while IFS= read -r old; do
        [ -n "$old" ] && rm -f -- "$old"
      done
}

# Write one snapshot, or remember that --dry-run skipped it. One per tick.
note_snapshot() {
  local file partial
  [ -n "${SNAPSHOT_NOTED:-}" ] && return 0
  SNAPSHOT_NOTED=1
  SNAPSHOT_PATH=
  if [ -n "$DRY_RUN" ]; then
    return 0
  fi
  mkdir -p "$SNAPSHOT_DIR" || { log_line "snapshot-failed mkdir"; return 0; }
  file="$SNAPSHOT_DIR/snapshot-$(printf '%010d' "$NOW")"
  [ ! -e "$file" ] || file="$file-$$"
  partial="$SNAPSHOT_DIR/.partial.$$"
  if ! write_snapshot > "$partial"; then
    rm -f "$partial"
    log_line "snapshot-failed write"
    return 0
  fi
  if ! mv "$partial" "$file"; then
    rm -f "$partial"
    log_line "snapshot-failed rename"
    return 0
  fi
  prune_snapshots "$SNAPSHOT_DIR"
  SNAPSHOT_PATH=$file
}

snapshot_note() {
  if [ -z "${SNAPSHOT_NOTED:-}" ]; then
    return 0
  fi
  if [ -n "$DRY_RUN" ]; then
    printf ' snapshot-skipped'
  elif [ -n "${SNAPSHOT_PATH:-}" ]; then
    printf ' snapshot=%s' "$SNAPSHOT_PATH"
  fi
}

emit_alert() {  # <decision> <summary>
  if alert_pending; then
    note_snapshot
  fi
  log_line "$1$(snapshot_note)"
  maybe_alert 0 "$2"
}

emit_restart() {  # <decision> <summary> <reason>
  note_snapshot
  log_line "$1$(snapshot_note)"
  maybe_alert 0 "$2"
  restart_orca "$3"
}

maybe_alert() {  # <healthy:0|1> <summary>
  local last_alert alerting
  alerting=$(state_get alerting)
  if [ "$1" = 1 ]; then
    if [ "$alerting" = 1 ]; then
      state_set alerting 0
      if [ -n "$DRY_RUN" ]; then log_line "alert-skipped dry-run kind=recovered"; return; fi
      notify "Orca supervision recovered" "$2"
    fi
    return
  fi
  if ! alert_pending; then
    last_alert=$(state_get last_alert)
    log_line "alert-suppressed last-alert=$(( NOW - last_alert ))s-ago"
    return
  fi
  if [ -n "$DRY_RUN" ]; then log_line "alert-skipped dry-run kind=unhealthy"; return; fi
  state_set alerting 1
  state_set last_alert "$NOW"
  notify "Orca supervision is down" "$2"
}

tick() {
  local streak block age main summary prev
  NOW=$(now_epoch)
  SNAPSHOT_NOTED=
  SNAPSHOT_PATH=
  AUTOMATIONS=$(config_get AUTOMATIONS)
  [ -n "$AUTOMATIONS" ] || die "no AUTOMATIONS in $STATE_DIR/config; run install first"
  mkdir -p "$STATE_DIR" || die "cannot create $STATE_DIR"
  if [ -n "$DRY_RUN" ] && [ ! -f "$STATE_DIR/state.dry-run" ] && [ -f "$STATE_DIR/state" ]; then
    cp "$STATE_DIR/state" "$STATE_DIR/state.dry-run"
  fi

  query_rounds
  if [ -n "$LAST_ROUND" ]; then
    prev=$(state_get last_round)
    if [ -z "$prev" ] || [ "$LAST_ROUND" -gt "$prev" ]; then
      state_set last_round "$LAST_ROUND"
    fi
  fi
  case "$QUERY_RESULT" in
    ok)
      state_set timeout_streak 0
      if [ -n "$LAST_ROUND" ] && [ $(( NOW - LAST_ROUND )) -lt "$ROUND_WINDOW" ]; then
        log_line "decision=healthy cli=ok last-round=$(( NOW - LAST_ROUND ))s-ago"
        maybe_alert 1 "A supervision round finished $(( (NOW - LAST_ROUND) / 60 )) min ago."
        return 0
      fi
      age=${LAST_ROUND:+$(( NOW - LAST_ROUND ))s-ago}
      if [ -n "$LAST_ROUND" ]; then
        summary="Orca answers, but no supervision round finished in the last $(( ROUND_WINDOW / 60 )) min (last: $(( (NOW - LAST_ROUND) / 60 )) min ago)."
      else
        summary="Orca answers, but no supervision round finished in the last $(( ROUND_WINDOW / 60 )) min (last: never seen)."
      fi
      emit_alert "decision=unhealthy cli=ok last-round=${age:-none} action=alert" "$summary"
      return 0
      ;;
    timeout)
      streak=$(note_hang_tick)
      if [ "$streak" -lt 2 ]; then
        emit_alert "decision=cli-timeout streak=$streak bound=${CLI_TIMEOUT}s action=alert" \
          "The Orca CLI did not answer within ${CLI_TIMEOUT}s. Orca may be hung."
        return 0
      fi
      block=$(restart_block)
      if [ -n "$block" ]; then
        emit_alert "decision=hung streak=$streak action=alert restart-blocked=$block" \
          "Orca looks hung (CLI timed out $streak times in a row). Restart not done: $block."
        return 0
      fi
      if emit_restart "decision=hung streak=$streak action=restart" \
        "Orca looks hung (CLI timed out $streak times in a row). Restarting Orca now." \
        "cli-timeout-x$streak"; then
        state_set timeout_streak 0
      fi
      return 0
      ;;
    error)
      state_set timeout_streak 0
      main=$(appctl pid)
      if [ -n "$main" ]; then
        emit_alert "decision=cli-error main=running action=alert" \
          "The Orca CLI failed while Orca is running. Supervision health is unknown."
      else
        emit_alert "decision=cli-error main=absent action=alert" \
          "The Orca CLI failed and Orca's main process is not running. Supervision health is unknown."
      fi
      return 0
      ;;
  esac
}

# --- install / uninstall ------------------------------------------------------

xml_escape() {
  printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'
}

plist_body() {  # <script-path>
  cat <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key>
  <array>
    <string>/bin/bash</string>
    <string>$(xml_escape "$1")</string>
    <string>tick</string>
  </array>
  <key>EnvironmentVariables</key>
  <dict>
    <key>PATH</key><string>/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin</string>
    <key>FM_ORCA_WD_STATE_DIR</key><string>$(xml_escape "$STATE_DIR")</string>
    <key>FM_ORCA_WD_LOG</key><string>$(xml_escape "$LOG")</string>
    <key>FM_ORCA_WD_SNAPSHOT_DIR</key><string>$(xml_escape "$SNAPSHOT_DIR")</string>
    <key>FM_ORCA_WD_KILL_SWITCH</key><string>$(xml_escape "$KILL_SWITCH")</string>
  </dict>
  <key>StartInterval</key><integer>300</integer>
  <key>RunAtLoad</key><true/>
  <key>ProcessType</key><string>Interactive</string>
  <key>StandardOutPath</key><string>$(xml_escape "$LOG.stdout")</string>
  <key>StandardErrorPath</key><string>$(xml_escape "$LOG.stderr")</string>
</dict>
</plist>
EOF
}

install_agent() {
  local automations="" peer="" b2b_home="" agents launchctl_bin bin_dir plist orca_bin node_bin f
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --automation) [ -n "${2:-}" ] || die "--automation needs an id"; automations="${automations:+$automations }$2"; shift 2 ;;
      --b2b-peer) [ -n "${2:-}" ] || die "--b2b-peer needs an alias"; peer=$2; shift 2 ;;
      --b2b-home) [ -n "${2:-}" ] || die "--b2b-home needs a dir"; b2b_home=$2; shift 2 ;;
      *) die "unknown install option: $1" ;;
    esac
  done
  [ -n "$automations" ] || die "install needs at least one --automation <id>"
  case "$automations" in *[!A-Za-z0-9\ -]*) die "automation ids may hold only letters, digits and dashes" ;; esac
  if [ -n "$peer" ] && [ -z "$b2b_home" ]; then die "--b2b-peer needs --b2b-home"; fi
  orca_bin=$(command -v orca) || die "orca CLI not found on PATH"
  node_bin=
  if [ -n "$peer" ]; then node_bin=$(command -v node) || die "node not found on PATH for the b2b alert"; fi

  agents=${FM_ORCA_WD_AGENTS_DIR:-$HOME/Library/LaunchAgents}
  launchctl_bin=${FM_ORCA_WD_LAUNCHCTL:-launchctl}
  bin_dir="$STATE_DIR/bin"
  mkdir -p "$bin_dir" "$agents" "$(dirname "$LOG")" || die "cannot create install directories"
  for f in fm-orca-watchdog.sh fm-timeout-lib.sh fm-bash-compat-lib.sh; do
    { cp "$FM_ORCA_WD_SELF_DIR/$f" "$bin_dir/$f.tmp.$$" && mv "$bin_dir/$f.tmp.$$" "$bin_dir/$f"; } || die "cannot copy $f"
  done
  chmod 755 "$bin_dir/fm-orca-watchdog.sh"
  {
    printf 'AUTOMATIONS=%s\n' "$automations"
    printf 'ORCA_BIN=%s\n' "$orca_bin"
    if [ -n "$peer" ]; then
      printf 'B2B_PEER=%s\nB2B_HOME=%s\nNODE_BIN=%s\n' "$peer" "$b2b_home" "$node_bin"
    fi
  } > "$STATE_DIR/config.tmp.$$" || die "cannot write config"
  mv "$STATE_DIR/config.tmp.$$" "$STATE_DIR/config" || die "cannot write config"

  plist="$agents/$LABEL.plist"
  plist_body "$bin_dir/fm-orca-watchdog.sh" > "$plist.tmp.$$" || die "cannot write $plist"
  mv "$plist.tmp.$$" "$plist" || die "cannot write $plist"
  "$launchctl_bin" bootout "gui/$(id -u)/$LABEL" >/dev/null 2>&1 || true
  "$launchctl_bin" bootstrap "gui/$(id -u)" "$plist" || die "launchctl bootstrap failed for $plist"
  printf 'installed %s\n  plist: %s\n  script: %s\n  config: %s\n  log: %s\n  kill switch (touch to disable restarts): %s\n' \
    "$LABEL" "$plist" "$bin_dir/fm-orca-watchdog.sh" "$STATE_DIR/config" "$LOG" "$KILL_SWITCH"
}

uninstall_agent() {
  local agents launchctl_bin plist f
  agents=${FM_ORCA_WD_AGENTS_DIR:-$HOME/Library/LaunchAgents}
  launchctl_bin=${FM_ORCA_WD_LAUNCHCTL:-launchctl}
  plist="$agents/$LABEL.plist"
  "$launchctl_bin" bootout "gui/$(id -u)/$LABEL" >/dev/null 2>&1 || true
  rm -f "$plist"
  for f in fm-orca-watchdog.sh fm-timeout-lib.sh fm-bash-compat-lib.sh; do rm -f "$STATE_DIR/bin/$f"; done
  rmdir "$STATE_DIR/bin" 2>/dev/null || true
  printf 'uninstalled %s (log, config and state kept in %s)\n' "$LABEL" "$STATE_DIR"
}

status_report() {
  printf 'config: %s\n' "$STATE_DIR/config"
  [ -f "$STATE_DIR/config" ] && sed 's/^/  /' "$STATE_DIR/config"
  printf 'state:\n'
  [ -f "$STATE_DIR/state" ] && sed 's/^/  /' "$STATE_DIR/state"
  printf 'kill switch: %s (%s)\n' "$KILL_SWITCH" "$([ -e "$KILL_SWITCH" ] && echo present || echo absent)"
  printf 'log tail (%s):\n' "$LOG"
  [ -f "$LOG" ] && tail -n 10 "$LOG" | sed 's/^/  /'
  return 0
}

case "${1:-}" in
  tick)
    shift
    case "${1:-}" in
      --dry-run) DRY_RUN=1 ;;
      '') ;;
      *) die "unknown tick option: $1" ;;
    esac
    tick
    ;;
  install) shift; install_agent "$@" ;;
  uninstall) uninstall_agent ;;
  status) status_report ;;
  -h|--help|help) usage ;;
  *) usage >&2; exit 2 ;;
esac
