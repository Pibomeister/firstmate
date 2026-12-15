#!/usr/bin/env bash
# tests/fm-task-inbox-receipts.test.sh - steering-message result receipts
# (bin/fm-task-inbox-lib.sh "Result receipts") and the per-task live status
# file the watcher writes (docs/configuration.md "Task live status"):
#   1. A message gets an accepted receipt when written, picked_up once the
#      worker moves it into handled/, then started, progress, and result from
#      the status lines written after it was accepted; a removed record is
#      dropped without a further receipt, and the handled/ move stays the
#      acknowledgement.
#   2. Every delivery attempt records its result and the input-line verdict it
#      read, so a skipped delivery behind stray input-line text is visible.
#   3. The strict draft guard never types or presses Enter on an input line it
#      cannot prove empty, while the advisory guard keeps ringing there; a
#      draft typed after the read is the documented residual race.
#   4. The live status file reports the input-line reading, the queued steering
#      count and last delivery, and an open dialog, from a real steer check.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"
# shellcheck source=tests/task-inbox-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/task-inbox-helpers.sh"

WATCH="$ROOT/bin/fm-watch.sh"
TMP_ROOT=$(fm_test_tmproot fm-task-inbox-receipts)
TMP_ROOT=$(cd "$TMP_ROOT" && pwd)

# The receipt sync needs the status-line grammar, as it has inside the watcher.
receipts_sync() {  # <state>
  # shellcheck disable=SC2016 # The inner shell expands its own arguments.
  FM_STATE_OVERRIDE="$1" bash -c '. "$1" && . "$2" && fm_task_inbox_receipts_sync "$3" t1' \
    _ "$ROOT/bin/fm-classify-lib.sh" "$ROOT/bin/fm-task-inbox-lib.sh" "$1"
}

receipt_rows() {  # <state>
  jq -c '[.msg, .receipt, .state, .outcome, .text, .status_at]' "$1/t1.inbox/receipts.jsonl"
}

test_receipts_follow_a_message_to_its_outcome() {
  local dir state rec rec2 name name2
  dir="$TMP_ROOT/receipts"
  state="$dir/state"
  mkdir -p "$state"
  printf 'working: earlier work\n' > "$state/t1.status"
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "please rebase")
  name=${rec##*/}
  jq -e -s 'all(.[]; .v == 1 and (.ts | type) == "number")' "$state/t1.inbox/receipts.jsonl" >/dev/null \
    || fail "every receipt must carry v and ts: $(cat "$state/t1.inbox/receipts.jsonl")"
  assert_equals "[\"$name\",\"accepted\",null,null,null,null]" "$(receipt_rows "$state")" "receipts after the write"

  receipts_sync "$state" || fail "sync before pickup failed"
  assert_equals 1 "$(wc -l < "$state/t1.inbox/receipts.jsonl" | tr -d ' ')" "receipts before pickup"

  mv "$rec" "$state/t1.inbox/handled/"
  receipts_sync "$state" || fail "sync after pickup failed"
  printf 'resolved [key=k1]: earlier question\nworking [at=1790000100]: rebasing\npartial' >> "$state/t1.status"
  receipts_sync "$state" || fail "sync on a working line failed"
  assert_equals "$(printf '%s\n' \
    "[\"$name\",\"accepted\",null,null,null,null]" \
    "[\"$name\",\"picked_up\",null,null,null,null]" \
    "[\"$name\",\"started\",\"working\",null,\" rebasing\",1790000100]")" \
    "$(receipt_rows "$state")" "receipts while the worker is still working"

  printf ' line\nworking: tests pass\ndone [at=1790000123]: rebased and pushed\nworking: later work\n' >> "$state/t1.status"
  rec2=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "never mind")
  name2=${rec2##*/}
  rm -f "$rec2"
  receipts_sync "$state" || fail "sync after the settled line failed"
  assert_equals "$(printf '%s\n' \
    "[\"$name\",\"accepted\",null,null,null,null]" \
    "[\"$name\",\"picked_up\",null,null,null,null]" \
    "[\"$name\",\"started\",\"working\",null,\" rebasing\",1790000100]" \
    "[\"$name2\",\"accepted\",null,null,null,null]" \
    "[\"$name\",\"progress\",\"working\",null,\" tests pass\",null]" \
    "[\"$name\",\"result\",\"done\",\"done\",\" rebased and pushed\",1790000123]")" \
    "$(receipt_rows "$state")" "receipts after the settled line"
  assert_absent "$state/t1.inbox/.receipt-open" "no receipt is still owed"
  assert_present "$state/t1.inbox/handled/$name" "the worker's acknowledgement stays in handled/"
  receipts_sync "$state" || fail "an idle sync failed"
  assert_equals 6 "$(wc -l < "$state/t1.inbox/receipts.jsonl" | tr -d ' ')" "receipts after an idle sync"

  # A settled first line gives started and then result.
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "status please")
  name=${rec##*/}
  mv "$rec" "$state/t1.inbox/handled/"
  printf 'blocked [key=need-token]: no token\n' >> "$state/t1.status"
  receipts_sync "$state" || fail "sync of a settled first line failed"
  assert_equals "$(printf '%s\n' \
    "[\"$name\",\"picked_up\",null,null,null,null]" \
    "[\"$name\",\"started\",\"blocked\",null,\" no token\",null]" \
    "[\"$name\",\"result\",\"blocked\",\"blocked\",\" no token\",null]")" \
    "$(receipt_rows "$state" | tail -3)" "receipts for a settled first line"
  pass "receipts: a message is accepted, picked up, started, progressed, and given a result from the status lines after it; a removed record gets no more"
}

