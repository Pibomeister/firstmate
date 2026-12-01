#!/usr/bin/env bash
# usage: run.sh <code-root> <label> <runs> <ntasks> <evidence-dir>
set -u
ROOTC=$1 LABEL=$2 RUNS=$3 N=$4 EV=$5
W=$(mktemp -d /tmp/nmprobe.XXXXXX)
FB=$W/fakebin; mkdir -p "$FB"
cat > "$FB/no-mistakes" <<'SH'
#!/usr/bin/env bash
printf '%s\t%s\n' "$PWD" "$*" >> "$NMLOG"
if [ "${1:-}" = daemon ]; then sleep 0.87; printf '● daemon running\n'; exit 0; fi
br=$(git rev-parse --abbrev-ref HEAD 2>/dev/null); head=$(git rev-parse --short HEAD 2>/dev/null)
rid=01R$(printf '%s' "$br" | md5sum | tr -dc 'A-Z0-9' | head -c6 | tr a-z A-Z)
rid=01R$(printf '%s' "$br" | md5sum | cut -c1-6 | tr a-f A-F)
if [ "$#" = 1 ] && [ "$1" = axi ]; then
  printf 'count: 1 of 1 total\nruns[1]{id,branch,status,head,pr}:\n  %s,%s,running,%s,""\n' "$rid" "$br" "$head"; exit 0
fi
if [ "${2:-}" = status ] && [ "$#" = 2 ]; then
  printf 'current_branch: %s\nruns_on_current_branch: 1\n' "$br"; exit 0
fi
cat <<EOF
run:
  id: "$rid"
  branch: $br
  status: running
  head: "$head"
  pr: ""
  findings: none
  steps[2]{step,status,findings,duration_ms}:
    intent,completed,0,0
    review,running,0,0
  active_steps[1]{step,active_for,last_activity,agent_pid,round}:
    review,1m,now,123,1
EOF
SH
cat > "$FB/tmux" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  display-message) printf '%%1\n' ;;
  list-panes) printf '%%1\n' ;;
  capture-pane) printf 'fixture pane\nworking\n> \n' ;;
esac
exit 0
SH
chmod +x "$FB"/*
LAB=$W/lab
env -u FM_ROOT_OVERRIDE -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_PROJECTS_OVERRIDE "$ROOTC/bin/fm-lab-home.sh" create "$LAB" >/dev/null
mkdir -p "$LAB/projects" "$LAB/data" "$LAB/state"
{ echo '## In flight'; } > "$LAB/data/backlog.md"
for i in $(seq 1 "$N"); do
  wt=$LAB/projects/ship$i; mkdir -p "$wt"
  git -C "$wt" init -q; git -C "$wt" -c user.email=a@b -c user.name=t commit -q --allow-empty -m init
  git -C "$wt" checkout -q -b fm/task$i
  echo "- [ ] task$i - fixture (repo: firstmate) (kind: ship) (since 2026-11-30)" >> "$LAB/data/backlog.md"
  printf 'window=fmtest:t%s\nworktree=%s\nproject=firstmate\nharness=claude\nkind=ship\nbranch=fm/task%s\nspawn_gen=s1000000000.1.%s\n' "$i" "$wt" "$i" "$i" > "$LAB/state/task$i.meta"
  printf 'working: fixture\n' > "$LAB/state/task$i.status"
done
printf '\n## Queued\n\n## Done\n' >> "$LAB/data/backlog.md"
OUT=$EV/$LABEL.tsv; : > "$OUT"
printf 'run\twall_s\tcpu_s\tnm_calls\tdaemon_status\taxi_status\taxi_overview\taxi_status_run\n' >> "$OUT"
for r in $(seq 1 "$RUNS"); do
  export NMLOG=$W/nm-$r.log; : > "$NMLOG"
  env -u NO_MISTAKES_GATE -u FM_GATE_REFUSE_BYPASS -u FM_ROOT_OVERRIDE -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE -u FM_PROJECTS_OVERRIDE -u TMUX -u TMUX_PANE \
    PATH="$FB:$PATH" FM_HOME="$LAB" NMLOG="$NMLOG" /usr/bin/time -f '%e %U %S' -o "$W/time-$r" "$ROOTC/bin/fm-heartbeat.sh" --write >"$W/hb-$r.out" 2>"$W/hb-$r.err"
  rc=$?
  read -r e u s < "$W/time-$r"
  cpu=$(awk -v u="$u" -v s="$s" 'BEGIN{printf "%.2f", u+s}')
  tot=$(wc -l < "$NMLOG"); ds=$(grep -c $'\tdaemon status$' "$NMLOG"); as=$(grep -c $'\taxi status$' "$NMLOG"); ao=$(grep -c $'\taxi$' "$NMLOG"); ar=$(grep -c $'\taxi status --run' "$NMLOG")
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$r" "$e" "$cpu" "$tot" "$ds" "$as" "$ao" "$ar" >> "$OUT"
  [ $rc -eq 0 ] || echo "run $r rc=$rc: $(tail -3 "$W/hb-$r.err")" >> "$OUT.errors"
done
cp "$LAB/state/heartbeat.json" "$EV/$LABEL.heartbeat.json" 2>/dev/null
cp "$W/nm-$RUNS.log" "$EV/$LABEL.nm-calls-last-run.log"
rm -rf "$W"
cat "$OUT"
