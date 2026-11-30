#!/usr/bin/env bash
# Live: drive bin/fm-handoff-close.sh against a REAL tmux 3.6a server on a
# private TMUX_TMPDIR (never the default server). The predecessor is a
# claude-named bash running in a real pane; mode=survivor also starts a child
# in that pane that ignores SIGHUP; mode=unread puts a ps stub on PATH that
# fails only the whole-table reads.
set -eu
ROOT=$1 MODE=$2
LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-lab.XXXXXX")
BIN="$LAB/bin"; mkdir -p "$LAB/state" "$LAB/data" "$LAB/tmux" "$BIN"
ln -s /bin/bash "$BIN/claude"
export PATH="$BIN:$PATH" TMUX_TMPDIR="$LAB/tmux" FM_HOME="$LAB" FM_STATE_OVERRIDE="$LAB/state" FM_TEST_SEAM=1
export FM_HANDOFF_CLOSE_RECORD_WAIT_SECS=0 FM_HANDOFF_CLOSE_VERIFY_SECS=4
unset TMUX TMUX_PANE ORCA_TERMINAL_HANDLE TERM_PROGRAM FM_BACKEND FM_SUPERVISOR_TARGET FM_SUPERVISOR_BACKEND
unset HERDR_ENV HERDR_PANE_ID HERDR_SESSION ZELLIJ CLAUDE_PID CLAUDE_CODE_SESSION_ID FM_SESSION_ENDPOINT_META
cleanup() { tmux kill-server 2>/dev/null || true; for f in "$LAB"/*.pid; do [ -f "$f" ] && kill "$(cat "$f")" 2>/dev/null || true; done; rm -rf "$LAB"; }
trap cleanup EXIT
STATE="$LAB/state"
. "$ROOT/bin/fm-wake-lib.sh"; . "$ROOT/bin/fm-session-lock-lib.sh"; . "$ROOT/bin/fm-handoff-lib.sh"
LOOP='while [ "$SECONDS" -lt 120 ]; do sleep 0.2; done'
SURV=0; [ "$MODE" = survivor ] && SURV=1
# Pane: a login-ish shell that hosts the predecessor harness (and maybe a HUP-immune child).
tmux new-session -d -s pred -x 120 -y 30 bash -c '
  if [ "$3" = 1 ]; then bash -c "trap \"\" HUP; echo \$\$ > $1/surv.pid; $2" & fi
  claude -c "$2" & echo $! > "$1/pred.pid"; wait' fixture "$LAB" "$LOOP" "$SURV"
PANE=$(tmux display-message -p -t pred '#{pane_id}')
(claude -c "echo \$\$ > $LAB/succ.pid; $LOOP" &)
for _ in $(seq 100); do [ -s "$LAB/pred.pid" ] && [ -s "$LAB/succ.pid" ] && { [ $SURV = 0 ] || [ -s "$LAB/surv.pid" ]; } && break; sleep 0.05; done
PRED=$(cat "$LAB/pred.pid") SUCC=$(cat "$LAB/succ.pid")
echo "== real tmux $(tmux -V) pane=$PANE pane_pid=$(tmux display-message -p -t "$PANE" '#{pane_pid}') pred=$PRED succ=$SUCC surv=$(cat "$LAB/surv.pid" 2>/dev/null || echo none)"
echo "== process tree before:"; ps -o pid=,ppid=,comm= -p "$(tmux display-message -p -t "$PANE" '#{pane_pid}')",$PRED$( [ $SURV = 1 ] && echo ",$(cat "$LAB/surv.pid")")
DOC="$LAB/data/handoff.md"; printf '# Handoff\n' > "$DOC"; SHA=$(fm_handoff_hash "$DOC")
NONCE=0123456789abcdef0123456789abcdef
start=$(fm_session_process_start "$SUCC")
printf '%s\n' "$SUCC" > "$STATE/.lock"
printf '\nanchor_pid=%s\nanchor_start=%s\nbackend=orca\nterminal=term_successor\nworktree=%s\n' "$SUCC" "$start" "$LAB" > "$STATE/.lock-session"
jq -n --arg nonce "$NONCE" --arg sha "$SHA" --arg doc "$DOC" --argjson pid "$SUCC" --arg start "$start" \
  --argjson ppid "$PRED" --arg pstart "$(fm_session_process_start "$PRED")" --arg pt "$PANE" \
  '{version:1,nonce:$nonce,sha256:$sha,harness_pid:$pid,fm_lock_pid:$pid,harness_start:$start,terminal_handle:"term_successor",
    handoff:$doc,predecessor_pid:$ppid,predecessor_start:$pstart,predecessor_backend:"tmux",predecessor_terminal:$pt}' > "$LAB/data/handoff-ack-$NONCE.json"
printf 'pid=%s\nnonce=%s\n' "$SUCC" "$NONCE" > "$STATE/.handoff-successor"
if [ "$MODE" = unread ]; then
  printf '#!/usr/bin/env bash\ncase "${1:-}" in -A|-ef) exit 1 ;; esac\nexec %q "$@"\n' "$(command -v ps)" > "$BIN/ps"; chmod +x "$BIN/ps"
fi
echo "== bin/fm-handoff-close.sh $NONCE"
rc=0; bash "$ROOT/bin/fm-handoff-close.sh" "$NONCE" || rc=$?
rm -f "$BIN/ps"
echo "== exit=$rc"
echo "== event log:"; cat "$STATE/handoff-events.log"
echo "== after: pane listed? $(tmux list-panes -a -F '#{pane_id}' 2>/dev/null | grep -cx "$PANE" || true)"
kill -0 "$PRED" 2>/dev/null && echo "predecessor $PRED ALIVE" || echo "predecessor $PRED gone"
kill -0 "$SUCC" 2>/dev/null && echo "successor $SUCC alive" || echo "successor $SUCC GONE"
[ $SURV = 1 ] && { kill -0 "$(cat "$LAB/surv.pid")" 2>/dev/null && echo "survivor $(cat "$LAB/surv.pid") still running (not stopped)" || echo "survivor GONE"; }
exit 0
