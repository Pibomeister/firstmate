#!/usr/bin/env bash
# Keep one home-scoped watcher arm owned by a process manager, independently of
# the primary harness's turn-end hook. Run this as a foreground user service;
# launchd/systemd owns restarting this process if it itself is killed.
# Usage: FM_HOME=<absolute-home> fm-monitor-watchdog.sh
#   run|status|manager-name|manager-status|render-launchd|render-systemd
#
# Restart budget is opt-in. config/monitor-watchdog restart-budget=on enables it.
# Absent file or any other value keeps the one-second re-arm loop with no cap.
# state/.monitor-watchdog-budget is count=<n> and window_start=<epoch>, rewritten
# atomically. Delays for count 0..4 are 15, 30, 60, 120, 240 seconds (465 total).
# The window is 7200 seconds. After those five delayed re-arms fail, count is 5
# and the next unhealthy pass writes state/.monitor-watchdog-escalated once and
# reports signal outer-guard-restarts state budget-exhausted through
# bin/fm-escalate.sh without --wake, bounded at 30s. The process stays running
# and does not re-arm until a healthy watcher or window expiry clears the budget
# and marker. A healthy watcher during backoff clears the budget without waiting
# out the remaining delay. A corrupt or unwritable budget file prints a message
# and does not re-arm. FM_TEST_SEAM=1 skips the backoff sleep. FM_NOW pins fm_now
# under that seam.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_HOME=${FM_HOME:?FM_HOME must name the home this owner watches}
STATE=${FM_STATE_OVERRIDE:-$FM_HOME/state}
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-clock-lib.sh
. "$SCRIPT_DIR/fm-clock-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"

WATCH="$SCRIPT_DIR/fm-watch.sh"
ARM="$SCRIPT_DIR/fm-watch-arm.sh"
if [ "${FM_GATE_REFUSE_BYPASS:-}" = 1 ] && [ -n "${FM_TEST_WATCHDOG_ARM:-}" ]; then
  ARM=$FM_TEST_WATCHDOG_ARM
fi
LOCK="$STATE/.monitor-watchdog.lock"
ALERT="$STATE/.monitor-watchdog-alert"
BUDGET="$STATE/.monitor-watchdog-budget"
ESCALATED="$STATE/.monitor-watchdog-escalated"
BUDGET_MAX=5
BUDGET_WINDOW_SECS=7200
BUDGET_COUNT=0
BUDGET_WINDOW_START=
CHILD=
CAPTURE=

