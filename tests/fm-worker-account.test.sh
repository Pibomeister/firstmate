#!/usr/bin/env bash
# Behavior tests for the opt-in per-home worker account pin
# (config/claude-account, config/pi-account; bin/fm-worker-account-lib.sh).
#
# Each case drives the real fm-spawn.sh through the shared fake tmux, which
# records the launch command, then runs that command in a synthetic pane whose
# ambient environment carries a different account. The fake claude and pi
# answer the sign-in checks the way the real runners do - an environment
# credential counts as signed in, otherwise the selected root's stored login
# decides - and record the account environment and arguments a launched worker
# receives. tests/fm-worker-account-live-e2e.test.sh proves those answers
# against the real runners.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

TMP_ROOT=$(fm_test_tmproot fm-worker-account)
unset LAVISH_AXI_HOST ANTHROPIC_API_KEY CLAUDE_CODE_OAUTH_TOKEN PI_CODING_AGENT_DIR OPENAI_API_KEY

# make_account_fakes <fakebin> <case-dir>
# The fakes cannot read test variables during a sign-in check, which runs with
# a cleared environment, so their log paths are written into them here.
make_account_fakes() {
  local fakebin=$1 dir=$2
  cat > "$fakebin/claude" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = auth ] && [ "\${2:-}" = status ]; then
  printf '%s\n' "\${CLAUDE_CONFIG_DIR-unset}" >> '$dir/claude-checks'
  [ -z "\${ANTHROPIC_API_KEY:-}\${CLAUDE_CODE_OAUTH_TOKEN:-}" ] || exit 0
  [ -f "\${CLAUDE_CONFIG_DIR:-\$HOME/.claude}/.credentials.json" ]
  exit
fi
{
  printf 'CLAUDE_CONFIG_DIR=%s\n' "\${CLAUDE_CONFIG_DIR-unset}"
  printf 'ANTHROPIC_API_KEY=%s\n' "\${ANTHROPIC_API_KEY-unset}"
  printf 'CLAUDE_CODE_OAUTH_TOKEN=%s\n' "\${CLAUDE_CODE_OAUTH_TOKEN-unset}"
  printf 'CLAUDE_CODE_USE_BEDROCK=%s\n' "\${CLAUDE_CODE_USE_BEDROCK-unset}"
} > '$dir/claude-worker'
SH
  cat > "$fakebin/pi" <<SH
#!/usr/bin/env bash
root=\${PI_CODING_AGENT_DIR:-\$HOME/.pi/agent}
case "\${1:-}" in
  --help) printf '%s\n' 'Pi 0.86.1' 'Options: --help --tui-mode <mode>'; exit 0 ;;
  auth)
    provider=\$4
    printf '%s %s\n' "\${PI_CODING_AGENT_DIR-unset}" "\$provider" >> '$dir/pi-checks'
    if [ -f "\$root/old-pi" ]; then echo "Unknown command: auth" >&2; exit 1; fi
    if [ -n "\${OPENAI_API_KEY:-}" ] || grep -qx "\$provider" "\$root/signed-in" 2>/dev/null; then
      printf '{"status":"ready","provider":"%s","authType":"oauth"}\n' "\$provider"
      exit 0
    fi
    if grep -qx "\$provider" "\$root/extension-providers" 2>/dev/null; then
      printf '{"status":"not_ready","provider":"%s","reason":"provider_not_found"}\n' "\$provider"
      exit 1
    fi
    printf '{"status":"not_ready","provider":"%s","reason":"credentials_not_configured"}\n' "\$provider"
    exit 1
    ;;
  --list-models)
    printf 'provider  model  context\n'
    [ ! -f "\$root/listed" ] || cat "\$root/listed"
    exit 0
    ;;
esac
{
  printf 'PI_CODING_AGENT_DIR=%s\n' "\${PI_CODING_AGENT_DIR-unset}"
  printf 'ARGS=%s\n' "\$*"
} > '$dir/pi-worker'
SH
  chmod +x "$fakebin/claude" "$fakebin/pi"
  cp "$fakebin/pi" "$fakebin/pi-signed"
}

# new_case <name> <crew-harness> -> sets CASE HOME_DIR PROJ WT FAKEBIN
new_case() {
  CASE="$TMP_ROOT/$1"
  HOME_DIR="$CASE/home"
  PROJ="$CASE/project"
  WT="$CASE/wt"
  FAKEBIN=$(fm_test_make_spawn_fakebin "$CASE/fake")
  make_account_fakes "$FAKEBIN" "$CASE"
  fm_test_spawn_home "$HOME_DIR" "$2"
  fm_git_worktree "$PROJ" "$WT" "wt-$1"
  mkdir -p "$HOME_DIR/user-home"
  : > "$CASE/launch.log"
}

# signed_in_claude_root <dir>: a Claude config root holding a stored login.
signed_in_claude_root() {
  mkdir -p "$1"
  printf '{}\n' > "$1/.credentials.json"
}

# spawn_ship <id> [fm-spawn args...]: a ship spawn from HOME_DIR whose invoking
# process carries an ambient signed-in Claude root and an ambient API key.
spawn_ship() {
  local id=$1
  shift
  fm_test_spawn_brief "$HOME_DIR" "$id"
  signed_in_claude_root "$CASE/ambient-claude"
  : > "$CASE/launch.log"
  FM_FAKE_LAUNCH_LOG="$CASE/launch.log" FM_TEST_CLAUDE_CONFIG_DIR="$CASE/ambient-claude" \
    ANTHROPIC_API_KEY=ambient-invoker-key \
    fm_test_run_spawn "$HOME_DIR" "$WT" "$FAKEBIN" "$id" "$PROJ" --mode no-mistakes --yolo off "$@"
}

# run_pane: execute the recorded launch in a pane whose ambient environment
# names another account for every runner.
run_pane() {
  env -i HOME="$HOME_DIR/user-home" PATH="$FAKEBIN:$PATH" TERM=xterm \
    CLAUDE_CONFIG_DIR="$CASE/ambient-claude" ANTHROPIC_API_KEY=ambient-pane-key \
    CLAUDE_CODE_OAUTH_TOKEN=ambient-pane-token CLAUDE_CODE_USE_BEDROCK=1 \
    PI_CODING_AGENT_DIR="$CASE/ambient-pi" OPENAI_API_KEY=ambient-pane-openai \
    bash -c "$(cat "$CASE/launch.log")" || fail "the recorded launch failed in the synthetic pane"
}

