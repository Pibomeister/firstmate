#!/usr/bin/env bash
# The hourly watcher pass calls bin/fm-dispatch-record.sh check when
# config/board has dispatch-record=on, skips when that key is absent, and
# bounds a hanging board. The cadence is a state-file timestamp; a failed or
# timed-out read or a stuck live record wakes once until it recovers.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

CHECKPOINT="$ROOT/bin/fm-watch-checkpoint.sh"
TMP_ROOT=$(fm_test_tmproot fm-watch-dispatch-record)
ORIGIN_A=11111111-1111-4111-8111-111111111111
ORIGIN_B=22222222-2222-4222-8222-222222222222

make_home() {
  local name=$1 home
  home="$TMP_ROOT/$name"
  mkdir -p "$home/state" "$home/data" "$home/config"
  printf '{"v":1,"scope_id":"%s","host_digest":null,"created_at":1}\n' "$ORIGIN_A" \
    > "$home/state/producer-identity.json"
  printf '%s\n' "$home"
}

enable_board() {
  printf 'url=http://127.0.0.1:9/api/board\nprofile=tester\ndispatch-record=on\n' > "$1/config/board"
  chmod 600 "$1/config/board"
}

make_board_stub() {
  local stub=$1 log=$2
  cat > "$stub" <<'SH'
#!/usr/bin/env bash
set -eu
printf '%s\n' "$*" >> "${BOARD_STUB_LOG:?}"
[ "${1:-}" = board ] && shift
cmd=${1:-}; [ $# -gt 0 ] && shift
if [ "${BOARD_STUB_HANG:-}" = 1 ]; then
  sleep 30
  exit 1
fi
if [ "${BOARD_STUB_FAIL:-}" = 1 ]; then
  printf 'connection refused https://example.test/board\n' >&2
  exit 1
fi
if [ -n "${BOARD_STUB_STDERR:-}" ]; then
  printf '%s\n' "$BOARD_STUB_STDERR" >&2
fi
python3 - "$cmd" "$@" <<'PY'
import json, os, sys
store = os.environ.get("BOARD_STUB_STORE", "")
cmd = sys.argv[1]
args = sys.argv[2:]
def load():
    if not store or not os.path.exists(store):
        return {"next_id": 1, "messages": {}}
    return json.load(open(store, encoding="utf-8"))
def take_labels():
    global args
    labels = {}
    i = 0
    while i < len(args):
        if args[i] == "--label" and i + 1 < len(args):
            raw = args[i + 1]
            if "=" in raw:
                k, v = raw.split("=", 1)
                labels[k] = v
            args = args[:i] + args[i + 2:]
            continue
        i += 1
    return labels
labels = take_labels()
i = 0
while i < len(args):
    if args[i] in ("--url", "--as", "--after", "--limit", "--before") and i + 1 < len(args):
        args = args[:i] + args[i + 2:]
        continue
    if args[i] in ("--json",):
        args = args[:i] + args[i + 1:]
        continue
    i += 1
target = next((a for a in args if not a.startswith("-")), "fm/dispatch")
if cmd != "read":
    sys.stderr.write("stub: unexpected %s\n" % cmd)
    sys.exit(1)
data = load()
channel_msgs = [m for m in data.get("messages", {}).values() if m.get("channel", "fm/dispatch") == target]
if not channel_msgs:
    sys.stderr.write("Couldn't find channel %s.\n" % target)
    sys.exit(1)
threads = []
for m in channel_msgs:
    have = m.get("labels") or {}
    if labels and not all(have.get(k) == v for k, v in labels.items()):
        continue
    threads.append(m)
print(json.dumps({
    "threads": [{
        "message": {"id": m["id"], "text": m["text"], "revision": m.get("revision", 1), "labels": m.get("labels") or {}},
        "replies": 0,
    } for m in threads],
    "cursor": 0,
    "older": None,
}))
PY
SH
  chmod +x "$stub"
  : > "$log"
}

inject_thread() {  # <store> <text> <labels k=v,k=v>
  python3 - "$1" "$2" "$3" <<'PY'
import json, os, sys
p, text, labels_raw = sys.argv[1], sys.argv[2], sys.argv[3]
d = json.load(open(p)) if os.path.exists(p) else {"next_id": 1, "messages": {}}
labels = {}
if labels_raw:
    for pair in labels_raw.split(","):
        k, v = pair.split("=", 1)
        labels[k] = v
mid = str(d["next_id"]); d["next_id"] += 1
d["messages"][mid] = {"id": mid, "text": text, "revision": 1, "channel": "fm/dispatch", "replies": [], "labels": labels}
json.dump(d, open(p, "w"))
print(mid)
PY
}

live_body() {  # <dispatch-id> <artifact_at> [origin]
  local origin=${3:-$ORIGIN_A}
  cat <<EOF
fm-dispatch v1
origin=$origin
dispatch_id=$1
task_id=t-ship
target=worker
worker=cursor
model=default
account=-
status=sent
artifact=data/t-ship/brief.md
artifact_at=$2
tested_sha=-
check_result=-
evidence=-
outcome=-
related=-
EOF
}

queue_rows() {  # <home> <key>
  local q="$1/state/.wake-queue"
  [ -f "$q" ] || { printf '0\n'; return; }
  awk -F '\t' -v k="$2" '$4==k {n++} END {print n+0}' "$q"
}

queue_payload() {  # <home> <key>
  local q="$1/state/.wake-queue"
  [ -f "$q" ] || return 0
  awk -F '\t' -v k="$2" '$4==k {print $5}' "$q"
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

test_hourly_gate_skips_the_second_checkpoint() {
  local home stub log store out reads
  home=$(make_home with-board)
  log="$home/stub.log"
  stub="$home/fake-board"
  store="$home/board-store.json"
  make_board_stub "$stub" "$log"
  enable_board "$home"
  out=$(FM_BOARD_CLI="$stub" BOARD_STUB_LOG="$log" BOARD_STUB_STORE="$store" run_checkpoint "$home" 3)
  assert_contains "$out" "checkpoint: no actionable wake within 3s" "a successful check is not a wake"
  assert_grep "read" "$log" "the hourly pass must read the board"
  assert_grep "fm/dispatch" "$log" "the hourly pass must read the dispatch channel"
  [ -f "$home/state/.last-dispatch-record-check" ] || fail "the hourly pass must stamp .last-dispatch-record-check"
  reads=$(grep -c 'read' "$log" || true)
  out=$(FM_BOARD_CLI="$stub" BOARD_STUB_LOG="$log" BOARD_STUB_STORE="$store" run_checkpoint "$home" 3)
  assert_contains "$out" "checkpoint: no actionable wake within 3s" "a second checkpoint inside the hour stays quiet"
  assert_equals "$reads" "$(grep -c 'read' "$log" || true)" "the second checkpoint must not read the board again"
  pass "two checkpoints inside an hour run the board read once"
}

test_hanging_board_wakes_once_like_failure() {
  local home stub log started elapsed out
  home=$(make_home hang-board)
  log="$home/stub.log"
  stub="$home/fake-board"
  make_board_stub "$stub" "$log"
  enable_board "$home"
  started=$(date +%s)
  out=$(FM_BOARD_CLI="$stub" BOARD_STUB_LOG="$log" BOARD_STUB_STORE="$home/board-store.json" \
    BOARD_STUB_HANG=1 FM_DISPATCH_RECORD_CHECK_BUDGET=1 FM_DISPATCH_BOARD_TIMEOUT=1 \
    run_checkpoint "$home" 4)
  elapsed=$(( $(date +%s) - started ))
  [ "$elapsed" -lt 10 ] || fail "a hanging board held the hourly pass for ${elapsed}s"
  case "$out" in
    *'check: dispatch-record'*) ;;
    *) fail "a hanging board must wake like a failed check: $out" ;;
  esac
  assert_equals 1 "$(queue_rows "$home" dispatch-record)" "the hang queued one wake"
  case "$(queue_payload "$home" dispatch-record)" in
    *'timed out (exit 124)'*|*'timed out (exit 137)'*) ;;
    *) fail "timeout wake must name the check and exit code: $(queue_payload "$home" dispatch-record)" ;;
  esac
  rm -f "$home/state/.last-dispatch-record-check"
  out=$(FM_BOARD_CLI="$stub" BOARD_STUB_LOG="$log" BOARD_STUB_STORE="$home/board-store.json" \
    BOARD_STUB_HANG=1 FM_DISPATCH_RECORD_CHECK_BUDGET=1 FM_DISPATCH_BOARD_TIMEOUT=1 \
    run_checkpoint "$home" 4)
  case "$out" in
    *'check: dispatch-record'*) fail "a second hang must not wake again: $out" ;;
  esac
  assert_equals 1 "$(queue_rows "$home" dispatch-record)" "the hang stays one queued wake"
  pass "a hanging board wakes once like a failed check"
}

