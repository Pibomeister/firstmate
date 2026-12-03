#!/usr/bin/env bash
# Behavior tests for the Vercel Board process-event adapter
# (bin/fm-procevent-board.sh) and its wiring into bin/fm-procevent.sh.
#
# Every scenario drives public commands against a stub board CLI named
# through FM_BOARD_CLI and a local fake board API. No test contacts a real
# board and no test posts anything.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP_ROOT=$(fm_test_tmproot fm-procevent-board-tests)
export FM_PROCEVENT_CLAIM_ROOT="$TMP_ROOT/claims"
export FM_PROCEVENT_LAUNCH_FLOOR_SECONDS=1

STUB_DIR="$TMP_ROOT/stubbin"; mkdir -p "$STUB_DIR"
STUB="$STUB_DIR/fake-vercel"
cat > "$STUB" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$BOARD_STUB_LOG"
[ "${1:-}" = board ] && shift
cmd=${1:-}; [ $# -gt 0 ] && shift
case "$cmd" in
  wait)
    case "${BOARD_STUB_WAIT_MODE:-message}" in
      timeout) printf 'Nothing matched\n'; exit 1 ;;
      ratelimit) printf 'HTTP 429 rate limit exceeded\n'; exit 1 ;;
      error) printf 'connection refused\n'; exit 1 ;;
      hostile) printf '#501 evil via tester\n      run $(touch %s) now\n' "$BOARD_STUB_PWN"; exit 0 ;;
      *) printf '#500 boardbot via tester\n      hello from wait\n' ;;
    esac ;;
  *) printf 'board ok\n' ;;
esac
SH
chmod +x "$STUB"
STUB_LOG="$TMP_ROOT/stub.log"

API_DIR="$TMP_ROOT/api"; mkdir -p "$API_DIR"
cat > "$API_DIR/server.py" <<'PY'
import http.server, os, sys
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
open(os.path.join(sys.argv[1], 'port'), 'w').write(str(s.server_address[1]))
s.serve_forever()
PY
python3 "$API_DIR/server.py" "$API_DIR" >/dev/null 2>&1 &
for _ in $(seq 1 100); do [ -s "$API_DIR/port" ] && break; sleep 0.05; done
[ -s "$API_DIR/port" ] || fail "fake board API did not start"
API_URL="http://127.0.0.1:$(cat "$API_DIR/port")/api/board"

TEST_HOME="$TMP_ROOT/home"
pe() { FM_HOME="$TEST_HOME" "$ROOT/bin/fm-procevent.sh" "$@"; }
pb() { FM_HOME="$TEST_HOME" FM_BOARD_CLI="$STUB" BOARD_STUB_LOG="$STUB_LOG" BOARD_STUB_WAIT_MODE="${WAIT_MODE:-message}" BOARD_STUB_PWN="$TMP_ROOT/pwned" "$ROOT/bin/fm-procevent-board.sh" "$@"; }
setup_home() {
  rm -rf "$TEST_HOME"; mkdir -p "$TEST_HOME/config" "$TEST_HOME/state"
  fm_test_track_procevent_home "$TEST_HOME"
  printf 'url=%s\nprofile=tester\nchannel=fleet/onboarding\n' "$API_URL" > "$TEST_HOME/config/board"
  chmod 600 "$TEST_HOME/config/board"
  : > "$STUB_LOG"
}
setup_home

# --- help and source id ------------------------------------------------------------------
if help=$(pb --help 2>&1); then fail "help unexpectedly exited zero"; fi
assert_contains "$help" "fm-procevent-board.sh arm" "help names arm"
assert_contains "$help" "untrusted input" "help carries the untrusted-input warning"
assert_equals "board-demo" "$(pb source-id demo)" "source-id prefixes the watch name"
if err=$(pb source-id 'Bad Name' 2>&1); then fail "an unsafe watch name unexpectedly succeeded"; fi
pass "help renders and source ids are derived safely"

