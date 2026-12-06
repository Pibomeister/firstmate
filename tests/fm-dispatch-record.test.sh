#!/usr/bin/env bash
# tests/fm-dispatch-record.test.sh - bin/fm-dispatch-record.sh records one
# dispatch on the shared board: create, idempotent resend, supersede, stale
# complete, receipt fields, and fail-closed reads of a missing or malformed
# board. Every scenario drives the public CLI against the same stub-able
# board adapter used by tests/fm-board.test.sh. No test contacts a real board.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

CLI="$ROOT/bin/fm-dispatch-record.sh"
ORDER_BIN="$ROOT/bin/fm-order.sh"
TMP_ROOT=$(fm_test_tmproot fm-dispatch-record-tests)
T0=1800000000
ISO0=2027-01-15T08:00:00Z

STUB_DIR="$TMP_ROOT/stubbin"; mkdir -p "$STUB_DIR"
STUB="$STUB_DIR/fake-vercel"
cat > "$STUB" <<'SH'
#!/usr/bin/env bash
set -eu
[ "${1:-}" = board ] && shift
cmd=${1:-}; [ $# -gt 0 ] && shift
if [ "${BOARD_STUB_FAIL:-}" = 1 ]; then
  printf 'connection refused\n' >&2
  exit 1
fi
if [ "${BOARD_STUB_MALFORMED:-}" = 1 ] && [ "$cmd" = read ]; then
  printf '{not json\n'
  exit 0
fi
python3 - "$cmd" "$@" <<'PY'
import json, os, sys

store_path = os.environ["BOARD_STUB_STORE"]
cmd = sys.argv[1]
args = sys.argv[2:]

def load():
    if not os.path.exists(store_path):
        return {"next_id": 1, "idem": {}, "messages": {}}
    with open(store_path, encoding="utf-8") as f:
        return json.load(f)

def save(data):
    tmp = store_path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(data, f)
    os.replace(tmp, store_path)

def take_flag(flag):
    global args
    out = None
    i = 0
    while i < len(args):
        if args[i] == flag and i + 1 < len(args):
            out = args[i + 1]
            args = args[:i] + args[i + 2:]
            continue
        i += 1
    return out

def drop_flags(*flags):
    global args
    i = 0
    while i < len(args):
        if args[i] in flags and i + 1 < len(args):
            args = args[:i] + args[i + 2:]
            continue
        if args[i] in ("--json",):
            args = args[:i] + args[i + 1:]
            continue
        i += 1

drop_flags("--url", "--as", "--after", "--limit", "--label")
target = next((a for a in args if not a.startswith("-")), None)
data = load()

if cmd == "read":
    if os.environ.get("BOARD_STUB_NOCHANNEL") == "1":
        sys.stderr.write("No channel: fm/dispatch\n")
        sys.exit(1)
    if os.environ.get("BOARD_STUB_BAD_RECORD") == "1":
        print(json.dumps({
            "threads": [{"message": {"id": "9", "text": "not a record", "revision": 1}, "replies": 0}],
            "cursor": 9,
        }))
        sys.exit(0)
    if target and target.isdigit():
        msg = data["messages"].get(target)
        if not msg:
            sys.stderr.write("no such message\n")
            sys.exit(1)
        print(json.dumps({
            "message": {"id": msg["id"], "text": msg["text"], "revision": msg["revision"]},
            "replies": msg.get("replies", []),
            "cursor": int(msg["id"]),
        }))
        sys.exit(0)
    threads = []
    for mid in sorted(data["messages"], key=lambda x: int(x)):
        msg = data["messages"][mid]
        if msg.get("channel") != (target or "fm/dispatch"):
            continue
        threads.append({
            "message": {"id": msg["id"], "text": msg["text"], "revision": msg["revision"]},
            "replies": len(msg.get("replies", [])),
        })
    print(json.dumps({"threads": threads, "cursor": data["next_id"] - 1}))
    sys.exit(0)

if cmd == "post":
    path = take_flag("--file")
    key = take_flag("--idempotency-key")
    text = open(path, encoding="utf-8").read() if path else ""
    if key and key in data["idem"]:
        print(json.dumps({"id": data["idem"][key]}))
        sys.exit(0)
    mid = str(data["next_id"])
    data["next_id"] += 1
    data["messages"][mid] = {
        "id": mid,
        "text": text,
        "revision": 1,
        "channel": target or "fm/dispatch",
        "replies": [],
    }
    if key:
        data["idem"][key] = mid
    save(data)
    print(json.dumps({"id": mid}))
    sys.exit(0)

if cmd == "edit":
    path = take_flag("--file")
    rev = take_flag("--if-revision")
    text = open(path, encoding="utf-8").read() if path else ""
    msg = data["messages"].get(target or "")
    if not msg:
        sys.stderr.write("no such message\n")
        sys.exit(1)
    if rev is not None and str(msg["revision"]) != str(rev):
        sys.stderr.write("revision conflict\n")
        sys.exit(1)
    msg["text"] = text
    msg["revision"] = int(msg["revision"]) + 1
    save(data)
    print(json.dumps({"id": msg["id"]}))
    sys.exit(0)

if cmd == "reply":
    path = take_flag("--file")
    text = open(path, encoding="utf-8").read() if path else ""
    msg = data["messages"].get(target or "")
    if not msg:
        sys.stderr.write("no such message\n")
        sys.exit(1)
    rid = str(data["next_id"])
    data["next_id"] += 1
    msg.setdefault("replies", []).append({"id": rid, "text": text})
    save(data)
    print(json.dumps({"id": rid}))
    sys.exit(0)

sys.stderr.write("stub: unknown %s\n" % cmd)
sys.exit(1)
PY
SH
chmod +x "$STUB"

new_home() {
  TEST_HOME="$TMP_ROOT/$1"
  mkdir -p "$TEST_HOME/config" "$TEST_HOME/state" "$TEST_HOME/data"
  STORE="$TEST_HOME/board-store.json"
  printf 'url=http://127.0.0.1:9/api/board\nprofile=tester\n' > "$TEST_HOME/config/board"
  chmod 600 "$TEST_HOME/config/board"
}

dr() {
  local now=$1
  shift
  env FM_HOME="$TEST_HOME" FM_BOARD_CLI="$STUB" BOARD_STUB_STORE="$STORE" \
    ${BOARD_STUB_FAIL:+BOARD_STUB_FAIL=$BOARD_STUB_FAIL} \
    ${BOARD_STUB_MALFORMED:+BOARD_STUB_MALFORMED=$BOARD_STUB_MALFORMED} \
    ${BOARD_STUB_NOCHANNEL:+BOARD_STUB_NOCHANNEL=$BOARD_STUB_NOCHANNEL} \
    ${BOARD_STUB_BAD_RECORD:+BOARD_STUB_BAD_RECORD=$BOARD_STUB_BAD_RECORD} \
    FM_TEST_SEAM=1 FM_NOW="$now" bash "$CLI" "$@"
}

thread_count() {
  python3 -c 'import json,os
p=os.environ["BOARD_STUB_STORE"]
d=json.load(open(p)) if os.path.exists(p) else {"messages":{}}
print(len(d.get("messages",{})))'
}

reply_count() {
  python3 -c 'import json,os
d=json.load(open(os.environ["BOARD_STUB_STORE"]))
print(sum(len(m.get("replies",[])) for m in d.get("messages",{}).values()))'
}

show_field() {
  dr "$T0" show "$1" | awk -F= -v k="$2" '$1==k {print substr($0, index($0,"=")+1); exit}'
}

test_send_then_show_and_list() {
  local out
  new_home create
  out=$(dr "$T0" send --dispatch-id s1 --task t-ship --target worker \
    --worker cursor --model default --account acme --artifact 'data/t-ship/brief.md') \
    || fail "send refused a new dispatch"
  assert_equals "sent s1" "$out" "send prints sent <id>"
  out=$(dr "$T0" list)
  assert_equals "DISPATCH s1 task=t-ship target=worker status=sent worker=cursor model=default account=acme artifact=data/t-ship/brief.md artifact_at=$ISO0" \
    "$out" "list shows the current sent status and artifact time"
  out=$(dr "$T0" show s1 | head -n 1)
  assert_equals "STATE s1 task=t-ship target=worker status=sent worker=cursor model=default account=acme artifact=data/t-ship/brief.md artifact_at=$ISO0" \
    "$out" "show leads with STATE"
  assert_equals "s1" "$(show_field s1 dispatch_id)" "the record stores dispatch_id"
  assert_equals "sent" "$(show_field s1 status)" "the record stores status sent"
  assert_equals "-" "$(show_field s1 tested_sha)" "omitted tested_sha is -"
  assert_equals 1 "$(BOARD_STUB_STORE=$STORE thread_count)" "send wrote exactly one board thread"
  assert_absent "$TEST_HOME/state/dispatch-records.tsv" "send writes no local ledger file"
  new_home empty-list
  out=$(dr "$T0" list); rc=$?
  assert_equals "0:" "$rc:$out" "an empty channel lists nothing and exits 0"
  pass "send then show and list create one board thread with current status sent"
}

test_idempotent_resend() {
  local out before
  new_home replay
  dr "$T0" send --dispatch-id s1 --task t-ship --target worker --worker cursor --model default >/dev/null \
    || fail "first send failed"
  before=$(cat "$STORE")
  out=$(dr $((T0 + 5)) send --dispatch-id s1 --task t-ship --target worker --worker cursor --model other) \
    || fail "resend failed"
  assert_equals "replay s1" "$out" "a second send of the same id prints replay"
  assert_equals "$before" "$(cat "$STORE")" "a replay does not post a second thread or edit the first"
  out=$(dr "$T0" list)
  case "$out" in
    *"DISPATCH s1 "*" status=sent worker=cursor model=default"*) ;;
    *) fail "replay left the original sent record: $out" ;;
  esac
  pass "idempotent resend of the same dispatch_id does not add a second sent"
}

