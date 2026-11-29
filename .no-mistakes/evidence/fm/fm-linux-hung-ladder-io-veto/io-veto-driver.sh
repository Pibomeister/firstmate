#!/usr/bin/env bash
# temporary: run only the I/O-veto case. args: <test-file> <label> [no-io] [idle]
src=$1 label=$2 io_mode=${3:-io} writer_mode=${4:-write}
eval "$(awk '/^test_observe_rungs_and_self_progress\(\)/{exit} {print}' "$src" | sed 's|\$(dirname "\${BASH_SOURCE\[0\]}")|tests|')"
if [ "$io_mode" = no-io ]; then
  # mutation in the private bin/ copy: the I/O counter never moves
  sed -i 's|^fhl_child_io() {  # <pid>|&\n  echo 0; return 0|' "$LADDER"
fi
if [ "$writer_mode" = idle ]; then printf '#!/usr/bin/env bash\nsleep 3600 &\nwait\n' > "$WRITER"; fi
h=$(new_home case); new_task "$h" io
"$WRITER" "$h/io-out" </dev/null >/dev/null 2>&1 &
w=$!; AGENTS="$AGENTS $w"; printf 'alive %s' "$w" > "$h/probe/io.agent"
s=$(date +%s); n=$B; first=''; last=''
while [ "$n" -le $((B + 1800)) ]; do
  tick "$h" io "$n"
  k=$(grep '^kid_' "$h/state/hung-ladder/episodes/io.sample" | head -n1); k=${k%:*}
  [ -n "$first" ] || first=$k
  last=$k
  [ "$(rows "$h" io observe)" = 0 ] || [ -n "${opened:-}" ] || opened=$(( (n - B) / 60 ))
  n=$((n + 60))
done
echo "[$label] observe_rows=$(rows "$h" io observe) episode_opened_at_fake_minute=${opened:-never} real_secs=$(($(date +%s)-s))"
echo "[$label] child cpu/io first=${first#*=} last=${last#*=}"
ledger "$h" | awk -F'\t' '$4=="io"{print "    ledger rung="$5" "$6" "$11" | "$8}' | head -n 6
for p in $(pgrep -P "$w"); do kill "$p"; done
