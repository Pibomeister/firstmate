#!/usr/bin/env bash
# Codex hook commands must survive the Windows launch path.
# PowerShell strips single quotes and launches bash. That bash runs
# /bin/bash -c on the remaining text and does not escape double quotes.
# A command with quotes, parentheses, or dollar substitutions is rejected
# before the hook runs. The frozen fixture is that rejected command text.
# The live registration must stay a quote-free call to bin/fm-codex-hook.sh.
# shellcheck disable=SC1091
set -u

. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-codex-win-hooks) || fail "no scratch root"
ORIGIN_HOOKS="$ROOT/tests/fixtures/codex-hooks-win-bash-exe-broken.json"
LIVE_HOOKS="$ROOT/.codex/hooks.json"
HOOK="$ROOT/bin/fm-codex-hook.sh"

# wsl_bash_exe_wrap runs one hooks.json command the way Windows does:
# drop single quotes, drop the leading bash token, then /bin/bash -c on the
# remainder with inner double quotes left unescaped. Stdin is the hook payload.
wsl_bash_exe_wrap() { # <command> <cwd> <stdout> <stderr>
  local command=$1 cwd=$2 out=$3 err=$4 stripped rest line code
  stripped=$(printf '%s' "$command" | tr -d "'")
  case "$stripped" in
    "bash "*) rest=${stripped#"bash "} ;;
    *)
      printf 'hook command does not start with bash\n' > "$err"
      return 2
      ;;
  esac
  line="/bin/bash -c \"${rest}\""
  printf '%s\n' "$line" > "$TMP_ROOT/wsl-wrap.sh"
  (cd "$cwd" && LC_ALL=C /bin/bash "$TMP_ROOT/wsl-wrap.sh") > "$out" 2> "$err"
  code=$?
  return "$code"
}

write_stub() { # <path>
  cat > "$1" <<'EOF'
#!/usr/bin/env bash
log=${FM_HOOK_LOG:-}
if [ -n "$log" ]; then
  {
    printf 'script=%s\n' "${0##*/}"
    printf 'argc=%s args=%s\n' "$#" "$*"
    printf 'stdin='
    cat
    printf '\n'
  } >> "$log"
else
  cat >/dev/null
fi
if [ -n "${FM_HOOK_STDERR:-}" ]; then
  printf '%s' "$FM_HOOK_STDERR" >&2
fi
if [ -n "${FM_HOOK_STDOUT:-}" ]; then
  printf '%s' "$FM_HOOK_STDOUT"
fi
exit "${FM_HOOK_CODE:-0}"
EOF
  chmod +x "$1"
}

install_sentinels() { # <dir>
  local dir=$1 name
  mkdir -p "$dir/bin"
  for name in \
    fm-sessionstart-run.sh \
    fm-arm-pretool-check.sh \
    fm-cd-pretool-check.sh \
    fm-kill-pretool-check.sh \
    fm-turnend-guard.sh \
    fm-codex-stop-park.sh
  do
    write_stub "$dir/bin/$name"
  done
}

# A root whose tracked hooks name each target, so the self-check can pass.
install_checked_root() { # <dir> [registration]
  local dir=$1
  install_sentinels "$dir"
  mkdir -p "$dir/.codex"
  : > "$dir/AGENTS.md"
  cp "$HOOK" "$dir/bin/fm-codex-hook.sh"
  chmod +x "$dir/bin/fm-codex-hook.sh"
  cp "${2:-$LIVE_HOOKS}" "$dir/.codex/hooks.json" || fail "cannot stage hook registration"
}

