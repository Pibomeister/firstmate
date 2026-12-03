#!/bin/bash
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
export FM_HOME="$ROOT/.validation/lab" ORCA_USER_DATA_PATH="$ROOT/.validation/orca-profile" FM_ORCA_CLI_CACHE=0
unset FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE
unset FM_SUPERVISOR_TARGET FM_SUPERVISOR_BACKEND FM_HANDOFF_NONCE TMUX TMUX_PANE ZELLIJ HERDR_ENV
EVIDENCE=~/.no-mistakes/evidence/01M8XKYE458MR5YXQFX73VAAFY
exec > "$EVIDENCE/live-discovery-guards.txt" 2>&1
expected=${ORCA_TERMINAL_HANDLE:?Orca must supply the independent expected handle}
printf 'Actual Orca terminal supplied handle=%s shell=%s parent=%s\n' "$expected" "$$" "$PPID"
. "$ROOT/bin/fm-session-lock-lib.sh"
. "$ROOT/bin/fm-supervisor-target-lib.sh"
failed=0
for mode in strip-handle strip-both conflict zellij unreadable; do
  (
    unset ORCA_TERMINAL_HANDLE
    case "$mode" in
      strip-both) unset TERM_PROGRAM ;;
      conflict) unset TERM_PROGRAM; export ORCA_TERMINAL_HANDLE=term_wrong_boundary ;;
      zellij) unset TERM_PROGRAM; export ZELLIJ=1 ;;
      unreadable)
        unset TERM_PROGRAM ORCA_CLI_COMMAND ORCA_CLI_HANDOFF
        export ORCA_USER_DATA_PATH="$ROOT/.validation/missing-profile"
        export PATH=/opt/homebrew/opt/node@24/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin
        ;;
    esac
    target=$(discover_supervisor_target); trc=$?
    backend=$(discover_supervisor_backend); brc=$?
    printf 'mode=%s target_exit=%s target=%s backend_exit=%s backend=%s\n' "$mode" "$trc" "$target" "$brc" "$backend"
    case "$mode" in
      strip-handle|strip-both) [ "$trc:$target:$brc:$backend" = "0:$expected:0:orca" ] ;;
      *) [ "$trc:$target:$brc:$backend" = '3::3:' ] ;;
    esac
  ) || failed=1
done
printf 'exit=%s\n' "$failed"
printf '%s\n' "$failed" > "$ROOT/.validation/discovery.exit"
exit "$failed"