canonical_home() {
  case "$FM_HOME" in /*) ;; *) echo 'watchdog: FM_HOME must be absolute' >&2; return 2 ;; esac
  (cd -P -- "$FM_HOME" && pwd -P)
}

manager_name() {
  local home sum _
  home=$(canonical_home) || return
  read -r sum _ <<EOF
$(printf '%s' "$home" | cksum)
EOF
  printf 'firstmate-monitor-watchdog-%s\n' "$sum"
}

xml_escape() {
  sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' \
    -e 's/"/\&quot;/g' -e "s/'/\&apos;/g"
}

systemd_escape() {
  sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' -e 's/%/%%/g'
}

render_launchd() {
  local home label script
  home=$(canonical_home) || return
  label=$(manager_name) || return
  script=$(printf '%s' "$SCRIPT_DIR/fm-monitor-watchdog.sh" | xml_escape)
  home=$(printf '%s' "$home" | xml_escape)
  cat <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$label</string>
  <key>ProgramArguments</key><array>
    <string>/bin/bash</string><string>$script</string><string>run</string>
  </array>
  <key>EnvironmentVariables</key><dict><key>FM_HOME</key><string>$home</string></dict>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>1</integer>
</dict></plist>
EOF
}

render_systemd() {
  local home name script
  home=$(canonical_home) || return
  name=$(manager_name) || return
  script=$(printf '%s' "$SCRIPT_DIR/fm-monitor-watchdog.sh" | systemd_escape)
  home=$(printf '%s' "$home" | systemd_escape)
  cat <<EOF
[Unit]
Description=Firstmate home watcher owner ($name)
StartLimitIntervalSec=0

[Service]
Type=simple
Environment="FM_HOME=$home"
ExecStart=/bin/bash "$script" run
Restart=always
RestartSec=1s

[Install]
WantedBy=default.target
EOF
}

manager_status() {
  local name unit
  name=$(manager_name) || return
  case "$(uname -s)" in
    Darwin)
      unit="$HOME/Library/LaunchAgents/$name.plist"
      if [ ! -f "$unit" ]; then echo 'manager: uncovered (unit not installed)'; return 1; fi
      if launchctl print "gui/$(id -u)/$name" >/dev/null 2>&1; then
        echo "manager: enabled ($name)"; return 0
      fi ;;
    Linux)
      unit="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user/$name.service"
      if [ ! -f "$unit" ]; then echo 'manager: uncovered (unit not installed)'; return 1; fi
      if systemctl --user is-enabled --quiet "$name.service" \
        && systemctl --user is-active --quiet "$name.service"; then
        echo "manager: enabled ($name)"; return 0
      fi ;;
    *) echo 'manager: uncovered (unsupported platform)'; return 1 ;;
  esac
  echo "manager: disabled ($name)"
  return 1
}

watchdog_help() {
  cat <<'EOF'
Usage: FM_HOME=<absolute-home> fm-monitor-watchdog.sh <command>
  run              Foreground home owner; launchd or user systemd restarts it.
  status           Check the identity-matched watcher and fresh beacon.
  manager-name     Print this home's stable service label.
  manager-status   Report enabled, disabled, or uncovered native service.
  render-launchd   Print this home's macOS LaunchAgent plist.
  render-systemd   Print this home's Linux user service.

Install one rendered unit for this home only. On macOS, save render-launchd
as ~/Library/LaunchAgents/$(manager-name).plist, then use launchctl bootstrap
gui/$(id -u) <plist>. On Linux, save render-systemd as
~/.config/systemd/user/$(manager-name).service, run systemctl --user
daemon-reload, then systemctl --user enable --now <unit>. Use manager-status
after installation. Disable only this home's unit with launchctl bootout
gui/$(id -u)/<label> or systemctl --user disable --now <unit>.

Restart budget is off unless config/monitor-watchdog contains restart-budget=on.
The script header owns the delays, window, state files, and escalation path.
EOF
}

budget_trim() {
  local s=$1
  s=${s%%#*}
  s=${s#"${s%%[![:space:]]*}"}
  s=${s%"${s##*[![:space:]]}"}
  printf '%s' "$s"
}

budget_enabled() {
  local config=${FM_CONFIG_OVERRIDE:-$FM_HOME/config}
  local file=$config/monitor-watchdog line key val found=
  [ -f "$file" ] || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    line=$(budget_trim "$line")
    [ -n "$line" ] || continue
    case "$line" in
      *=*) ;;
      *) continue ;;
    esac
    key=$(budget_trim "${line%%=*}")
    val=$(budget_trim "${line#*=}")
    case "$key" in
      restart-budget) found=$val ;;
    esac
  done < "$file"
  [ "$found" = on ]
}

budget_delay_secs() {
  case "$1" in
    0) printf '15\n' ;;
    1) printf '30\n' ;;
    2) printf '60\n' ;;
    3) printf '120\n' ;;
    4) printf '240\n' ;;
    *) printf '0\n' ;;
  esac
}

budget_load() {
  local count='' window_start='' line key val
  BUDGET_COUNT=0
  BUDGET_WINDOW_START=
  if [ -e "$BUDGET" ] && [ ! -f "$BUDGET" ]; then
    echo 'watchdog: cannot persist restart budget' >&2
    return 1
  fi
  [ -f "$BUDGET" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      '') continue ;;
    esac
    case "$line" in
      *=*) ;;
      *) echo 'watchdog: budget file corrupt' >&2; return 1 ;;
    esac
    key=${line%%=*}
    val=${line#*=}
    case "$key" in
      count) count=$val ;;
      window_start) window_start=$val ;;
      *) echo 'watchdog: budget file corrupt' >&2; return 1 ;;
    esac
  done < "$BUDGET"
  case "$count" in ''|*[!0-9]*) echo 'watchdog: budget file corrupt' >&2; return 1 ;; esac
  case "$window_start" in ''|*[!0-9]*) echo 'watchdog: budget file corrupt' >&2; return 1 ;; esac
  [ "${#count}" -le 9 ] && [ "${#window_start}" -le 10 ] || {
    echo 'watchdog: budget file corrupt' >&2
    return 1
  }
  BUDGET_COUNT=$count
  BUDGET_WINDOW_START=$window_start
}

budget_save() {
  local tmp
  if [ -e "$BUDGET" ] && [ ! -f "$BUDGET" ]; then
    echo 'watchdog: cannot persist restart budget' >&2
    return 1
  fi
  tmp=$(mktemp "$STATE/.monitor-watchdog-budget.XXXXXX") || {
    echo 'watchdog: cannot persist restart budget' >&2
    return 1
  }
  if ! printf 'count=%s\nwindow_start=%s\n' "$1" "$2" > "$tmp" \
    || ! mv -f -- "$tmp" "$BUDGET" || [ ! -f "$BUDGET" ]; then
    rm -f -- "$tmp"
    echo 'watchdog: cannot persist restart budget' >&2
    return 1
  fi
}

budget_report() {
  local config=${FM_CONFIG_OVERRIDE:-$FM_HOME/config} state=$1 out rc=0 tmp send=none
  tmp=$(mktemp "$STATE/.monitor-watchdog-esc.XXXXXX") || return 1
  if [ "$#" -gt 1 ]; then
    set -- report --subject monitor --signal outer-guard-restarts --state "$state" \
      --text "$2" --detail "home=$FM_HOME"
  else
    set -- report --subject monitor --signal outer-guard-restarts --state "$state" \
      --detail "home=$FM_HOME"
  fi
  FM_STATE_OVERRIDE="$STATE" FM_CONFIG_OVERRIDE="$config" \
    fm_run_timed 30 bash "$SCRIPT_DIR/fm-escalate.sh" "$@" \
      </dev/null >"$tmp" 2>"$tmp.err" || rc=$?
  out=$(cat "$tmp" 2>/dev/null || true)
  if [ -s "$tmp.err" ]; then
    cat "$tmp.err" >&2
  fi
  rm -f -- "$tmp" "$tmp.err"
  case "$out" in
    *" send="*) send=${out##* send=}; send=${send%% *} ;;
  esac
  if [ "$rc" -eq 124 ]; then
    send=timeout
  fi
  printf 'watchdog: escalate %s rc=%s send=%s %s\n' "$state" "$rc" "$send" "$out" >&2
  [ "$rc" -eq 0 ]
}

budget_reset() {
  local had=0
  [ -f "$ESCALATED" ] && had=1
  rm -f -- "$BUDGET" "$ESCALATED"
  BUDGET_COUNT=0
  BUDGET_WINDOW_START=
  if [ "$had" -eq 1 ]; then
    budget_report cleared || echo 'watchdog: could not close restart-budget incident' >&2
  fi
}

budget_expire_if_needed() {
  local now
  [ -n "$BUDGET_WINDOW_START" ] || return 0
  now=$(fm_now) || return 1
  if [ "$now" -lt "$BUDGET_WINDOW_START" ] \
    || [ $((now - BUDGET_WINDOW_START)) -ge "$BUDGET_WINDOW_SECS" ]; then
    budget_reset
  fi
}

budget_exhaust() {
  local now tmp
  if [ -f "$ESCALATED" ]; then
    return 0
  fi
  now=$(fm_now) || now=0
  tmp=$(mktemp "$STATE/.monitor-watchdog-escalated.XXXXXX") || {
    echo 'watchdog: cannot persist restart-budget marker' >&2
    return 1
  }
  if ! printf 'at=%s\n' "$now" > "$tmp" || ! mv -f -- "$tmp" "$ESCALATED"; then
    rm -f -- "$tmp"
    echo 'watchdog: cannot persist restart-budget marker' >&2
    return 1
  fi
  echo 'watchdog: restart budget exhausted' >&2
  budget_report budget-exhausted "monitor restart budget exhausted for $FM_HOME" \
    || echo 'watchdog: budget exhaustion page failed' >&2
}

budget_backoff_wait() {
  local delay=$1 left
  if fm_watcher_healthy "$STATE" "$WATCH" "${FM_GUARD_GRACE:-300}" "$FM_HOME"; then
    budget_reset
    return 0
  fi
  [ "${FM_TEST_SEAM:-}" = 1 ] && return 0
  left=$delay
  while [ "$left" -gt 0 ]; do
    if fm_watcher_healthy "$STATE" "$WATCH" "${FM_GUARD_GRACE:-300}" "$FM_HOME"; then
      budget_reset
      return 0
    fi
    sleep 1
    left=$((left - 1))
  done
}

budget_should_arm() {
  budget_enabled || return 0
  if [ -f "$ESCALATED" ]; then
    if fm_watcher_healthy "$STATE" "$WATCH" "${FM_GUARD_GRACE:-300}" "$FM_HOME"; then
      budget_reset
      return 0
    fi
  fi
  budget_load || return 1
  budget_expire_if_needed || return 1
  if [ -f "$ESCALATED" ]; then
    budget_exhaust || true
    return 1
  fi
  return 0
}

budget_after_unhealthy() {
  local delay now window_start new_count
  budget_enabled || return 0
  budget_load || return 1
  budget_expire_if_needed || return 1
  if [ -f "$ESCALATED" ] || [ "$BUDGET_COUNT" -ge "$BUDGET_MAX" ]; then
    budget_exhaust || true
    return 1
  fi
  delay=$(budget_delay_secs "$BUDGET_COUNT")
  now=$(fm_now) || return 1
  window_start=${BUDGET_WINDOW_START:-$now}
  new_count=$((BUDGET_COUNT + 1))
  budget_save "$new_count" "$window_start" || return 1
  printf 'watchdog: restart backoff %ss\n' "$delay" >&2
  budget_backoff_wait "$delay"
}

watchdog_alert() {  # <arm-exit-code>
  local arm_rc=$1 page_state=failed tmp prior retry=${FM_MONITOR_ALERT_RETRY_SECS:-60}
  local config=${FM_CONFIG_OVERRIDE:-$FM_HOME/config} summary="Firstmate watcher recovery failed for $FM_HOME"
  case "$retry" in ''|0*|*[!0-9]*) echo 'watchdog: invalid alert retry interval' >&2; return 1 ;; esac
  [ "${#retry}" -le 9 ] || return 1
  if [ -f "$ALERT" ]; then
    prior=$(sed -n 's/.* page=\([^ ]*\).*/\1/p' "$ALERT")
    [ "$prior" != sent ] || return 0
    [ "$(fm_path_age "$ALERT")" -ge "$retry" ] || return 0
  fi
  page_state=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" \
    FM_CONFIG_OVERRIDE="$config" \
    bash "$SCRIPT_DIR/fm-supervise-daemon.sh" page \
      "$summary" "$ALERT" 2>/dev/null) || true
  page_state=${page_state#page: }
  case "$page_state" in sent|failed|pending) ;; *) page_state=failed ;; esac
  tmp=$(mktemp "$STATE/.monitor-watchdog-alert.XXXXXX") || return 1
  if ! printf 'at=%s arm_exit=%s page=%s\n' "$(date +%s)" "$arm_rc" "$page_state" > "$tmp" \
    || ! mv -f -- "$tmp" "$ALERT"; then
    rm -f -- "$tmp"
    return 1
  fi
}

