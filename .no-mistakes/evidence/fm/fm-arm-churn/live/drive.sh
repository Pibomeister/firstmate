#!/usr/bin/env bash
# drive.sh <root-with-bin> <label> <evdir>
set -u
ROOT=$1 LABEL=$2 EV=$3
LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-lab.XXXXXX")
"$ROOT/bin/fm-lab-home.sh" create "$LAB" >/dev/null
OUT="$EV/$LABEL"
mkdir -p "$OUT"
env -u NO_MISTAKES_GATE -u FM_GATE_REFUSE_BYPASS -u FM_ROOT_OVERRIDE -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_PROJECTS_OVERRIDE \
  FM_HOME="$LAB" FM_POLL=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 FM_ARM_STALL_CHECK_SECS=1 \
  setsid "$ROOT/bin/fm-watch-arm.sh" > "$OUT/arm.out" 2>&1 &
ARM=$!
for i in $(seq 1 100); do grep -q 'watcher:' "$OUT/arm.out" 2>/dev/null && break; sleep 0.1; done
WATCHER=$(cat "$LAB/state/.watch.lock/pid" 2>/dev/null)
echo "arm=$ARM watcher=$WATCHER first_line=$(head -1 "$OUT/arm.out")" > "$OUT/summary.txt"
sleep 4
# Sample process table every 0.1s for 20s; record pids in arm's session but not under the watcher.
: > "$OUT/samples.txt"
end=$((SECONDS+20))
while [ $SECONDS -lt $end ]; do
  ps -e -o pid=,ppid=,sid=,args= | awk -v s="$ARM" '$3==s' >> "$OUT/samples.txt"
  sleep 0.1
done
# descendants of watcher (to exclude)
python3 - "$OUT/samples.txt" "$ARM" "$WATCHER" > "$OUT/forks.txt" <<'PY'
import sys
rows={}
for line in open(sys.argv[1]):
    p=line.split(None,3)
    if len(p)<4: continue
    rows[p[0]]=(p[1],p[3].strip())
arm,w=sys.argv[2],sys.argv[3]
def under(pid,anc):
    seen=0
    while pid in rows and seen<50:
        if pid==anc: return True
        pid=rows[pid][0]; seen+=1
    return pid==anc
arm_side=[ (pid,rows[pid][1]) for pid in rows if pid not in (arm,w) and not under(pid,w)]
from collections import Counter
c=Counter()
for pid,a in arm_side:
    c[a.split()[0] if not a.startswith('bash') and not a.startswith('/usr/bin/bash') else a[:80]]+=1
print("distinct arm-side pids (excluding watcher tree) over 20s:",len(arm_side))
print("non-sleep:",sum(1 for _,a in arm_side if not a.startswith('sleep')))
for k,v in c.most_common(): print(v,k)
PY
# inject a wake and time delivery
t0=$(date +%s.%N)
FM_STATE_OVERRIDE="$LAB/state" bash -c '. "$1"; fm_wake_append signal live-probe "signal: live probe wake"' _ "$ROOT/bin/fm-wake-lib.sh"
for i in $(seq 1 300); do kill -0 "$ARM" 2>/dev/null || break; sleep 0.05; done
t1=$(date +%s.%N)
wait "$ARM"; rc=$?
echo "wake->arm exit latency: $(python3 -c "print(round($t1-$t0,2))")s rc=$rc" >> "$OUT/summary.txt"
cat "$OUT/arm.out" >> "$OUT/summary.txt"
# stop any watcher left
FM_HOME="$LAB" "$ROOT/bin/fm-watch-arm.sh" --stop >> "$OUT/summary.txt" 2>&1 || true
pkill -s "$ARM" 2>/dev/null || true
rm -rf "$LAB"
cat "$OUT/summary.txt" "$OUT/forks.txt"
