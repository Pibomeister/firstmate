#!/usr/bin/env bash
# fm-warm-compact-lib.sh - idle warm-cache compaction for a captain session
# and the supervision host's engine conversation (one owner of both).
#
# Sourced, never executed. The supervision host (bin/fm-supervision-host.sh)
# calls it while it is parked. bin/fm-warm-compact.sh is the public check and
# dry-run. docs/configuration.md "Warm-cache compaction" owns the home gate
# and its tunables.
#
# WHY. A session that sits idle past its prompt-cache lifetime re-writes its
# whole context at the cache-write price on the next turn. Compacting while the
# cache is still warm reads the old context at the read price, so the next turn
# writes only the summary. Reach is Claude only: the Stop park tick, that host's
# engine conversation, and bin/fm-warm-compact.sh against a Claude captain or
# Claude second-mate run as lock owner or watcher. Idle compaction never queues.
# Anything that would queue it means the session is not idle.
#
# THE GATE (config/warm-compact). Absent means off. A present file enables it;
# its optional lines are
#   cache-ttl-seconds=<n>     prompt-cache lifetime (default 3600). When
#                             idle-seconds or deadline-seconds are omitted,
#                             they are 90 percent of this value and 58 minutes
#                             of each 60 minutes of this value.
#   idle-seconds=<n>          idle time before a session is due (default 3240)
#   deadline-seconds=<n>      idle time after which compaction never starts
#                             (default 3480)
#   min-context-tokens=<n>    context size below which no session is due
#                             (default 200000)
#   auto-compact=on|off       off blocks (default on). Keys and values are
#                             trimmed and case-folded; any other auto-compact
#                             value blocks the gate (reason=config).
# Blank lines and lines starting with # are ignored; an unusable numeric value
# keeps its default.
#
# A DUE SESSION is idle for at least idle-seconds and not past
# deadline-seconds, holds at least min-context-tokens of context (the last
# request's input + cache_read + cache_creation usage in its transcript), has
# not been compacted in this idle episode, and passes the pre-send rechecks.
# Unknown or unreadable idle or token state is not due. When idle-seconds is
# not less than deadline-seconds, the window is empty: a warn names both
# values and the session stays not due. fm_warm_compact_decide names the
# first guard; the actions below act only on "due".
#
# PRE-SEND RECHECKS, immediately before acting: the same turn is complete
# (agent idle), nothing is queued (composer empty), the launched Claude
# account still matches the home pin, no open dispatch-log goal is waiting
# (received or queued), and auto-compact is not reported disabled. A busy,
# unknown, or pending composer never types and never queues. An unknown
# harness, or a --harness that disagrees with the lock, is blocked. In-flight
# ships and scouts in their own copies are not a block: they do not share this
# conversation. Native compact targets live conversation context only, never
# durable memory files.
#
# THE PRIMARY. Native compact is Claude only. It types /compact through the
# backend's verified submit primitive (fm_backend_send_text_submit, the one
# the away-mode daemon injects through). The public command authorizes the
# caller as lock owner or watcher first. An unknown harness (no lock, or a
# lock pid that is not a verified harness) is blocked. It never uses raw pane
# send-text or send-keys. One attempt is recorded per idle episode, keyed on
# the transcript's last timestamp.
#
# THE ENGINE. fm_warm_compact_engine resumes the engine conversation with
# /compact as a bounded headless turn (fm_supervision_engine_turn).
#
# A compaction is internal housekeeping: these functions print one verdict
# word, or one decision line from the public command, and write nothing the
# operator sees as an outcome.

FM_WARM_COMPACT_TTL_DEFAULT=3600
FM_WARM_COMPACT_MIN_DEFAULT=200000
FM_WARM_COMPACT_ENGINE_TIMEOUT_DEFAULT=300

