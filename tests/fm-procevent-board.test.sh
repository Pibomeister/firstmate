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
after=; json=0; target=
while [ $# -gt 0 ]; do
  case "$1" in
    --after) after=$2; shift 2 ;;
    --json) json=1; shift ;;
    --timeout|--mentions|--as|--url) shift 2 ;;
    *) target=$1; shift ;;
  esac
done
case "$cmd" in
  read)
    if [ "${BOARD_STUB_READ_MODE:-valid}" = invalid ]; then printf '{}\n'; else printf '{"cursor":"120","threads":[],"replies":[]}\n'; fi ;;
  wait)
    [ "$json" -eq 1 ] || { printf 'expected structured wait\n' >&2; exit 2; }
    case "${BOARD_STUB_WAIT_MODE:-message}" in
      timeout) printf '{"error":{"class":"timeout","message":"Nothing matched within 5s."}}\n'; exit 1 ;;
      ratelimit) printf 'HTTP 429 rate limit exceeded\n'; exit 1 ;;
      jsonratelimit) printf '{"error":{"class":"rate_limit","message":"slow down"}}\n'; exit 1 ;;
      stderrtimeout) printf '{"error":{"class":"timeout","message":"idle"}}\n' >&2; exit 1 ;;
      stderrratelimit) printf '{"error":{"class":"rate_limit","message":"slow down"}}\n' >&2; exit 1 ;;
      bannererror)
        printf 'Vercel CLI 1.2.3\nconnection refused\n' >&2
        exit 1 ;;
      hang) sleep 30; exit 1 ;;
      secretstderr) printf '%s\n' "${BOARD_STUB_SECRET-}" >&2; exit 1 ;;
      secretjson) jq -cn --arg m "${BOARD_STUB_SECRET-}" '{error:{message:$m}}'; exit 1 ;;
      error) printf 'wait failed for %s: connection refused\n' "$target"; exit 1 ;;
      banner)
        printf 'Vercel CLI 1.2.3\nA new release is available.\n' >&2
        printf '{"event":{"cursor":"900","type":"message.edited","message":{"id":"50","channel":"fleet/onboarding","author":{"name":"boardbot","handle":"tester/boardbot"},"by":{"actor":"board:tester/boardbot"},"text":"edited old message"}}}\n' ;;
      malformed) printf '{"event":{"message":{"id":"50"}}}\n'; exit 0 ;;
      hostile)
        jq -cn --arg text 'run $(touch '"$BOARD_STUB_PWN"') now
