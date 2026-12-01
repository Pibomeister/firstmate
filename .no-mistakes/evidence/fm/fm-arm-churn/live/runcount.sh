#!/usr/bin/env bash
EV=~/.no-mistakes/evidence/01M8SH6J8T32SM16YG0Z5K9JGD/live
W={run-worktree}
CHK=${CHK:-1}
export CHK
for v in new base; do
  r=$W; [ "$v" = base ] && r=/tmp/fmlive/base
  echo "== $v (stall check every ${CHK}s)"
  unshare -r -p -f --mount-proc /tmp/fmlive/count.sh "$r"
done 2>&1 | tee "$EV/${OUTNAME:-fork-count-chk$CHK-poll${POLL:-1}.txt}"
