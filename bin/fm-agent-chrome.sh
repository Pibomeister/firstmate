#!/usr/bin/env bash
# fm-agent-chrome.sh - a Chrome profile that belongs to agents, separate from
# the user's own Chrome profile, and its daily reset.
#
# Usage:
#   fm-agent-chrome.sh start [--headed]
#       (live: FM_AGENT_CHROME_PRODUCTION=1 fm-agent-chrome.sh start)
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
# The agent root is fixed: $HOME/Library/Application Support/Google/Chrome-Agents.
# It is not configurable, so no setting can point a reset at another directory.
#
# Which processes reset may quit: an agent browser is one that start
# launched. Its first two arguments are exactly `--user-data-dir=<root>` and
# `--fm-agent-chrome=<token>`, where the token is the random value in the root's
# `.fm-agent-chrome` marker; its program, the text before them, is an existing
# executable named like Chrome or Chromium. Its helpers are its children that
# name exactly the root as --user-data-dir. Identity rests on the token, not
# on a path: a browser on another directory, on a path alias of the root, or on
# a directory renamed after launch never carries it. A Chrome on the root that
# start did not launch is never signalled; reset waits for it to exit and
# refuses to wipe while it runs. A failed process read stops the reset.
# Each pid is re-read immediately before it is signalled and skipped unless its
# arguments are unchanged.
# ponytail: macOS has no pidfd, so a pid that exits and is reused between that
# re-read and the signal would be signalled. The re-read requires the root's
# random token, so a reused pid that passes it is itself an agent browser; the
# residual window is the instant between the re-read and kill(2), and macOS
# assigns pids sequentially, so it needs the whole pid space to wrap there.
#
# Root guards (start and reset): $HOME must be absolute; the nearest
# existing ancestor of the root (or the root) must be a real directory that
# equals its own resolved path, so no symlink can send the root elsewhere,
# including into the user's Chrome directory; and the root must be absent,
# empty, or carry the `.fm-agent-chrome` marker that start and reset write,
# which must be a regular file with one link (never a symlink or hard link
# into another directory). A refused root exits 1 without signalling a
# process or modifying the root; an acting command may create its lock parent.
# Acting start and reset hold a mkdir lock at <agent-root>.lock from root
# validation through launch or wipe. The lock sits outside the wiped root;
# its pid file records the holder. A dead recorded holder is reclaimed once.
# A live holder or an incomplete lock is left intact and waited on for up to
# FM_AGENT_CHROME_WAIT seconds. Dry-run and plist do not take the lock.
# Stale-lock reclamation uses a sibling mkdir mutex. Its holder is recorded
# and a dead holder can be reclaimed after a second read. ponytail: the pid
# or directory can change between that last read and removal; mkdir and pid
# files cannot make stale reclamation fully atomic.
#
# Live and test modes: `reset` (without --dry-run) and `start` act on real
# processes and the real agent root only when FM_AGENT_CHROME_PRODUCTION=1;
# the launchd job sets it. Without it they run only in test mode, which needs
# FM_AGENT_CHROME_TEST_ROOT set, the agent root inside it, and the process
# listing and the kill step both injected (FM_AGENT_CHROME_PS and
# FM_AGENT_CHROME_KILL), so a test can never read the live process table to
# choose a target or signal a real process; anything else is refused. Live
# mode ignores every injection. `reset --dry-run` and `plist` neither signal
# nor write and run in either mode.
#
# Environment:
#   FM_AGENT_CHROME_PRODUCTION  1 to act on real processes and the real root
#   FM_AGENT_CHROME_PORT        DevTools port for start (default: 9333)
#   FM_AGENT_CHROME_BIN         Chrome executable for start
#                               (default: /Applications/Google Chrome.app/Contents/MacOS/Google Chrome)
#   FM_AGENT_CHROME_WAIT        seconds reset waits after TERM before KILL (default: 10)
# Test mode only:
#   FM_AGENT_CHROME_TEST_ROOT   directory the agent root must sit inside
#   FM_AGENT_CHROME_PS          process listing (ps-compatible)
#   FM_AGENT_CHROME_KILL        kill step (kill-compatible: -<SIGNAL> <pid>)
#   FM_AGENT_CHROME_LSOF        port listener lookup (lsof-compatible)
#   FM_AGENT_CHROME_CURL        port probe (curl-compatible)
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