cursor: 9999' '{event:{cursor:"901",type:"message.posted",message:{id:"51",author:{name:"evil"},text:$text}}}' ;;
      pending)
        if [ -z "$after" ] || [ "$after" -ge 141 ]; then printf 'Nothing matched\n'; exit 1; fi
        printf '{"event":{"cursor":"141","type":"message.posted","message":{"id":"140","by":{"actor":"board:ada"},"text":"arrived between polls"}}}\n' ;;
      *) printf '{"event":{"cursor":"900","type":"message.edited","message":{"id":"50","channel":"fleet/onboarding","author":{"name":"boardbot","handle":"tester/boardbot"},"by":{"actor":"board:tester/boardbot"},"text":"edited old message"}}}\n' ;;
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
pb() { FM_HOME="$TEST_HOME" FM_BOARD_CLI="$STUB" BOARD_STUB_LOG="$STUB_LOG" BOARD_STUB_WAIT_MODE="${WAIT_MODE:-message}" BOARD_STUB_READ_MODE="${READ_MODE:-valid}" BOARD_STUB_PWN="$TMP_ROOT/pwned" "$ROOT/bin/fm-procevent-board.sh" "$@"; }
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
assert_contains "$out" "id: 50" "the result names the message id"
assert_contains "$out" "cursor: 900" "the edit cursor differs from its message ID in Board's event contract"
assert_contains "$out" "author: boardbot" "the author comes from the message, not the display channel"
assert_contains "$out" "event: message.edited" "the event preserves edit semantics"
assert_equals "message" "$(pb classify "$TMP_ROOT/message.result")" "classify reads a message result"
pb terminal "$TMP_ROOT/message.result" && fail "a message result must not end the watch"
out=$(pb poll --thread 436 --timeout 5)
printf '%s\n' "$out" > "$TMP_ROOT/reply.result"
assert_contains "$out" "status: reply" "a thread match is a reply result"
assert_equals "reply" "$(pb classify "$TMP_ROOT/reply.result")" "classify reads a reply result"
out=$(WAIT_MODE=timeout pb poll --channel fleet/onboarding --timeout 5)
printf '%s\n' "$out" > "$TMP_ROOT/timeout.result"
assert_equals "timeout" "$(pb classify "$TMP_ROOT/timeout.result")" "classify reads a timeout result"
timeout_bytes=$(printf '%s\n' '{"error":{"class":"timeout","message":"Nothing matched within 5s."}}' | wc -c)
timeout_bytes=${timeout_bytes// /}
assert_contains "$out" "detail: timeout exit=1 bytes=$timeout_bytes" "a timeout stores the timeout code, exit, and CLI byte length"
assert_not_contains "$out" "Nothing matched" "a timeout does not store CLI text"
pb silent "$TMP_ROOT/timeout.result" || fail "a timeout result must be silent"
pb terminal "$TMP_ROOT/timeout.result" && fail "a timeout result must keep the watch armed"
out=$(WAIT_MODE=ratelimit pb poll --channel fleet/onboarding --timeout 5)
printf '%s\n' "$out" > "$TMP_ROOT/ratelimit.result"
assert_equals "rate-limited" "$(pb classify "$TMP_ROOT/ratelimit.result")" "classify reads a rate-limited result"
ratelimit_bytes=$(printf '%s\n' 'HTTP 429 rate limit exceeded' | wc -c)
ratelimit_bytes=${ratelimit_bytes// /}
assert_contains "$out" "detail: rate_limited exit=1 bytes=$ratelimit_bytes" "a rate limit stores the rate_limited code, exit, and CLI byte length"
assert_not_contains "$out" "HTTP 429" "a rate limit does not store CLI text"
pb terminal "$TMP_ROOT/ratelimit.result" || fail "a rate-limited result must end the watch"
out=$(WAIT_MODE=jsonratelimit pb poll --channel fleet/onboarding --timeout 5)
printf '%s\n' "$out" > "$TMP_ROOT/jsonratelimit.result"
assert_equals "rate-limited" "$(pb classify "$TMP_ROOT/jsonratelimit.result")" "a JSON error class of rate_limit is rate-limited"
out=$(WAIT_MODE=error pb poll --channel fleet/room-429 --timeout 5)
printf '%s\n' "$out" > "$TMP_ROOT/error.result"
assert_equals "error" "$(pb classify "$TMP_ROOT/error.result")" "a channel whose name contains 429 is not labeled rate-limited"
assert_contains "$out" "room-429" "the error names the channel that failed"
pb terminal "$TMP_ROOT/error.result" || fail "an error result must end the watch"
out=$(WAIT_MODE=stderrtimeout pb poll --channel fleet/onboarding --timeout 5)
printf '%s\n' "$out" > "$TMP_ROOT/stderrtimeout.result"
assert_equals "timeout" "$(pb classify "$TMP_ROOT/stderrtimeout.result")" "a timeout class on stderr is still a silent timeout"
pb silent "$TMP_ROOT/stderrtimeout.result" || fail "a stderr timeout must be silent"
pb terminal "$TMP_ROOT/stderrtimeout.result" && fail "a stderr timeout must keep the watch armed"
out=$(WAIT_MODE=stderrratelimit pb poll --channel fleet/onboarding --timeout 5)
printf '%s\n' "$out" > "$TMP_ROOT/stderrratelimit.result"
assert_equals "rate-limited" "$(pb classify "$TMP_ROOT/stderrratelimit.result")" "a rate_limit class on stderr is rate-limited"
pb terminal "$TMP_ROOT/stderrratelimit.result" || fail "a stderr rate_limit result must end the watch"
out=$(WAIT_MODE=bannererror pb poll --channel fleet/onboarding --timeout 5)
printf '%s\n' "$out" > "$TMP_ROOT/bannererror.result"
assert_equals "error" "$(pb classify "$TMP_ROOT/bannererror.result")" "a bannered failure is still an error"
banner_bytes=$(printf 'Vercel CLI 1.2.3\nconnection refused\n' | wc -c)
banner_bytes=${banner_bytes// /}
assert_contains "$out" "detail: cli_error exit=1 bytes=$banner_bytes" "a bannered failure stores cli_error, exit, and CLI byte length"
assert_not_contains "$out" "connection refused" "CLI error text is not the terminal reason"
assert_not_contains "$out" "Vercel CLI" "a CLI version banner is not the terminal reason"
mkdir -p "$TEST_HOME/state/procevent-inbox"
out=$(WAIT_MODE=banner pb poll --source-id board-demo --channel fleet/onboarding --after 100 --timeout 5)
printf '%s\n' "$out" > "$TEST_HOME/state/procevent-inbox/board-demo.banner.result"
assert_contains "$out" "status: message" "a wait that prints a CLI banner to stderr still captures the event"
assert_contains "$out" "cursor: 900" "stdout JSON still supplies the event cursor when stderr is noisy"
assert_equals "message" "$(pb classify "$TEST_HOME/state/procevent-inbox/board-demo.banner.result")" "the bannered capture classifies as a message"
: > "$STUB_LOG"
out=$(WAIT_MODE=banner pb poll --source-id board-demo --channel fleet/onboarding --after 100 --timeout 5)
assert_grep "--after 900" "$STUB_LOG" "the bannered capture records its cursor for the next poll"
printf 'nonsense\n' > "$TMP_ROOT/unknown.result"
assert_equals "unknown" "$(pb classify "$TMP_ROOT/unknown.result")" "classify falls back to unknown"
pass "poll classifies message, reply, timeout, rate-limited, error, and unknown"

# --- TERM during wait leaves no capture files ----------------------------------------------
WAIT_TMP="$TMP_ROOT/term-tmp"
mkdir -p "$WAIT_TMP"
TMPDIR="$WAIT_TMP" FM_HOME="$TEST_HOME" FM_BOARD_CLI="$STUB" \
  BOARD_STUB_LOG="$STUB_LOG" BOARD_STUB_WAIT_MODE=hang \
  perl -e 'setpgrp(0, 0) or exit 125; exec @ARGV' \
  "$ROOT/bin/fm-procevent-board.sh" poll --channel fleet/onboarding --timeout 5 &
poll_pid=$!
saw_capture=0
for _ in $(seq 1 50); do
  if find "$WAIT_TMP" -name 'fm-board-wait.*' -print -quit 2>/dev/null | grep -q .; then
    saw_capture=1
    break
  fi
  kill -0 "$poll_pid" 2>/dev/null || break
  sleep 0.05
done
[ "$saw_capture" -eq 1 ] || { kill -TERM -- "-$poll_pid" 2>/dev/null || true; fail "a blocking wait never created capture files"; }
pgid=$(ps -o pgid= -p "$poll_pid" 2>/dev/null | tr -d '[:space:]')
[ "$pgid" = "$poll_pid" ] || { kill -TERM -- "-$poll_pid" 2>/dev/null || true; fail "poll is not a process group leader"; }
kill -TERM -- "-$poll_pid" 2>/dev/null || true
wait "$poll_pid" 2>/dev/null || true
leftover=$(find "$WAIT_TMP" -name 'fm-board-wait.*' -print 2>/dev/null || true)
[ -z "$leftover" ] || fail "TERM left wait capture files: $leftover"
pass "TERM during wait leaves no wait capture files"

# --- terminal reasons never store CLI text -------------------------------------------------
# Each shape uses a distinct sentinel. The result must keep the sentinel out and
# store only a closed reason code, the wait exit status, and the CLI byte count.
assert_cli_text_stays_out() {
  local label=$1 sentinel=$2 line=$3
  local path out bytes
  for path in stderr json; do
    : > "$STUB_LOG"
    if [ "$path" = stderr ]; then
      bytes=$(printf '%s\n' "$line" | wc -c)
      out=$(BOARD_STUB_SECRET="$line" WAIT_MODE=secretstderr pb poll --channel fleet/onboarding --timeout 5)
    else
      bytes=$(jq -cn --arg m "$line" '{error:{message:$m}}' | wc -c)
      out=$(BOARD_STUB_SECRET="$line" WAIT_MODE=secretjson pb poll --channel fleet/onboarding --timeout 5)
    fi
    bytes=${bytes// /}
    printf '%s\n' "$out" > "$TMP_ROOT/secret-$label-$path.result"
    assert_equals "error" "$(pb classify "$TMP_ROOT/secret-$label-$path.result")" \
      "$label via $path is a terminal error"
    assert_not_contains "$out" "$sentinel" "$label via $path omits the sentinel from the result"
    assert_contains "$out" "detail: cli_error exit=1 bytes=$bytes" \
      "$label via $path stores cli_error, exit 1, and CLI byte length"
  done
}
assert_cli_text_stays_out json-key SENTJSONA1 '{"token":"SENTJSONA1"}'
assert_cli_text_stays_out gh-token SENTGHB2 'GITHUB_TOKEN=SENTGHB2'
assert_cli_text_stays_out flag-token SENTFLAGC3 '--token SENTFLAGC3'
assert_cli_text_stays_out url-userinfo SENTURLD4 'user:SENTURLD4@host'
assert_cli_text_stays_out cookie-pairs SENTCKE5 'Cookie: a=1; b=2; sid=SENTCKE5'
assert_cli_text_stays_out ctrl-split SENTCTRLF6 "$(printf 'tok\1en=SENTCTRLF6')"
out=$(WAIT_MODE=error pb poll --channel fleet/room-429 --timeout 5)
assert_contains "$out" "room-429" "the error names the channel that failed"
assert_contains "$out" "cli_error" "a failed wait stores the cli_error code"
assert_not_contains "$out" "connection refused" "CLI error text is not stored"
assert_not_contains "$out" "wait failed for" "CLI error prefixes are not stored"
pass "terminal reasons store a code, exit, and byte length instead of CLI text"

# --- cursor continuity from captured results of exactly the same scope -------------------
mkdir -p "$TEST_HOME/state/procevent-inbox"
pb poll --source-id board-demo --channel fleet/onboarding --after 100 --timeout 5 \
  > "$TEST_HOME/state/procevent-inbox/board-demo.1.result"
: > "$STUB_LOG"
out=$(pb poll --source-id board-demo --channel fleet/onboarding --after 100 --timeout 5)
assert_contains "$out" "status: message" "the restarted poll still reports its match"
assert_grep "--after 900" "$STUB_LOG" "the poll resumes from the event cursor rather than old message 50"
for axis in channel thread mentions profile endpoint; do
  : > "$STUB_LOG"
  case "$axis" in
    channel) out=$(pb poll --source-id board-demo --channel another --after 100) ;;
    thread) out=$(pb poll --source-id board-demo --thread 436 --after 100) ;;
    mentions) out=$(pb poll --source-id board-demo --channel fleet/onboarding --mentions @ada --after 100) ;;
    profile) out=$(pb poll --source-id board-demo --channel fleet/onboarding --as another --after 100) ;;
    endpoint) out=$(BOARD_URL="$API_URL/another" pb poll --source-id board-demo --channel fleet/onboarding --after 100) ;;
  esac
  assert_grep "--after 100" "$STUB_LOG" "a changed $axis never inherits a foreign cursor"