# fm_warm_compact_config <config-dir>: succeed and set FM_WARM_COMPACT_IDLE,
# FM_WARM_COMPACT_DEADLINE, FM_WARM_COMPACT_MIN, and FM_WARM_COMPACT_AUTO when
# the home opted in; fail when it did not.
# fm_warm_compact_trim <text>: print text with leading and trailing ASCII
# whitespace removed.
fm_warm_compact_trim() {
  local s=$1
  s=${s#"${s%%[![:space:]]*}"}
  s=${s%"${s##*[![:space:]]}"}
  printf '%s' "$s"
}

# fm_warm_compact_fold <text>: print trimmed, ASCII-lowercased text.
fm_warm_compact_fold() {
  fm_warm_compact_trim "$1" | tr '[:upper:]' '[:lower:]'
}

fm_warm_compact_config() {
  local file=$1/warm-compact line key value ttl idle_set='' deadline_set='' min_set=''
  [ -f "$file" ] || return 1
  ttl=$FM_WARM_COMPACT_TTL_DEFAULT
  FM_WARM_COMPACT_AUTO=on
  while IFS= read -r line || [ -n "$line" ]; do
    line=$(fm_warm_compact_trim "$line")
    [ -n "$line" ] || continue
    case "$line" in \#*) continue ;; esac
    key=$(fm_warm_compact_fold "${line%%=*}")
    value=$(fm_warm_compact_trim "${line#*=}")
    case "$key" in
      auto-compact)
        value=$(fm_warm_compact_fold "$value")
        case "$value" in
          on | off) FM_WARM_COMPACT_AUTO=$value ;;
          *) FM_WARM_COMPACT_AUTO=config ;;
        esac
        continue
        ;;
    esac
    case "$value" in '' | 0* | *[!0-9]*) continue ;; esac
    case "$key" in
      cache-ttl-seconds) ttl=$value ;;
      idle-seconds) idle_set=$value ;;
      deadline-seconds) deadline_set=$value ;;
      min-context-tokens) min_set=$value ;;
    esac
  done < "$file"
  if [ -n "$idle_set" ]; then
    FM_WARM_COMPACT_IDLE=$idle_set
  else
    FM_WARM_COMPACT_IDLE=$((ttl * 9 / 10))
  fi
  if [ -n "$deadline_set" ]; then
    FM_WARM_COMPACT_DEADLINE=$deadline_set
  else
    FM_WARM_COMPACT_DEADLINE=$((ttl * 58 / 60))
  fi
  if [ -n "$min_set" ]; then
    FM_WARM_COMPACT_MIN=$min_set
  else
    FM_WARM_COMPACT_MIN=$FM_WARM_COMPACT_MIN_DEFAULT
  fi
  if [ "$FM_WARM_COMPACT_IDLE" -ge "$FM_WARM_COMPACT_DEADLINE" ]; then
    printf 'fm-warm-compact: idle-seconds=%s is not less than deadline-seconds=%s\n' \
      "$FM_WARM_COMPACT_IDLE" "$FM_WARM_COMPACT_DEADLINE" >&2
  fi
  return 0
}

# fm_warm_compact_context_tokens <transcript>: print the context size of the
# transcript's last request, or nothing when it cannot be read or a compaction
# followed it, because that request no longer describes the context.
fm_warm_compact_context_tokens() {
  local transcript=$1
  [ -r "$transcript" ] || return 1
  tail -n 400 "$transcript" 2>/dev/null | jq -R -r '
      fromjson?
      | if .type == "system" and .subtype == "compact_boundary" then ""
        else select(.type == "assistant") | .message.usage // empty
          | select(type == "object")
          | (.input_tokens // 0) + (.cache_read_input_tokens // 0) + (.cache_creation_input_tokens // 0)
        end
    ' 2>/dev/null | tail -n 1
}

# fm_warm_compact_last_stamp <transcript>: print the last assistant or
# turn_ended timestamp, or nothing when that time cannot be read.
fm_warm_compact_last_stamp() {
  local transcript=$1
  [ -r "$transcript" ] || return 1
  tail -n 200 "$transcript" 2>/dev/null | jq -R -r '
    fromjson? | select(.type? == "turn_ended" or .type? == "assistant") | .timestamp // empty
  ' 2>/dev/null | awk 'NF { last=$0 } END { if (last != "") print last }'
}

# fm_warm_compact_idle_seconds <transcript> [now]: print seconds since the last
# assistant or turn_ended timestamp, or nothing when that time cannot be read.
fm_warm_compact_idle_seconds() {
  local transcript=$1 now=${2:-} line stamp ts age
  line=$(fm_warm_compact_last_stamp "$transcript") || return 1
  [ -n "$line" ] || return 1
  [ -n "$now" ] || now=$(date +%s)
  case "$now" in '' | *[!0-9]*) return 1 ;; esac
  stamp=${line%%.*}
  stamp=${stamp%Z}Z
  ts=$(date -u -j -f '%Y-%m-%dT%H:%M:%SZ' "$stamp" +%s 2>/dev/null \
    || date -u -d "$stamp" +%s 2>/dev/null) || return 1
  if [ "$now" -lt "$ts" ]; then
    return 1
  fi
  age=$((now - ts))
  printf '%s\n' "$age"
}

