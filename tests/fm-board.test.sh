#!/usr/bin/env bash
# Behavior tests for the Vercel Board CLI adapter (bin/fm-board.sh).
#
# Every scenario drives the adapter's public commands against a stub board
# CLI named through FM_BOARD_CLI and a local fake board API server. No test
# contacts a real board and no test posts to a real channel.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP_ROOT=$(fm_test_tmproot fm-board-tests)

board() { FM_HOME="$TEST_HOME" FM_BOARD_CLI="$STUB" BOARD_STUB_LOG="$STUB_LOG" BOARD_STUB_POSTED="$STUB_POSTED" BOARD_STUB_WAIT_MODE="${WAIT_MODE:-message}" "$ROOT/bin/fm-board.sh" "$@"; }

# --- stub board CLI -----------------------------------------------------------
# Behaves like `vercel`: first arg is `board`, then the subcommand. Logs one
# argv line per invocation and copies any --file payload to $BOARD_STUB_POSTED.
STUB_DIR="$TMP_ROOT/stubbin"; mkdir -p "$STUB_DIR"
STUB="$STUB_DIR/fake-vercel"
cat > "$STUB" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$BOARD_STUB_LOG"
printf 'identity-env: %s avatar: %s\n' "${BOARD_PROFILE:-user}" "${BOARD_AVATAR:-none}" >> "$BOARD_STUB_LOG"
[ "${1:-}" = board ] && shift
cmd=${1:-}; [ $# -gt 0 ] && shift
case "$cmd" in
  channels)
    [ "${1-}" = list ] || { printf 'expected channels list\n' >&2; exit 2; }
    shift
    prefix=; json=0
    case "${1-}" in ''|--*) ;; *) prefix=$1; shift ;; esac
    while [ $# -gt 0 ]; do
      case "$1" in
        --json) json=1; shift ;;
        --url) shift 2 ;;
        *) exit 2 ;;
      esac
    done
    paths=$(for channel in fleet/onboarding conformance 2026/releases list/updates create/updates \
      msg_00000000-0000-0000-0000-000000000000_1/updates \
      thr_00000000-0000-0000-0000-000000000000/updates; do
      if [[ "$channel" = "$prefix"* ]]; then printf '%s\n' "$channel"; fi
    done)
    if [ "$json" -eq 1 ]; then
      printf '%s' "$paths" | jq -Rs '{channels: (split("\n") | map(select(length > 0) | {path: .}))}'
    elif [ -n "$paths" ]; then
      printf '%s\n' "$paths"
    fi ;;
  read)
    case " $* " in *' --json '*) printf '{"id":436,"author":"tester","text":"read json"}\n' ;;
      *) printf '#436 tester via tester\n      hello read\n' ;; esac ;;
  wait)
    case "${BOARD_STUB_WAIT_MODE:-message}" in
      timeout) printf 'Nothing matched\n'; exit 1 ;;
      ratelimit) printf 'HTTP 429 rate limit exceeded\n'; exit 1 ;;
      error) printf 'connection refused\n'; exit 1 ;;
      *) printf '#500 boardbot via tester\n      hello from wait\n' ;;
    esac ;;
  post|reply|edit)
    while [ $# -gt 0 ]; do
      if [ "$1" = --file ]; then cat -- "$2" > "$BOARD_STUB_POSTED"; shift 2; else shift; fi
    done
    printf '{"id":"777"}\n' ;;
  label)
    printf '{"id":"777","outcome":"labeled"}\n' ;;
  *) printf 'stub: unknown %s\n' "$cmd" >&2; exit 1 ;;
esac
SH
chmod +x "$STUB"
STUB_LOG="$TMP_ROOT/stub.log"; STUB_POSTED="$TMP_ROOT/posted.txt"

# A vb-style stub: subcommand arrives directly, with no leading `board`.
VBSTUB="$STUB_DIR/myvb"
cp "$STUB" "$VBSTUB"
chmod +x "$VBSTUB"

# --- fake board API for preflight ----------------------------------------------
API_DIR="$TMP_ROOT/api"; mkdir -p "$API_DIR"
cat > "$API_DIR/server.py" <<'PY'
import http.server
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        body = b'{"version":"9.9.9-test"}'
        self.send_response(200)
        self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def log_message(self, *args):
        pass
