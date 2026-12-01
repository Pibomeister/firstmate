#!/usr/bin/env bash
# Real fm-lock.sh, fm-handoff-ack.sh, armed watcher check and reconciler, with
# real harness-shaped processes, against a local stateful Orca emulator whose
# "terminal close" really kills the terminal's process tree.
set -u
ROOT=$PWD
W=$(mktemp -d "${TMPDIR:-/tmp}/fm-late.XXXXXX")
PIDS=$W/pids; : > $PIDS
killtree() { local c; for c in $(pgrep -P "$1"); do killtree "$c"; done; kill -9 "$1" 2>/dev/null; }
trap 'for p in $(cat $PIDS); do killtree $p; done 2>/dev/null; rm -rf "$W"' EXIT
mkdir -p $W/bin; ln -s /bin/bash $W/bin/claude
cat > $W/bin/orca <<'ORCA'
#!/usr/bin/env bash
O=${FAKE_ORCA:?}
killtree() { local c; for c in $(pgrep -P "$1"); do killtree "$c"; done; kill -9 "$1" 2>/dev/null; }
if [ "$1 $2" = "diagnostics memory" ]; then
  for d in $O/term_*; do jq -n --arg s "pty-${d##*/}" --argjson p "$(cat $d/pid)" '{sessionId:$s,pid:$p}'; done |
    jq -s '{ok:true,result:{worktrees:[{sessions:.}]}}'; exit 0
fi
action=$2; h=$4; d=$O/$h
[ ! -e $O/slow ] || [ $action != close ] || { : > $O/close-started; sleep 120; }
case $action in
  show)
    if [ -e $d/closed ]; then jq -n --arg h $h '{ok:true,result:{terminal:{handle:$h,connected:false,writable:false}}}'
    else jq -n --arg h $h '{ok:true,result:{terminal:{handle:$h,ptyId:("pty-"+$h),connected:true,writable:true}}}'; fi ;;
  read) jq -Rs '{ok:true,result:{terminal:{tail:split("\n")}}}' $d/screen ;;
  close)
    echo "close $h" >> $O/calls
    trap '' TERM HUP INT
    if [ -e $d/takeover-on-close ]; then   # the successor tries to take the helm now
      : > $d/go; for _ in $(seq 1 300); do [ -s $d/lock.rc ] && break; sleep 0.1; done
    fi
    sed -n 's/^terminal=//p' $FM_HOME/state/.lock-session > $d/owner-at-close
    root=$(cat $d/pid); nohup bash -c "$(declare -f killtree); killtree $root; : > $d/closed" >/dev/null 2>&1 &
    wait $!; echo '{"ok":true}' ;;
esac
ORCA
chmod +x $W/bin/orca

clean=(env -u ORCA_TERMINAL_HANDLE -u TMUX -u TMUX_PANE -u ZELLIJ -u HERDR_ENV -u HERDR_PANE_ID -u HERDR_SESSION
  -u FM_SUPERVISOR_TARGET -u FM_SUPERVISOR_BACKEND -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE
  -u FM_ROOT_OVERRIDE -u FM_HANDOFF_NONCE -u CODEX_THREAD_ID -u CODEX_SESSION_ID -u CLAUDE_PID -u CLAUDE_CODE_SESSION_ID)

new_home() { H=$W/$1; O=$W/$1-orca; mkdir -p $H/state $H/data $H/config $O; }
# terminal <handle> <script>: a harness-shaped process living in that terminal
terminal() {
  local h=$1; mkdir -p $O/$h; : > $O/$h/screen
  printf 'backend=orca\nterminal=%s\nworktree=%s\n' $h $H > $O/$h/endpoint
  "${clean[@]}" PATH="$W/bin:$PATH" FM_HOME=$H FAKE_ORCA=$O T=$O/$h ROOT=$ROOT N=$N \
    FM_SESSION_ENDPOINT_META=$O/$h/endpoint FM_SUPERVISOR_TARGET=$h claude -c "$2" >/dev/null 2>&1 &
  echo $! >> $PIDS; echo $! > $O/$h/pid
}
waitfor() { for _ in $(seq 1 600); do [ -e "$1" ] && return 0; sleep 0.1; done; echo "TIMEOUT waiting $1"; }
alive() { kill -0 $(cat $O/$1/pid) 2>/dev/null && echo alive || echo DEAD; }
started() { bash -c '. "$1/bin/fm-wake-lib.sh"; . "$1/bin/fm-handoff-lib.sh"; STATE=$2; fm_handoff_event handoff_started $3 1 0 term_owner awaiting_ack >/dev/null' _ $ROOT $H/state $N; }
outcome() { cat $H/state/handoff-reconcile.tsv 2>/dev/null; }
state_line() { echo "owner-terminal-in-lock=$(sed -n 's/^terminal=//p' $H/state/.lock-session) term_owner=$(alive term_owner 2>/dev/null) term_late=$(alive term_late) closes=[$(cat $O/calls 2>/dev/null | tr '\n' ' ')]"; }
N=0123456789abcdef0123456789abcdef