each_command() { # <hooks.json> <callback>
  local file=$1 callback=$2 rows kind command crlf_kind crlf_command
  rows=$(jq -er --arg file "$file" --arg live "$LIVE_HOOKS" '
    [.hooks | to_entries | sort_by(.key)[] |
      .key as $event | .value[] | .matcher as $matcher | .hooks[] |
      [$event, $matcher, .timeout, (if has("async") then .async else false end), .type, .command]
    ] as $actual |
    [
      ["PreToolUse", "Bash", 10, false, "command", "bash bin/fm-codex-hook.sh pretool fm-arm-pretool-check.sh"],
      ["PreToolUse", "Bash", 10, false, "command", "bash bin/fm-codex-hook.sh pretool fm-cd-pretool-check.sh"],
      ["PreToolUse", "Bash", 10, false, "command", "bash bin/fm-codex-hook.sh pretool fm-kill-pretool-check.sh"],
      ["SessionStart", null, 180, false, "command", "bash bin/fm-codex-hook.sh session-start fm-sessionstart-run.sh"],
      ["Stop", null, 30, false, "command", "bash bin/fm-codex-hook.sh stop-guard fm-turnend-guard.sh"],
      ["Stop", null, 2147483647, true, "command", "bash bin/fm-codex-hook.sh stop-async fm-codex-stop-park.sh"]
    ] as $expected |
    if ($actual | map(.[:-1])) != ($expected | map(.[:-1])) or
       ($file == $live and $actual != $expected)
    then error("unexpected Codex hook routes")
    else $actual[] | (if .[3] then "async" else "sync" end) + "\t" + .[-1]
    end
  ' "$file") || fail "invalid hook inventory in $file"
  # jq.exe writes CRLF. A leftover CR makes the command text miss.
  IFS=$'\t' read -r crlf_kind crlf_command <<< $'sync\r\tbash bin/probe.sh\r' \
    || fail "CRLF jq probe row did not read"
  case "$crlf_kind$crlf_command" in
    *$'\r'*) ;;
    *) fail "carriage return fixture collapsed before the strip" ;;
  esac
  crlf_kind=${crlf_kind%$'\r'}
  crlf_command=${crlf_command%$'\r'}
  [ "$crlf_kind" = sync ] || fail "CRLF jq kind did not strip"
  [ "$crlf_command" = "bash bin/probe.sh" ] || fail "CRLF jq command did not strip"
  while IFS=$'\t' read -r kind command; do
    kind=${kind%$'\r'}
    command=${command%$'\r'}
    [ -n "$command" ] || fail "empty hook command in $file"
    "$callback" "$command" "$kind"
  done <<< "$rows"
}

assert_call() {
  local log=$1 script=$2 payload=$3
  shift 3
  assert_equals "script=$script
argc=$# args=$*
stdin=$payload" "$(cat "$log")" "target invocation for $script"
}

run_hook() { # <cwd> <payload> <stdout> <stderr> <mode> <script> [env...]
  local cwd=$1 payload=$2 out=$3 err=$4 mode=$5 script=$6
  shift 6
  printf '%s' "$payload" | (cd "$cwd" && env "$@" /bin/bash bin/fm-codex-hook.sh "$mode" "$script") > "$out" 2> "$err"
}

test_origin_main_commands_fail_wsl_bash_exe_wrap() {
  local dir log out err
  [ -f "$ORIGIN_HOOKS" ] || fail "frozen Codex hook fixture is missing"
  dir="$TMP_ROOT/origin-fail"
  log="$TMP_ROOT/origin-fail.log"
  out="$TMP_ROOT/origin-fail.out"
  err="$TMP_ROOT/origin-fail.err"
  install_checked_root "$dir" "$ORIGIN_HOOKS"
  # shellcheck disable=SC2329
  origin_one() {
    local command=$1 kind=$2 code
    : > "$log"
    : > "$out"
    : > "$err"
    code=0
    printf '%s' '{"probe":1}' | FM_HOOK_LOG="$log" wsl_bash_exe_wrap "$command" "$dir" "$out" "$err" || code=$?
    [ "$code" -ne 0 ] || fail "frozen $kind command survived the Windows wrap"
    [ -s "$err" ] || fail "frozen $kind command produced no diagnostic"
    [ ! -s "$log" ] || fail "frozen $kind command ran a hook script: $(cat "$log")"
    if [ "$kind" = async ]; then
      assert_contains "$(cat "$err")" "invalid option" "async Stop must be rejected before the park runs"
    else
      assert_contains "$(cat "$err")" "syntax error near unexpected token" "sync hook must fail while the command is still being parsed"
    fi
  }
  each_command "$ORIGIN_HOOKS" origin_one
  pass "frozen Codex commands fail the Windows bash wrap and run no hook"
}

