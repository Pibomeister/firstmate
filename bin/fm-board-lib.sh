# shellcheck shell=bash
# Shared config, CLI resolution, and invocation helpers for the Vercel Board
# adapters (bin/fm-board.sh and bin/fm-procevent-board.sh).
# Usage: . bin/fm-board-lib.sh   (requires FM_HOME to be resolvable by caller)
#
# docs/configuration.md's Board section owns the config/board schema,
# environment overrides, and credential boundary.

# fm_board_config_file: print the config path for the current FM_HOME.
fm_board_config_file() { printf '%s/config/board\n' "${FM_HOME:-}"; }

# Validation regexes (kept as variables so bash 3.2 [[ =~ ]] stays portable).
FM_BOARD_URL_RE='^https?://([A-Za-z0-9.-]+|\[[0-9A-Fa-f:.]+\])(:[0-9]{1,5})?(/[A-Za-z0-9._~/-]*)?$'
FM_BOARD_NAME_RE='^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$'
FM_BOARD_CHANNEL_RE='^[A-Za-z0-9][A-Za-z0-9._/-]{0,127}$'
FM_BOARD_CURSOR_RE='^[0-9]{1,18}$'
FM_BOARD_KEY_RE='^[A-Za-z0-9][A-Za-z0-9._~-]{0,127}$'

fm_board_url_valid() {  # <url>
  local url=${1-}
  [ -n "$url" ] || return 1
  # The regex admits only scheme, host, port and plain path characters, so
  # credentials, a query, a fragment and every shell metacharacter fail it.
  [[ "$url" =~ $FM_BOARD_URL_RE ]] || return 1
  return 0
}

fm_board_profile_valid() { [[ "${1-}" =~ $FM_BOARD_NAME_RE ]]; }

fm_board_mention_valid() {
  local re='^@[A-Za-z0-9]([A-Za-z0-9._-]*[A-Za-z0-9])?(/[A-Za-z0-9]([A-Za-z0-9._-]*[A-Za-z0-9])?)?$'
  [[ "${1-}" =~ $re ]]
}

fm_board_channel_prefix_valid() {
  local c=${1-}
  [[ "$c" =~ $FM_BOARD_CHANNEL_RE ]] || return 1
  case "/$c/" in *'/./'*|*'/../'*|*'//'*) return 1 ;; esac
  case "$c" in */|.*) return 1 ;; esac
  return 0
}

fm_board_channel_valid() {  # <channel>: slash path, no dot segments
  local message_ref_re='^([0-9]+|msg_[0-9a-f-]{36}_[1-9][0-9]*|thr_[0-9a-f-]{36})$'
  fm_board_channel_prefix_valid "${1-}" || return 1
  if [[ "$1" =~ $message_ref_re ]]; then return 1; fi
  return 0
}

fm_board_thread_valid() { [[ "${1-}" =~ ^[0-9]{1,18}$ ]]; }
fm_board_cursor_valid() { [[ "${1-}" =~ $FM_BOARD_CURSOR_RE ]]; }
fm_board_key_valid() { [[ "${1-}" =~ $FM_BOARD_KEY_RE ]]; }

