#!/bin/bash
set -u
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
export FM_HOME="$ROOT/.validation/lab2" ORCA_USER_DATA_PATH="$ROOT/.validation/orca-profile" FM_ORCA_CLI_CACHE=0
export CODEX_HOME="$ROOT/.validation/code-home" BASH_ENV="$ROOT/.validation/ack-env.sh"
unset FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_CONFIG_OVERRIDE FM_DATA_OVERRIDE FM_PROJECTS_OVERRIDE FM_SUPERVISOR_TARGET FM_SUPERVISOR_BACKEND FM_HANDOFF_NONCE TMUX TMUX_PANE ZELLIJ HERDR_ENV
EVIDENCE=~/.no-mistakes/evidence/01M8XKYE458MR5YXQFX73VAAFY
export ORCA_TERMINAL_HANDLE=term_79781fbe-2ace-4d78-b04e-56053134d09b TERM_PROGRAM=Orca
port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')
printf 'ws://127.0.0.1:%s\n' "$port" > "$ROOT/.validation/remote-address"
python3 "$ROOT/.validation/run-app-server.py" "$ROOT" "$port" > "$EVIDENCE/real-shared-app-server.log" 2>&1 &
printf '%s\n' "$!" > "$ROOT/.validation/server-manager.pid"
python3 - "$port" <<'PY'
import socket, sys, time
for _ in range(200):
    try:
        socket.create_connection(('127.0.0.1',int(sys.argv[1])), .2).close()
        break
    except OSError:
        time.sleep(.1)
else:
    sys.exit(1)
PY
cp "$FM_HOME/state/.lock-session" "$EVIDENCE/shared-predecessor-session.txt"
printf 'holder=%s\n' "$(cat "$FM_HOME/state/.lock")" > "$FM_HOME/state/.lease-live-fixture"
bash "$ROOT/bin/fm-handoff-launch.sh" --harness codex "$FM_HOME/handoff.md" > "$EVIDENCE/shared-live-launch.txt" 2>&1
printf '%s\n' "$?" > "$EVIDENCE/shared-live-launch.exit"
