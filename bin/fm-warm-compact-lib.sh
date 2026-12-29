#!/usr/bin/env bash
# fm-warm-compact-lib.sh - idle warm-cache compaction for a captain session
# and the supervision host's engine conversation (one owner of both).
#
# Sourced, never executed. The supervision host (bin/fm-supervision-host.sh)
# calls it while it is parked. bin/fm-warm-compact.sh is the public check and
# dry-run. docs/configuration.md "Warm-cache compaction" owns the home gate,
# the due window, and the pre-send guards.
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
# Age after which an empty-pid lock or leftover takeover guard may be
# reclaimed. Age is eligibility, not proof the holder is gone. Guard reclaim
# is a unique mv; /compact is once per episode because of the stamp claim.
FM_WARM_COMPACT_LOCK_STALE_SECS=5
# A lock whose pid is still alive is treated as stale when the lock directory
# is this old, because the pid may have been reused after SIGKILL. The stamp
# claim still makes /compact unique.
FM_WARM_COMPACT_LOCK_LIVE_MAX_SECS=300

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

# fm_warm_compact_plain_int <text>: succeed for 1-10 decimal digits with no
# leading zero, so later [ -lt ] never sees a value outside bash integer range.
fm_warm_compact_plain_int() {
  case "$1" in
    '' | 0 | 0* | *[!0-9]*) return 1 ;;
  esac
  [ "${#1}" -le 10 ]
}

# fm_warm_compact_uint <text>: succeed for at most 10 decimal digits, including
# 0, so later [ -lt ] never overflows. Observed idle and token counts use this.
fm_warm_compact_uint() {
  case "$1" in
    '' | *[!0-9]*) return 1 ;;
  esac
  [ "${#1}" -le 10 ]
}

# fm_warm_compact_config <config-dir>: succeed and set FM_WARM_COMPACT_IDLE,
# FM_WARM_COMPACT_DEADLINE, FM_WARM_COMPACT_MIN, and FM_WARM_COMPACT_AUTO when
# the home opted in; fail when it did not. A numeric key whose value is not
# 1-10 plain digits keeps its default, except an all-digit value longer than
# 10 digits blocks the gate (FM_WARM_COMPACT_AUTO=config). Does not print.
fm_warm_compact_config() {
  local file=$1/warm-compact line key value ttl idle_set='' deadline_set='' min_set=''
  [ -f "$file" ] && [ -r "$file" ] || return 1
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
          on | off)
            [ "$FM_WARM_COMPACT_AUTO" = config ] || FM_WARM_COMPACT_AUTO=$value
            ;;
          *) FM_WARM_COMPACT_AUTO=config ;;
        esac
        continue
        ;;
    esac
    if ! fm_warm_compact_plain_int "$value"; then
      case "$value" in
        *[!0-9]* | '' | 0 | 0*) continue ;;
        *)
          case "$FM_WARM_COMPACT_AUTO" in
            off) ;;
            *) FM_WARM_COMPACT_AUTO=config ;;
          esac
          continue
          ;;
      esac
    fi
    case "$key" in
      cache-ttl-seconds) ttl=$value ;;
      idle-seconds) idle_set=$value ;;
      deadline-seconds) deadline_set=$value ;;
      min-context-tokens) min_set=$value ;;
    esac
  done < "$file" 2>/dev/null || return 1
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
  return 0
}