# fm_board_file_private <path>: succeed when no group/other permission bits
# beyond 600-style owner access are set (rejects world- and group-readable).
fm_board_file_private() {
  local mode
  mode=$(stat -f '%Lp' "$1" 2>/dev/null) || mode=$(stat -c '%a' "$1" 2>/dev/null) || return 1
  case "$mode" in ''|*[!0-9]*) return 1 ;; esac
  # Last two octal digits must be 00 (owner-only) or the file is refused.
  [ $((8#$mode % 64)) -eq 0 ]
}

# fm_board_load_config: load config/board (+ BOARD_URL override) into
# BOARD_URL_RESOLVED, BOARD_DEFAULT_PROFILE, BOARD_CHANNEL, BOARD_CLI_PREF.
# Returns 1 with BOARD_CONFIG_ERROR set on any refusal.
fm_board_load_config() {
  local cfg key value
  cfg=$(fm_board_config_file)
  BOARD_CONFIG_ERROR=
  BOARD_URL_RESOLVED=
  BOARD_DEFAULT_PROFILE=
  BOARD_CHANNEL=
  BOARD_CLI_PREF=
  if [ -n "${BOARD_URL:-}" ]; then
    BOARD_URL_RESOLVED=${BOARD_URL%/}
  fi
  if [ -e "$cfg" ] || [ -L "$cfg" ]; then
    [ -f "$cfg" ] && [ ! -L "$cfg" ] || { BOARD_CONFIG_ERROR='config/board is not a regular file'; return 1; }
    fm_board_file_private "$cfg" || { BOARD_CONFIG_ERROR='config/board must not be group- or world-readable (chmod 600)'; return 1; }
    while IFS='=' read -r key value || [ -n "$key" ]; do
      case "$key" in
        ''|'#'*) ;;
        url) [ -z "$BOARD_URL_RESOLVED" ] && BOARD_URL_RESOLVED=${value%/} ;;
        profile) BOARD_DEFAULT_PROFILE=$value ;;
        channel) BOARD_CHANNEL=$value ;;
        cli) BOARD_CLI_PREF=$value ;;
        *token*|*Token*|*TOKEN*|*secret*|*Secret*|*SECRET*|*password*|*Password*|*credential*|*Credential*|*auth*|*Auth*)
          BOARD_CONFIG_ERROR="config/board must not hold credentials (refused key: $key); the board CLI owns authentication"
          return 1 ;;
        *) BOARD_CONFIG_ERROR="config/board has an unknown key: $key"; return 1 ;;
      esac
    done < "$cfg"
  fi
  if [ -z "$BOARD_URL_RESOLVED" ]; then
    if [ -n "${BOARD_URL:-}" ]; then
      BOARD_CONFIG_ERROR='BOARD_URL is empty or invalid'
    else
      BOARD_CONFIG_ERROR='missing board URL: write config/board with url= or set BOARD_URL'
    fi
    return 1
  fi
  fm_board_url_valid "$BOARD_URL_RESOLVED" \
    || { BOARD_CONFIG_ERROR='board URL must be an http or https URL of the form scheme://host[:port][/path] with plain path segments only, no credentials, query, or shell metacharacters'; return 1; }
  [ -z "$BOARD_DEFAULT_PROFILE" ] || fm_board_profile_valid "$BOARD_DEFAULT_PROFILE" \
    || { BOARD_CONFIG_ERROR='config/board profile= is not a valid profile name'; return 1; }
  [ -z "$BOARD_CHANNEL" ] || fm_board_channel_valid "$BOARD_CHANNEL" \
    || { BOARD_CONFIG_ERROR='config/board channel= is not a valid channel'; return 1; }
  case "$BOARD_CLI_PREF" in
    ''|vb|vercel) ;;
    *) BOARD_CONFIG_ERROR='config/board cli= must be vb or vercel'; return 1 ;;
  esac
  return 0
}

# fm_board_resolve_cli: set BOARD_CLI_BIN (executable) and BOARD_CLI_STYLE
# (vb = subcommand directly, vercel = `board` subcommand first). Honors
# FM_BOARD_CLI first, then config cli=, then auto-detect vb before vercel.
# Basename board, or a name containing vb, is vb style. When FM_BOARD_CLI
# and cli= are both set, cli= selects only the invocation style.
# Returns 1 with BOARD_CONFIG_ERROR set when no CLI is available.
fm_board_resolve_cli() {
  BOARD_CLI_BIN=
  BOARD_CLI_STYLE=
  if [ -n "${FM_BOARD_CLI:-}" ]; then
    if [ -x "$FM_BOARD_CLI" ]; then
      BOARD_CLI_BIN=$FM_BOARD_CLI
    elif command -v "$FM_BOARD_CLI" >/dev/null 2>&1; then
      BOARD_CLI_BIN=$(command -v "$FM_BOARD_CLI")
    else
      BOARD_CONFIG_ERROR="FM_BOARD_CLI is not an executable or known command: $FM_BOARD_CLI"
      return 1
    fi
    case "${BOARD_CLI_PREF:-}" in
      vb|vercel) BOARD_CLI_STYLE=$BOARD_CLI_PREF ;;
      *)
        case "$(basename "$BOARD_CLI_BIN")" in
          board|*vb*) BOARD_CLI_STYLE=vb ;;
          *) BOARD_CLI_STYLE=vercel ;;
        esac ;;
    esac
    return 0
  fi
  case "$BOARD_CLI_PREF" in
    vb)
      command -v vb >/dev/null 2>&1 || { BOARD_CONFIG_ERROR='config/board asks for cli=vb but no vb binary is on PATH'; return 1; }
      BOARD_CLI_BIN=$(command -v vb); BOARD_CLI_STYLE=vb ;;
    vercel)
      command -v vercel >/dev/null 2>&1 || { BOARD_CONFIG_ERROR='config/board asks for cli=vercel but no vercel binary is on PATH'; return 1; }
      BOARD_CLI_BIN=$(command -v vercel); BOARD_CLI_STYLE=vercel ;;
    *)
      if command -v vb >/dev/null 2>&1; then
        BOARD_CLI_BIN=$(command -v vb); BOARD_CLI_STYLE=vb
      elif command -v vercel >/dev/null 2>&1; then
        BOARD_CLI_BIN=$(command -v vercel); BOARD_CLI_STYLE=vercel
      else
        # shellcheck disable=SC2034 # read by the scripts sourcing this library
        BOARD_CONFIG_ERROR='no board CLI found: install vb or vercel, or set FM_BOARD_CLI'
        return 1
      fi ;;
  esac
  return 0
}