# assert_refused_before_launch <id> <out> <needle>
assert_refused_before_launch() {
  local id=$1 out=$2 needle=$3
  assert_contains "$out" "$needle" "the refusal should say: $needle"
  assert_absent "$HOME_DIR/state/$id.meta" "a refused spawn must not publish a task record"
  [ ! -s "$CASE/launch.log" ] || fail "a refused spawn must not launch a worker: $(cat "$CASE/launch.log")"
}

test_absent_pin_keeps_the_launch_unchanged() {
  local out rc id=acct-absent
  new_case absent claude
  out=$(spawn_ship "$id"); rc=$?
  expect_code 0 "$rc" "an unpinned Claude spawn should succeed: $out"
  assert_not_contains "$out" "account=" "an unpinned spawn must not report an account"
  assert_no_grep "account=" "$HOME_DIR/state/$id.meta" "an unpinned task record must not carry an account"
  assert_absent "$CASE/claude-checks" "an unpinned spawn must not run a sign-in check"
  run_pane
  assert_grep "CLAUDE_CONFIG_DIR=$CASE/ambient-claude" "$CASE/claude-worker" \
    "an unpinned launch must keep forwarding the invoking process's own Claude root"
  assert_grep "ANTHROPIC_API_KEY=ambient-pane-key" "$CASE/claude-worker" \
    "an unpinned launch must leave the pane's environment credentials alone"

  new_case absent-pi pi
  out=$(spawn_ship acct-absent-pi --model gpt-5.5); rc=$?
  expect_code 0 "$rc" "an unpinned Pi spawn with an unqualified model should succeed: $out"
  assert_not_contains "$(cat "$CASE/launch.log")" "--provider" "an unpinned Pi launch must not add a provider"
  run_pane
  assert_grep "PI_CODING_AGENT_DIR=$CASE/ambient-pi" "$CASE/pi-worker" \
    "an unpinned Pi launch must keep the pane's own Pi root"
  pass "an absent pin leaves Claude and Pi launches exactly as they were"
}

test_claude_pin_selects_the_root_and_sheds_ambient_credentials() {
  local out rc id=acct-claude
  new_case claude-pin claude
  signed_in_claude_root "$CASE/work"
  printf '%s\n' "$CASE/work" > "$HOME_DIR/config/claude-account"
  out=$(spawn_ship "$id"); rc=$?
  expect_code 0 "$rc" "a Claude spawn pinned to a signed-in root should succeed: $out"
  assert_contains "$out" "account=$CASE/work" "the spawn should report the pinned account"
  assert_grep "account=$CASE/work" "$HOME_DIR/state/$id.meta" "the task record should carry the pinned account"
  [ "$(cat "$CASE/claude-checks")" = "$CASE/work" ] \
    || fail "the sign-in check should ask about the pinned root only: $(cat "$CASE/claude-checks")"
  assert_contains "$(cat "$CASE/work/.claude.json" 2>/dev/null)" "$WT" \
    "workspace trust should be registered in the pinned root's store"
  assert_absent "$CASE/ambient-claude/.claude.json" "the ambient Claude store must not receive the trust entry"
  run_pane
  assert_grep "CLAUDE_CONFIG_DIR=$CASE/work" "$CASE/claude-worker" "the worker should run under the pinned root"
  assert_grep "ANTHROPIC_API_KEY=unset" "$CASE/claude-worker" "an ambient API key must not outrank the pin"
  assert_grep "CLAUDE_CODE_OAUTH_TOKEN=unset" "$CASE/claude-worker" "an ambient OAuth token must not outrank the pin"
  assert_grep "CLAUDE_CODE_USE_BEDROCK=unset" "$CASE/claude-worker" "an ambient cloud-provider switch must not outrank the pin"
  pass "a Claude pin selects its root and sheds the credentials that would outrank it"
}

test_claude_pin_refuses_a_signed_out_root_despite_an_ambient_login() {
  local out rc id=acct-claude-out
  new_case claude-signed-out claude
  mkdir -p "$CASE/work"
  printf '%s\n' "$CASE/work" > "$HOME_DIR/config/claude-account"
  out=$(spawn_ship "$id"); rc=$?
  expect_code 1 "$rc" "a Claude pin to a signed-out root must refuse"
  assert_refused_before_launch "$id" "$out" "config/claude-account pins Claude workers to $CASE/work, which is not signed in"
  assert_absent "$CASE/work/.claude.json" "a refused spawn must not register trust in the pinned root"
  pass "a Claude pin refuses a signed-out root even when the invoking process has a usable login and API key"
}

test_claude_ordinary_pin_unsets_the_config_root() {
  local out rc id=acct-ordinary
  new_case ordinary claude
  printf 'ordinary' > "$HOME_DIR/config/claude-account"
  out=$(spawn_ship "$id"); rc=$?
  expect_code 1 "$rc" "an ordinary pin with no default login must refuse"
  assert_refused_before_launch "$id" "$out" "pins Claude workers to the ordinary account, which is not signed in"
  signed_in_claude_root "$HOME_DIR/user-home/.claude"
  : > "$CASE/claude-checks"
  out=$(spawn_ship "$id"); rc=$?
  expect_code 0 "$rc" "an ordinary pin with a default login should succeed: $out"
  assert_contains "$out" "account=ordinary" "the spawn should report the ordinary account"
  [ "$(cat "$CASE/claude-checks")" = unset ] \
    || fail "the ordinary check must run with CLAUDE_CONFIG_DIR unset: $(cat "$CASE/claude-checks")"
  assert_contains "$(cat "$HOME_DIR/user-home/.claude.json" 2>/dev/null)" "$WT" \
    "ordinary trust should land in the default ~/.claude.json store"
  assert_absent "$CASE/ambient-claude/.claude.json" "the ambient Claude store must not receive the trust entry"
  run_pane
  assert_grep "CLAUDE_CONFIG_DIR=unset" "$CASE/claude-worker" \
    "the ordinary account must drop an ambient CLAUDE_CONFIG_DIR"
  assert_grep "ANTHROPIC_API_KEY=unset" "$CASE/claude-worker" "an ambient API key must not outrank the ordinary pin"
  pass "an ordinary Claude pin selects the default login and drops an ambient root"
}

