#!/usr/bin/env bash
set -euo pipefail
ROOT=$PWD
LAB="$ROOT/.test-phase/live"
export FM_HOME="$LAB/home" HOME="$LAB/user" CODEX_HOME="$LAB/user/codex" XDG_STATE_HOME="$LAB/user/state" TREEHOUSE_ROOT="$LAB/pool" LAB_AK_LEDGER="$LAB/grant-ledger" FM_LANE_AK_GATE="$ROOT/.test-phase/ak-isolated.mjs"
unset FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE FM_GATE_REFUSE_BYPASS TASKS_AXI_FILE TASKS_AXI_BACKEND AK_LIFECYCLE_POLICY
export TMUX
TMUX=$("$ROOT/bin/fm-lab-home.sh" tmux "$FM_HOME" display-message -p -t primary '#{socket_path},#{pid},0')
git -C "$LAB/project" remote set-url origin "$LAB/origin.git"
printf 'project ak-grant\n' > "$FM_HOME/config/lane-preflight"
printf 'codex\n' > "$FM_HOME/config/crew-harness"
printf '# Task\n\n## Captain\x27s intent\nValidate lane admission only.\n\n## Firstmate spec\nDo not edit files or contact services; await teardown.\n' > "$FM_HOME/data/lane-live/brief.md"
tasks-axi unhold lane-live --file "$FM_HOME/data/backlog.md" >/dev/null
rc=0
FM_SPAWN_NO_GUARD=1 "$ROOT/bin/fm-spawn.sh" lane-live "$LAB/project" --mode local-only --yolo off --backend tmux --ak-grant "$LAB/grants/lane-live.json" 'codex --no-daemon' || rc=$?
printf 'dispatch_exit=%s\n' "$rc"
if [ -f "$FM_HOME/state/lane-live.meta" ]; then
  cat "$FM_HOME/state/lane-live.meta"
  printf '\nFINAL_STATUS\n'
  tail -4 "$FM_HOME/state/lane-live.status"
  printf '\nREAL_WORKER_PANE\n'
  "$ROOT/bin/fm-lab-home.sh" tmux "$FM_HOME" capture-pane -p -t fm-lane-live
fi
exit "$rc"
