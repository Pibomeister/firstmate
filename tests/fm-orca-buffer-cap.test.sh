#!/usr/bin/env bash
# tests/fm-orca-buffer-cap.test.sh - the Orca CLI buffers are capped and cleaned.
#
# Two layers buffer Orca CLI output in temporary files: the backend's invoke
# wrapper and the read cache's fill. Each one must stop runaway output at the
# documented cap, remove its buffer when the caller is stopped, and leave
# ordinary reads unchanged.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
declare -F fm_run_timed >/dev/null || . "$ROOT/bin/fm-timeout-lib.sh"

CAP_ROOT=$(fm_test_tmproot fm-orca-buffer-cap)

# A fresh case: a fake orca on PATH, its own TMPDIR, and its own cache folder.
cap_case() { # <name>
  C="$CAP_ROOT/$1"
  rm -rf "$C"
  mkdir -p "$C/fakebin" "$C/tmp" "$C/cache"
  cat > "$C/fakebin/orca" <<'SH'
#!/usr/bin/env bash
printf '.\n' >> "$FAKE_COUNT"
case "${FAKE_MODE:-small}" in
  runaway) exec yes '{"ok":true}' ;;
  runaway-err) printf '{"ok":true}\n'; exec yes noise >&2 ;;
  hold) : > "$FAKE_STARTED"; exec sleep 60 ;;
  fail) printf '{"ok":false,"error":{"message":"nope"}}\n'; exit 7 ;;
  *) printf '{"ok":true,"result":{"terminals":[]}}\n'; printf 'note\n' >&2 ;;
esac
SH
  chmod +x "$C/fakebin/orca"
  : > "$C/count"
  OUT="$C/out"
  ERR="$C/err"
}

# The case environment, as env(1) arguments.
cap_vars() {
  CAP_VARS=(PATH="$C/fakebin:$PATH" TMPDIR="$C/tmp" FM_ORCA_CLI_CACHE_DIR="$C/cache"
    FM_ORCA_CLI_CACHE="${CACHE:-0}" FM_ORCA_CLI_CACHE_TTL=120 FM_BLIP_RETRY_MAX_OUTPUT_BYTES=4096
    FAKE_MODE="${MODE:-small}" FAKE_COUNT="$C/count" FAKE_STARTED="$C/started")
}

cap_run() { # <seconds> <script>
  RC=0
  cap_vars
  # shellcheck disable=SC2016 # The child shell expands its own arguments.
  fm_run_timed "$1" env "${CAP_VARS[@]}" bash -c '. "$1/bin/backends/orca.sh"; eval "$2"' _ "$ROOT" "$2" \
    >"$OUT" 2>"$ERR" || RC=$?
}

# Buffers either layer left behind.
cap_leftovers() {
  {
    find "$C/tmp" -mindepth 1 -maxdepth 1 -name 'fm-orca-*'
    [ ! -d "$C/cache/staging" ] || find "$C/cache/staging" -mindepth 1 -maxdepth 1
  } | wc -l | tr -d '[:space:]'
}

INVOKE='fm_backend_orca_invoke fm_orca_cli terminal list --json'

test_runaway_output_stops_at_the_cap_in_each_layer() {
  local cache mode
  for cache in 0 1; do
    for mode in runaway runaway-err; do
      cap_case "runaway-$cache-$mode"
      CACHE=$cache MODE=$mode cap_run 30 "$INVOKE"
      [ "$RC" -ne 0 ] && [ "$RC" -ne 124 ] \
        || fail "runaway $mode output (cache=$cache) was not stopped by the cap: rc=$RC"
      [ ! -s "$OUT" ] || fail "truncated $mode output (cache=$cache) was passed on as a result"
      assert_contains "$(cat "$ERR")" 'exceeded the 4096-byte cap' "the cap was not reported ($mode, cache=$cache)"
      [ "$(wc -c < "$ERR" | tr -d '[:space:]')" -lt 1000 ] || fail "the report carried the runaway output ($mode)"
      assert_equals 0 "$(cap_leftovers)" "a capped call left a buffer ($mode, cache=$cache)"
    done
  done
  cap_case runaway-cache-only
  CACHE=1 MODE=runaway cap_run 30 'fm_orca_cli terminal list --json'
  [ "$RC" -ne 0 ] && [ "$RC" -ne 124 ] || fail "the cache fill did not stop runaway output: rc=$RC"
  assert_contains "$(cat "$ERR")" 'exceeded the 4096-byte cap' "the cache fill did not report the cap"
  [ -z "$(find "$C/cache/g" -mindepth 2 2>/dev/null)" ] || fail "the cache stored a capped result"
  assert_equals 0 "$(cap_leftovers)" "the cache fill left a buffer after the cap"
  pass "runaway output stops at the cap in the invoke and cache layers, and the call fails"
}

