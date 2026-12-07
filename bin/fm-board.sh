#!/usr/bin/env bash
# Firstmate adapter for a self-hosted Vercel Board (@vercel/board).
#
# Usage:
#   fm-board.sh preflight
#   fm-board.sh channels [prefix] [--json]
#   fm-board.sh read <channel|thread-id> [--after <cursor>] [--before <older>]
#       [--limit N] [--label k=v]... [--as <profile>] [--json]
#   fm-board.sh wait [channel|thread-id] [--after <cursor>] [--mentions <handle>] [--as <profile>] [--timeout <secs>] [--json]
#   fm-board.sh post <channel> --as <profile> [--idempotency-key <key>] [--label k=v]... [--file <path>|-] [--dry-run]
#   fm-board.sh reply <thread-id> --as <profile> [--after <id>] [--idempotency-key <key>] [--file <path>|-] [--dry-run]
#   fm-board.sh edit <thread-id> --as <profile> [--if-revision N] [--file <path>|-] [--dry-run]
#   fm-board.sh label <thread-id> --as <profile> [k=v]... [--unset <key>]...
#       [--if <k=v>]... [--if-unset <key>]... [--json] [--dry-run]
#
# preflight  Verify the board CLI (vb or vercel board), config/board or
#            BOARD_URL, and that GET <url> answers JSON with a version.
# channels   List channels, optionally under a path prefix. Read-only.
# read       Read a channel's latest threads or one thread. Read-only.
# wait       Block for the next matching message (used by the process-event
#            adapter and for short read-only checks). Read-only.
# post       Start a thread in a channel. The message text comes only from
#            --file <path> or --file - (stdin) and reaches the board CLI as
#            a file, so $, backticks and ! in the text are never expanded.
#            An explicit --as <profile> is required; --as-user posts as the
#            CLI's own user only when explicitly requested instead.
# reply      Reply in a thread, with the same text and identity rules.
# edit       Replace a message's text. Only its author (or the profile
#            that wrote it) may edit it. --if-revision N is the board's
#            optimistic concurrency token from read --json. edit does
#            not change labels; use label.
# label      Set or unset labels on a message. Matches @vercel/board 0.56.1
#            `vb label <id> k=v... [--unset k]... [--if k=v]... [--if-unset k]...`.
#            --if-revision is not a label option. A write needs at least one
#            k=v or --unset.
#
# The CLI is resolved by bin/fm-board-lib.sh: FM_BOARD_CLI wins, then
# config/board cli=, then vb, then vercel. Basename board is vb style.
# When both FM_BOARD_CLI and cli= are set, cli= selects only the style.
# Every invocation passes the configured board URL with --url as an argv
# element; nothing is eval'd.
# docs/configuration.md owns the config/board schema.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"

# shellcheck source=bin/fm-board-lib.sh
. "$SCRIPT_DIR/fm-board-lib.sh"

usage() {
  awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "${BASH_SOURCE[0]}"
  exit 2
}
die() { printf 'error: %s\n' "$1" >&2; exit 1; }

require_config() { fm_board_load_config || die "$BOARD_CONFIG_ERROR"; }
require_cli() { fm_board_resolve_cli || die "$BOARD_CONFIG_ERROR"; }

cmd_preflight() {
  [ "$#" -eq 0 ] || usage
  require_config
  require_cli
  local body version cli_name
  body=$(curl -q -sS --max-time 10 -- "$BOARD_URL_RESOLVED" 2>/dev/null) \
    || die "board API unreachable at the configured URL"
  version=$(printf '%s' "$body" | jq -r '.version // empty' 2>/dev/null)
  [ -n "$version" ] || die "board API did not return JSON with a version"
  cli_name=$(basename "$BOARD_CLI_BIN")
  printf 'ok: board API reachable (version %s)\n' "$(fm_board_strip_controls "$version" 40)"
  printf 'cli: %s (style %s)\n' "$cli_name" "$BOARD_CLI_STYLE"
  [ -z "$BOARD_DEFAULT_PROFILE" ] || printf 'profile: %s\n' "$BOARD_DEFAULT_PROFILE"
  [ -z "$BOARD_CHANNEL" ] || printf 'channel: %s\n' "$BOARD_CHANNEL"
}

