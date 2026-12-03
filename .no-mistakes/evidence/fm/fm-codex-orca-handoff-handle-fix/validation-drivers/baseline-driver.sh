#!/bin/bash
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
export FM_HOME="$ROOT/.validation/lab" ORCA_USER_DATA_PATH="$ROOT/.validation/orca-profile" FM_ORCA_CLI_CACHE=0
unset FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_CONFIG_OVERRIDE FM_SUPERVISOR_TARGET FM_SUPERVISOR_BACKEND FM_HANDOFF_NONCE TMUX TMUX_PANE ZELLIJ HERDR_ENV
expected=${ORCA_TERMINAL_HANDLE:?}
unset ORCA_TERMINAL_HANDLE TERM_PROGRAM
. "$ROOT/bin/fm-backend.sh"
. "$ROOT/.validation/base-target-lib.sh"
target=$(discover_supervisor_target); trc=$?
backend=$(discover_supervisor_backend); brc=$?
printf 'base=ffc1f379 expected_live_terminal=%s target_exit=%s target=%s backend_exit=%s backend=%s\n' "$expected" "$trc" "$target" "$brc" "$backend" > ~/.no-mistakes/evidence/01M8XKYE458MR5YXQFX73VAAFY/base-stripped-discovery.txt
