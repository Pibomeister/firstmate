#!/usr/bin/env bash
# Shared session-lock harness identity.
#
# ONE owner of the "which verified-harness process holds this home's session
# lock, and does the current process run inside that same session?" decision.
# bin/fm-lock.sh uses it to acquire and inspect state/.lock and its
# state/.lock-session sidecar; bin/fm-claude-stop-autoarm.sh uses it to prove a
# Stop hook fires inside the lock-owning primary session before it may arm or
# rewake. Ancestry ownership requires the recorded anchor instance to match;
# the alternative is the trusted same-session identity described below. Neither
# signal ever fails open: no id, no sidecar, an untrusted id, or a different
# recorded id leaves the ancestry verdict exactly as it was.
#
# Codex adds one shape Claude never has: a shared app-server daemon
# (`codex app-server --listen ... --managed-daemon`, and its
# `app-server daemon` helpers) that parents tool shells for every Codex
# session on the machine, plus a `codex-code-mode-host` execution helper
# that sits between a tool shell and its session process. Neither process
# is the session's model loop, so neither is ever a session process here: the daemon is not harness-liveness
# evidence, never an anchor, and the ancestry walk stops at it rather than
# climbing into whichever session happened to launch it; the host is
# transparent, so the walk climbs through it to the session process above
# it when there is one. A Codex session served only by that daemon has no
# session pid in its ancestry at all; its ownership signal is the trusted
# Codex thread id below, exactly as a Claude session's id carries it when
# its helper chain is recycled.
# This file is sourced by scripts and has no side effects on source.

