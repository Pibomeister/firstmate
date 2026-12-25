#!/usr/bin/env bash
# tests/fm-dispatch-record.test.sh - bin/fm-dispatch-record.sh records one
# dispatch on the shared board: create, idempotent resend, supersede, stale
# complete, receipt fields, paging, origin scoping, and fail-closed reads of a
# missing or malformed board. Every scenario drives the public CLI against the
# same stub-able board adapter used by tests/fm-board.test.sh. No test contacts
# a real board.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

CLI="$ROOT/bin/fm-dispatch-record.sh"
ORDER_BIN="$ROOT/bin/fm-order.sh"
TMP_ROOT=$(fm_test_tmproot fm-dispatch-record-tests)
T0=1800000000
ISO0=2027-01-15T08:00:00Z
ORIGIN_A=11111111-1111-4111-8111-111111111111
ORIGIN_B=22222222-2222-4222-8222-222222222222

STUB_DIR="$TMP_ROOT/stubbin"; mkdir -p "$STUB_DIR"
STUB="$STUB_DIR/fake-vercel"
cat > "$STUB" <<'SH'
#!/usr/bin/env bash
set -eu
[ "${1:-}" = board ] && shift
cmd=${1:-}; [ $# -gt 0 ] && shift
if [ -n "${BOARD_STUB_LOG:-}" ]; then
  printf '%s\n' "$cmd $*" >> "$BOARD_STUB_LOG"
fi
if [ "${BOARD_STUB_HANG:-}" = 1 ] || [ "${BOARD_STUB_HANG_ON:-}" = "$cmd" ]; then
  sleep 30
  exit 1
fi
if [ -n "${BOARD_STUB_FAIL_ON:-}" ] && [ "${BOARD_STUB_FAIL_ON}" = "$cmd" ]; then
  printf 'connection refused\n' >&2
  exit 1
fi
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
PAGE = int(os.environ.get("BOARD_STUB_PAGE", "2"))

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

labels = take_labels()
drop_flags("--url", "--as", "--after", "--limit")
before = take_flag("--before")
target = next((a for a in args if not a.startswith("-")), None)
data = load()

def label_match(msg, wanted):
    have = msg.get("labels") or {}
    for k, v in wanted.items():
        got = have.get(k)
        got = "" if got is None else str(got).split("\n", 1)[0]
        if got != v:
            return False
    return True

if os.environ.get("BOARD_STUB_STDERR_NOTICE") == "1":
    sys.stderr.write("notice: board is healthy\n")

if cmd == "read":
    if os.environ.get("BOARD_STUB_NOCHANNEL") == "1":
        sys.stderr.write("Couldn't find channel fm/dispatch.\n")
        sys.exit(1)
    if os.environ.get("BOARD_STUB_NOCHANNEL") == "other":
        sys.stderr.write("replica has no channel cache\n")
        sys.exit(1)
    if target and target.isdigit():
        msg = data["messages"].get(target)
        if not msg:
            sys.stderr.write("no such message\n")
            sys.exit(1)
        print(json.dumps({
            "message": {"id": msg["id"], "text": msg["text"], "revision": msg["revision"], "labels": msg.get("labels") or {}},
            "replies": msg.get("replies", []),
            "cursor": int(msg["id"]),
        }))
        sys.exit(0)
    channel = target or "fm/dispatch"
    channel_msgs = [data["messages"][mid] for mid in sorted(data["messages"], key=lambda x: int(x))
                    if data["messages"][mid].get("channel") == channel]
    if not channel_msgs:
        sys.stderr.write("Couldn't find channel %s.\n" % channel)
        sys.exit(1)
    threads = []
    for msg in channel_msgs:
        if labels and not label_match(msg, labels):
            continue
        threads.append(msg)
    if before:
        cut = int(str(before).split(".", 1)[0])
        threads = [m for m in threads if int(m["id"]) < cut]
    older = None
    if os.environ.get("BOARD_STUB_STICKY_OLDER"):
        older = os.environ["BOARD_STUB_STICKY_OLDER"]
        page = threads[-PAGE:] if len(threads) > PAGE else threads
    elif os.environ.get("BOARD_STUB_CYCLE_OLDER"):
        cursors = [c for c in os.environ["BOARD_STUB_CYCLE_OLDER"].split(",") if c]
        state_path = store_path + ".cycle"
        n = 0
        if os.path.exists(state_path):
            n = int(open(state_path, encoding="utf-8").read().strip() or 0)
        older = cursors[n % len(cursors)]
        open(state_path, "w", encoding="utf-8").write(str(n + 1))
        page = threads[-PAGE:] if len(threads) > PAGE else threads
    elif len(threads) > PAGE:
        page = threads[-PAGE:]
        older = "%s.0" % page[0]["id"]
    else:
        page = threads
    print(json.dumps({
        "threads": [{
            "message": {"id": m["id"], "text": m["text"], "revision": m["revision"], "labels": m.get("labels") or {}},
            "replies": len(m.get("replies", [])),
        } for m in page],
        "cursor": data["next_id"] - 1,
        "older": older,
    }))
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
        "labels": labels,
    }
    if key:
        data["idem"][key] = mid
    save(data)
    print(json.dumps({"id": mid}))
    sys.exit(0)

if cmd == "edit":
    if os.environ.get("BOARD_STUB_REV_CONFLICT") == "1":
        sys.stderr.write("revision conflict\n")
        sys.exit(1)
    race = os.environ.get("BOARD_STUB_EDIT_RACE")
    if race:
        msg = data["messages"].get(target or "")
        if not msg:
            sys.stderr.write("no such message\n")
            sys.exit(1)
        lines = []
        for line in msg.get("text", "").split("\n"):
            if line.startswith("status="):
                lines.append("status=" + race)
            else:
                lines.append(line)
        msg["text"] = "\n".join(lines)
        msg["revision"] = int(msg["revision"]) + 1
        save(data)
        sys.stderr.write("revision conflict\n")
        sys.exit(1)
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

if cmd == "label":
    unsets = []
    sets = {}
    i = 0
    while i < len(args):
        if args[i] == "--unset" and i + 1 < len(args):
            unsets.append(args[i + 1])
            args = args[:i] + args[i + 2:]
            continue
        if "=" in args[i] and not args[i].startswith("-"):
            k, v = args[i].split("=", 1)
            sets[k] = v
            args = args[:i] + args[i + 1:]
            continue
        i += 1
    target = next((a for a in args if not a.startswith("-")), None)
    msg = data["messages"].get(target or "")
    if not msg:
        sys.stderr.write("no such message\n")
        sys.exit(1)
    have = msg.setdefault("labels", {})
    for k in unsets:
        have.pop(k, None)
    have.update(sets)
    save(data)
    print(json.dumps({"id": msg["id"], "outcome": "labeled"}))
    sys.exit(0)

sys.stderr.write("stub: unknown %s\n" % cmd)
sys.exit(1)
PY
SH
chmod +x "$STUB"

write_origin() {
  mkdir -p "$1/state"
  printf '{"v":1,"scope_id":"%s","host_digest":null,"created_at":1}\n' "$2" \
    > "$1/state/producer-identity.json"
}

new_home() {
  TEST_HOME="$TMP_ROOT/$1"
  mkdir -p "$TEST_HOME/config" "$TEST_HOME/state" "$TEST_HOME/data"
  STORE="$TEST_HOME/board-store.json"
  ORIGIN=${2:-$ORIGIN_A}
  write_origin "$TEST_HOME" "$ORIGIN"
  printf 'url=http://127.0.0.1:9/api/board\nprofile=tester\ndispatch-record=on\n' > "$TEST_HOME/config/board"
  chmod 600 "$TEST_HOME/config/board"
}

dr() {
  local now=$1
  shift
  env FM_HOME="$TEST_HOME" FM_STATE_OVERRIDE="$TEST_HOME/state" \
    FM_DATA_OVERRIDE="$TEST_HOME/data" \
    FM_BOARD_CLI="$STUB" BOARD_STUB_STORE="$STORE" \
    ${BOARD_STUB_FAIL:+BOARD_STUB_FAIL=$BOARD_STUB_FAIL} \
    ${BOARD_STUB_MALFORMED:+BOARD_STUB_MALFORMED=$BOARD_STUB_MALFORMED} \
    ${BOARD_STUB_NOCHANNEL:+BOARD_STUB_NOCHANNEL=$BOARD_STUB_NOCHANNEL} \
    ${BOARD_STUB_HANG:+BOARD_STUB_HANG=$BOARD_STUB_HANG} \
    ${BOARD_STUB_HANG_ON:+BOARD_STUB_HANG_ON=$BOARD_STUB_HANG_ON} \
    ${BOARD_STUB_FAIL_ON:+BOARD_STUB_FAIL_ON=$BOARD_STUB_FAIL_ON} \
    ${BOARD_STUB_STDERR_NOTICE:+BOARD_STUB_STDERR_NOTICE=$BOARD_STUB_STDERR_NOTICE} \
    ${BOARD_STUB_REV_CONFLICT:+BOARD_STUB_REV_CONFLICT=$BOARD_STUB_REV_CONFLICT} \
    ${BOARD_STUB_EDIT_RACE:+BOARD_STUB_EDIT_RACE=$BOARD_STUB_EDIT_RACE} \
    ${BOARD_STUB_STICKY_OLDER:+BOARD_STUB_STICKY_OLDER=$BOARD_STUB_STICKY_OLDER} \
    ${BOARD_STUB_CYCLE_OLDER:+BOARD_STUB_CYCLE_OLDER=$BOARD_STUB_CYCLE_OLDER} \
    ${BOARD_STUB_LOG:+BOARD_STUB_LOG=$BOARD_STUB_LOG} \
    ${FM_DISPATCH_BOARD_TIMEOUT:+FM_DISPATCH_BOARD_TIMEOUT=$FM_DISPATCH_BOARD_TIMEOUT} \
    ${FM_DISPATCH_PAGE_LIMIT:+FM_DISPATCH_PAGE_LIMIT=$FM_DISPATCH_PAGE_LIMIT} \
    BOARD_STUB_PAGE="${BOARD_STUB_PAGE:-2}" \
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

live_label() {
  python3 -c 'import json,os,sys
want=sys.argv[1]
d=json.load(open(os.environ["BOARD_STUB_STORE"]))
for m in d.get("messages", {}).values():
  labels=m.get("labels") or {}
  if labels.get("dispatch_id")==want:
    print(labels.get("live") or "")
    break
else:
  sys.exit(1)
' "$1"
}

parked_label() {
  python3 -c 'import json,os,sys
want=sys.argv[1]
d=json.load(open(os.environ["BOARD_STUB_STORE"]))
for m in d.get("messages", {}).values():
  labels=m.get("labels") or {}
  if labels.get("dispatch_id")==want:
    print(labels.get("parked") or "")
    break
else:
  sys.exit(1)
' "$1"
}

inject_thread() {
  python3 - "$1" "$2" <<'PY'
import json, os, sys
text, labels_raw = sys.argv[1], sys.argv[2]
p = os.environ["BOARD_STUB_STORE"]
d = json.load(open(p)) if os.path.exists(p) else {"next_id": 1, "idem": {}, "messages": {}}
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
  assert_equals "DISPATCH s1 origin=$ORIGIN_A task=t-ship target=worker status=sent worker=cursor model=default account=acme artifact=data/t-ship/brief.md artifact_at=$ISO0" \
    "$out" "list shows the current sent status and artifact time"
  out=$(dr "$T0" show s1 | head -n 1)
  assert_equals "STATE s1 origin=$ORIGIN_A task=t-ship target=worker status=sent worker=cursor model=default account=acme artifact=data/t-ship/brief.md artifact_at=$ISO0" \
    "$out" "show leads with STATE"
  assert_equals "s1" "$(show_field s1 dispatch_id)" "the record stores dispatch_id"
  assert_equals "$ORIGIN_A" "$(show_field s1 origin)" "the record stores origin"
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
    *"status=superseded"*"status=sent"*|*"status=sent"*"status=superseded"*) ;;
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
    *"status=superseded"*"status=sent"*|*"status=sent"*"status=superseded"*) ;;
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

  new_home nochannel
  out=$(BOARD_STUB_NOCHANNEL=1 dr "$T0" list 2>&1); rc=$?
  assert_equals "0:" "$rc:$out" "a missing channel lists nothing and exits 0"
  pass "missing, unreachable, and malformed boards fail closed without a local ledger"
}