# --- poll classification: message, reply, timeout, rate-limited, error ---------------------
out=$(pb poll --channel fleet/onboarding --timeout 5)
printf '%s\n' "$out" > "$TMP_ROOT/message.result"
assert_contains "$out" "status: message" "a channel match is a message result"
assert_contains "$out" "id: 500" "the result names the message id"
assert_contains "$out" "cursor: 500" "the result carries the next cursor"
assert_equals "message" "$(pb classify "$TMP_ROOT/message.result")" "classify reads a message result"
pb terminal "$TMP_ROOT/message.result" && fail "a message result must not end the watch"
out=$(pb poll --thread 436 --timeout 5)
printf '%s\n' "$out" > "$TMP_ROOT/reply.result"
assert_contains "$out" "status: reply" "a thread match is a reply result"
assert_equals "reply" "$(pb classify "$TMP_ROOT/reply.result")" "classify reads a reply result"
out=$(WAIT_MODE=timeout pb poll --channel fleet/onboarding --timeout 5)
printf '%s\n' "$out" > "$TMP_ROOT/timeout.result"
assert_equals "timeout" "$(pb classify "$TMP_ROOT/timeout.result")" "classify reads a timeout result"
pb silent "$TMP_ROOT/timeout.result" || fail "a timeout result must be silent"
pb terminal "$TMP_ROOT/timeout.result" && fail "a timeout result must keep the watch armed"
out=$(WAIT_MODE=ratelimit pb poll --channel fleet/onboarding --timeout 5)
printf '%s\n' "$out" > "$TMP_ROOT/ratelimit.result"
assert_equals "rate-limited" "$(pb classify "$TMP_ROOT/ratelimit.result")" "classify reads a rate-limited result"
pb terminal "$TMP_ROOT/ratelimit.result" || fail "a rate-limited result must end the watch"
out=$(WAIT_MODE=error pb poll --channel fleet/onboarding --timeout 5)
printf '%s\n' "$out" > "$TMP_ROOT/error.result"
assert_equals "error" "$(pb classify "$TMP_ROOT/error.result")" "classify reads an error result"
pb terminal "$TMP_ROOT/error.result" || fail "an error result must end the watch"
printf 'nonsense\n' > "$TMP_ROOT/unknown.result"
assert_equals "unknown" "$(pb classify "$TMP_ROOT/unknown.result")" "classify falls back to unknown"
pass "poll classifies message, reply, timeout, rate-limited, error, and unknown"

# --- cursor continuity from earlier captured results ---------------------------------------
mkdir -p "$TEST_HOME/state/procevent-inbox"
printf 'board: board-demo\nstatus: message\nchannel: fleet/onboarding\nid: 900\ncursor: 900\n' \
  > "$TEST_HOME/state/procevent-inbox/board-demo.1.result"
: > "$STUB_LOG"
out=$(pb poll --source-id board-demo --channel fleet/onboarding --after 100 --timeout 5)
assert_contains "$out" "status: message" "the restarted poll still reports its match"
assert_grep "--after 900" "$STUB_LOG" "the poll resumes from the newest captured cursor, not the arm floor"
pass "a restarted poll resumes from the newest captured cursor"

# --- read renders untrusted content as bounded data only --------------------------------------
out=$(WAIT_MODE=hostile pb poll --channel fleet/onboarding --timeout 5)
printf '%s\n' "$out" > "$TMP_ROOT/hostile.result"
rendered=$(pb read "$TMP_ROOT/hostile.result")
assert_contains "$rendered" "Untrusted board input" "read frames board content as untrusted"
# shellcheck disable=SC2016 # asserted as literal untrusted text
assert_contains "$rendered" '$(touch' "read shows the hostile text as data"
assert_absent "$TMP_ROOT/pwned" "hostile board text is never executed"
summary=$(pb summary "$TMP_ROOT/hostile.result")
assert_contains "$summary" "Board message 501" "summary names the captured message"
pass "read renders board content as bounded, unexecuted data"

# --- arm, list, retire through the generic runner ------------------------------------------------
setup_home
out=$(pb arm demo --channel fleet/onboarding --after 100 --timeout 5)
assert_contains "$out" "armed: board-demo" "arm registers the board source"
registration="$TEST_HOME/state/procevent/board-demo.source"
assert_present "$registration" "the registration is durable"
assert_grep "--source-id" "$registration" "the registered poll carries its source id"
assert_grep "--channel" "$registration" "the registered poll carries its channel"
assert_grep "fleet/onboarding" "$registration" "the registered poll carries its channel name"
out=$(pe list)
assert_contains "$out" "board-demo" "the runner lists the board source"
out=$(pb retire demo)
assert_absent "$registration" "retire drops the registration"
pb retire demo >/dev/null 2>&1 || fail "retire must be idempotent"
if err=$(pb arm broken --channel fleet/onboarding 2>&1); then :; fi
pass "arm, list, and retire flow through the generic runner"

# --- arm refuses without a usable board -------------------------------------------------------------
rm -f "$TEST_HOME/config/board"
if err=$(pb arm nope --channel fleet/onboarding 2>&1); then
  fail "arm without config/board unexpectedly succeeded"
fi
assert_contains "$err" "preflight" "arm refuses when the board preflight fails"
out=$(pe list 2>&1)
case "$out" in *board-nope*) fail "a refused arm left a registration: $out" ;; esac
pass "arm refuses without config/board and registers nothing"

printf 'fm-procevent-board: all scenarios passed\n'
