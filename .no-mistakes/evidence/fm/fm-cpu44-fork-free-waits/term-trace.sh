#!/usr/bin/env bash
# term-trace.sh <tree>: TERM a real parked host and sample which recorded processes live on.
TREE=$1; cd "$TREE" || exit 1; export TMPDIR; TMPDIR=$(mktemp -d /tmp/fmlive/tr.XXXXXX)
. "$TREE/tests/supervision-host-helpers.sh"; unset FM_POLL FM_SIGNAL_GRACE
h=$(make_home t attended); FM_TEST_NAP_LOG="$h/naps" start_host "$h"; wait_until 300 watcher_live "$h" || fail up; sleep 4
p=$(awk -F '\t' '$1=="host"{print $2;exit}' "$h/state/.supervision-host"); a=$(awk -F '\t' '$1=="arm"{print $2;exit}' "$h/state/.supervision-host"); w=$(cat "$h/state/.watch.lock/pid")
n0=$(wc -l < "$h/naps"); kill -TERM $p; s=$(date +%s%N)
for d in 1 2 3 5 4; do
 echo "t=$(( ($(date +%s%N)-s)/1000000 ))ms host=$(ps -o stat=,wchan:20= -p $p) arm=$(ps -o stat=,wchan:20= -p $a) watcher=$(ps -o stat= -p $w) arm-children=[$(ps -o args= --ppid $a|cut -c1-90|tr '\n' ';')]"; sleep $d; done
wait_until 100 host_exited "$h"; echo rc=$(cat "$h/host.rc"); echo "naps since TERM:"; tail -n +$((n0+1)) "$h/naps" | sort | uniq -c | sed "s/ $p / HOST /;s/ $a / ARM /"
echo host.out:; cat "$h/host.out"; echo claude.err:; tail -n 5 "$h/claude.err"; echo log:; tail -n 4 "$h/state/.supervision-host.log"