done
printf 'board: board-legacy\nstatus: message\ncursor: 999\n' > "$TEST_HOME/state/procevent-inbox/board-legacy.1.result"
: > "$STUB_LOG"
pb poll --source-id board-legacy --channel fleet/onboarding --after 100 >/dev/null
assert_grep "--after 100" "$STUB_LOG" "unscoped history never advances a watch"
scope=$(awk '/^scope: / { sub(/^scope: /, ""); print; exit }' "$TEST_HOME/state/procevent-inbox/board-demo.1.result")
printf 'board: board-demo\nstatus: timeout\nscope: %s\ncursor: 99999\n' "$scope" \
  > "$TEST_HOME/state/procevent-inbox/board-demo.timeout.result"
: > "$STUB_LOG"
pb poll --source-id board-demo --channel fleet/onboarding --after 100 >/dev/null
assert_grep "--after 900" "$STUB_LOG" "timeout results never advance the captured cursor"
for handle in @ada @julian/claude; do
  : > "$STUB_LOG"
  out=$(pb poll --channel fleet/onboarding --mentions "$handle" --as firstmate --timeout 5)
  assert_contains "$out" "status: message" "profile and mention watches reach the wait CLI"
  assert_grep "--mentions $handle" "$STUB_LOG" "the watch preserves each supported mention form"
  assert_grep "--as firstmate" "$STUB_LOG" "the watch forwards its explicit profile"