test_supersede_replaces_the_live_attempt() {
  local out
  new_home supersede
  dr "$T0" send --dispatch-id s1 --task t-ship --target worker --worker cursor --model default >/dev/null
  out=$(dr $((T0 + 10)) send --dispatch-id s2 --task t-ship --target worker --worker cursor --model default) \
    || fail "second send failed"
  assert_equals "superseded s1
sent s2" "$out" "send prints superseded then sent"
  out=$(dr "$T0" list)
  case "$out" in
    DISPATCH\ s1\ *status=superseded*$'\n'DISPATCH\ s2\ *status=sent*) ;;
    *) fail "the old dispatch is superseded and the new one is live: $out" ;;
  esac
  out=$(dr "$T0" show s1 | head -n 1)
  case "$out" in
    STATE\ s1\ *status=superseded*) ;;
    *) fail "show of the old id reports superseded, got: $out" ;;
  esac
  assert_equals 2 "$(BOARD_STUB_STORE=$STORE thread_count)" "supersede edits the old thread and posts one new thread"
  pass "a second send for the same task supersedes the previous live attempt"
}

test_stale_complete_then_live_complete_with_receipts() {
  local out rc
  new_home stale
  dr "$T0" send --dispatch-id s1 --task t-ship --target worker --worker cursor --model default >/dev/null
  dr $((T0 + 10)) send --dispatch-id s2 --task t-ship --target worker --worker cursor --model default >/dev/null
  out=$(dr $((T0 + 20)) complete --dispatch-id s1 --outcome 'late report' \
    --tested-sha abc --check-result green --evidence /tmp/ev); rc=$?
  assert_equals 3 "$rc" "completing a superseded id exits 3"
  assert_equals "stale s1 live=s2" "$out" "stale complete names the live id"
  out=$(dr "$T0" list)
  case "$out" in
    *"status=superseded"*"status=sent"*) ;;
    *) fail "a stale complete must not change the live dispatch or the old status: $out" ;;
  esac
  assert_equals 1 "$(BOARD_STUB_STORE=$STORE reply_count)" "stale complete is a reply, not an edit of the live thread"
  out=$(dr $((T0 + 30)) complete --dispatch-id s2 --outcome 'landed' \
    --tested-sha def --check-result pass --evidence https://example.test/pr/1) \
    || fail "live complete failed"
  assert_equals "done s2" "$out" "completing the live id prints done"
  out=$(dr "$T0" list)
  case "$out" in
    *"DISPATCH s2 "*" status=done"*) ;;
    *) fail "the live dispatch becomes done: $out" ;;
  esac
  assert_equals "def" "$(show_field s2 tested_sha)" "tested_sha is its own field"
  assert_equals "pass" "$(show_field s2 check_result)" "check_result is its own field"
  assert_equals "https://example.test/pr/1" "$(show_field s2 evidence)" "evidence is its own field"
  assert_equals "landed" "$(show_field s2 outcome)" "outcome is its own field"
  assert_equals "https://example.test/pr/1" "$(show_field s2 artifact)" "evidence also updates the latest artifact"
  pass "stale complete of a superseded id exits 3, then live complete stores receipt fields"
}

