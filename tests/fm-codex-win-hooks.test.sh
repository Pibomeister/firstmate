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
  (cd "$cwd" && /bin/bash "$TMP_ROOT/wsl-wrap.sh") > "$out" 2> "$err"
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
    printf 'args=%s\n' "$*"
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
install_checked_root() { # <dir>
  local dir=$1
  install_sentinels "$dir"
  mkdir -p "$dir/.codex"
  : > "$dir/AGENTS.md"
  cp "$HOOK" "$dir/bin/fm-codex-hook.sh"
  chmod +x "$dir/bin/fm-codex-hook.sh"
  cat > "$dir/.codex/hooks.json" <<'EOF'
{
  "hooks": {
    "SessionStart": [{"hooks": [{"command": "fm-sessionstart-run.sh"}]}],
    "PreToolUse": [{"hooks": [
      {"command": "fm-arm-pretool-check.sh"},
      {"command": "fm-cd-pretool-check.sh"},
      {"command": "fm-kill-pretool-check.sh"}
    ]}],
    "Stop": [{"hooks": [{"command": "fm-turnend-guard.sh"}]}]
  }
}
EOF
}

each_command() { # <hooks.json> <callback>
  local file=$1 callback=$2 command kind count i
  count=0
  i=0
  while [ "$i" -lt 6 ]; do
    command=$(jq -r --argjson i "$i" '
      [
        .hooks.SessionStart[0].hooks[0],
        .hooks.PreToolUse[0].hooks[0],
        .hooks.PreToolUse[0].hooks[1],
        .hooks.PreToolUse[0].hooks[2],
        .hooks.Stop[0].hooks[0],
        .hooks.Stop[0].hooks[1]
      ][$i].command
    ' "$file")
    kind=$(jq -r --argjson i "$i" '
      [
        .hooks.SessionStart[0].hooks[0],
        .hooks.PreToolUse[0].hooks[0],
        .hooks.PreToolUse[0].hooks[1],
        .hooks.PreToolUse[0].hooks[2],
        .hooks.Stop[0].hooks[0],
        .hooks.Stop[0].hooks[1]
      ][$i] | if .async == true then "async" else "sync" end
    ' "$file")
    [ -n "$command" ] || fail "empty hook command in $file"
    "$callback" "$command" "$kind"
    count=$((count + 1))
    i=$((i + 1))
  done
  [ "$count" -eq 6 ] || fail "$file does not have the six Codex hook commands"
}

hook_commands() {
  jq -r '
    .hooks.SessionStart[0].hooks[0].command,
    .hooks.PreToolUse[0].hooks[0].command,
    .hooks.PreToolUse[0].hooks[1].command,
    .hooks.PreToolUse[0].hooks[2].command,
    .hooks.Stop[0].hooks[0].command,
    .hooks.Stop[0].hooks[1].command
  ' "$LIVE_HOOKS"
}

run_hook() { # <cwd> <payload> <stdout> <stderr> <mode> <script> [env...]
  local cwd=$1 payload=$2 out=$3 err=$4 mode=$5 script=$6
  shift 6
  printf '%s' "$payload" | (cd "$cwd" && env "$@" /bin/bash bin/fm-codex-hook.sh "$mode" "$script") > "$out" 2> "$err"
}

test_origin_main_commands_fail_wsl_bash_exe_wrap() {
  local dir log out err command kind code
  [ -f "$ORIGIN_HOOKS" ] || fail "frozen Codex hook fixture is missing"
  dir="$TMP_ROOT/origin-fail"
  log="$TMP_ROOT/origin-fail.log"
  out="$TMP_ROOT/origin-fail.out"
  err="$TMP_ROOT/origin-fail.err"
  install_sentinels "$dir"
  : > "$log"
  origin_one() {
    command=$1
    kind=$2
    : > "$log"
    : > "$out"
    : > "$err"
    code=0
    printf '%s' '{"probe":1}' | wsl_bash_exe_wrap "$command" "$dir" "$out" "$err" || code=$?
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
  local dir log out err direct_out direct_err command kind code expected
  local -a expected_commands
  expected_commands=(
    "bash bin/fm-codex-hook.sh session-start fm-sessionstart-run.sh"
    "bash bin/fm-codex-hook.sh pretool fm-arm-pretool-check.sh"
    "bash bin/fm-codex-hook.sh pretool fm-cd-pretool-check.sh"
    "bash bin/fm-codex-hook.sh pretool fm-kill-pretool-check.sh"
    "bash bin/fm-codex-hook.sh stop-guard fm-turnend-guard.sh"
    "bash bin/fm-codex-hook.sh stop-async fm-codex-stop-park.sh"
  )
  dir="$TMP_ROOT/live-ok"
  log="$TMP_ROOT/live-ok.log"
  out="$TMP_ROOT/live-ok.out"
  err="$TMP_ROOT/live-ok.err"
  direct_out="$TMP_ROOT/live-direct.out"
  direct_err="$TMP_ROOT/live-direct.err"
  install_sentinels "$dir"
  mkdir -p "$dir/.codex"
  : > "$dir/AGENTS.md"
  cat > "$dir/.codex/hooks.json" <<'EOF'
{
  "hooks": {
    "SessionStart": [{"hooks": [{"command": "fm-sessionstart-run.sh"}]}],
    "PreToolUse": [{"hooks": [
      {"command": "fm-arm-pretool-check.sh"},
      {"command": "fm-cd-pretool-check.sh"},
      {"command": "fm-kill-pretool-check.sh"}
    ]}],
    "Stop": [{"hooks": [{"command": "fm-turnend-guard.sh"}]}]
  }
}
EOF
  if [ -f "$HOOK" ]; then
    cp "$HOOK" "$dir/bin/fm-codex-hook.sh"
    chmod +x "$dir/bin/fm-codex-hook.sh"
  fi
  index=0
  live_one() {
    command=$1
    kind=$2
    expected=${expected_commands[$index]}
    index=$((index + 1))
    : > "$log"
    code=0
    printf '%s' '{"probe":1}' | (cd "$dir" && FM_HOOK_LOG="$log" wsl_bash_exe_wrap "$command" "$dir" "$out" "$err") || code=$?
    expect_code 0 "$code" "Windows wrap of $command"
    [ -s "$log" ] || fail "Windows wrap of $command did not run a hook"
    assert_contains "$(cat "$log")" "stdin={\"probe\":1}" "Windows wrap of $command dropped the payload"
    assert_equals "$expected" "$command" "live $kind hook command"
    case "$command" in
      *\'*|*\"*|*'('*|*')'*|*';'*|*'$'*|*" -c "*|*" -lc "*)
        fail "live command still has a fragile shell token: $command"
        ;;
    esac
    code=0
    printf '%s' '{"probe":1}' | (cd "$dir" && FM_HOOK_LOG="$log" /bin/bash -c "$command") > "$direct_out" 2> "$direct_err" || code=$?
    expect_code 0 "$code" "direct launch of $command"
  }
  each_command "$LIVE_HOOKS" live_one
  jq -e '.hooks.SessionStart[0].hooks[0].timeout == 180' "$LIVE_HOOKS" >/dev/null \
    || fail "SessionStart timeout changed"
  jq -e '.hooks.PreToolUse[0].matcher == "Bash"' "$LIVE_HOOKS" >/dev/null \
    || fail "PreToolUse matcher changed"
  jq -e '[.hooks.PreToolUse[0].hooks[].timeout] == [10,10,10]' "$LIVE_HOOKS" >/dev/null \
    || fail "PreToolUse timeouts changed"
  jq -e '.hooks.Stop[0].hooks[0].timeout == 30' "$LIVE_HOOKS" >/dev/null \
    || fail "Stop guard timeout changed"
  jq -e '.hooks.Stop[0].hooks[1].async == true and .hooks.Stop[0].hooks[1].timeout == 2147483647' "$LIVE_HOOKS" >/dev/null \
    || fail "async Stop registration changed"
  [ "$(hook_commands | wc -l | tr -d ' ')" -eq 6 ] || fail "live hooks.json command count changed"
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
  assert_contains "$(cat "$log")" "script=fm-sessionstart-run.sh" "session-start must run the session script"
  assert_contains "$(cat "$log")" "args=" "session-start direct route must not add arguments"
  assert_contains "$(cat "$log")" 'stdin={"s":1}' "session-start must forward stdin"
  [ ! -s "$out" ] || fail "session-start must not invent stdout: $(cat "$out")"

  write_stub "$dir/bin/fm-codex-stop-park.sh"
  : > "$log"
  code=0
  run_hook "$dir" '{"s":2}' "$out" "$err" session-start fm-sessionstart-run.sh \
    FM_HOOK_LOG="$log" || code=$?
  expect_code 0 "$code" "session-start park route"
  assert_contains "$(cat "$log")" "script=fm-codex-stop-park.sh" "session-start must prefer the park"
  assert_contains "$(cat "$log")" "args=--session-start" "session-start park arguments"
  assert_not_contains "$(cat "$log")" "script=fm-sessionstart-run.sh" "session-start park must not also run the direct script"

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

  chmod -x "$dir/bin/fm-sessionstart-run.sh"
  stand_down_session "missing script"
  chmod +x "$dir/bin/fm-sessionstart-run.sh"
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
    assert_contains "$(cat "$log")" "script=$script" "$script must be the target"
    assert_contains "$(cat "$log")" "stdin={\"tool\":\"$script\"}" "$script must receive the payload"
    assert_not_contains "$(cat "$out")" "{}" "$script must not print a Stop object"
  done
  : > "$log"
  code=0
  run_hook "$dir" '' "$out" "$err" pretool fm-arm-pretool-check.sh FM_HOOK_LOG="$log" || code=$?
  expect_code 0 "$code" "pretool empty payload"
  [ ! -s "$log" ] || fail "pretool empty payload ran a hook"
  [ ! -s "$out" ] || fail "pretool empty payload printed stdout"
  chmod -x "$dir/bin/fm-cd-pretool-check.sh"
  : > "$log"
  code=0
  run_hook "$dir" '{"x":1}' "$out" "$err" pretool fm-cd-pretool-check.sh FM_HOOK_LOG="$log" || code=$?
  expect_code 0 "$code" "pretool missing script"
  [ ! -s "$log" ] || fail "pretool missing script ran a hook"
  chmod +x "$dir/bin/fm-cd-pretool-check.sh"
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
  assert_contains "$(cat "$log")" "script=fm-turnend-guard.sh" "Stop guard must run the guard"
  assert_contains "$(cat "$log")" 'stdin={"stop":1}' "Stop guard must forward stdin"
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
  assert_contains "$(cat "$log")" "script=fm-codex-stop-park.sh" "Stop guard must prefer the park"
  assert_contains "$(cat "$log")" "args=--guard" "Stop guard park arguments"
  assert_not_contains "$(cat "$log")" "script=fm-turnend-guard.sh" "Stop guard park must not also run the direct guard"
  assert_equals "{}" "$(cat "$out")" "park Stop guard must still print one object when the park is silent"

  : > "$log"
  code=0
  run_hook "$dir" '' "$out" "$err" stop-guard fm-turnend-guard.sh FM_HOOK_LOG="$log" || code=$?
  expect_code 0 "$code" "Stop guard empty payload"
  assert_equals "{}" "$(cat "$out")" "empty Stop guard must print one object"
  [ ! -s "$log" ] || fail "empty Stop guard ran a hook"

  chmod -x "$dir/bin/fm-turnend-guard.sh"
  rm -f "$dir/bin/fm-codex-stop-park.sh"
  : > "$log"
  code=0
  run_hook "$dir" '{"stop":1}' "$out" "$err" stop-guard fm-turnend-guard.sh FM_HOOK_LOG="$log" || code=$?
  expect_code 0 "$code" "Stop guard missing script"
  assert_equals "{}" "$(cat "$out")" "missing Stop guard must print one object"
  [ ! -s "$log" ] || fail "missing Stop guard ran a hook"
  chmod +x "$dir/bin/fm-turnend-guard.sh"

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
  assert_contains "$(cat "$log")" "script=fm-codex-stop-park.sh" "async Stop must exec the park"
  assert_contains "$(cat "$log")" "args=" "async Stop must not add arguments"
  assert_contains "$(cat "$log")" 'stdin={"async":1}' "async Stop must leave stdin for the park"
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
