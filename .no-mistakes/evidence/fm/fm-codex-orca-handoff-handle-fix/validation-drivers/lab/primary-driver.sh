#!/bin/bash
set -u
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
export FM_HOME="$ROOT/.validation/lab"
export ORCA_USER_DATA_PATH="$ROOT/.validation/orca-profile"
EVIDENCE=~/.no-mistakes/evidence/01M8XKYE458MR5YXQFX73VAAFY
unset FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE
unset FM_SUPERVISOR_TARGET FM_SUPERVISOR_BACKEND FM_HANDOFF_NONCE TMUX TMUX_PANE ZELLIJ HERDR_ENV
export FM_ORCA_CLI_CACHE=0
printf 'thread=%s session=%s term_program=%s handle=%s shell=%s ppid=%s\n' "${CODEX_THREAD_ID:-}" "${CODEX_SESSION_ID:-}" "${TERM_PROGRAM:-}" "${ORCA_TERMINAL_HANDLE:-}" "$$" "$PPID" > "$EVIDENCE/primary-shell.txt"
for mode in keep-term strip-both; do
  (
    unset ORCA_TERMINAL_HANDLE
    [ "$mode" != strip-both ] || unset TERM_PROGRAM
    . "$ROOT/bin/fm-session-lock-lib.sh"
    . "$ROOT/bin/fm-supervisor-target-lib.sh"
    target=$(discover_supervisor_target); trc=$?
    backend=$(discover_supervisor_backend); brc=$?
    printf 'mode=%s target_rc=%s target=%s backend_rc=%s backend=%s\n' "$mode" "$trc" "$target" "$brc" "$backend"
  ) >> "$EVIDENCE/live-discovery.txt" 2>&1
done
export ORCA_TERMINAL_HANDLE=$(cat "$FM_HOME/primary.handle") TERM_PROGRAM=Orca
bash "$ROOT/bin/fm-lock.sh" > "$EVIDENCE/primary-lock.txt" 2>&1
printf 'lock_exit=%s\n' "$?" >> "$EVIDENCE/primary-lock.txt"
cp "$FM_HOME/state/.lock-session" "$EVIDENCE/primary-lock-session.txt"
cp "$FM_HOME/state/.lock" "$EVIDENCE/primary-lock-pid.txt"
bash "$ROOT/bin/fm-handoff-launch.sh" --harness codex "$FM_HOME/handoff.md" > "$EVIDENCE/live-launch.txt" 2>&1
rc=$?
printf '%s\n' "$rc" > "$EVIDENCE/live-launch.exit"
touch "$FM_HOME/primary-driver.done"
exit "$rc"
