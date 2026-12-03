#!/bin/bash
set -u
. tests/lib.sh
fail() {
  echo "not ok - $*"
  for f in "$TMP_ROOT"/ack-herdr/{ack.out,ack.rc,lock.out,lock.rc,state/.lock,state/.lock-session,state/.handoff-pending,state/handoff-events.log}; do
    [ ! -f "$f" ] || { printf '\nFILE %s\n' "$f"; cat "$f"; }
  done
  ps -axo pid=,ppid=,comm= | awk -v p="$(cat "$TMP_ROOT/ack-herdr/holder.pid" 2>/dev/null)" '$2 == p || $1 == p'
  exit 1
}
fm_test_run() { test_herdr_ack_records_the_successor_pane; }
. tests/fm-successor-endpoint.test.sh