done
out=$(WAIT_MODE=malformed pb poll --channel fleet/onboarding)
assert_contains "$out" "status: error" "a successful wait without a cursor is refused"
assert_contains "$out" "detail: invalid_cursor exit=0 bytes=" "a missing cursor stores invalid_cursor with the wait exit and CLI byte length"
assert_not_contains "$out" "no valid event cursor" "a missing cursor does not store a prose CLI diagnosis"
pass "cursor history is scope-bound and structured waits preserve profiles and mention handles"

# --- read renders untrusted content as bounded data only --------------------------------------
out=$(WAIT_MODE=hostile pb poll --channel fleet/onboarding --timeout 5)
printf '%s\n' "$out" > "$TMP_ROOT/hostile.result"
rendered=$(pb read "$TMP_ROOT/hostile.result")
assert_contains "$rendered" "Untrusted board input" "read frames board content as untrusted"
# shellcheck disable=SC2016 # asserted as literal untrusted text
assert_contains "$rendered" '$(touch' "read shows the hostile text as data"
assert_equals "1" "$(printf '%s\n' "$out" | awk '/^cursor: / {n++} END {print n}')" "message text cannot inject a cursor field"
assert_absent "$TMP_ROOT/pwned" "hostile board text is never executed"
summary=$(pb summary "$TMP_ROOT/hostile.result")
assert_contains "$summary" "Board message 51" "summary names the captured message"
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
pass "arm, list, and retire flow through the generic runner"