# Cursor process identity is NOT expressible as a command-name pattern and is
# deliberately not added to the tables below: Cursor's installed names are
# cursor-agent and the far-too-generic legacy alias `agent`, and it runs as a
# bundled node script. bin/fm-cursor-lib.sh is the fleet's single owner of that
# decision, so this file delegates to it rather than widening the name match.
_FM_SESSION_LOCK_LIB_DIR=${BASH_SOURCE[0]%/*}
[ "$_FM_SESSION_LOCK_LIB_DIR" != "${BASH_SOURCE[0]}" ] || _FM_SESSION_LOCK_LIB_DIR=.
# shellcheck source=bin/fm-cursor-lib.sh
. "${_FM_SESSION_LOCK_LIB_DIR:-/}/fm-cursor-lib.sh"
FM_SESSION_PROCESS_READER="${_FM_SESSION_LOCK_LIB_DIR:-/}/fm-session-process.py"
unset _FM_SESSION_LOCK_LIB_DIR

# Known harness command names; extend when a new adapter is verified. omp is
# anchored exactly like pi: its process name is the bare word `omp` (verified,
# omp 18.1.11), and a substring match would claim ompd or comp. muse is
# anchored the same way bin/fm-harness.sh anchors it: the launcher execs a
# version-suffixed `muse-bin-<version>`, so only the bare name or that prefix
# matches, never a substring such as amuse or musescore.
# agy is anchored exactly too: its process name is the bare word `agy`.
# Keep in sync with the case match in _fm_harness_process_matches_raw below.
FM_HARNESS_RE='claude|codex|opencode|grok|kimi|^pi$|^pi-signed$|^omp$|^muse$|^muse-bin-|^agy$'

# The same harnesses as exact executable names. Keep in sync with
# FM_HARNESS_RE. Used only for the stricter path evidence below, where the
# loose regex would also match ordinary firstmate paths such as
# bin/fm-claude-stop-autoarm.sh.
FM_HARNESS_NAMES=(claude codex opencode grok kimi pi-signed pi omp muse agy)

# Print the exact harness name carried by executable path $1 - its own basename
# or any directory component - or return 1.
#
# This exists because Claude Code's native installer names the per-session
# executable by its version (~/.local/share/claude/versions/2.1.220), so the
# basename identifies nothing while the install path still says claude. Matching
# whole path components only is what keeps that widening safe: an ordinary path
# such as bin/fm-claude-stop-autoarm.sh or ~/.claude/hooks/notify.sh has no
# "claude" component and is correctly not a harness process.
fm_harness_path_name() {  # <path>
  local path=$1 name
  [ -n "$path" ] || return 1
  for name in "${FM_HARNESS_NAMES[@]}"; do
    case "/$path/" in
      */"$name"/*) printf '%s' "$name"; return 0 ;;
    esac
  done
  return 1
}

fm_codex_process_class() {
  python3 "$FM_SESSION_PROCESS_READER" class "$1" 2>/dev/null
}

fm_session_process_start() {
  local identity
  # A tagged Windows pid has no kernel start time on this side, so its live
  # Windows identity (pid and executable) stands in as the instance check.
  if fm_win_untag_pid "$1" >/dev/null; then
    identity=$(fm_session_pid_identity "$1") && [ -n "$identity" ] || return 1
    printf '%s\n' "${identity//$'\n'/ }"
    return 0
  fi
  python3 "$FM_SESSION_PROCESS_READER" start "$1" 2>/dev/null
}

# Portable single-pid process introspection.
#
# procps/BSD `ps -o comm=/args=/ppid=` custom-format columns are the primary
# path and cover Linux and macOS. Cygwin's ps, which Git for Windows ships, has
# no -o option at all and exits with "unknown option -- o", so the primary path
# fails outright there and the ancestry walk aborts on its first hop. The
# fallbacks parse Cygwin's fixed columns instead:
#   ps -p PID     PID PPID PGID WINPID TTY UID STIME COMMAND   (executable path)
#   ps -f -p PID  UID PID PPID TTY STIME COMMAND               (full argv)
# A genuinely dead or inaccessible pid still fails both paths, so this widens
# nothing: it only stops a supported platform from failing on ps syntax alone.
# Use Linux /proc directly when ps is the standard system binary (never bypass a
# test-injected fake ps earlier in PATH).
_FM_PS_USE_PROC_PATH=
_FM_PS_USE_PROC_RES=
_fm_ps_use_proc() {
  if [ "$_FM_PS_USE_PROC_PATH" = "$PATH" ] && [ -n "$_FM_PS_USE_PROC_RES" ]; then
    [ "$_FM_PS_USE_PROC_RES" = 1 ]
    return
  fi
  _FM_PS_USE_PROC_PATH=$PATH
  _FM_PS_USE_PROC_RES=0
  [ -r /proc/self/stat ] || return 1
  local _ps_path
  _ps_path=$(command -v ps 2>/dev/null) || return 1
  case "$_ps_path" in
    /bin/ps|/usr/bin/ps) _FM_PS_USE_PROC_RES=1; return 0 ;;
    *) return 1 ;;
  esac
}

fm_ps_comm() {  # <pid> -> executable name or path
  local pid=$1 out=''
  case "$pid" in ''|*[!0-9]*) return 1 ;; esac
  if _fm_ps_use_proc && [ -r "/proc/$pid/comm" ]; then
    IFS= read -r out < "/proc/$pid/comm" 2>/dev/null || true
    if [ -n "$out" ]; then printf '%s' "$out"; return 0; fi
  fi
  out=$(ps -o comm= -p "$pid" 2>/dev/null) && [ -n "$out" ] && { printf '%s' "$out"; return 0; }
  out=$(ps -p "$pid" 2>/dev/null | awk 'NR == 2 { for (i = 8; i <= NF; i++) printf "%s%s", (i > 8 ? " " : ""), $i; exit }')
  [ -n "$out" ] || return 1
  printf '%s' "$out"
}

fm_ps_args() {  # <pid> -> full command line
  local pid=$1 out='' tok=''
  case "$pid" in ''|*[!0-9]*) return 1 ;; esac
  if _fm_ps_use_proc && [ -r "/proc/$pid/cmdline" ]; then
    while IFS= read -r -d '' tok; do
      out="${out:+$out }$tok"
    done < "/proc/$pid/cmdline" 2>/dev/null || true
    [ -n "$tok" ] && out="${out:+$out }$tok"
    if [ -n "$out" ]; then printf '%s' "$out"; return 0; fi
  fi
  out=$(ps -o args= -p "$pid" 2>/dev/null) && [ -n "$out" ] && { printf '%s' "$out"; return 0; }
  out=$(ps -f -p "$pid" 2>/dev/null | awk 'NR == 2 { for (i = 6; i <= NF; i++) printf "%s%s", (i > 6 ? " " : ""), $i; exit }')
  [ -n "$out" ] || return 1
  printf '%s' "$out"
}

fm_ps_ppid() {  # <pid> -> parent pid
  local pid=$1 out stat_line _st _ppid=''
  case "$pid" in ''|*[!0-9]*) return 1 ;; esac
  if _fm_ps_use_proc && [ -r "/proc/$pid/stat" ]; then
    if IFS= read -r stat_line < "/proc/$pid/stat" 2>/dev/null; then
      stat_line=${stat_line##*') '}
      read -r _st _ppid _ <<< "$stat_line"
      case "$_ppid" in
        ''|*[!0-9]*) ;;
        *) printf '%s' "$_ppid"; return 0 ;;
      esac
    fi
  fi
  if out=$(ps -o ppid= -p "$pid" 2>/dev/null); then
    out=${out//[[:space:]]/}
    if [ -n "$out" ]; then printf '%s' "$out"; return 0; fi
  fi
  out=$(ps -f -p "$pid" 2>/dev/null | awk 'NR == 2 { print $3; exit }')
  [ -n "$out" ] || return 1
  printf '%s' "$out"
}

# True when the process described by command name $1 and full argument string $2
# is Codex-shaped, whatever its class. This is the raw shape only: the shared
# daemon and the code-mode host are Codex-shaped but are not session
# processes, which fm_harness_process_matches below owns.
fm_codex_process_shaped() {  # <comm> <args>
  _fm_harness_process_matches_raw "$1" "$2" || return 1
  [ "$FM_HARNESS_IS_CODEX" -eq 1 ]
}

# True when pid $1 is a live Codex app-server daemon process.
fm_codex_pid_is_daemon() {  # <pid>
  local pid=$1 comm args
  comm=$(ps -o comm= -p "$1" 2>/dev/null) || return 1
  args=$(ps -o args= -p "$1" 2>/dev/null)
  fm_codex_process_shaped "$comm" "$args" || return 1
  [ "$(fm_codex_process_class "$pid")" = daemon ]
}

fm_codex_pid_bound_to_id() {
  [ -n "$2" ] || return 1
  kill -0 "$1" 2>/dev/null || return 1
  python3 "$FM_SESSION_PROCESS_READER" bound "$1" "$2" 2>/dev/null
}

FM_CODEX_IDENTITY_OWNER_PID=
fm_codex_session_identity_live() {
  FM_CODEX_IDENTITY_OWNER_PID=$(python3 "$FM_SESSION_PROCESS_READER" scan "$1" 2>/dev/null)
  [ -n "$FM_CODEX_IDENTITY_OWNER_PID" ]
}

# True when the process described by command name $1 and full argument string $2
# is a verified harness session process. Sets FM_HARNESS_IS_CLAUDE and
# FM_HARNESS_IS_CODEX for the ancestry walk. A Codex-shaped process whose
# class is daemon or host (fm_codex_process_class) never matches: neither
# process is a session, so neither can anchor a lock, satisfy liveness, or
# own a lock by ancestry.
#
# Evidence, in order:
#   1. the basename of the reported command name, against FM_HARNESS_RE.
#   2. an exact harness component in that command path or in argv[0]. Both are
#      needed because the two platforms report different things: macOS reports
#      argv[0] in `ps -o comm=`, while procps on Linux reports the kernel exec
#      name and ignores argv[0] entirely, so a version-named Claude Code binary
#      is identified by its install path on macOS and by argv[0] on Linux.
#   3. a bare interpreter (node, python) running a harness script path.
#   4. Cursor's own structural identity, owned by bin/fm-cursor-lib.sh.
FM_HARNESS_IS_CLAUDE=0
FM_HARNESS_IS_CODEX=0
fm_harness_process_matches() {  # <comm> <args> [pid]
  _fm_harness_process_matches_raw "$1" "$2" || return 1
  if [ "$FM_HARNESS_IS_CODEX" -eq 1 ]; then
    case "$(fm_codex_process_class "${3:-}")" in
      daemon|host|'') return 1 ;;
    esac
  fi
  return 0
}

_fm_harness_process_matches_raw() {  # <comm> <args>
  local comm=$1 args=$2 base argv0 name
  FM_HARNESS_IS_CLAUDE=0
  FM_HARNESS_IS_CODEX=0
  base=${comm%/}
  base=${base##*/}
  case "$base" in
    *claude*|*codex*|*opencode*|*grok*|*kimi*|pi|pi-signed|omp|muse|muse-bin-*|agy)
      case "$base" in
        *claude*) FM_HARNESS_IS_CLAUDE=1 ;;
        *codex*) FM_HARNESS_IS_CODEX=1 ;;
      esac
      return 0
      ;;
  esac
  argv0=${args%% *}
  if name=$(fm_harness_path_name "$comm") || name=$(fm_harness_path_name "$argv0"); then
    case "$name" in
      claude) FM_HARNESS_IS_CLAUDE=1 ;;
      codex) FM_HARNESS_IS_CODEX=1 ;;
    esac
    return 0
  fi
  # Bare interpreter (e.g. node): match the harness name in its script path.
  case "$comm" in
    *node*|*python*)
      if printf '%s' "$args" | grep -qE "$FM_HARNESS_RE"; then
        case "$args" in
          *claude*) FM_HARNESS_IS_CLAUDE=1 ;;
          *codex*) FM_HARNESS_IS_CODEX=1 ;;
        esac
        return 0
      fi
      ;;
  esac
  # Cursor: its own owner decides, from Cursor's name or versioned install tree
  # in the command path or argv[0]. Without this a Cursor primary can never
  # locate its own harness in the ancestry, so every session start refuses the
  # fleet lock as read-only and the park can never arm.
  fm_cursor_process_matches "$comm" "$args" "$argv0" && return 0
  return 1
}