# fm_board_run <args...>: invoke the resolved board CLI with the configured
# --url appended. Arguments are passed as an argv array; nothing is eval'd.
fm_board_run() {
  fm_board_load_config || { printf 'error: %s\n' "$BOARD_CONFIG_ERROR" >&2; return 1; }
  fm_board_resolve_cli || { printf 'error: %s\n' "$BOARD_CONFIG_ERROR" >&2; return 1; }
  if [ "$BOARD_CLI_STYLE" = vb ]; then
    "$BOARD_CLI_BIN" "$@" --url "$BOARD_URL_RESOLVED"
  else
    "$BOARD_CLI_BIN" board "$@" --url "$BOARD_URL_RESOLVED"
  fi
}

# fm_board_strip_controls <text>: remove control characters, cap length $2.
fm_board_strip_controls() {
  printf '%s' "${1-}" | LC_ALL=C tr -d '\000-\010\013-\037\177' | tr '\n\t' '  ' | cut -c "1-${2:-300}"
}

# fm_board_redact: replace home paths and token-shaped runs in stdin.
# Named key=value and header forms are case-insensitive. A 24-or-more run of
# letters, digits, '-', or '_' with no dots is treated as an opaque token.
fm_board_redact() {
  local text
  text=$(cat)
  [ -z "${FM_HOME:-}" ] || text=${text//"$FM_HOME"/'<home>'}
  [ -z "${HOME:-}" ] || text=${text//"$HOME"/'<home>'}
  printf '%s\n' "$text" | sed -E \
    -e 's/([Aa][Uu][Tt][Hh][Oo][Rr][Ii][Zz][Aa][Tt][Ii][Oo][Nn][[:space:]]*:[[:space:]]*([Tt]oken|[Bb]asic|[Bb]earer)[[:space:]]+)[^[:space:]]+/\1<redacted>/g' \
    -e 's/([Bb]earer[[:space:]]+)[A-Za-z0-9._~+\/=-]+/\1<redacted>/g' \
    -e 's/(^|[^A-Za-z0-9_])([Aa][Uu][Tt][Hh][Oo][Rr][Ii][Zz][Aa][Tt][Ii][Oo][Nn])([[:space:]]*=[[:space:]]*)[^[:space:]]+/\1\2\3<redacted>/g' \
    -e 's/(^|[^A-Za-z0-9_])([Tt][Oo][Kk][Ee][Nn]|[Ss][Ee][Cc][Rr][Ee][Tt]|[Pp][Aa][Ss][Ss][Ww][Oo][Rr][Dd]|[Aa][Pp][Ii][_-]?[Kk][Ee][Yy]|[Cc][Oo][Oo][Kk][Ii][Ee])([[:space:]]*[=:][[:space:]]*)[^[:space:]]+/\1\2\3<redacted>/g' \
    -e 's/[A-Za-z0-9_-]{32,}\.[A-Za-z0-9_-]{16,}\.[A-Za-z0-9_-]{16,}/<redacted>/g' \
    -e 's/[A-Za-z0-9_-]{24,}/<redacted>/g'
}
