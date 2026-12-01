#!/usr/bin/env bash
# Behavior tests for host-load throttling of the monitoring paths:
# bin/fm-load-lib.sh load factor, bin/fm-heartbeat.sh skipping a publication
# inside the throttled interval, and the periodic producers skipping a cycle
# behind another fleet collection (tests/fm-refresh-singleflight.test.sh owns
# the snapshot single-flight itself). Load is injected only through the
# FM_LOAD_FILE test seam.
set -u

# shellcheck source=tests/lib.sh
# shellcheck disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

HEARTBEAT="$ROOT/bin/fm-heartbeat.sh"
SUMMARY="$ROOT/bin/fm-home-summary-refresh.sh"
TMP_ROOT=$(fm_test_tmproot fm-load-throttle)
LOAD_FILE="$TMP_ROOT/load"
HOLDER_PID=

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }

cleanup_load() {
  [ -z "$HOLDER_PID" ] || kill -KILL "$HOLDER_PID" >/dev/null 2>&1 || true
}
trap 'cleanup_load; fm_test_cleanup' EXIT

unset FM_HEARTBEAT_BIN
export FM_LOAD_FILE="$LOAD_FILE"

set_load() { printf '%s 0.00 0.00\n' "$1" > "$LOAD_FILE"; }

load_factor() {
  bash -c '. "$1/bin/fm-load-lib.sh"; fm_load_factor' _ "$ROOT"
}

test_load_factor() {
  set_load 10.00
  assert_equals 1 "$(load_factor)" "a calm load throttled monitoring"
  set_load 200.00
  assert_equals 1 "$(load_factor)" "load exactly at the threshold throttled monitoring"
  set_load 200.01
  assert_equals 4 "$(load_factor)" "load above the threshold did not quadruple monitoring intervals"
  printf 'not-a-load\n' > "$LOAD_FILE"
  assert_equals 1 "$(load_factor)" "an unreadable load throttled monitoring"
  rm -f "$LOAD_FILE"
  assert_equals 1 "$(load_factor)" "a missing load seam file throttled monitoring"
  # shellcheck disable=SC2016 # $1 is the inner bash -c positional, expanded there.
  assert_equals 1 "$(env -u FM_LOAD_FILE bash -c '. "$1/bin/fm-load-lib.sh"; fm_load_factor' _ "$ROOT")" \
    "the test seam without a load file read the host load instead of staying unthrottled"
  pass "load factor follows the threshold and ignores an unreadable load"
}

load_factor_cpus() {  # <cpus>
  # shellcheck disable=SC2016 # $1 is the inner bash -c positional, expanded there.
  FM_LOAD_CPUS=$1 bash -c '. "$1/bin/fm-load-lib.sh"; fm_load_factor' _ "$ROOT"
}

test_load_threshold_scales_with_cpus() {
  set_load 99.00
  assert_equals 4 "$(load_factor_cpus 16)" "load 99 on 16 CPUs (above 4 per CPU) did not throttle monitoring"
  assert_equals 1 "$(load_factor_cpus 32)" "load 99 on 32 CPUs (below 4 per CPU) throttled monitoring"
  set_load 64.00
  assert_equals 1 "$(load_factor_cpus 16)" "load exactly 4 per CPU throttled monitoring"
  set_load 64.01
  assert_equals 4 "$(load_factor_cpus 16)" "load just above 4 per CPU did not throttle monitoring"
  set_load 199.00
  assert_equals 1 "$(load_factor_cpus 128)" "a large host was throttled below the fixed 200 cap"
  set_load 200.01
  assert_equals 4 "$(load_factor_cpus 128)" "a large host was not throttled above the fixed 200 cap"
  assert_equals 4 "$(load_factor_cpus 99999)" "a huge CPU count moved the threshold past the fixed 200 cap"
  set_load 99.00
  assert_equals 1 "$(load_factor_cpus not-a-count)" "an unreadable CPU count did not keep the fixed 200 threshold"
  assert_equals 1 "$(load_factor_cpus 0)" "a zero CPU count did not keep the fixed 200 threshold"
  pass "load threshold is four per CPU, capped at the fixed 200, and fixed when the CPU count is unreadable"
}