test_read_failure_wakes_once() {
  local home stub log store out payload
  home=$(make_home fail-once)
  log="$home/stub.log"
  stub="$home/fake-board"
  store="$home/board-store.json"
  make_board_stub "$stub" "$log"
  enable_board "$home"
  out=$(FM_BOARD_CLI="$stub" BOARD_STUB_LOG="$log" BOARD_STUB_STORE="$store" BOARD_STUB_FAIL=1 \
    run_checkpoint "$home" 3)
  case "$out" in
    *'check: dispatch-record'*) ;;
    *) fail "a failed hourly read must wake: $out" ;;
  esac
  assert_equals 1 "$(queue_rows "$home" dispatch-record)" "the failed read queued one wake"
  payload=$(queue_payload "$home" dispatch-record)
  case "$payload" in
    *'failed (exit 1)'*) ;;
    *) fail "failure wake must name the check and exit code: $payload" ;;
  esac
  case "$payload$out" in
    *example.test*|*'127.0.0.1'*) fail "board URL must not reach the wake: $payload / $out" ;;
  esac
  rm -f "$home/state/.last-dispatch-record-check"
  out=$(FM_BOARD_CLI="$stub" BOARD_STUB_LOG="$log" BOARD_STUB_STORE="$store" BOARD_STUB_FAIL=1 \
    run_checkpoint "$home" 3)
  case "$out" in
    *'check: dispatch-record'*) fail "a second failed read must not wake again: $out" ;;
  esac
  assert_equals 1 "$(queue_rows "$home" dispatch-record)" "the failed read stays one queued wake"
  pass "a failed hourly read wakes once until it recovers"
}

