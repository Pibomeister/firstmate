umask 022
ROOT={run-worktree}
D=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
unset NO_MISTAKES_GATE FM_GATE_REFUSE_BYPASS FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE TMUX TMUX_PANE
export PATH="$D/fake:$PATH" NM_HOME="$D/nmhome" FM_PROCEVENT_CLAIM_ROOT="$D/claims"
mkdir -p "$NM_HOME"
status_toon() { # status ci-status [branch]
cat <<EOF
run:
  id: "RUN1"
  branch: ${3:-fm/task}
  status: $1
  head: "$(cut -c1-8 "$H/nm/runhead")"
  findings: none
  steps[2]{step,status,findings,duration_ms}:
    review,completed,0,0
    ci,$2,0,0
EOF
}
mk() { # name -> lab home with real tmux endpoint and git worktree
  H="$D/$1"; mkdir -p "$H"; "$ROOT/bin/fm-lab-home.sh" create "$H" >/dev/null
  TD=$("$ROOT/bin/fm-lab-home.sh" tmux-dir "$H"); export TMUX_TMPDIR="$TD"
  mkdir -p "$H/nm" "$H/workdir"
  git init -q -b fm/task "$H/workdir"
  git -C "$H/workdir" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m base
  git -C "$H/workdir" rev-parse HEAD > "$H/nm/runhead"
  : > "$H/nm/calls"
  echo '● daemon running (pid 1)' > "$H/nm/daemon"
  status_toon running pending > "$H/nm/status"
  "$ROOT/bin/fm-lab-home.sh" tmux "$H" new-session -d -s lab -n fm-ship 'cat' || return 1
  printf 'window=lab:fm-ship\nworktree=%s/workdir\nproject=lab\n' "$H" > "$H/state/ship.meta"
}
move_head() { git -C "$H/workdir" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m moved; }
arm() { FM_HOME="$H" "${CODE:-$ROOT}/bin/fm-procevent-no-mistakes.sh" arm ship; }
results() { ls "$H/state/procevent-inbox/"*.result 2>/dev/null; }
wait_result() { local i=0; while [ -z "$(results)" ]; do i=$((i+1)); [ $i -lt ${1:-100} ] || return 1; sleep 1; done; }
report() {
  local r; r=$(results | head -1)
  echo "--- results: $(results | wc -l)"
  if [ -n "$r" ]; then
    echo "classify: $(FM_HOME=$H "${CODE:-$ROOT}/bin/fm-procevent-no-mistakes.sh" classify "$r")"; echo "--- capture:"; cat "$r"
    FM_HOME="$H" "${CODE:-$ROOT}/bin/fm-procevent.sh" reconcile >/dev/null 2>&1
    echo "--- task inbox records: $(ls "$H/state/ship.inbox/"*.msg 2>/dev/null | wc -l)"
  fi
  echo "--- CLI calls:"; cat "$H/nm/calls"
}
cleanup() {
  for s in $(FM_HOME="$H" "$ROOT/bin/fm-procevent.sh" list 2>/dev/null | awk '/^nm-/{print $1}'); do FM_HOME="$H" "$ROOT/bin/fm-procevent.sh" retire "$s" >/dev/null 2>&1; done
  "$ROOT/bin/fm-lab-home.sh" tmux "$H" kill-server >/dev/null 2>&1; "$ROOT/bin/fm-lab-home.sh" teardown "$H" >/dev/null 2>&1
}