late_successor='bash $ROOT/bin/fm-handoff-ack.sh $N 0 > $T/ack.out 2>&1; echo "nonce=$N refused" > $T/screen; : > $T/acked; while :; do sleep 1; done'

for v in d2709b2c 895b240d; do
  mkdir -p $W/$v; git archive $v bin | tar -x -C $W/$v
  # same time bounds scaled up in both copies so a loaded host still reaches the close
  sed -i '' -e 's/^CALL_SECS=5 /CALL_SECS=90 /' -e 's/^RUN_BUDGET=6 /RUN_BUDGET=300 /' $W/$v/bin/fm-handoff-reconcile.sh
  sed -i '' -e 's/fm_run_timed 9 env FM_HOME/fm_run_timed 45 env FM_HOME/' $W/$v/bin/fm-reset-audit.sh
  echo "=== D. slow Orca: the watcher sweep's 9s bound expires while the close is in flight - code $v"
  new_home d-$v
  terminal term_owner '$ROOT/bin/fm-lock.sh > $T/lock.out 2>&1; : > $T/locked; while :; do sleep 1; done'
  waitfor $O/term_owner/locked; started
  terminal term_late "$late_successor"; waitfor $O/term_late/acked
  : > $O/slow
  "${clean[@]}" PATH="$W/bin:$PATH" FM_HOME=$H FAKE_ORCA=$O bash $W/$v/bin/fm-reset-audit.sh sweep
  sleep 2
  echo "close was in flight when the sweep bound expired: $(ls $O/close-started >/dev/null 2>&1 && echo yes || echo NO)"
  echo "after interrupted sweep: $(state_line)"
  echo "claim lock left behind: $(ls -d $H/state/.lock.acquire 2>/dev/null || echo none)  holder alive: $(kill -0 $(cat $H/state/.lock.acquire/pid 2>/dev/null || echo 99999999) 2>/dev/null && echo yes || echo no)"
  rm -f $O/slow
  for i in 1 2 3; do "${clean[@]}" PATH="$W/bin:$PATH" FM_HOME=$H FAKE_ORCA=$O bash $W/$v/bin/fm-reset-audit.sh sweep; [ -n "$(outcome)" ] && break; done
  echo "after 3 sweeps with a responsive Orca: $(state_line)"
  echo "outcome: $(outcome || true)"
  if [ "$v" = d2709b2c ]; then
    # does a later real fm-lock.sh (a new session taking the claim lock) unblock it?
    killtree $(cat $O/term_owner/pid)
    terminal term_next '$ROOT/bin/fm-lock.sh > $T/lock.out 2>&1; : > $T/locked; while :; do sleep 1; done'
    waitfor $O/term_next/locked; echo "next session: $(cat $O/term_next/lock.out)"
    echo "claim lock now: $(ls -d $H/state/.lock.acquire 2>/dev/null || echo none)"
    for i in 1 2 3; do "${clean[@]}" PATH="$W/bin:$PATH" FM_HOME=$H FAKE_ORCA=$O bash $W/$v/bin/fm-reset-audit.sh sweep; [ -n "$(outcome)" ] && break; done
    echo "after the lock change + sweeps: term_late=$(alive term_late) closes=[$(cat $O/calls 2>/dev/null | tr '\n' ' ')]"
    echo "outcome: $(outcome || true)"
  fi
  echo
done
