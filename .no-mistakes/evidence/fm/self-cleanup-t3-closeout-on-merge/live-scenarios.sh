#!/usr/bin/env bash
# Live scenarios for automatic closeout on merge, driven against the real
# bin/fm-closeout.sh and bin/fm-teardown.sh in disposable fixture homes.
set -u
cd "$1"
# Reuse the colocated test's fixture builder (real git origin, task worktree, fake tmux/gh only).
src=$(mktemp "$PWD/tests/.live-src.XXXXXX"); sed '/^fm_test_run/,$d' tests/fm-closeout.test.sh > "$src"
. "$src"; rm -f "$src"
say() { printf '\n=== %s\n' "$*"; }
show() { echo "--- $1"; cat "$1" 2>/dev/null || echo "(absent)"; }
dueD() { RC=0; OUT=$(FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$C/home" FM_STATE_OVERRIDE="$C/state" \
  FM_DATA_OVERRIDE="$C/data" FM_CONFIG_OVERRIDE="$C/config" PATH="$C/fakebin:$PATH" "$CLOSEOUT" due 2>&1) || RC=$?
  echo "due rc=$RC out=[$OUT]"; }
q() { FM_HOME="$C/home" FM_STATE_OVERRIDE="$C/state" "$CLOSEOUT" queue task-x1; echo "queue rc=$?"; }

say "S1 default grace: fresh merge is held 5 min, then closed with no supervisor"
new_case s1; q; show "$C/state/task-x1.closeout-due"
dueD; [ -f "$C/state/task-x1.meta" ] && echo "RESULT fresh entry kept inside default 300s grace"
sed "s/^merged_at=.*/merged_at=$(( $(date +%s) - 301 ))/" "$C/state/task-x1.closeout-due" > "$C/m" && mv "$C/m" "$C/state/task-x1.closeout-due"
dueD; show "$C/state/task-x1.meta"; show "$C/state/task-x1.closeout-due"; ls -d "$W" 2>/dev/null || echo "worktree $W removed"
grep -E '^(closeout v1|check |result=)' "$C/data/task-x1/closeout.receipt"

say "S2 captain hold keeps the task (real tasks-axi backlog)"
new_case s2
printf '# Backlog\n\n## In flight\n\n## Queued\n\n## Done\n' > "$C/data/backlog.md"
(cd "$C" && FM_HOME="$C/home" FM_DATA_OVERRIDE="$C/data" FM_STATE_OVERRIDE="$C/state" FM_CONFIG_OVERRIDE="$C/config" FM_ROOT_OVERRIDE="$ROOT" \
  "$ROOT/bin/fm-captain-hold.sh" hold task-x1 --title "ship it?" --reason "captain must pick" ; echo "hold rc=$?")
(FM_HOME="$C/home" FM_DATA_OVERRIDE="$C/data" FM_STATE_OVERRIDE="$C/state" FM_CONFIG_OVERRIDE="$C/config" FM_ROOT_OVERRIDE="$ROOT" \
  "$ROOT/bin/fm-captain-hold.sh" open task-x1 --distinguish-absent; echo "open rc=$?")
q; FM_HOME="$C/home" FM_DATA_OVERRIDE="$C/data" FM_CLOSEOUT_GRACE_SECS=0 dueD
show "$C/state/task-x1.closeout-due"; [ -f "$C/state/task-x1.meta" ] && echo "RESULT held task kept"; [ -d "$W" ] && echo "worktree kept"

say "S3 unreadable hold record keeps the task"
new_case s3; printf 'garbage\0\n' > "$C/data/backlog.md"; chmod 000 "$C/data/backlog.md"
q; FM_CLOSEOUT_GRACE_SECS=0 dueD; chmod 644 "$C/data/backlog.md"
show "$C/state/task-x1.closeout-due"; [ -f "$C/state/task-x1.meta" ] && echo "RESULT task kept"

say "S4 scout task is never auto-closed"
new_case s4; sed 's/^kind=.*/kind=scout/' "$C/state/task-x1.meta" > "$C/m" && mv "$C/m" "$C/state/task-x1.meta"
q; FM_CLOSEOUT_GRACE_SECS=0 dueD; show "$C/state/task-x1.closeout-due"; [ -f "$C/state/task-x1.meta" ] && echo "RESULT scout kept"

say "S5 adversarial: merge proof removed (branch deleted from origin) keeps the work"
new_case s5; git -C "$C/origin.git" branch -D fm/task-x1 -q
printf 'mine\n' > "$W/work"; git -C "$W" add work; git -C "$W" commit -qm local
q; FM_CLOSEOUT_GRACE_SECS=0 dueD; show "$C/state/task-x1.closeout-due"; [ -f "$W/work" ] && echo "RESULT unlanded commit kept on disk"

say "S6 adversarial: merge -> relaunch (new spawn_gen) -> second merge before due runs"
new_case s6; q
sed 's/^spawn_gen=.*/spawn_gen=gen-2/' "$C/state/task-x1.meta" > "$C/m" && mv "$C/m" "$C/state/task-x1.meta"
q; show "$C/state/task-x1.closeout-due"
FM_CLOSEOUT_GRACE_SECS=0 dueD; show "$C/state/task-x1.closeout-due"
[ -f "$C/state/task-x1.meta" ] && echo "RESULT second-launch merge left open (entry dropped)" || echo "RESULT second-launch merge closed"

say "S7 due serializes: a held lock makes a second due a no-op"
new_case s7; q; mkdir -p "$C/state"; . "$ROOT/bin/fm-wake-lib.sh"; STATE="$C/state" fm_lock_try_acquire "$C/state/.closeout-due.lock" && echo "lock held by test"
FM_CLOSEOUT_GRACE_SECS=0 dueD; [ -f "$C/state/task-x1.meta" ] && echo "RESULT task untouched while lock held"
fm_lock_release "$C/state/.closeout-due.lock"; FM_CLOSEOUT_GRACE_SECS=0 dueD; [ -f "$C/state/task-x1.meta" ] || echo "RESULT closed after lock release"
