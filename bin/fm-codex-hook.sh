#!/usr/bin/env bash
# Codex hook command for .codex/hooks.json.
#
# Windows launches each hooks.json command through PowerShell. PowerShell
# removes single quotes and starts bash. That bash runs /bin/bash -c on the
# remaining text and does not escape double quotes. Quotes, parentheses, and
# dollar substitutions are rejected before the hook body runs.
#
# The registered command is only:
#   bash bin/fm-codex-hook.sh <mode> <script>
# The hook process working directory is the repository root.
#
# Pairs:
#   session-start  fm-sessionstart-run.sh
#   pretool        fm-arm-pretool-check.sh
#   pretool        fm-cd-pretool-check.sh
#   pretool        fm-kill-pretool-check.sh
#   stop-guard     fm-turnend-guard.sh
#   stop-async     fm-codex-stop-park.sh
#
# session-start, pretool, and stop-guard read the hook JSON on stdin.
# They exit 0 without running a target when the working directory is not a
# Firstmate root, jq is missing, the target is not executable, or the tracked
# hooks.json does not name that target. stop-guard prints {} when it exits 0
# with empty target stdout. A non-zero target status is preserved, including
# empty stdout. stop-async execs the park when that script is executable in a
# Firstmate root and otherwise exits 0. It does not read stdin first.
set -u

mode=${1:-}
script=${2:-}

stand_down() {
  if [ "$mode" = stop-guard ]; then
    printf '{}\n'
  fi
  exit 0
}

case "$mode:$script" in
  session-start:fm-sessionstart-run.sh) event=SessionStart ;;
  pretool:fm-arm-pretool-check.sh|pretool:fm-cd-pretool-check.sh|pretool:fm-kill-pretool-check.sh)
    event=PreToolUse
    ;;
  stop-guard:fm-turnend-guard.sh) event=Stop ;;
  stop-async:fm-codex-stop-park.sh) ;;
  *) exit 0 ;;
esac

if [ "$mode" != stop-async ]; then
  payload=$(cat 2>/dev/null || true)
  [ -n "$payload" ] || stand_down
  command -v jq >/dev/null 2>&1 || stand_down
fi

root=$(pwd -P) || stand_down
target="$root/bin/$script"
[ -x "$target" ] || stand_down
[ -f "$root/AGENTS.md" ] || stand_down
if [ "$mode" = stop-async ]; then
  exec "$target"
  exit $?
fi

[ -f "$root/.codex/hooks.json" ] || stand_down
jq -e --arg event "$event" --arg name "$script" \
  'any(.hooks[$event][]?.hooks[]?.command?; type == "string" and contains($name))' \
  "$root/.codex/hooks.json" >/dev/null 2>&1 || stand_down

run_target() {
  local park="$root/bin/fm-codex-stop-park.sh"
  set -- "$target"
  if [ -x "$park" ]; then
    case "$mode" in
      session-start) set -- "$park" --session-start ;;
      stop-guard) set -- "$park" --guard ;;
    esac
  fi
  printf '%s' "$payload" | "$@"
}

if [ "$mode" = stop-guard ]; then
  output=$(run_target)
  code=$?
  if [ -n "$output" ]; then
    printf '%s\n' "$output"
  elif [ "$code" -eq 0 ]; then
    printf '{}\n'
  fi
  exit "$code"
fi

run_target
exit $?