test_stale_live_record_wakes_once() {
  local home stub log store out body
  home=$(make_home stuck-once)
  log="$home/stub.log"
  stub="$home/fake-board"
  store="$home/board-store.json"
  make_board_stub "$stub" "$log"
  enable_board "$home"
  body=$(live_body s1 2020-01-01T00:00:00Z "$ORIGIN_A")
  inject_thread "$store" "$body" "origin=$ORIGIN_A,dispatch_id=s1,task_id=t-ship,target=worker,live=1" >/dev/null
  out=$(FM_BOARD_CLI="$stub" BOARD_STUB_LOG="$log" BOARD_STUB_STORE="$store" run_checkpoint "$home" 3)
  case "$out" in
    *'check: dispatch-record'*) ;;
    *) fail "a stuck live record must wake: $out" ;;
  esac
  assert_equals 1 "$(queue_rows "$home" dispatch-record-s1)" "the stuck record queued one wake"
  rm -f "$home/state/.last-dispatch-record-check"
  out=$(FM_BOARD_CLI="$stub" BOARD_STUB_LOG="$log" BOARD_STUB_STORE="$store" run_checkpoint "$home" 3)
  case "$out" in
    *'check: dispatch-record'*) fail "a second stuck pass must not wake again: $out" ;;
  esac
  assert_equals 1 "$(queue_rows "$home" dispatch-record-s1)" "the stuck record stays one queued wake"
  pass "a stuck live record wakes once until it settles"
}

