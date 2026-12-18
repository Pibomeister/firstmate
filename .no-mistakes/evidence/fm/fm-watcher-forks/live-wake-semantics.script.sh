#!/usr/bin/env bash
# Live: real watcher over a disposable home with 2 tmux lanes; append an actionable
# blocked: status line to lane 2 and observe the watcher surface it.
set -u
ROOT=$1
H=$(mktemp -d /var/tmp/fm-live-home.XXXXXX)
mkdir -p $H/state $H/config $H/data $H/projects $H/wt $H/tmux
git -C $H/wt init -q && git -C $H/wt -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m init
export FM_HOME=$H TMUX_TMPDIR=$H/tmux FM_WORKTREE_CLEANUP=0
unset TMUX TMUX_PANE FM_STATE_OVERRIDE FM_CONFIG_OVERRIDE FM_DATA_OVERRIDE FM_ROOT_OVERRIDE NO_MISTAKES_GATE
tmux new-session -d -s lab -n keep 'exec sleep 100000'
now=$(date +%s)
for i in 1 2; do
  tmux new-window -d -t lab -n fm-t$i "printf 'step done\n* Working... (5s - esc to interrupt)\n'; exec sleep 100000"
  gen=g$now.$i.test
  printf 'window=lab:fm-t%s\nkind=ship\nharness=claude\nworktree=%s\nendpoint_task_id=t%s\nmode=no-mistakes\nyolo=off\nbusy_gen=%s\n' $i $H/wt $i $gen > $H/state/t$i.meta
  printf '%s\n' $gen > $H/state/t$i.busy-gen
  printf 'v1 gen=%s seq=1 state=busy source=claude-hook event=user-prompt-submit ts=%s\n' $gen $now > $H/state/t$i.busy-state
  printf 'working [at=%s]: fixture lane %s\n' $now $i > $H/state/t$i.status
  chmod 600 $H/state/t$i.busy-gen $H/state/t$i.busy-state
done
# settle
timeout 60 bash $ROOT/bin/fm-watch.sh >/dev/null 2>&1
d=$(bash $ROOT/bin/fm-wake-drain.sh 2>&1); a=$(printf '%s\n' "$d" | sed -n 's/^WAKE_ACK_REQUIRED:.*fm-wake-drain\.sh //p'|tail -1); [ -n "$a" ] && bash $ROOT/bin/fm-wake-drain.sh $a >/dev/null 2>&1
echo "--- phase 1: idle home, watcher with 8s timeout (expect no exit = absorbs)"
FM_POLL=1 timeout 8 bash $ROOT/bin/fm-watch.sh; echo "watcher rc=$? (124 = still blocking, nothing surfaced)"
echo "--- phase 2: append benign working: line to t1 (expect absorbed)"
FM_POLL=1 bash $ROOT/bin/fm-watch.sh > $H/w2.out 2>&1 & W=$!
sleep 3; printf 'working [at=%s]: still going\n' $(date +%s) >> $H/state/t1.status
sleep 40; if kill -0 $W 2>/dev/null; then echo "watcher still blocking after benign line (absorbed)"; kill $W; wait $W 2>/dev/null; else echo "watcher exited:"; cat $H/w2.out; fi
d=$(bash $ROOT/bin/fm-wake-drain.sh 2>&1); a=$(printf '%s\n' "$d" | sed -n 's/^WAKE_ACK_REQUIRED:.*fm-wake-drain\.sh //p'|tail -1); [ -n "$a" ] && bash $ROOT/bin/fm-wake-drain.sh $a >/dev/null 2>&1
echo "--- phase 3: append actionable blocked: line to t2 (expect surfaced)"
FM_SIGNAL_GRACE=2 FM_POLL=1 bash $ROOT/bin/fm-watch.sh > $H/w3.out 2>&1 & W=$!
sleep 3; t0=$(date +%s); printf 'blocked [at=%s]: need the staging credential\n' $t0 >> $H/state/t2.status
for k in $(seq 1 60); do kill -0 $W 2>/dev/null || break; sleep 1; done
if kill -0 $W 2>/dev/null; then echo "FAIL: watcher did not surface the blocked line"; kill $W; else wait $W; echo "watcher rc=$? after ~$(( $(date +%s) - t0 ))s; output:"; cat $H/w3.out; fi
echo "--- drain shows:"; bash $ROOT/bin/fm-wake-drain.sh 2>&1 | head -20
tmux kill-server; rm -rf $H