# fm_warm_compact_window_warn: print the inverted idle/deadline warning to
# stderr. Callers that must not write to a captured output file, such as the
# Stop park tick, skip this.
fm_warm_compact_window_warn() {
  if fm_warm_compact_plain_int "${FM_WARM_COMPACT_IDLE:-}" \
    && fm_warm_compact_plain_int "${FM_WARM_COMPACT_DEADLINE:-}" \
    && [ "$FM_WARM_COMPACT_IDLE" -ge "$FM_WARM_COMPACT_DEADLINE" ]; then
    printf 'fm-warm-compact: idle-seconds=%s is not less than deadline-seconds=%s\n' \
      "$FM_WARM_COMPACT_IDLE" "$FM_WARM_COMPACT_DEADLINE" >&2
  fi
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
# fm_warm_compact_stamp_epoch <stamp>: print the epoch second for an ISO
# timestamp, or fail when it cannot be parsed.
fm_warm_compact_stamp_epoch() {
  local line=$1 stamp ts
  [ -n "$line" ] || return 1
  stamp=${line%%.*}
  stamp=${stamp%Z}Z
  ts=$(date -u -j -f '%Y-%m-%dT%H:%M:%SZ' "$stamp" +%s 2>/dev/null \
    || date -u -d "$stamp" +%s 2>/dev/null) || return 1
  printf '%s\n' "$ts"
}

fm_warm_compact_idle_seconds() {
  local transcript=$1 now=${2:-} line ts age
  line=$(fm_warm_compact_last_stamp "$transcript") || return 1
  [ -n "$now" ] || now=$(date +%s)
  case "$now" in '' | *[!0-9]*) return 1 ;; esac
  ts=$(fm_warm_compact_stamp_epoch "$line") || return 1
  if [ "$now" -lt "$ts" ]; then
    return 1
  fi
  age=$((now - ts))
  printf '%s\n' "$age"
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
# Defers to fm_control_harness_supported in bin/fm-control-lib.sh.
fm_warm_compact_harness_known() {
  local bin
  if ! command -v fm_control_harness_supported >/dev/null 2>&1; then
    bin=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
    # shellcheck source=bin/fm-control-lib.sh
    . "$bin/fm-control-lib.sh"
  fi
  fm_control_harness_supported "$1"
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
#   <busy> <composer> <dispatches 0|1> <auto-compact>
# prints <decision>\t<reason> where decision is due|not-due|blocked.
# Unknown or unreadable idle or tokens are not due. A disabled auto-compact
# value, any auto-compact other than on or off, a non-idle agent, a non-empty
# composer, or an open dispatch is blocked.
# There is no workspace-asleep source in this repo, so that ADE recheck is
# not a guard here.
fm_warm_compact_decide() {
  local enabled=$1 idle=$2 tokens=$3 compacted=$4
  local idle_min=$5 deadline=$6 tokens_min=$7
  local busy=$8 composer=$9 dispatches=${10} auto=${11}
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
  if ! fm_warm_compact_uint "$idle" || ! fm_warm_compact_uint "$idle_min" \
    || ! fm_warm_compact_uint "$deadline"; then
    printf 'not-due\tstale\n'
    return 0
  fi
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
  if ! fm_warm_compact_uint "$tokens"; then
    printf 'not-due\tsmall\n'
    return 0
  fi
  if ! fm_warm_compact_uint "$tokens_min"; then
    printf 'not-due\tstale\n'
    return 0
  fi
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
    idle empty 0 "${FM_WARM_COMPACT_AUTO:-on}")
  decision=${pair%%$'\t'*}
  reason=${pair#*$'\t'}
  if [ "$decision" = due ]; then
    printf 'due\n'
  else
    printf '%s\n' "$reason"
  fi
}

# fm_warm_compact_episode_claim_dir <state-dir> <stamp>: print the claim path,
# or fail when the stamp cannot be a directory name.
fm_warm_compact_episode_claim_dir() {
  local state=$1 stamp=$2
  case "$stamp" in
    '' | *'/'* | *'..'* | *$'\n'*) return 1 ;;
  esac
  printf '%s/.warm-compact-episode.%s\n' "$state" "$stamp"
}

# fm_warm_compact_episode_done <state-dir> <stamp>: succeed when this idle
# episode already has a claim directory.
fm_warm_compact_episode_done() {
  local state=$1 stamp=$2 dir
  [ -n "$stamp" ] || return 1
  dir=$(fm_warm_compact_episode_claim_dir "$state" "$stamp") || return 1
  [ -d "$dir" ]
}

# fm_warm_compact_episode_claim <state-dir> <stamp>: exclusive episode claim.
# A noclobber file arbitrates even if mkdir reports success to two creators
# (uutils coreutils 0.10.0); the directory remains the episode-done marker.
fm_warm_compact_episode_claim() {
  local state=$1 stamp=$2 dir
  dir=$(fm_warm_compact_episode_claim_dir "$state" "$stamp") || return 1
  mkdir -p "$state" || return 1
  mkdir "$dir" 2>/dev/null || return 1
  (set -C; : > "$dir/claimed") 2>/dev/null
}

# fm_warm_compact_episode_prune <state-dir>: remove claim directories older
# than 30 days.
fm_warm_compact_episode_prune() {
  local state=$1
  [ -n "$state" ] && [ "$state" != /nonexistent ] || return 0
  find "$state" -maxdepth 1 -name '.warm-compact-episode.*' -type d -mtime +30 \
    -exec rm -rf {} + 2>/dev/null || true
}

# fm_warm_compact_actor_authorized: succeed when the caller is the session
# lock owner. Under FM_TEST_SEAM=1, FM_WARM_COMPACT_AUTHORIZED=1|0 is the
# verdict.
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
  fm_session_lock_owned_by_self "$state"
}