test_ack_fail_check_and_list_filter() {
  local out rc
  new_home extras
  dr "$T0" send --dispatch-id s1 --task t-ship --target worker --worker cursor --model default >/dev/null
  dr $((T0 + 1)) send --dispatch-id c1 --task captain --target captain >/dev/null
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
    *LIVE\ s1\ *status=acknowledged*) ;;
    *) fail "check lists the acknowledged worker: $out" ;;
  esac
  case "$out" in
    *LIVE\ c1\ *status=sent*) ;;
    *) fail "check lists the live captain dispatch: $out" ;;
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
  dr "$T0" send --dispatch-id c1 --task captain --target captain >/dev/null \
    || fail "first captain send failed"
  out=$(dr $((T0 + 1)) send --dispatch-id c2 --task captain --target captain) \
    || fail "second captain send failed"
  assert_equals "sent c2" "$out" "a second captain order does not print superseded"
  out=$(dr "$T0" list --task captain)
  case "$out" in
    *"DISPATCH c1 "*"status=sent"*"DISPATCH c2 "*"status=sent"*|*"DISPATCH c2 "*"status=sent"*"DISPATCH c1 "*"status=sent"*) ;;
    *) fail "both captain orders stay sent: $out" ;;
  esac
  out=$(dr $((T0 + 2)) complete --dispatch-id c1 --outcome 'first order done') \
    || fail "completing one live captain order failed"
  assert_equals "done c1" "$out" "completing one captain order settles that id"
  out=$(dr "$T0" list --task captain)
  case "$out" in
    *"DISPATCH c1 "*"status=done"*"DISPATCH c2 "*"status=sent"*|*"DISPATCH c2 "*"status=sent"*"DISPATCH c1 "*"status=done"*) ;;
    *) fail "the other captain order must stay sent: $out" ;;
  esac
  out=$(dr "$T0" check)
  case "$out" in
    LIVE\ c2\ *status=sent*) ;;
    *c1*) fail "check must not list the completed captain order: $out" ;;
    *) fail "check still lists the remaining live captain order: $out" ;;
  esac
  out=$(dr $((T0 + 3)) complete --dispatch-id c1 --outcome 'late again'); rc=$?
  assert_equals 0 "$rc" "a second complete of a done captain id is a no-op"
  assert_equals "done c1" "$out" "a second complete of a done captain id prints done"
  assert_equals 0 "$(BOARD_STUB_STORE=$STORE reply_count)" "a second complete of a done captain id posts no reply"
  out=$(dr "$T0" list --dispatch-id c2)
  case "$out" in
    DISPATCH\ c2\ *status=sent*) ;;
    *) fail "completing c1 must not change the other captain order: $out" ;;
  esac
  pass "two captain orders stay independent: completing one does not stale the other"
}

test_list_pages_beyond_the_stub_page_size() {
  local out
  new_home pages
  dr "$T0" send --dispatch-id a1 --task t-a --target worker --worker cursor --model default >/dev/null
  dr "$T0" send --dispatch-id b1 --task t-b --target worker --worker cursor --model default >/dev/null
  dr "$T0" send --dispatch-id c1 --task t-c --target worker --worker cursor --model default >/dev/null
  out=$(dr "$T0" list)
  case "$out" in
    *"DISPATCH a1 "*) ;;
    *) fail "list dropped the oldest page: $out" ;;
  esac
  case "$out" in
    *"DISPATCH b1 "*) ;;
    *) fail "list dropped a middle record: $out" ;;
  esac
  case "$out" in
    *"DISPATCH c1 "*) ;;
    *) fail "list dropped the newest record: $out" ;;
  esac
  out=$(dr "$T0" check)
  case "$out" in
    *"LIVE a1 "*) ;;
    *) fail "check dropped a live record on an older page: $out" ;;
  esac
  pass "list and check page older threads when the board page size is 2"
}

test_two_homes_do_not_share_replay_or_supersede() {
  local home_a store out
  new_home home-a "$ORIGIN_A"
  home_a=$TEST_HOME
  store=$STORE
  dr "$T0" send --dispatch-id same-task --task t-ship --target worker --worker cursor --model default >/dev/null \
    || fail "home A send failed"
  dr "$T0" send --dispatch-id same-order --task captain --target captain >/dev/null \
    || fail "home A order send failed"
  TEST_HOME="$TMP_ROOT/home-b"
  mkdir -p "$TEST_HOME/config" "$TEST_HOME/state" "$TEST_HOME/data"
  write_origin "$TEST_HOME" "$ORIGIN_B"
  printf 'url=http://127.0.0.1:9/api/board\nprofile=tester\n' > "$TEST_HOME/config/board"
  chmod 600 "$TEST_HOME/config/board"
  STORE=$store
  out=$(dr "$T0" send --dispatch-id same-task --task t-ship --target worker --worker cursor --model default) \
    || fail "home B send of the same task id failed"
  assert_equals "sent same-task" "$out" "another home's same task id is a new record, not a replay or supersede"
  out=$(dr "$T0" send --dispatch-id same-order --task captain --target captain) \
    || fail "home B send of the same order id failed"
  assert_equals "sent same-order" "$out" "another home's same order id is a new record"
  TEST_HOME=$home_a
  STORE=$store
  out=$(dr "$T0" list)
  case "$out" in
    *"origin=$ORIGIN_A"*"origin=$ORIGIN_B"*) fail "home A list leaked home B records: $out" ;;
  esac
  case "$out" in
    *"DISPATCH same-task origin=$ORIGIN_A "*"status=sent"*) ;;
    *) fail "home A still has its own live worker: $out" ;;
  esac
  TEST_HOME="$TMP_ROOT/home-b"
  out=$(dr "$T0" list)
  case "$out" in
    *"origin=$ORIGIN_A"*) fail "home B list leaked home A records: $out" ;;
  esac
  case "$out" in
    *"DISPATCH same-task origin=$ORIGIN_B "*"status=sent"*) ;;
    *) fail "home B has its own live worker: $out" ;;
  esac
  assert_equals 4 "$(BOARD_STUB_STORE=$store thread_count)" "two homes wrote four independent threads"
  pass "two homes sending the same task id and order id keep independent records"
}

test_hello_root_is_skipped_unless_its_label_matches() {
  local out rc
  new_home hello
  dr "$T0" send --dispatch-id s1 --task t-ship --target worker --worker cursor --model default >/dev/null
  BOARD_STUB_STORE=$STORE inject_thread 'hello' '' >/dev/null
  out=$(dr "$T0" list 2>&1)
  case "$out" in
    *'warn: skipped malformed dispatch record on thread '*) fail "an unlabeled hello root must not warn: $out" ;;
  esac
  case "$out" in
    *"DISPATCH s1 "*) ;;
    *) fail "a hello root must not hide the good record: $out" ;;
  esac
  BOARD_STUB_STORE=$STORE inject_thread 'hello' "origin=$ORIGIN_B,live=1" >/dev/null
  out=$(dr "$T0" check 2>&1)
  case "$out" in
    *'warn: skipped malformed dispatch record on thread '*) fail "another home's hello root must not warn: $out" ;;
  esac
  BOARD_STUB_STORE=$STORE inject_thread 'hello' "origin=$ORIGIN_A,live=1" >/dev/null
  out=$(dr "$T0" check 2>&1)
  case "$out" in
    *'warn: skipped malformed dispatch record on thread '*) ;;
    *) fail "check warns for this home's malformed root: $out" ;;
  esac
  BOARD_STUB_STORE=$STORE inject_thread 'hello' "origin=$ORIGIN_A,dispatch_id=s-bad" >/dev/null
  out=$(dr "$T0" show s-bad 2>&1); rc=$?
  assert_equals 1 "$rc" "a labeled hello root for the dispatch being read fails closed"
  case "$out" in
    *'malformed dispatch record'*) ;;
    *) fail "the labeled hello root is named: $out" ;;
  esac
  pass "a hello root is silent unless it carries this home's origin, and fails closed when its label matches"
}

test_sanitize_strips_esc_and_rejects_equals_spoof() {
  local out rc
  new_home sanitize
  dr "$T0" send --dispatch-id s1 --task t-ship --target worker --worker cursor --model default >/dev/null \
    || fail "send of a clean record failed"
  out=$(dr "$T0" send --dispatch-id s2 --task t-ship --target worker --worker 'status=done' --model default 2>&1); rc=$?
  assert_equals 2 "$rc" "worker containing = is usage-refused"
  python3 - "$STORE" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p))
for msg in d["messages"].values():
    if "dispatch_id=s1" in msg["text"]:
        msg["text"] = msg["text"].replace("worker=cursor", "worker=\x1bcursor")
json.dump(d, open(p, "w"))
PY
  out=$(dr "$T0" show s1)
  case "$out" in
    *$'\033'*) fail "ESC survived sanitization: $out" ;;
  esac
  assert_equals "cursor" "$(show_field s1 worker)" "ESC in worker is stripped on read"
  python3 - "$STORE" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p))
mid = str(d["next_id"]); d["next_id"] += 1
body = """fm-dispatch v1
origin=11111111-1111-4111-8111-111111111111
dispatch_id=spoof
task_id=t-ship
target=worker
worker=status=done
model=default
account=-
status=sent
artifact=-
artifact_at=-
tested_sha=-
check_result=-
evidence=-
outcome=-
related=-
"""
d["messages"][mid] = {"id": mid, "text": body, "revision": 1, "channel": "fm/dispatch", "replies": [], "labels": {"origin": "11111111-1111-4111-8111-111111111111"}}
json.dump(d, open(p, "w"))
PY
  out=$(dr "$T0" list 2>&1)
  case "$out" in
    *'warn: skipped malformed dispatch record on thread '*) ;;
    *) fail "worker=status=done must not parse as a record: $out" ;;
  esac
  case "$out" in
    *"DISPATCH spoof "*) fail "the spoofed worker value was accepted: $out" ;;
  esac
  pass "ESC is stripped on read and status=done in a token field is rejected"
}