test_live_commands_survive_wsl_bash_exe_wrap() {
  local dir log out err direct_out direct_err
  dir="$TMP_ROOT/live-ok"
  log="$TMP_ROOT/live-ok.log"
  out="$TMP_ROOT/live-ok.out"
  err="$TMP_ROOT/live-ok.err"
  direct_out="$TMP_ROOT/live-direct.out"
  direct_err="$TMP_ROOT/live-direct.err"
  install_checked_root "$dir"
  # shellcheck disable=SC2329
  live_one() {
    local command=$1 target code
    target=${command##* }
    set --
    case "$target" in
      fm-sessionstart-run.sh) target=fm-codex-stop-park.sh; set -- --session-start ;;
      fm-turnend-guard.sh) target=fm-codex-stop-park.sh; set -- --guard ;;
    esac
    : > "$log"
    code=0
    printf '%s' '{"probe":1}' | FM_HOOK_LOG="$log" wsl_bash_exe_wrap "$command" "$dir" "$out" "$err" || code=$?
    expect_code 0 "$code" "Windows wrap of $command"
    assert_call "$log" "$target" '{"probe":1}' "$@"
    : > "$log"
    code=0
    printf '%s' '{"probe":1}' | (cd "$dir" && FM_HOOK_LOG="$log" /bin/bash -c "$command") > "$direct_out" 2> "$direct_err" || code=$?
    expect_code 0 "$code" "direct launch of $command"
    assert_call "$log" "$target" '{"probe":1}' "$@"
  }
  each_command "$LIVE_HOOKS" live_one
  pass "live Codex commands survive the Windows bash wrap"
}

test_session_start_routes_and_stands_down() {
  local dir log out err code
  [ -x "$HOOK" ] || fail "bin/fm-codex-hook.sh is missing"
  dir="$TMP_ROOT/session"
  log="$TMP_ROOT/session.log"
  out="$TMP_ROOT/session.out"
  err="$TMP_ROOT/session.err"
  install_checked_root "$dir"
  rm -f "$dir/bin/fm-codex-stop-park.sh"
  : > "$log"
  code=0
  run_hook "$dir" '{"s":1}' "$out" "$err" session-start fm-sessionstart-run.sh \
    FM_HOOK_LOG="$log" || code=$?
  expect_code 0 "$code" "session-start direct route"
  assert_call "$log" fm-sessionstart-run.sh '{"s":1}'
  [ ! -s "$out" ] || fail "session-start must not invent stdout: $(cat "$out")"

  write_stub "$dir/bin/fm-codex-stop-park.sh"
  : > "$log"
  code=0
  run_hook "$dir" '{"s":2}' "$out" "$err" session-start fm-sessionstart-run.sh \
    FM_HOOK_LOG="$log" || code=$?
  expect_code 0 "$code" "session-start park route"
  assert_call "$log" fm-codex-stop-park.sh '{"s":2}' --session-start

  : > "$log"
  code=0
  run_hook "$dir" '{"s":3}' "$out" "$err" session-start fm-sessionstart-run.sh \
    FM_HOOK_LOG="$log" FM_HOOK_CODE=4 FM_HOOK_STDOUT='kept' FM_HOOK_STDERR='why' || code=$?
  expect_code 4 "$code" "session-start must propagate the target status"
  assert_equals "kept" "$(cat "$out")" "session-start must keep target stdout"
  assert_equals "why" "$(cat "$err")" "session-start must keep target stderr"

  stand_down_session() {
    local label=$1
    shift
    : > "$log"
    code=0
    run_hook "$dir" '{"s":9}' "$out" "$err" session-start fm-sessionstart-run.sh \
      FM_HOOK_LOG="$log" "$@" || code=$?
    expect_code 0 "$code" "session-start $label"
    [ ! -s "$log" ] || fail "session-start $label ran a hook: $(cat "$log")"
    [ ! -s "$out" ] || fail "session-start $label printed stdout: $(cat "$out")"
  }
  : > "$log"
  code=0
  run_hook "$dir" '' "$out" "$err" session-start fm-sessionstart-run.sh FM_HOOK_LOG="$log" || code=$?
  expect_code 0 "$code" "session-start empty payload"
  [ ! -s "$log" ] || fail "session-start empty payload ran a hook"
  [ ! -s "$out" ] || fail "session-start empty payload printed stdout"

  mv "$dir/bin/fm-sessionstart-run.sh" "$dir/bin/fm-sessionstart-run.sh.saved" || fail "cannot hide target"
  stand_down_session "missing script"
  mv "$dir/bin/fm-sessionstart-run.sh.saved" "$dir/bin/fm-sessionstart-run.sh" || fail "cannot restore target"
  rm -f "$dir/AGENTS.md"
  stand_down_session "outside a firstmate root"
  : > "$dir/AGENTS.md"
  printf '{' > "$dir/.codex/hooks.json"
  stand_down_session "malformed registration"
  printf '%s\n' '{"hooks":{}}' > "$dir/.codex/hooks.json"
  stand_down_session "registration omits the session script"
  install_checked_root "$dir"
  fakebin=$(fm_fakebin "$TMP_ROOT/session-nojq")
  ln -s "$(command -v bash)" "$fakebin/bash"
  ln -s "$(command -v cat)" "$fakebin/cat"
  stand_down_session "missing jq" PATH="$fakebin"
  : > "$log"
  code=0
  run_hook "$dir" '{"s":1}' "$out" "$err" session-start fm-arm-pretool-check.sh \
    FM_HOOK_LOG="$log" || code=$?
  expect_code 0 "$code" "session-start rejects a mismatched script"
  [ ! -s "$log" ] || fail "mismatched session-start ran a hook"
  [ ! -s "$out" ] || fail "mismatched session-start printed stdout"
  pass "session-start routes the payload and stands down safely"
}