# fm_warm_compact_lock_is_stale <lock-dir>: succeed when the lock is dead-pid,
# an empty pid aged at least FM_WARM_COMPACT_LOCK_STALE_SECS, or a live pid
# whose lock directory is older than FM_WARM_COMPACT_LOCK_LIVE_MAX_SECS.
fm_warm_compact_lock_is_stale() {
  local dir=$1 pid mtime now
  pid=$(cat "$dir/pid" 2>/dev/null || true)
  case "$pid" in
    '' | *[!0-9]*)
      mtime=$(stat -c %Y "$dir" 2>/dev/null || stat -f %m "$dir" 2>/dev/null) || return 1
      now=$(date +%s)
      case "$mtime" in '' | *[!0-9]*) return 1 ;; esac
      [ "$((now - mtime))" -ge "$FM_WARM_COMPACT_LOCK_STALE_SECS" ]
      ;;
    *)
      if ! kill -0 "$pid" 2>/dev/null; then
        return 0
      fi
      mtime=$(stat -c %Y "$dir" 2>/dev/null || stat -f %m "$dir" 2>/dev/null) || return 1
      now=$(date +%s)
      case "$mtime" in '' | *[!0-9]*) return 1 ;; esac
      [ "$((now - mtime))" -ge "$FM_WARM_COMPACT_LOCK_LIVE_MAX_SECS" ]
      ;;
  esac
}

# fm_warm_compact_act_guard_acquire <guard-dir>: mkdir-exclusive takeover
# guard. Age is eligibility to reclaim a leftover, not proof the holder is
# gone. Reclaim moves that leftover to a unique name, re-stats it, and
# gives up when it is still younger than the stale bound. The send is once
# per episode because of the stamp claim, not because of this guard.
fm_warm_compact_act_guard_acquire() {
  local guard=$1 mtime now stale
  if mkdir "$guard" 2>/dev/null; then
    return 0
  fi
  mtime=$(stat -c %Y "$guard" 2>/dev/null || stat -f %m "$guard" 2>/dev/null) || return 1
  now=$(date +%s)
  case "$mtime" in '' | *[!0-9]*) return 1 ;; esac
  if [ "$((now - mtime))" -lt "$FM_WARM_COMPACT_LOCK_STALE_SECS" ]; then
    return 1
  fi
  stale=$guard.reclaim.${BASHPID:-$$}.$RANDOM.$RANDOM
  mv "$guard" "$stale" 2>/dev/null || return 1
  mtime=$(stat -c %Y "$stale" 2>/dev/null || stat -f %m "$stale" 2>/dev/null) || {
    rm -rf "$stale" 2>/dev/null
    return 1
  }
  now=$(date +%s)
  case "$mtime" in '' | *[!0-9]*) rm -rf "$stale" 2>/dev/null; return 1 ;; esac
  if [ "$((now - mtime))" -lt "$FM_WARM_COMPACT_LOCK_STALE_SECS" ]; then
    mv "$stale" "$guard" 2>/dev/null || rm -rf "$stale" 2>/dev/null
    return 1
  fi
  rm -rf "$stale" 2>/dev/null
  mkdir "$guard" 2>/dev/null
}