test_revision_conflict_on_supersede_ack_and_settle() {
  local out rc
  new_home rev
  dr "$T0" send --dispatch-id s1 --task t-ship --target worker --worker cursor --model default >/dev/null
  out=$(BOARD_STUB_REV_CONFLICT=1 dr $((T0 + 1)) send --dispatch-id s2 --task t-ship --target worker --worker cursor --model default 2>"$TEST_HOME/partial.err") \
    || fail "a supersede post must still succeed when the old edit conflicts"
  assert_equals "partial sent s2 superseded-failed s1" "$out" "supersede reports a partial result"
  grep -Fxq 'partial sent s2 superseded-failed s1' "$TEST_HOME/partial.err" \
    || fail "partial sent must also go to stderr: $(cat "$TEST_HOME/partial.err")"
  out=$(dr "$T0" list)
  case "$out" in
    *"DISPATCH s1 "*"status=sent"*"DISPATCH s2 "*"status=sent"*|*"DISPATCH s2 "*"status=sent"*"DISPATCH s1 "*"status=sent"*) ;;
    *) fail "both records stay sent after a failed supersede edit: $out" ;;
  esac
  new_home rev-ack
  dr "$T0" send --dispatch-id s1 --task t-ship --target worker --worker cursor --model default >/dev/null
  out=$(BOARD_STUB_REV_CONFLICT=1 dr $((T0 + 1)) ack --dispatch-id s1 2>&1); rc=$?
  assert_equals 1 "$rc" "ack revision conflict exits 1"
  case "$out" in *'board edit failed'*|*'revision conflict'*) ;; *) fail "ack names the edit failure: $out" ;; esac
  new_home rev-settle
  dr "$T0" send --dispatch-id s1 --task t-ship --target worker --worker cursor --model default >/dev/null
  out=$(BOARD_STUB_REV_CONFLICT=1 dr $((T0 + 1)) complete --dispatch-id s1 --outcome landed 2>&1); rc=$?
  assert_equals 1 "$rc" "settle revision conflict exits 1"
  case "$out" in *'board edit failed'*|*'revision conflict'*) ;; *) fail "settle names the edit failure: $out" ;; esac
  pass "revision_conflict on supersede is partial; ack and settle fail closed"
}

test_hanging_board_times_out_without_failing_an_order() {
  local home out rc start now
  new_home hang
  start=$(date +%s)
  out=$(FM_DISPATCH_BOARD_TIMEOUT=1 BOARD_STUB_HANG=1 dr "$T0" send --dispatch-id s1 --task t-ship --target worker --worker cursor --model default 2>&1); rc=$?
  now=$(date +%s)
  assert_equals 124 "$rc" "a hanging board send exits 124"
  case "$out" in *'timed out'*) ;; *) fail "timeout is reported: $out" ;; esac
  [ $((now - start)) -lt 8 ] || fail "the hang was not bounded ($((now - start))s)"
  home=$TEST_HOME
  start=$(date +%s)
  out=$(env -u FM_ORDER_NUDGE_CMD FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    FM_BOARD_CLI="$STUB" BOARD_STUB_STORE="$STORE" BOARD_STUB_PAGE=2 \
    BOARD_STUB_HANG=1 FM_DISPATCH_BOARD_TIMEOUT=1 \
    bash "$ORDER_BIN" send --from bot "nightly: publish the report" 2>&1)
  now=$(date +%s)
  case "$out" in *'queued '*) ;; *) fail "a hanging board must not fail the order: $out" ;; esac
  case "$out" in *'timed out'*) ;; *) fail "order reports the board timeout: $out" ;; esac
  [ $((now - start)) -lt 8 ] || fail "order send was not bounded ($((now - start))s)"
  pass "a hanging board times out and does not fail the order"
}

test_order_send_writes_a_board_record_when_configured() {
  local home out id
  new_home order-hook
  home=$TEST_HOME
  out=$(env -u FM_ORDER_NUDGE_CMD FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    FM_BOARD_CLI="$STUB" BOARD_STUB_STORE="$STORE" BOARD_STUB_PAGE=2 bash "$ORDER_BIN" \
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
  case "$out" in
    *"artifact=-"*) ;;
    *"data/orders/"*) fail "captain artifact is not a home-local path: $out" ;;
    *) fail "captain artifact should be -: $out" ;;
  esac
  out=$(env -u FM_ORDER_NUDGE_CMD FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    FM_BOARD_CLI="$STUB" BOARD_STUB_STORE="$STORE" BOARD_STUB_PAGE=2 bash "$ORDER_BIN" \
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

test_fresh_board_first_send_posts() {
  local out
  new_home fresh-board
  [ ! -f "$STORE" ] || fail "a fresh board must start with no store"
  out=$(dr "$T0" send --dispatch-id s1 --task t-ship --target worker --worker cursor --model default) \
    || fail "first send on a missing channel must post"
  assert_equals "sent s1" "$out" "a fresh board first write prints sent"
  assert_equals 1 "$(BOARD_STUB_STORE=$STORE thread_count)" "the first send created one thread"
  pass "first send on a missing channel posts instead of refusing"
}

test_stderr_notice_does_not_break_json_or_id_parse() {
  local out
  new_home stderr-notice
  out=$(BOARD_STUB_STDERR_NOTICE=1 dr "$T0" send --dispatch-id s1 --task t-ship --target worker --worker cursor --model default 2>/dev/null) \
    || fail "send with a stderr notice must still post"
  assert_equals "sent s1" "$out" "stderr notice is not mixed into the send result"
  out=$(BOARD_STUB_STDERR_NOTICE=1 dr "$T0" show s1 2>/dev/null | head -n 1)
  case "$out" in
    STATE\ s1\ *status=sent*) ;;
    *) fail "show must still parse JSON when the CLI prints a stderr notice: $out" ;;
  esac
  pass "a board CLI notice on stderr does not break JSON or id: parse"
}

test_outcome_is_truncated_to_200_utf8_bytes() {
  local out payload
  new_home utf8-outcome
  dr "$T0" send --dispatch-id s1 --task t-ship --target worker --worker cursor --model default >/dev/null
  payload=$(python3 -c 'import sys; sys.stdout.buffer.write(b"a"*199 + "é".encode("utf-8") + b"z")')
  dr $((T0 + 1)) complete --dispatch-id s1 --outcome "$payload" >/dev/null || fail "complete of a long utf-8 outcome failed"
  out=$(show_field s1 outcome)
  GOT=$out python3 -c 'import os,sys
got=os.environ["GOT"].encode("utf-8")
if len(got)!=199 or got!=b"a"*199:
    sys.stderr.write("outcome bytes=%s value=%r\n"%(len(got), got))
    sys.exit(1)
' || fail "outcome must be 199 ascii bytes, not a split utf-8 sequence"
  pass "board outcome is truncated to 200 bytes on a utf-8 boundary"
}

test_edit_timeout_after_post_is_partial_not_unwritten() {
  local out rc
  new_home hang-edit
  dr "$T0" send --dispatch-id s1 --task t-ship --target worker --worker cursor --model default >/dev/null \
    || fail "first send failed"
  out=$(FM_DISPATCH_BOARD_TIMEOUT=1 BOARD_STUB_HANG_ON=edit \
    dr $((T0 + 1)) send --dispatch-id s2 --task t-ship --target worker --worker cursor --model default 2>&1); rc=$?
  assert_equals 0 "$rc" "an edit timeout after post must not fail the send"
  case "$out" in
    *'was not written'*) fail "a post that landed was reported as not written: $out" ;;
    *'partial sent s2'*) ;;
    *) fail "expected partial sent after edit timeout, got: $out" ;;
  esac
  assert_equals 2 "$(BOARD_STUB_STORE=$STORE thread_count)" "the new thread was posted before the edit timed out"
  out=$(dr "$T0" show s1 | head -n 1)
  case "$out" in
    STATE\ s1\ *status=sent*) ;;
    *) fail "the old record stays sent when supersede edit times out: $out" ;;
  esac
  pass "an edit timeout after post is a partial write, not an unwritten send"
}

test_check_reports_stuck_live_records() {
  local out
  new_home stuck
  dr "$T0" send --dispatch-id s1 --task t-ship --target worker --worker cursor --model default >/dev/null
  out=$(dr "$T0" check)
  case "$out" in
    *STUCK*) fail "a just-sent record must not be stuck: $out" ;;
    LIVE\ s1\ *status=sent*) ;;
    *) fail "check still lists the live record: $out" ;;
  esac
  out=$(dr $((T0 + 7200)) check)
  case "$out" in
    *LIVE\ s1\ *status=sent*) ;;
    *) fail "check keeps LIVE lines for stuck work: $out" ;;
  esac
  case "$out" in
    *STUCK\ s1\ *status=sent*) ;;
    *) fail "check reports STUCK for a live record older than 2h: $out" ;;
  esac
  pass "check keeps LIVE lines and adds STUCK when artifact_at is older than 2h"
}

test_order_finish_of_an_already_done_record_is_a_noop() {
  local home out id
  new_home order-stale
  home=$TEST_HOME
  out=$(env -u FM_ORDER_NUDGE_CMD FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    FM_BOARD_CLI="$STUB" BOARD_STUB_STORE="$STORE" BOARD_STUB_PAGE=2 bash "$ORDER_BIN" \
    send --from bot "stale finish")
  id=$(find "$home/data/orders/pending" -maxdepth 1 -name '*.order' | sed 's#.*/##; s/\.order$//')
  env -u FM_ORDER_NUDGE_CMD FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    FM_BOARD_CLI="$STUB" BOARD_STUB_STORE="$STORE" BOARD_STUB_PAGE=2 \
    bash "$ORDER_BIN" ack "$id" >/dev/null
  TEST_HOME=$home
  dr $((T0 + 1)) complete --dispatch-id "$id" --outcome first >/dev/null
  mkdir -p "$home/data/orders/acked"
  out=$(env -u FM_ORDER_NUDGE_CMD FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    FM_BOARD_CLI="$STUB" BOARD_STUB_STORE="$STORE" BOARD_STUB_PAGE=2 \
    bash "$ORDER_BIN" finish "$id" "done" already-settled 2>&1)
  case "$out" in
    *'stale reply was written'*) fail "a second complete of a done record posted a stale reply: $out" ;;
    *'was not written'*) fail "a second complete of a done record was reported as not written: $out" ;;
  esac
  case "$out" in
    *'done '"$id"*) ;;
    *) fail "order finish still succeeds: $out" ;;
  esac
  assert_equals 0 "$(BOARD_STUB_STORE=$STORE reply_count)" "an already-done complete must not reply"
  pass "order finish of an already-done board record is a no-op"
}

