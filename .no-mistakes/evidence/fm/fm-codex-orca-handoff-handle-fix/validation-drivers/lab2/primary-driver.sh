#!/bin/bash
set -u
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
export FM_HOME="$ROOT/.validation/lab2" ORCA_USER_DATA_PATH="$ROOT/.validation/orca-profile" FM_ORCA_CLI_CACHE=0
unset FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_CONFIG_OVERRIDE FM_DATA_OVERRIDE FM_PROJECTS_OVERRIDE
unset FM_SUPERVISOR_TARGET FM_SUPERVISOR_BACKEND FM_HANDOFF_NONCE TMUX TMUX_PANE ZELLIJ HERDR_ENV
EVIDENCE=~/.no-mistakes/evidence/01M8XKYE458MR5YXQFX73VAAFY
limit=$((SECONDS + 60))
while [ ! -s "$FM_HOME/primary.handle" ] && [ "$SECONDS" -lt "$limit" ]; do sleep 0.2; done
export ORCA_TERMINAL_HANDLE=$(cat "$FM_HOME/primary.handle") TERM_PROGRAM=Orca
bash "$ROOT/bin/fm-lock.sh" > "$EVIDENCE/daemon-primary-lock.txt" 2>&1 || exit 1
cp "$FM_HOME/state/.lock-session" "$EVIDENCE/daemon-predecessor-session.txt"
printf 'holder=%s\n' "$(cat "$FM_HOME/state/.lock")" > "$FM_HOME/state/.lease-live-fixture"
cp "$FM_HOME/state/.lease-live-fixture" "$EVIDENCE/daemon-predecessor-lease.txt"
touch "$ROOT/.validation/remote-enabled"
bash "$ROOT/bin/fm-handoff-launch.sh" --harness codex "$FM_HOME/handoff.md" > "$EVIDENCE/daemon-live-launch.txt" 2>&1
printf '%s\n' "$?" > "$EVIDENCE/daemon-live-launch.exit"