test_receipt_fields_omitted_are_dash_and_done_is_not_check_result() {
  local out
  new_home receipts
  dr "$T0" send --dispatch-id s1 --task t-ship --target worker --worker cursor --model default >/dev/null
  dr $((T0 + 1)) complete --dispatch-id s1 --outcome 'ok' >/dev/null || fail "complete without receipts failed"
  assert_equals "-" "$(show_field s1 tested_sha)" "omitted tested_sha is -"
  assert_equals "-" "$(show_field s1 check_result)" "omitted check_result is -"
  assert_equals "-" "$(show_field s1 evidence)" "omitted evidence is -"
  assert_equals "done" "$(show_field s1 status)" "the status is done"
  out=$(dr "$T0" list)
  case "$out" in
    *"status=done"*) ;;
    *) fail "list status is done, not a check_result: $out" ;;
  esac
  pass "omitted receipt fields store -, and done is not a substitute for check_result"
}

test_corrupt_or_unreachable_board_refuses() {
  local out rc
  new_home noconfig
  rm -f "$TEST_HOME/config/board"
  out=$(dr "$T0" list 2>&1); rc=$?
  assert_equals 1 "$rc" "list without config/board exits 1"
  case "$out" in *'config/board'*|*'board URL'*) ;; *) fail "missing board names the gap: $out" ;; esac
  assert_absent "$TEST_HOME/state/dispatch-records.tsv" "a missing board writes no local ledger"

  new_home unreachable
  out=$(BOARD_STUB_FAIL=1 dr "$T0" send --dispatch-id s1 --task t-ship --target worker --worker cursor --model default 2>&1); rc=$?
  assert_equals 1 "$rc" "send refuses an unreachable board"
  case "$out" in *'board read failed'*|*'connection refused'*) ;; *) fail "unreachable board is reported: $out" ;; esac
  assert_equals 0 "$(BOARD_STUB_STORE=$STORE thread_count)" "an unreachable board posted nothing"

  new_home malformed-json
  out=$(BOARD_STUB_MALFORMED=1 dr "$T0" list 2>&1); rc=$?
  assert_equals 1 "$rc" "list refuses malformed JSON"
  case "$out" in *'malformed JSON'*) ;; *) fail "malformed JSON is named: $out" ;; esac

  new_home bad-record
  out=$(BOARD_STUB_BAD_RECORD=1 dr "$T0" list 2>&1); rc=$?
  assert_equals 1 "$rc" "list refuses a thread that is not a dispatch record"
  case "$out" in *'malformed dispatch record'*) ;; *) fail "a bad record is named: $out" ;; esac

  new_home nochannel
  out=$(BOARD_STUB_NOCHANNEL=1 dr "$T0" list 2>&1); rc=$?
  assert_equals "0:" "$rc:$out" "a missing channel lists nothing and exits 0"
  pass "missing, unreachable, and malformed boards fail closed without a local ledger"
}