test_complete_three_times_leaves_one_thread_and_no_replies() {
  local out rc
  new_home complete-thrice
  dr "$T0" send --dispatch-id s1 --task t-ship --target worker --worker cursor --model default >/dev/null
  out=$(dr $((T0 + 1)) complete --dispatch-id s1 --outcome landed); rc=$?
  assert_equals 0 "$rc" "first complete exits 0"
  assert_equals "done s1" "$out" "first complete prints done"
  out=$(dr $((T0 + 2)) complete --dispatch-id s1 --outcome landed); rc=$?
  assert_equals 0 "$rc" "second complete of a done record exits 0"
  assert_equals "done s1" "$out" "second complete prints done"
  out=$(dr $((T0 + 3)) complete --dispatch-id s1 --outcome landed); rc=$?
  assert_equals 0 "$rc" "third complete of a done record exits 0"
  assert_equals "done s1" "$out" "third complete prints done"
  assert_equals 1 "$(BOARD_STUB_STORE=$STORE thread_count)" "complete three times leaves one thread"
  assert_equals 0 "$(BOARD_STUB_STORE=$STORE reply_count)" "complete three times posts no replies"
  pass "complete three times leaves one thread and no replies"
}

test_check_of_300_records_finishes_inside_the_budget() {
  local out started elapsed live
  new_home many
  ORIGIN=$ORIGIN python3 - "$STORE" "$ORIGIN_A" "$ISO0" <<'PY'
import json, sys
store, origin, iso = sys.argv[1], sys.argv[2], sys.argv[3]
d = {"next_id": 1, "idem": {}, "messages": {}}
body = (
    "fm-dispatch v1\norigin=%s\ndispatch_id=s%d\ntask_id=t%d\ntarget=worker\n"
    "worker=cursor\nmodel=default\naccount=-\nstatus=sent\nartifact=-\n"
    "artifact_at=%s\ntested_sha=-\ncheck_result=-\nevidence=-\noutcome=-\nrelated=-\n"
)
for i in range(300):
    mid = str(d["next_id"]); d["next_id"] += 1
    d["messages"][mid] = {
        "id": mid,
        "text": body % (origin, i, i, iso),
        "revision": 1,
        "channel": "fm/dispatch",
        "replies": [],
        "labels": {"origin": origin, "dispatch_id": "s%d" % i, "task_id": "t%d" % i, "target": "worker", "live": "1"},
    }
json.dump(d, open(store, "w"))
PY
  BOARD_STUB_PAGE=50
  FM_DISPATCH_PAGE_LIMIT=50
  started=$SECONDS
  out=$(dr "$T0" check)
  elapsed=$((SECONDS - started))
  [ "$elapsed" -lt 10 ] || fail "check of 300 records took ${elapsed}s, over the 15s watcher budget"
  live=$(printf '%s\n' "$out" | grep -c '^LIVE ' || true)
  assert_equals 300 "$live" "check must list every live record: got $live"
  case "$out" in
    *STUCK*) fail "records at T0 must not be stuck: $out" ;;
  esac
  pass "check of 300 seeded records finishes inside the watcher budget"
}

test_new_artifact_is_not_stuck_and_a_silent_worker_is() {
  local out
  new_home artifact-age
  mkdir -p "$TEST_HOME/data/t-ship"
  printf 'brief\n' > "$TEST_HOME/data/t-ship/brief.md"
  fm_touch_epoch "$T0" "$TEST_HOME/data/t-ship/brief.md"
  dr "$T0" send --dispatch-id s1 --task t-ship --target worker --worker cursor --model default \
    --artifact data/t-ship/brief.md >/dev/null
  out=$(dr $((T0 + 10800)) check)
  case "$out" in
    *STUCK\ s1\ *) ;;
    *) fail "a worker silent for 3h must be STUCK: $out" ;;
  esac
  printf 'later\n' > "$TEST_HOME/data/t-ship/out.txt"
  fm_touch_epoch "$((T0 + 10800))" "$TEST_HOME/data/t-ship/out.txt"
  out=$(dr $((T0 + 10800)) check)
  case "$out" in
    *STUCK*) fail "a worker that wrote a new artifact must not be STUCK: $out" ;;
    *LIVE\ s1\ *artifact=data/t-ship/out.txt*) ;;
    *) fail "check must refresh the latest artifact pointer: $out" ;;
  esac
  pass "a new on-disk artifact is not STUCK; a worker silent for 3h is"
}

test_order_send_without_dispatch_record_on_does_not_call_the_board() {
  local home out log
  new_home order-off
  home=$TEST_HOME
  printf 'url=http://127.0.0.1:9/api/board\nprofile=tester\n' > "$home/config/board"
  chmod 600 "$home/config/board"
  log="$home/board.log"
  : > "$log"
  out=$(env -u FM_ORDER_NUDGE_CMD FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    FM_BOARD_CLI="$STUB" BOARD_STUB_STORE="$STORE" BOARD_STUB_LOG="$log" \
    bash "$ORDER_BIN" send --from bot "nightly: publish the report")
  case "$out" in *'queued '*) ;; *) fail "send without dispatch-record=on must still queue: $out" ;; esac
  [ ! -s "$log" ] || fail "absent dispatch-record=on still invoked the board: $(cat "$log")"
  assert_equals 0 "$(BOARD_STUB_STORE=$STORE thread_count)" "absent dispatch-record=on posted nothing"
  pass "an order send with config/board but no dispatch-record=on does not call the board"
}

test_other_no_channel_error_is_a_failed_read() {
  local out rc
  new_home nochannel-other
  out=$(BOARD_STUB_NOCHANNEL=other dr "$T0" list 2>&1); rc=$?
  assert_equals 1 "$rc" "a non-empty-channel error mentioning no channel must fail"
  case "$out" in
    *'board read failed'*|*'no channel cache'*) ;;
    *) fail "the other no-channel error must fail the read: $out" ;;
  esac
  pass "a different error mentioning no channel is a failed read"
}

test_check_of_settled_history_reads_only_live_records() {
  local out started elapsed live reads log
  new_home history
  log="$TEST_HOME/board.log"
  : > "$log"
  ORIGIN=$ORIGIN python3 - "$STORE" "$ORIGIN_A" "$ISO0" <<'PY'
import json, sys
store, origin, iso = sys.argv[1], sys.argv[2], sys.argv[3]
d = {"next_id": 1, "idem": {}, "messages": {}}
done = (
    "fm-dispatch v1\norigin=%s\ndispatch_id=d%d\ntask_id=t%d\ntarget=worker\n"
    "worker=cursor\nmodel=default\naccount=-\nstatus=done\nartifact=-\n"
    "artifact_at=%s\ntested_sha=-\ncheck_result=-\nevidence=-\noutcome=landed\nrelated=-\n"
)
live = (
    "fm-dispatch v1\norigin=%s\ndispatch_id=l%d\ntask_id=live%d\ntarget=worker\n"
    "worker=cursor\nmodel=default\naccount=-\nstatus=sent\nartifact=-\n"
    "artifact_at=%s\ntested_sha=-\ncheck_result=-\nevidence=-\noutcome=-\nrelated=-\n"
)
for i in range(1000):
    mid = str(d["next_id"]); d["next_id"] += 1
    d["messages"][mid] = {
        "id": mid,
        "text": done % (origin, i, i, iso),
        "revision": 1,
        "channel": "fm/dispatch",
        "replies": [],
        "labels": {"origin": origin, "dispatch_id": "d%d" % i, "task_id": "t%d" % i, "target": "worker"},
    }
for i in range(3):
    mid = str(d["next_id"]); d["next_id"] += 1
    d["messages"][mid] = {
        "id": mid,
        "text": live % (origin, i, i, iso),
        "revision": 1,
        "channel": "fm/dispatch",
        "replies": [],
        "labels": {"origin": origin, "dispatch_id": "l%d" % i, "task_id": "live%d" % i, "target": "worker", "live": "1"},
    }
json.dump(d, open(store, "w"))
PY
  BOARD_STUB_PAGE=50
  FM_DISPATCH_PAGE_LIMIT=50
  started=$SECONDS
  out=$(BOARD_STUB_LOG="$log" dr "$T0" check)
  elapsed=$((SECONDS - started))
  [ "$elapsed" -lt 10 ] || fail "check of 1000 settled plus 3 live took ${elapsed}s"
  live=$(printf '%s\n' "$out" | grep -c '^LIVE ' || true)
  assert_equals 3 "$live" "check must list only the live records: got $live"
  case "$out" in
    *LIVE\ l0\ *|*LIVE\ l1\ *|*LIVE\ l2\ *) ;;
    *) fail "check must name the live records: $out" ;;
  esac
  case "$out" in
    *LIVE\ d0\ *|*DISPATCH\ d0\ *) fail "check listed settled history: $out" ;;
  esac
  reads=$(grep -c '^read ' "$log" || true)
  [ "$reads" -ge 1 ] && [ "$reads" -le 2 ] || fail "check issued $reads board reads against 1000 settled records"
  grep -q '^read ' "$log" || fail "check issued no board reads"
  while IFS= read -r line; do
    case "$line" in
      read\ *live=1*) ;;
      read\ *) fail "a check read was not bounded to live records: $line" ;;
    esac
  done < "$log"
  printf 'history-check elapsed=%ss reads=%s live=%s\n' "$elapsed" "$reads" "$live"
  pass "check of 1000 settled plus 3 live records reads only the live set"
}

test_spaced_filename_counts_as_progress_and_failed_refresh_uses_local_mtime() {
  local out
  new_home space-name
  mkdir -p "$TEST_HOME/data/t-ship"
  printf 'brief\n' > "$TEST_HOME/data/t-ship/brief.md"
  fm_touch_epoch "$T0" "$TEST_HOME/data/t-ship/brief.md"
  dr "$T0" send --dispatch-id s1 --task t-ship --target worker --worker cursor --model default \
    --artifact data/t-ship/brief.md >/dev/null
  printf 'later\n' > "$TEST_HOME/data/t-ship/my file.txt"
  fm_touch_epoch "$((T0 + 10800))" "$TEST_HOME/data/t-ship/my file.txt"
  out=$(dr $((T0 + 10800)) check)
  case "$out" in
    *STUCK*) fail "a newest file whose name has a space must count as progress: $out" ;;
    *LIVE\ s1\ *) ;;
    *) fail "check must still list the live record: $out" ;;
  esac
  printf 'later2\n' > "$TEST_HOME/data/t-ship/later.md"
  fm_touch_epoch "$((T0 + 10801))" "$TEST_HOME/data/t-ship/later.md"
  out=$(BOARD_STUB_REV_CONFLICT=1 dr $((T0 + 10801)) check 2>&1)
  case "$out" in
    *STUCK*) fail "a failed refresh must still use the local newest mtime: $out" ;;
  esac
  case "$out" in
    *'artifact refresh edit failed'*) ;;
    *) fail "a failed refresh must be logged: $out" ;;
  esac
  pass "a spaced filename and a failed refresh still count as progress"
}