test_foreign_malformed_root_does_not_wake() {
  local home stub log store out
  home=$(make_home foreign-hello)
  log="$home/stub.log"
  stub="$home/fake-board"
  store="$home/board-store.json"
  make_board_stub "$stub" "$log"
  enable_board "$home"
  inject_thread "$store" 'hello' "origin=$ORIGIN_B" >/dev/null
  out=$(FM_BOARD_CLI="$stub" BOARD_STUB_LOG="$log" BOARD_STUB_STORE="$store" run_checkpoint "$home" 3)
  assert_contains "$out" "checkpoint: no actionable wake within 3s" "another home's malformed root must not wake"
  assert_equals 0 "$(queue_rows "$home" dispatch-record)" "no failure wake for a foreign hello"
  [ ! -s "$home/state/.wake-queue" ] || fail "a foreign malformed root queued a wake: $(cat "$home/state/.wake-queue")"
  pass "a malformed root from another origin does not wake this home"
}

test_this_home_malformed_wakes_once() {
  local home stub log store out tid
  home=$(make_home own-hello)
  log="$home/stub.log"
  stub="$home/fake-board"
  store="$home/board-store.json"
  make_board_stub "$stub" "$log"
  enable_board "$home"
  tid=$(inject_thread "$store" 'hello' "origin=$ORIGIN_A,live=1")
  out=$(FM_BOARD_CLI="$stub" BOARD_STUB_LOG="$log" BOARD_STUB_STORE="$store" run_checkpoint "$home" 3)
  case "$out" in
    *'check: dispatch-record'*) ;;
    *) fail "this home's malformed root must wake: $out" ;;
  esac
  assert_equals 1 "$(queue_rows "$home" "dispatch-record-malformed-$tid")" "the malformed thread queued one wake"
  rm -f "$home/state/.last-dispatch-record-check"
  out=$(FM_BOARD_CLI="$stub" BOARD_STUB_LOG="$log" BOARD_STUB_STORE="$store" run_checkpoint "$home" 3)
  case "$out" in
    *'check: dispatch-record'*) fail "a second malformed pass must not wake again: $out" ;;
  esac
  assert_equals 1 "$(queue_rows "$home" "dispatch-record-malformed-$tid")" "the malformed thread stays one queued wake"
  pass "a malformed root of this home's origin wakes once"
}

test_board_without_dispatch_record_on_skips_the_hourly_check() {
  local home stub log
  home=$(make_home board-off)
  log="$home/stub.log"
  stub="$home/fake-board"
  make_board_stub "$stub" "$log"
  printf 'url=http://127.0.0.1:9/api/board\nprofile=tester\n' > "$home/config/board"
  chmod 600 "$home/config/board"
  run_checkpoint "$home" 3 >/dev/null
  [ ! -s "$log" ] || fail "config/board without dispatch-record=on still invoked the board: $(cat "$log")"
  [ ! -f "$home/state/.last-dispatch-record-check" ] || fail "the hourly pass ran without dispatch-record=on"
  pass "config/board without dispatch-record=on skips the hourly check"
}

test_stuck_id_is_recorded_only_after_a_successful_wake() {
  local home stub log store body
  home=$(make_home stuck-nowake)
  log="$home/stub.log"
  stub="$home/fake-board"
  store="$home/board-store.json"
  make_board_stub "$stub" "$log"
  enable_board "$home"
  body=$(live_body s1 2020-01-01T00:00:00Z "$ORIGIN_A")
  inject_thread "$store" "$body" "origin=$ORIGIN_A,dispatch_id=s1,task_id=t-ship,target=worker,live=1" >/dev/null
  mkdir "$home/state/.wake-queue"
  FM_BOARD_CLI="$stub" BOARD_STUB_LOG="$log" BOARD_STUB_STORE="$store" \
    run_checkpoint "$home" 3 >/dev/null || true
  rmdir "$home/state/.wake-queue" 2>/dev/null || true
  if [ -f "$home/state/.dispatch-record-stuck" ]; then
    grep -Fxq s1 "$home/state/.dispatch-record-stuck" \
      && fail "a STUCK id was recorded without a successful wake: $(cat "$home/state/.dispatch-record-stuck")"
  fi
  pass "a STUCK id is written only after fm_wake_append succeeds"
}

