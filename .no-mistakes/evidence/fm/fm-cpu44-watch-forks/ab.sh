#!/usr/bin/env bash
# ab.sh <code-root> <lanes> <cycles> <outdir> <scenario: busy|mixed>
set -u
CODE=$1 N=$2 CYC=$3 OUT=$4 SCEN=${5:-busy}
WT={run-worktree}
mkdir -p "$OUT"
LAB=$("$WT/bin/fm-lab-home.sh" create "$(mktemp -d /tmp/fmab/lab.XXXXXX)") || exit 1
mkdir -p "$LAB/tmux" "$LAB/state"
export TMUX_TMPDIR="$LAB/tmux"; unset TMUX
tmux -L default new-session -d -s crew -n idle 'sleep 100000'
for i in $(seq 1 "$N"); do
  id=lane$i
  if [ "$SCEN" = mixed ] && [ "$i" = 2 ]; then
    tmux new-window -d -t crew -n "$id" "printf 'Background work is running\n❯ 1. Exit and stop tasks\nEnter to confirm · Esc to cancel\n'; sleep 100000"
  else
    tmux new-window -d -t crew -n "$id" "while :; do echo tick \$RANDOM; sleep 0.5; done"
  fi
  printf 'window=crew:%s\nkind=ship\nharness=claude\nbackend=tmux\n' "$id" > "$LAB/state/$id.meta"
  printf 'working: started\n' > "$LAB/state/$id.status"
done
sleep 1
run_cycle() {  # <tag>
  local tag=$1
  : > "$OUT/$tag.forks"
  env -u NO_MISTAKES_GATE -u FM_GATE_REFUSE_BYPASS -u FM_ROOT_OVERRIDE -u FM_STATE_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_DATA_OVERRIDE \
    FM_HOME="$LAB" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 FM_SECONDMATE_LIVENESS_SECS=99999999 \
    FM_WATCH_ONCE=1 FM_WATCH_HANDLING_SUCCESSOR=1 FM_STALE_ESCALATE_SECS=999 \
    FORKLOG="$OUT/$tag.forks" LD_PRELOAD=/tmp/fmab/forkcount.so \
    python3 -I -c '
import resource,subprocess,sys,time
t=time.time(); p=subprocess.run(sys.argv[1:],stdout=open(sys.argv[-0+0] if False else "/dev/null","w") if False else subprocess.PIPE, stderr=subprocess.PIPE)
ru=resource.getrusage(resource.RUSAGE_CHILDREN)
sys.stdout.write("rc=%d cpu=%.3f wall=%.2f\n"%(p.returncode,ru.ru_utime+ru.ru_stime,time.time()-t))
sys.stdout.write("OUT:"+p.stdout.decode(errors="replace").replace("\n","|")+"\n")
' "$CODE/bin/fm-watch.sh" > "$OUT/$tag.res" 2>&1
  printf 'forks=%s execs=%s\n' "$(tr -cd f < "$OUT/$tag.forks" | wc -c)" "$(tr -cd e < "$OUT/$tag.forks" | wc -c)" >> "$OUT/$tag.res"
  # drain+ack queue so next cycle is independent
  err=$(FM_HOME="$LAB" FM_STATE_OVERRIDE="$LAB/state" "$CODE/bin/fm-wake-drain.sh" 2>&1 >/dev/null)
  seq=$(printf '%s\n' "$err" | sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9]*\) --recovery-generation \([^ ]*\)$/\1 \2/p')
  [ -n "$seq" ] && FM_HOME="$LAB" FM_STATE_OVERRIDE="$LAB/state" "$CODE/bin/fm-wake-drain.sh" --ack-through ${seq% *} --recovery-generation ${seq#* } >/dev/null 2>&1
}
for w in 1 2; do run_cycle warm$w; done
for c in $(seq 1 "$CYC"); do run_cycle c$c; sleep 1; done
# record state artifacts names (decision footprint)
( cd "$LAB/state" && ls -A | sed 's/[0-9a-f]\{32\}/HASH/' | sort ) > "$OUT/state-files.txt"
tmux kill-server 2>/dev/null
rm -rf "$LAB"