AGENT_ROOT="$HOME/Library/Application Support/Google/Chrome-Agents"
PORT=${FM_AGENT_CHROME_PORT:-9333}
CHROME_BIN=${FM_AGENT_CHROME_BIN:-/Applications/Google Chrome.app/Contents/MacOS/Google Chrome}
WAIT=${FM_AGENT_CHROME_WAIT:-10}
PRODUCTION=${FM_AGENT_CHROME_PRODUCTION:-0}
if [ "$PRODUCTION" = 1 ]; then
  CURL=/usr/bin/curl LSOF=/usr/sbin/lsof PS=/bin/ps KILL=/bin/kill
else
  CURL=${FM_AGENT_CHROME_CURL:-/usr/bin/curl}
  LSOF=${FM_AGENT_CHROME_LSOF:-/usr/sbin/lsof}
  PS=${FM_AGENT_CHROME_PS:-/bin/ps}
  KILL=${FM_AGENT_CHROME_KILL:-}
fi
MARKER=.fm-agent-chrome
LOCK="$AGENT_ROOT.lock"
RECLAIM_LOCK="$LOCK.reclaim"

# require_mode: allow an acting command only in live mode or in a complete
# test mode (see the header).
require_mode() {
  local test_root
  [ "$PRODUCTION" = 1 ] && return 0
  [ "$PRODUCTION" = 0 ] || die "refusing: FM_AGENT_CHROME_PRODUCTION must be 1 or unset"
  test_root=${FM_AGENT_CHROME_TEST_ROOT:-}
  [ -n "$test_root" ] || die "refusing: set FM_AGENT_CHROME_PRODUCTION=1 to act on the real agent Chrome"
  case "$AGENT_ROOT/" in
    "${test_root%/}/"*) ;;
    *) die "refusing: test mode needs the agent root inside $test_root" ;;
  esac
  [ -n "${FM_AGENT_CHROME_PS:-}" ] && [ -n "${FM_AGENT_CHROME_KILL:-}" ] ||
    die "refusing: test mode needs FM_AGENT_CHROME_PS and FM_AGENT_CHROME_KILL injected"
}

