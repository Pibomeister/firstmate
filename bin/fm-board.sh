#!/usr/bin/env bash
# Firstmate adapter for a self-hosted Vercel Board (@vercel/board).
#
# Usage:
#   fm-board.sh preflight
#   fm-board.sh channels [prefix] [--json]
#   fm-board.sh read <channel|thread-id> [--after <cursor>] [--limit N] [--json]
#   fm-board.sh wait [channel|thread-id] [--after <cursor>] [--mentions <handle>] [--timeout <secs>] [--json]
#   fm-board.sh post <channel> --as <profile> [--idempotency-key <key>] [--label k=v]... [--file <path>|-] [--dry-run]
#   fm-board.sh reply <thread-id> --as <profile> [--after <id>] [--idempotency-key <key>] [--file <path>|-] [--dry-run]
#   fm-board.sh publish-status <channel> --as <profile> [--dry-run] [--idempotency-key <key>]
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
# publish-status
#            Compose a factual home status snapshot from state/*.meta and
#            fm-crew-state.sh output, redact private paths and token-shaped
#            strings, and post it (or print it with --dry-run).
#
# The CLI is resolved by bin/fm-board-lib.sh: FM_BOARD_CLI wins, then
# config/board cli=, then vb, then vercel. Every invocation passes the
# configured board URL with --url as an argv element; nothing is eval'd.
# docs/configuration.md owns the config/board schema.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"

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
  [ -z "$BOARD_PROFILE" ] || printf 'profile: %s\n' "$BOARD_PROFILE"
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
  [ -z "$prefix" ] || fm_board_channel_valid "$prefix" || die "invalid channel prefix: $prefix"
  local -a args=(channels)
  [ -z "$prefix" ] || args+=("$prefix")
  [ "$json" -eq 0 ] || args+=(--json)
  fm_board_run "${args[@]}" || die "board CLI channels failed"
}

cmd_read() {
  local target='' after='' limit='' json=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --after) [ -n "${2-}" ] || die "--after needs a value"; fm_board_cursor_valid "$2" || die "invalid cursor: $2"; after=$2; shift 2 ;;
      --limit) [ -n "${2-}" ] || die "--limit needs a value"; case "$2" in ''|*[!0-9]*|0) die "--limit needs a positive integer" ;; esac; limit=$2; shift 2 ;;
      --json) json=1; shift ;;
      -*) usage ;;
      *) [ -z "$target" ] || usage; target=$1; shift ;;
    esac
  done
  [ -n "$target" ] || die "read needs a channel or thread id"
  fm_board_channel_valid "$target" || fm_board_thread_valid "$target" || die "invalid channel or thread id: $target"
  local -a args=(read "$target")
  [ -z "$after" ] || args+=(--after "$after")
  [ -z "$limit" ] || args+=(--limit "$limit")
  [ "$json" -eq 0 ] || args+=(--json)
  fm_board_run "${args[@]}" || die "board CLI read failed"
}

cmd_wait() {
  local target='' after='' mentions='' timeout='' json=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --after) [ -n "${2-}" ] || die "--after needs a value"; fm_board_cursor_valid "$2" || die "invalid cursor: $2"; after=$2; shift 2 ;;
      --mentions) [ -n "${2-}" ] || die "--mentions needs a value"; fm_board_profile_valid "$2" || die "invalid handle: $2"; mentions=$2; shift 2 ;;
      --timeout) [ -n "${2-}" ] || die "--timeout needs a value"; case "$2" in ''|*[!0-9]*|0) die "--timeout needs a positive integer (seconds)" ;; esac; timeout=$2; shift 2 ;;
      --json) json=1; shift ;;
      -*) usage ;;
      *) [ -z "$target" ] || usage; target=$1; shift ;;
    esac
  done
  [ -z "$target" ] || fm_board_channel_valid "$target" || fm_board_thread_valid "$target" || die "invalid channel or thread id: $target"
  local -a args=(wait)
  [ -z "$target" ] || args+=("$target")
  [ -z "$after" ] || args+=(--after "$after")
  [ -z "$mentions" ] || args+=(--mentions "$mentions")
  [ -z "$timeout" ] || args+=(--timeout "${timeout}s")
  [ "$json" -eq 0 ] || args+=(--json)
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

