#!/usr/bin/env bash
# Old-snapshot upgrade: the base commit's script writes the "before", newer scripts compare it.
set -u
ROOT=$PWD
W=$(mktemp -d "${TMPDIR:-/tmp}/fm-oldsnap.XXXXXX"); trap 'rm -rf "$W"' EXIT
for r in 0e727125 a3d4b606; do mkdir -p "$W/$r"; git archive "$r" bin | tar -x -C "$W/$r"; done
unset FM_ROOT_OVERRIDE FM_DATA_OVERRIDE FM_STATE_OVERRIDE FM_CONFIG_OVERRIDE
H=$W/home; mkdir -p $H/data $H/state $H/config
printf 'backend = "markdown"\n[markdown]\npath = "data/backlog.md"\narchive = "data/done-archive.md"\ndone_keep = 100\n' > $H/.tasks.toml
printf '## In flight\n\n## Queued\n\n## Done\n' > $H/data/backlog.md
export FM_HOME=$H
bash bin/fm-dispatch-log.sh received goal-open --summary 'open goal' >/dev/null
bash bin/fm-tasks-axi.sh add queued-one 'queued item' --queue >/dev/null
bash bin/fm-captain-hold.sh hold hold-one --title 'Choose' --reason 'decision needed' >/dev/null
step() { echo; echo "\$ $1"; shift; "$@" 2>&1; echo "[exit $?]"; }
step "BASE 0e727125: snapshot (pre-upgrade manifest)" bash $W/0e727125/bin/fm-reset-audit.sh snapshot --out $H/old.json
echo "manifest keys: $(jq -c 'keys' $H/old.json)  evidence keys: $(jq -c '.evidence|keys' $H/old.json)"
step "BEFORE FIX a3d4b606: compare old snapshot, intact home" bash $W/a3d4b606/bin/fm-reset-audit.sh compare --before $H/old.json --kind handoff
step "HEAD: compare old snapshot, intact home" bash bin/fm-reset-audit.sh compare --before $H/old.json --kind handoff
# the same old snapshot waiting as a staged handoff across the upgrade
cp $H/old.json $H/state/reset-audit-staged.json
step "HEAD: begin claims the old staged snapshot" bash bin/fm-reset-audit.sh begin --kind handoff --if-staged
step "HEAD: settle --now" bash bin/fm-reset-audit.sh settle --now
step "HEAD: a manifest with only one of the two order lists is still refused" bash -c "jq 'del(.orders)' <(bash bin/fm-reset-audit.sh snapshot) > $H/half.json; bash bin/fm-reset-audit.sh compare --before $H/half.json"
# lose the captain hold: an old snapshot must still detect it
grep -v 'hold-one' $H/data/backlog.md > $H/b && cp $H/b $H/data/backlog.md
step "HEAD: compare old snapshot after the captain hold was deleted" bash bin/fm-reset-audit.sh compare --before $H/old.json --kind handoff
# current snapshot: a lost captain order is drift
oid=$(bash bin/fm-order.sh send --from test -- 'keep this order' 2>/dev/null | awk 'NR==1{print $2}')
step "HEAD: snapshot with an open captain order $oid" bash bin/fm-reset-audit.sh snapshot --out $H/new.json
step "HEAD: compare, order still open" bash bin/fm-reset-audit.sh compare --before $H/new.json
rm -f $H/data/orders/pending/$oid.order
step "HEAD: compare after the order file vanished" bash bin/fm-reset-audit.sh compare --before $H/new.json
echo; echo "--- state/reset-audit.tsv"; cat $H/state/reset-audit.tsv
