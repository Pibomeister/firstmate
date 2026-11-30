#!/usr/bin/env bash
# Live drive: real fm-watchdog.sh once -> real fm-supervisor-failover.sh, in a marked lab home.
# Usage: drive.sh <root> <scenario: primary|mate-match|mate-stale>
set -u
ROOT=$1 SC=$2
LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-lab.XXXXXX")
"$ROOT/bin/fm-lab-home.sh" create "$LAB" >/dev/null
TD=$("$ROOT/bin/fm-lab-home.sh" tmux-dir "$LAB")
LT() { "$ROOT/bin/fm-lab-home.sh" tmux "$LAB" "$@"; }
cleanup() { LT kill-server >/dev/null 2>&1; "$ROOT/bin/fm-lab-home.sh" teardown "$LAB" >/dev/null 2>&1; for p in $(cat "$LAB"/*.lockpid 2>/dev/null); do kill "$p" 2>/dev/null; done; pkill -f "$LAB/fakebin/quota-axi" 2>/dev/null; chmod -R u+w "$LAB" 2>/dev/null; rm -rf "$LAB"; }
trap cleanup EXIT
mkdir -p "$LAB/fakebin" "$LAB/bin"
cp /tmp/nm-wdlive/claude-standin "$LAB/bin/claude"
cat > "$LAB/fakebin/quota-axi" <<SH
#!/usr/bin/env bash
case "\${1:-}" in --version|version) echo 0.1.99; exit 0 ;; esac
s=\$(date +%s)
echo "start \$s \$*" >> "$LAB/quota.log"
trap 'echo "killed \$(date +%s)" >> "$LAB/quota.log"; exit 143' TERM INT HUP
sleep 600 & wait \$!
SH
chmod +x "$LAB/fakebin/quota-axi"
AUTOWAIT=$'work output\nUsage limit reached. Continuing automatically at 4:00 AM\n❯ \n  ? for shortcuts'
mk_session() {  # <home> <name> <screen> <sid>
  local h=$1 n=$2 scr=$3 sid=$4 t now lp
  mkdir -p "$h/state" "$h/config" "$h/data" "$h/claude/projects/p"
  printf '%s\n' "$scr" > "$h/screen.txt"
  printf '#!/usr/bin/env bash\ncat "%s/screen.txt"\nstty -echo\n: > "%s/agent.ready"\nexec cat >> "%s/typed.log"\n' "$h" "$h" "$h" > "$h/agent.sh"
  chmod +x "$h/agent.sh"; : > "$h/typed.log"
  LT new-session -d -s "$n" -x 160 -y 40 "$h/agent.sh"
  t=$(LT list-panes -t "$n" -F '#{pane_id}' | head -n1)
  ( "$LAB/bin/claude" 3600 >/dev/null 2>&1 & echo $! > "$LAB/$n.lockpid" )
  lp=$(cat "$LAB/$n.lockpid"); now=$(date +%s)
  printf '%s\n' "$lp" > "$h/state/.lock"
  printf '%s\n' "$sid" > "$h/state/.lock-session"
  touch -t "$(date -r $((now-1)) +%Y%m%d%H%M.%S)" "$h/state/.lock" "$h/state/.lock-session"
  jq -n --arg t "$t" --arg s "$sid" --argjson e "$now" --argjson p "$lp" \
    '{schema:"fm-heartbeat.v1", generated_epoch:$e, primary:{terminal:{backend:"tmux",target:$t,present:true},session:{trusted_id:$s},writer:{anchor_pid:$p,session_id:$s}}}' > "$h/state/heartbeat.json"
  jq -cn --arg ts "$(date -u -r $((now-100)) +%Y-%m-%dT%H:%M:%SZ)" '{type:"assistant",timestamp:$ts,message:{content:[{type:"text",text:"Working."},{type:"tool_use",name:"ScheduleWakeup",input:{}}]}}' > "$h/claude/projects/p/$sid.jsonl"
  touch -t "$(date -r $((now-100)) +%Y%m%d%H%M.%S)" "$h/claude/projects/p/$sid.jsonl"
  for i in $(seq 1 100); do [ -e "$h/agent.ready" ] && break; sleep 0.1; done; sleep 0.5
  echo "$t"
}
WDCFG=$'mode=act\nkey-settle-secs=1\nmodels=\nquota-guard=off\nmemory-guard=off\nheartbeat-frozen-secs=0\nsupervisor-failover=on\nrelaunch-timeout-secs=120'
echo "codex:gpt-5.5" > "$LAB/config/supervisor-failover-candidates"
echo "agy:flash" >> "$LAB/config/supervisor-failover-candidates"
printf "command:cat >> '%s'\n" "$LAB/paged.log" > "$LAB/config/wedge-alarm"
case "$SC" in
  primary)
    T=$(mk_session "$LAB" primary "$AUTOWAIT" 00000000-0000-4000-8000-000000000001)
    printf '%s\nclaude-config-dirs=%s\n' "$WDCFG" "$LAB/claude" > "$LAB/config/watchdog" ;;
  mate-*)
    MATE="$LAB/mates/mate1"; mkdir -p "$MATE"; "$ROOT/bin/fm-lab-home.sh" create "$MATE" >/dev/null; mkdir -p "$MATE/config"
    mk_session "$LAB" primary $'Captain session\n❯ \n  ? for shortcuts' 00000000-0000-4000-8000-000000000001 >/dev/null
    T=$(mk_session "$MATE" mate1 "$AUTOWAIT" 00000000-0000-4000-8000-000000000002)
    printf '%s\nclaude-config-dirs=%s,%s\n' "$WDCFG" "$LAB/claude" "$MATE/claude" > "$LAB/config/watchdog"
    printf -- '- mate1 - lab mate (home: %s)\n' "$MATE" > "$LAB/data/secondmates.md"
    printf 'harness=claude\nkind=secondmate\nhome=%s\nworktree=%s\nmodel=default\nspawn_gen=g7\nbackend=tmux\ntmux_target=%s\n' "$MATE" "$MATE" "$T" > "$LAB/state/mate1.meta"
    cp "$MATE/config/supervisor-failover-candidates" /dev/null 2>&1
    cp "$LAB/config/supervisor-failover-candidates" "$MATE/config/" ;;
esac
if [ "$SC" = mate-stale ]; then
  # A concurrent relaunch lands after this pass observed the mate: bump its
  # generation the moment the pass records its limit-dialog row for the mate.
  ( for i in $(seq 1 1200); do
      if grep -q 'quota-guard' "$LAB/state/watchdog/actions.tsv" 2>/dev/null; then
        sed -i.bak 's/^spawn_gen=g7$/spawn_gen=g8/' "$LAB/state/mate1.meta"; echo "bumped $(date +%s)" > "$LAB/bump.log"; break; fi
      sleep 0.05; done ) &
fi
echo "=== scenario=$SC lab=$LAB"
echo "--- pane before:"; LT capture-pane -p -t "$T" | sed '/^$/d'
s=$(date +%s)
BUDGET=${BUDGET:-150}
echo "manual: fm-failover.sh worker mate1 --reason rate_limit with FM_FAILOVER_DEADLINE=start+${BUDGET}s"
out=$(cd "$ROOT" && env -u TMUX -u TMUX_PANE -u FM_STATE_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_DATA_OVERRIDE -u FM_ROOT_OVERRIDE -u FM_PROJECTS_OVERRIDE \
  TMUX_TMPDIR="$TD" PATH="$LAB/fakebin:$PATH" FM_HOME="$LAB" FM_FAILOVER_DEADLINE=$((s + BUDGET)) bash bin/fm-failover.sh worker mate1 --reason rate_limit 2>&1); rc=$?
e=$(date +%s)
echo "--- fm-failover.sh worker mate1 rc=$rc elapsed=$((e-s))s deadline_left=$((s + BUDGET - e))s"
echo "--- failover ledger:"; cat "$LAB/state/.failover-mate1" 2>/dev/null
printf '%s\n' "$out" | tail -5
echo "--- watchdog ledger rows (symptom/action/phase/detail):"; cut -f4-8 "$LAB/state/watchdog/actions.tsv" 2>/dev/null
echo "--- status gaps:"; grep -iE 'failover|auto-wait|successor' "$LAB/data/watchdog/status.md" 2>/dev/null
echo "--- page:"; cat "$LAB/paged.log" 2>/dev/null
echo "--- quota-axi reads (relative to pass start):"; awk -v s=$s '{ $2 = "+" ($2 - s) "s"; print }' "$LAB/quota.log" 2>/dev/null
echo "--- supervisor-failover.log:"; cat "$LAB/state/supervisor-failover.log" "${MATE:-/nonexistent}/state/supervisor-failover.log" 2>/dev/null
[ -z "${DEBUG:-}" ] || { echo "--- DEBUG status.md:"; cat "$LAB/data/watchdog/status.md"; echo "--- captain record:"; cat "$LAB/state/watchdog/captain"; ls -la "$LAB/state/watchdog"; }
cat "$LAB/bump.log" 2>/dev/null | awk -v s=$s '{print "generation bumped at +" ($2-s) "s"}'
[ -n "${MATE:-}" ] && { echo "--- mate meta:"; grep spawn_gen "$LAB/state/mate1.meta"; }
echo "--- pane after:"; LT capture-pane -p -t "$T" | sed '/^$/d'
echo "--- typed into watched pane:"; cat "${MATE:-$LAB}/typed.log"; echo "(end typed)"
n=primary; [ -n "${MATE:-}" ] && n=mate1; p=$(cat "$LAB/$n.lockpid"); kill -0 "$p" 2>/dev/null && echo "old session process $p still alive" || echo "old session process $p gone"