test_malformed_pins_refuse_before_launch() {
  local out rc id=acct-bad n=0 body
  new_case malformed claude
  mkdir -p "$CASE/work"
  for body in 'relative/root' "$CASE/work"$'\r' '' 'ordinary'$'\n''environment' "$CASE/missing-root"; do
    n=$((n + 1))
    printf '%s' "$body" > "$HOME_DIR/config/claude-account"
    out=$(spawn_ship "$id-$n"); rc=$?
    expect_code 1 "$rc" "malformed pin #$n must refuse"
    assert_refused_before_launch "$id-$n" "$out" "config/claude-account"
  done
  rm "$HOME_DIR/config/claude-account"
  mkdir "$HOME_DIR/config/claude-account"
  out=$(spawn_ship "$id-dir"); rc=$?
  expect_code 1 "$rc" "a directory in place of the pin must refuse"
  assert_refused_before_launch "$id-dir" "$out" "config/claude-account must be a readable regular file"
  rmdir "$HOME_DIR/config/claude-account"
  printf 'ordinary\n' > "$HOME_DIR/config/pi-account"
  out=$(spawn_ship "$id-pi" --harness pi --model openai-codex/gpt-5.5); rc=$?
  expect_code 1 "$rc" "a Pi pin without a providers line must refuse"
  assert_refused_before_launch "$id-pi" "$out" "config/pi-account must hold"
  assert_absent "$CASE/claude-checks" "a malformed pin must refuse before any sign-in check"
  pass "malformed, relative, CR-terminated, empty, extra-line, missing-root, and non-file pins refuse before launch"
}

test_pi_pin_selects_the_root_and_the_declared_provider() {
  local out rc id=acct-pi launch
  new_case pi-pin pi
  mkdir -p "$CASE/pi-work"
  printf 'openai-codex\n' > "$CASE/pi-work/signed-in"
  printf '%s\nopenai-codex anthropic\n' "$CASE/pi-work" > "$HOME_DIR/config/pi-account"
  out=$(spawn_ship "$id" --model openai-codex/gpt-5.5); rc=$?
  expect_code 0 "$rc" "a Pi spawn pinned to a signed-in provider should succeed: $out"
  assert_contains "$out" "account=$CASE/pi-work account_provider=openai-codex" \
    "the spawn should report the pinned root and provider"
  assert_grep "account=$CASE/pi-work" "$HOME_DIR/state/$id.meta" "the task record should carry the pinned root"
  assert_grep "account_provider=openai-codex" "$HOME_DIR/state/$id.meta" "the task record should carry the pinned provider"
  [ "$(cat "$CASE/pi-checks")" = "$CASE/pi-work openai-codex" ] \
    || fail "the sign-in check should ask the pinned root about the model's provider: $(cat "$CASE/pi-checks")"
  launch=$(cat "$CASE/launch.log")
  assert_contains "$launch" "--provider 'openai-codex' --model 'openai-codex/gpt-5.5'" \
    "the launch should confine Pi's model lookup to the declared provider"
  run_pane
  assert_grep "PI_CODING_AGENT_DIR=$CASE/pi-work" "$CASE/pi-worker" "the worker should run under the pinned Pi root"
  assert_grep "--provider openai-codex --model openai-codex/gpt-5.5" "$CASE/pi-worker" \
    "the worker should receive the declared provider"
  pass "a Pi pin selects its root and passes the declared provider"
}

test_pi_pin_refusals() {
  local out rc id=acct-pi-bad
  new_case pi-refusals pi
  mkdir -p "$CASE/pi-work"
  printf 'openai-codex\n' > "$CASE/pi-work/signed-in"
  printf '%s\nopenai-codex anthropic\n' "$CASE/pi-work" > "$HOME_DIR/config/pi-account"
  out=$(spawn_ship "$id-bare" --model gpt-5.5); rc=$?
  expect_code 1 "$rc" "an unqualified Pi model must refuse under a pin"
  assert_refused_before_launch "$id-bare" "$out" "'gpt-5.5' names no provider"
  out=$(spawn_ship "$id-none"); rc=$?
  expect_code 1 "$rc" "a Pi launch with no model must refuse under a pin"
  assert_refused_before_launch "$id-none" "$out" "'none' names no provider"
  out=$(spawn_ship "$id-other" --model openrouter/gpt-5.5); rc=$?
  expect_code 1 "$rc" "an undeclared Pi provider must refuse"
  assert_refused_before_launch "$id-other" "$out" "names provider 'openrouter'"
  out=$(OPENAI_API_KEY=ambient-invoker-openai spawn_ship "$id-out" --model anthropic/claude-sonnet); rc=$?
  expect_code 1 "$rc" "a declared provider the root is not signed in to must refuse"
  assert_refused_before_launch "$id-out" "$out" "which is not signed in for provider 'anthropic'"
  out=$(spawn_ship "$id-raw" --harness "pi --provider openai-codex --model openai-codex/gpt-5.5"); rc=$?
  expect_code 1 "$rc" "a raw Pi launch must refuse under a pin"
  assert_refused_before_launch "$id-raw" "$out" "a raw Pi launch command runs verbatim"
  pass "a Pi pin refuses unqualified, missing, undeclared, signed-out, and raw launches"
}

test_pi_extension_provider_and_old_pi_fall_back_to_the_model_listing() {
  local out rc id=acct-pi-list
  new_case pi-listing pi
  mkdir -p "$CASE/pi-work"
  printf 'codex-native\n' > "$CASE/pi-work/extension-providers"
  printf '%s\ncodex-native openai-codex\n' "$CASE/pi-work" > "$HOME_DIR/config/pi-account"
  out=$(spawn_ship "$id-unlisted" --model codex-native/gpt-6); rc=$?
  expect_code 1 "$rc" "an extension provider the root lists no model for must refuse"
  assert_refused_before_launch "$id-unlisted" "$out" "no model listed for provider codex-native"
  printf 'codex-native  gpt-6  272K\n' > "$CASE/pi-work/listed"
  out=$(spawn_ship "$id-ext" --model codex-native/gpt-6); rc=$?
  expect_code 0 "$rc" "an extension provider listed under the root should launch: $out"
  : > "$CASE/pi-work/old-pi"
  printf 'openai-codex-mini  gpt-5  128K\n' > "$CASE/pi-work/listed"
  out=$(spawn_ship "$id-old-near" --model openai-codex/gpt-5); rc=$?
  expect_code 1 "$rc" "a Pi without auth check must match the provider column exactly"
  assert_refused_before_launch "$id-old-near" "$out" "no model listed for provider openai-codex"
  printf 'openai-codex  gpt-5  128K\n' > "$CASE/pi-work/listed"
  out=$(spawn_ship "$id-old" --model openai-codex/gpt-5); rc=$?
  expect_code 0 "$rc" "a Pi without auth check should launch when the root lists the provider: $out"
  pass "extension providers and a Pi without auth check fall back to an exact model-listing match"
}

