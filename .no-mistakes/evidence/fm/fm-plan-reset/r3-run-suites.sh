#!/usr/bin/env bash
# Run the changed test files at HEAD; one log and one recorded exit status each.
E=~/.no-mistakes/evidence/01M8JBQZHBKA8Q6GYNDDD0X0P7
: > "$E/r3-suite-exits.txt"
one() { local s=$SECONDS rc; bash "tests/$1.test.sh" > "$E/r3-$1.log" 2>&1; rc=$?; echo "$1 exit=$rc secs=$((SECONDS-s))" >> "$E/r3-suite-exits.txt"; }
group() { local t; for t in "$@"; do one "$t"; done; }
group fm-handoff-reconcile fm-ledger fm-bootstrap fm-sessionstart-nudge &
group fm-reset-audit &
group fm-handoff-launch &
wait