check_path() {
  local path=$1 probe=$1 resolved
  case "$path" in
    /*) ;;
    *) die "refusing root '$path': HOME is not an absolute path" ;;
  esac
  # Resolve the nearest existing ancestor (or the root itself) and require it
  # to be its own physical path, so no symlink anywhere on the way can send
  # the root into the user's Chrome directory or anywhere else.
  while [ ! -e "$probe" ] && [ ! -L "$probe" ]; do
    probe=${probe%/*}
    [ -n "$probe" ] || probe=/
  done
  resolved=$(CDPATH='' cd -P -- "$probe" && pwd -P) || die "refusing root '$path': cannot resolve '$probe'"
  [ "$resolved" = "$probe" ] || die "refusing root '$path': '$probe' resolves through a symlink to '$resolved'"
}

check_root() {
  local root=$AGENT_ROOT
  check_path "$root"
  [ ! -e "$root/$MARKER" ] || [ -n "$(/usr/bin/find "$root/$MARKER" -prune -type f -links 1)" ] ||
    die "refusing root '$root': its $MARKER marker is not a regular file with one link (a symlink is not)"
  if [ -e "$root" ]; then
    [ -f "$root/$MARKER" ] || [ -z "$(/bin/ls -A "$root")" ] ||
      die "refusing root '$root': not empty and has no $MARKER marker"
  fi
}

lock_pid() {
  [ -f "$1/pid" ] && [ ! -L "$1/pid" ] || return 0
  /bin/cat "$1/pid" 2>/dev/null
}

pid_alive() {
  [ -n "$("$PS" -o pid= -p "$1" 2>&1)" ]
}

release_reclaim_lock() {
  [ "$(lock_pid "$RECLAIM_LOCK")" = "$$" ] || return 0
  /bin/rm -f "$RECLAIM_LOCK/pid"
  /bin/rmdir "$RECLAIM_LOCK"
}

release_lock() {
  release_reclaim_lock
  [ "$(/bin/cat "$LOCK/pid" 2>/dev/null)" = "$$" ] || return 0
  /bin/rm -f "$LOCK/pid"
  /bin/rmdir "$LOCK"
}

acquire_lock() {
  local holder observed reclaim_holder waited=0 reclaimed=0
  check_path "${LOCK%/*}"
  /bin/mkdir -p "${LOCK%/*}" || die "could not create the agent Chrome lock parent"
  while :; do
    if /bin/mkdir "$LOCK" 2>/dev/null; then
      if ! printf '%s\n' "$$" > "$LOCK/pid"; then
        /bin/rm -f "$LOCK/pid"
        /bin/rmdir "$LOCK"
        die "could not record the agent Chrome lock holder"
      fi
      trap release_lock EXIT
      return 0
    fi
    [ -d "$LOCK" ] && [ ! -L "$LOCK" ] || die "refusing agent Chrome lock at $LOCK"
    holder=$(lock_pid "$LOCK")
    case "$holder" in
      '' | *[!0-9]*) ;;
      *)
        if ! pid_alive "$holder" && [ "$reclaimed" = 0 ]; then
          if /bin/mkdir "$RECLAIM_LOCK" 2>/dev/null; then
            if ! printf '%s\n' "$$" > "$RECLAIM_LOCK/pid"; then
              /bin/rm -f "$RECLAIM_LOCK/pid"
              /bin/rmdir "$RECLAIM_LOCK"
              die "could not record the agent Chrome reclaim holder"
            fi
            trap release_lock EXIT
            observed=$(lock_pid "$LOCK")
            if [ "$observed" = "$holder" ] && ! pid_alive "$observed"; then
              if ! /bin/rm -f "$LOCK/pid" || ! /bin/rmdir "$LOCK"; then
                die "could not reclaim stale agent Chrome lock at $LOCK"
              fi
            fi
            release_reclaim_lock
            reclaimed=1
            continue
          fi
          [ -d "$RECLAIM_LOCK" ] && [ ! -L "$RECLAIM_LOCK" ] || die "refusing agent Chrome reclaim lock at $RECLAIM_LOCK"
          reclaim_holder=$(lock_pid "$RECLAIM_LOCK")
          case "$reclaim_holder" in
            '' | *[!0-9]*) ;;
            *)
              if ! pid_alive "$reclaim_holder" &&
                [ "$(lock_pid "$RECLAIM_LOCK")" = "$reclaim_holder" ] && ! pid_alive "$reclaim_holder"; then
                if ! /bin/rm -f "$RECLAIM_LOCK/pid" || ! /bin/rmdir "$RECLAIM_LOCK"; then
                  die "could not reclaim stale agent Chrome reclaim lock at $RECLAIM_LOCK"
                fi
              fi
              ;;
          esac
        fi
        ;;
    esac
    [ "$waited" -lt "$WAIT" ] || die "agent Chrome lock held by pid ${holder:-unknown}; refusing"
    /bin/sleep 1
    waited=$((waited + 1))
  done
}

# make_root: create the root and give it a token unless it already has one.
make_root() {
  /bin/mkdir -p "$AGENT_ROOT" || die "could not create $AGENT_ROOT"
  [ -s "$AGENT_ROOT/$MARKER" ] && return 0
  /usr/bin/od -An -tx1 -N16 /dev/urandom | /usr/bin/tr -d ' \n' > "$AGENT_ROOT/$MARKER" &&
    [ -s "$AGENT_ROOT/$MARKER" ] || die "could not write the token in $AGENT_ROOT"
}

# names_root <args>: 0 when the argument text names exactly the root as a
# --user-data-dir, as a whole word.
names_root() {
  case "$1" in
    *" --user-data-dir=$AGENT_ROOT" | *" --user-data-dir=$AGENT_ROOT "*) return 0 ;;
  esac
  return 1
}

# Print "<pid> <args>" for each agent browser and each of its helpers. An agent browser is launched by start as
# "<chrome> --user-data-dir=<root> --fm-agent-chrome=<token> ...", so it
# carries the root's current token; a helper is a child of one that also
# names the root.
agent_chrome_pids() {
  local table token pid ppid args before mains=' '
  table=$("$PS" -axww -o pid= -o ppid= -o args=) || die "could not read the process table"
  [ -n "$table" ] || die "the process table read empty"
  token=$(/bin/cat "$AGENT_ROOT/$MARKER" 2>/dev/null)
  [ -n "$token" ] || return 0
  while read -r pid ppid args; do
    case "$args" in
      *" --user-data-dir=$AGENT_ROOT --fm-agent-chrome=$token" | *" --user-data-dir=$AGENT_ROOT --fm-agent-chrome=$token "*) ;;
      *) continue ;;
    esac
    before=${args%%" --user-data-dir=$AGENT_ROOT --fm-agent-chrome=$token"*}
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
      *" $ppid "*) names_root " $args" && printf '%s %s\n' "$pid" "$args" ;;
    esac
  done <<<"$table"
}

# signal_if_same <signal> <pid> <args>: signal pid only while its arguments
# still read exactly as when it was selected.
signal_if_same() {
  [ "$("$PS" -ww -o args= -p "$2" 2>/dev/null)" = "$3" ] || return 1
  "$KILL" -"$1" "$2" 2>/dev/null
}

# 0 when any process argument list names the root as a --user-data-dir.
# Read-only: used only to wait, never to choose what to signal.
root_named() {
  local table pid ppid args excluded=${1:-' '}
  table=$("$PS" -axww -o pid= -o ppid= -o args=) || die "could not read the process table"
  while read -r pid ppid args; do
    case "$excluded" in
      *" $pid "*) continue ;;
    esac
    case " $args" in
      *" --user-data-dir=$AGENT_ROOT" | *" --user-data-dir=$AGENT_ROOT "* | *" --user-data-dir=$AGENT_ROOT/"*) return 0 ;;
    esac
  done <<<"$table"
  return 1
}

cmd_reset() {
  local dry=0 targets initial_targets pid rest i selected=' '
  case "${1:-}" in
    '') ;;
    --dry-run) dry=1 ;;
    *) usage >&2; exit 2 ;;
  esac
  if [ "$dry" != 1 ]; then
    require_mode
    acquire_lock
  fi
  check_root
  targets=$(agent_chrome_pids) || exit 1
  if [ "$dry" = 1 ]; then
    while read -r pid rest; do
      [ -n "$pid" ] || continue
      printf 'would quit pid %s: %s\n' "$pid" "$rest"
      selected="$selected$pid "
    done <<<"$targets"
    if root_named "$selected"; then
      printf 'would refuse to wipe %s: another process still names it\n' "$AGENT_ROOT"
      return 0
    fi
    printf 'would wipe %s\n' "$AGENT_ROOT"
    return 0
  fi
  if [ -n "$targets" ]; then
    initial_targets=$targets
    while read -r pid rest; do
      signal_if_same TERM "$pid" "$rest" && printf 'quit pid %s: %s\n' "$pid" "$rest"
    done <<<"$targets"
    i=0
    while [ "$i" -lt "$WAIT" ]; do
      targets=$(agent_chrome_pids) || exit 1
      [ -n "$targets" ] || break
      /bin/sleep 1
      i=$((i + 1))
    done
    while read -r pid rest; do
      [ -n "$pid" ] || continue
      signal_if_same KILL "$pid" "$rest" && printf 'kill pid %s\n' "$pid"
    done <<<"$initial_targets"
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
  require_mode
  acquire_lock
  check_root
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
  nohup "$CHROME_BIN" "--user-data-dir=$AGENT_ROOT" "--fm-agent-chrome=$(/bin/cat "$AGENT_ROOT/$MARKER")" "--remote-debugging-port=$PORT" \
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
  check_root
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
		<key>FM_AGENT_CHROME_PRODUCTION</key>
		<string>1</string>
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