test_a_pin_governs_only_its_own_runner() {
  local out rc id=acct-scope
  new_case scope codex
  mkdir -p "$CASE/work"
  printf '%s\n' "$CASE/work" > "$HOME_DIR/config/claude-account"
  out=$(spawn_ship "$id-codex"); rc=$?
  expect_code 0 "$rc" "a codex spawn must ignore a Claude pin: $out"
  assert_not_contains "$out" "account=" "a codex spawn must not report a Claude pin"
  out=$(spawn_ship "$id-pi" --harness pi --model gpt-5.5); rc=$?
  expect_code 0 "$rc" "a Pi spawn must ignore a Claude pin: $out"
  assert_absent "$CASE/claude-checks" "no Claude sign-in check may run for another runner"
  pass "a Claude pin leaves codex and Pi launches unchanged"
}

test_raw_claude_command_receives_the_pin() {
  local out rc id=acct-raw
  new_case raw-claude claude
  signed_in_claude_root "$CASE/work"
  printf '%s\n' "$CASE/work" > "$HOME_DIR/config/claude-account"
  out=$(spawn_ship "$id" --harness "claude --print raw"); rc=$?
  expect_code 0 "$rc" "a raw Claude spawn under a signed-in pin should succeed: $out"
  assert_contains "$out" "account=$CASE/work" "a raw Claude spawn should report the pin"
  run_pane
  assert_grep "CLAUDE_CONFIG_DIR=$CASE/work" "$CASE/claude-worker" "a raw Claude worker should run under the pinned root"
  assert_grep "ANTHROPIC_API_KEY=unset" "$CASE/claude-worker" "a raw Claude worker must not keep an ambient API key"
  pass "a raw Claude launch command receives the home's pin"
}

test_raw_claude_account_override_refuses_under_a_pin() {
  local out rc id=acct-raw-override var
  new_case raw-override claude
  signed_in_claude_root "$CASE/work"
  signed_in_claude_root "$CASE/other"
  printf '%s\n' "$CASE/work" > "$HOME_DIR/config/claude-account"
  for var in "CLAUDE_CONFIG_DIR=$CASE/other" ANTHROPIC_API_KEY=override-key; do
    out=$(spawn_ship "$id-${var%%=*}" --harness "FOO=1 $var claude --print raw"); rc=$?
    expect_code 1 "$rc" "a raw Claude command setting ${var%%=*} must refuse under a pin"
    assert_refused_before_launch "$id-${var%%=*}" "$out" "the raw launch command sets ${var%%=*}"
    assert_contains "$out" "remove ${var%%=*} from the raw command, or change or remove config/claude-account" \
      "the refusal should say how to proceed"
  done
  assert_absent "$CASE/claude-worker" "a refused raw override must never start Claude"
  pass "a pinned home refuses a raw Claude command that overrides the account"
}

test_raw_claude_account_override_is_kept_without_a_pin() {
  local out rc id=acct-raw-unpinned
  new_case raw-unpinned claude
  mkdir -p "$CASE/other"
  out=$(spawn_ship "$id" --harness "CLAUDE_CONFIG_DIR=$CASE/other ANTHROPIC_API_KEY=override-key claude --print raw"); rc=$?
  expect_code 0 "$rc" "an unpinned home should accept a raw Claude account override: $out"
  assert_not_contains "$out" "account=" "an unpinned raw spawn must not report an account"
  run_pane
  assert_grep "CLAUDE_CONFIG_DIR=$CASE/other" "$CASE/claude-worker" "an unpinned raw override should keep its own root"
  assert_grep "ANTHROPIC_API_KEY=override-key" "$CASE/claude-worker" "an unpinned raw override should keep its own key"
  pass "an unpinned home keeps a raw Claude account override"
}

test_local_secondmate_reads_the_launching_home_pin() {
  local out rc id=acct-sm sm
  new_case secondmate claude
  signed_in_claude_root "$CASE/work"
  printf '%s\n' "$CASE/work" > "$HOME_DIR/config/claude-account"
  sm="$CASE/secondmate-home"
  mkdir -p "$sm/bin" "$sm/data" "$sm/config" "$CASE/sm-own"
  git init -q -b main "$sm"
  printf '# Firstmate\n' > "$sm/AGENTS.md"
  printf '%s\n' "$id" > "$sm/.fm-secondmate-home"
  printf 'charter for %s\n' "$id" > "$sm/data/charter.md"
  printf '%s\n' "$CASE/sm-own" > "$sm/config/claude-account"
  signed_in_claude_root "$CASE/ambient-claude"
  out=$(FM_FAKE_LAUNCH_LOG="$CASE/launch.log" FM_TEST_CLAUDE_CONFIG_DIR="$CASE/ambient-claude" \
    fm_test_run_spawn "$HOME_DIR" "$WT" "$FAKEBIN" "$id" "$sm" --secondmate); rc=$?
  expect_code 0 "$rc" "a local secondmate spawn under the launching home's pin should succeed: $out"
  assert_contains "$out" "account=$CASE/work" "the secondmate spawn should report the launching home's pin"
  [ "$(cat "$sm/config/claude-account")" = "$CASE/sm-own" ] \
    || fail "the launching home's pin must not be inherited over the secondmate home's own file"
  run_pane
  assert_grep "CLAUDE_CONFIG_DIR=$CASE/work" "$CASE/claude-worker" \
    "the secondmate agent should run under the launching home's pinned root"
  pass "a local secondmate reads the launching home's pin and its own home's file is never inherited over"
}

spawn_account_secondmate() {
  local id=$1 sm="$CASE/$1-home"
  shift
  mkdir -p "$sm/bin" "$sm/data" "$sm/config"
  git init -q -b main "$sm"
  printf '# Firstmate\n' > "$sm/AGENTS.md"
  printf '%s\n' "$id" > "$sm/.fm-secondmate-home"
  printf 'charter for %s\n' "$id" > "$sm/data/charter.md"
  : > "$CASE/launch.log"
  FM_FAKE_LAUNCH_LOG="$CASE/launch.log" \
    fm_test_run_spawn "$HOME_DIR" "$WT" "$FAKEBIN" "$id" "$sm" --secondmate "$@"
}