test_pretool_hooks_forward_payload_and_status() {
  local dir log out err code script
  [ -x "$HOOK" ] || fail "bin/fm-codex-hook.sh is missing"
  dir="$TMP_ROOT/pretool"
  log="$TMP_ROOT/pretool.log"
  out="$TMP_ROOT/pretool.out"
  err="$TMP_ROOT/pretool.err"
  install_checked_root "$dir"
  rm -f "$dir/bin/fm-codex-stop-park.sh"
  for script in fm-arm-pretool-check.sh fm-cd-pretool-check.sh fm-kill-pretool-check.sh; do
    : > "$log"
    code=0
    run_hook "$dir" "{\"tool\":\"$script\"}" "$out" "$err" pretool "$script" \
      FM_HOOK_LOG="$log" FM_HOOK_CODE=2 FM_HOOK_STDERR='blocked' || code=$?
    expect_code 2 "$code" "$script must propagate a block"
    assert_equals "blocked" "$(cat "$err")" "$script must keep stderr"
    [ ! -s "$out" ] || fail "$script invented stdout: $(cat "$out")"
    assert_call "$log" "$script" "{\"tool\":\"$script\"}"
    assert_not_contains "$(cat "$out")" "{}" "$script must not print a Stop object"
  done
  : > "$log"
  code=0
  run_hook "$dir" '' "$out" "$err" pretool fm-arm-pretool-check.sh FM_HOOK_LOG="$log" || code=$?
  expect_code 0 "$code" "pretool empty payload"
  [ ! -s "$log" ] || fail "pretool empty payload ran a hook"
  [ ! -s "$out" ] || fail "pretool empty payload printed stdout"
  mv "$dir/bin/fm-cd-pretool-check.sh" "$dir/bin/fm-cd-pretool-check.sh.saved" || fail "cannot hide target"
  : > "$log"
  code=0
  run_hook "$dir" '{"x":1}' "$out" "$err" pretool fm-cd-pretool-check.sh FM_HOOK_LOG="$log" || code=$?
  expect_code 0 "$code" "pretool missing script"
  [ ! -s "$log" ] || fail "pretool missing script ran a hook"
  mv "$dir/bin/fm-cd-pretool-check.sh.saved" "$dir/bin/fm-cd-pretool-check.sh" || fail "cannot restore target"
  rm -f "$dir/AGENTS.md"
  : > "$log"
  code=0
  run_hook "$dir" '{"x":1}' "$out" "$err" pretool fm-kill-pretool-check.sh FM_HOOK_LOG="$log" || code=$?
  expect_code 0 "$code" "pretool outside a firstmate root"
  [ ! -s "$log" ] || fail "pretool outside a firstmate root ran a hook"
  [ ! -s "$out" ] || fail "pretool outside a firstmate root printed stdout"
  pass "PreToolUse hooks forward payload and status"
}

