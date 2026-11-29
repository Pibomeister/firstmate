#!/usr/bin/env bash
# Runs inside a throwaway --network none Ubuntu 24.04 container. Real ps, real
# pgrep, real /proc/<pid>/exe, real signals. No test seams, no fakes.
#   /g/new = guard at 770d5668 (target), /g/old = guard at e9878586 (before fix)
set -u
pass() { echo "PASS: $*"; }
bad() { echo "FAIL: $*"; FAILED=1; }
FAILED=0
state() { awk '$1=="State:"{print $2}' "/proc/$1/status" 2>/dev/null; }
live() { local s; s=$(state "$1"); [ -n "$s" ] && [ "$s" != Z ]; }
home() {
  H=$(mktemp -d /root/home.XXXXXX); mkdir -p "$H/config"
  printf '%s\n' mode=stop-scratch proc_rss_mb=1 swap_warn_mb=99999999 proc_sustained_secs=1 scratch_stop_secs=1 alarm_repeat_secs=1 > "$H/config/memory-guard"
}
# job <dir> <TERM trap line>: a childless bash script under /tmp/fm-*, over 2 MB.
job() {
  mkdir -p "$1"; mkfifo "$1/wait"
  { printf '%s\n' "$2"
    echo 'printf -v pad "%*s" 4000000 ""'
    echo ": > '$1/ready'"
    echo "exec 3<>'$1/wait'; while :; do read -r -t 1 _ <&3; done"; } > "$1/job.sh"
  bash "$1/job.sh" >/dev/null 2>&1 &
  JOB=$!
  while [ ! -e "$1/ready" ]; do sleep 0.1; done
}
show() { echo "  pid=$1 comm=$(cat /proc/$1/comm 2>/dev/null) exe=$(readlink /proc/$1/exe 2>/dev/null) state=$(state $1) args=[$(ps -ww -o args= -p $1 2>/dev/null)]"; }
guard() { OUT=$(FM_HOME="$H" bash "/g/$1/fm-memory-guard.sh" check 2>&1); RC=$?; echo "  \$ fm-memory-guard.sh check   ($1 guard) -> exit $RC"; printf '%s\n' "$OUT" | grep -E "status=|pid $JOB " | sed 's/^/    /'; }
record() { echo "  stop record:"; cut -f1,2,4,5,6 "$H/state/memory-guard-stops.tsv" | sed 's/^/    /'; }
rows() { awk -F'\t' -v p="$JOB" '$2==p{print $5" "$6}' "$H/state/memory-guard-stops.tsv" | paste -sd'|' -; }

# On TERM: replace the script path with a FIFO (so tail blocks on it), then exec
# native tail through a link named "bash", keeping argv identical.
swap() {
  local d=$1; mkdir -p "$d/link"; ln -s /usr/bin/tail "$d/link/bash"
  job "$d" "trap 'rm \"$d/job.sh\"; mkfifo \"$d/job.sh\"; exec -a bash \"$d/link/bash\" \"$d/job.sh\"' TERM"
}

for v in old new; do
  echo; echo "== S1 exec into a native binary after TERM ($v guard) =="
  home; swap "/tmp/fm-swap-$v"; echo " before:"; show $JOB
  guard $v; sleep 2; guard $v
  if live $JOB; then echo " after:"; show $JOB; else echo " after: process $JOB is gone"; fi
  record
  if [ $v = old ]; then
    if ! live $JOB && [ "$(rows)" = "signal TERM|signal KILL|stopped KILL" ]; then pass "red: old guard sent KILL to the native binary"; else bad "old guard did not reproduce: $(rows)"; fi
  else
    if live $JOB && [ "$(readlink /proc/$JOB/exe)" = /usr/bin/tail ] && [ "$RC" = 3 ] && [ "$(rows)" = "signal TERM|stop-failed it changed after TERM and was not signalled again" ]; then pass "green: new guard sent no KILL; native binary still running"; else bad "new guard: rc=$RC rows=$(rows)"; fi
    echo " next pass (script path restored to a regular file):"; rm "/tmp/fm-swap-$v/job.sh"; : > "/tmp/fm-swap-$v/job.sh"; guard $v
    if live $JOB && printf "%s" "$OUT" | grep -q "pid $JOB .*spared (running executable is not an interpreter)" && [ "$(rows)" = "signal TERM|stop-failed it changed after TERM and was not signalled again" ]; then pass "next pass spares it as a non-interpreter and signals nothing more"; else bad "next pass: $(rows)"; fi
  fi
  kill -KILL $JOB 2>/dev/null; wait $JOB 2>/dev/null
done

for sh in TERM-honoured TERM-ignored; do
  echo; echo "== S2/S3 genuine bash scratch job, $sh (new guard) =="
  home
  if [ $sh = TERM-honoured ]; then job /tmp/fm-honour ':'; want="signal TERM|stopped TERM"; else job /tmp/fm-ignore 'trap "" TERM'; want="signal TERM|signal KILL|stopped KILL"; fi
  show $JOB; guard new; sleep 2; guard new; record
  if ! live $JOB && [ "$RC" = 3 ] && [ "$(rows)" = "$want" ]; then pass "$sh: $want"; else bad "$sh: rc=$RC rows=$(rows)"; fi
  wait $JOB 2>/dev/null
done

echo; echo "== S4 native binary behind a link named bash from the start (new guard) =="
home; d=/tmp/fm-native; mkdir -p $d/link; ln -s /usr/bin/tail $d/link/bash; mkfifo $d/job.pipe; : > $d/job.sh
# tail keeps the script path as its argument; -s/-f keep it resident
( exec -a bash $d/link/bash $d/job.sh -f >/dev/null 2>&1 ) & JOB=$!
sleep 1; show $JOB; guard new; sleep 2; guard new
if live $JOB && printf "%s" "$OUT" | grep -q "pid $JOB .*spared (running executable is not an interpreter)" && [ ! -e "$H/state/memory-guard-stops.tsv" ]; then pass "native binary named bash was never signalled"; else bad "native binary was signalled or exited"; fi
kill -KILL $JOB 2>/dev/null; wait $JOB 2>/dev/null
echo; [ $FAILED = 0 ] && echo "ALL PASS" || echo "SOME FAILED"; exit $FAILED
