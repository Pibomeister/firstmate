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
#       Quit every agent browser (see below) and its helpers
#       (TERM, then KILL after the wait), then delete and
#       recreate the agent root. --dry-run prints what it would quit and wipe
#       and changes nothing. The root is never wiped while any process still
#       names it; reset waits for them, up to the wait, without signalling.
#   fm-agent-chrome.sh plist
#       Print a launchd user agent that runs `reset` daily at 04:00 local time,
#       with absolute /bin paths. Installing it is the operator's step:
#         fm-agent-chrome.sh plist > ~/Library/LaunchAgents/com.firstmate.agent-chrome-reset.plist
#         launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.firstmate.agent-chrome-reset.plist
#   fm-agent-chrome.sh --help
#
# Which processes reset may quit: an agent browser is a process whose first
# argument is exactly `--user-data-dir=<root>` or `--user-data-dir=<root>/...`
# and whose program, the text before that argument, is an existing executable
# named like Chrome or Chromium; `start` launches it in that shape. Its helpers
# are the processes whose parent is an agent browser. Chrome on its default
# profile carries no --user-data-dir, and a flag-like text inside a later
# argument (a URL) leaves the text before it something other than an
# executable, so neither can match. A failed process read stops the reset.
# ponytail: ps joins argv with spaces, so a sibling directory named
# "<root> <suffix>" would read as the root; nothing creates one.
#
# Root guards (start and reset): the root must be absolute, free of `.` and
# `..` components and of symlinks (it must equal its resolved path), and must
# not be /, $HOME, the user's Chrome directory
# ($HOME/Library/Application Support/Google/Chrome), inside it, or a parent of
# it. It must also be absent, empty, or carry the `.fm-agent-chrome` marker
# that start and reset write, so an arbitrary existing directory is never
# wiped or used as a profile. A refused root exits 1 and touches nothing.
#
# Environment:
#   FM_AGENT_CHROME_ROOT  agent user-data-dir
#                         (default: $HOME/Library/Application Support/Google/Chrome-Agents)
#   FM_AGENT_CHROME_PORT  DevTools port for start (default: 9333)
#   FM_AGENT_CHROME_BIN   Chrome executable for start
#                         (default: /Applications/Google Chrome.app/Contents/MacOS/Google Chrome)
#   FM_AGENT_CHROME_WAIT  seconds reset waits after TERM before KILL (default: 10)
#   FM_AGENT_CHROME_CURL  curl used by start to probe the port (default: /usr/bin/curl)
#   FM_AGENT_CHROME_LSOF  lsof used by start to find the port's listener (default: /usr/sbin/lsof)
#   FM_AGENT_CHROME_PS    ps used to read the process table (default: /bin/ps)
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
LSOF=${FM_AGENT_CHROME_LSOF:-/usr/sbin/lsof}
PS=${FM_AGENT_CHROME_PS:-/bin/ps}
MARKER=.fm-agent-chrome

check_root() {
  local root=$1 parent resolved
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
  [ ! -L "$root" ] || die "refusing root '$root': it is a symlink"
  parent=${root%/*}
  if [ -d "${parent:-/}" ]; then
    resolved=$(CDPATH='' cd -P -- "${parent:-/}" && pwd -P) || die "refusing root '$root': cannot resolve its parent"
    [ "${resolved%/}/${root##*/}" = "$root" ] || die "refusing root '$root': it passes through a symlink to '${resolved%/}/${root##*/}'"
  fi
  if [ -e "$root" ]; then
    [ -d "$root" ] || die "refusing root '$root': not a directory"
    [ -f "$root/$MARKER" ] || [ -z "$(/bin/ls -A "$root")" ] ||
      die "refusing root '$root': not empty and has no $MARKER marker"
  fi
  AGENT_ROOT=$root
}

make_root() {
  /bin/mkdir -p "$AGENT_ROOT" || die "could not create $AGENT_ROOT"
  : > "$AGENT_ROOT/$MARKER" || die "could not mark $AGENT_ROOT"
}