# --- Windows process-boundary bridge -----------------------------------------
#
# On Cygwin (Git for Windows) the harness is a native Windows process, and the
# parent link from a shell it spawns does NOT cross the Cygwin boundary: Cygwin
# reports that shell's PPID as 1. So no amount of walking ppid can ever reach the
# harness, and the contiguous-run model below cannot be satisfied by the Cygwin
# process table alone. The Windows process table does hold the real parent chain,
# and `ps -W` lists Windows processes keyed by WINPID, so identity is recovered
# from there instead.
#
# Windows pids live in a DIFFERENT namespace from Cygwin pids: `kill -0` on a
# Windows pid reports "No such process" even while that process is running, and a
# Windows pid can collide with an unrelated live Cygwin pid. A bare number is
# therefore ambiguous and unsafe to store. Every pid resolved through this bridge
# is tagged, which makes the namespace explicit for readers and makes the value
# non-numeric so that any consumer treating it as a Cygwin pid - including a
# future `kill` - refuses it instead of acting on the wrong process.
FM_WIN_PID_PREFIX='win:'

# True on a Cygwin-family userspace, where the boundary above applies.
fm_win_boundary_applies() {
  case "$(uname -s 2>/dev/null)" in
    CYGWIN*|MINGW*|MSYS*) return 0 ;;
  esac
  return 1
}

# Strip the namespace tag from $1, or return 1 when $1 is not a tagged pid.
# The tag is only meaningful where the boundary applies; anywhere else it is
# rejected exactly like any other non-numeric lock value.
fm_win_untag_pid() {  # <pid>
  local winpid
  case "$1" in
    "$FM_WIN_PID_PREFIX"*) winpid=${1#"$FM_WIN_PID_PREFIX"} ;;
    *) return 1 ;;
  esac
  case "$winpid" in
    ''|*[!0-9]*) return 1 ;;
  esac
  fm_win_boundary_applies || return 1
  printf '%s' "$winpid"
}

# True when $1 is a well-formed session-lock identity: a local pid, or a tagged
# Windows pid. Every reader of state/.lock decides "is this value usable at all"
# through this one predicate, because the readers are spread across several
# scripts and a private numeric test in any one of them silently rejects a valid
# holder - which reads as "startup never completed" and repeats the whole
# sequence on every clear or compact.
fm_session_pid_valid() {  # <value>
  fm_win_untag_pid "$1" >/dev/null && return 0
  case "$1" in
    ''|*[!0-9]*) return 1 ;;
  esac
  return 0
}

# Windows command paths are backslash-separated and .exe-suffixed, neither of
# which the path-component matcher above understands. Normalizing here is what
# keeps that matcher's whole-component safety intact: without it the harness
# regex would fall back to matching the entire unsplit path, so an unrelated
# C:\claude-notes\tool.exe would read as a harness process.
fm_win_normalize_command() {  # <windows path>
  local path=${1//\\//}
  printf '%s' "${path%.exe}"
}

# Print the normalized executable path of live Windows process $1, or return 1.
# Presence in `ps -W` is also this bridge's liveness test, because kill -0 cannot
# answer that question across the namespace boundary.
fm_win_command() {  # <winpid>
  local winpid=$1 table out
  case "$winpid" in
    ''|*[!0-9]*) return 2 ;;
  esac
  # Return 1 only when a readable table proves the pid absent, and 2 when the
  # table itself could not be read, so a caller can tell gone from unknown.
  table=$(ps -W 2>/dev/null) || return 2
  case "$table" in
    *WINPID*) ;;
    *) return 2 ;;
  esac
  out=$(printf '%s\n' "$table" | awk -v w="$winpid" '$4 == w { for (i = 8; i <= NF; i++) printf "%s%s", (i > 8 ? " " : ""), $i; exit }')
  [ -n "$out" ] || return 1
  fm_win_normalize_command "$out"
}

# Environment variables through which a verified harness publishes the pid of
# its own session process. Extend only with a variable confirmed to name the
# session-long harness process on Windows, because the identity check below is
# only as narrow as this table.
#
# Walking the real Windows parent chain is deliberately NOT the fallback here.
# Two properties of this platform make it unusable for identity:
#   - MSYS emulates exec by spawning a fresh Windows process and exiting the old
#     one, so intermediate shells vanish constantly and a child's recorded parent
#     is routinely a pid that no longer exists. The chain simply breaks.
#   - Windows never reparents an orphan, so that dangling parent id stays on the
#     child and Windows is free to reissue it. Following it can therefore land on
#     an unrelated live process and bind a home's session lock to it, which is
#     the wrong-process-binding failure this file exists to prevent.
# A harness that publishes nothing is reported as unresolved instead, which
# leaves the session read-only exactly as before - the safe direction.
#
# CLAUDE_PID is inherited by every process a Claude pane starts, so it is taken
# only together with the CLAUDE_CODE_SESSION_ID Claude publishes beside it. That
# id is then trusted and recorded beside the lock, and a /clear re-key under the
# same pid refreshes it as on POSIX. A non-Claude primary hand-started from a
# Claude pane inherits both values and still resolves as that Claude session; no
# environment signal tells the two apart there.
FM_WIN_HARNESS_PID_VARS=(CLAUDE_PID)

# Print this session's harness as one tagged Windows pid, or return 1.
#
# The published pid is a claim, not evidence, so it is never trusted on its own:
# it is confirmed against the Windows process table, and accepted only when that
# pid is still live AND its executable independently identifies a verified
# harness by the same rules every other platform uses. A value that is absent,
# malformed, stale, or naming a non-harness process is discarded rather than
# used, so a wrong or recycled pid fails closed instead of binding the lock.
fm_win_harness_ancestry_pids() {
  local var winpid comm
  for var in "${FM_WIN_HARNESS_PID_VARS[@]}"; do
    winpid=${!var:-}
    case "$winpid" in
      ''|*[!0-9]*) continue ;;
    esac
    if [ "$var" = CLAUDE_PID ]; then
      case "${CLAUDE_CODE_SESSION_ID:-}" in ''|*$'\n'*|*$'\r'*) continue ;; esac
    fi
    comm=$(fm_win_command "$winpid") || continue
    fm_harness_process_matches "$comm" "$comm" || continue
    printf '%s%s\n' "$FM_WIN_PID_PREFIX" "$winpid"
    return 0
  done
  return 1
}