test_stop_guard_json_and_failures() {
  local dir log out err code other fakebin
  [ -x "$HOOK" ] || fail "bin/fm-codex-hook.sh is missing"
  dir="$TMP_ROOT/guard"
  log="$TMP_ROOT/guard.log"
  out="$TMP_ROOT/guard.out"
  err="$TMP_ROOT/guard.err"
  install_checked_root "$dir"
  rm -f "$dir/bin/fm-codex-stop-park.sh"
  : > "$log"
  code=0
  run_hook "$dir" '{"stop":1}' "$out" "$err" stop-guard fm-turnend-guard.sh \
    FM_HOOK_LOG="$log" || code=$?
  expect_code 0 "$code" "silent Stop guard"
  assert_equals "{}" "$(cat "$out")" "silent Stop guard must print one object"
  assert_call "$log" fm-turnend-guard.sh '{"stop":1}'
  [ ! -s "$err" ] || fail "silent Stop guard printed stderr: $(cat "$err")"

  : > "$log"
  code=0
  run_hook "$dir" '{"stop":1}' "$out" "$err" stop-guard fm-turnend-guard.sh \
    FM_HOOK_LOG="$log" FM_HOOK_STDOUT='{"systemMessage":"keep"}' || code=$?
  expect_code 0 "$code" "Stop guard with stdout"
  assert_equals '{"systemMessage":"keep"}' "$(cat "$out")" "Stop guard must keep target stdout"

  : > "$log"
  code=0
  run_hook "$dir" '{"stop":1}' "$out" "$err" stop-guard fm-turnend-guard.sh \
    FM_HOOK_LOG="$log" FM_HOOK_CODE=2 FM_HOOK_STDERR='continue supervision' || code=$?
  expect_code 2 "$code" "Stop guard block"
  [ ! -s "$out" ] || fail "blocking Stop guard printed stdout: $(cat "$out")"
  assert_equals "continue supervision" "$(cat "$err")" "Stop guard must keep stderr"

  : > "$log"
  code=0
  run_hook "$dir" '{"stop":1}' "$out" "$err" stop-guard fm-turnend-guard.sh \
    FM_HOOK_LOG="$log" FM_HOOK_CODE=1 FM_HOOK_STDOUT='guard diagnostic' FM_HOOK_STDERR='guard failed' || code=$?
  expect_code 1 "$code" "Stop guard failure"
  assert_equals "guard diagnostic" "$(cat "$out")" "failed Stop guard must keep stdout"
  assert_equals "guard failed" "$(cat "$err")" "failed Stop guard must keep stderr"

  write_stub "$dir/bin/fm-codex-stop-park.sh"
  : > "$log"
  code=0
  run_hook "$dir" '{"stop":1}' "$out" "$err" stop-guard fm-turnend-guard.sh \
    FM_HOOK_LOG="$log" || code=$?
  expect_code 0 "$code" "Stop guard park route"
  assert_call "$log" fm-codex-stop-park.sh '{"stop":1}' --guard
  assert_equals "{}" "$(cat "$out")" "park Stop guard must still print one object when the park is silent"

  : > "$log"
  code=0
  run_hook "$dir" '' "$out" "$err" stop-guard fm-turnend-guard.sh FM_HOOK_LOG="$log" || code=$?
  expect_code 0 "$code" "Stop guard empty payload"
  assert_equals "{}" "$(cat "$out")" "empty Stop guard must print one object"
  [ ! -s "$log" ] || fail "empty Stop guard ran a hook"

  mv "$dir/bin/fm-turnend-guard.sh" "$dir/bin/fm-turnend-guard.sh.saved" || fail "cannot hide target"
  rm -f "$dir/bin/fm-codex-stop-park.sh"
  : > "$log"
  code=0
  run_hook "$dir" '{"stop":1}' "$out" "$err" stop-guard fm-turnend-guard.sh FM_HOOK_LOG="$log" || code=$?
  expect_code 0 "$code" "Stop guard missing script"
  assert_equals "{}" "$(cat "$out")" "missing Stop guard must print one object"
  [ ! -s "$log" ] || fail "missing Stop guard ran a hook"
  mv "$dir/bin/fm-turnend-guard.sh.saved" "$dir/bin/fm-turnend-guard.sh" || fail "cannot restore target"

  other="$TMP_ROOT/guard-other"
  mkdir -p "$other/bin"
  cp "$HOOK" "$other/bin/fm-codex-hook.sh"
  chmod +x "$other/bin/fm-codex-hook.sh"
  install_sentinels "$other"
  : > "$log"
  code=0
  run_hook "$other" '{"stop":1}' "$out" "$err" stop-guard fm-turnend-guard.sh FM_HOOK_LOG="$log" || code=$?
  expect_code 0 "$code" "Stop guard outside a firstmate root"
  assert_equals "{}" "$(cat "$out")" "foreign Stop guard must print one object"
  [ ! -s "$log" ] || fail "foreign Stop guard ran a hook"

  printf '{' > "$dir/.codex/hooks.json"
  : > "$log"
  code=0
  run_hook "$dir" '{"stop":1}' "$out" "$err" stop-guard fm-turnend-guard.sh FM_HOOK_LOG="$log" || code=$?
  expect_code 0 "$code" "Stop guard malformed registration"
  assert_equals "{}" "$(cat "$out")" "malformed Stop guard must print one object"
  [ ! -s "$log" ] || fail "malformed Stop guard ran a hook"

  fakebin=$(fm_fakebin "$TMP_ROOT/guard-nojq")
  ln -s "$(command -v bash)" "$fakebin/bash"
  ln -s "$(command -v cat)" "$fakebin/cat"
  install_checked_root "$dir"
  rm -f "$dir/bin/fm-codex-stop-park.sh"
  : > "$log"
  code=0
  run_hook "$dir" '{"stop":1}' "$out" "$err" stop-guard fm-turnend-guard.sh \
    FM_HOOK_LOG="$log" PATH="$fakebin" || code=$?
  expect_code 0 "$code" "Stop guard missing jq"
  assert_equals "{}" "$(cat "$out")" "Stop guard without jq must print one object"
  [ ! -s "$log" ] || fail "Stop guard without jq ran a hook"

  : > "$log"
  code=0
  run_hook "$dir" '{"stop":1}' "$out" "$err" stop-guard fm-arm-pretool-check.sh \
    FM_HOOK_LOG="$log" || code=$?
  expect_code 0 "$code" "Stop guard rejects a mismatched script"
  [ ! -s "$out" ] || fail "mismatched Stop guard printed a success object"
  [ ! -s "$log" ] || fail "mismatched Stop guard ran a hook"
  pass "Stop guard prints one object and preserves failures"
}