# fm_warm_compact_launched_account <transcript>: print ordinary or the Claude
# config root that holds this transcript. Fail when that root cannot be read.
fm_warm_compact_launched_account() {
  local transcript=$1 root root_real home_claude
  [ -n "$transcript" ] || return 1
  case "$transcript" in
    */projects/*) ;;
    *) return 1 ;;
  esac
  root=${transcript%/projects/*}
  [ -n "$root" ] || return 1
  root_real=$(cd -P -- "$root" 2>/dev/null && pwd -P) || return 1
  home_claude=$(cd -P -- "${HOME:-}/.claude" 2>/dev/null && pwd -P) || home_claude=
  if [ -n "$home_claude" ] && [ "$root_real" = "$home_claude" ]; then
    printf 'ordinary\n'
  else
    printf '%s\n' "$root"
  fi
}

# fm_warm_compact_account_match <config-dir> [transcript]: print
# match|mismatch|unreadable|unknown. A transcript that is not a Claude
# projects path skips the pin. No pin is a match. The launched account is
# the transcript's Claude root, not the invoking shell's CLAUDE_CONFIG_DIR.
# Unknown launched account on a Claude transcript is unknown, never match.
fm_warm_compact_account_match() {
  local file=$1/claude-account transcript=${2:-} pin launched
  case "$transcript" in
    */projects/*)
      launched=$(fm_warm_compact_launched_account "$transcript") || { printf 'unknown\n'; return 0; }
      ;;
    *)
      printf 'match\n'
      return 0
      ;;
  esac
  [ -e "$file" ] || { printf 'match\n'; return 0; }
  [ -f "$file" ] && [ -r "$file" ] || { printf 'unreadable\n'; return 0; }
  IFS= read -r pin < "$file" || true
  pin=${pin%$'\r'}
  case "$pin" in
    '' | *[[:cntrl:]]*) printf 'unreadable\n'; return 0 ;;
    ordinary | /*) ;;
    *) printf 'unreadable\n'; return 0 ;;
  esac
  if [ "$pin" = "$launched" ]; then
    printf 'match\n'
  else
    printf 'mismatch\n'
  fi
}

# fm_warm_compact_dispatches_open <state-dir>: print 1 when dispatch-log.tsv
# has a goal whose latest state is received or queued, else 0. A missing log
# is 0, not unknown. Delegates to bin/fm-dispatch-log.sh open.
fm_warm_compact_dispatches_open() {
  local state=$1 bin out rc=0
  bin=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
  out=$(FM_STATE_OVERRIDE="$state" "$bin/fm-dispatch-log.sh" open 2>/dev/null) || rc=$?
  if [ "$rc" -ne 0 ] || [ -n "$out" ]; then
    printf '1\n'
  else
    printf '0\n'
  fi
}

# fm_warm_compact_harness_known <name>: succeed for a verified adapter name.
# The list is fm_control_harnesses in bin/fm-control-lib.sh.
fm_warm_compact_harness_known() {
  case "$1" in
    claude | codex | opencode | pi | pi-signed | grok | kimi | cursor | gemini | muse | rovo | omp | agy | devin | commandcode | polytoken | cortex | droid | kiro | hermes) return 0 ;;
    *) return 1 ;;
  esac
}

# fm_warm_compact_lock_harness <pid>: print the verified harness of that pid,
# or unknown when the pid is missing or is not a harness.
fm_warm_compact_lock_harness() {
  local pid=$1 bin verdict name
  case "$pid" in
    '' | *[!0-9]*) printf 'unknown\n'; return 0 ;;
  esac
  bin=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
  verdict=$("$bin/fm-harness.sh" process "$pid" 2>/dev/null || true)
  name=${verdict##* }
  if fm_warm_compact_harness_known "$name"; then
    printf '%s\n' "$name"
  else
    printf 'unknown\n'
  fi
}

# fm_warm_compact_detected_harness <state-dir>: print the lock holder's verified
# harness, or unknown. Under FM_TEST_SEAM=1, FM_WARM_COMPACT_LOCK_HARNESS fills
# this when that variable is set.
fm_warm_compact_detected_harness() {
  local state=$1 pid
  if [ "${FM_TEST_SEAM:-}" = 1 ] && [ -n "${FM_WARM_COMPACT_LOCK_HARNESS+x}" ]; then
    printf '%s\n' "${FM_WARM_COMPACT_LOCK_HARNESS:-unknown}"
    return 0
  fi
  pid=$(cat "$state/.lock" 2>/dev/null || true)
  fm_warm_compact_lock_harness "$pid"
}

# fm_warm_compact_resolve_harness <detected> [override]: print
# <harness><tab><ok|mismatch>. An override fills in only when detected is
# unknown. A known override that disagrees with detected is mismatch.
fm_warm_compact_resolve_harness() {
  local detected=$1 override=${2:-}
  if ! fm_warm_compact_harness_known "$detected"; then
    detected=unknown
  fi
  if [ -z "$override" ]; then
    printf '%s\tok\n' "$detected"
    return 0
  fi
  if ! fm_warm_compact_harness_known "$override"; then
    override=unknown
  fi
  if [ "$detected" = unknown ]; then
    printf '%s\tok\n' "$override"
    return 0
  fi
  if [ "$override" = "$detected" ]; then
    printf '%s\tok\n' "$detected"
    return 0
  fi
  printf '%s\tmismatch\n' "$detected"
}

# fm_warm_compact_action <harness> <host>: print compact, none, or unknown.
# host is captain|engine|secondmate. The engine conversation is always compact.
# Native compact is Claude only.
fm_warm_compact_action() {
  local harness=$1 host=$2
  if [ "$host" = engine ] || [ "$harness" = claude ]; then
    printf 'compact\n'
  elif fm_warm_compact_harness_known "$harness"; then
    printf 'none\n'
  else
    printf 'unknown\n'
  fi
}

# fm_warm_compact_decide <enabled 0|1> <idle> <tokens> <compacted 0|1>
#   <idle-min> <deadline> <tokens-min>
#   <busy> <composer> <account> <dispatches 0|1> <auto-compact>
# prints <decision>\t<reason> where decision is due|not-due|blocked.
# Unknown or unreadable idle or tokens are not due. A disabled auto-compact
# value, any auto-compact other than on or off, a non-idle agent, a non-empty
# composer, an account mismatch, an unreadable pin, an unknown launched
# account, or an open dispatch is blocked.
# There is no workspace-asleep source in this repo, so that ADE recheck is
# not a guard here.
fm_warm_compact_decide() {
  local enabled=$1 idle=$2 tokens=$3 compacted=$4
  local idle_min=$5 deadline=$6 tokens_min=$7
  local busy=$8 composer=$9 account=${10} dispatches=${11} auto=${12}
  if [ "$enabled" != 1 ]; then
    printf 'not-due\toff\n'
    return 0
  fi
  auto=$(fm_warm_compact_fold "$auto")
  case "$auto" in
    on) ;;
    off)
      printf 'blocked\tdisabled\n'
      return 0
      ;;
    *)
      printf 'blocked\tconfig\n'
      return 0
      ;;
  esac
  if [ "$compacted" = 1 ]; then
    printf 'not-due\tepisode\n'
    return 0
  fi
  case "$idle" in
    '' | *[!0-9]*) printf 'not-due\tstale\n'; return 0 ;;
  esac
  case "$idle_min" in
    '' | *[!0-9]*) printf 'not-due\tstale\n'; return 0 ;;
  esac
  case "$deadline" in
    '' | *[!0-9]*) printf 'not-due\tstale\n'; return 0 ;;
  esac
  if [ "$idle_min" -ge "$deadline" ]; then
    printf 'not-due\twindow\n'
    return 0
  fi
  if [ "$idle" -lt "$idle_min" ]; then
    printf 'not-due\tyoung\n'
    return 0
  fi
  if [ "$idle" -gt "$deadline" ]; then
    printf 'not-due\tdeadline\n'
    return 0
  fi
  case "$tokens" in
    '' | *[!0-9]*) printf 'not-due\tsmall\n'; return 0 ;;
  esac
  case "$tokens_min" in
    '' | *[!0-9]*) printf 'not-due\tstale\n'; return 0 ;;
  esac
  if [ "$tokens" -lt "$tokens_min" ]; then
    printf 'not-due\tsmall\n'
    return 0
  fi
  if [ "$busy" != idle ]; then
    printf 'blocked\tbusy\n'
    return 0
  fi
  if [ "$composer" != empty ]; then
    printf 'blocked\tcomposer\n'
    return 0
  fi
  if [ "$account" = unknown ]; then
    printf 'blocked\taccount-unknown\n'
    return 0
  fi
  if [ "$account" != match ]; then
    printf 'blocked\taccount\n'
    return 0
  fi
  if [ "$dispatches" != 0 ]; then
    printf 'blocked\tdispatches\n'
    return 0
  fi
  printf 'due\tidle-window\n'
}

# fm_warm_compact_verdict <config-dir> <idle-seconds> <context-tokens> <compacted 0|1>
# prints off|episode|stale|young|deadline|window|small|due. Busy and composer stay
# with the caller that can observe the endpoint.
fm_warm_compact_verdict() {
  local config=$1 idle=$2 tokens=$3 compacted=$4 pair decision reason
  fm_warm_compact_config "$config" || { printf 'off\n'; return 0; }
  pair=$(fm_warm_compact_decide 1 "$idle" "$tokens" "$compacted" \
    "$FM_WARM_COMPACT_IDLE" "$FM_WARM_COMPACT_DEADLINE" "$FM_WARM_COMPACT_MIN" \
    idle empty match 0 "${FM_WARM_COMPACT_AUTO:-on}")
  decision=${pair%%$'\t'*}
  reason=${pair#*$'\t'}
  if [ "$decision" = due ]; then
    printf 'due\n'
  else
    printf '%s\n' "$reason"
  fi
}

# fm_warm_compact_episode_done <state-dir> <stamp>: succeed when this idle
# episode already recorded an attempt.
fm_warm_compact_episode_done() {
  local state=$1 stamp=$2
  [ -n "$stamp" ] || return 1
  [ "$(sed -n 's/^stamp=//p' "$state/.warm-compact-episode" 2>/dev/null | head -n 1)" = "$stamp" ]
}

# fm_warm_compact_episode_mark <state-dir> <stamp>: record one attempt for
# this idle episode.
fm_warm_compact_episode_mark() {
  local state=$1 stamp=$2 tmp
  [ -n "$state" ] && [ -n "$stamp" ] || return 1
  mkdir -p "$state" || return 1
  tmp=$(mktemp "$state/.warm-compact-episode.XXXXXX") || return 1
  printf 'stamp=%s\n' "$stamp" > "$tmp" && mv -f "$tmp" "$state/.warm-compact-episode"
}

# fm_warm_compact_note_attempt <state-dir> <stamp> <result>: mark the episode
# for a sent or failed native compact. Unauthorized, dry-run, and lock misses
# do not mark.
fm_warm_compact_note_attempt() {
  local state=$1 stamp=$2 result=$3
  case "$result" in
    sent | failed)
      [ -n "$state" ] && [ "$state" != /nonexistent ] && [ -n "$stamp" ] || return 0
      fm_warm_compact_episode_mark "$state" "$stamp" || true
      ;;
  esac
}

# fm_warm_compact_actor_authorized: succeed when the caller is the session lock
# owner or its watcher. Under FM_TEST_SEAM=1, FM_WARM_COMPACT_AUTHORIZED=1|0
# is the verdict.
fm_warm_compact_actor_authorized() {
  local home=${FM_HOME:-} state bin
  if [ "${FM_TEST_SEAM:-}" = 1 ]; then
    case "${FM_WARM_COMPACT_AUTHORIZED:-}" in
      1) return 0 ;;
      0) return 1 ;;
    esac
  fi
  [ -n "$home" ] || return 1
  state=${FM_STATE_OVERRIDE:-$home/state}
  bin=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
  # shellcheck source=bin/fm-session-lock-lib.sh
  . "$bin/fm-session-lock-lib.sh"
  fm_session_lock_handoff_actor_authorized "$state" "$home" "$bin/fm-watch.sh"
}

# fm_warm_compact_act_lock <state-dir>: mkdir-exclusive lock around one act.
# A stale lock whose pid is not alive is taken over.
fm_warm_compact_act_lock() {
  local dir=$1/.warm-compact-act.lock pid
  [ -n "$1" ] && [ "$1" != /nonexistent ] || return 1
  mkdir -p "$1" || return 1
  if mkdir "$dir" 2>/dev/null; then
    printf '%s\n' $$ > "$dir/pid"
    return 0
  fi
  pid=$(cat "$dir/pid" 2>/dev/null || true)
  case "$pid" in
    '' | *[!0-9]*) ;;
    *)
      if kill -0 "$pid" 2>/dev/null; then
        return 1
      fi
      ;;
  esac
  rm -rf "$dir"
  mkdir "$dir" 2>/dev/null || return 1
  printf '%s\n' $$ > "$dir/pid"
}

# fm_warm_compact_act_unlock <state-dir>
fm_warm_compact_act_unlock() {
  [ -n "$1" ] && [ "$1" != /nonexistent ] || return 0
  rm -rf "$1/.warm-compact-act.lock"
}

# fm_warm_compact_run_compact <backend> <target> <state-dir> <stamp>
# prints sent|failed|locked. Marks the episode on sent or failed.
fm_warm_compact_run_compact() {
  local backend=$1 target=$2 state=$3 stamp=$4 result
  if ! fm_warm_compact_act_lock "$state"; then
    printf 'locked\n'
    return 0
  fi
  if [ "$(fm_backend_send_text_submit "$backend" "$target" /compact 3 0.4 0.4 2>/dev/null)" = empty ]; then
    result=sent
  else
    result=failed
  fi
  fm_warm_compact_note_attempt "$state" "$stamp" "$result"
  fm_warm_compact_act_unlock "$state"
  printf '%s\n' "$result"
}

# fm_warm_compact_recheck <backend> <target> <config-dir> <state-dir> <harness> <transcript>
# prints the first blocked reason after a due verdict, or due when every
# pre-send guard still holds. Call immediately before acting. harness is
# accepted for caller compatibility and is not used for the account pin.
fm_warm_compact_recheck() {
  local backend=$1 target=$2 config=$3 state=$4 transcript=${6:-}
  local busy composer account dispatches auto pair decision reason
  busy=$(fm_backend_busy_state "$backend" "$target" 2>/dev/null || printf unknown)
  composer=$(fm_backend_composer_state "$backend" "$target" 2>/dev/null || printf unknown)
  account=$(fm_warm_compact_account_match "$config" "$transcript")
  dispatches=$(fm_warm_compact_dispatches_open "$state")
  auto=${FM_WARM_COMPACT_AUTO:-on}
  pair=$(fm_warm_compact_decide 1 1 1 0 0 2 1 "$busy" "$composer" "$account" "$dispatches" "$auto")
  decision=${pair%%$'\t'*}
  reason=${pair#*$'\t'}
  if [ "$decision" = blocked ]; then
    printf '%s\n' "$reason"
  else
    printf 'due\n'
  fi
}

# fm_warm_compact_primary <config-dir> <backend> <target> <idle-seconds> <transcript> <compacted 0|1> [harness] [host] [dry 0|1]
# prints off|episode|stale|young|deadline|window|small|busy|composer|account|
# account-unknown|dispatches|disabled|config|harness-unknown|sent|failed|dry-run.
# "sent" and "failed" mean an action was attempted, so this function marks the
# episode. host defaults to captain. harness defaults to claude so existing
# callers keep native /compact. The Stop park tick is the session itself and
# does not re-check lock ownership here; the public command does.
fm_warm_compact_primary() {
  local config=$1 backend=$2 target=$3 idle=$4 transcript=$5 compacted=$6
  local harness=${7:-claude} host=${8:-captain} dry=${9:-0}
  local tokens verdict action result stamp state
  state=${STATE:-${FM_STATE_OVERRIDE:-}}
  stamp=$(fm_warm_compact_last_stamp "$transcript") || stamp=
  if [ "$compacted" != 1 ] && [ -n "$stamp" ] && [ -n "$state" ] \
    && fm_warm_compact_episode_done "$state" "$stamp"; then
    compacted=1
  fi
  tokens=$(fm_warm_compact_context_tokens "$transcript")
  verdict=$(fm_warm_compact_verdict "$config" "$idle" "$tokens" "$compacted")
  if [ "$verdict" != due ]; then printf '%s\n' "$verdict"; return 0; fi
  [ -n "$state" ] || state=/nonexistent
  verdict=$(fm_warm_compact_recheck "$backend" "$target" "$config" "$state" "$harness" "$transcript")
  if [ "$verdict" != due ]; then printf '%s\n' "$verdict"; return 0; fi
  action=$(fm_warm_compact_action "$harness" "$host")
  if [ "$action" != compact ]; then
    if [ "$action" = unknown ]; then
      printf 'harness-unknown\n'
    else
      printf 'due\n'
    fi
    return 0
  fi
  if [ "$dry" = 1 ]; then printf 'dry-run\n'; return 0; fi
  result=$(fm_warm_compact_run_compact "$backend" "$target" "$state" "$stamp")
  if [ "$result" = locked ]; then
    printf 'episode\n'
    return 0
  fi
  printf '%s\n' "$result"
}

# fm_warm_compact_engine_transcript <session-id>: print the engine
# conversation's transcript path, or fail when none exists.
fm_warm_compact_engine_transcript() {
  local session=$1 root=${CLAUDE_CONFIG_DIR:-$HOME/.claude}/projects dir
  case "$session" in '' | */* | *..*) return 1 ;; esac
  for dir in "$root"/*/; do
    [ -f "$dir$session.jsonl" ] || continue
    printf '%s\n' "$dir$session.jsonl"
    return 0
  done
  return 1
}

# fm_warm_compact_engine <config-dir> <idle-seconds> <session> <engine> <model> <prompt-file> <compacted 0|1> [pid-file]
# prints off|episode|stale|young|deadline|small|disabled|compacted|failed. Needs
# fm-supervision-engine-lib.sh sourced and STATE set.
fm_warm_compact_engine() {
  local config=$1 idle=$2 session=$3 engine=$4 model=$5 prompt=$6 compacted=$7 pid_file=${8:-}
  local transcript tokens verdict msg result errors rc
  transcript=$(fm_warm_compact_engine_transcript "$session") || transcript=
  tokens=$(fm_warm_compact_context_tokens "$transcript")
  verdict=$(fm_warm_compact_verdict "$config" "$idle" "$tokens" "$compacted")
  if [ "$verdict" != due ]; then printf '%s\n' "$verdict"; return 0; fi
  if [ "${FM_WARM_COMPACT_AUTO:-on}" = off ]; then printf 'disabled\n'; return 0; fi
  # shellcheck disable=SC2153 # STATE is the sourcing host's state directory.
  msg=$(mktemp "$STATE/.supervision-host-warm.msg.XXXXXX") || { printf 'failed\n'; return 0; }
  result=$(mktemp "$STATE/.supervision-host-warm.result.XXXXXX") || { rm -f "$msg"; printf 'failed\n'; return 0; }
  errors=$(mktemp "$STATE/.supervision-host-warm.err.XXXXXX") || { rm -f "$msg" "$result"; printf 'failed\n'; return 0; }
  printf '/compact' > "$msg"
  rc=0
  fm_supervision_engine_turn "$engine" "$model" "$prompt" "$msg" "$session" resume \
    "${FM_WARM_COMPACT_ENGINE_TIMEOUT:-$FM_WARM_COMPACT_ENGINE_TIMEOUT_DEFAULT}" "$result" "$errors" "$pid_file" || rc=$?
  if [ "$rc" -eq 0 ] && [ "$(fm_supervision_engine_result "$engine" "$result" | sed -n 's/^error=\([01]\).*/\1/p')" = 0 ]; then
    printf 'compacted\n'
  else
    printf 'failed\n'
  fi
  rm -f "$msg" "$result" "$errors"
}

# fm_warm_compact_line <host> <decision> <reason> <action> [result]
# prints the public one-line report.
fm_warm_compact_line() {
  local host=$1 decision=$2 reason=$3 action=$4 result=${5:-}
  if [ -n "$result" ]; then
    printf 'warm-compact host=%s decision=%s reason=%s action=%s result=%s\n' \
      "$host" "$decision" "$reason" "$action" "$result"
  else
    printf 'warm-compact host=%s decision=%s reason=%s action=%s\n' \
      "$host" "$decision" "$reason" "$action"
  fi
}
