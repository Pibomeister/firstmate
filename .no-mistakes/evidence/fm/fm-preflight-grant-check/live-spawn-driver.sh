#!/usr/bin/env bash
set -euo pipefail
ROOT=$PWD
LAB="$ROOT/.test-phase/live"
export FM_HOME="$LAB/home"
DATA_DIR="$LAB/home/data"
STATE_DIR="$LAB/home/state"
export FM_CONFIG_OVERRIDE="$LAB/home/config"
unset FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_PROJECTS_OVERRIDE
export HOME="$LAB/user" XDG_CONFIG_HOME="$LAB/user/config" XDG_STATE_HOME="$LAB/user/state" GH_CONFIG_DIR="$LAB/user/gh" TREEHOUSE_ROOT="$LAB/pool"
unset GH_TOKEN GITHUB_TOKEN AK_LIFECYCLE_POLICY TASKS_AXI_BACKEND TMUX TMUX_PANE
mkdir -p "$FM_CONFIG_OVERRIDE" "$DATA_DIR/lane-cli-stock"
printf 'codex\n' > "$FM_CONFIG_OVERRIDE/crew-harness"
printf 'project tool creds test -f credentials-ready\n' > "$FM_CONFIG_OVERRIDE/lane-preflight"
printf '# Task\n\n## Captain\x27s intent\nExercise isolated preflight refusal.\n\n## Firstmate spec\nThis task must not launch.\n' > "$DATA_DIR/lane-cli-stock/brief.md"
tasks-axi add lane-cli-stock 'CLI access refusal' --kind ship --file "$DATA_DIR/backlog.md" >/dev/null
rc=0
FM_SPAWN_NO_GUARD=1 bash bin/fm-spawn.sh lane-cli-stock "$LAB/project" --mode local-only --yolo off --backend tmux --dispatch-override 'use codex (investigation)' > "$LAB/cli-refusal.out" 2>&1 || rc=$?
cat "$LAB/cli-refusal.out"
printf 'fm-spawn exit=%s\n' "$rc"
test "$rc" = 4
"$ROOT/bin/fm-tasks-axi.sh" show lane-cli-stock
# Replay only the emitted unhold and spawn commands; the failing requirement
# must still be evaluated with the nondefault configuration in a fresh shell.
resume=$(sed -n 's/^blocked:.* resume: //p' "$LAB/cli-refusal.out")
test -n "$resume"
rc=0
bash -c "$resume" > "$LAB/cli-replay.out" 2>&1 || rc=$?
cat "$LAB/cli-replay.out"
printf 'replayed fm-spawn exit=%s\n' "$rc"; test "$rc" = 4
test ! -e "$STATE_DIR/lane-cli-stock.meta"
printf 'task_record_absent=yes\n'