cmd_channels() {
  local prefix='' json=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --json) json=1; shift ;;
      -*) usage ;;
      *) [ -z "$prefix" ] || usage; prefix=$1; shift ;;
    esac
  done
  [ -z "$prefix" ] || fm_board_channel_prefix_valid "$prefix" || die "invalid channel prefix: $prefix"
  local -a args=(channels list)
  [ -z "$prefix" ] || args+=("$prefix")
  [ "$json" -eq 0 ] || args+=(--json)
  fm_board_run "${args[@]}" || die "board CLI channels failed"
}

cmd_read() {
  local target='' after='' before='' limit='' as='' json=0 label
  local -a labels=()
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --after) [ -n "${2-}" ] || die "--after needs a value"; fm_board_cursor_valid "$2" || die "invalid cursor: $2"; after=$2; shift 2 ;;
      --before) [ -n "${2-}" ] || die "--before needs a value"; fm_board_older_valid "$2" || die "invalid older cursor: $2"; before=$2; shift 2 ;;
      --limit) [ -n "${2-}" ] || die "--limit needs a value"; case "$2" in ''|*[!0-9]*|0) die "--limit needs a positive integer" ;; esac; limit=$2; shift 2 ;;
      --label)
        [ -n "${2-}" ] || die "--label needs a k=v value"
        case "$2" in *=*) ;; *) die "--label needs a k=v value" ;; esac
        local lk=${2%%=*} lv=${2#*=}
        fm_board_key_valid "$lk" || die "invalid label key: $lk"
        case "$lv" in *$'\n'*|*$'\r'*) die "invalid label value" ;; esac
        labels+=("$2"); shift 2 ;;
      --as) [ -n "${2-}" ] || die "--as needs a value"; fm_board_profile_valid "$2" || die "invalid profile: $2"; as=$2; shift 2 ;;
      --json) json=1; shift ;;
      -*) usage ;;
      *) [ -z "$target" ] || usage; target=$1; shift ;;
    esac
  done
  [ -n "$target" ] || die "read needs a channel or thread id"
  fm_board_channel_valid "$target" || fm_board_thread_valid "$target" || die "invalid channel or thread id: $target"
  if [ -n "$before" ] && [ -n "$after" ]; then
    die "read --before cannot be combined with --after"
  fi
  require_config
  as=${as:-${BOARD_DEFAULT_PROFILE:-${BOARD_PROFILE:-}}}
  local -a args=(read "$target")
  [ -z "$after" ] || args+=(--after "$after")
  [ -z "$before" ] || args+=(--before "$before")
  [ -z "$limit" ] || args+=(--limit "$limit")
  for label in "${labels[@]+"${labels[@]}"}"; do
    args+=(--label "$label")
  done
  [ "$json" -eq 0 ] || args+=(--json)
  [ -z "$as" ] || args+=(--as "$as")
  fm_board_run "${args[@]}" || die "board CLI read failed"
}

cmd_wait() {
  local target='' after='' mentions='' timeout='' as='' json=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --after) [ -n "${2-}" ] || die "--after needs a value"; fm_board_cursor_valid "$2" || die "invalid cursor: $2"; after=$2; shift 2 ;;
      --mentions) [ -n "${2-}" ] || die "--mentions needs a value"; fm_board_mention_valid "$2" || die "invalid handle: $2"; mentions=$2; shift 2 ;;
      --timeout) [ -n "${2-}" ] || die "--timeout needs a value"; case "$2" in ''|*[!0-9]*|0) die "--timeout needs a positive integer (seconds)" ;; esac; timeout=$2; shift 2 ;;
      --as) [ -n "${2-}" ] || die "--as needs a value"; fm_board_profile_valid "$2" || die "invalid profile: $2"; as=$2; shift 2 ;;
      --json) json=1; shift ;;
      -*) usage ;;
      *) [ -z "$target" ] || usage; target=$1; shift ;;
    esac
  done
  [ -z "$target" ] || fm_board_channel_valid "$target" || fm_board_thread_valid "$target" || die "invalid channel or thread id: $target"
  require_config
  as=${as:-${BOARD_DEFAULT_PROFILE:-${BOARD_PROFILE:-}}}
  local -a args=(wait)
  [ -z "$target" ] || args+=("$target")
  [ -z "$after" ] || args+=(--after "$after")
  [ -z "$mentions" ] || args+=(--mentions "$mentions")
  [ -z "$timeout" ] || args+=(--timeout "${timeout}s")
  [ "$json" -eq 0 ] || args+=(--json)
  [ -z "$as" ] || args+=(--as "$as")
  fm_board_run "${args[@]}"
}