test_order_finish_parked_outcome_says_parked() {
  local home out id
  new_home order-parked
  home=$TEST_HOME
  out=$(env -u FM_ORDER_NUDGE_CMD FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    FM_BOARD_CLI="$STUB" BOARD_STUB_STORE="$STORE" BOARD_STUB_PAGE=2 bash "$ORDER_BIN" \
    send --from bot "hold the merge")
  id=$(find "$home/data/orders/pending" -maxdepth 1 -name '*.order' | sed 's#.*/##; s/\.order$//')
  env -u FM_ORDER_NUDGE_CMD FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    FM_BOARD_CLI="$STUB" BOARD_STUB_STORE="$STORE" BOARD_STUB_PAGE=2 \
    bash "$ORDER_BIN" ack "$id" >/dev/null
  mkdir -p "$home/data/orders/acked"
  out=$(env -u FM_ORDER_NUDGE_CMD FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    FM_BOARD_CLI="$STUB" BOARD_STUB_STORE="$STORE" BOARD_STUB_PAGE=2 \
    bash "$ORDER_BIN" finish "$id" parked "waiting on the merge")
  case "$out" in
    *'parked '"$id"*) ;;
    *) fail "order finish parked still succeeds: $out" ;;
  esac
  TEST_HOME=$home
  out=$(show_field "$id" outcome)
  case "$out" in
    parked:*) ;;
    *) fail "parked finish must store parked in the board outcome: $out" ;;
  esac
  out=$(show_field "$id" status)
  case "$out" in
    failed) fail "a parked finish must not store status=failed: $out" ;;
    sent|acknowledged) ;;
    *) fail "a parked finish must keep a live status: $out" ;;
  esac
  assert_equals "1" "$(BOARD_STUB_STORE=$STORE live_label "$id")" "a parked finish keeps live=1"
  assert_equals "1" "$(BOARD_STUB_STORE=$STORE parked_label "$id")" "a parked finish stores parked=1"
  pass "a parked order finish stores parked in the board outcome"
}

test_parked_worker_is_not_stuck_and_a_later_send_supersedes_it() {
  local out
  new_home park-worker
  mkdir -p "$TEST_HOME/data/t-ship"
  printf 'brief\n' > "$TEST_HOME/data/t-ship/brief.md"
  fm_touch_epoch "$T0" "$TEST_HOME/data/t-ship/brief.md"
  dr "$T0" send --dispatch-id s1 --task t-ship --target worker --worker cursor --model default \
    --artifact data/t-ship/brief.md >/dev/null
  out=$(dr $((T0 + 1)) park --dispatch-id s1 --outcome "waiting on review")
  assert_equals "parked s1" "$out" "park prints parked <id>"
  assert_equals "sent" "$(show_field s1 status)" "park keeps status sent"
  assert_equals "waiting on review" "$(show_field s1 outcome)" "park stores the outcome"
  assert_equals "1" "$(BOARD_STUB_STORE=$STORE live_label s1)" "park keeps live=1"
  assert_equals "1" "$(BOARD_STUB_STORE=$STORE parked_label s1)" "park stores parked=1"
  out=$(dr $((T0 + 10800)) check)
  case "$out" in
    *STUCK*) fail "a parked record must not be STUCK: $out" ;;
    *LIVE\ s1\ *) ;;
    *) fail "a parked record must stay LIVE: $out" ;;
  esac
  out=$(dr $((T0 + 10801)) send --dispatch-id s2 --task t-ship --target worker \
    --worker cursor --model default --artifact data/t-ship/brief.md)
  case "$out" in
    *'superseded s1'*$'\n'*'sent s2'*|*'sent s2'*$'\n'*'superseded s1'*) ;;
    *) fail "a later send must supersede a parked worker record: $out" ;;
  esac
  assert_equals "superseded" "$(show_field s1 status)" "the parked record is superseded"
  assert_equals "" "$(BOARD_STUB_STORE=$STORE live_label s1)" "supersede drops live on the parked record"
  assert_equals "" "$(BOARD_STUB_STORE=$STORE parked_label s1)" "supersede drops parked on the parked record"
  assert_equals "sent" "$(show_field s2 status)" "the new send is live"
  assert_equals "1" "$(BOARD_STUB_STORE=$STORE live_label s2)" "the new send has live=1"
  pass "a parked worker stays live, is not STUCK, and a later send supersedes it"
}

test_park_keeps_the_parked_label_when_the_outcome_edit_fails() {
  local out rc
  new_home park-edit-fail
  mkdir -p "$TEST_HOME/data/t-ship"
  printf 'brief\n' > "$TEST_HOME/data/t-ship/brief.md"
  fm_touch_epoch "$T0" "$TEST_HOME/data/t-ship/brief.md"
  dr "$T0" send --dispatch-id s1 --task t-ship --target worker --worker cursor --model default \
    --artifact data/t-ship/brief.md >/dev/null
  out=$(BOARD_STUB_FAIL_ON=edit dr $((T0 + 1)) park --dispatch-id s1 --outcome "waiting on review" 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "a failed outcome edit must not report a completed park: $out"
  case "$out" in
    *'parked s1'*) fail "a failed outcome edit must not print parked: $out" ;;
  esac
  assert_equals "1" "$(BOARD_STUB_STORE=$STORE parked_label s1)" "park must set parked=1 before the outcome edit"
  assert_equals "1" "$(BOARD_STUB_STORE=$STORE live_label s1)" "a partial park must keep live=1"
  out=$(dr $((T0 + 10800)) check)
  case "$out" in
    *STUCK*) fail "a park whose outcome edit failed must not be STUCK: $out" ;;
    *LIVE\ s1\ *) ;;
    *) fail "a park whose outcome edit failed must stay LIVE: $out" ;;
  esac
  pass "a failed park outcome edit still leaves parked=1 and is not STUCK"
}

test_drop_timeout_does_not_abort_send_or_remaining_supersedes() {
  local out rc
  new_home drop-hang
  dr "$T0" send --dispatch-id s1 --task t-ship --target worker --worker cursor --model default >/dev/null \
    || fail "first send failed"
  out=$(BOARD_STUB_REV_CONFLICT=1 dr $((T0 + 1)) send --dispatch-id s2 --task t-ship \
    --target worker --worker cursor --model default) \
    || fail "a conflicting supersede must still post the new record"
  assert_equals "partial sent s2 superseded-failed s1" "$out" "both live records stay sent after a failed supersede"
  out=$(FM_DISPATCH_BOARD_TIMEOUT=1 BOARD_STUB_HANG_ON=label \
    dr $((T0 + 2)) send --dispatch-id s3 --task t-ship --target worker --worker cursor --model default 2>&1); rc=$?
  assert_equals 0 "$rc" "a live-label drop timeout must not fail the send"
  case "$out" in
    *'sent s3'*) ;;
    *) fail "a send whose post landed must print sent after a drop timeout: $out" ;;
  esac
  case "$out" in
    *'superseded s1'*) ;;
    *) fail "a drop timeout must not skip remaining supersedes: $out" ;;
  esac
  case "$out" in
    *'superseded s2'*) ;;
    *) fail "both live predecessors must be superseded: $out" ;;
  esac
  assert_equals "superseded" "$(show_field s1 status)" "s1 is superseded after send continues past a drop timeout"
  assert_equals "superseded" "$(show_field s2 status)" "s2 is superseded after send continues past a drop timeout"
  pass "a live-label drop timeout still prints sent and finishes remaining supersedes"
}

test_drop_timeout_does_not_fail_a_completed_settle() {
  local out rc
  new_home drop-hang-complete
  dr "$T0" send --dispatch-id s1 --task t-ship --target worker --worker cursor --model default >/dev/null \
    || fail "send failed"
  out=$(FM_DISPATCH_BOARD_TIMEOUT=1 BOARD_STUB_HANG_ON=label \
    dr $((T0 + 1)) complete --dispatch-id s1 --outcome landed 2>&1); rc=$?
  assert_equals 0 "$rc" "a live-label drop timeout must not fail a completed settle"
  case "$out" in
    *'done s1'*) ;;
    *) fail "complete must print done when the settle edit landed: $out" ;;
  esac
  assert_equals "done" "$(show_field s1 status)" "settle status is done after a drop timeout"
  pass "a live-label drop timeout still reports a completed settle"
}

test_retried_complete_drops_a_leftover_live_label() {
  local out rc
  new_home drop-retry
  dr "$T0" send --dispatch-id s1 --task t-ship --target worker --worker cursor --model default >/dev/null \
    || fail "send failed"
  out=$(BOARD_STUB_FAIL_ON=label dr $((T0 + 1)) complete --dispatch-id s1 --outcome landed 2>&1); rc=$?
  assert_equals 0 "$rc" "a failed live-label drop must not fail a completed settle"
  case "$out" in
    *'done s1'*) ;;
    *) fail "complete must print done when the settle edit landed: $out" ;;
  esac
  assert_equals "done" "$(show_field s1 status)" "settle status is done after a failed drop"
  assert_equals "1" "$(BOARD_STUB_STORE=$STORE live_label s1)" "a failed drop leaves live=1"
  out=$(dr $((T0 + 2)) complete --dispatch-id s1 --outcome landed)
  assert_equals "done s1" "$out" "a retried complete of a done record still prints done"
  assert_equals "" "$(BOARD_STUB_STORE=$STORE live_label s1)" "a retried complete drops a leftover live label"
  pass "a retried complete drops a leftover live label"
}

test_check_drops_live_on_settled_rows() {
  local out
  new_home check-heal
  ORIGIN=$ORIGIN python3 - "$STORE" "$ORIGIN_A" "$ISO0" <<'PY'
import json, sys
store, origin, iso = sys.argv[1], sys.argv[2], sys.argv[3]
d = {"next_id": 1, "idem": {}, "messages": {}}
rows = (
    ("d1", "done", "t-done"),
    ("f1", "failed", "t-fail"),
    ("u1", "superseded", "t-old"),
)
body = (
    "fm-dispatch v1\norigin=%s\ndispatch_id=%s\ntask_id=%s\ntarget=worker\n"
    "worker=cursor\nmodel=default\naccount=-\nstatus=%s\nartifact=-\n"
    "artifact_at=%s\ntested_sha=-\ncheck_result=-\nevidence=-\noutcome=landed\nrelated=-\n"
)
for did, status, task in rows:
    mid = str(d["next_id"]); d["next_id"] += 1
    d["messages"][mid] = {
        "id": mid,
        "text": body % (origin, did, task, status, iso),
        "revision": 1,
        "channel": "fm/dispatch",
        "replies": [],
        "labels": {"origin": origin, "dispatch_id": did, "task_id": task, "target": "worker", "live": "1"},
    }
json.dump(d, open(store, "w"))
PY
  out=$(dr "$T0" check)
  case "$out" in
    *LIVE*) fail "check must not list settled live-labeled rows as LIVE: $out" ;;
  esac
  assert_equals "" "$(BOARD_STUB_STORE=$STORE live_label d1)" "check drops live on a done row"
  assert_equals "" "$(BOARD_STUB_STORE=$STORE live_label f1)" "check drops live on a failed row"
  assert_equals "" "$(BOARD_STUB_STORE=$STORE live_label u1)" "check drops live on a superseded row"
  pass "check drops live on live-labeled done, failed, and superseded rows"
}

