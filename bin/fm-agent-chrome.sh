#!/usr/bin/env bash
# fm-agent-chrome.sh - a Chrome profile that belongs to agents, separate from
# the user's own Chrome profile, and its daily reset.
#
# Usage:
#   fm-agent-chrome.sh start [--headed]
#       Start one agent Chrome on the agent root with the DevTools protocol on
#       127.0.0.1:<port>, or reuse the one already listening, and print its URL
#       (http://127.0.0.1:<port>). Headless unless --headed. Attach tools to it
#       instead of to the user's Chrome:
#         CHROME_DEVTOOLS_AXI_BROWSER_URL=<url> chrome-devtools-axi ...
#         agent-browser --cdp <port> ...
#       A port answered by a browser that is not on the agent root is refused.
#   fm-agent-chrome.sh reset [--dry-run]
#       Quit every Chrome process whose --user-data-dir is the agent root or a
#       directory under it (TERM, then KILL after the wait), then delete and
#       recreate the agent root. --dry-run prints what it would quit and wipe
#       and changes nothing. The root is never wiped while a matching process
#       survives.
#   fm-agent-chrome.sh plist
#       Print a launchd user agent that runs `reset` daily at 04:00 local time,
#       with absolute /bin paths. Installing it is the operator's step:
#         fm-agent-chrome.sh plist > ~/Library/LaunchAgents/com.firstmate.agent-chrome-reset.plist
#         launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.firstmate.agent-chrome-reset.plist
#   fm-agent-chrome.sh --help
#
# Which processes reset may quit: a process qualifies only when its argument
# list holds `--user-data-dir=<root>` followed by a space, the end, or `/`,
# and the text before that flag names Chrome or Chromium. Chrome started on its
# default profile carries no --user-data-dir at all, so it never matches; an
# agent Chrome's helpers carry the agent root and match with their browser.
# ponytail: ps joins argv with spaces, so a sibling directory named
# "<root> <suffix>" would read as the root; nothing creates one.
#
# Root guards (start and reset): the root must be absolute, free of `.` and
# `..` components, and must not be /, $HOME, the user's Chrome directory
# ($HOME/Library/Application Support/Google/Chrome), inside it, or a parent of
# it. A refused root exits 1 and touches nothing.
#
# Environment:
#   FM_AGENT_CHROME_ROOT  agent user-data-dir
#                         (default: $HOME/Library/Application Support/Google/Chrome-Agents)
#   FM_AGENT_CHROME_PORT  DevTools port for start (default: 9333)
#   FM_AGENT_CHROME_BIN   Chrome executable for start
#                         (default: /Applications/Google Chrome.app/Contents/MacOS/Google Chrome)
#   FM_AGENT_CHROME_WAIT  seconds reset waits after TERM before KILL (default: 10)
#   FM_AGENT_CHROME_CURL  curl used by start to probe the port (default: /usr/bin/curl)
#
# Exit: 0 success, 1 refused or failed, 2 usage.
SCRIPT_DIR=$(CDPATH='' cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=bin/fm-bash-compat-lib.sh
. "$SCRIPT_DIR/fm-bash-compat-lib.sh"
set -u

usage() {
  cat <<'EOF'
usage: fm-agent-chrome.sh start [--headed]
       fm-agent-chrome.sh reset [--dry-run]
       fm-agent-chrome.sh plist
       fm-agent-chrome.sh --help
EOF
}

die() {
  printf 'fm-agent-chrome: %s\n' "$1" >&2
  exit 1
}

PERSONAL="$HOME/Library/Application Support/Google/Chrome"
AGENT_ROOT=${FM_AGENT_CHROME_ROOT-"$HOME/Library/Application Support/Google/Chrome-Agents"}
PORT=${FM_AGENT_CHROME_PORT:-9333}
CHROME_BIN=${FM_AGENT_CHROME_BIN:-/Applications/Google Chrome.app/Contents/MacOS/Google Chrome}
WAIT=${FM_AGENT_CHROME_WAIT:-10}
CURL=${FM_AGENT_CHROME_CURL:-/usr/bin/curl}

check_root() {
  local root=$1
  case "$root" in
    /*) ;;
    *) die "refusing root '$root': not an absolute path" ;;
  esac
  case "/$root/" in
    */./* | */../*) die "refusing root '$root': it has . or .. components" ;;
  esac
  root=${root%/}
  case "$root" in
    '' | "${HOME%/}" | "$PERSONAL" | "$PERSONAL"/*) die "refusing root '$root': it is or holds the user's Chrome profile or home" ;;
  esac
  case "$PERSONAL/" in
    "$root"/*) die "refusing root '$root': it contains the user's Chrome profile" ;;
  esac
  AGENT_ROOT=$root
}

# Print "<pid> <args>" for each Chrome process on the agent root.
agent_chrome_pids() {
  local pid args before
  /bin/ps -axww -o pid= -o args= | while read -r pid args; do
    [ "$pid" = "$$" ] && continue
    case " $args " in
      *" --user-data-dir=$AGENT_ROOT "* | *" --user-data-dir=$AGENT_ROOT/"*) ;;
      *) continue ;;
    esac
    before=${args%%" --user-data-dir=$AGENT_ROOT"*}
    case "$before" in
      *Chrome* | *Chromium* | *chrome* | *chromium*) printf '%s %s\n' "$pid" "$args" ;;
    esac
  done
}

cmd_reset() {
  local dry=0 targets pid rest i
  case "${1:-}" in
    '') ;;
    --dry-run) dry=1 ;;
    *) usage >&2; exit 2 ;;
  esac
  check_root "$AGENT_ROOT"
  targets=$(agent_chrome_pids)
  if [ "$dry" = 1 ]; then
    while read -r pid rest; do
      [ -n "$pid" ] && printf 'would quit pid %s: %s\n' "$pid" "$rest"
    done <<<"$targets"
    printf 'would wipe %s\n' "$AGENT_ROOT"
    return 0
  fi
  if [ -n "$targets" ]; then
    while read -r pid rest; do
      printf 'quit pid %s: %s\n' "$pid" "$rest"
      /bin/kill -TERM "$pid" 2>/dev/null
    done <<<"$targets"
    i=0
    while [ "$i" -lt "$WAIT" ] && [ -n "$(agent_chrome_pids)" ]; do
      /bin/sleep 1
      i=$((i + 1))
    done
    # Re-read before KILL, so a reused pid is never signalled.
    while read -r pid rest; do
      [ -n "$pid" ] || continue
      printf 'kill pid %s\n' "$pid"
      /bin/kill -KILL "$pid" 2>/dev/null
    done <<<"$(agent_chrome_pids)"
    /bin/sleep 1
    [ -z "$(agent_chrome_pids)" ] || die "an agent Chrome survived KILL; not wiping $AGENT_ROOT"
  fi
  /bin/rm -rf "$AGENT_ROOT" || die "could not remove $AGENT_ROOT"
  /bin/mkdir -p "$AGENT_ROOT" || die "could not recreate $AGENT_ROOT"
  printf 'wiped %s\n' "$AGENT_ROOT"
}

cmd_start() {
  local headless=--headless=new url i
  case "${1:-}" in
    '') ;;
    --headed) headless= ;;
    *) usage >&2; exit 2 ;;
  esac
  check_root "$AGENT_ROOT"
  url="http://127.0.0.1:$PORT"
  if "$CURL" -sf -m 2 "$url/json/version" >/dev/null 2>&1; then
    if agent_chrome_pids | /usr/bin/grep -Eq -- "--remote-debugging-port=$PORT( |\$)"; then
      printf '%s\n' "$url"
      return 0
    fi
    die "port $PORT answers but is not an agent Chrome on $AGENT_ROOT; set FM_AGENT_CHROME_PORT"
  fi
  /bin/mkdir -p "$AGENT_ROOT" || die "could not create $AGENT_ROOT"
  # shellcheck disable=SC2086 # $headless is one flag or empty
  nohup "$CHROME_BIN" "--user-data-dir=$AGENT_ROOT" "--remote-debugging-port=$PORT" \
    --remote-debugging-address=127.0.0.1 --no-first-run --no-default-browser-check \
    $headless about:blank >/dev/null 2>&1 &
  i=0
  while [ "$i" -lt 30 ]; do
    if "$CURL" -sf -m 2 "$url/json/version" >/dev/null 2>&1; then
      printf '%s\n' "$url"
      return 0
    fi
    /bin/sleep 0.5
    i=$((i + 1))
  done
  die "agent Chrome did not answer on $url"
}

xml_escape() {
  local s=$1
  s=${s//&/&amp;}
  s=${s//</&lt;}
  s=${s//>/&gt;}
  printf '%s' "$s"
}

cmd_plist() {
  local self="$SCRIPT_DIR/fm-agent-chrome.sh"
  check_root "$AGENT_ROOT"
  cat <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>com.firstmate.agent-chrome-reset</string>
	<key>EnvironmentVariables</key>
	<dict>
		<key>PATH</key>
		<string>/usr/bin:/bin:/usr/sbin:/sbin</string>
		<key>FM_AGENT_CHROME_ROOT</key>
		<string>$(xml_escape "$AGENT_ROOT")</string>
	</dict>
	<key>ProgramArguments</key>
	<array>
		<string>/bin/bash</string>
		<string>$(xml_escape "$self")</string>
		<string>reset</string>
	</array>
	<key>StartCalendarInterval</key>
	<dict>
		<key>Hour</key>
		<integer>4</integer>
		<key>Minute</key>
		<integer>0</integer>
	</dict>
	<key>StandardOutPath</key>
	<string>$(xml_escape "$HOME/Library/Logs/firstmate-agent-chrome-reset.log")</string>
	<key>StandardErrorPath</key>
	<string>$(xml_escape "$HOME/Library/Logs/firstmate-agent-chrome-reset.log")</string>
</dict>
</plist>
EOF
}

case "${1:-}" in
  start) shift; cmd_start "$@" ;;
  reset) shift; cmd_reset "$@" ;;
  plist) shift; [ "$#" -eq 0 ] || { usage >&2; exit 2; }; cmd_plist ;;
  -h | --help) usage ;;
  *) usage >&2; exit 2 ;;
esac