test_ack_fail_check_and_list_filter() {
  local out rc
  new_home extras
  dr "$T0" send --dispatch-id s1 --task t-ship --target worker --worker cursor --model default >/dev/null
  dr $((T0 + 1)) send --dispatch-id c1 --task captain --target captain --artifact 'data/orders/pending/c1.order' >/dev/null
  out=$(dr $((T0 + 2)) complete --dispatch-id missing --outcome x 2>&1); rc=$?
  assert_equals 1 "$rc" "complete of an unknown id exits 1"
  case "$out" in *'no dispatch record'*) ;; *) fail "unknown complete did not name the id: $out" ;; esac
  assert_equals 2 "$(BOARD_STUB_STORE=$STORE thread_count)" "an unknown complete wrote nothing"

  out=$(dr $((T0 + 3)) ack --dispatch-id s1) || fail "ack of a live sent id failed"
  assert_equals "acknowledged s1" "$out" "ack prints acknowledged"
  out=$(dr $((T0 + 4)) ack --dispatch-id s1) || fail "repeat ack failed"
  assert_equals "acknowledged s1" "$out" "ack is idempotent"

  out=$(dr "$T0" check)
  case "$out" in
    LIVE\ s1\ *status=acknowledged*LIVE\ c1\ *status=sent*|LIVE\ c1\ *status=sent*LIVE\ s1\ *status=acknowledged*) ;;
    *) fail "check lists live attempts only: $out" ;;
  esac

  out=$(dr $((T0 + 5)) fail --dispatch-id s1 --outcome 'worker died') || fail "fail of the live id failed"
  assert_equals "failed s1" "$out" "fail prints failed"
  out=$(dr "$T0" list --task t-ship)
  case "$out" in
    DISPATCH\ s1\ *status=failed*) ;;
    *) fail "list --task keeps only that task: $out" ;;
  esac
  out=$(dr "$T0" list --task captain)
  case "$out" in
    DISPATCH\ c1\ *target=captain\ *status=sent*) ;;
    *) fail "list --task captain keeps the captain dispatch: $out" ;;
  esac
  out=$(dr "$T0" list --dispatch-id c1)
  case "$out" in
    DISPATCH\ c1\ *status=sent*) ;;
    *) fail "list --dispatch-id filters to that id: $out" ;;
  esac
  out=$(dr "$T0" check)
  case "$out" in
    LIVE\ c1\ *status=sent*) ;;
    *s1*) fail "check must not list a failed dispatch: $out" ;;
    *) fail "check still lists the remaining live captain dispatch: $out" ;;
  esac

  dr $((T0 + 6)) ack --dispatch-id s1 >/dev/null 2>&1; rc=$?
  assert_equals 1 "$rc" "ack of a failed dispatch is refused"
  dr "$T0" show missing >/dev/null 2>&1; rc=$?
  assert_equals 1 "$rc" "show of an unknown id exits 1"
  dr "$T0" shout >/dev/null 2>&1; rc=$?
  assert_equals 2 "$rc" "an unknown subcommand exits 2"
  pass "unknown complete fails closed; ack, fail, check, and list --task filter behave"
}