test_refresh_does_not_move_artifact_at_backward() {
  local out at
  new_home relaunch-old
  mkdir -p "$TEST_HOME/data/t-ship"
  printf 'brief\n' > "$TEST_HOME/data/t-ship/brief.md"
  dr "$T0" send --dispatch-id s1 --task t-ship --target worker --worker cursor --model default \
    --artifact data/t-ship/brief.md >/dev/null
  fm_touch_epoch "$((T0 - 10800))" "$TEST_HOME/data/t-ship/brief.md"
  out=$(dr $((T0 + 100)) check)
  case "$out" in
    *STUCK*) fail "an older on-disk mtime must not make a fresh send STUCK: $out" ;;
    *LIVE\ s1\ *) ;;
    *) fail "check must still list the live record: $out" ;;
  esac
  at=$(show_field s1 artifact_at)
  assert_equals "$ISO0" "$at" "refresh must not write an older mtime over stored artifact_at"
  pass "refresh does not move artifact_at backward"
}

test_settle_retries_once_on_revision_conflict() {
  local out
  new_home settle-retry
  dr "$T0" send --dispatch-id s1 --task t-ship --target worker --worker cursor --model default >/dev/null \
    || fail "send failed"
  BOARD_STUB_STORE=$STORE python3 -c 'import json, os
p = os.environ["BOARD_STUB_STORE"]
d = json.load(open(p))
for m in d["messages"].values():
    m["revision"] = int(m["revision"]) + 1
json.dump(d, open(p, "w"))
'
  out=$(dr $((T0 + 1)) complete --dispatch-id s1 --outcome landed)
  assert_equals "done s1" "$out" "settle retries once after a competing refresh revision"
  assert_equals "done" "$(show_field s1 status)" "the retried settle writes done"
  assert_equals "" "$(BOARD_STUB_STORE=$STORE live_label s1)" "the retried settle drops live"
  pass "settle re-reads once on revision_conflict and retries"
}

test_settle_revision_conflict_reread_of_a_non_live_status_is_stale() {
  local out rc
  new_home settle-stale-race
  dr "$T0" send --dispatch-id s1 --task t-ship --target worker --worker cursor --model default >/dev/null \
    || fail "send failed"
  out=$(BOARD_STUB_EDIT_RACE=superseded dr $((T0 + 1)) complete --dispatch-id s1 --outcome landed 2>&1); rc=$?
  assert_equals 3 "$rc" "complete of a record raced to superseded must exit 3"
  case "$out" in
    *'stale s1 live=none'*) ;;
    *) fail "complete after a supersede race must print stale, got: $out" ;;
  esac
  assert_equals 1 "$(BOARD_STUB_STORE=$STORE reply_count)" "the stale complete is a reply"
  new_home settle-fail-done-race
  dr "$T0" send --dispatch-id s1 --task t-ship --target worker --worker cursor --model default >/dev/null \
    || fail "send failed"
  out=$(BOARD_STUB_EDIT_RACE="done" dr $((T0 + 1)) fail --dispatch-id s1 --outcome discarded 2>&1); rc=$?
  assert_equals 3 "$rc" "fail of a record raced to done must exit 3"
  case "$out" in
    *'stale s1 live=none'*) ;;
    *) fail "fail after a done race must print stale, got: $out" ;;
  esac
  pass "a revision_conflict re-read of superseded or done is a stale reply"
}

test_dispatch_id_longer_than_64_is_malformed() {
  local out rc longid body
  new_home long-id-write
  longid=$(python3 -c 'print("a"*65)')
  out=$(dr "$T0" send --dispatch-id "$longid" --task t-ship --target worker --worker cursor --model default 2>&1); rc=$?
  assert_equals 2 "$rc" "a 65-character dispatch id is usage-refused"
  longid=$(python3 -c 'print("a"*64)')
  out=$(dr "$T0" send --dispatch-id "$longid" --task t-ship --target worker --worker cursor --model default) \
    || fail "a 64-character dispatch id must send"
  assert_equals "sent $longid" "$out" "a 64-character id posts"
  new_home long-id-read
  longid=$(python3 -c 'print("b"*65)')
  body=$(
    cat <<EOF
fm-dispatch v1
origin=$ORIGIN_A
dispatch_id=$longid
task_id=t-ship
target=worker
worker=cursor
model=default
account=-
status=sent
artifact=-
artifact_at=$ISO0
tested_sha=-
check_result=-
evidence=-
outcome=-
related=-
EOF
  )
  BOARD_STUB_STORE=$STORE inject_thread "$body" \
    "origin=$ORIGIN_A,dispatch_id=$longid,task_id=t-ship,target=worker,live=1" >/dev/null
  out=$(dr "$T0" check 2>&1)
  case "$out" in
    *STUCK*) fail "a 65-character dispatch_id must not be STUCK: $out" ;;
    *'warn: skipped malformed dispatch record on thread '*) ;;
    *) fail "a 65-character dispatch_id must be malformed: $out" ;;
  esac
  case "$out" in
    *"$longid"*) fail "check must not reprint the long dispatch_id: $out" ;;
  esac
  pass "dispatch_id longer than 64 characters is malformed"
}

test_dispatch_stale_hours_moves_the_stuck_threshold() {
  local out
  new_home stale-hours-tight
  printf 'url=http://127.0.0.1:9/api/board\nprofile=tester\ndispatch-record=on\ndispatch-stale-hours=1\n' \
    > "$TEST_HOME/config/board"
  chmod 600 "$TEST_HOME/config/board"
  mkdir -p "$TEST_HOME/data/t-ship"
  printf 'brief\n' > "$TEST_HOME/data/t-ship/brief.md"
  fm_touch_epoch "$T0" "$TEST_HOME/data/t-ship/brief.md"
  dr "$T0" send --dispatch-id s1 --task t-ship --target worker --worker cursor --model default \
    --artifact data/t-ship/brief.md >/dev/null
  out=$(dr $((T0 + 3601)) check)
  case "$out" in
    *STUCK\ s1\ *) ;;
    *) fail "dispatch-stale-hours=1 must STUCK after 1h: $out" ;;
  esac
  new_home stale-hours-wide
  printf 'url=http://127.0.0.1:9/api/board\nprofile=tester\ndispatch-record=on\ndispatch-stale-hours=4\n' \
    > "$TEST_HOME/config/board"
  chmod 600 "$TEST_HOME/config/board"
  mkdir -p "$TEST_HOME/data/t-ship"
  printf 'brief\n' > "$TEST_HOME/data/t-ship/brief.md"
  fm_touch_epoch "$T0" "$TEST_HOME/data/t-ship/brief.md"
  dr "$T0" send --dispatch-id s1 --task t-ship --target worker --worker cursor --model default \
    --artifact data/t-ship/brief.md >/dev/null
  out=$(dr $((T0 + 10800)) check)
  case "$out" in
    *STUCK*) fail "dispatch-stale-hours=4 must not STUCK at 3h: $out" ;;
    *LIVE\ s1\ *) ;;
    *) fail "check must still list the live record: $out" ;;
  esac
  pass "dispatch-stale-hours moves the STUCK threshold"
}

test_dispatch_stale_hours_zero_and_non_numeric_are_refused() {
  local out rc
  new_home stale-zero
  printf 'url=http://127.0.0.1:9/api/board\nprofile=tester\ndispatch-record=on\ndispatch-stale-hours=0\n' \
    > "$TEST_HOME/config/board"
  chmod 600 "$TEST_HOME/config/board"
  out=$(dr "$T0" list 2>&1); rc=$?
  assert_equals 1 "$rc" "dispatch-stale-hours=0 must refuse"
  case "$out" in
    *'positive integer'*) ;;
    *) fail "zero hours must name the positive-integer rule: $out" ;;
  esac
  new_home stale-abc
  printf 'url=http://127.0.0.1:9/api/board\nprofile=tester\ndispatch-record=on\ndispatch-stale-hours=abc\n' \
    > "$TEST_HOME/config/board"
  chmod 600 "$TEST_HOME/config/board"
  out=$(dr "$T0" list 2>&1); rc=$?
  assert_equals 1 "$rc" "non-numeric dispatch-stale-hours must refuse"
  case "$out" in
    *'positive integer'*) ;;
    *) fail "non-numeric hours must name the positive-integer rule: $out" ;;
  esac
  new_home stale-08
  printf 'url=http://127.0.0.1:9/api/board\nprofile=tester\ndispatch-record=on\ndispatch-stale-hours=08\n' \
    > "$TEST_HOME/config/board"
  chmod 600 "$TEST_HOME/config/board"
  out=$(dr "$T0" list 2>&1); rc=$?
  assert_equals 1 "$rc" "dispatch-stale-hours=08 must refuse"
  case "$out" in
    *'positive integer'*) ;;
    *) fail "leading-zero hours must name the positive-integer rule: $out" ;;
  esac
  new_home stale-00
  printf 'url=http://127.0.0.1:9/api/board\nprofile=tester\ndispatch-record=on\ndispatch-stale-hours=00\n' \
    > "$TEST_HOME/config/board"
  chmod 600 "$TEST_HOME/config/board"
  out=$(dr "$T0" list 2>&1); rc=$?
  assert_equals 1 "$rc" "dispatch-stale-hours=00 must refuse"
  case "$out" in
    *'positive integer'*) ;;
    *) fail "00 hours must name the positive-integer rule: $out" ;;
  esac
  new_home stale-7digits
  printf 'url=http://127.0.0.1:9/api/board\nprofile=tester\ndispatch-record=on\ndispatch-stale-hours=1000000\n' \
    > "$TEST_HOME/config/board"
  chmod 600 "$TEST_HOME/config/board"
  out=$(dr "$T0" list 2>&1); rc=$?
  assert_equals 1 "$rc" "dispatch-stale-hours=1000000 must refuse"
  case "$out" in
    *'positive integer'*) ;;
    *) fail "7-digit hours must name the positive-integer rule: $out" ;;
  esac
  pass "dispatch-stale-hours of 0, 00, 08, or a non-numeric value is refused"
}

