#!/usr/bin/env bash
set -euo pipefail
ROOT=$PWD
LAB="$ROOT/.test-phase/live"
HOME_DIR="$LAB/home"
cleanup() {
  "$ROOT/bin/fm-lab-home.sh" tmux "$HOME_DIR" kill-server >/dev/null 2>&1 || true
  "$ROOT/bin/fm-lab-home.sh" teardown "$HOME_DIR" >/dev/null 2>&1 || true
}
trap cleanup EXIT
mkdir -p "$LAB/user/codex"
env -u NO_MISTAKES_GATE -u FM_GATE_REFUSE_BYPASS -u FM_ROOT_OVERRIDE -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_PROJECTS_OVERRIDE -u OPENAI_API_KEY -u CODEX_API_KEY \
 HOME="$LAB/user" CODEX_HOME="$LAB/user/codex" FM_HOME="$HOME_DIR" \
 "$ROOT/bin/fm-lab-home.sh" tmux "$HOME_DIR" new-session -d -s primary -x 100 -y 30 -c "$ROOT" codex
for attempt in $(seq 1 15); do
 sleep 2
 visible=$("$ROOT/bin/fm-lab-home.sh" tmux "$HOME_DIR" capture-pane -p -t primary)
 if test -n "${visible//[[:space:]]/}"; then break; fi
done
"$ROOT/bin/fm-lab-home.sh" tmux "$HOME_DIR" list-panes -t primary -F "command=#{pane_current_command} dead=#{pane_dead} grid=#{pane_width}x#{pane_height}"
"$ROOT/bin/fm-lab-home.sh" tmux "$HOME_DIR" capture-pane -p -t primary