make_home() {  # <name>
  local home=$TMP_ROOT/$1
  mkdir -p "$home/state" "$home/data" "$home/projects" "$home/config"
  printf '%s\n' "$home"
}

hold_snapshot_lock() {  # <home> <ready-file> <hold-seconds>
  FM_HOME="$1" FM_STATE_OVERRIDE="$1/state" bash -c '
    . "$1/bin/fm-wake-lib.sh"
    fm_lock_try_acquire "$2/.fleet-observation.lock" || exit 1
    : > "$3"
    sleep "$4"
  ' _ "$ROOT" "$1/state" "$2" "$3" &
  HOLDER_PID=$!
  for _ in $(seq 1 50); do [ -e "$2" ] && break; sleep 0.1; done
  assert_present "$2" "the lock holder never acquired the snapshot lock"
}

release_snapshot_lock_holder() {
  [ -z "$HOLDER_PID" ] || kill -KILL "$HOLDER_PID" >/dev/null 2>&1 || true
  [ -z "$HOLDER_PID" ] || wait "$HOLDER_PID" 2>/dev/null || true
  HOLDER_PID=
}

heartbeat_fixture() {  # <name>; sets HB_HOME, COUNT_FILE, and SNAP_SCRIPT
  HB_HOME=$(make_home "$1")
  printf 'stale-grace-secs=0\n' > "$HB_HOME/config/heartbeat"
  COUNT_FILE="$TMP_ROOT/$1.snapshot-count"
  SNAP_SCRIPT="$TMP_ROOT/$1.snapshot.sh"
  printf '0\n' > "$COUNT_FILE"
  cat > "$SNAP_SCRIPT" <<EOF
#!/usr/bin/env bash
n=\$(cat "$COUNT_FILE")
printf '%s\n' \$((n + 1)) > "$COUNT_FILE"
printf '{"schema":"fm-fleet-snapshot.v1","generated":"2026-11-20T17:00:00Z","tasks":[]}\n'
EOF
  chmod +x "$SNAP_SCRIPT"
}

seed_ledger() {  # <home> <generated_epoch> [<published_epoch>] [<throttled>]
  jq -n --argjson g "$2" --argjson p "${3:-$2}" --argjson t "${4:-true}" \
    '{schema:"fm-heartbeat.v1",generated_epoch:$g,published_epoch:$p,throttled:$t}' > "$1/state/heartbeat.json"
}

run_heartbeat() {  # <home>
  FM_HOME="$1" FM_HEARTBEAT_CYCLE_SECS=100 FM_HEARTBEAT_NOW=2026-11-20T17:00:00Z \
    FM_HEARTBEAT_SNAPSHOT_SCRIPT="$SNAP_SCRIPT" FM_LOAD_FILE="$LOAD_FILE" \
    "$HEARTBEAT" --write >/dev/null 2>&1
}

NOW_EPOCH=$(date -u -j -f '%Y-%m-%dT%H:%M:%SZ' 2026-11-20T17:00:00Z +%s 2>/dev/null \
  || date -u -d 2026-11-20T17:00:00Z +%s)

test_heartbeat_skips_inside_throttled_interval() {
  heartbeat_fixture hb-skip
  seed_ledger "$HB_HOME" $((NOW_EPOCH - 10))
  set_load 300.00
  run_heartbeat "$HB_HOME"
  assert_equals 0 "$(cat "$COUNT_FILE")" \
    "the heartbeat republished inside the throttled interval"
  assert_equals $((NOW_EPOCH - 10)) "$(jq -r .generated_epoch "$HB_HOME/state/heartbeat.json")" \
    "the skipped heartbeat rewrote the ledger"
  pass "heartbeat skips a publication inside the throttled interval"
}