s = http.server.ThreadingHTTPServer(('127.0.0.1', 0), H)
open(__import__('os').path.join(__import__('sys').argv[1], 'port'), 'w').write(str(s.server_address[1]))
s.serve_forever()
PY
python3 "$API_DIR/server.py" "$API_DIR" >/dev/null 2>&1 &
for _ in $(seq 1 100); do [ -s "$API_DIR/port" ] && break; sleep 0.05; done
[ -s "$API_DIR/port" ] || fail "fake board API did not start"
API_URL="http://127.0.0.1:$(cat "$API_DIR/port")/api/board"

new_home() { TEST_HOME="$TMP_ROOT/h-$1"; mkdir -p "$TEST_HOME/config" "$TEST_HOME/state"; }
write_config() { printf '%s\n' "$2" > "$TEST_HOME/config/board"; chmod "${3:-600}" "$TEST_HOME/config/board"; }

# --- help -----------------------------------------------------------------------
TEST_HOME="$TMP_ROOT/h-init"; mkdir -p "$TEST_HOME/config" "$TEST_HOME/state"
if help=$(board --help 2>&1); then fail "help unexpectedly exited zero"; fi
assert_contains "$help" "fm-board.sh post" "help names post"
assert_contains "$help" "fm-board.sh edit" "help names edit"
assert_contains "$help" "fm-board.sh label" "help names label"
assert_not_contains "$help" "set -u" "help leaks executable source"
pass "help renders only the header"

# --- missing and invalid config fails closed --------------------------------------
new_home noconfig
if err=$(board preflight 2>&1); then fail "preflight without config unexpectedly succeeded"; fi
assert_contains "$err" "config/board" "the refusal names the missing config"
for bad in \
  'url=' \
  'url=ftp://board.example/api' \
  'url=https://user:secret@board.example/api' \
  'url=https://board.example/api?token=QSECRET1' \
  'url=https://board.example/api;token=QSECRET1' \
  'token=QSECRET1' \
  'url=http://127.0.0.1:1/api
bogus=1' \
  'url=http://127.0.0.1:1/api
dispatch-stale-hours=0' \
  'url=http://127.0.0.1:1/api
dispatch-stale-hours=00' \
  'url=http://127.0.0.1:1/api
dispatch-stale-hours=08' \
  'url=http://127.0.0.1:1/api
dispatch-stale-hours=abc' \
  'url=http://127.0.0.1:1/api
dispatch-stale-hours=1000000'; do
  write_config x "$bad"
  if err=$(board preflight 2>&1); then fail "preflight with [$bad] unexpectedly succeeded"; fi
  case "$err" in *QSECRET1*) fail "a refused config value was echoed: $err" ;; esac
done
write_config x "url=$API_URL"
chmod 644 "$TEST_HOME/config/board"
if err=$(board preflight 2>&1); then fail "preflight with a world-readable config unexpectedly succeeded"; fi
assert_contains "$err" "world-readable" "a world-readable config is refused"
pass "missing, malformed, credential-bearing, and world-readable configs fail closed"

# --- preflight, channels, read, wait ----------------------------------------------
write_config x "url=$API_URL
profile=tester
channel=fleet/onboarding
dispatch-record=on
dispatch-stale-hours=3"
out=$(board preflight)
assert_contains "$out" "ok: board API reachable (version 9.9.9-test)" "preflight reports the API version"
assert_not_contains "$out" "$API_URL" "preflight never prints the board URL"
: > "$STUB_LOG"
out=$(board channels fleet)
assert_contains "$out" "fleet/onboarding" "channels passes through to the CLI"
assert_grep "board channels list fleet --url $API_URL" "$STUB_LOG" "channels reaches the stub as an argv array with the URL"
out=$(board read fleet/onboarding --after 436 --limit 3)
assert_contains "$out" "hello read" "read passes through to the CLI"
assert_grep "board read fleet/onboarding --after 436 --limit 3 --as tester --url $API_URL" "$STUB_LOG" "read forwards cursor and limit"
if err=$(board read 'fleet/../secret' 2>&1); then fail "read with a dot-segment channel unexpectedly succeeded"; fi
assert_contains "$err" "invalid channel" "a dot-segment channel is refused"
out=$(WAIT_MODE=timeout board wait fleet/onboarding --timeout 3 2>&1); rc=$?
expect_code 1 "$rc" "a timed-out wait propagates the CLI exit"
assert_contains "$out" "Nothing matched" "the wait timeout text passes through"
for handle in @ada @julian/claude; do
  : > "$STUB_LOG"
  board wait fleet/onboarding --mentions "$handle" --as firstmate --timeout 3 >/dev/null
  assert_grep "--mentions $handle" "$STUB_LOG" "wait preserves the mention handle"
  assert_grep "--as firstmate" "$STUB_LOG" "wait forwards the selected profile"
