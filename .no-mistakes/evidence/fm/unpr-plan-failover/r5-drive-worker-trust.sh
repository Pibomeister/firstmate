#!/usr/bin/env bash
# Live: real fm-failover.sh worker -> real fm-control relaunch -> real codex in a
# fresh untrusted folder, on a lab home's private tmux server. The old claude is
# a bash stand-in showing the usage-limit auto-wait screen.
set -u
ROOT=$1 OUT=$2
LAB=$(cd "$(mktemp -d "${TMPDIR:-/tmp}/fm-lab.XXXXXX")" && pwd -P)
"$ROOT/bin/fm-lab-home.sh" create "$LAB" >/dev/null
T() { "$ROOT/bin/fm-lab-home.sh" tmux "$LAB" "$@"; }
SOCKDIR=$("$ROOT/bin/fm-lab-home.sh" tmux-dir "$LAB")
cleanup() { T kill-server >/dev/null 2>&1; "$ROOT/bin/fm-lab-home.sh" teardown "$LAB" >/dev/null 2>&1; pkill -f "$LAB" 2>/dev/null; sleep 1; pkill -9 -f "$LAB" 2>/dev/null; rm -rf "$LAB"; }
trap cleanup EXIT
printf 'tmux\n' > "$LAB/config/backend"
printf 'codex\n' > "$LAB/config/failover-order"
mkdir -p "$LAB/home/.claude"
# fresh git worktree codex was never told to trust
REPO="$LAB/repo"; WT="$LAB/wt"
git init -q -b main "$REPO"; git -C "$REPO" commit -q --allow-empty -m init
git -C "$REPO" worktree add -q -b fm/w1 "$WT"
printf 'half-done edit\n' > "$WT/work-in-progress.txt"
# stub quota-axi only (external boundary): unmeasured, non-blocking
mkdir -p "$LAB/stubbin"; printf '#!/bin/sh\nexit 1\n' > "$LAB/stubbin/quota-axi"; chmod +x "$LAB/stubbin/quota-axi"
mkdir -p "$LAB/bin"; cp /bin/cat "$LAB/bin/claude"  # a process named claude that reads its tty
printf "printf 'Claude usage limit reached.\\n\\xe2\\x9d\\xaf \\n  Continuing automatically at 4pm \\xc2\\xb7 esc to cancel\\n'; exec %s/bin/claude > %s/typed-into-old.bin\n" "$LAB" "$LAB" > "$LAB/old.sh"
T new-session -d -s fm -n fm-w1 -c "$WT" -x 120 -y 40 /bin/bash --noprofile --norc
sleep 1; T send-keys -t fm:fm-w1 "clear; . $LAB/old.sh" Enter
sleep 1
{ printf 'window=fm:fm-w1\nkind=ship\nharness=claude\nworktree=%s\nbackend=tmux\nspawn_gen=s1.w1\nbranch=fm/w1\nproject=%s\n' "$WT" "$REPO"; } > "$LAB/state/w1.meta"
printf 'working: wiring the parser [at=1]\n' > "$LAB/state/w1.status"
mkdir -p "$LAB/data/w1"; printf '# w1\nRead this file and reply done. Do not edit anything.\n' > "$LAB/data/w1/brief.md"
{
echo "=== live worker failover (head $(git -C "$ROOT" rev-parse --short HEAD)) codex=$(codex --version 2>&1)"
echo "--- old claude stand-in pane before"; T capture-pane -p -t fm:fm-w1 | sed '/^$/d'
echo "--- \$ fm-failover.sh worker w1 --reason usage_limit"
} > "$OUT"
start=$(date +%s)
if [ "${DEBUG_CONTROL:-}" = 1 ]; then T new-window -d -t fm: -n dbg -c "$ROOT" "env -u NO_MISTAKES_GATE HOME=$LAB/home FM_HOME=$LAB PATH=$LAB/stubbin:\$PATH bash -x $ROOT/bin/fm-control.sh w1 relaunch --harness codex --provider-failover --note test > $LAB/dbg.out 2>&1; touch $LAB/dbg.done"; for _ in $(seq 1 120); do [ -e $LAB/dbg.done ] && break; sleep 1; done; grep -v "^+" $LAB/dbg.out | tail -20; grep -n "ambiguous\|usage_limit_dialog\|stopped" $LAB/dbg.out | tail -30; exit 0; fi
T new-window -d -t fm: -n driver -c "$ROOT" \
  "env -u NO_MISTAKES_GATE -u FM_GATE_REFUSE_BYPASS -u FM_ROOT_OVERRIDE -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_PROJECTS_OVERRIDE HOME=$LAB/home FM_HOME=$LAB PATH=$LAB/stubbin:\$PATH bash $ROOT/bin/fm-failover.sh worker w1 --reason usage_limit > $LAB/fo.out 2>&1; echo rc=\$? >> $LAB/fo.out; touch $LAB/fo.done"
for _ in $(seq 1 200); do [ -e "$LAB/fo.done" ] && break; sleep 1; done
{
cat "$LAB/fo.out"; echo "secs=$(( $(date +%s)-start ))"
echo "--- successor pane at report"; T capture-pane -p -t fm:fm-w1 2>&1 | sed '/^$/d' | head -20
sleep 15
echo "--- successor pane 15s later"; T capture-pane -p -t fm:fm-w1 2>&1 | sed '/^$/d' | head -20
echo "--- panes"; T list-panes -a -F '#{window_name} #{pane_current_command}'
echo "--- record: $(grep '^harness=' "$LAB/state/w1.meta")"
echo "--- failover ledger"; cat "$LAB/state/.failover-w1" 2>&1
echo "--- bytes typed into old claude: $(wc -c < "$LAB/typed-into-old.bin" 2>/dev/null || echo 0)"
echo "--- uncommitted work kept: $(cat "$WT/work-in-progress.txt" 2>&1)"
echo "--- branch: $(git -C "$WT" branch --show-current)"
} | sed "s#$LAB#<lab>#g" >> "$OUT"