test_secondmate_account_override() {
  local out rc id=acct-sm-override harness file variable worker
  for harness in claude pi pi-signed; do
    new_case "secondmate-override-$harness" "$harness"
    case "$harness" in
    claude) file=claude-account; variable=CLAUDE_CONFIG_DIR; worker=claude ;;
    *) file=pi-account; variable=PI_CODING_AGENT_DIR; worker=pi ;;
    esac
    signed_in_claude_root "$CASE/primary"
    signed_in_claude_root "$CASE/mate"
    printf 'openai-codex\n' > "$CASE/primary/signed-in"
    printf 'openai-codex\n' > "$CASE/mate/signed-in"
    printf '%s\n' "$CASE/primary" > "$HOME_DIR/config/$file"
    mkdir -p "$HOME_DIR/config/secondmate-accounts/$id" "$HOME_DIR/config/secondmate-accounts/acct-ship"
    printf '%s\n' "$CASE/mate" > "$HOME_DIR/config/secondmate-accounts/$id/$file"
    if [ "$harness" != claude ]; then
      printf 'openai-codex\n' >> "$HOME_DIR/config/$file"
      printf 'openai-codex\n' >> "$HOME_DIR/config/secondmate-accounts/$id/$file"
    fi
    cp "$HOME_DIR/config/secondmate-accounts/$id/$file" "$HOME_DIR/config/secondmate-accounts/acct-ship/$file"
    out=$(spawn_account_secondmate "$id" --model openai-codex/gpt-5.5); rc=$?
    expect_code 0 "$rc" "a $harness secondmate with its own account should launch: $out"
    assert_contains "$out" "account=$CASE/mate" "the per-mate pin must override the primary's pin"
    run_pane
    assert_grep "$variable=$CASE/mate" "$CASE/$worker-worker" "the mate must receive its own account"
    if [ "$harness" != claude ]; then
      assert_grep '--provider openai-codex' "$CASE/$worker-worker" "the mate must receive its pinned provider"
    fi
    out=$(spawn_account_secondmate acct-other --model openai-codex/gpt-5.5); rc=$?
    expect_code 0 "$rc" "an unconfigured secondmate should keep the primary's pin: $out"
    run_pane
    assert_grep "$variable=$CASE/primary" "$CASE/$worker-worker" "another mate must not receive the override"
    out=$(spawn_ship acct-ship --model openai-codex/gpt-5.5); rc=$?
    expect_code 0 "$rc" "an ordinary worker must keep the primary's pin: $out"
    run_pane
    assert_grep "$variable=$CASE/primary" "$CASE/$worker-worker" "per-mate configuration must not pin ordinary workers"
  done
  pass "Claude, Pi, and pi-signed secondmates use their own pins without changing other launches"
}

test_secondmate_account_refusals() {
  local out rc id=acct-sm-refuse file harness body pin
  for harness in claude pi; do
    new_case "secondmate-refuse-$harness" "$harness"
    file=claude-account
    [ "$harness" = claude ] || file=pi-account
    signed_in_claude_root "$CASE/primary"
    printf 'openai-codex\n' > "$CASE/primary/signed-in"
    printf '%s\n' "$CASE/primary" > "$HOME_DIR/config/$file"
    [ "$harness" = claude ] || printf 'openai-codex\n' >> "$HOME_DIR/config/$file"
    mkdir -p "$HOME_DIR/config/secondmate-accounts/$id" "$CASE/signed-out"
    pin="$HOME_DIR/config/secondmate-accounts/$id/$file"
    for body in '' relative "$CASE/missing" "$CASE/signed-out"; do
      printf '%s\n' "$body" > "$pin"
      [ "$harness" = claude ] || printf 'openai-codex\n' >> "$pin"
      out=$(spawn_account_secondmate "$id" --model openai-codex/gpt-5.5); rc=$?
      expect_code 1 "$rc" "an unusable per-mate $harness pin must refuse: $out"
      assert_refused_before_launch "$id" "$out" "$pin"
    done
    rm "$pin"
    ln -s "$CASE/no-file" "$pin"
    out=$(spawn_account_secondmate "$id" --model openai-codex/gpt-5.5); rc=$?
    expect_code 1 "$rc" "a broken per-mate pin link must not fall back"
    assert_refused_before_launch "$id" "$out" "$pin"
    rm "$pin"
    mkdir "$pin"
    out=$(spawn_account_secondmate "$id" --model openai-codex/gpt-5.5); rc=$?
    expect_code 1 "$rc" "a non-file per-mate pin must not fall back"
    assert_refused_before_launch "$id" "$out" "$pin"
  done
  pass "unusable per-mate pins name the setting and refuse rather than use the primary's usable account"
}

test_remote_secondmate_account_override_refuses_locally() {
  local out rc id=acct-remote
  new_case remote-account claude
  mkdir -p "$HOME_DIR/config/secondmate-accounts/$id"
  printf 'ordinary\n' > "$HOME_DIR/config/secondmate-accounts/$id/claude-account"
  printf -- '- %s - Remote fixture (host: account-test.invalid; root: /srv/firstmate; home: /srv/mate; scope: tests; projects: none; added 2026-10-17)\n' \
    "$id" > "$HOME_DIR/data/secondmates.md"
  out=$(fm_test_run_spawn "$HOME_DIR" "$WT" "$FAKEBIN" "$id" --secondmate); rc=$?
  expect_code 1 "$rc" "a primary-side remote account override must refuse"
  assert_refused_before_launch "$id" "$out" "$HOME_DIR/config/secondmate-accounts/$id/claude-account cannot pin remote secondmate"
  assert_absent "$CASE/claude-checks" "a remote refusal must not inspect a local login"
  pass "a remote route refuses a primary-side account override instead of silently ignoring it"
}

# quota_snapshot <provider> <weekly-percent> [<5-hour-percent>]: a quota-axi
# --json snapshot whose plan windows report those percentages remaining.
quota_snapshot() {
  jq -n --arg p "$1" --argjson w "$2" --arg s "${3:-}" '{
    schemaVersion: 5,
    providers: [{
      provider: $p,
      windows: ([{id: (if $p == "codex" then "weekly" else "seven_day" end), kind: "weekly", percentRemaining: $w},
                 {id: "model:opus", kind: "model", percentRemaining: 1}]
        + (if $s == "" then [] else [{id: "five_hour", kind: "session", percentRemaining: ($s | tonumber)}] end)),
      quotaSemantics: {status: "known", effectiveAvailability: []}
    }]
  }'
}

# make_quota_fake: a quota-axi that answers a --profile-only read from
# $CLAUDE_CONFIG_DIR/quota.json, the way the real read uses only that root's
# credential, and any other read from $CASE/quota-<provider>.json. A missing
# file exits 1 with no snapshot, which is how an unmeasurable read looks.
make_quota_fake() {
  cat > "$FAKEBIN/quota-axi" <<SH
#!/usr/bin/env bash
provider=
profile=0
while [ \$# -gt 0 ]; do
  case "\$1" in
    --provider) provider=\$2; shift ;;
    --profile-only) profile=1 ;;
  esac
  shift