test_delivery_attempts_record_their_result_and_input_line() {
  local dir state rec log composer rc name
  dir="$TMP_ROOT/delivery"
  state="$dir/state"
  mkdir -p "$state"
  make_composer_stub "$dir"
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "please continue")
  name=${rec##*/}
  log="$dir/send.log"; composer="$dir/composer"; : > "$log"
  printf 'a half-typed draft' > "$composer"
  rc=0
  PATH="$dir/fakebin:$PATH" FM_SEND_LOG="$log" FM_FAKE_COMPOSER="$composer" FM_FAKE_DROP_ENTERS="$dir/drops" \
    inbox_lib "$state" fm_task_inbox_ring tmux sess:fm-t1 "$rec" fm-t1 || rc=$?
  [ "$rc" = 1 ] || fail "stray input-line text should skip the ring, got rc $rc"
  assert_equals "$name composer-pending" "$(cut -f1,2 "$state/t1.inbox/.last-ring" | tr '\t' ' ')" "skipped delivery record"
  assert_equals pending "$(cut -f1 "$state/t1.inbox/.composer")" "input-line verdict"
  : > "$composer"
  rc=0
  PATH="$dir/fakebin:$PATH" FM_SEND_LOG="$log" FM_FAKE_COMPOSER="$composer" FM_FAKE_DROP_ENTERS="$dir/drops" \
    inbox_lib "$state" fm_task_inbox_ring tmux sess:fm-t1 "$rec" fm-t1 || rc=$?
  [ "$rc" = 0 ] || fail "an empty input line should be rung, got rc $rc"
  assert_equals "$name rang" "$(cut -f1,2 "$state/t1.inbox/.last-ring" | tr '\t' ' ')" "rung delivery record"
  assert_equals empty "$(cut -f1 "$state/t1.inbox/.composer")" "input-line verdict after the ring"
  pass "delivery: each attempt records its result and the input-line verdict it read"
}

test_strict_draft_guard_never_submits_an_unproven_input_line() {
  local dir state rec log composer screen rc name
  dir="$TMP_ROOT/guard"
  state="$dir/state"
  mkdir -p "$state" "$dir/config"
  make_composer_stub "$dir"
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "please continue")
  name=${rec##*/}
  log="$dir/send.log"; composer="$dir/composer"; screen="$dir/screen"; : > "$log"; : > "$composer"
  printf 'Thinking about it\nsome tool output\n' > "$screen"
  ring() {  # <guard-env-value>
    rc=0
    PATH="$dir/fakebin:$PATH" FM_SEND_LOG="$log" FM_FAKE_COMPOSER="$composer" FM_FAKE_SCREEN="$screen" \
      FM_FAKE_DROP_ENTERS="$dir/drops" FM_CONFIG_OVERRIDE="$dir/config" FM_TASK_INBOX_DRAFT_GUARD="$1" \
      inbox_lib "$state" fm_task_inbox_ring tmux sess:fm-t1 "$rec" fm-t1 || rc=$?
  }
  printf 'strict\n' > "$dir/config/inbox-draft-guard"
  ring ''
  assert_equals 1 "$rc" "strict ring on an unreadable input line"
  assert_equals "$name composer-unproven" "$(cut -f1,2 "$state/t1.inbox/.last-ring" | tr '\t' ' ')" "strict skip record"
  assert_equals "" "$(cat "$composer")" "the strict guard typed into an unproven input line"
  assert_equals "" "$(cat "$log")" "the strict guard pressed Enter on an unproven input line"
  ring advisory
  assert_equals 0 "$rc" "an advisory ring on an unreadable input line"
  assert_contains "$(cat "$log")" "Firstmate instruction waiting" "the advisory guard should still ring"
  # Benign race: the line reads empty, then a draft lands before the adapter's
  # Enter. Both guards submit it with the doorbell; this pins the residual.
  : > "$log"; : > "$screen"; : > "$composer"
  printf 'a late draft ' > "$dir/late"
  cat > "$dir/fakebin/fm-late-draft" <<'SH'
#!/usr/bin/env bash
cat "$1" >> "$2"
SH
  chmod +x "$dir/fakebin/fm-late-draft"
  python3 - "$dir/fakebin/tmux" <<'PYEOF'
import sys
p=sys.argv[1]; s=open(p).read()
s=s.replace('    if [ "$literal" = 1 ]; then\n','    if [ "$literal" = 1 ]; then\n      [ -z "${FM_FAKE_LATE_DRAFT:-}" ] || { fm-late-draft "$FM_FAKE_LATE_DRAFT" "$FM_FAKE_COMPOSER"; FM_FAKE_LATE_DRAFT=; }\n',1)
open(p,'w').write(s)
PYEOF
  FM_FAKE_LATE_DRAFT="$dir/late" ring strict
  assert_equals 0 "$rc" "a strict ring on an empty input line"
  assert_contains "$(cat "$log")" "SUBMIT: a late draft : Firstmate instruction waiting" \
    "the residual race: a draft typed after the read is submitted with the doorbell"
  pass "draft guard: strict never types or submits on an unproven input line, advisory still rings, and the read-to-Enter race is the pinned residual"
}