# Walk the current process ancestry (up to 16 hops) and print this session's
# contiguous verified-harness ancestry, innermost pid first.
#
# The walk climbs freely until the first harness match, because the caller is
# normally an ordinary shell several levels below its session. After that first
# match it stops at the first non-harness ancestor, so it can never cross a gap
# into an unrelated harness further up the real process tree - for example the
# live session that launched a test as its own subprocess.
#
# For every harness except Claude the innermost match is the session, which is
# where e.g. Pi's shared signed-wrapper ancestry actually holds the lock: a
# "pi-signed" launcher can be the direct parent of the inner "pi" engine pid that
# owns the lock, and the wrapper pid above it is not that owner. Claude Code
# instead runs hooks several levels below the session inside its own nested
# worker chain (hook shell -> claude bg-spare -> claude bg-pty-host -> claude ->
# claude), with no non-harness process between them. Which pid in that run is the
# session cannot be read off the ancestry at all, so the whole contiguous run is
# reported and the callers below decide what they need from it.
fm_harness_ancestry_pids() {
  local pid=$$ extending=0 printed=0
  for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16; do
    comm=$(fm_ps_comm "$pid") || break
    args=$(fm_ps_args "$pid")
    # The shared Codex app-server daemon parents tool shells for sessions
    # other than the one that launched it, so the walk stops at it: no
    # process above it can be this session's process. The code-mode host
    # needs no special case here - it never matches as a session process,
    # so the walk climbs through it to the session process above it.
    if fm_codex_process_shaped "$comm" "$args" \
      && [ "$(fm_codex_process_class "$pid")" = daemon ]; then
      break
    fi
    if fm_harness_process_matches "$comm" "$args" "$pid"; then
      printf '%s\n' "$pid"
      printed=1
      [ "$FM_HARNESS_IS_CLAUDE" -eq 1 ] || break
      extending=1
    elif [ "$extending" -eq 1 ]; then
      break
    fi
    pid=$(fm_ps_ppid "$pid")
    # Examine the top of the chain before stopping. Inside a PID namespace the
    # harness itself is pid 1, so stopping as soon as the next pid is 1 hides the
    # very process this walk exists to find. A host's real pid 1 (init, systemd,
    # launchd) is not harness-shaped, so fm_harness_process_matches rejects it.
    case "$pid" in '' | *[!0-9]*) break ;; esac
    [ "$pid" -ge 1 ] || break
  done
  # A harness living in the same process table is always preferred, so an
  # ordinary POSIX ancestry keeps resolving to plain pids and nothing about the
  # existing platforms changes. The Windows bridge is consulted only after that
  # walk finds nothing, which on Cygwin is what the severed parent link
  # guarantees it will do.
  if [ "$printed" -eq 0 ] && fm_win_boundary_applies; then
    fm_win_harness_ancestry_pids && return 0
  fi
  [ "$printed" -eq 1 ]
}

# Print the outermost pid of this session's contiguous harness run for callers
# that need that ancestry identity. This is not necessarily the pid written to
# the session lock: fm_session_lock_anchor_pid owns that choice and uses a
# trusted Claude session's model-loop pid instead. Every non-Claude harness
# reports a single pid, so this remains its innermost match unchanged.
fm_harness_ancestry_pid() {
  local pids
  pids=$(fm_harness_ancestry_pids) || return 1
  _fm_harness_outermost_pid "$pids"
}

# Print the last (outermost) pid of ancestry list $1, or return 1 when empty.
_fm_harness_outermost_pid() {  # <ancestry-pids>
  local pid outermost=''
  while IFS= read -r pid; do
    [ -n "$pid" ] && outermost=$pid
  done <<EOF
$1
EOF
  [ -n "$outermost" ] || return 1
  printf '%s\n' "$outermost"
}

# True when pid $1 is one of the lines of ancestry list $2.
fm_harness_pid_listed() {  # <pid> <ancestry-pids>
  local pid
  while IFS= read -r pid; do
    [ "$pid" = "$1" ] && return 0
  done <<EOF
$2
EOF
  return 1
}

# True if $1 is a live process that looks like a verified harness.
# A tagged Windows pid is answered from the Windows process table, because
# kill -0 cannot see across that boundary and would report a live harness as
# dead - which would hand a running session's home to a second one.
fm_harness_pid_alive() {
  local pid=$1 comm args winpid
  if winpid=$(fm_win_untag_pid "$pid"); then
    comm=$(fm_win_command "$winpid") || return 1
    fm_harness_process_matches "$comm" "$comm"
    return
  fi
  kill -0 "$pid" 2>/dev/null || return 1
  comm=$(fm_ps_comm "$pid") || return 1
  args=$(fm_ps_args "$pid")
  fm_harness_process_matches "$comm" "$args" "$pid"
}

# Liveness and identity of a session-lock pid for readers outside this file:
# the supervision host's main-session key and the Claude auto-arm. A tagged
# Windows pid is answered from the Windows process table, as above; any other
# value goes to the generic fm_pid_alive and fm_pid_identity in
# bin/fm-wake-lib.sh, which those readers already have sourced.
fm_session_pid_alive() {  # <value>
  local winpid
  if winpid=$(fm_win_untag_pid "$1"); then
    fm_win_command "$winpid" >/dev/null
    return
  fi
  fm_pid_alive "$1"
}

# A tagged pid's identity is its Windows pid and executable path rather than a
# start time. Every reader pairs it with the session sidecar id, which a new
# session always changes, so a reused Windows pid still reads as a different
# session.
fm_session_pid_identity() {  # <value>
  local winpid comm
  if winpid=$(fm_win_untag_pid "$1"); then
    comm=$(fm_win_command "$winpid") || return 1
    printf 'win-pid=%s command=%s\n' "$winpid" "$comm"
    return 0
  fi
  fm_pid_identity "$1"
}

# --- trusted same-session identity -------------------------------------------
# Claude Code hands every hook and tool shell CLAUDE_CODE_SESSION_ID (the
# session's conversation id) and CLAUDE_PID (the pid of the process running the
# model loop). A background session runs that model loop in a transient helper
# bridged to its front-end by a shared daemon, and when that bridge is recycled
# the contiguous claude-named ancestry from a hook to the recorded lock owner
# breaks while the owner pid stays alive, so ancestry alone reads the session's
# own lock as another live session's. The id is the one identity that survives
# the recycling, so it is accepted as a second ownership signal - but only from
# an environment proven to belong to the current Claude run.
#
# Trust gate: CLAUDE_PID must be a Claude-shaped member of this process's
# contiguous harness ancestry. An id merely retained in a helper environment
# fails that membership and is ignored: a hand-started Pi or codex primary under
# a Claude pane still carries the pane's CLAUDE_CODE_SESSION_ID and CLAUDE_PID,
# and must never own a lock with them. On Windows the ancestry is that tagged
# CLAUDE_PID itself, so this membership is no secondary check there; the
# FM_WIN_HARNESS_PID_VARS comment owns that limitation. Ids are read from the
# environment only, never from ps argv, where prompts and briefs are visible.
#
# A --fork-session successor mints a new id, so it stays a foreign live owner
# until the pre-fork process exits; that is the safe direction and a documented
# non-goal. Two genuinely different live sessions sharing one id is not a
# supported state (Claude refuses to resume a running session under its id).

