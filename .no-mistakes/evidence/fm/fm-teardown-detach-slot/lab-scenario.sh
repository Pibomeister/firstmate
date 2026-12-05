#!/usr/bin/env bash
# Live lab-home scenario: drive real fm-bootstrap / fm-control / fm-promote against
# a disposable lab home holding pending-close records with and without verified cleanup.
set -u
ROOT=$1
LAB=$(cd "$(mktemp -d "${TMPDIR:-/tmp}/fm-lab.XXXXXX")" && pwd -P)
trap 'rm -rf "$LAB"' EXIT
"$ROOT/bin/fm-lab-home.sh" create "$LAB" >/dev/null
mkdir -p "$LAB/data" "$LAB/state"
printf 'backend = "markdown"\n\n[markdown]\npath = "data/backlog.md"\n' > "$LAB/.tasks.toml"
printf '%s\n' '# Backlog' '' '## In flight' '' '## Queued' '' '## Done' > "$LAB/data/backlog.md"
. "$ROOT/bin/fm-meta-lib.sh" 2>/dev/null || true
DATA=$(cd "$LAB/data" && pwd -P)
mk() { # id verified-line
  local id=$1 vline=$2
  tasks-axi add "$id" "item for $id" --kind ship --file "$LAB/data/backlog.md" >/dev/null
  tasks-axi start "$id" --file "$LAB/data/backlog.md" >/dev/null
  printf '%s\n' "window=fmlab:fm-$id" "endpoint_task_id=$id" "worktree=$LAB/absent-wt" \
    "project=$LAB/absent-proj" harness=claude kind=ship mode=local-only yolo=off "spawn_gen=sg-$id" \
    > "$LAB/state/$id.meta"
  { printf 'id=%s\ndata=%s\nspawn_gen=sg-%s\ncleanup_incomplete=0\n' "$id" "$DATA" "$id"
    [ -z "$vline" ] || printf '%s\n' "$vline"
    printf 'arg=--note\narg=local%%20main\n'; } > "$LAB/state/$id.backlog-close"
}
mk lab-unverified 'cleanup_verified=0'
mk lab-legacy ''
mk lab-verified 'cleanup_verified=1'
state() { tasks-axi show "$1" --file "$LAB/data/backlog.md" 2>/dev/null | sed -n 's/^  state: *//p' | head -1; }
run() { env -u NO_MISTAKES_GATE -u FM_GATE_REFUSE_BYPASS -u FM_ROOT_OVERRIDE -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_PROJECTS_OVERRIDE FM_HOME="$LAB" FM_BOOTSTRAP_NETWORK=skip "$@" 2>&1; }
echo "== session-start bootstrap (real bin/fm-bootstrap.sh) =="
run "$ROOT/bin/fm-bootstrap.sh" | grep -E 'BACKLOG_RECONCILE|BOOTSTRAP_INFO' 
for id in lab-unverified lab-legacy lab-verified; do
  printf '%-15s backlog=%-10s meta=%-7s pending-close=%s\n' "$id" "$(state $id)" \
    "$([ -e "$LAB/state/$id.meta" ] && echo kept || echo removed)" \
    "$([ -e "$LAB/state/$id.backlog-close" ] && echo kept || echo removed)"
done
echo "== second bootstrap (no silent retirement on rerun) =="
run "$ROOT/bin/fm-bootstrap.sh" | grep -E 'BACKLOG_RECONCILE|BOOTSTRAP_INFO'
printf 'lab-unverified backlog=%s meta=%s\n' "$(state lab-unverified)" "$([ -e "$LAB/state/lab-unverified.meta" ] && echo kept || echo removed)"
echo "== relaunch of pending-cleanup task (real bin/fm-control.sh) =="
run "$ROOT/bin/fm-control.sh" lab-unverified relaunch; echo "exit=$?"
echo "== promotion of pending-cleanup task (real bin/fm-promote.sh) =="
run "$ROOT/bin/fm-promote.sh" lab-unverified --mode local-only --yolo off; echo "exit=$?"