test_ordinary_and_cached_reads_are_unchanged() {
  cap_case ordinary
  CACHE=0 cap_run 30 "$INVOKE"
  assert_equals 0 "$RC" "an ordinary read failed"
  assert_equals '{"ok":true,"result":{"terminals":[]}}' "$(cat "$OUT")" "an ordinary read changed stdout"
  assert_equals note "$(cat "$ERR")" "an ordinary read changed stderr"
  CACHE=0 MODE=fail cap_run 30 "$INVOKE"
  assert_equals 7 "$RC" "a failed read lost its exit status"
  assert_contains "$(cat "$ERR")" nope "a failed read lost its error"
  assert_equals 0 "$(cap_leftovers)" "an ordinary read left a buffer"
  cap_case cached
  CACHE=1 cap_run 30 "$INVOKE; $INVOKE"
  assert_equals 0 "$RC" "a cached read failed"
  assert_equals '{"ok":true,"result":{"terminals":[]}}
{"ok":true,"result":{"terminals":[]}}' "$(cat "$OUT")" "a cached read changed stdout"
  assert_equals 1 "$(grep -c . "$C/count")" "the second read did not reuse the cached result"
  assert_equals 0 "$(cap_leftovers)" "a cached read left a buffer"
  pass "ordinary reads, failed reads, and cached reads pass through unchanged"
}

# Start a read that sits inside the Orca CLI, in its own process group, and
# leave the group id in CAP_PGID once the CLI has started.
cap_start_held_read() { # [script]
  local i=0 script=${1:-$INVOKE}
  rm -f "$C/started"
  CACHE=1 MODE=hold cap_vars
  set -m
  # shellcheck disable=SC2016 # The child shell expands its own arguments.
  env "${CAP_VARS[@]}" bash -c '. "$1/bin/backends/orca.sh"; eval "$2"' _ "$ROOT" "$script" \
    >"$OUT" 2>"$ERR" &
  CAP_PGID=$!
  set +m
  while [ ! -f "$C/started" ]; do
    i=$((i + 1))
    [ "$i" -le 100 ] || fail "the held read never reached the CLI"
    sleep 0.1
  done
  [ "$(cap_leftovers)" -ge 2 ] || fail "the held read made no buffer in each layer"
}

test_a_stopped_read_removes_its_buffers() {
  cap_case stopped
  cap_start_held_read
  kill -TERM -- "-$CAP_PGID"
  wait "$CAP_PGID" 2>/dev/null || true
  sleep 1
  assert_equals 0 "$(cap_leftovers)" "a read stopped with TERM left a buffer"
  pass "a read stopped with TERM removes the buffers of both layers"
}

test_an_interrupted_read_still_stops_its_caller() {
  local rc=0
  cap_case interrupted
  cap_start_held_read "$INVOKE || true; echo carried-on"
  kill -INT -- "-$CAP_PGID"
  wait "$CAP_PGID" 2>/dev/null || rc=$?
  assert_equals 130 "$rc" "an interrupted caller did not end on the interrupt"
  [ ! -s "$OUT" ] || fail "the caller carried on after an interrupt: $(cat "$OUT")"
  sleep 1
  assert_equals 0 "$(cap_leftovers)" "an interrupted read left a buffer"
  pass "an interrupted read removes its buffers and still stops the caller"
}

test_a_killed_reads_buffers_are_swept_by_the_next_read() {
  local live_tmp live_stage
  cap_case killed
  cap_start_held_read
  kill -KILL -- "-$CAP_PGID"
  wait "$CAP_PGID" 2>/dev/null || true
  [ "$(cap_leftovers)" -ge 2 ] || fail "the killed read left nothing to sweep"
  live_tmp="$C/tmp/fm-orca-out.$$.live"
  live_stage="$C/cache/staging/cap.$$.live"
  mkdir "$live_tmp" "$live_stage"
  CACHE=1 cap_run 30 "$INVOKE"
  assert_equals 0 "$RC" "the next read failed"
  [ -d "$live_tmp" ] && [ -d "$live_stage" ] || fail "a running shell's buffer was removed"
  assert_equals 2 "$(cap_leftovers)" "a killed read's buffers survived the next read"
  pass "the next read removes a killed read's buffers and keeps a running shell's"
}

fm_test_run \
  test_runaway_output_stops_at_the_cap_in_each_layer \
  test_ordinary_and_cached_reads_are_unchanged \
  test_a_stopped_read_removes_its_buffers \
  test_an_interrupted_read_still_stops_its_caller \
  test_a_killed_reads_buffers_are_swept_by_the_next_read