done
printf '%s %s %s %s\n' "\$provider" "\$profile" "\${CLAUDE_CONFIG_DIR-unset}" "\${QUOTA_AXI_SNAPSHOT-unset}" >> '$CASE/quota-reads'
if [ "\$profile" = 1 ]; then
  cat "\$CLAUDE_CONFIG_DIR/quota.json" 2>/dev/null || exit 1
else
  cat '$CASE'/quota-"\$provider".json 2>/dev/null || exit 1
fi
SH
  chmod +x "$FAKEBIN/quota-axi"
}

# floor_spawn_ship <id> [fm-spawn args...]: spawn_ship with the quota floor
# reading the case's fake quota-axi instead of the suite-wide absent one.
floor_spawn_ship() {
  FM_QUOTA_FLOOR_BIN="$FAKEBIN/quota-axi" QUOTA_AXI_SNAPSHOT="$CASE/stray-fixture.json" spawn_ship "$@"
}

test_quota_floor_refuses_a_listed_account_under_15_percent_and_names_the_reroute() {
  local out rc
  new_case quota-list claude
  make_quota_fake
  signed_in_claude_root "$CASE/first"
  signed_in_claude_root "$CASE/second"
  signed_in_claude_root "$CASE/third"
  signed_in_claude_root "$CASE/fourth"
  printf '%s\n' "$CASE/first" "$CASE/second" "$CASE/third" "$CASE/fourth" > "$HOME_DIR/config/claude-accounts"
  quota_snapshot claude 10 90 > "$CASE/first/quota.json"
  quota_snapshot claude 15 15 > "$CASE/second/quota.json"
  quota_snapshot claude 90 14 > "$CASE/third/quota.json"
  out=$(floor_spawn_ship acct-floor-first --account "$CASE/first"); rc=$?
  expect_code 1 "$rc" "a launch on an account with 10% weekly left must refuse: $out"
  assert_refused_before_launch acct-floor-first "$out" "quota-floor: refused claude account $CASE/first: seven_day at 10% (under 15%)"
  assert_contains "$out" "reroute: --account $CASE/second (lowest weekly or 5-hour window 15%)" \
    "an account at exactly 15% is a reroute target"
  assert_contains "$out" "reroute: --account $CASE/fourth (quota not measured)" \
    "an unmeasured account stays eligible and is named as an advisory hint"
  assert_not_contains "$out" "--account $CASE/third" "an account whose 5-hour window is under 15% is no reroute target"
  assert_grep "claude 1 $CASE/first unset" "$CASE/quota-reads" \
    "the floor must read the listed account's own root, with no stray snapshot answering for it"

  out=$(floor_spawn_ship acct-floor-second --account "$CASE/second"); rc=$?
  expect_code 0 "$rc" "an account at exactly 15% on both windows should launch: $out"
  assert_contains "$out" "account=$CASE/second" "the launch should use the account at the floor"
  pass "the quota floor refuses a listed account under 15%, passes exactly 15%, and names the declared accounts to move to"
}

test_quota_floor_dispatches_strongest_eligible_with_disclosure_when_all_accounts_below_floor() {
  local out rc
  new_case quota-all-below claude
  make_quota_fake
  signed_in_claude_root "$CASE/first"
  signed_in_claude_root "$CASE/second"
  printf '%s\n' "$CASE/first" "$CASE/second" > "$HOME_DIR/config/claude-accounts"
  quota_snapshot claude 10 90 > "$CASE/first/quota.json"
  quota_snapshot claude 4 90 > "$CASE/second/quota.json"

  out=$(floor_spawn_ship acct-floor-weaker --account "$CASE/second"); rc=$?
  expect_code 1 "$rc" "when all accounts are below 15%, a lower-remaining account must reroute to the highest remaining above 0%: $out"
  assert_refused_before_launch acct-floor-weaker "$out" "quota-floor: refused claude account $CASE/second: seven_day at 4% (under 15%)"
  assert_contains "$out" "reroute: --account $CASE/first" "reroute must name the declared account with greatest remaining above 0%"

  out=$(floor_spawn_ship acct-floor-strongest --account "$CASE/first"); rc=$?
  expect_code 0 "$rc" "when all accounts are below 15%, the highest-remaining account above 0% must dispatch with disclosure: $out"
  assert_contains "$out" "notice: quota-floor: breach on claude account $CASE/first: seven_day at 10% (under 15%)" \
    "dispatching below the floor must disclose the breach plainly"
  assert_contains "$out" "account=$CASE/first" "the launch should use the strongest eligible account"

  quota_snapshot claude 0 90 > "$CASE/first/quota.json"
  quota_snapshot claude 0 90 > "$CASE/second/quota.json"
  out=$(floor_spawn_ship acct-floor-zero --account "$CASE/first"); rc=$?
  expect_code 1 "$rc" "an exhausted account (0% remaining, no usable runway above 0%) must refuse: $out"
  assert_refused_before_launch acct-floor-zero "$out" "quota-floor: refused claude account $CASE/first: seven_day at 0% (exhausted"
  pass "when all declared accounts are below 15%, the quota floor reroutes to the greatest usable runway above 0% and dispatches it with disclosure"
}

test_quota_floor_never_refuses_a_below_floor_launch_in_favor_of_an_unmeasured_account() {
  local out rc
  new_case quota-unmeasured-peer claude
  make_quota_fake
  signed_in_claude_root "$CASE/first"
  signed_in_claude_root "$CASE/broken"
  printf '%s\n' "$CASE/first" "$CASE/broken" > "$HOME_DIR/config/claude-accounts"
  quota_snapshot claude 12 90 > "$CASE/first/quota.json"
  out=$(floor_spawn_ship acct-floor-unmeasured-peer --account "$CASE/first"); rc=$?
  expect_code 0 "$rc" "a 12% account must dispatch with disclosure when the only other account cannot be measured: $out"
  assert_contains "$out" "notice: quota-floor: breach on claude account $CASE/first: seven_day at 12% (under 15%)" \
    "the below-floor dispatch must disclose the breach"
  assert_contains "$out" "reroute: --account $CASE/broken (quota not measured)" \
    "the unmeasured account is named only as an advisory hint"
  assert_contains "$out" "account=$CASE/first" "the launch should use the measured account"

  new_case quota-unmeasured-ambient claude
  make_quota_fake
  signed_in_claude_root "$CASE/first"
  quota_snapshot claude 12 90 > "$CASE/first/quota.json"
  out=$(floor_spawn_ship acct-floor-unmeasured-raw --harness "CLAUDE_CONFIG_DIR=$CASE/first claude --print raw"); rc=$?
  expect_code 0 "$rc" "a 12% raw override must dispatch with disclosure when the launching account cannot be measured: $out"
  assert_contains "$out" "notice: quota-floor: breach on claude account $CASE/first: seven_day at 12% (under 15%)" \
    "the raw below-floor dispatch must disclose the breach"
  assert_contains "$out" "reroute: drop the raw CLAUDE_CONFIG_DIR override to use the launching account (quota not measured)" \
    "the unmeasured launching account is named only as an advisory hint"
  pass "an unmeasured account never blocks a known below-floor launch; it is only an advisory hint"
}