test_draft_guard_defaults_to_advisory() {
  local dir state rec log composer screen rc name
  dir="$TMP_ROOT/advisory-default"
  state="$dir/state"
  mkdir -p "$state"
  make_composer_stub "$dir"
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "please continue")
  name=${rec##*/}
  log="$dir/send.log"; composer="$dir/composer"; screen="$dir/screen"
  : > "$log"; : > "$composer"
  printf 'Thinking about it\nsome tool output\n' > "$screen"
  rc=0
  unset FM_TASK_INBOX_DRAFT_GUARD FM_CONFIG_OVERRIDE
  PATH="$dir/fakebin:$PATH" FM_SEND_LOG="$log" FM_FAKE_COMPOSER="$composer" \
    FM_FAKE_SCREEN="$screen" FM_FAKE_DROP_ENTERS="$dir/drops" \
    inbox_lib "$state" fm_task_inbox_ring tmux sess:fm-t1 "$rec" fm-t1 || rc=$?
  assert_equals 0 "$rc" "default ring on an unreadable input line"
  assert_contains "$(cat "$log")" "Firstmate instruction waiting" "the default guard should ring"
  pass "draft guard: with env and config unset, an unproven input line still rings"
}

test_live_status_reports_what_holds_up_steering() {
  local dir state rec name screen expected live_json
  dir="$TMP_ROOT/live"
  state="$dir/state"
  mkdir -p "$state"
  make_composer_stub "$dir"
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "please continue")
  name=${rec##*/}
  printf 'a half-typed draft' > "$dir/composer"
  PATH="$dir/fakebin:$PATH" FM_SEND_LOG="$dir/send.log" FM_FAKE_COMPOSER="$dir/composer" \
    FM_FAKE_DROP_ENTERS="$dir/drops" inbox_lib "$state" fm_task_inbox_ring tmux sess:fm-t1 "$rec" fm-t1 || true
  screen=$'Bash command\n  rm -rf build\n\nDo you want to proceed?\n❯ 1. Yes\n  2. No\n\nEsc to cancel'
  live() {  # <snippet>
    # shellcheck disable=SC2016 # The inner shell expands its own arguments.
    FM_STATE_OVERRIDE="$state" bash -c '. "$1" && eval "$2"' _ "$WATCH" "$1" \
      || fail "live status refresh failed"
  }
  live "live_status_refresh t1 ship h1 \"\$(printf '%s' \"$screen\")\""
  live_json="$state/t1.live.json"
  expected=$(jq -cn --arg oldest "$name" \
    '{v: 1, task: "t1", kind: "ship", composer: "pending", queued: 1, oldest: $oldest, result: "composer-pending", dialog: "permission"}')
  assert_equals "$expected" \
    "$(jq -c '{v, task, kind, composer: .composer.state, queued: .inbox.queued, oldest: .inbox.oldest, result: .inbox.last_delivery.result, dialog: .dialog.state}' "$live_json")" \
    "live status while a draft and a prompt block steering"
  jq -e '(.ts | type) == "number" and (.composer.at | type) == "number" and (.inbox.oldest_queued_at | type) == "string" and (.dialog.at | type) == "number"' \
    "$live_json" >/dev/null || fail "live status times are missing: $(cat "$live_json")"
  mv "$rec" "$state/t1.inbox/handled/"
  live "live_status_refresh t1 ship"
  assert_equals '{"queued":0,"oldest":null,"dialog":"not-read","at":null}' \
    "$(jq -c '{queued: .inbox.queued, oldest: .inbox.oldest, dialog: .dialog.state, at: .dialog.at}' "$live_json")" \
    "live status after the acknowledgement with no screen read"
  live "live_status_refresh 't1\"x' ship"
  assert_absent "$state/t1\"x.live.json" "a task id unsafe for JSON wrote a live status file"
  pass "live status: input-line reading, queued steering, last delivery, and an open approval prompt are readable outside the pane"
}