test_stop_async_forwards_stdin() {
  local dir log out err code other
  [ -x "$HOOK" ] || fail "bin/fm-codex-hook.sh is missing"
  dir="$TMP_ROOT/async"
  log="$TMP_ROOT/async.log"
  out="$TMP_ROOT/async.out"
  err="$TMP_ROOT/async.err"
  install_checked_root "$dir"
  rm -f "$dir/.codex/hooks.json"
  : > "$log"
  code=0
  run_hook "$dir" '{"async":1}' "$out" "$err" stop-async fm-codex-stop-park.sh \
    FM_HOOK_LOG="$log" || code=$?
  expect_code 0 "$code" "async Stop"
  assert_call "$log" fm-codex-stop-park.sh '{"async":1}'
  [ ! -s "$out" ] || fail "async Stop printed stdout: $(cat "$out")"

  : > "$log"
  code=0
  run_hook "$dir" '{"async":1}' "$out" "$err" stop-async fm-codex-stop-park.sh \
    FM_HOOK_LOG="$log" FM_HOOK_CODE=5 FM_HOOK_STDOUT='parked' || code=$?
  expect_code 5 "$code" "async Stop must propagate the park status"
  assert_equals "parked" "$(cat "$out")" "async Stop must keep park stdout"

  rm -f "$dir/bin/fm-codex-stop-park.sh"
  : > "$log"
  code=0
  run_hook "$dir" '{"async":1}' "$out" "$err" stop-async fm-codex-stop-park.sh \
    FM_HOOK_LOG="$log" || code=$?
  expect_code 0 "$code" "async Stop missing script"
  [ ! -s "$log" ] || fail "missing async Stop ran a hook"
  [ ! -s "$out" ] || fail "missing async Stop printed stdout"

  other="$TMP_ROOT/async-other"
  mkdir -p "$other/bin"
  cp "$HOOK" "$other/bin/fm-codex-hook.sh"
  chmod +x "$other/bin/fm-codex-hook.sh"
  install_sentinels "$other"
  : > "$log"
  code=0
  run_hook "$other" '{"async":1}' "$out" "$err" stop-async fm-codex-stop-park.sh \
    FM_HOOK_LOG="$log" || code=$?
  expect_code 0 "$code" "async Stop outside a firstmate root"
  [ ! -s "$log" ] || fail "foreign async Stop ran a hook"
  [ ! -s "$out" ] || fail "foreign async Stop printed stdout"

  : > "$log"
  code=0
  run_hook "$dir" '{"async":1}' "$out" "$err" nope fm-codex-stop-park.sh \
    FM_HOOK_LOG="$log" || code=$?
  expect_code 0 "$code" "unknown mode"
  [ ! -s "$log" ] || fail "unknown mode ran a hook"
  [ ! -s "$out" ] || fail "unknown mode printed stdout"
  pass "async Stop forwards stdin and stands down without a success object"
}

fm_test_run \
  test_origin_main_commands_fail_wsl_bash_exe_wrap \
  test_live_commands_survive_wsl_bash_exe_wrap \
  test_session_start_routes_and_stands_down \
  test_pretool_hooks_forward_payload_and_status \
  test_stop_guard_json_and_failures \
  test_stop_async_forwards_stdin