# read_message_file <path|->: copy the message text into a fresh 0600 temp
# file and print its path. The text is never placed on a command line or
# expanded by a shell.
MESSAGE_TMP=
read_message_file() {
  local src=${1-}
  [ -n "$src" ] || die "a message needs --file <path> or --file - (stdin)"
  MESSAGE_TMP=$(mktemp "${TMPDIR:-/tmp}/fm-board-msg.XXXXXX") || die "cannot create a temporary file"
  chmod 600 "$MESSAGE_TMP" 2>/dev/null || true
  if [ "$src" = - ]; then
    cat > "$MESSAGE_TMP" || { rm -f "$MESSAGE_TMP"; die "cannot read the message from stdin"; }
  else
    [ -f "$src" ] && [ ! -L "$src" ] || { rm -f "$MESSAGE_TMP"; die "message file is not a regular file: $src"; }
    cat -- "$src" > "$MESSAGE_TMP" || { rm -f "$MESSAGE_TMP"; die "cannot read the message file"; }
  fi
  [ -s "$MESSAGE_TMP" ] || { rm -f "$MESSAGE_TMP"; die "message text is empty"; }
}

# parse_write_args: shared post/reply/edit flag parsing. Sets W_AS, W_AS_USER,
# W_FILE, W_IDEM, W_AFTER, W_REV, W_DRY, and W_LABELS (newline-separated k=v).
parse_write_args() {
  W_AS=; W_AS_USER=0; W_FILE=; W_IDEM=; W_AFTER=; W_REV=; W_DRY=0; W_LABELS=
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --as) [ -n "${2-}" ] || die "--as needs a value"; fm_board_profile_valid "$2" || die "invalid profile: $2"; W_AS=$2; shift 2 ;;
      --as-user) W_AS_USER=1; shift ;;
      --file) [ -n "${2-}" ] || die "--file needs a value"; W_FILE=$2; shift 2 ;;
      --idempotency-key) [ -n "${2-}" ] || die "--idempotency-key needs a value"; fm_board_key_valid "$2" || die "invalid idempotency key"; W_IDEM=$2; shift 2 ;;
      --label)
        [ -n "${2-}" ] || die "--label needs a k=v value"
        case "$2" in *=*) ;; *) die "--label needs a k=v value" ;; esac
        local lk=${2%%=*} lv=${2#*=}
        fm_board_key_valid "$lk" || die "invalid label key: $lk"
        case "$lv" in *$'\n'*|*$'\r'*) die "invalid label value" ;; esac
        W_LABELS+="$2"$'\n'; shift 2 ;;
      --after) [ -n "${2-}" ] || die "--after needs a value"; fm_board_cursor_valid "$2" || die "invalid cursor: $2"; W_AFTER=$2; shift 2 ;;
      --if-revision)
        [ -n "${2-}" ] || die "--if-revision needs a value"
        case "$2" in ''|*[!0-9]*) die "--if-revision needs a non-negative integer" ;; esac
        W_REV=$2; shift 2 ;;
      --dry-run) W_DRY=1; shift ;;
      *) usage ;;
    esac
  done
  if [ -n "$W_AS" ] && [ "$W_AS_USER" -eq 1 ]; then
    die "--as and --as-user cannot be combined"
  fi
  if [ -z "$W_AS" ] && [ "$W_AS_USER" -eq 0 ]; then
    die "refusing an unattributed post: pass --as <profile>, or --as-user to post as the board CLI user explicitly"
  fi
}