test_watcher_poll_writes_live_status() {
  local dir state out pid i=0
  dir=$(setup_watch_case live-watch)
  state="$dir/state"; out="$dir/watch.out"
  PATH="$dir/fakebin:$PATH" FM_STATE_OVERRIDE="$state" \
    FM_CREW_STATE_BIN="$dir/fakebin/fm-crew-state.sh" \
    FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)' \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    FM_FAKE_TMUX_CAPTURE="$(idle_capture "$dir")" FM_SEND_LOG="$dir/send.log" \
    "$WATCH" > "$out" 2>/dev/null &
  pid=$!
  while [ "$i" -lt 100 ]; do
    [ -s "$state/t1.live.json" ] && break
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.1
    i=$((i + 1))
  done
  kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
  assert_present "$state/t1.live.json" "the watcher poll wrote no live status"
  assert_equals '{"task":"t1","kind":"ship","composer":"not-read","queued":0,"dialog":"none"}' \
    "$(jq -c '{task, kind, composer: .composer.state, queued: .inbox.queued, dialog: .dialog.state}' "$state/t1.live.json")" \
    "live status from a watcher poll"
  pass "watcher: an ordinary poll refreshes the task's live status file"
}

test_watcher_poll_writes_pickup_and_result_receipts() {
  local dir state rec
  dir=$(setup_watch_case poll-receipts)
  state="$dir/state"
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "please rebase")
  mv "$rec" "$state/t1.inbox/handled/"
  printf 'done [at=1790000123]: rebased\n' > "$state/t1.status"
  PATH="$dir/fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_SEND_LOG="$dir/send.log" \
    FM_FAKE_TMUX_CAPTURE="$(idle_capture "$dir")" FM_TASK_INBOX_GRACE_SECS=0 \
    bash -c '. "$1" && inbox_steer_check sess:fm-t1 t1' _ "$WATCH" \
    >"$dir/check.out" 2>"$dir/check.err" \
    || fail "steer check failed: $(cat "$dir/check.err")"
  assert_contains "$(cat "$state/t1.inbox/receipts.jsonl")" '"receipt":"picked_up"' \
    "watcher poll wrote no pickup receipt"
  assert_contains "$(cat "$state/t1.inbox/receipts.jsonl")" '"receipt":"result"' \
    "watcher poll wrote no result receipt"
  pass "watcher: an ordinary steer check writes pickup and result receipts"
}

test_receipt_catchup_is_bounded_and_releases_the_inbox_lock() {
  local dir state rec fifo rc rec2
  dir="$TMP_ROOT/hung-receipts"
  state="$dir/state"
  mkdir -p "$state"
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "please rebase")
  mv "$rec" "$state/t1.inbox/handled/"
  fifo="$state/t1.inbox/receipts.jsonl"
  rm -f "$fifo"
  mkfifo "$fifo"
  make_watch_stubs "$dir" >/dev/null
  fm_write_meta "$state/t1.meta" "window=sess:fm-t1" "kind=ship" "harness=grok"
  command -v fm_run_timed >/dev/null 2>&1 || . "$ROOT/bin/fm-timeout-lib.sh"
  rc=0
  # shellcheck disable=SC2016 # The inner shell expands its own arguments.
  PATH="$dir/fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_SEND_LOG="$dir/send.log" \
    FM_WATCH_HELPER_BUDGET=1 FM_TASK_INBOX_GRACE_SECS=0 \
    fm_run_timed 8 bash -c '. "$1" && inbox_steer_check sess:fm-t1 t1' _ "$WATCH" \
    >"$dir/check.out" 2>"$dir/check.err" || rc=$?
  rm -f "$fifo"
  [ "$rc" -ne 124 ] || fail "receipt catch-up hung the steer check (exit $rc)"
  rec2=$(FM_STATE_OVERRIDE="$state" FM_TASK_INBOX_LOCK_WAIT_SECS=2 \
    inbox_lib "$state" fm_task_inbox_write "$state" t1 "another") \
    || fail "enqueue after a timed-out catch-up could not take the inbox lock"
  [ -n "$rec2" ] || fail "enqueue after a timed-out catch-up wrote no record"
  pass "watcher: receipt catch-up is bounded and does not keep the inbox lock past a steer"
}