# fm_warm_compact_act_guard_release <guard-dir>
fm_warm_compact_act_guard_release() {
  rm -rf "$1" 2>/dev/null
}

# fm_warm_compact_act_lock <state-dir>: mkdir-exclusive lock around one act.
# A live lock is never moved. Every mkdir or rm of the lock directory runs
# inside "$dir.takeover". A lock whose pid is not alive is taken over at once.
# An empty or unreadable pid is taken over only when the lock directory is
# older than FM_WARM_COMPACT_LOCK_STALE_SECS. Holder identity is
# ${BASHPID:-$$}: a backgrounded function shares $$ with its parent, so $$
# cannot tell two racers apart. Under FM_TEST_SEAM=1,
# FM_WARM_COMPACT_ACT_LOCK_GATE names a directory: a racer that has judged the
# lock stale writes ready.<holder> there and waits for go before taking the
# guard, so a test can prove one winner.
fm_warm_compact_act_lock() {
  local dir=$1/.warm-compact-act.lock guard=$1/.warm-compact-act.lock.takeover holder
  holder=${BASHPID:-$$}
  [ -n "$1" ] && [ "$1" != /nonexistent ] || return 1
  mkdir -p "$1" || return 1
  if [ -d "$dir" ] && ! fm_warm_compact_lock_is_stale "$dir"; then
    return 1
  fi
  if [ "${FM_TEST_SEAM:-}" = 1 ] && [ -n "${FM_WARM_COMPACT_ACT_LOCK_GATE:-}" ]; then
    mkdir -p "$FM_WARM_COMPACT_ACT_LOCK_GATE" || return 1
    : > "$FM_WARM_COMPACT_ACT_LOCK_GATE/ready.$holder"
    while [ ! -e "$FM_WARM_COMPACT_ACT_LOCK_GATE/go" ]; do
      sleep 0.02
    done
  fi
  if ! fm_warm_compact_act_guard_acquire "$guard"; then
    return 1
  fi
  if mkdir "$dir" 2>/dev/null; then
    if ! { printf '%s\n' "$holder" > "$dir/pid"; } 2>/dev/null; then
      fm_warm_compact_act_guard_release "$guard"
      return 1
    fi
    fm_warm_compact_act_guard_release "$guard"
    return 0
  fi
  if [ -d "$dir" ] && ! fm_warm_compact_lock_is_stale "$dir"; then
    fm_warm_compact_act_guard_release "$guard"
    return 1
  fi
  rm -rf "$dir" 2>/dev/null
  if ! mkdir "$dir" 2>/dev/null; then
    fm_warm_compact_act_guard_release "$guard"
    return 1
  fi
  if ! { printf '%s\n' "$holder" > "$dir/pid"; } 2>/dev/null; then
    fm_warm_compact_act_guard_release "$guard"
    return 1
  fi
  fm_warm_compact_act_guard_release "$guard"
}