test_check_stderr_is_not_parsed_as_stuck_or_warn() {
  local home stub log store out iso body
  home=$(make_home stderr-stuck)
  log="$home/stub.log"
  stub="$home/fake-board"
  store="$home/board-store.json"
  make_board_stub "$stub" "$log"
  enable_board "$home"
  iso=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
  body=$(live_body s1 "$iso" "$ORIGIN_A")
  inject_thread "$store" "$body" "origin=$ORIGIN_A,dispatch_id=s1,task_id=t-ship,target=worker,live=1" >/dev/null
  out=$(FM_BOARD_CLI="$stub" BOARD_STUB_LOG="$log" BOARD_STUB_STORE="$store" \
    BOARD_STUB_STDERR=$'STUCK injected origin=x status=sent\nwarn: skipped malformed dispatch record on thread 99' \
    run_checkpoint "$home" 3)
  case "$out" in
    *'check: dispatch-record'*) fail "CLI stderr must not become a STUCK or warn wake: $out" ;;
  esac
  assert_equals 0 "$(queue_rows "$home" dispatch-record-injected)" "stderr STUCK must not queue a wake"
  assert_equals 0 "$(queue_rows "$home" "dispatch-record-malformed-99")" "stderr warn must not queue a wake"
  grep -q 'STUCK injected' "$home/state/.watch-triage.log" \
    || fail "CLI stderr must reach the triage log: $(cat "$home/state/.watch-triage.log" 2>/dev/null)"
  pass "check CLI stderr is triaged and not parsed as STUCK or warn"
}

test_failure_marker_is_written_only_after_a_successful_wake() {
  local home stub log store out
  home=$(make_home fail-nowake)
  log="$home/stub.log"
  stub="$home/fake-board"
  store="$home/board-store.json"
  make_board_stub "$stub" "$log"
  enable_board "$home"
  mkdir "$home/state/.wake-queue"
  FM_BOARD_CLI="$stub" BOARD_STUB_LOG="$log" BOARD_STUB_STORE="$store" BOARD_STUB_FAIL=1 \
    run_checkpoint "$home" 3 >/dev/null || true
  rmdir "$home/state/.wake-queue" 2>/dev/null || true
  [ ! -f "$home/state/.dispatch-record-check-fail" ] \
    || fail "a failure marker was written without a successful wake"
  rm -f "$home/state/.last-dispatch-record-check"
  out=$(FM_BOARD_CLI="$stub" BOARD_STUB_LOG="$log" BOARD_STUB_STORE="$store" BOARD_STUB_FAIL=1 \
    run_checkpoint "$home" 3)
  case "$out" in
    *'check: dispatch-record'*) ;;
    *) fail "a later successful append must still wake: $out" ;;
  esac
  [ -f "$home/state/.dispatch-record-check-fail" ] \
    || fail "the failure marker must be written after a successful wake"
  pass "a failure marker is written only after fm_wake_append succeeds"
}

