#!/usr/bin/env bash
# Live drive: real fm-stall-watch.sh / fm-watch.sh -> real fm-failover.sh -> fm-control -> fm-spawn
# relaunching a stopped Claude stand-in onto a Codex stand-in that never leaves "Loading workspace...".
# usage: <root> <stall|watch>
set -u
ROOT=$1; MODE=$2
LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-lab.XXXXXX"); LAB=$(cd "$LAB" && pwd -P)
SOCK="fm-lab-nm-$$"; ID=fo-live; SES="fo-live-$$"; SRV=
cleanup(){ [ -z "$SRV" ] || kill "$SRV" 2>/dev/null; env -u TMUX -u TMUX_PANE tmux -L "$SOCK" kill-server >/dev/null 2>&1; sleep 1; chmod -R u+w "$LAB"; rm -rf "$LAB" || { sleep 3; rm -rf "$LAB"; }; }
trap cleanup EXIT
bash "$ROOT/bin/fm-lab-home.sh" create "$LAB/home" >/dev/null || { echo lab-create-failed; exit 9; }
mkdir -p "$LAB/home/state" "$LAB/home/config" "$LAB/home/data/$ID" "$LAB/fakebin" "$LAB/user-home/.claude" "$LAB/codex-home"
printf 'tmux\n' > "$LAB/home/config/backend"
git init -q -b main "$LAB/project"; git -C "$LAB/project" -c user.name=t -c user.email=t@t commit -q --allow-empty -m init
git -C "$LAB/project" worktree add -q -b "fm/$ID" "$LAB/worktree"
printf 'unfinished work\n' > "$LAB/worktree/unfinished.txt"
printf '# Task\n## Captain'"'"'s intent\nContinue.\n\n## Firstmate spec\nMode: no-mistakes.\n' > "$LAB/home/data/$ID/brief.md"
if [ "$MODE" = stall ]; then ERRLINE='⏺ The model stopped responding before the turn finished.'; else ERRLINE="⏺ API Error: Request rejected (429) · This request would exceed your account's rate limit."; fi
cat > "$LAB/claude.c" <<C
#include <stdio.h>
#include <string.h>
int main(void){ char b[4096]; const char*r="────────";
 printf("\033[2J\033[H%s\n%s\n❯ \n%s\n  ⏵⏵ auto mode on\033[2A\033[3G", "$ERRLINE", r, r); fflush(stdout);
 while(fgets(b,sizeof b,stdin)){ b[strcspn(b,"\r\n")]=0; if(!strcmp(b,"/exit")) return 0; } return 0; }