test_heartbeat_skips_at_cpu_scaled_threshold() {
  heartbeat_fixture hb-cpus
  seed_ledger "$HB_HOME" $((NOW_EPOCH - 10))
  set_load 99.00
  FM_LOAD_CPUS=16 run_heartbeat "$HB_HOME"
  assert_equals 0 "$(cat "$COUNT_FILE")" \
    "a 16-CPU host at load 99 republished inside the throttled interval"
  FM_LOAD_CPUS=32 run_heartbeat "$HB_HOME"
  assert_equals 1 "$(cat "$COUNT_FILE")" \
    "a 32-CPU host at load 99 skipped its ordinary publication"
  pass "heartbeat throttles at the CPU-scaled load threshold"
}

test_heartbeat_publishes_when_calm_or_due() {
  heartbeat_fixture hb-calm
  seed_ledger "$HB_HOME" $((NOW_EPOCH - 10))
  set_load 10.00
  run_heartbeat "$HB_HOME"
  assert_equals 1 "$(cat "$COUNT_FILE")" \
    "a calm heartbeat did not publish on its ordinary cadence"
  heartbeat_fixture hb-due
  seed_ledger "$HB_HOME" $((NOW_EPOCH - 401))
  set_load 300.00
  run_heartbeat "$HB_HOME"
  assert_equals 1 "$(cat "$COUNT_FILE")" \
    "a throttled heartbeat never published again once its interval elapsed"
  heartbeat_fixture hb-paced
  seed_ledger "$HB_HOME" $((NOW_EPOCH - 400)) $((NOW_EPOCH - 390))
  set_load 300.00
  run_heartbeat "$HB_HOME"
  assert_equals 1 "$(cat "$COUNT_FILE")" \
    "a launch one throttled interval after the prior launch skipped because the prior run published late"
  heartbeat_fixture hb-jitter
  seed_ledger "$HB_HOME" $((NOW_EPOCH - 399))
  set_load 300.00
  run_heartbeat "$HB_HOME"
  assert_equals 1 "$(cat "$COUNT_FILE")" \
    "a launch one second short of the throttled interval skipped, doubling the publication gap"
  pass "heartbeat publishes on the ordinary cadence when calm and again once a throttled interval elapses"
}

test_heartbeat_first_hot_launch_publishes_after_calm() {
  local calm_bound
  heartbeat_fixture hb-transition
  set_load 10.00
  run_heartbeat "$HB_HOME"
  calm_bound=$(jq -r .stale_after_secs "$HB_HOME/state/heartbeat.json")
  seed_ledger "$HB_HOME" $((NOW_EPOCH - 10)) $((NOW_EPOCH - 10)) false
  set_load 300.00
  run_heartbeat "$HB_HOME"
  assert_equals 2 "$(cat "$COUNT_FILE")" \
    "the first launch under load skipped after a calm publication whose bound never counted the throttled cycle"
  assert_equals true "$(jq -r .throttled "$HB_HOME/state/heartbeat.json")" \
    "the first throttled publication did not record throttled:true"
  assert_equals $((calm_bound + 300)) "$(jq -r .stale_after_secs "$HB_HOME/state/heartbeat.json")" \
    "the first throttled publication did not publish the extended stale bound"
  run_heartbeat "$HB_HOME"
  assert_equals 2 "$(cat "$COUNT_FILE")" \
    "the launch after a throttled publication did not skip inside the throttled interval"
  pass "the first launch under load publishes the extended bound and the next one skips"
}

test_heartbeat_stale_bound_uses_throttled_cycle() {
  local calm hot
  heartbeat_fixture hb-stale
  set_load 10.00
  run_heartbeat "$HB_HOME"
  calm=$(jq -r .stale_after_secs "$HB_HOME/state/heartbeat.json")
  seed_ledger "$HB_HOME" $((NOW_EPOCH - 100000))
  set_load 300.00
  run_heartbeat "$HB_HOME"
  hot=$(jq -r .stale_after_secs "$HB_HOME/state/heartbeat.json")
  assert_equals $((calm + 300)) "$hot" \
    "the stale bound did not grow by the throttled cycle difference"
  pass "heartbeat stale bound counts the throttled cycle"
}

