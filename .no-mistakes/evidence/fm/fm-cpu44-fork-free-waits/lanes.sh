#!/usr/bin/env bash
# lanes.sh <tree> <lanes> <ctl-dir>: start N real parked supervision hosts (each
# host -> fm-watch-arm.sh -> fm-watch.sh, own home), at production poll defaults.
TREE=$1 N=$2 CTL=$3
cd "$TREE" || exit 1
. "$TREE/tests/supervision-host-helpers.sh"
unset FM_POLL FM_SIGNAL_GRACE
homes=()
for ((n=0; n<N; n++)); do h=$(make_home "lane-$n" attended); homes+=("$h"); start_host "$h"; done
for h in "${homes[@]}"; do wait_until 300 watcher_live "$h" || fail "lane not up: $(cat "$h/host.out")"; done
printf '%s\n' "${homes[@]}" > "$CTL/homes.tmp"; mv "$CTL/homes.tmp" "$CTL/homes"
while [ ! -e "$CTL/stop" ]; do sleep 0.5 9>&-; done