# parse_write_args: shared post/reply flag parsing. Sets W_AS, W_AS_USER,
# W_FILE, W_IDEM, W_AFTER, W_DRY, and W_LABELS (newline-separated k=v).
parse_write_args() {
  W_AS=; W_AS_USER=0; W_FILE=; W_IDEM=; W_AFTER=; W_DRY=0; W_LABELS=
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

# do_write <post|reply> <target>: post MESSAGE_TMP's text and print the
# read-back id. Caller owns MESSAGE_TMP cleanup.
do_write() {
  local kind=$1 target=$2 out id
  local -a args=("$kind" "$target" --file "$MESSAGE_TMP" --json)
  [ -z "$W_AS" ] || args+=(--as "$W_AS")
  [ -z "$W_IDEM" ] || args+=(--idempotency-key "$W_IDEM")
  [ -z "$W_AFTER" ] || args+=(--after "$W_AFTER")
  local label
  while IFS= read -r label; do
    [ -z "$label" ] || args+=(--label "$label")
  done <<< "$W_LABELS"
  out=$(fm_board_run "${args[@]}") || { printf '%s\n' "$(fm_board_strip_controls "$out" 300)" >&2; die "board CLI $kind failed"; }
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
  read_message_file "$W_FILE"
  trap 'rm -f "$MESSAGE_TMP"' EXIT
  if [ "$W_DRY" -eq 1 ]; then dry_note reply "$thread"; exit 0; fi
  do_write reply "$thread"
}

# compose_status: print the factual snapshot. Only durable records are read;
# a record that cannot be read is named as unknown, never invented.
compose_status() {
  local now count=0 listed=0 meta id kind branch state_line
  now=$(date -u '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null) || now=unknown
  printf 'Firstmate home status snapshot\n'
  printf 'generated: %s\n' "$now"
  [ -d "$STATE" ] || { printf 'tasks: unknown (no state directory readable)\n'; return 0; }
  for meta in "$STATE"/*.meta; do
    [ -f "$meta" ] || continue
    count=$((count + 1))
  done
  printf 'tasks recorded: %s\n' "$count"
  for meta in "$STATE"/*.meta; do
    [ -f "$meta" ] || continue
    [ "$listed" -lt 20 ] || { printf 'tasks listed: first 20 only\n'; break; }
    listed=$((listed + 1))
    id=$(basename "$meta" .meta)
    fm_board_cursor_valid "$id" || id='(unreadable id)'
    kind=$(sed -n 's/^kind=//p' "$meta" | head -1)
    branch=$(sed -n 's/^branch=//p' "$meta" | head -1)
    state_line=$(FM_CREW_STATE_NO_FORGE=1 "$SCRIPT_DIR/fm-crew-state.sh" "$id" 2>/dev/null | head -1)
    [ -n "$state_line" ] || state_line='state: unknown (crew state unreadable)'
    printf -- '- %s kind=%s branch=%s %s\n' \
      "$(fm_board_strip_controls "$id" 64)" \
      "$(fm_board_strip_controls "${kind:-unknown}" 32)" \
      "$(fm_board_strip_controls "${branch:-unknown}" 80)" \
      "$(fm_board_strip_controls "$state_line" 220)"
  done
}

cmd_publish_status() {
  local channel=''
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --as|--as-user|--idempotency-key|--dry-run) break ;;
      -*) usage ;;
      *) [ -z "$channel" ] || usage; channel=$1; shift ;;
    esac
  done
  require_config
  [ -n "$channel" ] || channel=$BOARD_CHANNEL
  [ -n "$channel" ] || die "publish-status needs a channel, or config/board channel="
  fm_board_channel_valid "$channel" || die "invalid channel: $channel"
  # publish-status accepts only --as, --dry-run, --idempotency-key.
  W_AS=; W_DRY=0; W_IDEM=; W_AS_USER=0; W_FILE=; W_AFTER=; W_LABELS=
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --as) [ -n "${2-}" ] || die "--as needs a value"; fm_board_profile_valid "$2" || die "invalid profile: $2"; W_AS=$2; shift 2 ;;
      --idempotency-key) [ -n "${2-}" ] || die "--idempotency-key needs a value"; fm_board_key_valid "$2" || die "invalid idempotency key"; W_IDEM=$2; shift 2 ;;
      --dry-run) W_DRY=1; shift ;;
      *) usage ;;
    esac
  done
  [ -n "$W_AS" ] || W_AS=$BOARD_PROFILE
  [ -n "$W_AS" ] || die "publish-status needs --as <profile>, or config/board profile="
  MESSAGE_TMP=$(mktemp "${TMPDIR:-/tmp}/fm-board-msg.XXXXXX") || die "cannot create a temporary file"
  chmod 600 "$MESSAGE_TMP" 2>/dev/null || true
  trap 'rm -f "$MESSAGE_TMP"' EXIT
  compose_status | fm_board_redact > "$MESSAGE_TMP"
  [ -s "$MESSAGE_TMP" ] || die "composed status is empty"
  if [ "$W_DRY" -eq 1 ]; then
    cat "$MESSAGE_TMP"
    dry_note publish-status "$channel"
    exit 0
  fi
  do_write post "$channel"
}

case "${1-}" in
  preflight) shift; cmd_preflight "$@" ;;
  channels) shift; cmd_channels "$@" ;;
  read) shift; cmd_read "$@" ;;
  wait) shift; cmd_wait "$@" ;;
  post) shift; cmd_post "$@" ;;
  reply) shift; cmd_reply "$@" ;;
  publish-status) shift; cmd_publish_status "$@" ;;
  ''|-h|--help|help) usage ;;
  *) die "unknown command: $1" ;;
esac