done
if board wait fleet/onboarding --mentions ada >/dev/null 2>&1; then fail "bare mention unexpectedly accepted"; fi
out=$(board read 436 --as firstmate --json)
assert_contains "$out" '"id":436' "thread reads still return CLI JSON"
assert_grep "read 436 --json --as firstmate" "$STUB_LOG" "checkpoint reads forward the selected profile"
pass "preflight, channels, read, and wait work read-only through the stub"

for channel in 2026 0001 12345678901234567890 '#2026' \
  msg_00000000-0000-0000-0000-000000000000_1 \
  thr_00000000-0000-0000-0000-000000000000; do
  : > "$STUB_LOG"
  if printf 'new thread\n' | board post "$channel" --as tester --file - >/dev/null 2>&1; then
    fail "post accepted Board CLI message reference $channel as a channel"
  fi
  [ ! -s "$STUB_LOG" ] || fail "ambiguous channel reached the Board CLI"
  write_config x "url=$API_URL
channel=$channel"
  if board preflight >/dev/null 2>&1; then fail "config accepted ambiguous channel $channel"; fi
done
write_config x "url=$API_URL
profile=tester
channel=fleet/onboarding"
out=$(board read 2026 --json)
assert_contains "$out" '"id":436' "numeric targets still use the direct thread read interface"
out=$(board wait 2026 --timeout 3)
assert_contains "$out" "hello from wait" "numeric thread waits remain available"
out=$(printf 'new thread\n' | board post 2026/releases --as tester --file -)
assert_contains "$out" "id: 777" "numeric channel path segments remain unambiguous"
pass "channel-only interfaces reject Board CLI message references and preserve thread targets"

for cli in "$STUB" "$VBSTUB"; do
  for prefix in 2026 list create \
    msg_00000000-0000-0000-0000-000000000000_1 \
    thr_00000000-0000-0000-0000-000000000000; do
    case "$prefix" in
      2026) expected=2026/releases ;;
      list) expected=list/updates ;;
      create) expected=create/updates ;;
      msg_*) expected=msg_00000000-0000-0000-0000-000000000000_1/updates ;;
      thr_*) expected=thr_00000000-0000-0000-0000-000000000000/updates ;;
    esac
    out=$(FM_HOME="$TEST_HOME" FM_BOARD_CLI="$cli" BOARD_STUB_LOG="$STUB_LOG" "$ROOT/bin/fm-board.sh" channels "$prefix")
    assert_equals "$expected" "$out" "Board channels list treats $prefix as a literal prefix"
    out=$(FM_HOME="$TEST_HOME" FM_BOARD_CLI="$cli" BOARD_STUB_LOG="$STUB_LOG" "$ROOT/bin/fm-board.sh" channels "$prefix" --json)
    assert_equals "$expected" "$(printf '%s' "$out" | jq -r '.channels[].path')" "JSON channel listing preserves the same prefix"
  done
  out=$(FM_HOME="$TEST_HOME" FM_BOARD_CLI="$cli" BOARD_STUB_LOG="$STUB_LOG" "$ROOT/bin/fm-board.sh" channels --json)
  assert_equals 7 "$(printf '%s' "$out" | jq '.channels | length')" "omitting the prefix lists every fixture channel"
done
pass "both CLI styles list numeric and reserved-word prefixes literally in plain and JSON output"