# Print the Claude session id this process may own with, or return 1. $1 is the
# ancestry list an earlier walk already produced, so a caller that walked once
# need not walk again.
fm_session_lock_trusted_claude_session_id() {  # [<ancestry-pids>]
  local id=${CLAUDE_CODE_SESSION_ID:-} claude_pid=${CLAUDE_PID:-} pids=${1:-} pid comm args
  [ -n "$id" ] || return 1
  case "$id" in *$'\n'*|*$'\r'*) return 1 ;; esac
  case "$claude_pid" in ''|*[!0-9]*) return 1 ;; esac
  if [ -z "$pids" ]; then
    pids=$(fm_harness_ancestry_pids) || return 1
  fi
  while IFS= read -r pid; do
    # On Windows the ancestry is the tagged pid the bridge already confirmed
    # from CLAUDE_PID and this same id, so it is matched in that form.
    case "$pid" in
      "$claude_pid")
        comm=$(ps -o comm= -p "$pid" 2>/dev/null) || return 1
        args=$(ps -o args= -p "$pid" 2>/dev/null)
        fm_harness_process_matches "$comm" "$args" "$pid" || return 1
        ;;
      "$FM_WIN_PID_PREFIX$claude_pid")
        fm_harness_pid_alive "$pid" || return 1
        ;;
      *) continue ;;
    esac
    [ "$FM_HARNESS_IS_CLAUDE" -eq 1 ] || return 1
    printf '%s\n' "$id"
    return 0
  done <<EOF
$pids
EOF
  return 1
}

# --- trusted Codex thread identity -------------------------------------------
# Codex hands every tool shell CODEX_THREAD_ID and CODEX_SESSION_ID, both
# naming the session's thread (verified live with codex-cli 0.163.0: a tool
# shell reported both, equal, with the session's native Codex process as its
# parent). Codex publishes no pid companion like CLAUDE_PID, so the trust
# gate is the ancestry itself: the id is trusted only when the innermost
# harness-shaped process above this one is Codex-shaped - a session TUI, the
# code-mode host, or the shared app-server daemon, each of which parents
# only its own sessions' tool shells, and Codex rewrites the id for every
# tool call its sessions make. A different harness nearer than any Codex
# process - a hand-started Pi or Claude primary inside a Codex tool shell,
# still carrying the retained id - fails the gate, as does a session that
# publishes only one of the two ids or a disagreeing pair. Ids are read
# from the environment only, never from ps argv, where prompts and briefs
# are visible.

# Print the Codex thread id this process may own with, or return 1. Only
# the documented pair counts: both CODEX_THREAD_ID and CODEX_SESSION_ID
# present and equal (the shape Codex actually publishes to tool shells).
# Either variable alone, or a disagreeing pair, proves nothing.
fm_session_lock_trusted_codex_session_id() {
  local thread=${CODEX_THREAD_ID:-} session=${CODEX_SESSION_ID:-} id pid comm args
  [ -n "$thread" ] && [ -n "$session" ] && [ "$thread" = "$session" ] || return 1
  id=$thread
  case "$id" in *$'\n'*|*$'\r'*) return 1 ;; esac
  pid=$$
  for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16; do
    comm=$(ps -o comm= -p "$pid" 2>/dev/null) || return 1
    args=$(ps -o args= -p "$pid" 2>/dev/null)
    if fm_codex_process_shaped "$comm" "$args"; then
      printf '%s\n' "$id"
      return 0
    fi
    if fm_harness_process_matches "$comm" "$args" "$pid"; then
      return 1
    fi
    pid=$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ')
    case "$pid" in '' | *[!0-9]*) return 1 ;; esac
    [ "$pid" -ge 1 ] || return 1
  done
  return 1
}

# Print the session id this process may own with, or return 1: the trusted
# Claude id when this is a Claude session, else the trusted Codex thread id
# when this is a Codex session. $1 is the ancestry list an earlier walk
# already produced for the Claude gate; the Codex gate walks on its own
# because a daemon-served session has no ancestry pid to reuse.
fm_session_lock_trusted_session_id() {  # [<ancestry-pids>]
  fm_session_lock_trusted_claude_session_id "${1:-}" && return 0
  fm_session_lock_trusted_codex_session_id
}

# Print the session id recorded beside the lock in state dir $1, or return 1.
# bin/fm-lock.sh is the only writer of state/.lock-session; a missing,
# symlinked, unreadable, or empty sidecar, or one whose first line contains a
# newline or carriage return, is simply no recorded id.
fm_session_lock_recorded_session_id() {  # <state>
  local state=$1 recorded
  [ -f "$state/.lock-session" ] && [ ! -L "$state/.lock-session" ] || return 1
  recorded=$(head -n 1 "$state/.lock-session" 2>/dev/null) || return 1
  [ -n "$recorded" ] || return 1
  case "$recorded" in *$'\n'*|*$'\r'*) return 1 ;; esac
  printf '%s\n' "$recorded"
}

fm_session_lock_anchor_instance_matches() {
  local state=$1 pid recorded current
  pid=$(cat "$state/.lock" 2>/dev/null) || return 1
  recorded=$(sed -n 's/^anchor_start=//p' "$state/.lock-session" 2>/dev/null)
  [ -n "$recorded" ] || return 0
  [ "$(sed -n 's/^anchor_pid=//p' "$state/.lock-session")" = "$pid" ] || return 1
  current=$(fm_session_process_start "$pid") || return 1
  [ "$current" = "$recorded" ]
}

# Output globals describing how fm_session_lock_recorded_owner_live proved
# ownership (empty when not live):
#   FM_SESSION_LOCK_OWNER_PROOF         anchor|codex_daemon|codex_process_scan|win_pid
#   FM_SESSION_LOCK_CODEX_THREAD_STATUS active|idle|systemError|notLoaded (when daemon queried)
# shellcheck disable=SC2034 # Output globals, read by watchdog and lock callers.
FM_SESSION_LOCK_OWNER_PROOF=
# shellcheck disable=SC2034 # Output globals, read by watchdog and lock callers.
FM_SESSION_LOCK_CODEX_THREAD_STATUS=

fm_session_lock_endpoint_gone() {
  local state=$1 backend terminal worktree proof
  [ -f "$state/.lock-session" ] && [ ! -L "$state/.lock-session" ] || return 1
  backend=$(sed -n 's/^backend=//p' "$state/.lock-session" 2>/dev/null)
  [ "$backend" = orca ] || return 1
  terminal=$(sed -n 's/^terminal=//p' "$state/.lock-session" 2>/dev/null)
  worktree=$(sed -n 's/^worktree=//p' "$state/.lock-session" 2>/dev/null)
  case "$terminal" in ''|unknown|-*|*[!A-Za-z0-9_.:%-]*) return 1 ;; esac
  case "$worktree" in ''|*$'\n'*|*$'\r'*) return 1 ;; esac
  proof=$(
    if ! command -v fm_backend_orca_endpoint_absence_proof >/dev/null 2>&1; then
      # shellcheck source=/dev/null # Backend checked as its own canonical root.
      . "${FM_SESSION_PROCESS_READER%/*}/backends/orca.sh"
    fi
    fm_backend_orca_endpoint_absence_proof "$terminal" "$worktree" "$state/.lock-session"
  ) || return 1
  [ "${proof%%$'\t'*}" = gone ]
}