# Print "<pid> <args>" for each agent browser and each of its helpers.
agent_chrome_pids() {
  local table pid ppid args before mains=' '
  table=$("$PS" -axww -o pid= -o ppid= -o args=) || die "could not read the process table"
  [ -n "$table" ] || die "the process table read empty"
  while read -r pid ppid args; do
    case "$args" in
      *" --user-data-dir=$AGENT_ROOT" | *" --user-data-dir=$AGENT_ROOT "* | *" --user-data-dir=$AGENT_ROOT/"*) ;;
      *) continue ;;
    esac
    before=${args%%" --user-data-dir=$AGENT_ROOT"*}
    case "${before##*/}" in
      *Chrome* | *Chromium* | *chrome* | *chromium*) ;;
      *) continue ;;
    esac
    [ -f "$before" ] && [ -x "$before" ] || continue
    mains="$mains$pid "
    printf '%s %s\n' "$pid" "$args"
  done <<<"$table"
  [ "$mains" != ' ' ] || return 0
  while read -r pid ppid args; do
    case "$mains" in
      *" $ppid "*) printf '%s %s\n' "$pid" "$args" ;;
    esac
  done <<<"$table"
}

# 0 when any process argument list names the root as a --user-data-dir.
# Read-only: used only to wait, never to choose what to signal.
root_named() {
  local table
  table=$("$PS" -axww -o args=) || die "could not read the process table"
  case "$table" in
    *" --user-data-dir=$AGENT_ROOT"$'\n'* | *" --user-data-dir=$AGENT_ROOT" | *" --user-data-dir=$AGENT_ROOT "* | *" --user-data-dir=$AGENT_ROOT/"*) return 0 ;;
  esac
  return 1
}

cmd_reset() {
  local dry=0 targets pid rest i
  case "${1:-}" in
    '') ;;
    --dry-run) dry=1 ;;
    *) usage >&2; exit 2 ;;
  esac
  check_root "$AGENT_ROOT"
  targets=$(agent_chrome_pids) || exit 1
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
    while [ "$i" -lt "$WAIT" ]; do
      targets=$(agent_chrome_pids) || exit 1
      [ -n "$targets" ] || break
      /bin/sleep 1
      i=$((i + 1))
    done
    # KILL only what a fresh read still shows on the agent root.
    # ponytail: macOS has no pidfd, so a pid that exits and is reused in the
    # milliseconds between this read and its kill would be signalled.
    targets=$(agent_chrome_pids) || exit 1
    while read -r pid rest; do
      [ -n "$pid" ] || continue
      printf 'kill pid %s\n' "$pid"
      /bin/kill -KILL "$pid" 2>/dev/null
    done <<<"$targets"
    /bin/sleep 1
    targets=$(agent_chrome_pids) || exit 1
    [ -z "$targets" ] || die "an agent Chrome survived KILL; not wiping $AGENT_ROOT"
  fi
  # Helpers orphaned by their browser's exit still name the root while they
  # wind down. Wait for every process that names it, signalling none of them.
  i=0
  while root_named; do
    [ "$i" -lt "$WAIT" ] || die "a process still names $AGENT_ROOT; not wiping it"
    /bin/sleep 1
    i=$((i + 1))
  done
  /bin/rm -rf "$AGENT_ROOT" || die "could not remove $AGENT_ROOT"
  make_root
  printf 'wiped %s\n' "$AGENT_ROOT"
}

# 0 when the process listening on $PORT is an agent browser launched with
# that port.
port_is_agent() {
  local listeners mains pid
  listeners=$("$LSOF" -nP -iTCP:"$PORT" -sTCP:LISTEN -t 2>/dev/null) || return 1
  mains=$(agent_chrome_pids) || exit 1
  [ -n "$listeners" ] || return 1
  for pid in $listeners; do
    printf '%s\n' "$mains" | /usr/bin/grep -Eq -- "^$pid .* --remote-debugging-port=$PORT( |\$)" || return 1
  done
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
    if port_is_agent; then
      printf '%s\n' "$url"
      return 0
    fi
    die "port $PORT answers but is not an agent Chrome on $AGENT_ROOT; set FM_AGENT_CHROME_PORT"
  fi
  make_root
  # shellcheck disable=SC2086 # $headless is one flag or empty
  nohup "$CHROME_BIN" "--user-data-dir=$AGENT_ROOT" "--remote-debugging-port=$PORT" \
    --remote-debugging-address=127.0.0.1 --no-first-run --no-default-browser-check \
    $headless about:blank >/dev/null 2>&1 &
  i=0
  while [ "$i" -lt 30 ]; do
    if "$CURL" -sf -m 2 "$url/json/version" >/dev/null 2>&1; then
      port_is_agent || die "port $PORT answered but not from the agent Chrome on $AGENT_ROOT"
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
