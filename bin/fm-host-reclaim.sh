#!/usr/bin/env bash
# fm-host-reclaim.sh - report what the Treehouse pools, the no-mistakes
# validation copies and Docker hold on this host, and apply the few removals
# the owner approved for them (decision D5 of the self-cleanup plan).
# It uses no model and no agent session.
#
# Usage:
#   fm-host-reclaim.sh [report]
#       Read-only. One line per area, then one line per Treehouse pool.
#   fm-host-reclaim.sh apply
#       The actions below, one line per removal or refusal, then the report.
#   fm-host-reclaim.sh --help
#
# Report lines (key=value, one physical line each):
#   reclaim area=treehouse state=<ok|unknown|absent> pools=<n> slots=<n>
#     idle=<n> over_keep=<n> bytes=<n|unknown>
#   reclaim area=treehouse_pool pool=<dir> state=<ok|unknown> slots=<n>
#     idle=<n> over_keep=<n> [reason=<token>]
#   reclaim area=no_mistakes state=<ok|unknown|absent> bytes=<n|unknown>
#   reclaim area=docker state=<ok|unknown|absent> images=<size> containers=<size>
#     build_cache=<size> volumes=<size>
# Docker sizes are its own reclaimable figures, for example 1.2GB, as
# "docker system df" prints them. state=unknown means a probe failed or ran
# out of time and is never reported as ok; absent means the tool or folder is
# not on this host.
#
# Idle Treehouse copy: Treehouse's own status reads it as available, with no
# process inside, and its slot carries no Firstmate claim (.fm-slot-owner, see
# fm_treehouse_slot_owner_marker in bin/fm-wake-lib.sh). over_keep counts the
# idle copies beyond the two kept per pool.
#
# apply does only this, and nothing else:
#   - Treehouse: in each pool, keeps the two lowest-numbered idle copies and
#     hands each other idle copy to "treehouse destroy <path> --yes", Treehouse's
#     safe removal, which itself refuses a dirty, unmerged, unverified, in-use
#     or leased copy. Each copy prints "removed area=treehouse path=<path>" or
#     "kept area=treehouse path=<path> reason=treehouse_refused".
#   - Docker: "docker container prune -f" (stopped containers) and
#     "docker builder prune -f" (build cache), each printing
#     "removed area=docker what=<containers|build_cache> reclaimed=<size>".
#     Volumes and images are never removed.
#   - ~/.no-mistakes is report only; bin/fm-disk-reap.sh owns its copies.
#
# Locations: Treehouse pools are read from ${TREEHOUSE_ROOT:-$HOME}/.treehouse
# and no-mistakes from $HOME/.no-mistakes/worktrees. FM_RECLAIM_TREEHOUSE_ROOT
# and FM_RECLAIM_NO_MISTAKES_DIR override them.
#
# Exit status: 0 the report printed and every apply step that ran finished,
# whatever it found; 1 an apply step failed or a tool call ran out of time; 2
# usage error.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"

usage() {
  sed -n '2,/^set -u/p' "$0" | sed '$d; s/^# \{0,1\}//'
}

MODE=report
case "${1:-report}" in
  --help|-h) usage; exit 0 ;;
  report) ;;
  apply) MODE=apply ;;
  *) echo "usage: fm-host-reclaim.sh [report|apply] | --help" >&2; exit 2 ;;
esac
[ "$#" -le 1 ] || { echo "usage: fm-host-reclaim.sh [report|apply] | --help" >&2; exit 2; }

KEEP=2
TH_ROOT=${FM_RECLAIM_TREEHOUSE_ROOT:-${TREEHOUSE_ROOT:-$HOME}}
TH_POOLS="$TH_ROOT/.treehouse"
NM_DIR=${FM_RECLAIM_NO_MISTAKES_DIR:-$HOME/.no-mistakes/worktrees}
RC=0

# bytes_of <dir>: the folder's size in bytes, or unknown.
bytes_of() {
  local kb
  kb=$(fm_run_timed 120 du -sk "$1" 2>/dev/null | awk 'NR == 1 { print $1 }') || kb=
  case "$kb" in ''|*[!0-9]*) echo unknown ;; *) echo $((kb * 1024)) ;; esac
}