test_heartbeat_bound_uses_launch_factor() {
  local calm
  heartbeat_fixture hb-launch-factor
  set_load 10.00
  run_heartbeat "$HB_HOME"
  calm=$(jq -r .stale_after_secs "$HB_HOME/state/heartbeat.json")
  rm -f "$HB_HOME/state/heartbeat.json"
  FM_HEARTBEAT_LOAD_FACTOR=4 run_heartbeat "$HB_HOME"
  assert_equals $((calm + 300)) "$(jq -r .stale_after_secs "$HB_HOME/state/heartbeat.json")" \
    "a launch the watcher scheduled throttled published a calm bound because the load fell during the run"
  assert_equals true "$(jq -r .throttled "$HB_HOME/state/heartbeat.json")" \
    "a launch the watcher scheduled throttled did not record throttled:true"
  set_load 300.00
  rm -f "$HB_HOME/state/heartbeat.json"
  FM_HEARTBEAT_LOAD_FACTOR=1 run_heartbeat "$HB_HOME"
  assert_equals "$calm" "$(jq -r .stale_after_secs "$HB_HOME/state/heartbeat.json")" \
    "a launch the watcher scheduled calm published a bound from a later hot reading"
  pass "heartbeat stale bound follows the throttle factor its launch was scheduled with"
}

# Overlap of the two periodic producers: another snapshot run (here a held
# lock standing in for a home-summary or heartbeat collection) is running when
# the caller starts. When the holder outlasts the caller's bounded collector
# wait, the caller skips the cycle: the last good ledger stays, and no failure,
# backoff, or snapshot.ok=false ledger is recorded, even when the holder
# releases before the caller's own deadline.
heartbeat_overlap_run() {  # <home>
  FM_HOME="$1" FM_HEARTBEAT_CYCLE_SECS=100 FM_HEARTBEAT_SNAPSHOT_TIMEOUT=2 \
    FM_HEARTBEAT_QUOTA_TIMEOUT=1 FM_LOAD_FILE="$LOAD_FILE" \
    "$HEARTBEAT" --write >/dev/null 2>"$TMP_ROOT/heartbeat-overlap.err"
}

test_heartbeat_skips_cycle_behind_running_snapshot() {
  local home rc before
  home=$(make_home hb-overlap)
  set_load 10.00
  seed_ledger "$home" $((NOW_EPOCH - 10)) $((NOW_EPOCH - 10)) false
  before=$(cat "$home/state/heartbeat.json")
  hold_snapshot_lock "$home" "$TMP_ROOT/hb-overlap-ready" 30
  heartbeat_overlap_run "$home"; rc=$?
  release_snapshot_lock_holder
  expect_code 75 "$rc" "the heartbeat did not report a busy skip while another snapshot held the home"
  assert_equals "$before" "$(cat "$home/state/heartbeat.json")" \
    "the heartbeat replaced the last good ledger while another snapshot held the home"
  heartbeat_overlap_run "$home"; rc=$?
  expect_code 0 "$rc" "the heartbeat failed once the other snapshot finished"
  assert_equals true "$(jq -r .snapshot.ok "$home/state/heartbeat.json")" \
    "the heartbeat did not publish a good snapshot once the other one finished"
  pass "heartbeat keeps the last good ledger when another snapshot outlasts its budget"
}

test_heartbeat_skips_when_holder_releases_near_its_deadline() {
  local home rc before
  home=$(make_home hb-overlap-late)
  set_load 10.00
  seed_ledger "$home" $((NOW_EPOCH - 10)) $((NOW_EPOCH - 10)) false
  before=$(cat "$home/state/heartbeat.json")
  # The holder releases after the heartbeat's half-budget collector wait (3 s)
  # but before its 6 s snapshot deadline.
  hold_snapshot_lock "$home" "$TMP_ROOT/hb-overlap-late-ready" 5
  FM_HOME="$home" FM_HEARTBEAT_CYCLE_SECS=100 FM_HEARTBEAT_SNAPSHOT_TIMEOUT=6 \
    FM_HEARTBEAT_QUOTA_TIMEOUT=1 FM_LOAD_FILE="$LOAD_FILE" \
    "$HEARTBEAT" --write >/dev/null 2>&1; rc=$?
  release_snapshot_lock_holder
  expect_code 75 "$rc" "the heartbeat did not report a busy skip behind a holder that released near its deadline"
  assert_equals "$before" "$(cat "$home/state/heartbeat.json")" \
    "a holder releasing near the heartbeat's deadline turned into a degraded ledger"
  pass "heartbeat skips rather than degrading when the holder releases near its deadline"
}