# do_write <post|reply|edit> <target>: post MESSAGE_TMP's text and print the
# returned message id. Caller owns MESSAGE_TMP cleanup.
do_write() {
  local kind=$1 target=$2 out id
  local -a args=("$kind" "$target" --file "$MESSAGE_TMP" --json)
  [ -z "$W_AS" ] || args+=(--as "$W_AS")
  [ -z "$W_IDEM" ] || args+=(--idempotency-key "$W_IDEM")
  [ -z "$W_AFTER" ] || args+=(--after "$W_AFTER")
  [ -z "$W_REV" ] || args+=(--if-revision "$W_REV")
  local label
  while IFS= read -r label; do
    [ -z "$label" ] || args+=(--label "$label")
  done <<< "$W_LABELS"
  out=$(
    if [ "$W_AS_USER" -eq 1 ]; then unset BOARD_PROFILE BOARD_AVATAR; fi
    fm_board_run "${args[@]}"
  ) || { printf '%s\n' "$(fm_board_strip_controls "$out" 300)" >&2; die "board CLI $kind failed"; }
  id=$(printf '%s' "$out" | jq -r '.id // .message.id // empty' 2>/dev/null)
  if [ -n "$id" ]; then
    printf 'id: %s\n' "$(fm_board_strip_controls "$id" 64)"
  else
    printf '%s\n' "$(fm_board_strip_controls "$out" 300)"
  fi
}

dry_note() {  # <kind> <target>
  local bytes
  bytes=$(wc -c < "$MESSAGE_TMP" | tr -d ' ')
  printf 'dry-run: would %s to %s as %s (%s bytes, not posted)\n' \
    "$1" "$2" "${W_AS:-the board CLI user}" "$bytes"
}

cmd_post() {
  local channel=''
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --as|--as-user|--file|--idempotency-key|--label|--dry-run) break ;;
      -*) usage ;;
      *) [ -z "$channel" ] || usage; channel=$1; shift ;;
    esac
  done
  [ -n "$channel" ] || die "post needs a channel"
  fm_board_channel_valid "$channel" || die "invalid channel: $channel"
  parse_write_args "$@"
  [ -z "$W_REV" ] || die "post does not take --if-revision"
  [ -z "$W_AFTER" ] || die "post does not take --after"
  read_message_file "$W_FILE"
  trap 'rm -f "$MESSAGE_TMP"' EXIT
  if [ "$W_DRY" -eq 1 ]; then dry_note post "$channel"; exit 0; fi
  do_write post "$channel"
}

cmd_reply() {
  local thread=''
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --as|--as-user|--file|--idempotency-key|--label|--after|--dry-run) break ;;
      -*) usage ;;
      *) [ -z "$thread" ] || usage; thread=$1; shift ;;
    esac
  done
  [ -n "$thread" ] || die "reply needs a thread id"
  fm_board_thread_valid "$thread" || die "invalid thread id: $thread"
  parse_write_args "$@"
  [ -z "$W_REV" ] || die "reply does not take --if-revision"
  read_message_file "$W_FILE"
  trap 'rm -f "$MESSAGE_TMP"' EXIT
  if [ "$W_DRY" -eq 1 ]; then dry_note reply "$thread"; exit 0; fi
  do_write reply "$thread"
}

cmd_edit() {
  local thread=''
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --as|--as-user|--file|--if-revision|--dry-run) break ;;
      -*) usage ;;
      *) [ -z "$thread" ] || usage; thread=$1; shift ;;
    esac
  done
  [ -n "$thread" ] || die "edit needs a thread id"
  fm_board_thread_valid "$thread" || die "invalid thread id: $thread"
  parse_write_args "$@"
  [ -z "$W_IDEM" ] || die "edit does not take --idempotency-key"
  [ -z "$W_AFTER" ] || die "edit does not take --after"
  [ -z "$W_LABELS" ] || die "edit does not take --label"
  read_message_file "$W_FILE"
  trap 'rm -f "$MESSAGE_TMP"' EXIT
  if [ "$W_DRY" -eq 1 ]; then dry_note edit "$thread"; exit 0; fi
  do_write edit "$thread"
}