# pool_idle <pool-dir>: sets POOL_STATE, POOL_REASON, POOL_SLOTS and POOL_IDLE
# (newline list of idle copy paths, lowest slot number first).
pool_idle() {
  local pool=$1 first repo common json
  POOL_STATE=unknown POOL_REASON='' POOL_SLOTS=0 POOL_IDLE=''
  first=$(jq -r '.worktrees[]?.path // empty' "$pool/treehouse-state.json" 2>/dev/null \
    | while IFS= read -r p; do [ -d "$p" ] && { printf '%s\n' "$p"; break; }; done)
  if [ -z "$first" ]; then
    if jq -e '(.worktrees // []) | length == 0' "$pool/treehouse-state.json" >/dev/null 2>&1; then
      POOL_STATE=ok
    else
      POOL_REASON=no_readable_slot
    fi
    return 0
  fi
  common=$(git -C "$first" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || common=
  repo=$(dirname "$common")
  if [ -z "$common" ] || [ ! -d "$repo" ]; then
    POOL_REASON=repo_missing
    return 0
  fi
  # Run from the project's own checkout, never from a slot, so no copy reads
  # as the caller's own.
  json=$(cd "$repo" && fm_run_timed 60 treehouse status --json --root "$TH_ROOT" 2>/dev/null) || {
    POOL_REASON=status_failed
    return 0
  }
  POOL_SLOTS=$(printf '%s' "$json" | jq --arg pool "$pool/" '[.[] | select(.path | startswith($pool))] | length' 2>/dev/null) || {
    POOL_SLOTS=0 POOL_REASON=status_unreadable
    return 0
  }
  POOL_IDLE=$(printf '%s' "$json" | jq -r --arg pool "$pool/" '
    [.[] | select((.path | startswith($pool)) and .status == "available" and ((.processes // []) | length) == 0)]
    | sort_by(.name | tonumber? // 1e9) | .[].path' 2>/dev/null) || {
    POOL_IDLE='' POOL_REASON=status_unreadable
    return 0
  }
  local kept='' p
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    [ -e "$(dirname "$p")/.fm-slot-owner" ] && continue
    kept+="$p"$'\n'
  done <<< "$POOL_IDLE"
  POOL_IDLE=${kept%$'\n'}
  POOL_STATE=ok
}

count_lines() { [ -n "$1" ] && printf '%s\n' "$1" | grep -c . || echo 0; }

treehouse_pass() {  # <report|apply>
  local pass=$1 pool pools=0 slots=0 idle=0 over=0 state=ok lines='' n o p i
  if [ ! -d "$TH_POOLS" ]; then
    [ "$pass" = apply ] || echo "reclaim area=treehouse state=absent pools=0 slots=0 idle=0 over_keep=0 bytes=0"
    return 0
  fi
  if ! command -v treehouse >/dev/null 2>&1 || ! command -v jq >/dev/null 2>&1; then
    [ "$pass" = apply ] || echo "reclaim area=treehouse state=unknown pools=0 slots=0 idle=0 over_keep=0 bytes=$(bytes_of "$TH_POOLS") reason=tool_missing"
    return 0
  fi
  for pool in "$TH_POOLS"/*/; do
    pool=${pool%/}
    [ -f "$pool/treehouse-state.json" ] || continue
    pools=$((pools + 1))
    pool_idle "$pool"
    n=$(count_lines "$POOL_IDLE")
    o=$((n > KEEP ? n - KEEP : 0))
    if [ "$pass" = apply ] && [ "$POOL_STATE" = ok ] && [ "$o" -gt 0 ]; then
      i=0
      while IFS= read -r p; do
        i=$((i + 1))
        [ "$i" -gt "$KEEP" ] || continue
        fm_run_timed 300 treehouse destroy "$p" --yes --root "$TH_ROOT" >/dev/null 2>&1
        case $? in
          124) RC=1; echo "kept area=treehouse path=$p reason=timed_out" ;;
          *) if [ -e "$p" ]; then
               echo "kept area=treehouse path=$p reason=treehouse_refused"
             else
               echo "removed area=treehouse path=$p"
             fi ;;
        esac
      done <<< "$POOL_IDLE"
      continue
    fi
    [ "$POOL_STATE" = ok ] || state=unknown
    slots=$((slots + POOL_SLOTS)) idle=$((idle + n)) over=$((over + o))
    lines+="reclaim area=treehouse_pool pool=$pool state=$POOL_STATE slots=$POOL_SLOTS idle=$n over_keep=$o${POOL_REASON:+ reason=$POOL_REASON}"$'\n'
  done
  [ "$pass" = apply ] && return 0
  echo "reclaim area=treehouse state=$state pools=$pools slots=$slots idle=$idle over_keep=$over bytes=$(bytes_of "$TH_POOLS")"
  printf '%s' "$lines"
}

no_mistakes_report() {
  if [ ! -d "$NM_DIR" ]; then
    echo "reclaim area=no_mistakes state=absent bytes=0"
    return 0
  fi
  local b
  b=$(bytes_of "$NM_DIR")
  if [ "$b" = unknown ]; then
    echo "reclaim area=no_mistakes state=unknown bytes=unknown"
  else
    echo "reclaim area=no_mistakes state=ok bytes=$b"
  fi
}

docker_report() {
  local df
  if ! command -v docker >/dev/null 2>&1; then
    echo "reclaim area=docker state=absent images=0B containers=0B build_cache=0B volumes=0B"
    return 0
  fi
  if ! command -v jq >/dev/null 2>&1 \
    || ! df=$(fm_run_timed 60 docker system df --format '{{json .}}' 2>/dev/null) || [ -z "$df" ]; then
    echo "reclaim area=docker state=unknown images=unknown containers=unknown build_cache=unknown volumes=unknown"
    return 0
  fi
  get() {
    local v
    v=$(printf '%s\n' "$df" | jq -r --arg t "$1" 'select(.Type == $t) | .Reclaimable' 2>/dev/null | awk 'NR == 1 { print $1 }')
    echo "${v:-unknown}"
  }
  echo "reclaim area=docker state=ok images=$(get Images) containers=$(get Containers) build_cache=$(get 'Build Cache') volumes=$(get 'Local Volumes')"
}

docker_apply() {
  command -v docker >/dev/null 2>&1 || return 0
  fm_run_timed 30 docker info >/dev/null 2>&1 || { echo "kept area=docker what=all reason=docker_unavailable"; return 0; }
  local what out rc
  for what in containers build_cache; do
    case "$what" in
      containers) out=$(fm_run_timed 300 docker container prune -f 2>&1); rc=$? ;;
      build_cache) out=$(fm_run_timed 600 docker builder prune -f 2>&1); rc=$? ;;
    esac
    if [ "$rc" -eq 0 ]; then
      echo "removed area=docker what=$what reclaimed=$(printf '%s\n' "$out" | sed -n 's/^Total reclaimed space: *//p' | tail -n 1)"
    else
      RC=1
      echo "kept area=docker what=$what reason=prune_failed"
    fi
  done
}

if [ "$MODE" = apply ]; then
  treehouse_pass apply
  docker_apply
fi
treehouse_pass report
no_mistakes_report
docker_report
exit "$RC"
