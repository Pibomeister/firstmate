#!/usr/bin/env bash
# ab.sh <base-root> <head-root> : real refresh + real snapshot producer, disposable homes
set -u
D=$(mktemp -d /tmp/fmabrun.XXXXXX); trap 'rm -rf "$D"' EXIT
mkdir $D/tmux; unset TMUX TMUX_PANE NO_MISTAKES_GATE; export TMUX_TMPDIR=$D/tmux
mk() { # home lanes
  mkdir -p $1/{state,data,config,projects}; echo '# home' > $1/AGENTS.md; echo mate > $1/.fm-secondmate-home
  { echo '## In flight'; for i in $(seq 1 $2); do echo "- [ ] lane-$i - Lane $i (repo: firstmate) (kind: ship) (since 2026-08-28)"; done; printf '\n## Queued\n\n## Done\n'; } > $1/data/backlog.md
  for i in $(seq 1 $2); do git init -q $1/projects/l$i; git -C $1/projects/l$i -c user.name=t -c user.email=t@t commit -q --allow-empty -m i
   printf 'window=lab:fm-lane-%s\nworktree=%s\nproject=firstmate\nharness=claude\nkind=ship\nmode=no-mistakes\n' $i $1/projects/l$i > $1/state/lane-$i.meta
   echo 'working: building' > $1/state/lane-$i.status; done; }
temps() { find $1/state -maxdepth 1 \( -name '.home-summary.json.*' -o -name '.home-summary-error.*' \) | wc -l; }
ref() { local r=$1 h=$2; shift 2; FM_HOME=$h FM_ROOT_OVERRIDE=$r $r/bin/fm-home-summary-refresh.sh "$@"; }
killone() { # root home : SIGKILL the lock-owning worker while real producer is running
  ref $1 $2 >/dev/null 2>&1 & local p=$! i=0 w=
  while [ $i -lt 2000 ]; do w=$(cat $2/state/.home-summary-refresh.lock/pid 2>/dev/null); [ -n "$w" ] && grep -q '^backlog' $2/state/.home-summary-stage.* 2>/dev/null && break; sleep .01; i=$((i+1)); done
  kill -KILL "$w" || echo "kill missed"; wait $p 2>/dev/null; echo -n " rc=$?"; }
B=$1; H=$2
echo "== 1. SIGKILL the worker 5 times mid-collection (4 lanes, real producer)"
for v in BEFORE AFTER; do r=$B; [ $v = AFTER ] && r=$H; h=$D/k$v; mk $h 4; echo -n "$v:"; for n in 1 2 3 4 5; do killone $r $h; echo -n " leaked=$(temps $h)"; done; echo
 ref $r $h; echo "$v: next refresh exit=$? leaked=$(temps $h) ledger_mode=$(stat -c %a $h/state/home-summary.json) lanes_in_ledger=$(jq '.active_children|length' $h/state/home-summary.json) valid_json=$(jq -r .schema $h/state/home-summary.json)"; ls -A $h/state | grep home-summary | sed 's/^/    /'; done
echo "== 2. Deadline grace-KILL: chmod hangs ignoring TERM during publish (--best-effort, 6s deadline); failure record must stay"
mkdir $D/hang; printf '#!/bin/bash\ncase "$*" in *home-summary.json*) trap "" TERM; sleep 12;; *) exec /usr/bin/chmod "$@";; esac\n' > $D/hang/chmod; chmod +x $D/hang/chmod
for v in BEFORE AFTER; do ( r=$B; [ $v = AFTER ] && r=$H; h=$D/h$v; mk $h 0
 for n in 1 2 3; do rm -f $h/state/.home-summary-refresh.backoff; PATH=$D/hang:$PATH FM_HOME_SUMMARY_TIMEOUT=6 ref $r $h --best-effort; echo "$v: attempt $n exit=$? leaked=$(temps $h)"; done
 sed 's/^/    log: /' $h/state/.home-summary-refresh.log ) > $D/o$v 2>&1 & done; wait; cat $D/oBEFORE $D/oAFTER
echo "== 3. Existing leaked files, log, backoff, locks in a home are not deleted (AFTER)"
h=$D/old; mk $h 1; for i in $(seq 1 200); do echo old$i > $h/state/.home-summary.json.AbC$i; echo e$i > $h/state/.home-summary-error.AbC$i; done
echo '[old] earlier failure' > $h/state/.home-summary-refresh.log; s1=$(cd $h/state; cat .home-summary.json.AbC* .home-summary-error.AbC* .home-summary-refresh.log|sha256sum)
killone $H $h; ref $H $h; echo; echo "refresh exit=$?"; s2=$(cd $h/state; cat .home-summary.json.AbC* .home-summary-error.AbC* .home-summary-refresh.log|sha256sum)
echo "old files remaining=$(temps $h) (seeded 400), contents+log unchanged=$([ "$s1" = "$s2" ] && echo yes || echo NO)"
printf '#!/bin/bash\nexit 7\n' > $D/hang/jq; chmod +x $D/hang/jq
PATH=$D/hang:$PATH ref $H $h --best-effort; echo "failed best-effort exit=$? backoff: $(tr '\n' ' ' < $h/state/.home-summary-refresh.backoff); log lines=$(wc -l < $h/state/.home-summary-refresh.log); old files=$(temps $h)"
b=$(cat $h/state/.home-summary-refresh.backoff); ref $H $h --best-effort; [ "$b" = "$(cat $h/state/.home-summary-refresh.backoff)" ] && echo "attempt during backoff: skipped, record kept"
echo "== 4. Contention (AFTER): 8 direct + 8 best-effort refreshes racing 8 fleet snapshots"
h=$D/race; mk $h 2; ref $H $h; fails=0; ps=()
for n in 1 2 3 4 5 6 7 8; do ref $H $h 2>>$D/err & ps+=($!); ref $H $h --best-effort & ps+=($!); FM_HOME=$h FM_ROOT_OVERRIDE=$H $H/bin/fm-fleet-snapshot.sh --secondmate-home-summary >/dev/null 2>&1 & done
for p in ${ps[@]}; do wait $p || fails=$((fails+1)); done; wait
echo "non-zero exits=$fails stderr=[$(cat $D/err)] log=[$(cat $h/state/.home-summary-refresh.log 2>/dev/null)] backoff=$([ -e $h/state/.home-summary-refresh.backoff ] && echo PRESENT || echo none) temps=$(temps $h) ledger=$(jq -r .schema $h/state/home-summary.json)"
echo "== 5. Symlink planted at the fixed name (AFTER)"
echo precious > $D/victim; ln -s $D/victim $h/state/.home-summary.json.tmp; ref $H $h; echo "exit=$? victim=[$(cat $D/victim)] ledger is regular file=$([ -f $h/state/home-summary.json ] && [ ! -L $h/state/home-summary.json ] && echo yes) temps=$(temps $h)"