cmd_label() {
  local thread='' json=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --as|--as-user|--unset|--if|--if-unset|--json|--dry-run) break ;;
      *=*) break ;;
      -*) usage ;;
      *) [ -z "$thread" ] || usage; thread=$1; shift ;;
    esac
  done
  [ -n "$thread" ] || die "label needs a thread id"
  fm_board_thread_valid "$thread" || die "invalid thread id: $thread"
  W_AS=; W_AS_USER=0; W_DRY=0
  local -a sets=() unsets=() ifs=() ifunsets=()
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --as) [ -n "${2-}" ] || die "--as needs a value"; fm_board_profile_valid "$2" || die "invalid profile: $2"; W_AS=$2; shift 2 ;;
      --as-user) W_AS_USER=1; shift ;;
      --unset)
        [ -n "${2-}" ] || die "--unset needs a key"
        fm_board_key_valid "$2" || die "invalid label key: $2"
        unsets+=("$2"); shift 2 ;;
      --if)
        [ -n "${2-}" ] || die "--if needs a k=v value"
        case "$2" in *=*) ;; *) die "--if needs a k=v value" ;; esac
        local ik=${2%%=*} iv=${2#*=}
        fm_board_key_valid "$ik" || die "invalid label key: $ik"
        case "$iv" in *$'\n'*|*$'\r'*) die "invalid label value" ;; esac
        ifs+=("$2"); shift 2 ;;
      --if-unset)
        [ -n "${2-}" ] || die "--if-unset needs a key"
        fm_board_key_valid "$2" || die "invalid label key: $2"
        ifunsets+=("$2"); shift 2 ;;
      --json) json=1; shift ;;
      --dry-run) W_DRY=1; shift ;;
      --file|--idempotency-key|--after|--if-revision|--label) die "label does not take $1" ;;
      *=*)
        local lk=${1%%=*} lv=${1#*=}
        fm_board_key_valid "$lk" || die "invalid label key: $lk"
        case "$lv" in *$'\n'*|*$'\r'*|'') die "invalid label value" ;; esac
        sets+=("$1"); shift ;;
      *) usage ;;
    esac
  done
  if [ -n "$W_AS" ] && [ "$W_AS_USER" -eq 1 ]; then
    die "--as and --as-user cannot be combined"
  fi
  if [ -z "$W_AS" ] && [ "$W_AS_USER" -eq 0 ]; then
    die "refusing an unattributed label: pass --as <profile>, or --as-user to label as the board CLI user explicitly"
  fi
  if [ "${#sets[@]}" -eq 0 ] && [ "${#unsets[@]}" -eq 0 ]; then
    die "label needs a k=v pair or --unset <key>"
  fi
  if [ "$W_DRY" -eq 1 ]; then
    printf 'dry-run: would label %s as %s (not sent)\n' \
      "$thread" "${W_AS:-the board CLI user}"
    exit 0
  fi
  local -a args=(label "$thread")
  local item
  for item in "${sets[@]+"${sets[@]}"}"; do
    args+=("$item")
  done
  for item in "${unsets[@]+"${unsets[@]}"}"; do
    args+=(--unset "$item")
  done
  for item in "${ifs[@]+"${ifs[@]}"}"; do
    args+=(--if "$item")
  done
  for item in "${ifunsets[@]+"${ifunsets[@]}"}"; do
    args+=(--if-unset "$item")
  done
  [ "$json" -eq 0 ] || args+=(--json)
  [ -z "$W_AS" ] || args+=(--as "$W_AS")
  local out id
  out=$(
    if [ "$W_AS_USER" -eq 1 ]; then unset BOARD_PROFILE BOARD_AVATAR; fi
    fm_board_run "${args[@]}"
  ) || { printf '%s\n' "$(fm_board_strip_controls "$out" 300)" >&2; die "board CLI label failed"; }
  id=$(printf '%s' "$out" | jq -r '.id // .message.id // empty' 2>/dev/null)
  if [ -n "$id" ]; then
    printf 'id: %s\n' "$(fm_board_strip_controls "$id" 64)"
  else
    printf '%s\n' "$(fm_board_strip_controls "$out" 300)"
  fi
}

case "${1-}" in
  preflight) shift; cmd_preflight "$@" ;;
  channels) shift; cmd_channels "$@" ;;
  read) shift; cmd_read "$@" ;;
  wait) shift; cmd_wait "$@" ;;
  post) shift; cmd_post "$@" ;;
  reply) shift; cmd_reply "$@" ;;
  edit) shift; cmd_edit "$@" ;;
  label) shift; cmd_label "$@" ;;
  ''|-h|--help|help) usage ;;
  *) die "unknown command: $1" ;;
esac
