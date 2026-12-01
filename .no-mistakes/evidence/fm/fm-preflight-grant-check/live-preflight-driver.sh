#!/usr/bin/env bash
set -euo pipefail
ROOT=$PWD
LAB="$ROOT/.test-phase/live"
mkdir -p "$LAB"
"$ROOT/bin/fm-lab-home.sh" create "$LAB/home" >/dev/null
export FM_HOME="$LAB/home" FM_STATE_OVERRIDE="$LAB/home/state" FM_DATA_OVERRIDE="$LAB/home/data" FM_CONFIG_OVERRIDE="$LAB/home/config" FM_PROJECTS_OVERRIDE="$LAB/home/projects"
export HOME="$LAB/user" XDG_CONFIG_HOME="$LAB/user/config" XDG_STATE_HOME="$LAB/user/state" TREEHOUSE_ROOT="$LAB/pool" LAB_AK_LEDGER="$LAB/grant-ledger"
export FM_LANE_AK_GATE="$ROOT/.test-phase/ak-isolated.mjs"
unset AK_LIFECYCLE_POLICY AK_LIFECYCLE_SUPERVISOR AK_LIFECYCLE_SUPERVISOR_DECLARATION TASKS_AXI_BACKEND GH_TOKEN GITHUB_TOKEN
mkdir -p "$HOME" "$FM_HOME/data/lane-live" "$LAB/issuer" "$LAB/grants"
cp "$ROOT/.tasks.toml" "$FM_HOME/.tasks.toml"
printf '# Backlog\n\n## In flight\n\n## Queued\n\n## Done\n' > "$FM_HOME/data/backlog.md"
PROJ="$LAB/project"
git init -q -b main "$PROJ"
git -C "$PROJ" -c user.name=Test -c user.email=test@example.invalid commit -qm initial --allow-empty
git init -q --bare "$LAB/origin.git"
git -C "$PROJ" remote add origin "$LAB/origin.git"
git -C "$PROJ" push -q -u origin main
git --git-dir="$LAB/origin.git" symbolic-ref HEAD refs/heads/main
. "$ROOT/bin/fm-lane-preflight-lib.sh"
add() { tasks-axi add "$1" "Disposable lane $1" --kind ship --file "$FM_HOME/data/backlog.md" >/dev/null; }
unhold() { tasks-axi unhold "$1" --file "$FM_HOME/data/backlog.md" >/dev/null; }
probe() {
 local expected=$1 id=$2 grant=${3:-} rc=0
 printf '\nSCENARIO %s expected_exit=%s\n' "$id" "$expected"
 fm_lane_preflight "$id" "$PROJ" ship tmux "$grant" "$FM_HOME" "$FM_CONFIG_OVERRIDE" "$FM_STATE_OVERRIDE" "$FM_DATA_OVERRIDE" local-only "bin/fm-spawn.sh $id '$PROJ' --mode local-only --yolo off --dispatch-override 'use codex (investigation)'" || rc=$?
 printf 'observed_exit=%s reserved=%s grant=%s\n' "$rc" "$FM_LANE_RESERVED_WT" "$FM_LANE_GRANT"
 test "$rc" = "$expected"
 "$ROOT/bin/fm-tasks-axi.sh" show "$id"
}
add lane-live
printf 'project ak-grant\n' > "$FM_CONFIG_OVERRIDE/lane-preflight"
probe 4 lane-live
COPY=$(sed -n 's/^worktree=//p' "$FM_STATE_OVERRIDE/lane-live.lane-reserve")
test -d "$COPY"
printf 'reservation_detached='; git -C "$COPY" symbolic-ref -q HEAD || true
unhold lane-live
(cd "$LAB/issuer" && node "$FM_LANE_AK_GATE" bypass grant --task lane-live --by isolated-supervisor --reason 'Disposable validation' --out "$LAB/grants/lane-live.json" --project "$PROJ" --worktree "$COPY")
AK_LIFECYCLE_POLICY=unattended probe 0 lane-live "$LAB/grants/lane-live.json"
printf 'accepted_real_registered_grant=yes\n'
cp "$LAB/grants/lane-live.json" "$LAB/grants/copied.json"
probe 4 lane-live "$LAB/grants/copied.json"
unhold lane-live
cp "$LAB/grants/lane-live.json" "$LAB/grants/original.json"
jq '.reason="tampered after issuance"' "$LAB/grants/original.json" > "$LAB/grants/lane-live.json"
probe 4 lane-live "$LAB/grants/lane-live.json"
unhold lane-live
cp "$LAB/grants/original.json" "$LAB/grants/lane-live.json"
probe 0 lane-live "$LAB/grants/lane-live.json"
printf 'restored_grant_accepted=yes\n'
printf 'project ak-grant\nproject tool local-secret printf SECRET-MUST-NOT-LEAK >&2; exit 7\n' > "$FM_CONFIG_OVERRIDE/lane-preflight"
probe 4 lane-live "$LAB/grants/lane-live.json"
unhold lane-live
printf 'project tool waiting sleep 5\n' > "$FM_CONFIG_OVERRIDE/lane-preflight"
FM_LANE_PROBE_TIMEOUT=1 probe 4 lane-live
unhold lane-live
printf 'project tool ready test -f access-ready\n' > "$FM_CONFIG_OVERRIDE/lane-preflight"
probe 4 lane-live
unhold lane-live
touch "$PROJ/access-ready"
probe 0 lane-live
printf 'project ak-grant margin=soon\n' > "$FM_CONFIG_OVERRIDE/lane-preflight"
probe 1 lane-live
printf '\nDURABLE_STATUS_EVENTS\n'; cat "$FM_STATE_OVERRIDE/lane-live.status"
printf '\nREAL_POOL_STATE\n'; (cd "$PROJ" && treehouse status)
printf '\nAll live preflight probes completed. No worker was launched by these library-level probes.\n'