watchdog_cleanup() {
  if [ -n "$CHILD" ]; then
    kill -TERM "$CHILD" 2>/dev/null || true
    wait "$CHILD" 2>/dev/null || true
  fi
  [ -z "$CAPTURE" ] || rm -f -- "$CAPTURE"
  fm_lock_release "$LOCK" 2>/dev/null || true
}

watchdog_run() {
  local rc=0 failures=0
  umask 077
  mkdir -p "$STATE" || return 1
  if ! fm_lock_try_acquire "$LOCK"; then
    echo 'watchdog: another owner holds this home' >&2
    return 1
  fi
  trap watchdog_cleanup EXIT
  trap 'exit 0' TERM INT
  while :; do
    if ! budget_should_arm; then
      sleep 1
      continue
    fi
    CAPTURE=$(mktemp "$STATE/.monitor-watchdog-arm.XXXXXX") || return 1
    FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" FM_WATCH_MANAGED_HOLD=1 \
      bash "$ARM" >"$CAPTURE" 2>&1 &
    CHILD=$!
    while kill -0 "$CHILD" 2>/dev/null; do
      if fm_watcher_healthy "$STATE" "$WATCH" "${FM_GUARD_GRACE:-300}" "$FM_HOME"; then
        failures=0
        [ ! -f "$ALERT" ] || rm -f -- "$ALERT"
        if budget_enabled; then
          budget_reset
        fi
      fi
      sleep 1
    done
    wait "$CHILD" || rc=$?
    CHILD=
    if ! fm_watcher_healthy "$STATE" "$WATCH" "${FM_GUARD_GRACE:-300}" "$FM_HOME"; then
      failures=$((failures + 1))
      if [ "$failures" -ge 2 ]; then
        printf 'watchdog: arm exited %s without a healthy successor: %s\n' "$rc" "$(tail -n 1 "$CAPTURE")" >&2
        watchdog_alert "$rc" || echo 'watchdog: could not persist recovery alert' >&2
      fi
      if ! budget_after_unhealthy; then
        rm -f -- "$CAPTURE"
        CAPTURE=
        rc=0
        sleep 1
        continue
      fi
    else
      failures=0
      [ ! -f "$ALERT" ] || rm -f -- "$ALERT"
      if budget_enabled; then
        budget_reset
      fi
    fi
    rm -f -- "$CAPTURE"
    CAPTURE=
    rc=0
    sleep 1
  done
}

watchdog_status() {
  if fm_watcher_healthy "$STATE" "$WATCH" "${FM_GUARD_GRACE:-300}" "$FM_HOME"; then
    printf 'watchdog: watcher healthy pid=%s\n' "$FM_WATCHER_HEALTHY_PID"
    return 0
  fi
  echo 'watchdog: no live watcher with a fresh beacon' >&2
  return 1
}

case "${1:-}" in
  run) [ "$#" -eq 1 ] || exit 2; watchdog_run ;;
  status) [ "$#" -eq 1 ] || exit 2; watchdog_status ;;
  manager-name) [ "$#" -eq 1 ] || exit 2; manager_name ;;
  manager-status) [ "$#" -eq 1 ] || exit 2; manager_status ;;
  render-launchd) [ "$#" -eq 1 ] || exit 2; render_launchd ;;
  render-systemd) [ "$#" -eq 1 ] || exit 2; render_systemd ;;
  help|--help|-h) watchdog_help ;;
  *) echo 'usage: FM_HOME=<absolute-home> fm-monitor-watchdog.sh run|status|manager-name|manager-status|render-launchd|render-systemd' >&2; exit 2 ;;
esac
