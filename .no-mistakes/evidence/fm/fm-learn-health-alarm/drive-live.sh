#!/usr/bin/env bash
# Real `ak learn memory tick` (isolated HOME) -> real fm-watch.sh in a lab home.
set -u
BUN=~/.local/bin/bun
CLI=~/.local/share/ak-learn/runtime/src/cli.ts
T=$(mktemp -d /tmp/fm-lab.XXXXXX); LAB=$(env -u NO_MISTAKES_GATE bin/fm-lab-home.sh create "$T")
U=$(mktemp -d /tmp/ak-user.XXXXXX); L=$U/.claude/agent-kit/learn; mkdir -p "$L"
trap 'kill ${W:-} 2>/dev/null; wait 2>/dev/null; rm -rf "$LAB" "$T" "$U"' EXIT
say() { printf '\n=== %s\n' "$*"; }
tick() {
  (cd "$U" && env -i PATH="$PATH" HOME="$U" AK_LEARN_ALERT_AFTER=2 AK_LEARN_JUDGE=/bin/false "$BUN" "$CLI" learn memory tick) 2>&1 | cut -c1-200
  echo "health.json: $(jq -c 'del(.daily)' "$L/health.json")"; echo "ALERT file: $(cat "$L/ALERT" 2>/dev/null || echo absent)"
}
# FM_AK_LEARN_DIR stays unset, so the default $HOME/.claude path is what is proven.
W_ENV=(env -u NO_MISTAKES_GATE -u FM_AK_LEARN_DIR -u CLAUDE_CONFIG_DIR -u TMUX HOME="$U" TMUX_TMPDIR="$LAB" FM_HOME="$LAB" FM_POLL=1 FM_HEARTBEAT=3 FM_HEARTBEAT_MAX=3)
start() { stopw; rm -f "$U/out"; "${W_ENV[@]}" "$@" bin/fm-watch.sh > "$U/out" 2> "$U/err" & W=$!; }
woke() { # wait up to $1 s for the watcher to exit
  local i; for ((i=0;i<$1;i++)); do kill -0 $W 2>/dev/null || { wait $W; echo "watcher EXITED rc=$? stdout: $(cat "$U/out")"; W=; return 0; }; sleep 1; done
  echo "watcher still running after ${1}s, stdout: '$(cat "$U/out")'; heartbeat age $(( $(date +%s) - $(stat -c %Y "$LAB/state/.last-heartbeat") ))s"; return 1; }
stopw() { [ -z "${W:-}" ] || { kill $W; wait $W 2>/dev/null; W=; }; }
handle() { # supervisor drains and acknowledges
  local a; "${W_ENV[@]}" bin/fm-wake-drain.sh > "$U/d" 2> "$U/de"; grep -h 'ak' "$U/d" "$U/de" | cut -c1-300
  a=$(sed -n 's/^WAKE_ACK_REQUIRED:.*\(--ack-through .*\)$/\1/p' "$U/de"); [ -z "$a" ] || "${W_ENV[@]}" bin/fm-wake-drain.sh $a 2>&1 | tail -2; }

say "S1 watcher running, no ak learn record"; start; woke 20
say "S2 first real failed tick (below threshold)"; tick; woke 10
say "S3 second real failed tick: ak raises ALERT, RUNNING watcher must wake"; tick; woke 30
echo "marker: $(cat "$LAB/state/.ak-learn-alarm")"; echo "queue: $(cat "$LAB/state/.wake-queue")"
echo "-- supervisor drain"; handle
say "S4 third failed tick, same run: no repeat after watcher restart"; tick; start; woke 15; stopw
say "S5 half-written record then same alert: no repeat"; cp "$L/health.json" "$U/h"; head -c 60 "$U/h" > "$L/health.json"; start; woke 10; cp "$U/h" "$L/health.json"; woke 10; stopw
say "S6 recovery through a real ok tick (empty claude-mem database)"
mkdir -p "$U/.claude-mem"; python3 - "$U/.claude-mem/claude-mem.db" <<'PY'
import sqlite3,sys
c=sqlite3.connect(sys.argv[1])
c.execute("create table observations(id integer primary key,memory_session_id text,project text,type text,title text,subtitle text,narrative text,facts text,concepts text,files_read text,files_modified text,discovery_tokens int,created_at text,created_at_epoch int)")
c.execute("create table sdk_sessions(id integer primary key,memory_session_id text,content_session_id text,project text,platform_source text,started_at_epoch int,completed_at_epoch int)")
c.execute("create table user_prompts(id integer primary key,content_session_id text,prompt_number int,prompt_text text,created_at text,created_at_epoch int)")
c.execute("create table tool_uses(id integer primary key,content_session_id text,memory_session_id text,project text,tool_name text,tool_input text,tool_response text,cwd text,created_at text,created_at_epoch int)")
c.commit()
PY
tick; start; woke 12; echo "marker: $(cat "$LAB/state/.ak-learn-alarm" 2>/dev/null || echo absent)"; stopw
say "S7 new failing run alarms again, with last ok named"; rm -rf "$U/.claude-mem"; tick; sleep 1; tick; start; woke 30; echo "-- supervisor drain"; handle; stopw
say "S8 secondmate home stays silent on a fresh alert"; rm -f "$LAB/state/.ak-learn-alarm"; echo x > "$LAB/.fm-secondmate-parent"; start; woke 15; stopw; rm "$LAB/.fm-secondmate-parent"
say "S9 FM_AK_LEARN_DIR set empty turns the check off"; start FM_AK_LEARN_DIR=; woke 15; stopw
say "S10 control: same state, neither exclusion, alarms"; start; woke 30; handle
say "watcher stderr"; tail -5 "$U/err"