# fm_warm_compact_act_unlock <state-dir>: remove the lock only when its pid
# file still names this holder (${BASHPID:-$$}). Takes the takeover guard so
# a racer cannot swap the directory between the pid read and the rm.
fm_warm_compact_act_unlock() {
  local dir guard holder seen i limit
  [ -n "$1" ] && [ "$1" != /nonexistent ] || return 0
  dir=$1/.warm-compact-act.lock
  guard=$1/.warm-compact-act.lock.takeover
  holder=${BASHPID:-$$}
  i=0
  limit=1500
  if [ "${FM_TEST_SEAM:-}" = 1 ]; then
    case "${FM_WARM_COMPACT_UNLOCK_WAIT:-}" in
      '' | *[!0-9]*) ;;
      *) limit=$FM_WARM_COMPACT_UNLOCK_WAIT ;;
    esac
  fi
  while ! fm_warm_compact_act_guard_acquire "$guard"; do
    sleep 0.02
    i=$((i + 1))
    [ "$i" -lt "$limit" ] || return 0
  done
  seen=$(cat "$dir/pid" 2>/dev/null || true)
  if [ "$seen" = "$holder" ]; then
    rm -rf "$dir" 2>/dev/null
  fi
  fm_warm_compact_act_guard_release "$guard"
}

# fm_warm_compact_run_compact <backend> <target> <state-dir> <stamp>
# prints sent|failed|locked|episode|stale. The lock keeps one typer on the
# pane. It does not make /compact unique; the stamp claim does. An empty
# or unusable stamp does not send.
fm_warm_compact_run_compact() {
  local backend=$1 target=$2 state=$3 stamp=$4 result
  if [ -z "$stamp" ]; then
    printf 'stale\n'
    return 0
  fi
  fm_warm_compact_episode_claim_dir "$state" "$stamp" >/dev/null || {
    printf 'stale\n'
    return 0
  }
  if ! fm_warm_compact_act_lock "$state"; then
    printf 'locked\n'
    return 0
  fi
  if ! fm_warm_compact_episode_claim "$state" "$stamp"; then
    fm_warm_compact_act_unlock "$state"
    printf 'episode\n'
    return 0
  fi
  if [ "$(fm_backend_send_text_submit "$backend" "$target" /compact 3 0.4 0.4 2>/dev/null)" = empty ]; then
    result=sent
  else
    result=failed
  fi
  fm_warm_compact_episode_prune "$state"
  fm_warm_compact_act_unlock "$state"
  printf '%s\n' "$result"
}

# fm_warm_compact_recheck <backend> <target> <config-dir> <state-dir> <harness> <transcript>
# prints the first blocked reason after a due verdict, or due when every
# pre-send guard still holds. Call immediately before acting.
fm_warm_compact_recheck() {
  local backend=$1 target=$2 config=$3 state=$4
  local busy composer dispatches auto pair decision reason
  busy=$(fm_backend_busy_state "$backend" "$target" 2>/dev/null || printf unknown)
  composer=$(fm_backend_composer_state "$backend" "$target" 2>/dev/null || printf unknown)
  dispatches=$(fm_warm_compact_dispatches_open "$state")
  if [ -z "$config" ] || ! fm_warm_compact_config "$config"; then
    printf 'config\n'
    return 0
  fi
  auto=${FM_WARM_COMPACT_AUTO:-on}
  pair=$(fm_warm_compact_decide 1 1 1 0 0 2 1 "$busy" "$composer" "$dispatches" "$auto")
  decision=${pair%%$'\t'*}
  reason=${pair#*$'\t'}
  if [ "$decision" = blocked ]; then
    printf '%s\n' "$reason"
  else
    printf 'due\n'
  fi
}

# fm_warm_compact_primary <config-dir> <backend> <target> <idle-seconds> <transcript> <compacted 0|1> [harness] [host] [dry 0|1]
# prints off|episode|stale|young|deadline|window|small|busy|composer|
# dispatches|disabled|config|harness-unknown|locked|sent|failed|dry-run.
# "sent" and "failed" mean an action was attempted, so this function claims
# the episode. host defaults to captain. harness defaults to claude so existing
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
  if ! fm_warm_compact_stamp_epoch "$stamp" >/dev/null; then printf 'stale\n'; return 0; fi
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
