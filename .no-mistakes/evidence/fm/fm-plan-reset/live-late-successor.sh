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

echo "=== A. timed-out successor is refused, then the armed watcher check ends only its terminal"
new_home a
terminal term_owner '$ROOT/bin/fm-lock.sh > $T/lock.out 2>&1; : > $T/locked; while :; do sleep 1; done'
waitfor $O/term_owner/locked; cat $O/term_owner/lock.out; started
terminal term_late "$late_successor"; waitfor $O/term_late/acked
cat $O/term_late/ack.out
echo "armed check present: $(ls $H/state/reset-audit.check.sh 2>/dev/null)"
echo "before: $(state_line)"
for i in 1 2 3 4 5 6 7 8; do echo "check run $i (load$(uptime | sed 's/.*averages://'))"
  "${clean[@]}" PATH="$W/bin:$PATH" FM_HOME=$H FAKE_ORCA=$O bash $H/state/reset-audit.check.sh
  [ -n "$(outcome)" ] && break; done
echo "after:  $(state_line)"; echo "outcome: $(outcome)"
echo "lock dirs left: $(cd $H/state; ls -d .lock.acquire .handoff-reconcile.lock 2>/dev/null | tr '\n' ' ')"
echo "saved screen: $(cat $H/data/handoff-late/$N.txt)"
echo "check file after sweep: $(ls $H/state/reset-audit.check.sh 2>/dev/null || echo disarmed)"

echo; echo "=== B. adversarial: successor exited, an unrelated job now runs in that terminal, nonce still on screen"
new_home b
terminal term_owner '$ROOT/bin/fm-lock.sh > $T/lock.out 2>&1; : > $T/locked; while :; do sleep 1; done'
waitfor $O/term_owner/locked; started
terminal term_late "$late_successor"; waitfor $O/term_late/acked
killtree $(cat $O/term_late/pid); cp $O/term_late/screen $W/screen.keep
terminal term_late 'while :; do sleep 1; done'; cp $W/screen.keep $O/term_late/screen
for i in 1 2 3 4 5 6; do
  "${clean[@]}" PATH="$W/bin:$PATH" FM_HOME=$H FAKE_ORCA=$O bash $ROOT/bin/fm-handoff-reconcile.sh --apply --report
  [ -n "$(outcome)" ] && break; done
echo "after: $(state_line)"; echo "outcome: $(outcome)"

# C. The lock owner is gone; the late successor takes the helm with the real
# fm-lock.sh after the reconciler's last look, while the close is in flight.
takeover() {  # <label> <code root whose reconciler runs>
  echo; echo "=== C. late successor grabs the session lock during the close - reconciler from $1"
  new_home c-$1
  printf '999999\n' > $H/state/.lock
  printf 'sess\nanchor_pid=999999\nbackend=orca\nterminal=term_owner\n' > $H/state/.lock-session
  mkdir -p $O/term_owner; echo 999999 > $O/term_owner/pid
  started
  terminal term_late 'bash $ROOT/bin/fm-handoff-ack.sh $N 0 > $T/ack.out 2>&1; echo "nonce=$N refused" > $T/screen; : > $T/acked
    while [ ! -e $T/go ]; do sleep 0.1; done
    $ROOT/bin/fm-lock.sh > $T/lock.out 2>&1; echo $? > $T/lock.rc; while :; do sleep 1; done'
  waitfor $O/term_late/acked; : > $O/term_late/takeover-on-close
  for i in 1 2 3 4 5 6; do
    "${clean[@]}" PATH="$W/bin:$PATH" FM_HOME=$H FAKE_ORCA=$O bash $2/bin/fm-handoff-reconcile.sh --apply --report
    [ -n "$(outcome)" ] && break; done
  echo "lock change output: $(cat $O/term_late/lock.out 2>/dev/null)"
  echo "terminal holding the session lock when the close ran: $(cat $O/term_late/owner-at-close 2>/dev/null)"
  echo "after: $(state_line)"; echo "outcome: $(outcome)"
  if [ "$(cat $O/term_late/owner-at-close 2>/dev/null)" = term_late ]; then
    echo "RESULT: the live session-lock owner's process was killed"
  else echo "RESULT: the closed terminal never owned the session lock"; fi
}
mkdir -p $W/old; git archive 895b240d bin | tar -x -C $W/old
mkdir -p $W/head; cp -R $ROOT/bin $W/head/; rm -f $W/head/bin/zz-tmp-*
for b in $W/old/bin/fm-handoff-reconcile.sh $W/head/bin/fm-handoff-reconcile.sh; do
  sed -i '' -e 's/^CALL_SECS=5 /CALL_SECS=90/' -e 's/^RUN_BUDGET=6 /RUN_BUDGET=300/' $b; done
takeover before-fix-895b240d $W/old
takeover head-d2709b2c $W/head