C
cc -o "$LAB/fakebin/claude" "$LAB/claude.c" 2>&1 || exit 9
cp /tmp/fm-nm-live/codex-bin "$LAB/fakebin/codex"
chmod +x "$LAB"/fakebin/*
cat > "$LAB/home/state/$ID.meta" <<META
window=$SES:fm-$ID
endpoint_task_id=$ID
worktree=$LAB/worktree
project=$LAB/project
harness=claude
kind=ship
mode=no-mistakes
yolo=off
tasktmp=$LAB/tasktmp
model=default
effort=default
spawn_gen=s1.$ID
branch=fm/$ID
META
printf 'working: unfinished gate work\n' > "$LAB/home/state/$ID.status"
printf 'codex\n' > "$LAB/home/config/failover-order"
PATH="$LAB/fakebin:$PATH" env -u TMUX -u TMUX_PANE tmux -L "$SOCK" new-session -d -x 160 -y 50 -s "$SES" -n "fm-$ID" -c "$LAB/worktree" /bin/bash --noprofile --norc
SOCKET=$(env -u TMUX -u TMUX_PANE tmux -L "$SOCK" display-message -p -t "$SES:fm-$ID" '#{socket_path}')
SERVER_PID=$(env -u TMUX -u TMUX_PANE tmux -L "$SOCK" display-message -p -t "$SES:fm-$ID" '#{pid}')
env -u TMUX -u TMUX_PANE tmux -L "$SOCK" send-keys -t "$SES:fm-$ID" "$LAB/fakebin/claude" Enter
sleep 2
if [ "$MODE" = stall ]; then
  PORT=$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1])')
  cat > "$LAB/jev.py" <<'PY'
import http.server, json, sys
class H(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        self.rfile.read(int(self.headers.get('Content-Length','0')))
        b=json.dumps({"model":"jev-latest","answers":{"verdict":{"choice":"api_error","confidence":0.9,"probabilities":{}}},"usage":{"input_tokens":1,"output_tokens":1}}).encode()
        self.send_response(200); self.send_header('Content-Type','application/json'); self.send_header('Content-Length',str(len(b))); self.end_headers(); self.wfile.write(b)
    def log_message(self,*a): pass
http.server.HTTPServer(("127.0.0.1",int(sys.argv[1])),H).serve_forever()
PY
  python3 -I "$LAB/jev.py" "$PORT" & SRV=$!
  printf 'TYPESAFE_API_KEY=lab-key\nTYPESAFE_BASE=http://127.0.0.1:%s\n' "$PORT" > "$LAB/home/.env"
  sleep 1
fi
export FM_HOME="$LAB/home"
export HOME="$LAB/user-home" PATH="$LAB/fakebin:$PATH" CODEX_HOME="$LAB/codex-home"
export TMUX="$SOCKET,$SERVER_PID,0" FM_SPAWN_NO_GUARD=1 FM_CONTROL_POLL=0.1 CLAUDE_CONFIG_DIR=''
export FM_CONTROL_EXIT_WAIT=3 FM_CONTROL_LAUNCH_WAIT=8
unset NO_MISTAKES_GATE FM_GATE_REFUSE_BYPASS FM_ROOT_OVERRIDE FM_PROJECTS_OVERRIDE FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE TYPESAFE_API_KEY TYPESAFE_BASE
echo "--- old pane before:"; env -u TMUX -u TMUX_PANE tmux -L "$SOCK" capture-pane -p -t "$SES:fm-$ID" | sed '/^$/d'
start=$(date +%s)
if [ "$MODE" = stall ]; then
  echo "--- fm-stall-watch.sh check $ID (pass 1):"; (cd "$ROOT" && bash bin/fm-stall-watch.sh check "$ID" 2>&1 | tail -3)
  echo "--- fm-stall-watch.sh check $ID (pass 2):"; (cd "$ROOT" && bash bin/fm-stall-watch.sh check "$ID" 2>&1 | tail -3)
  echo "--- stall-watch report:"; cat "$LAB/home/state/stall-watch"/.report.* 2>/dev/null
else
  for n in 1 2 3 4 5 6 7 8; do
    echo "--- fm-watch.sh poll $n:"; (cd "$ROOT" && FM_WATCH_ONCE=1 timeout 400 bash bin/fm-watch.sh > "$LAB/watch.out" 2>&1; echo "watch poll $n rc=$?"); grep -iE 'relaunched|launch screen|moved to the next|failover' "$LAB/watch.out" | head -5
    grep -qE 'relaunched|moved to the next|failover' "$LAB/watch.out" 2>/dev/null && break
    tail -1 "$LAB/watch.out"
    # Handle and acknowledge the delivered wakes as the supervisor does, so the next poll moves on.
    d=$(cd "$ROOT" && bash bin/fm-wake-drain.sh 2>&1); cp "$LAB/home/state/.wake-queue" "$LAB/wake-queue.copy.$n" 2>/dev/null
    ack=$(printf '%s\n' "$d" | sed -n 's/.*WAKE_ACK_REQUIRED[^b]*\(bin\/fm-wake-drain.sh --ack-through [0-9]* --recovery-generation [^ ]*\).*/\1/p' | head -1)
    echo "drain ack: ${ack:-none}"; [ -z "$ack" ] || (cd "$ROOT" && bash $ack >/dev/null 2>&1)
  done
  echo "--- triage log (failover):"; grep -rh 'provider failover' "$LAB/home/state" 2>/dev/null | tail -3
fi
echo "--- wake queue check rows:"; cat "$LAB"/wake-queue.copy.* "$LAB/home/state/.wake-queue" 2>/dev/null | grep -E "failover|relaunched" | sort -u | grep -iE 'relaunch|launch|moved' | tail -3
echo "elapsed=$(( $(date +%s)-start ))s"
echo "--- pane after:"; env -u TMUX -u TMUX_PANE tmux -L "$SOCK" capture-pane -p -t "$SES:fm-$ID" | sed '/^$/d' | head -5
echo "--- meta harness: $(sed -n 's/^harness=//p' "$LAB/home/state/$ID.meta")"
echo "--- worktree kept: $(cat "$LAB/worktree/unfinished.txt") branch=$(git -C "$LAB/worktree" branch --show-current)"
echo "--- dispatch-log:"; tail -3 "$LAB/home/state/dispatch-log.tsv" 2>/dev/null
[ -z "${DEBUG:-}" ] || { tail -20 "$LAB/watch.out" 2>/dev/null; }; true
