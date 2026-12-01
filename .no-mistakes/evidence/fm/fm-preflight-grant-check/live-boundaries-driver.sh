#!/usr/bin/env bash
set -euo pipefail
ROOT=$PWD
LAB="$ROOT/.test-phase/live"
export FM_HOME="$LAB/home" FM_STATE_OVERRIDE="$LAB/home/state" FM_DATA_OVERRIDE="$LAB/home/data" FM_CONFIG_OVERRIDE="$LAB/home/config" FM_PROJECTS_OVERRIDE="$LAB/home/projects"
export HOME="$LAB/user" XDG_CONFIG_HOME="$LAB/user/config" XDG_STATE_HOME="$LAB/user/state" GH_CONFIG_DIR="$LAB/user/gh" LAB_AK_LEDGER="$LAB/grant-ledger"
export FM_LANE_AK_GATE="$ROOT/.test-phase/ak-isolated.mjs"
unset GH_TOKEN GITHUB_TOKEN AK_LIFECYCLE_POLICY TASKS_AXI_BACKEND
mkdir -p "$GH_CONFIG_DIR"
. "$ROOT/bin/fm-lane-preflight-lib.sh"
PROJ="$LAB/project"
COPY=$(sed -n 's/^worktree=//p' "$FM_STATE_OVERRIDE/lane-live.lane-reserve")
GRANT="$LAB/grants/lane-live.json"
printf 'Adversarial grant binding/expiry probes with the actual grant validator\n'
FM_LANE_MARGIN=30
for variant in wrong-task wrong-worktree expired margin; do
  FM_LANE_FAILURES=()
  file="$LAB/grants/$variant.json"
  case "$variant" in
    wrong-task) jq '.task_id="other"' "$GRANT" > "$file";;
    wrong-worktree) jq --arg wt "$PROJ" '.worktree=$wt' "$GRANT" > "$file";;
    expired) jq '.expires_at="2020-01-01T00:00:00.000Z"' "$GRANT" > "$file";;
    margin) jq --arg exp "$(date -u -d '+20 minutes' +%Y-%m-%dT%H:%M:%S.000Z)" '.expires_at=$exp' "$GRANT" > "$file";;
  esac
  rc=0; fm_lane_check_grant lane-live "$file" "$COPY" || rc=$?
  printf '%s exit=%s %s\n' "$variant" "$rc" "${FM_LANE_FAILURES[*]}"
  test "$rc" = 1
 done
printf '\nRepository permission refusal, real gh with an explicitly empty auth directory\n'
tasks-axi add lane-access 'Missing repository access' --kind ship --file "$FM_HOME/data/backlog.md" >/dev/null
printf 'project tool available true\n' > "$FM_CONFIG_OVERRIDE/lane-preflight"
git -C "$PROJ" remote set-url origin https://github.com/acme/disposable-unavailable.git
rc=0
GH_HOST=git.example.invalid fm_lane_preflight lane-access "$PROJ" ship tmux '' "$FM_HOME" "$FM_CONFIG_OVERRIDE" "$FM_STATE_OVERRIDE" "$FM_DATA_OVERRIDE" no-mistakes 'bin/fm-spawn.sh lane-access project --mode no-mistakes --yolo off' || rc=$?
printf 'Publishing access preflight exit=%s\n' "$rc"; test "$rc" = 4
"$ROOT/bin/fm-tasks-axi.sh" show lane-access
printf '\nUnsupported runtime is blocked before reservation\n'
tasks-axi add lane-orca 'Unsupported runtime' --kind ship --file "$FM_HOME/data/backlog.md" >/dev/null
printf 'project ak-grant\n' > "$FM_CONFIG_OVERRIDE/lane-preflight"
rc=0
fm_lane_preflight lane-orca "$PROJ" ship orca '' "$FM_HOME" "$FM_CONFIG_OVERRIDE" "$FM_STATE_OVERRIDE" "$FM_DATA_OVERRIDE" local-only 'bin/fm-spawn.sh lane-orca project --mode local-only --yolo off --backend orca' || rc=$?
printf 'Orca preflight exit=%s reservation_exists=' "$rc"; test "$rc" = 4
if test -e "$FM_STATE_OVERRIDE/lane-orca.lane-reserve"; then echo yes; exit 1; else echo no; fi
"$ROOT/bin/fm-tasks-axi.sh" show lane-orca
