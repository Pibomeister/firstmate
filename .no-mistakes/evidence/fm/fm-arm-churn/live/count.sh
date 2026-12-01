#!/usr/bin/env bash
# runs inside a pid namespace: count processes created over 30s of an idle started arm
ROOT=$1
LAB=$(mktemp -d /tmp/fm-lab.XXXXXX)
"$ROOT/bin/fm-lab-home.sh" create "$LAB" >/dev/null
env -u NO_MISTAKES_GATE -u FM_GATE_REFUSE_BYPASS -u FM_ROOT_OVERRIDE -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_PROJECTS_OVERRIDE \
  FM_HOME="$LAB" FM_POLL=${POLL:-1} FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 FM_ARM_STALL_CHECK_SECS=${CHK:-1} \
  "$ROOT/bin/fm-watch-arm.sh" > "$LAB/arm.out" 2>&1 &
ARM=$!
sleep 6
p0=$(sh -c 'echo $$')
sleep ${DUR:-30}
p1=$(sh -c 'echo $$')
echo "processes created in 30s (arm+watcher): $((p1 - p0 - 1))"
head -1 "$LAB/arm.out"
t0=$(date +%s%N)
FM_STATE_OVERRIDE="$LAB/state" bash -c '. "$1"; fm_wake_append signal live-probe "signal: live probe wake"' _ "$ROOT/bin/fm-wake-lib.sh"
wait $ARM; rc=$?
t1=$(date +%s%N)
echo "arm rc=$rc, wake-to-exit $(( (t1 - t0) / 1000000 )) ms; output:"; cat "$LAB/arm.out"
echo "ledger:"; cat "$LAB/state/.watch-cycle-exits.log"; rm -rf "$LAB"