test_read_failure_then_healthy_then_failure_wakes_again() {
  local home stub log store out
  home=$(make_home fail-rearm)
  log="$home/stub.log"
  stub="$home/fake-board"
  store="$home/board-store.json"
  make_board_stub "$stub" "$log"
  enable_board "$home"
  out=$(FM_BOARD_CLI="$stub" BOARD_STUB_LOG="$log" BOARD_STUB_STORE="$store" BOARD_STUB_FAIL=1 \
    run_checkpoint "$home" 3)
  case "$out" in
    *'check: dispatch-record'*) ;;
    *) fail "the first failed read must wake: $out" ;;
  esac
  assert_equals 1 "$(queue_rows "$home" dispatch-record)" "the first failed read queued one wake"
  [ -f "$home/state/.dispatch-record-check-fail" ] || fail "the first failure must record a marker"
  rm -f "$home/state/.wake-queue" "$home/state/.last-dispatch-record-check"
  out=$(FM_BOARD_CLI="$stub" BOARD_STUB_LOG="$log" BOARD_STUB_STORE="$store" run_checkpoint "$home" 3)
  case "$out" in
    *'check: dispatch-record'*) fail "a healthy pass must not queue another dispatch-record wake: $out" ;;
  esac
  [ ! -f "$home/state/.dispatch-record-check-fail" ] \
    || fail "a healthy pass must clear the failure marker"
  rm -f "$home/state/.last-dispatch-record-check"
  out=$(FM_BOARD_CLI="$stub" BOARD_STUB_LOG="$log" BOARD_STUB_STORE="$store" BOARD_STUB_FAIL=1 \
    run_checkpoint "$home" 3)
  case "$out" in
    *'check: dispatch-record'*) ;;
    *) fail "a later failed read must wake again: $out" ;;
  esac
  assert_equals 1 "$(queue_rows "$home" dispatch-record)" "the recovered failure queued a new wake"
  pass "failure, a healthy pass, then failure wakes again"
}

test_stuck_then_settled_then_stuck_wakes_again() {
  local home stub log store out body
  home=$(make_home stuck-rearm)
  log="$home/stub.log"
  stub="$home/fake-board"
  store="$home/board-store.json"
  make_board_stub "$stub" "$log"
  enable_board "$home"
  body=$(live_body s1 2020-01-01T00:00:00Z "$ORIGIN_A")
  inject_thread "$store" "$body" "origin=$ORIGIN_A,dispatch_id=s1,task_id=t-ship,target=worker,live=1" >/dev/null
  out=$(FM_BOARD_CLI="$stub" BOARD_STUB_LOG="$log" BOARD_STUB_STORE="$store" run_checkpoint "$home" 3)
  case "$out" in
    *'check: dispatch-record'*) ;;
    *) fail "the first stuck record must wake: $out" ;;
  esac
  assert_equals 1 "$(queue_rows "$home" dispatch-record-s1)" "the stuck record queued one wake"
  python3 - "$store" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p))
for m in d["messages"].values():
    labels = m.get("labels") or {}
    if labels.get("dispatch_id") == "s1":
        labels.pop("live", None)
        m["text"] = m["text"].replace("status=sent", "status=done")
json.dump(d, open(p, "w"))
PY
  rm -f "$home/state/.wake-queue" "$home/state/.last-dispatch-record-check"
  out=$(FM_BOARD_CLI="$stub" BOARD_STUB_LOG="$log" BOARD_STUB_STORE="$store" run_checkpoint "$home" 3)
  case "$out" in
    *'check: dispatch-record'*) fail "a settled record must not queue another stuck wake: $out" ;;
  esac
  if [ -f "$home/state/.dispatch-record-stuck" ]; then
    grep -Fxq s1 "$home/state/.dispatch-record-stuck" \
      && fail "settling must drop s1 from the stuck set: $(cat "$home/state/.dispatch-record-stuck")"
  fi
  python3 - "$store" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p))
for m in d["messages"].values():
    labels = m.get("labels") or {}
    if labels.get("dispatch_id") == "s1":
        labels["live"] = "1"
        m["text"] = m["text"].replace("status=done", "status=sent")
json.dump(d, open(p, "w"))
PY
  rm -f "$home/state/.last-dispatch-record-check"
  out=$(FM_BOARD_CLI="$stub" BOARD_STUB_LOG="$log" BOARD_STUB_STORE="$store" run_checkpoint "$home" 3)
  case "$out" in
    *'check: dispatch-record'*) ;;
    *) fail "a later stuck record must wake again: $out" ;;
  esac
  assert_equals 1 "$(queue_rows "$home" dispatch-record-s1)" "the restuck record queued a new wake"
  pass "STUCK, settled, then STUCK wakes again"
}