# Query the recorded Codex app-server daemon for thread status of <id>
# (defaults to the recorded session id in <state>/.lock-session).
# Prints active|idle|systemError|notLoaded and returns 0 when the recorded
# daemon instance answers authoritatively; returns 1 otherwise.
fm_session_lock_codex_thread_status() {  # <state> [<session-id>]
  local state=$1 id=${2:-} pid recorded status
  [ -f "$state/.lock-session" ] && [ ! -L "$state/.lock-session" ] || return 1
  [ -n "$id" ] || id=$(fm_session_lock_recorded_session_id "$state") || return 1
  pid=$(sed -n 's/^codex_daemon_pid=//p' "$state/.lock-session" 2>/dev/null)
  recorded=$(sed -n 's/^codex_daemon_start=//p' "$state/.lock-session" 2>/dev/null)
  case "$pid" in ''|0|1|*[!0-9]*) return 1 ;; esac
  case "$recorded" in ''|*$'\n'*|*$'\r'*) return 1 ;; esac
  status=$(python3 "$FM_SESSION_PROCESS_READER" thread "$pid" "$id" "$recorded" 2>/dev/null) || return 1
  case "$status" in
    active|idle|systemError|notLoaded)
      printf '%s\n' "$status"
      return 0
      ;;
  esac
  return 1
}

fm_session_lock_codex_thread_state() {
  local state=$1 id=$2 pid status
  # shellcheck disable=SC2034 # Output global, read by watchdog and lock callers.
  FM_SESSION_LOCK_CODEX_THREAD_STATUS=
  status=$(fm_session_lock_codex_thread_status "$state" "$id") || return 2
  # shellcheck disable=SC2034 # Output global, read by watchdog and lock callers.
  FM_SESSION_LOCK_CODEX_THREAD_STATUS=$status
  pid=$(sed -n 's/^codex_daemon_pid=//p' "$state/.lock-session" 2>/dev/null)
  case "$status" in
    idle|systemError)
      fm_session_lock_endpoint_gone "$state" && return 1
      FM_CODEX_IDENTITY_OWNER_PID=$pid
      FM_SESSION_LOCK_OWNER_HARNESS=codex
      # shellcheck disable=SC2034 # Output global, read by watchdog and lock callers.
      FM_SESSION_LOCK_OWNER_PROOF=codex_daemon
      return 0
      ;;
    active)
      FM_CODEX_IDENTITY_OWNER_PID=$pid
      FM_SESSION_LOCK_OWNER_HARNESS=codex
      # shellcheck disable=SC2034 # Output global, read by watchdog and lock callers.
      FM_SESSION_LOCK_OWNER_PROOF=codex_daemon
      return 0
      ;;
    notLoaded) return 1 ;;
  esac
  return 2
}

fm_session_lock_codex_daemon_pid() {
  local pid=$$ comm args
  fm_session_lock_trusted_codex_session_id >/dev/null || return 1
  for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16; do
    fm_codex_pid_is_daemon "$pid" && { printf '%s\n' "$pid"; return 0; }
    comm=$(ps -o comm= -p "$pid" 2>/dev/null) || return 1
    args=$(ps -o args= -p "$pid" 2>/dev/null)
    fm_harness_process_matches "$comm" "$args" "$pid" && return 1
    pid=$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ')
    case "$pid" in ''|0|1|*[!0-9]*) return 1 ;; esac
  done
  return 1
}

# Owner lifetime is separate from this caller's right to mutate. A matching
# anchor instance that is a live harness is sufficient. Otherwise, a recorded
# session id uses the daemon's thread/read status: active retains ownership;
# notLoaded releases it; idle or systemError releases it only after the
# recorded Orca endpoint passes fm_backend_orca_endpoint_absence_proof
# (terminal absent, readable process sweep clean, recorded-worktree scan clean).
# Missing endpoint metadata or inconclusive absence proof retains those idle
# or errored threads. The daemon's recorded pid/start select a server instance;
# daemon uptime itself is never session-lifetime evidence.
# If the query is unavailable, use a fresh identity-bound process scan instead.
# bin/fm-session-process.py reads real argv and separate environment fields:
# only codex's leading resume <id> pair or both matching CODEX identity
# variables bind a process, never prompt text in flattened ps output.
fm_session_lock_recorded_owner_live() {
  local state=$1 lock_pid recorded verdict
  FM_SESSION_LOCK_OWNER_HARNESS=
  FM_CODEX_IDENTITY_OWNER_PID=
  # shellcheck disable=SC2034 # Output globals, read by watchdog and lock callers.
  FM_SESSION_LOCK_OWNER_PROOF=
  # shellcheck disable=SC2034 # Output globals, read by watchdog and lock callers.
  FM_SESSION_LOCK_CODEX_THREAD_STATUS=
  lock_pid=$(cat "$state/.lock" 2>/dev/null || true)
  case "$lock_pid" in
    # A tagged Windows holder is outside this process table: it owns the lock
    # while the Windows process table still shows it as a verified harness.
    win:*)
      fm_session_pid_valid "$lock_pid" || return 1
      fm_harness_pid_alive "$lock_pid" || return 1
      # shellcheck disable=SC2034 # Output global, read by watchdog and lock callers.
      FM_SESSION_LOCK_OWNER_PROOF=win_pid
      return 0
      ;;
    ''|*[!0-9]*) return 1 ;;
  esac
  if fm_session_lock_anchor_instance_matches "$state" && fm_harness_pid_alive "$lock_pid"; then
    FM_CODEX_IDENTITY_OWNER_PID=$lock_pid
    [ "$FM_HARNESS_IS_CODEX" -ne 1 ] || FM_SESSION_LOCK_OWNER_HARNESS=codex
    # shellcheck disable=SC2034 # Output global, read by watchdog and lock callers.
    FM_SESSION_LOCK_OWNER_PROOF=anchor
    return 0
  fi
  recorded=$(fm_session_lock_recorded_session_id "$state") || return 1
  verdict=0
  fm_session_lock_codex_thread_state "$state" "$recorded" || verdict=$?
  case "$verdict" in
    0) return 0 ;;
    1) return 1 ;;
  esac
  fm_codex_session_identity_live "$recorded" || return 1
  FM_SESSION_LOCK_OWNER_HARNESS=codex
  # shellcheck disable=SC2034 # Output global, read by watchdog and lock callers.
  FM_SESSION_LOCK_OWNER_PROOF=codex_process_scan
}

