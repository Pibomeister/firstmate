#!/usr/bin/env bash
# Old healthy record (host was off for 12h) -> watcher must stay silent.
T=$(mktemp -d /tmp/fm-lab.XXXXXX); LAB=$(env -u NO_MISTAKES_GATE bin/fm-lab-home.sh create "$T"); L=$T/learn; mkdir -p "$L"
trap 'rm -rf "$T"' EXIT
run() { env -u NO_MISTAKES_GATE -u TMUX TMUX_TMPDIR="$LAB" HOME="$T" FM_AK_LEARN_DIR="$L" FM_HOME="$LAB" FM_POLL=1 FM_HEARTBEAT=3 timeout 12 bin/fm-watch.sh; echo "$1: rc=$? (124/143 = still watching at 12s); queue: $(cat "$LAB/state/.wake-queue" 2>/dev/null)"; }
jq '.last_tick_at="2026-12-17T02:00:00Z"|.last_ok_at=.last_tick_at|.alert=false|.consecutive_failures=0|.failing_since=null' "$HOME/.claude/agent-kit/learn/health.json" > "$L/health.json"
touch -d '12 hours ago' "$L/health.json" "$LAB/state/.last-heartbeat"; run "12h-old healthy record"
cp "$HOME/.claude/agent-kit/learn/health.json" "$L/health.json"; run "copy of this host's current record"