test_catchup_does_not_replay_a_written_pickup() {
  local dir state rec name
  dir="$TMP_ROOT/replay-pickup"
  state="$dir/state"
  mkdir -p "$state"
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "please rebase")
  name=${rec##*/}
  mv "$rec" "$state/t1.inbox/handled/"
  printf '{"v":1,"ts":1,"msg":"%s","receipt":"picked_up"}\n' "$name" >> "$state/t1.inbox/receipts.jsonl"
  receipts_sync "$state" || fail "sync after a torn pickup append failed"
  assert_equals 1 "$(jq -s '[.[] | select(.receipt == "picked_up")] | length' "$state/t1.inbox/receipts.jsonl")" \
    "catch-up replayed a pickup already in receipts.jsonl"
  pass "receipts: a pickup already in receipts.jsonl is not written again"
}

test_unread_steer_blocker_does_not_close_receipt_as_blocked() {
  local dir state rec name
  dir="$TMP_ROOT/unread-blocker-receipt"
  state="$dir/state"
  mkdir -p "$state"
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "rebase onto main")
  name=${rec##*/}
  inbox_lib "$state" fm_task_inbox_file_blocker "$state" t1 "$rec" \
    || fail "filing unread-steer blocker failed"
  mv "$rec" "$state/t1.inbox/handled/"
  inbox_lib "$state" fm_task_inbox_close_acked_blockers "$state" t1 \
    || fail "closing acknowledged unread-steer blocker failed"
  printf 'working [at=1790000200]: rebasing now\ndone [at=1790000250]: rebased cleanly\n' >> "$state/t1.status"
  receipts_sync "$state" || fail "receipt sync after unread-steer blocker failed"
  assert_equals "$(printf '%s\n' \
    "[\"$name\",\"accepted\",null,null,null,null]" \
    "[\"$name\",\"picked_up\",null,null,null,null]" \
    "[\"$name\",\"started\",\"working\",null,\" rebasing now\",1790000200]" \
    "[\"$name\",\"result\",\"done\",\"done\",\" rebased cleanly\",1790000250]")" \
    "$(receipt_rows "$state")" "receipts must ignore firstmate's unread-steer blocker line"
  pass "receipts: an unread-steer blocker never falsely closes a steer receipt as blocked"
}

test_named_steer_key_reports_a_worker_result() {
  local state="$TMP_ROOT/named-key/state" rec corr=1234567890abcdef line
  mkdir -p "$state"
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "corr=$corr check release")
  fm_touch_epoch 1700000100 "$rec"
  line="blocked [key=unread-steer-recovery] [at=$(date +%s)]: corr=$corr waiting for operator"
  printf '%s\n' "$line" > "$state/t1.status"
  inbox_lib "$state" fm_task_inbox_record_answered "$state" t1 "$rec" || fail "worker reply ignored during recovery"
  bash -c '. "$1/bin/fm-pending-reply-lib.sh" && fm_pending_reply_line_resolves "$2" "$3"' _ "$ROOT" "$line" "$corr" ||
    fail "worker reply ignored by pending request"
  mv "$rec" "$state/t1.inbox/handled/"
  receipts_sync "$state" || fail "worker receipt sync failed"
  assert_equals blocked "$(jq -r 'select(.receipt == "result") | .outcome' "$state/t1.inbox/receipts.jsonl")" "worker blocker lost from receipt"
  pass "a named worker blocker counts as a correlated reply and a result"
}

test_named_steer_key_reports_a_worker_result
test_receipts_follow_a_message_to_its_outcome
test_delivery_attempts_record_their_result_and_input_line
test_strict_draft_guard_never_submits_an_unproven_input_line
test_draft_guard_defaults_to_advisory
test_live_status_reports_what_holds_up_steering
test_watcher_poll_writes_live_status
test_watcher_poll_writes_pickup_and_result_receipts
test_receipt_catchup_is_bounded_and_releases_the_inbox_lock
test_catchup_does_not_replay_a_written_pickup
test_unread_steer_blocker_does_not_close_receipt_as_blocked