# A verified recorded session id supplies a stable key across helper
# re-anchors for engine conversations, the error latch, and pinned claims.
# Legacy records retain the pid/process-identity/sidecar checksum key.
# An unavailable owner verdict or legacy process identity returns no key,
# so consumers cannot reuse old state.
# The legacy path needs fm_pid_identity from bin/fm-wake-lib.sh sourced first
# (fm_session_pid_identity answers a tagged Windows pid itself).
fm_session_lock_owner_key() {
  local state=$1 pid identity recorded anchor_start
  pid=$(sed -n '1p' "$state/.lock" 2>/dev/null)
  recorded=$(fm_session_lock_recorded_session_id "$state") || recorded=
  anchor_start=$(sed -n 's/^anchor_start=//p' "$state/.lock-session" 2>/dev/null)
  if [ -n "$recorded" ] && [ -n "$anchor_start" ]; then
    fm_session_lock_recorded_owner_live "$state" || return 1
    printf 'session:%s\n' "$recorded"
    return 0
  fi
  fm_session_lock_anchor_instance_matches "$state" || return 1
  identity=$(fm_session_pid_identity "$pid" 2>/dev/null) && [ -n "$identity" ] || return 1
  printf '%s:%s:%s\n' "$pid" "$(printf '%s\n' "$identity" | cksum | awk '{ print $1 }')" \
    "$(sed -n '1p' "$state/.lock-session" 2>/dev/null | cksum | awk '{ print $1 }')"
}

# True when the lock in state dir $1 was recorded by this same session:
# the trusted id (Claude session id or Codex thread id) equals the id
# recorded beside the lock. No trusted id, no sidecar, or a different
# recorded id is false.
fm_session_lock_same_session() {  # <state> [<ancestry-pids>]
  local state=$1 trusted recorded
  trusted=$(fm_session_lock_trusted_session_id "${2:-}") || return 1
  recorded=$(fm_session_lock_recorded_session_id "$state") || return 1
  [ "$recorded" = "$trusted" ]
}

# Print the pid bin/fm-lock.sh records on lock line 1 for this session. For a
# Claude session with a trusted id that is CLAUDE_PID, the model-loop process:
# never the shared transient daemon and never a front-end that outlives the
# session, so "recorded pid dead" keeps meaning "session gone" instead of
# wedging a home behind a live daemon whose session died. A replaced background
# helper leaves a dead pid that its own session's next hook reclaims, because
# the sidecar still names that session. Every other session with a session
# process in its ancestry records the outermost pid of its contiguous run,
# exactly as before - for a Codex TUI that is the TUI process itself, reached
# directly or through its code-mode host, never the shared app-server daemon
# above it. A Codex session served only by that daemon has no session pid in
# its ancestry: line 1 then records the acquiring process and carries no
# liveness meaning at all, because the trusted thread id in the sidecar is
# that session's ownership proof (fm_session_lock_owned_by_self).
# A trusted Windows session's run is its tagged CLAUDE_PID alone, so it
# records that tagged pid.
fm_session_lock_anchor_pid() {  # [<ancestry-pids>]
  local pids
  if [ "$#" -gt 0 ]; then
    pids=$1
  else
    pids=$(fm_harness_ancestry_pids) || pids=''
  fi
  if [ -n "$pids" ]; then
    if fm_session_lock_trusted_claude_session_id "$pids" >/dev/null \
      && fm_harness_pid_listed "$CLAUDE_PID" "$pids"; then
      printf '%s\n' "$CLAUDE_PID"
      return 0
    fi
    _fm_harness_outermost_pid "$pids"
    return 0
  fi
  if fm_session_lock_trusted_codex_session_id >/dev/null; then
    printf '%s\n' "$$"
    return 0
  fi
  return 1
}

# True when state dir $1 holds this session's lock. Ancestry membership accepts
# any pid in the contiguous harness run, because Claude's owner can sit at
# different depths, but also requires a matching recorded anchor instance.
# Otherwise the trusted id must match the sidecar. Claude additionally requires
# a matching live harness anchor; Codex accepts its trusted matching thread id
# even after the acquiring process exits, and fm-lock.sh re-anchors on the next
# acquisition. The shared Codex daemon supplies no ancestry ownership proof.
# A missing or malformed lock, or a foreign owner proven by neither path,
# grants no ownership.
fm_session_lock_owned_by_self() {
  local state=$1 lock_pid pids
  lock_pid=$(cat "$state/.lock" 2>/dev/null || true)
  fm_session_pid_valid "$lock_pid" || return 1
  pids=$(fm_harness_ancestry_pids) || pids=''
  if [ -n "$pids" ] && fm_harness_pid_listed "$lock_pid" "$pids" \
    && fm_session_lock_anchor_instance_matches "$state"; then
    return 0
  fi
  fm_session_lock_same_session "$state" "$pids" || return 1
  if fm_session_lock_anchor_instance_matches "$state" && fm_harness_pid_alive "$lock_pid"; then
    return 0
  fi
  fm_session_lock_trusted_codex_session_id >/dev/null
}