test_quota_floor_reads_the_5_hour_window_of_a_pinned_account() {
  local out rc
  new_case quota-pin claude
  make_quota_fake
  signed_in_claude_root "$CASE/work"
  printf '%s\n' "$CASE/work" > "$HOME_DIR/config/claude-account"
  quota_snapshot claude 80 12 > "$CASE/work/quota.json"
  out=$(floor_spawn_ship acct-floor-5h); rc=$?
  expect_code 0 "$rc" "a single pinned account with 12% of its 5-hour window left must dispatch with disclosure rather than pause on the floor: $out"
  assert_contains "$out" "notice: quota-floor: breach on claude account $CASE/work: five_hour at 12% (under 15%)" \
    "the 5-hour breach must be disclosed"
  assert_contains "$out" "reroute: choose another runtime or account" "a single pin still names the general reroute hint"
  out=$(floor_spawn_ship acct-floor-5h-raw --harness "claude --print raw"); rc=$?
  expect_code 0 "$rc" "a raw Claude launch command on that pinned account must also disclose and proceed: $out"
  assert_contains "$out" "notice: quota-floor: breach on claude account $CASE/work: five_hour at 12% (under 15%)" \
    "raw pinned launch must also disclose the 5-hour breach"
  quota_snapshot claude 80 0 > "$CASE/work/quota.json"
  out=$(floor_spawn_ship acct-floor-5h-zero); rc=$?
  expect_code 1 "$rc" "a pinned account at 0% of its 5-hour window (exhausted) must refuse: $out"
  assert_refused_before_launch acct-floor-5h-zero "$out" "quota-floor: refused claude account $CASE/work: five_hour at 0% (exhausted"
  pass "the quota floor reads a pinned account's 5-hour window, discloses and dispatches while above 0%, and refuses at 0%"
}

test_quota_floor_launches_when_quota_cannot_be_measured() {
  local out rc
  new_case quota-unknown claude
  make_quota_fake
  signed_in_claude_root "$CASE/work"
  printf '%s\n' "$CASE/work" > "$HOME_DIR/config/claude-account"
  out=$(floor_spawn_ship acct-floor-unknown); rc=$?
  expect_code 0 "$rc" "unmeasured quota must not block a launch: $out"
  assert_contains "$out" "notice: quota floor: could not measure claude quota for account $CASE/work" \
    "the unmeasured read must be disclosed"
  pass "unknown quota is disclosed and the launch proceeds"
}

test_quota_floor_handles_codex_and_unpinned_claude_below_floor_and_exhausted() {
  local out rc
  new_case quota-codex codex
  make_quota_fake
  quota_snapshot codex 2 > "$CASE/quota-codex.json"
  out=$(floor_spawn_ship acct-floor-codex); rc=$?
  expect_code 0 "$rc" "a Codex launch with 2% weekly left (no other account declared) must dispatch with disclosure rather than stall on the floor: $out"
  assert_contains "$out" "notice: quota-floor: breach on codex account the launching account: weekly at 2% (under 15%)" \
    "the Codex breach must be disclosed"
  assert_contains "$out" "paid credits" "the Codex disclosure notes paid-credit fallback at 0%"

  quota_snapshot codex 0 > "$CASE/quota-codex.json"
  out=$(floor_spawn_ship acct-floor-codex-zero); rc=$?
  expect_code 1 "$rc" "a Codex launch with 0% weekly left (exhausted) must refuse to avoid paid credits: $out"
  assert_refused_before_launch acct-floor-codex-zero "$out" "quota-floor: refused codex account the launching account: weekly at 0% (exhausted"
  assert_contains "$out" "never spends Codex credits" "the Codex exhaustion refusal says it protects paid credits"

  new_case quota-ambient claude
  make_quota_fake
  quota_snapshot claude 10 > "$CASE/quota-claude.json"
  out=$(floor_spawn_ship acct-floor-ambient); rc=$?
  expect_code 0 "$rc" "an unpinned Claude launch at 10% (no other account declared) must dispatch with disclosure: $out"
  assert_contains "$out" "notice: quota-floor: breach on claude account the launching account: seven_day at 10% (under 15%)" \
    "the ambient Claude breach must be disclosed"

  new_case quota-other pi
  make_quota_fake
  quota_snapshot claude 1 > "$CASE/quota-claude.json"
  out=$(floor_spawn_ship acct-floor-pi --model gpt-5.5); rc=$?
  expect_code 0 "$rc" "a runner with no account Firstmate selects is not judged: $out"
  assert_absent "$CASE/quota-reads" "the floor must not read quota for a runner it does not judge"
  pass "the quota floor discloses and dispatches Codex and unpinned Claude above 0%, refuses at 0%, and leaves other runners alone"
}

