#!/usr/bin/env bash
# term-engine.sh <label> <tree> <rounds>: TERM a real host while its engine turn (stub engine, never answers) is running.
L=$1 TREE=$2 R=$3; cd "$TREE" || exit 1
export TMPDIR; TMPDIR=$(mktemp -d /tmp/fmlive/eng.XXXXXX)
. "$TREE/tests/supervision-host-helpers.sh"
ms() { perl -MTime::HiRes=time -e 'printf "%d", time*1000'; }
rec() { awk -F '\t' -v r="$2" '$1==r{print $2;exit}' "$1/state/.supervision-host" 2>/dev/null; }
for ((r=1;r<=R;r++)); do
  h=$(make_home "eng$r" away); echo hang > "$h/stub-mode"; start_host "$h"; wait_until 300 watcher_live "$h" || fail up
  append_status "$h" 'needs a turn'; wait_until 300 test -s "$h/orphan-pid" || fail "no engine turn"
  sleep 1.$r; p=$(rec "$h" host); a=$(rec "$h" arm); o=$(cat "$h/orphan-pid"); t=$(ms); kill -TERM "$p"
  wait_until 400 host_exited "$h" || fail "host ignored TERM"; d=$(( $(ms)-t )); sleep 1; left=
  for q in $p $a $o; do kill -0 $q 2>/dev/null && left="$left $q"; done
  printf '%s bash=%s host-TERM during engine turn: exited rc=%s after %sms; still alive:%s; %s\n' "$L" "$(bash -c 'echo $BASH_VERSION')" "$(cat "$h/host.rc")" "$d" "${left:- none}" "$(grep retirement "$h/host.out")"
  stop_home_processes "$h"
done