# The machine watchdog as a handoff actor, for a primary it found stopped at
# a usage limit (bin/fm-watchdog.sh "supervisor failover"). It is neither the
# lock owner nor a watcher descendant, so it proves three things instead:
#   - FM_CAPTAIN_WATCHDOG_FAILOVER=1 and FM_CAPTAIN_WATCHDOG_LOCK_PID name the
#     lock holder the watchdog observed, and state/.lock still names exactly
#     that live owner. A handoff that finished since the observation changed
#     the holder, so the fresh primary is never replaced.
#   - this process descends from a live `bash <watchdog-path> run|once`
#     process, compared on physical paths, so the flag alone grants nothing.
# A process whose ancestor command line cannot be read, or whose script path
# is relative or holds whitespace, is not authorized.
fm_session_lock_watchdog_actor_authorized() {  # <state> <watchdog-path>
  local state=$1 want=$2 observed lock_pid pid cmd shell script verb dir
  [ "${FM_CAPTAIN_WATCHDOG_FAILOVER:-}" = 1 ] || return 1
  observed=${FM_CAPTAIN_WATCHDOG_LOCK_PID:-}
  case "$observed" in ''|*[!0-9]*) return 1 ;; esac
  lock_pid=$(cat "$state/.lock" 2>/dev/null || true)
  [ "$lock_pid" = "$observed" ] || return 1
  fm_session_lock_recorded_owner_live "$state" || return 1
  dir=$(cd -P -- "$(dirname -- "$want")" 2>/dev/null && pwd -P) || return 1
  want="$dir/$(basename -- "$want")"
  pid=$$
  for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16; do
    pid=$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ')
    case "$pid" in ''|*[!0-9]*) return 1 ;; esac
    [ "$pid" -gt 1 ] || return 1
    cmd=$(ps -o command= -p "$pid" 2>/dev/null) || return 1
    read -r shell script verb _ <<< "$cmd"
    case "$shell" in bash|/*/bash) ;; *) continue ;; esac
    case "$verb" in run|once) ;; *) continue ;; esac
    case "$script" in /*) ;; *) continue ;; esac
    dir=$(cd -P -- "$(dirname -- "$script")" 2>/dev/null && pwd -P) || continue
    [ "$dir/$(basename -- "$script")" = "$want" ] && return 0
  done
  return 1
}

# Who may start a verified handoff of this home's primary: the lock owner
# itself, the machine watchdog under the proof above, or a descendant of this
# home's live watcher with FM_CAPTAIN_WATCHER_FAILOVER=1.
fm_session_lock_handoff_actor_authorized() {
  local state=$1 home=$2 watch_path=$3 watcher_pid
  fm_session_lock_owned_by_self "$state" && return 0
  fm_session_lock_watchdog_actor_authorized "$state" "$(dirname -- "$watch_path")/fm-watchdog.sh" && return 0
  [ "${FM_CAPTAIN_WATCHER_FAILOVER:-}" = 1 ] || return 1
  watcher_pid=$(cat "$state/.watch.lock/pid" 2>/dev/null) || return 1
  case "$watcher_pid" in ''|*[!0-9]*) return 1 ;; esac
  fm_watcher_lock_matches_pid "$state" "$watch_path" "$watcher_pid" "$home" || return 1
  fm_pid_descends_from "$$" "$watcher_pid" || return 1
  fm_session_lock_recorded_owner_live "$state"
}

# True when state dir $1 records a live owner outside this session, using
# fm_session_lock_recorded_owner_live and the same-session identity boundary.
# Sets FM_SESSION_LOCK_FOREIGN_OWNER_PID to the recorded anchor for diagnostics;
# that anchor need not itself be alive for a daemon-served Codex owner.
# shellcheck disable=SC2034 # Output global, read by the sourcing guard caller.
FM_SESSION_LOCK_FOREIGN_OWNER_PID=
fm_session_lock_foreign_owner_live() {
  local state=$1 lock_pid pids
  FM_SESSION_LOCK_FOREIGN_OWNER_PID=
  [ -f "$state/.lock" ] && [ ! -L "$state/.lock" ] || return 1
  lock_pid=$(cat "$state/.lock" 2>/dev/null || true)
  fm_session_pid_valid "$lock_pid" || return 1
  fm_session_lock_recorded_owner_live "$state" || return 1
  pids=$(fm_harness_ancestry_pids) || pids=''
  if [ -n "$pids" ] && fm_harness_pid_listed "$lock_pid" "$pids" \
    && fm_session_lock_anchor_instance_matches "$state"; then
    return 1
  fi
  fm_session_lock_same_session "$state" "$pids" && return 1
  # shellcheck disable=SC2034 # Output global, read by the sourcing guard caller.
  FM_SESSION_LOCK_FOREIGN_OWNER_PID=$lock_pid
  return 0
}

# Read-only classification of state/.lock for machine-readable callers.
# Never acquires the lock. A held lock is not proof the holder is consuming
# wakes; that question belongs to the inbox readiness projection.
#
# Sets:
#   FM_LOCK_INSPECT_STATE         free|held|stale|unreadable|unknown
#   FM_LOCK_INSPECT_PID           recorded pid, or empty
#   FM_LOCK_INSPECT_LIVE_HARNESS  true|false|unknown
#   FM_LOCK_INSPECT_OWNER_PID     a live pid evidencing the owner, or empty:
#                                 the recorded pid when it is a live session
#                                 process, else a live process bound to the
#                                 recorded Codex thread, or the verified daemon
#                                 instance whose query retained that thread.
#   FM_LOCK_INSPECT_HARNESS       codex when verified by the shared boundary,
#                                 otherwise empty. Use this before ancestry
#                                 classification: a daemon pid alone cannot
#                                 identify an individual session's harness.
#
# shellcheck disable=SC2034 # Output globals, read by lock status and inbox ready.
FM_LOCK_INSPECT_STATE=unknown
FM_LOCK_INSPECT_PID=
FM_LOCK_INSPECT_LIVE_HARNESS=unknown
FM_LOCK_INSPECT_OWNER_PID=
FM_LOCK_INSPECT_HARNESS=
# shellcheck disable=SC2034 # Output globals, read by lock status and inbox ready.
fm_session_lock_inspect() {  # <state>
  local state=$1 lock pid winpid win_rc
  FM_LOCK_INSPECT_HARNESS=
  # shellcheck disable=SC2034 # Output globals, read by lock status and inbox ready.
  FM_LOCK_INSPECT_STATE=unknown
  # shellcheck disable=SC2034 # Output globals, read by lock status and inbox ready.
  FM_LOCK_INSPECT_PID=
  # shellcheck disable=SC2034 # Output globals, read by lock status and inbox ready.
  FM_LOCK_INSPECT_LIVE_HARNESS=unknown
  # shellcheck disable=SC2034 # Output global, read by lock status and inbox ready.
  FM_LOCK_INSPECT_OWNER_PID=
  lock="$state/.lock"
  if [ ! -e "$lock" ]; then
    FM_LOCK_INSPECT_STATE=free
    FM_LOCK_INSPECT_LIVE_HARNESS=false
    return 0
  fi
  if [ ! -f "$lock" ] || [ -L "$lock" ]; then
    FM_LOCK_INSPECT_STATE=unreadable
    return 0
  fi
  pid=$(cat "$lock" 2>/dev/null) || {
    FM_LOCK_INSPECT_STATE=unreadable
    return 0
  }
  pid=${pid%%$'\n'*}
  # shellcheck disable=SC2034 # Output global, read by lock status and inbox ready.
  FM_LOCK_INSPECT_PID=$pid
  fm_session_pid_valid "$pid" || return 0
  if winpid=$(fm_win_untag_pid "$pid"); then
    # The same verdicts as a local pid below, read from the Windows table.
    if fm_harness_pid_alive "$pid"; then
      FM_LOCK_INSPECT_STATE=held
      FM_LOCK_INSPECT_LIVE_HARNESS=true
      return 0
    fi
    win_rc=0
    fm_win_command "$winpid" >/dev/null || win_rc=$?
    case "$win_rc" in
      0) FM_LOCK_INSPECT_LIVE_HARNESS=false ;;
      1)
        FM_LOCK_INSPECT_STATE=stale
        FM_LOCK_INSPECT_LIVE_HARNESS=false
        ;;
    esac
    return 0
  fi
  if fm_session_lock_recorded_owner_live "$state"; then
    FM_LOCK_INSPECT_STATE=held
    FM_LOCK_INSPECT_LIVE_HARNESS=true
    FM_LOCK_INSPECT_OWNER_PID=$FM_CODEX_IDENTITY_OWNER_PID
    FM_LOCK_INSPECT_HARNESS=$FM_SESSION_LOCK_OWNER_HARNESS
    return 0
  fi
  if kill -0 "$pid" 2>/dev/null && ! fm_codex_pid_is_daemon "$pid"; then
    FM_LOCK_INSPECT_STATE=unknown
    FM_LOCK_INSPECT_LIVE_HARNESS=false
    return 0
  fi
  FM_LOCK_INSPECT_STATE=stale
  FM_LOCK_INSPECT_LIVE_HARNESS=false
}
