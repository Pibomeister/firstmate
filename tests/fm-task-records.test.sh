#!/usr/bin/env bash
# Behavioral tests for bin/fm-task-records.sh.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

SCRIPT="$ROOT/bin/fm-task-records.sh"
TMP_ROOT=$(fm_test_tmproot fm-task-records)

keep() {  # <state> <task-id>
  FM_STATE_OVERRIDE="$1" "$SCRIPT" keep "$2"
}

entries() {  # <state> <task-id> -> kept entry count for the id
  find "$1/task-records" -mindepth 1 -maxdepth 1 -type d -name "$2.*" ! -name '.*' | wc -l | tr -d ' '
}

seed_task() {  # <state> <task-id>
  mkdir -p "$1/$2.inbox/handled"
  printf 'kind=ship\npr=https://github.com/acme/widget/pull/1\n' >"$1/$2.meta"
  printf 'done [at=1795502000]: PR https://github.com/acme/widget/pull/1 checks green\n' >"$1/$2.status"
  printf 'schema=fm-task-inbox.v1\nat=2026-11-24T06:25:00Z\n--\nsteer\n' >"$1/$2.inbox/001.msg"
  printf 'schema=fm-task-inbox.v1\nat=2026-11-24T06:20:00Z\n--\nearlier\n' >"$1/$2.inbox/handled/000.msg"
  printf '{"receipt":1}\n' >"$1/$2.inbox/receipts.jsonl"
}

test_keep_copies_records_and_leaves_live_ones() {
  local st=$TMP_ROOT/copy/state entry rc=0
  mkdir -p "$st"
  seed_task "$st" task-a
  keep "$st" task-a || rc=$?
  expect_code 0 "$rc" "keep"
  assert_equals 1 "$(entries "$st" task-a)" "one kept entry"
  entry=$(find "$st/task-records" -mindepth 1 -maxdepth 1 -type d -name 'task-a.*')
  case "${entry##*/task-a.}" in ''|*[!0-9]*) fail "entry name is not <id>.<epoch>: $entry" ;; esac
  cmp -s "$st/task-a.meta" "$entry/task-a.meta" || fail "meta not copied"
  cmp -s "$st/task-a.status" "$entry/task-a.status" || fail "status not copied"
  cmp -s "$st/task-a.inbox/001.msg" "$entry/task-a.inbox/001.msg" || fail "pending steer not copied"
  cmp -s "$st/task-a.inbox/handled/000.msg" "$entry/task-a.inbox/handled/000.msg" || fail "handled steer not copied"
  assert_absent "$entry/task-a.inbox/receipts.jsonl" "only steering records are kept"
  assert_present "$st/task-a.meta" "keep removed live meta"
  assert_present "$st/task-a.status" "keep removed live status"
  assert_present "$st/task-a.inbox/001.msg" "keep removed a live steer"
  [ -z "$(find "$st/task-records" -mindepth 1 -maxdepth 1 -name '.*')" ] || fail "staging left behind"
  pass "keep copies meta, status, and steering records and leaves the live records"
}

test_reused_id_gets_a_fresh_entry_and_empty_task_none() {
  local st=$TMP_ROOT/reuse/state rc=0
  mkdir -p "$st"
  seed_task "$st" task-b
  keep "$st" task-b || rc=$?
  keep "$st" task-b || rc=$?
  expect_code 0 "$rc" "keep twice"
  assert_equals 2 "$(entries "$st" task-b)" "a reused id never overwrites its earlier entry"
  keep "$st" task-none || rc=$?
  expect_code 0 "$rc" "keep of a task without records"
  assert_equals 0 "$(entries "$st" task-none)" "a task without records gets no entry"
  pass "a reused id gets a fresh entry and a task without records gets none"
}

test_symlinks_are_not_followed() {
  local st=$TMP_ROOT/links/state outside=$TMP_ROOT/links/outside rc=0 entry
  mkdir -p "$st" "$outside"
  printf 'secret\n' >"$outside/secret"
  printf 'kind=ship\n' >"$st/task-c.meta"
  ln -s "$outside/secret" "$st/task-c.status"
  keep "$st" task-c || rc=$?
  expect_code 0 "$rc" "keep with a symlinked status"
  entry=$(find "$st/task-records" -mindepth 1 -maxdepth 1 -type d -name 'task-c.*')
  assert_present "$entry/task-c.meta" "the regular meta is kept"
  assert_absent "$entry/task-c.status" "a symlinked status is not followed"
  rm -rf "$st/task-records"
  ln -s "$outside" "$st/task-records"
  rc=0
  keep "$st" task-c 2>"$TMP_ROOT/links/err" || rc=$?
  expect_code 1 "$rc" "a symlinked archive refuses"
  [ -z "$(find "$outside" -mindepth 1 -name 'task-c.*')" ] || fail "keep wrote through a symlinked archive"
  pass "symlinked sources and a symlinked archive are never followed"
}

test_retention_prunes_only_old_entries() {
  local st=$TMP_ROOT/retain/state rc=0
  mkdir -p "$st/task-records/task-old.1000000000" "$st/task-records/.staging.task-z.abc" "$st/task-records/task-young.1795000000"
  printf 'x\n' >"$st/task-records/task-old.1000000000/task-old.status"
  touch -t 200001010000 "$st/task-records/task-old.1000000000" "$st/task-records/.staging.task-z.abc"
  FM_STATE_OVERRIDE="$st" "$SCRIPT" prune || rc=$?
  expect_code 0 "$rc" "prune"
  assert_absent "$st/task-records/task-old.1000000000" "an entry past retention survived"
  assert_absent "$st/task-records/.staging.task-z.abc" "abandoned staging survived"
  assert_present "$st/task-records/task-young.1795000000" "a recent entry was pruned"
  pass "retention removes only entries past their age"
}

test_usage() {
  local rc=0
  "$SCRIPT" keep ../escape >/dev/null 2>&1 || rc=$?
  expect_code 2 "$rc" "an unsafe task id"
  rc=0
  "$SCRIPT" >/dev/null 2>&1 || rc=$?
  expect_code 2 "$rc" "no command"
  rc=0
  "$SCRIPT" --help >/dev/null || rc=$?
  expect_code 0 "$rc" "help"
  pass "usage refusals and help"
}

test_keep_print_path_outputs_published_entry() {
  local st=$TMP_ROOT/print-path/state out rc=0
  mkdir -p "$st"
  seed_task "$st" task-p
  out=$(FM_STATE_OVERRIDE="$st" "$SCRIPT" keep task-p --print-path) || rc=$?
  expect_code 0 "$rc" "keep --print-path"
  [ -d "$out" ] || fail "printed archive path does not exist: $out"
  cmp -s "$st/task-p.meta" "$out/task-p.meta" || fail "meta not copied at printed path"
  assert_present "$st/task-p.meta" "keep --print-path removed live meta"
  rc=0
  FM_STATE_OVERRIDE="$st" "$SCRIPT" keep task-p --bogus >/dev/null 2>&1 || rc=$?
  expect_code 2 "$rc" "unknown keep flag must exit 2"
  pass "keep --print-path prints the published archive path and refuses unknown flags"
}

fm_test_run \
  test_keep_copies_records_and_leaves_live_ones \
  test_reused_id_gets_a_fresh_entry_and_empty_task_none \
  test_symlinks_are_not_followed \
  test_retention_prunes_only_old_entries \
  test_usage \
  test_keep_print_path_outputs_published_entry