test_captain_orders_do_not_supersede_each_other() {
  local out rc
  new_home two-captains
  dr "$T0" send --dispatch-id c1 --task captain --target captain \
    --artifact 'data/orders/pending/c1.order' >/dev/null \
    || fail "first captain send failed"
  out=$(dr $((T0 + 1)) send --dispatch-id c2 --task captain --target captain \
    --artifact 'data/orders/pending/c2.order') \
    || fail "second captain send failed"
  assert_equals "sent c2" "$out" "a second captain order does not print superseded"
  out=$(dr "$T0" list --task captain)
  case "$out" in
    DISPATCH\ c1\ *status=sent*$'\n'DISPATCH\ c2\ *status=sent*) ;;
    *) fail "both captain orders stay sent: $out" ;;
  esac
  out=$(dr $((T0 + 2)) complete --dispatch-id c1 --outcome 'first order done') \
    || fail "completing one live captain order failed"
  assert_equals "done c1" "$out" "completing one captain order settles that id"
  out=$(dr "$T0" list --task captain)
  case "$out" in
    DISPATCH\ c1\ *status=done*$'\n'DISPATCH\ c2\ *status=sent*) ;;
    *) fail "the other captain order must stay sent: $out" ;;
  esac
  out=$(dr "$T0" check)
  case "$out" in
    LIVE\ c2\ *status=sent*) ;;
    *c1*) fail "check must not list the completed captain order: $out" ;;
    *) fail "check still lists the remaining live captain order: $out" ;;
  esac
  dr $((T0 + 3)) complete --dispatch-id c1 --outcome 'late again' >/dev/null; rc=$?
  assert_equals 3 "$rc" "a second complete of the settled captain id is stale"
  pass "two captain orders stay independent: completing one does not stale the other"
}