test_home_summary_skips_cycle_behind_running_snapshot() {
  local home rc
  home=$(make_home summary-overlap)
  printf '{"schema":"seed"}\n' > "$home/state/home-summary.json"
  hold_snapshot_lock "$home" "$TMP_ROOT/summary-overlap-ready" 30
  FM_HOME="$home" FM_HOME_SUMMARY_TIMEOUT=3 "$SUMMARY" --best-effort \
    >/dev/null 2>"$TMP_ROOT/summary-overlap.err"; rc=$?
  expect_code 0 "$rc" "the best-effort summary refresh failed behind another snapshot"
  assert_equals '{"schema":"seed"}' "$(cat "$home/state/home-summary.json")" \
    "the summary refresh replaced the last good ledger behind another snapshot"
  [ ! -e "$home/state/.home-summary-refresh.backoff" ] \
    || fail "a summary refresh skipped behind another snapshot entered failure backoff"
  [ ! -s "$home/state/.home-summary-refresh.log" ] \
    || fail "a summary refresh skipped behind another snapshot logged a failure: $(cat "$home/state/.home-summary-refresh.log")"
  FM_HOME="$home" FM_HOME_SUMMARY_TIMEOUT=3 FM_HOME_SUMMARY_IF_IDLE=1 "$SUMMARY" --best-effort \
    >/dev/null 2>&1; rc=$?
  expect_code 75 "$rc" "the watcher's summary try behind another snapshot did not report the skip for a retry"
  [ ! -e "$home/state/.home-summary-refresh.backoff" ] && [ ! -s "$home/state/.home-summary-refresh.log" ] \
    || fail "the watcher's summary try skipped behind another snapshot recorded a failure"
  release_snapshot_lock_holder
  # The holder releases after the refresh's half-budget collector wait but
  # before its 6 s deadline.
  hold_snapshot_lock "$home" "$TMP_ROOT/summary-overlap-late-ready" 5
  FM_HOME="$home" FM_HOME_SUMMARY_TIMEOUT=6 "$SUMMARY" --best-effort >/dev/null 2>&1; rc=$?
  release_snapshot_lock_holder
  expect_code 0 "$rc" "the best-effort summary refresh failed behind a holder that released near its deadline"
  assert_equals '{"schema":"seed"}' "$(cat "$home/state/home-summary.json")" \
    "the summary refresh replaced the last good ledger behind a holder that released near its deadline"
  [ ! -e "$home/state/.home-summary-refresh.backoff" ] && [ ! -s "$home/state/.home-summary-refresh.log" ] \
    || fail "a holder releasing near the summary deadline turned into a recorded failure"
  FM_HOME="$home" FM_HOME_SUMMARY_TIMEOUT=30 "$SUMMARY" --best-effort >/dev/null 2>&1; rc=$?
  expect_code 0 "$rc" "the summary refresh failed once the other snapshot finished"
  assert_equals fm-secondmate-home-summary.v1 "$(jq -r .schema "$home/state/home-summary.json")" \
    "the summary refresh did not publish once the other snapshot finished"
  pass "home-summary refresh skips the cycle without failure when another snapshot outlasts its budget"
}

fm_test_run \
  test_load_factor \
  test_load_threshold_scales_with_cpus \
  test_heartbeat_skips_inside_throttled_interval \
  test_heartbeat_skips_at_cpu_scaled_threshold \
  test_heartbeat_publishes_when_calm_or_due \
  test_heartbeat_first_hot_launch_publishes_after_calm \
  test_heartbeat_stale_bound_uses_throttled_cycle \
  test_heartbeat_bound_uses_launch_factor \
  test_heartbeat_skips_cycle_behind_running_snapshot \
  test_heartbeat_skips_when_holder_releases_near_its_deadline \
  test_home_summary_skips_cycle_behind_running_snapshot
