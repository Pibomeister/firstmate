#!/usr/bin/env bash
# Live scenario: the real watcher over an idle 2-lane home absorbs a benign
# status line and surfaces an actionable one. Runs in a private user/PID/mount
# namespace with a private /tmp so its tmux server is isolated.
set -u
if [ "${INNER:-}" != 1 ]; then
  exec unshare --map-root-user --pid --fork --mount-proc env INNER=1 ROOT="$1" sh -c 'mount -t tmpfs tmpfs /tmp && exec bash "$0"' "${BASH_SOURCE[0]}"
fi
H=$(mktemp -d /tmp/home.XXXX); S=$H/state; mkdir -p $S $H/config $H/data $H/projects $H/wt $H/tmux/tmux-$(id -u)
chmod 700 $H/tmux/tmux-$(id -u); SOCK=$H/tmux/tmux-$(id -u)/default
git -C $H/wt init -q && git -C $H/wt -c user.name=t -c user.email=t@e.invalid commit -q --allow-empty -m init
export FM_HOME=$H TMUX_TMPDIR=$H/tmux FM_WORKTREE_CLEANUP=0; unset TMUX TMUX_PANE
tmux -S $SOCK new-session -d -s lab -n keep 'exec sleep 100000'
now=$(date +%s)
for i in 1 2; do
  tmux -S $SOCK new-window -d -t lab -n fm-t$i "printf 'step done\n* Working... (5s - esc to interrupt)\n'; exec sleep 100000"
  gen=g$now.$i.test
  printf 'window=lab:fm-t%s\nkind=ship\nharness=claude\nworktree=%s\nendpoint_task_id=t%s\nmode=no-mistakes\nyolo=off\nbusy_gen=%s\n' $i $H/wt $i $gen > $S/t$i.meta
  printf '%s\n' $gen > $S/t$i.busy-gen
  printf 'v1 gen=%s seq=1 state=busy source=claude-hook event=user-prompt-submit ts=%s\n' $gen $now > $S/t$i.busy-state
  printf 'working [at=%s]: fixture lane %s\n' $now $i > $S/t$i.status
  chmod 600 $S/t$i.busy-gen $S/t$i.busy-state
done
# settle first-run wakes
timeout 60 bash $ROOT/bin/fm-watch.sh > $H/settle.out 2>&1
echo "--- settle run output:"; cat $H/settle.out
d=$(bash $ROOT/bin/fm-wake-drain.sh 2>&1); ack=$(printf '%s\n' "$d" | sed -n 's/^WAKE_ACK_REQUIRED:.*fm-wake-drain\.sh //p' | tail -1)
[ -n "$ack" ] && bash $ROOT/bin/fm-wake-drain.sh $ack >/dev/null 2>&1
FM_POLL=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 FM_SECONDMATE_LIVENESS_SECS=99999999 bash $ROOT/bin/fm-watch.sh > $H/watch.out 2>&1 &
W=$!
cyc() { cat $S/.watcher-cycle 2>/dev/null || echo 0; }
for _ in $(seq 120); do [ "$(cyc)" -ge 3 ] && break; sleep 0.5; done
echo "--- watcher at cycle $(cyc); appending benign working: line to t2"
printf 'working [at=%s]: still compiling\n' "$(date +%s)" >> $S/t2.status
c0=$(cyc); for _ in $(seq 60); do [ "$(cyc)" -ge $((c0+4)) ] && break; sleep 0.5; done
if kill -0 $W 2>/dev/null; then echo "RESULT benign: watcher still running at cycle $(cyc) (absorbed)"; else echo "RESULT benign: watcher EXITED: $(cat $H/watch.out)"; fi
echo "--- appending actionable blocked: line to t1"
printf 'blocked [at=%s]: need the captain to pick a schema\n' "$(date +%s)" >> $S/t1.status
for _ in $(seq 60); do kill -0 $W 2>/dev/null || break; sleep 0.5; done
if kill -0 $W 2>/dev/null; then echo "RESULT actionable: watcher did NOT surface within 30s"; kill $W; else wait $W; echo "RESULT actionable: watcher exited rc=$? with output:"; cat $H/watch.out; fi
echo "--- wake drain:"; bash $ROOT/bin/fm-wake-drain.sh 2>&1 | head -30
tmux -S $SOCK kill-server
