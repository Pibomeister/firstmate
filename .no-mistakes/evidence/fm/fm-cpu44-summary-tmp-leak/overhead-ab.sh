#!/usr/bin/env bash
# runs inside a private PID namespace: ns_last_pid deltas are exact process starts
D=$(mktemp -d /tmp/fmabrun.XXXXXX); mkdir $D/tmux; unset TMUX TMUX_PANE NO_MISTAKES_GATE; export TMUX_TMPDIR=$D/tmux
trap 'tmux kill-server 2>/dev/null; rm -rf "$D"' EXIT
eval "$(sed -n '/^mk()/,/^temps()/p' $(dirname $0)/ab.sh)"
tmux -f /dev/null new-session -d -s lab 'sleep 900'
for i in $(seq 1 8); do tmux new-window -d -t lab -n fm-lane-$i 'sleep 900'; done
cpu() { awk '{print $16+$17}' /proc/$$/stat; } # children utime+stime, ticks (10ms)
for L in 0 4 8; do mk $D/B$L $L; mk $D/H$L $L; done
printf '%-7s %-5s %-28s %-12s %s\n' version lanes process_starts_per_refresh cpu_ms_mean wall_ms_mean
R=7
for L in 0 4 8; do for v in B H; do : > $D/$v.$L; done
 for n in $(seq 0 $R); do for v in B H; do r=$1; [ $v = H ] && r=$2; h=$D/$v$L
  read p0 < /proc/sys/kernel/ns_last_pid; c0=$(cpu); t0=${EPOCHREALTIME/./}
  FM_HOME=$h FM_ROOT_OVERRIDE=$r $r/bin/fm-home-summary-refresh.sh || echo FAIL
  t1=${EPOCHREALTIME/./}; c1=$(cpu); read p1 < /proc/sys/kernel/ns_last_pid
  [ $n = 0 ] || echo "$((p1-p0)) $(((c1-c0)*10)) $(((t1-t0)/1000))" >> $D/$v.$L; done; done
 for v in B H; do n=BEFORE; [ $v = H ] && n=AFTER; printf '%-7s %-5s %-28s %-12s %s\n' $n $L "median $(cut -d' ' -f1 $D/$v.$L | sort -n | sed -n 4p) [$(cut -d' ' -f1 $D/$v.$L | sort -n | sed -n '1p;7p' | paste -sd-)]" $(awk '{a+=$2;b+=$3}END{printf "%d %d",a/NR,b/NR}' $D/$v.$L); done
done
for v in B H; do a=$(cut -d' ' -f1 $D/$v.0 | sort -n | sed -n 4p); b=$(cut -d' ' -f1 $D/$v.8 | sort -n | sed -n 4p); ca=$(awk '{a+=$2}END{print a/NR}' $D/$v.0); cb=$(awk '{a+=$2}END{print a/NR}' $D/$v.8)
 awk -v n=$([ $v = H ] && echo AFTER || echo BEFORE) -v a=$a -v b=$b -v ca=$ca -v cb=$cb 'BEGIN{printf "%s per lane (8-lane minus 0-lane, /8): %.1f process starts, %.0f ms CPU per refresh\n",n,(b-a)/8,(cb-ca)/8}'; done
echo "ledger check (8 lanes, AFTER): $(jq -c '{state,valid,counts}' $D/H8/state/home-summary.json)"