test_quota_floor_judges_unpinned_raw_claude_config_dir_override() {
  local out rc
  new_case quota-raw-override claude
  make_quota_fake
  signed_in_claude_root "$CASE/low"
  signed_in_claude_root "$CASE/good"
  quota_snapshot claude 80 80 > "$CASE/quota-claude.json"
  quota_snapshot claude 3 80 > "$CASE/low/quota.json"
  quota_snapshot claude 80 80 > "$CASE/good/quota.json"

  out=$(floor_spawn_ship acct-floor-raw-low --harness "CLAUDE_CONFIG_DIR=$CASE/low claude --print raw"); rc=$?
  expect_code 1 "$rc" "a raw CLAUDE_CONFIG_DIR override at 3% must not slip past when ambient is 80%: $out"
  assert_refused_before_launch acct-floor-raw-low "$out" "quota-floor: refused claude account $CASE/low: seven_day at 3% (under 15%)"
  assert_contains "$out" "reroute: drop the raw CLAUDE_CONFIG_DIR override to use the launching account (lowest weekly or 5-hour window 80%)" \
    "the refusal must point back to the above-floor ambient account"
  assert_grep "claude 1 $CASE/low unset" "$CASE/quota-reads" \
    "the floor must measure the raw override root with --profile-only"

  out=$(floor_spawn_ship acct-floor-raw-dyn --harness "CLAUDE_CONFIG_DIR=\$DYNAMIC_ROOT claude --print raw"); rc=$?
  expect_code 1 "$rc" "an unresolvable dynamic CLAUDE_CONFIG_DIR override must fail closed: $out"
  assert_refused_before_launch acct-floor-raw-dyn "$out" "CLAUDE_CONFIG_DIR override cannot be resolved"

  out=$(floor_spawn_ship acct-floor-raw-good --harness "CLAUDE_CONFIG_DIR=$CASE/good claude --print raw"); rc=$?
  expect_code 0 "$rc" "a raw CLAUDE_CONFIG_DIR override at 80% should launch cleanly: $out"
  pass "the quota floor evaluates unpinned raw CLAUDE_CONFIG_DIR overrides and blocks a 3% override from slipping past an 80% ambient account"
}

test_quota_floor_ignores_unrelated_schema6_codex_row() {
  local out rc snap judge_out
  new_case quota-schema6-codex codex
  make_quota_fake
  snap=$(jq -n '{
    schemaVersion: 6,
    providers: [{
      provider: "codex",
      accountKey: "other-lane",
      windows: [{id: "weekly", kind: "weekly", percentRemaining: 3}],
      quotaSemantics: {status: "known", effectiveAvailability: []}
    }]
  }')
  judge_out=$(bash -c '. "$1/bin/fm-timeout-lib.sh"; . "$1/bin/fm-worker-account-lib.sh"; . "$1/bin/fm-quota-floor-lib.sh"; fm_quota_floor_judge codex "$2"' _ "$ROOT" "$snap")
  assert_equals "unknown no codex quota row" "$judge_out" \
    "an unrelated schema-6 Codex row lacking codex-home or default must return unknown, not judge its 3% window"
  printf '%s\n' "$snap" > "$CASE/quota-codex.json"
  out=$(floor_spawn_ship acct-floor-s6-codex); rc=$?
  expect_code 0 "$rc" "a schema-6 snapshot with only an unrelated Codex row must be treated as unknown quota: $out"
  assert_contains "$out" "notice: quota floor: could not measure codex quota for account the launching account (no codex quota row)" \
    "unknown schema-6 row must disclose unknown quota"
  assert_not_contains "$out" "weekly at 3%" "must never judge the unrelated 3% row"
  pass "schema-6 Codex snapshots lacking codex-home/default return unknown rather than judging an unrelated row"
}

test_quota_floor_names_failover_for_a_secondmate() {
  local out rc id=acct-floor-sm
  new_case quota-secondmate claude
  make_quota_fake
  signed_in_claude_root "$CASE/mate"
  signed_in_claude_root "$CASE/backup"
  mkdir -p "$HOME_DIR/config/secondmate-accounts/$id"
  printf '%s\n' "$CASE/mate" > "$HOME_DIR/config/secondmate-accounts/$id/claude-account"
  printf '%s\n' "$CASE/mate" "$CASE/backup" > "$HOME_DIR/config/claude-accounts"
  quota_snapshot claude 3 > "$CASE/mate/quota.json"
  quota_snapshot claude 75 > "$CASE/backup/quota.json"

  out=$(FM_QUOTA_FLOOR_BIN="$FAKEBIN/quota-axi" spawn_account_secondmate "$id"); rc=$?
  expect_code 1 "$rc" "a secondmate at 3% with an eligible failover account at 75% must refuse: $out"
  assert_refused_before_launch "$id" "$out" "quota-floor: refused claude account $CASE/mate: seven_day at 3% (under 15%)"
  assert_contains "$out" "reroute: bin/fm-supervisor-failover.sh secondmate $id" "a secondmate's reroute is its failover"

  quota_snapshot claude 2 > "$CASE/backup/quota.json"
  out=$(FM_QUOTA_FLOOR_BIN="$FAKEBIN/quota-axi" spawn_account_secondmate "$id"); rc=$?
  expect_code 0 "$rc" "a secondmate at 3% when all declared accounts are below 15% (and <= 3%) must dispatch with disclosure: $out"
  assert_contains "$out" "notice: quota-floor: breach on claude account $CASE/mate: seven_day at 3% (under 15%)" \
    "the breach must be disclosed"
  assert_contains "$out" "reroute: bin/fm-supervisor-failover.sh secondmate $id" "the failover hint is still printed"
  pass "a secondmate reroutes to failover when an above-floor account exists and dispatches with disclosure when all accounts are below floor"
}

test_secondmate_account_override
test_secondmate_account_refusals
test_remote_secondmate_account_override_refuses_locally
test_absent_pin_keeps_the_launch_unchanged
test_claude_pin_selects_the_root_and_sheds_ambient_credentials
test_claude_pin_refuses_a_signed_out_root_despite_an_ambient_login
test_claude_ordinary_pin_unsets_the_config_root
test_malformed_pins_refuse_before_launch
test_pi_pin_selects_the_root_and_the_declared_provider
test_pi_pin_refusals
test_pi_extension_provider_and_old_pi_fall_back_to_the_model_listing
test_a_pin_governs_only_its_own_runner
test_raw_claude_command_receives_the_pin
test_raw_claude_account_override_refuses_under_a_pin
test_raw_claude_account_override_is_kept_without_a_pin
test_local_secondmate_reads_the_launching_home_pin

test_quota_floor_refuses_a_listed_account_under_15_percent_and_names_the_reroute
test_quota_floor_dispatches_strongest_eligible_with_disclosure_when_all_accounts_below_floor
test_quota_floor_reads_the_5_hour_window_of_a_pinned_account
test_quota_floor_launches_when_quota_cannot_be_measured
test_quota_floor_never_refuses_a_below_floor_launch_in_favor_of_an_unmeasured_account
test_quota_floor_handles_codex_and_unpinned_claude_below_floor_and_exhausted
test_quota_floor_judges_unpinned_raw_claude_config_dir_override
test_quota_floor_ignores_unrelated_schema6_codex_row
test_quota_floor_names_failover_for_a_secondmate

echo "# all fm-worker-account tests passed"