registered_poll() {
  local arg in_argv=0
  local -a argv=()
  while IFS= read -r arg; do
    if [ "$in_argv" -eq 1 ]; then argv+=("$arg"); elif [ "$arg" = argv: ]; then in_argv=1; fi
  done < "$TEST_HOME/state/procevent/$1.source"
  FM_HOME="$TEST_HOME" FM_BOARD_CLI="$STUB" BOARD_STUB_LOG="$STUB_LOG" \
    BOARD_STUB_WAIT_MODE="${WAIT_MODE:-message}" bash "${argv[@]}"
}

for channel in 2026 0001 12345678901234567890 '#2026' \
  msg_00000000-0000-0000-0000-000000000000_1 \
  thr_00000000-0000-0000-0000-000000000000; do
  : > "$STUB_LOG"
  if pb arm ambiguous --channel "$channel" >/dev/null 2>&1; then
    fail "watch accepted Board CLI message reference $channel as a channel"
  fi
  if pb poll --channel "$channel" >/dev/null 2>&1; then
    fail "poll accepted Board CLI message reference $channel as a channel"
  fi
  assert_absent "$TEST_HOME/state/procevent/board-ambiguous.source" "ambiguous channels leave no registration"
  [ ! -s "$STUB_LOG" ] || fail "ambiguous channel reached a checkpoint or wait"
done
out=$(pb poll --thread 2026 --timeout 5)
assert_contains "$out" "status: reply" "numeric thread watches remain available"
out=$(pb poll --channel 2026/releases --timeout 5)
assert_contains "$out" "status: message" "numeric path segments remain channel watches"
pass "channel watches reject ambiguous message references without blocking thread watches"