# --- vb-style CLI resolution ---------------------------------------------------------
: > "$STUB_LOG"
out=$(FM_HOME="$TEST_HOME" FM_BOARD_CLI="$VBSTUB" BOARD_STUB_LOG="$STUB_LOG" "$ROOT/bin/fm-board.sh" channels)
assert_contains "$out" "fleet/onboarding" "a vb-style CLI answers channels"
assert_grep "channels list --url $API_URL" "$STUB_LOG" "a vb-style CLI gets the subcommand directly"
if err=$(FM_HOME="$TEST_HOME" FM_BOARD_CLI="$TMP_ROOT/no-such-cli" "$ROOT/bin/fm-board.sh" channels 2>&1); then
  fail "an FM_BOARD_CLI that does not exist unexpectedly succeeded"
fi
assert_contains "$err" "FM_BOARD_CLI" "a missing FM_BOARD_CLI is named"
BOARDSTUB="$STUB_DIR/board"
cp "$STUB" "$BOARDSTUB"
chmod +x "$BOARDSTUB"
: > "$STUB_LOG"
out=$(FM_HOME="$TEST_HOME" FM_BOARD_CLI="$BOARDSTUB" BOARD_STUB_LOG="$STUB_LOG" "$ROOT/bin/fm-board.sh" channels)
assert_contains "$out" "fleet/onboarding" "a CLI named board answers channels"
assert_grep "channels list --url $API_URL" "$STUB_LOG" "a CLI named board is invoked in vb style"
grep -q 'board channels list' "$STUB_LOG" \
  && fail "a CLI named board was invoked as vercel board"
write_config x "url=$API_URL
cli=vercel"
: > "$STUB_LOG"
out=$(FM_HOME="$TEST_HOME" FM_BOARD_CLI="$BOARDSTUB" BOARD_STUB_LOG="$STUB_LOG" "$ROOT/bin/fm-board.sh" channels)
assert_grep "board channels list --url $API_URL" "$STUB_LOG" "cli=vercel overrides the board basename to vercel style"
write_config x "url=$API_URL
cli=vb"
: > "$STUB_LOG"
out=$(FM_HOME="$TEST_HOME" FM_BOARD_CLI="$STUB" BOARD_STUB_LOG="$STUB_LOG" "$ROOT/bin/fm-board.sh" channels)
assert_grep "channels list --url $API_URL" "$STUB_LOG" "cli=vb overrides a vercel-named FM_BOARD_CLI to vb style"
grep -q 'board channels list' "$STUB_LOG" \
  && fail "cli=vb still invoked the vercel board subcommand"
write_config x "url=$API_URL
profile=tester
channel=fleet/onboarding"
pass "vb and vercel CLI styles both resolve, and a bad FM_BOARD_CLI fails closed"

# --- posting: attribution, safe stdin text, dry-run ----------------------------------
: > "$STUB_LOG"; rm -f "$STUB_POSTED"
if err=$(printf 'hello\n' | board post fleet/onboarding --file - 2>&1); then
  fail "post without --as unexpectedly succeeded"
fi
assert_contains "$err" "--as <profile>" "an unattributed post is refused by name"
assert_absent "$STUB_POSTED" "a refused post never reaches the board"
# shellcheck disable=SC2016 # the payload must reach the board unexpanded
payload='cost is $HOME and `whoami` and !history
second line $((1+1))'
out=$(printf '%s' "$payload" | board post fleet/onboarding --as tester --idempotency-key key-1 --label kind=note --file -)
assert_contains "$out" "id: 777" "post prints the read-back id"
assert_equals "$payload" "$(cat "$STUB_POSTED")" "stdin text reaches the board byte for byte, unexpanded"
assert_grep "board post fleet/onboarding --file" "$STUB_LOG" "post reaches the stub"
assert_grep "--as tester" "$STUB_LOG" "post carries the explicit profile"
assert_grep "--idempotency-key key-1" "$STUB_LOG" "post carries the idempotency key"
assert_grep "--label kind=note" "$STUB_LOG" "post carries the label"
: > "$STUB_LOG"
out=$(printf 'later\n' | board post fleet/onboarding --as tester --file - --dry-run)
assert_contains "$out" "dry-run: would post to fleet/onboarding as tester" "dry-run says what would happen"
[ -s "$STUB_LOG" ] && fail "dry-run invoked the board CLI: $(cat "$STUB_LOG")"
out=$(printf 'as the user\n' | board post fleet/onboarding --as-user --file -)
assert_contains "$out" "id: 777" "an explicit --as-user post is attributed to the CLI user"
out=$(printf 'in thread\n' | board reply 436 --as tester --after 430 --file -)
assert_contains "$out" "id: 777" "reply prints the read-back id"
assert_grep "board reply 436 --file" "$STUB_LOG" "reply reaches the stub"
assert_grep "--after 430" "$STUB_LOG" "reply carries its after cursor"
: > "$STUB_LOG"
out=$(printf 'revised text\n' | board edit 436 --as tester --if-revision 2 --file -)
assert_contains "$out" "id: 777" "edit prints the read-back id"
assert_grep "board edit 436 --file" "$STUB_LOG" "edit reaches the stub"
assert_grep "--if-revision 2" "$STUB_LOG" "edit carries its revision token"
assert_equals "revised text" "$(cat "$STUB_POSTED")" "edit sends the replacement text unexpanded"
out=$(printf 'dry edit\n' | board edit 436 --as tester --file - --dry-run)
assert_contains "$out" "dry-run: would edit to 436 as tester" "dry-run says what would happen"
if err=$(board reply notanumber --as tester --file - </dev/null 2>&1); then
  fail "reply with a non-numeric thread unexpectedly succeeded"