test_list_stops_when_the_board_repeats_older() {
  local out started elapsed reads log
  new_home sticky-older
  log="$TEST_HOME/board.log"
  : > "$log"
  dr "$T0" send --dispatch-id s1 --task t-ship --target worker --worker cursor --model default >/dev/null
  started=$SECONDS
  out=$(BOARD_STUB_LOG="$log" BOARD_STUB_STICKY_OLDER=1.0 BOARD_STUB_PAGE=1 \
    FM_DISPATCH_PAGE_LIMIT=1 dr "$T0" list)
  elapsed=$((SECONDS - started))
  [ "$elapsed" -lt 5 ] || fail "a repeated older cursor looped for ${elapsed}s"
  reads=$(grep -c '^read ' "$log" || true)
  [ "$reads" -ge 1 ] && [ "$reads" -le 3 ] || fail "list issued $reads reads against a sticky older cursor"
  case "$out" in
    *DISPATCH\ s1\ *) ;;
    *) fail "list must still print the record: $out" ;;
  esac
  new_home cycle-older
  log="$TEST_HOME/board.log"
  : > "$log"
  dr "$T0" send --dispatch-id s1 --task t-ship --target worker --worker cursor --model default >/dev/null
  started=$SECONDS
  out=$(BOARD_STUB_LOG="$log" BOARD_STUB_CYCLE_OLDER=1.0,2.0 BOARD_STUB_PAGE=1 \
    FM_DISPATCH_PAGE_LIMIT=1 dr "$T0" list)
  elapsed=$((SECONDS - started))
  [ "$elapsed" -lt 5 ] || fail "an A/B older-cursor cycle looped for ${elapsed}s"
  reads=$(grep -c '^read ' "$log" || true)
  [ "$reads" -ge 2 ] && [ "$reads" -le 4 ] || fail "list issued $reads reads against an A/B older cycle"
  case "$out" in
    *DISPATCH\ s1\ *) ;;
    *) fail "list must still print the record after an A/B cycle: $out" ;;
  esac
  pass "list stops when the board repeats any previously seen older cursor"
}

test_receipt_fields_are_truncated_to_200_utf8_bytes() {
  local payload out
  new_home utf8-receipts
  dr "$T0" send --dispatch-id s1 --task t-ship --target worker --worker cursor --model default >/dev/null
  payload=$(python3 -c 'print("a"*201)')
  dr $((T0 + 1)) complete --dispatch-id s1 --outcome ok --tested-sha "$payload" \
    --check-result "$payload" --evidence "$payload" >/dev/null \
    || fail "complete with long receipts failed"
  out=$(show_field s1 tested_sha)
  [ "${#out}" -eq 200 ] || fail "tested_sha must be 200 bytes, got ${#out}: $out"
  out=$(show_field s1 check_result)
  [ "${#out}" -eq 200 ] || fail "check_result must be 200 bytes, got ${#out}: $out"
  out=$(show_field s1 evidence)
  [ "${#out}" -eq 200 ] || fail "evidence must be 200 bytes, got ${#out}: $out"
  dr $((T0 + 2)) send --dispatch-id s2 --task t-ship --target worker --worker cursor --model default >/dev/null \
    || fail "second send failed"
  payload=$(python3 -c 'import sys; sys.stdout.buffer.write(b"a"*199 + "é".encode("utf-8") + b"z")')
  dr $((T0 + 3)) complete --dispatch-id s2 --outcome ok --tested-sha "$payload" \
    --check-result "$payload" --evidence "$payload" >/dev/null \
    || fail "complete with multibyte receipts failed"
  out=$(show_field s2 tested_sha)
  GOT=$out python3 -c 'import os,sys
got=os.environ["GOT"].encode("utf-8")
if len(got)!=199 or got!=b"a"*199:
    sys.stderr.write("tested_sha bytes=%s value=%r\n"%(len(got), got))
    sys.exit(1)
' || fail "tested_sha must stop before a split utf-8 sequence"
  pass "tested_sha, check_result, and evidence are truncated to 200 bytes"
}

test_forged_origin_label_cannot_inject_a_row() {
  local out rc longid
  new_home forged-origin
  dr "$T0" send --dispatch-id s1 --task t-ship --target worker --worker cursor --model default >/dev/null \
    || fail "send of the real record failed"
  longid=$(python3 -c 'print("f"*65)')
  ORIGIN=$ORIGIN_A LONGID=$longid ISO=$ISO0 python3 - "$STORE" <<'PY'
import json, os, sys
store, origin, longid, iso = sys.argv[1], os.environ["ORIGIN"], os.environ["LONGID"], os.environ["ISO"]
d = json.load(open(store))
us = "\x1f"
ol = (
    origin + "\nOK" + us + "99" + us + "1" + us + origin + us + origin + us + longid
    + us + "t-ship" + us + "worker" + us + "cursor" + us + "default" + us + "-"
    + us + "sent" + us + "-" + us + iso + us + "-" + us + "-" + us + "-" + us + "-" + us + "-"
)
mid = str(d["next_id"]); d["next_id"] += 1
d["messages"][mid] = {
    "id": mid,
    "text": "hello",
    "revision": 1,
    "channel": "fm/dispatch",
    "replies": [],
    "labels": {"origin": ol, "live": "1"},
}
json.dump(d, open(store, "w"))
PY
  out=$(dr "$T0" check 2>&1); rc=$?
  assert_equals 0 "$rc" "a forged labels.origin must not fail the check"
  case "$out" in
    *"$longid"*) fail "a forged labels.origin leaked a long dispatch_id: $out" ;;
  esac
  case "$out" in
    *LIVE\ s1\ *) ;;
    *) fail "the real live record must still list: $out" ;;
  esac
  pass "a newline in labels.origin cannot inject a dispatch row"
}

test_hostile_parked_label_cannot_abort_or_inject() {
  local out rc
  new_home hostile-parked
  dr "$T0" send --dispatch-id s1 --task t-ship --target worker --worker cursor --model default >/dev/null \
    || fail "send of the real record failed"
  ORIGIN=$ORIGIN_A ISO=$ISO0 python3 - "$STORE" <<'PY'
import json, os, sys
store, origin, iso = sys.argv[1], os.environ["ORIGIN"], os.environ["ISO"]
d = json.load(open(store))
us = "\x1f"
def body(did):
    return """fm-dispatch v1
origin=%s
dispatch_id=%s
task_id=t-ship
target=worker
worker=cursor
model=default
account=-
status=sent
artifact=-
artifact_at=%s
tested_sha=-
check_result=-
evidence=-
outcome=-
related=-
""" % (origin, did, iso)
mid = str(d["next_id"]); d["next_id"] += 1
d["messages"][mid] = {
    "id": mid,
    "text": body("h-ingest"),
    "revision": 1,
    "channel": "fm/dispatch",
    "replies": [],
    "labels": {"origin": origin, "live": "1", "parked": "1\nINGEST_BAD"},
}
forged = (
    "1\nOK" + us + "99" + us + "1" + us + origin + us + origin + us + "forgedpark"
    + us + "t-ship" + us + "worker" + us + "cursor" + us + "default" + us + "-"
    + us + "sent" + us + "-" + us + iso + us + "-" + us + "-" + us + "-" + us + "-"
    + us + "-" + us + "1"
)
mid = str(d["next_id"]); d["next_id"] += 1
d["messages"][mid] = {
    "id": mid,
    "text": body("h-us"),
    "revision": 1,
    "channel": "fm/dispatch",
    "replies": [],
    "labels": {"origin": origin, "live": "1", "parked": forged},
}
json.dump(d, open(store, "w"))
PY
  out=$(dr "$T0" check 2>&1); rc=$?
  assert_equals 0 "$rc" "a hostile parked label must not abort check: $out"
  case "$out" in
    *forgedpark*) fail "a US-injected parked label leaked a forged dispatch: $out" ;;
  esac
  case "$out" in
    *LIVE\ s1\ *) ;;
    *) fail "the real live record must still list after a hostile parked label: $out" ;;
  esac
  out=$(dr "$T0" list 2>&1); rc=$?
  assert_equals 0 "$rc" "a hostile parked label must not abort list: $out"
  case "$out" in
    *forgedpark*) fail "a US-injected parked label leaked a forged list row: $out" ;;
  esac
  case "$out" in
    *DISPATCH\ s1\ *) ;;
    *) fail "the real record must still list after a hostile parked label: $out" ;;
  esac
  pass "a hostile parked label does not abort check or list or inject a forged record"
}

test_newline_or_long_revision_cannot_inject_a_row() {
  local out rc
  new_home forged-revision
  dr "$T0" send --dispatch-id s1 --task t-ship --target worker --worker cursor --model default >/dev/null \
    || fail "send of the real record failed"
  ORIGIN=$ORIGIN_A ISO=$ISO0 python3 - "$STORE" <<'PY'
import json, os, sys
store, origin, iso = sys.argv[1], os.environ["ORIGIN"], os.environ["ISO"]
d = json.load(open(store))
us = "\x1f"
body = """fm-dispatch v1
origin=%s
dispatch_id=forged19
task_id=t-ship
target=worker
worker=cursor
model=default
account=-
status=sent
artifact=-
artifact_at=%s
tested_sha=-
check_result=-
evidence=-
outcome=-
related=-
""" % (origin, iso)
mid = str(d["next_id"]); d["next_id"] += 1
d["messages"][mid] = {
    "id": mid,
    "text": body,
    "revision": "1234567890123456789",
    "channel": "fm/dispatch",
    "replies": [],
    "labels": {"origin": origin, "live": "1"},
}
rev = (
    "1\nOK" + us + "99" + us + "1" + us + origin + us + origin + us + "forgednl"
    + us + "t-ship" + us + "worker" + us + "cursor" + us + "default" + us + "-"
    + us + "sent" + us + "-" + us + iso + us + "-" + us + "-" + us + "-" + us + "-" + us + "-"
)
mid = str(d["next_id"]); d["next_id"] += 1
d["messages"][mid] = {
    "id": mid,
    "text": "hello",
    "revision": rev,
    "channel": "fm/dispatch",
    "replies": [],
    "labels": {"origin": origin, "live": "1"},
}
json.dump(d, open(store, "w"))
PY
  out=$(dr "$T0" check 2>&1); rc=$?
  assert_equals 0 "$rc" "a forged revision must not fail the check"
  case "$out" in
    *forged19*|*forgednl*) fail "a bad revision leaked a forged dispatch_id: $out" ;;
  esac
  case "$out" in
    *LIVE\ s1\ *) ;;
    *) fail "the real live record must still list: $out" ;;
  esac
  pass "a 19-digit or newline revision cannot inject a dispatch row"
}

test_dot_task_id_does_not_walk_the_home() {
  local out rc
  new_home dot-task
  dr "$T0" send --dispatch-id s1 --task t-ship --target worker --worker cursor --model default >/dev/null \
    || fail "send of the real record failed"
  printf 'canary-home-file\n' > "$TEST_HOME/canary-home-file"
  ORIGIN=$ORIGIN_A ISO=$ISO0 python3 - "$STORE" <<'PY'
import json, os, sys
store, origin, iso = sys.argv[1], os.environ["ORIGIN"], os.environ["ISO"]
d = json.load(open(store))
body = """fm-dispatch v1
origin=%s
dispatch_id=dottask
task_id=..
target=worker
worker=cursor
model=default
account=-
status=sent
artifact=-
artifact_at=%s
tested_sha=-
check_result=-
evidence=-
outcome=-
related=-
""" % (origin, iso)
mid = str(d["next_id"]); d["next_id"] += 1
d["messages"][mid] = {
    "id": mid,
    "text": body,
    "revision": 1,
    "channel": "fm/dispatch",
    "replies": [],
    "labels": {"origin": origin, "task_id": "..", "live": "1"},
}
json.dump(d, open(store, "w"))
PY
  out=$(dr "$T0" check 2>&1); rc=$?
  assert_equals 0 "$rc" "a .. task_id must not fail the check"
  case "$out" in
    *canary-home-file*) fail "a .. task_id walked the home: $out" ;;
    *LIVE\ dottask\ *) fail "a .. task_id was treated as live: $out" ;;
  esac
  case "$out" in
    *LIVE\ s1\ *) ;;
    *) fail "the real live record must still list: $out" ;;
  esac
  dr "$T0" send --dispatch-id s2 --task .. --target worker --worker cursor --model default >/dev/null 2>&1
  assert_equals 2 "$?" "send must refuse task_id .."
  pass "a .. task_id does not walk the home"
}

