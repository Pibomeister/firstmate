#!/usr/bin/env bash
# The hourly watcher pass calls bin/fm-dispatch-record.sh check when
# config/board is present, skips when it is absent, and bounds a hanging board.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

CHECKPOINT="$ROOT/bin/fm-watch-checkpoint.sh"
TMP_ROOT=$(fm_test_tmproot fm-watch-dispatch-record)

make_home() {
  local name=$1 home
  home="$TMP_ROOT/$name"
  mkdir -p "$home/state" "$home/data" "$home/config"
  printf '%s\n' "$home"
}

make_board_stub() {
  local stub=$1 log=$2
  cat > "$stub" <<'SH'
#!/usr/bin/env bash
set -eu
printf '%s\n' "$*" >> "${BOARD_STUB_LOG:?}"
[ "${1:-}" = board ] && shift
cmd=${1:-}
if [ "${BOARD_STUB_HANG:-}" = 1 ]; then
  sleep 30
  exit 1
fi
if [ "$cmd" = read ]; then
  printf '%s\n' '{"threads":[],"cursor":0,"older":null}'
  exit 0
fi
printf 'stub: unexpected %s\n' "$cmd" >&2
exit 1
SH
  chmod +x "$stub"
  : > "$log"
}

run_checkpoint() {  # <home> <seconds>
  FM_HOME="$1" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 \
    FM_HEARTBEAT=999999 FM_DISPATCH_RECORD_CHECK_BUDGET="${FM_DISPATCH_RECORD_CHECK_BUDGET:-2}" \
    FM_DISPATCH_BOARD_TIMEOUT="${FM_DISPATCH_BOARD_TIMEOUT:-2}" \
    "$CHECKPOINT" --seconds "$2"
}

test_absent_board_skips_the_hourly_check() {
  local home stub log out
  home=$(make_home no-board)
  log="$home/stub.log"
  stub="$home/fake-board"
  make_board_stub "$stub" "$log"
  out=$(FM_BOARD_CLI="$stub" BOARD_STUB_LOG="$log" run_checkpoint "$home" 3)
  assert_contains "$out" "checkpoint: no actionable wake within 3s" "absent board should stay a quiet checkpoint"
  [ ! -s "$log" ] || fail "absent config/board still invoked the board: $(cat "$log")"
  pass "an hourly pass without config/board skips the dispatch-record check"
}

test_configured_board_runs_check_once() {
  local home stub log out
  home=$(make_home with-board)
  log="$home/stub.log"
  stub="$home/fake-board"
  make_board_stub "$stub" "$log"
  printf 'url=http://127.0.0.1:9/api/board\nprofile=tester\n' > "$home/config/board"
  chmod 600 "$home/config/board"
  out=$(FM_BOARD_CLI="$stub" BOARD_STUB_LOG="$log" run_checkpoint "$home" 3)
  assert_contains "$out" "checkpoint: no actionable wake within 3s" "a successful check is not a wake"
  assert_grep "read" "$log" "the hourly pass must read the board"
  assert_grep "fm/dispatch" "$log" "the hourly pass must read the dispatch channel"
  pass "the hourly watcher pass reads fm/dispatch when config/board is present"
}

test_hanging_board_is_bounded() {
  local home stub log started elapsed
  home=$(make_home hang-board)
  log="$home/stub.log"
  stub="$home/fake-board"
  make_board_stub "$stub" "$log"
  printf 'url=http://127.0.0.1:9/api/board\nprofile=tester\n' > "$home/config/board"
  chmod 600 "$home/config/board"
  started=$(date +%s)
  FM_BOARD_CLI="$stub" BOARD_STUB_LOG="$log" BOARD_STUB_HANG=1 \
    FM_DISPATCH_RECORD_CHECK_BUDGET=1 FM_DISPATCH_BOARD_TIMEOUT=1 \
    run_checkpoint "$home" 4 >/dev/null
  elapsed=$(( $(date +%s) - started ))
  [ "$elapsed" -lt 10 ] || fail "a hanging board held the hourly pass for ${elapsed}s"
  pass "a hanging board does not hold the hourly pass past its budget"
}

test_absent_board_skips_the_hourly_check
test_configured_board_runs_check_once
test_hanging_board_is_bounded

echo "# all fm-watch-dispatch-record tests passed"