test_long_dispatch_id_does_not_reach_the_wake() {
  local home stub log store out longid body payload
  home=$(make_home long-id)
  log="$home/stub.log"
  stub="$home/fake-board"
  store="$home/board-store.json"
  make_board_stub "$stub" "$log"
  enable_board "$home"
  longid=$(python3 -c 'print("c"*80)')
  body=$(live_body "$longid" 2020-01-01T00:00:00Z "$ORIGIN_A")
  inject_thread "$store" "$body" "origin=$ORIGIN_A,dispatch_id=$longid,task_id=t-ship,target=worker,live=1" >/dev/null
  body=$(live_body s1 2020-01-01T00:00:00Z "$ORIGIN_A")
  inject_thread "$store" "$body" "origin=$ORIGIN_A,dispatch_id=s1,task_id=t-ship,target=worker,live=1" >/dev/null
  out=$(FM_BOARD_CLI="$stub" BOARD_STUB_LOG="$log" BOARD_STUB_STORE="$store" run_checkpoint "$home" 3)
  payload=$(cat "$home/state/.wake-queue" 2>/dev/null || true)
  case "$payload$out" in
    *"$longid"*) fail "a long dispatch_id must not reach the wake: $payload / $out" ;;
  esac
  case "$out" in
    *'check: dispatch-record'*) ;;
    *) fail "a stuck 64-or-fewer-character id must still wake: $out" ;;
  esac
  assert_equals 1 "$(queue_rows "$home" dispatch-record-s1)" "the real stuck id queued a wake"
  pass "a dispatch_id longer than 64 characters does not reach the wake"
}

test_leading_dash_ids_do_not_silence_a_stuck_wake() {
  local home stub log store out body payload
  home=$(make_home dash-ids)
  log="$home/stub.log"
  stub="$home/fake-board"
  store="$home/board-store.json"
  make_board_stub "$stub" "$log"
  enable_board "$home"
  body=$(live_body '-v' 2020-01-01T00:00:00Z "$ORIGIN_A")
  inject_thread "$store" "$body" "origin=$ORIGIN_A,dispatch_id=-v,task_id=t-ship,target=worker,live=1" >/dev/null
  body=$(live_body '-f' 2020-01-01T00:00:00Z "$ORIGIN_A")
  inject_thread "$store" "$body" "origin=$ORIGIN_A,dispatch_id=-f,task_id=t-ship,target=worker,live=1" >/dev/null
  body=$(live_body s1 2020-01-01T00:00:00Z "$ORIGIN_A")
  inject_thread "$store" "$body" "origin=$ORIGIN_A,dispatch_id=s1,task_id=t-ship,target=worker,live=1" >/dev/null
  out=$(FM_BOARD_CLI="$stub" BOARD_STUB_LOG="$log" BOARD_STUB_STORE="$store" run_checkpoint "$home" 3)
  payload=$(cat "$home/state/.wake-queue" 2>/dev/null || true)
  case "$out" in
    *'check: dispatch-record'*) ;;
    *) fail "a real stuck id after -v and -f must still wake: $out" ;;
  esac
  assert_equals 1 "$(queue_rows "$home" dispatch-record-s1)" "the real stuck id queued a wake"
  case "$payload" in
    *dispatch-record--v*|*dispatch-record--f*) fail "a leading-dash id reached the stuck wake: $payload" ;;
  esac
  pass "leading-dash forged ids do not silence a stuck wake"
}

test_absent_board_skips_the_hourly_check
test_board_without_dispatch_record_on_skips_the_hourly_check
test_hourly_gate_skips_the_second_checkpoint
test_hanging_board_wakes_once_like_failure
test_read_failure_wakes_once
test_stale_live_record_wakes_once
test_foreign_malformed_root_does_not_wake
test_this_home_malformed_wakes_once
test_stuck_id_is_recorded_only_after_a_successful_wake
test_check_stderr_is_not_parsed_as_stuck_or_warn
test_failure_marker_is_written_only_after_a_successful_wake
test_read_failure_then_healthy_then_failure_wakes_again
test_stuck_then_settled_then_stuck_wakes_again
test_long_dispatch_id_does_not_reach_the_wake
test_leading_dash_ids_do_not_silence_a_stuck_wake

echo "# all fm-watch-dispatch-record tests passed"