fi
for kind in post reply; do
  if [ "$kind" = post ]; then target=fleet/onboarding; else target=436; fi
  : > "$STUB_LOG"
  out=$(printf 'user attribution\n' | BOARD_PROFILE=inherited BOARD_AVATAR=avatar board "$kind" "$target" --as-user --file -)
  assert_contains "$out" "id: 777" "explicit user writes succeed with inherited profiles"
  assert_grep "identity-env: user avatar: none" "$STUB_LOG" "explicit user writes clear CLI profile overrides"
  out=$(printf 'profile attribution\n' | BOARD_PROFILE=inherited board "$kind" "$target" --as firstmate --file -)
  assert_grep "--as firstmate" "$STUB_LOG" "explicit profile writes still select the profile"
done
pass "posting enforces attribution, never expands stdin text, and dry-run posts nothing"

# --- read forwards --label and --before ------------------------------------------
: > "$STUB_LOG"
if err=$(board read fleet/onboarding --after 1 --before 2 --json 2>&1); then
  fail "read --before with --after unexpectedly succeeded"
fi
assert_contains "$err" "--before cannot be combined with --after" "before and after cannot combine"
: > "$STUB_LOG"
out=$(board read fleet/onboarding --label dispatch_id=s1 --label origin=abc --before 790.771 --limit 2 --json --as tester)
assert_grep "--label dispatch_id=s1" "$STUB_LOG" "read carries a dispatch_id label"
assert_grep "--label origin=abc" "$STUB_LOG" "read carries an origin label"
assert_grep "--before 790.771" "$STUB_LOG" "read carries the older cursor"
assert_grep "--limit 2" "$STUB_LOG" "read carries --limit"
pass "read forwards --label and --before and refuses combining --before with --after"

# --- label sets and unsets without a message file --------------------------------
: > "$STUB_LOG"
out=$(board label 436 --as tester live=1 --json)
assert_contains "$out" "id: 777" "label prints the read-back id"
assert_grep "board label 436 live=1 --json --as tester" "$STUB_LOG" "label forwards k=v"
: > "$STUB_LOG"
out=$(board label 436 --as tester --unset live --json)
assert_contains "$out" "id: 777" "label --unset prints the read-back id"
assert_grep "board label 436 --unset live --json --as tester" "$STUB_LOG" "label forwards --unset"
if err=$(board label 436 --as tester --file - </dev/null 2>&1); then
  fail "label with --file unexpectedly succeeded"
fi
assert_contains "$err" "label does not take --file" "label refuses --file"
if err=$(printf 'nope\n' | board edit 436 --as tester --label live=1 --file - 2>&1); then
  fail "edit with --label unexpectedly succeeded"
fi
assert_contains "$err" "edit does not take --label" "edit still refuses --label"
: > "$STUB_LOG"
out=$(board label 436 --as tester --unset live --dry-run)
assert_contains "$out" "dry-run: would label 436 as tester" "label dry-run says what would happen"
[ -s "$STUB_LOG" ] && fail "label dry-run invoked the board CLI: $(cat "$STUB_LOG")"
pass "label sets and unsets labels and edit still cannot take --label"

printf 'fm-board: all scenarios passed\n'