JQ_FAIL_DIR="$TMP_ROOT/jq-failure"; mkdir -p "$JQ_FAIL_DIR"
cat > "$JQ_FAIL_DIR/jq" <<'SH'
#!/usr/bin/env bash
exit 1
SH
chmod +x "$JQ_FAIL_DIR/jq"
for failure in missing permissions profile encoding; do
  setup_home
  printf 'url=%s\n' "$API_URL" > "$TEST_HOME/config/board"
  BOARD_PROFILE='' pb arm preparation --channel fleet/onboarding --after 100 >/dev/null
  : > "$STUB_LOG"
  case "$failure" in
    missing) rm "$TEST_HOME/config/board"; out=$(registered_poll board-preparation 2>/dev/null) ;;
    permissions) chmod 644 "$TEST_HOME/config/board"; out=$(registered_poll board-preparation 2>/dev/null) ;;
    profile) out=$(BOARD_PROFILE='invalid profile' registered_poll board-preparation 2>/dev/null) ;;
    encoding) out=$(PATH="$JQ_FAIL_DIR:$PATH" registered_poll board-preparation 2>/dev/null) ;;
  esac
  expect_code 0 "$?" "poll captures $failure preparation failure instead of exiting without a result"
  printf '%s\n' "$out" > "$TMP_ROOT/preparation.result"
  assert_equals error "$(pb classify "$TMP_ROOT/preparation.result")" "$failure preparation failure produces an error result"
  assert_contains "$out" "detail: config exit=0 bytes=0" "$failure preparation failure stores the config code without a CLI wait"
  pb terminal "$TMP_ROOT/preparation.result" || fail "$failure preparation failure is not terminal"
  if pb silent "$TMP_ROOT/preparation.result"; then fail "$failure preparation failure was declared silent"; fi
  [ ! -s "$STUB_LOG" ] || fail "failed scope preparation reached the wait CLI"
  case "$failure" in
    profile)
      if BOARD_PROFILE='invalid profile' pb arm refused --channel fleet/onboarding --after 100 >/dev/null 2>&1; then
        fail "arm accepted an invalid effective profile"
      fi ;;
    encoding)
      if PATH="$JQ_FAIL_DIR:$PATH" pb arm refused --channel fleet/onboarding --after 100 >/dev/null 2>&1; then
        fail "arm accepted scope encoding failure"
      fi ;;
  esac
  assert_absent "$TEST_HOME/state/procevent/board-refused.source" "failed arm never registers a watch"
  pb retire preparation >/dev/null
done
setup_home
pb arm preparation --channel fleet/onboarding --after 100 >/dev/null
rm "$TEST_HOME/config/board"
pe start board-preparation >/dev/null || fail "generic runner could not capture the preparation failure"
assert_present "$TEST_HOME/state/procevent-inbox/board-preparation.1.result" "the runner durably captures preparation errors"
assert_equals error "$(pb classify "$TEST_HOME/state/procevent-inbox/board-preparation.1.result")" "the durable failure is an error"
assert_absent "$TEST_HOME/state/procevent/board-preparation.source" "the runner retires a failed watch instead of silently retrying"
pass "scope preparation failures are captured, non-silent, terminal results"

# --- arm checkpoints before the first wait; timeout and crash cannot reset its floor -------
for target_kind in channel thread; do
  setup_home
  if [ "$target_kind" = channel ]; then target=fleet/onboarding; else target=436; fi
  pb arm checkpoint "--$target_kind" "$target" --as firstmate --timeout 5 >/dev/null
  : > "$STUB_LOG"
  out=$(WAIT_MODE=pending registered_poll board-checkpoint)
  assert_contains "$out" "cursor: 141" "a crash before first capture retains the checkpoint"
  assert_grep "--after 120" "$STUB_LOG" "the durable registration starts from the board read cursor"
  out=$(WAIT_MODE=timeout registered_poll board-checkpoint)
  mkdir -p "$TEST_HOME/state/procevent-inbox"
  printf '%s\n' "$out" > "$TEST_HOME/state/procevent-inbox/board-checkpoint.1.result"
  out=$(WAIT_MODE=pending registered_poll board-checkpoint)
  assert_contains "$out" "id: 140" "arrival after timeout is captured on restart"
  : > "$STUB_LOG"
  out=$(BOARD_URL="$API_URL/another" registered_poll board-checkpoint)
  assert_contains "$out" "status: error" "a changed endpoint cannot reuse the saved arm checkpoint"
  assert_contains "$out" "detail: scope exit=0 bytes=0" "a changed endpoint stores the scope code without CLI text"
  [ ! -s "$STUB_LOG" ] || fail "scope mismatch still reached the board CLI"
  pb retire checkpoint >/dev/null
  pb arm checkpoint --channel different --after 100 >/dev/null
  : > "$STUB_LOG"
  registered_poll board-checkpoint >/dev/null
  assert_grep "--after 100" "$STUB_LOG" "retired name reuse never inherits another target's cursor"
  pb retire checkpoint >/dev/null
done
setup_home
if READ_MODE=invalid pb arm invalid --channel fleet/onboarding >/dev/null 2>&1; then
  fail "arm accepted a missing initial checkpoint"
fi
assert_absent "$TEST_HOME/state/procevent/board-invalid.source" "failed checkpoint leaves no registration"
pass "channel and thread checkpoints survive timeout, crash, and retired name reuse"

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