test_order_send_writes_a_board_record_when_configured() {
  local home out id
  new_home order-hook
  home=$TEST_HOME
  out=$(env -u FM_ORDER_NUDGE_CMD FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    FM_BOARD_CLI="$STUB" BOARD_STUB_STORE="$STORE" bash "$ORDER_BIN" \
    send --from bot "nightly: publish the report")
  case "$out" in *'queued '*) ;; *) fail "a first send did not queue the order: $out" ;; esac
  id=$(find "$home/data/orders/pending" -maxdepth 1 -name '*.order' | sed 's#.*/##; s/\.order$//')
  case "$id" in [0-9]*-????????) ;; *) fail "order id must be <ts>-<sha8>, got $id" ;; esac
  TEST_HOME=$home
  out=$(dr "$T0" list --dispatch-id "$id")
  case "$out" in
    DISPATCH\ "$id"\ *target=captain\ *status=sent*) ;;
    *) fail "order send writes a board record for that order id: $out" ;;
  esac
  out=$(env -u FM_ORDER_NUDGE_CMD FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    FM_BOARD_CLI="$STUB" BOARD_STUB_STORE="$STORE" bash "$ORDER_BIN" \
    send --from bot "nightly: publish the report")
  case "$out" in *"replay $id"*) ;; *) fail "a retry did not replay the same order: $out" ;; esac
  assert_equals 1 "$(BOARD_STUB_STORE=$STORE thread_count)" "a retry does not post a second board thread"
  assert_absent "$home/state/dispatch-records.tsv" "order send writes no local ledger"
  pass "fm-order.sh send records the order id once on the board, and a retry replays"
}

test_order_send_without_board_is_unchanged() {
  local home out
  home="$TMP_ROOT/order-noconfig"
  mkdir -p "$home/state" "$home/data" "$home/config"
  out=$(env -u FM_ORDER_NUDGE_CMD FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" bash "$ORDER_BIN" \
    send --from bot "nightly: publish the report")
  case "$out" in *'queued '*) ;; *) fail "send without a board must still queue: $out" ;; esac
  assert_absent "$home/state/dispatch-records.tsv" "no board means no local ledger either"
  assert_absent "$home/.fm-dispatch" "no .fm-dispatch sidecar is created"
  pass "an order send without config/board still queues and writes no dispatch files"
}

fm_test_run \
  test_send_then_show_and_list \
  test_idempotent_resend \
  test_supersede_replaces_the_live_attempt \
  test_stale_complete_then_live_complete_with_receipts \
  test_receipt_fields_omitted_are_dash_and_done_is_not_check_result \
  test_corrupt_or_unreachable_board_refuses \
  test_ack_fail_check_and_list_filter \
  test_captain_orders_do_not_supersede_each_other \
  test_order_send_writes_a_board_record_when_configured \
  test_order_send_without_board_is_unchanged