test_evidence_with_space_does_not_clear_artifact() {
  local out payload
  new_home evidence-space
  dr "$T0" send --dispatch-id s1 --task t-ship --target worker --worker cursor --model default \
    --artifact data/t-ship/brief.md >/dev/null \
    || fail "send failed"
  dr $((T0 + 1)) complete --dispatch-id s1 --outcome ok --evidence "proof with space" >/dev/null \
    || fail "complete with spaced evidence failed"
  assert_equals "data/t-ship/brief.md" "$(show_field s1 artifact)" \
    "spaced evidence must not replace the stored artifact with -"
  assert_equals "proof with space" "$(show_field s1 evidence)" \
    "spaced evidence must still be stored"
  dr $((T0 + 2)) send --dispatch-id s2 --task t-other --target worker --worker cursor --model default \
    --artifact data/t-other/brief.md >/dev/null \
    || fail "second send failed"
  payload=$(python3 -c 'print("a"*201)')
  dr $((T0 + 3)) complete --dispatch-id s2 --outcome ok --evidence "$payload" >/dev/null \
    || fail "complete with long evidence failed"
  assert_equals "data/t-other/brief.md" "$(show_field s2 artifact)" \
    "evidence over 200 bytes must not replace the stored artifact"
  out=$(show_field s2 evidence)
  [ "${#out}" -eq 200 ] || fail "long evidence must still truncate to 200 bytes, got ${#out}"
  pass "evidence with space does not clear the artifact pointer"
}

test_control_characters_do_not_make_a_record_unreadable() {
  local out rc ev
  new_home ctrl-chars
  dr "$T0" send --dispatch-id s1 --task t1 --target worker --worker cursor --model default \
    --artifact data/t1/brief.md >/dev/null \
    || fail "send of a readable artifact failed"
  out=$(dr $((T0 + 1)) complete --dispatch-id s1 --outcome ok --evidence $'\x01' 2>&1); rc=$?
  [ "$rc" -eq 0 ] || fail "complete with control-only evidence failed: $out"
  case "$out" in
    done\ s1) ;;
    *) fail "complete with control-only evidence must print done: $out" ;;
  esac
  out=$(dr "$T0" show s1 2>&1); rc=$?
  [ "$rc" -eq 0 ] || fail "show must still work after control-only evidence: $out"
  assert_equals "data/t1/brief.md" "$(show_field s1 artifact)" \
    "control-only evidence must not replace the stored artifact"
  ev=$(show_field s1 evidence)
  [ -z "$ev" ] || [ "$ev" = "-" ] || fail "control-only evidence must store empty or -, got: $ev"
  out=$(dr "$T0" send --dispatch-id s2 --task t2 --target worker --worker cursor --model default \
    --artifact $'\x01' 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "send of a control-only artifact must be refused: $out"
  out=$(dr "$T0" show s2 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "a refused control-only artifact must not leave a showable record: $out"
  pass "control characters do not make a record unreadable"
}

test_narrow_nbsp_filename_does_not_make_a_record_unreadable() {
  local out rc shot
  new_home nnbsp
  mkdir -p "$TEST_HOME/data/t1"
  printf 'brief\n' > "$TEST_HOME/data/t1/brief.md"
  fm_touch_epoch "$T0" "$TEST_HOME/data/t1/brief.md"
  dr "$T0" send --dispatch-id s1 --task t1 --target worker --worker cursor --model default \
    --artifact data/t1/brief.md >/dev/null \
    || fail "send of a readable artifact failed"
  shot=$(python3 -c 'import sys; sys.stdout.buffer.write("Shot\u202f2.png".encode())')
  printf 'shot\n' > "$TEST_HOME/data/t1/$shot"
  fm_touch_epoch "$((T0 + 60))" "$TEST_HOME/data/t1/$shot"
  out=$(dr $((T0 + 60)) check 2>&1); rc=$?
  [ "$rc" -eq 0 ] || fail "check after a U+202F filename failed: $out"
  case "$out" in
    *malformed*) fail "U+202F filename made the record unreadable: $out" ;;
    *LIVE\ s1\ *) ;;
    *) fail "check must still list the live record: $out" ;;
  esac
  out=$(dr "$T0" show s1 2>&1); rc=$?
  [ "$rc" -eq 0 ] || fail "show after a U+202F filename failed: $out"
  out=$(dr $((T0 + 61)) send --dispatch-id s2 --task t1 --target worker --worker cursor --model default \
    --artifact data/t1/brief.md 2>&1); rc=$?
  [ "$rc" -eq 0 ] || fail "second send after a U+202F filename failed: $out"
  case "$out" in
    *sent\ s2*) ;;
    *) fail "second send must still succeed: $out" ;;
  esac
  pass "a U+202F filename under data/<id>/ does not make a record unreadable"
}

test_term_int_hup_on_a_hanging_check_remove_temp_files() {
  local tmpdir pid waited leftover sig n
  command -v perl >/dev/null || fail "perl is required for the temp-file check"
  new_home term-temps
  tmpdir="$TEST_HOME/dr-tmp"
  mkdir -p "$tmpdir"
  for sig in TERM INT HUP; do
    rm -rf "$tmpdir"/fm-dr*
    perl -MPOSIX=setsid -e '
      setsid() >= 0 or exit 1;
      $SIG{INT} = "DEFAULT";
      $SIG{HUP} = "DEFAULT";
      $SIG{TERM} = "DEFAULT";
      exec @ARGV;
    ' \
      env FM_HOME="$TEST_HOME" FM_STATE_OVERRIDE="$TEST_HOME/state" \
      FM_DATA_OVERRIDE="$TEST_HOME/data" \
      FM_BOARD_CLI="$STUB" BOARD_STUB_STORE="$STORE" \
      BOARD_STUB_HANG=1 FM_DISPATCH_BOARD_TIMEOUT=30 \
      TMPDIR="$tmpdir" FM_TEST_SEAM=1 FM_NOW="$T0" \
      bash "$CLI" check >/dev/null 2>&1 &
    pid=$!
    waited=0
    leftover=
    while [ "$waited" -lt 40 ]; do
      leftover=$(find "$tmpdir" -name 'fm-dr-err.*' 2>/dev/null || true)
      [ -n "$leftover" ] && break
      sleep 0.05
      waited=$((waited + 1))
    done
    if [ -z "$leftover" ]; then
      kill -s TERM -- "-$pid" 2>/dev/null || kill -s TERM "$pid" 2>/dev/null || true
      n=0
      while kill -0 "$pid" 2>/dev/null && [ "$n" -lt 40 ]; do
        sleep 0.05
        n=$((n + 1))
      done
      wait "$pid" 2>/dev/null || true
      fail "a hanging check never created fm-dr-err.* before $sig"
    fi
    kill -s "$sig" -- "-$pid" 2>/dev/null || kill -s "$sig" "$pid" 2>/dev/null || true
    n=0
    while kill -0 "$pid" 2>/dev/null && [ "$n" -lt 40 ]; do
      sleep 0.05
      n=$((n + 1))
    done
    if kill -0 "$pid" 2>/dev/null; then
      kill -s KILL -- "-$pid" 2>/dev/null || kill -s KILL "$pid" 2>/dev/null || true
      wait "$pid" 2>/dev/null || true
      fail "a hanging check did not exit on $sig"
    fi
    wait "$pid" 2>/dev/null || true
    leftover=$(find "$tmpdir" -name 'fm-dr*' 2>/dev/null || true)
    [ -z "$leftover" ] || fail "$sig left temp files: $leftover"
  done
  pass "TERM, INT, and HUP on a hanging check remove temp files"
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
  test_list_pages_beyond_the_stub_page_size \
  test_two_homes_do_not_share_replay_or_supersede \
  test_hello_root_is_skipped_unless_its_label_matches \
  test_sanitize_strips_esc_and_rejects_equals_spoof \
  test_revision_conflict_on_supersede_ack_and_settle \
  test_hanging_board_times_out_without_failing_an_order \
  test_order_send_writes_a_board_record_when_configured \
  test_order_send_without_board_is_unchanged \
  test_order_send_without_dispatch_record_on_does_not_call_the_board \
  test_order_finish_of_an_already_done_record_is_a_noop \
  test_complete_three_times_leaves_one_thread_and_no_replies \
  test_check_of_300_records_finishes_inside_the_budget \
  test_new_artifact_is_not_stuck_and_a_silent_worker_is \
  test_fresh_board_first_send_posts \
  test_stderr_notice_does_not_break_json_or_id_parse \
  test_outcome_is_truncated_to_200_utf8_bytes \
  test_edit_timeout_after_post_is_partial_not_unwritten \
  test_check_reports_stuck_live_records \
  test_other_no_channel_error_is_a_failed_read \
  test_check_of_settled_history_reads_only_live_records \
  test_spaced_filename_counts_as_progress_and_failed_refresh_uses_local_mtime \
  test_order_finish_parked_outcome_says_parked \
  test_parked_worker_is_not_stuck_and_a_later_send_supersedes_it \
  test_park_keeps_the_parked_label_when_the_outcome_edit_fails \
  test_drop_timeout_does_not_abort_send_or_remaining_supersedes \
  test_drop_timeout_does_not_fail_a_completed_settle \
  test_retried_complete_drops_a_leftover_live_label \
  test_check_drops_live_on_settled_rows \
  test_refresh_does_not_move_artifact_at_backward \
  test_settle_retries_once_on_revision_conflict \
  test_settle_revision_conflict_reread_of_a_non_live_status_is_stale \
  test_dispatch_id_longer_than_64_is_malformed \
  test_dispatch_stale_hours_moves_the_stuck_threshold \
  test_dispatch_stale_hours_zero_and_non_numeric_are_refused \
  test_list_stops_when_the_board_repeats_older \
  test_receipt_fields_are_truncated_to_200_utf8_bytes \
  test_forged_origin_label_cannot_inject_a_row \
  test_hostile_parked_label_cannot_abort_or_inject \
  test_newline_or_long_revision_cannot_inject_a_row \
  test_dot_task_id_does_not_walk_the_home \
  test_evidence_with_space_does_not_clear_artifact \
  test_control_characters_do_not_make_a_record_unreadable \
  test_narrow_nbsp_filename_does_not_make_a_record_unreadable \
  test_term_int_hup_on_a_hanging_check_remove_temp_files
