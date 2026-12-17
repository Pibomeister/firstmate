#!/usr/bin/env bash
# parity.sh <label> <tree> <rounds>: time what a user sees from a real parked host:
# arm death -> host reaction, and TERM on the host -> exit, with leftovers.
L=$1 TREE=$2 R=$3; cd "$TREE" || exit 1
export TMPDIR; TMPDIR=$(mktemp -d /tmp/fmlive/par.XXXXXX)
. "$TREE/tests/supervision-host-helpers.sh"
unset FM_POLL FM_SIGNAL_GRACE
ms() { perl -MTime::HiRes=time -e 'printf "%d", time*1000'; }
rec() { awk -F '\t' -v r="$2" '$1==r{print $2;exit}' "$1/state/.supervision-host" 2>/dev/null; }
bv=$(bash -c 'echo $BASH_VERSION')
for ((r=1;r<=R;r++)); do
  h=$(make_home "kill$r" attended); start_host "$h"; wait_until 300 watcher_live "$h" || fail up; sleep 3.$r
  a=$(rec "$h" arm); t=$(ms); kill -KILL "$a"
  i=0; while [ ! -s "$h/host.rc" ] && [ "$(rec "$h" arm)" = "$a" ] && [ $i -lt 1500 ]; do sleep 0.02; i=$((i+1)); done
  printf '%s bash=%s arm-killed: host reacted after %sms (%s)\n' "$L" "$bv" "$(( $(ms)-t ))" "$([ -s "$h/host.rc" ] && echo "host handed back rc=$(cat "$h/host.rc"): $(tail -n 1 "$h/host.out" | cut -c1-90)" || echo "arm replaced")"
  stop_home_processes "$h"
  h=$(make_home "term$r" attended); start_host "$h"; wait_until 300 watcher_live "$h" || fail up; sleep 3.$r
  p=$(rec "$h" host); a=$(rec "$h" arm); w=$(cat "$h/state/.watch.lock/pid"); t=$(ms); kill -TERM "$p"
  wait_until 300 host_exited "$h" || fail "host ignored TERM"; d=$(( $(ms)-t )); sleep 1
  left=; for q in $p $a $w; do kill -0 $q 2>/dev/null && left="$left $q($(tr '\0' ' ' </proc/$q/cmdline|cut -c1-60))"; done
  printf '%s bash=%s host-TERM: exited rc=%s after %sms; still alive:%s; nap dirs left: %s\n' "$L" "$bv" "$(cat "$h/host.rc")" "$d" "${left:- none}" "$(find "$TMPDIR" -maxdepth 1 -name 'fm-nap.*' | wc -l)"
  stop_home_processes "$h"
done
