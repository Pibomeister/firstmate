#!/usr/bin/env bash
# Behavior tests for tests/lib.sh primitives and tests/fixtures.sh builders.
#
# Cases call shared primitives directly or write stubs into a fakebin and exec
# them as a test would. Assertions are on observable output, exit status, and
# filesystem effects - never on helper source text. Migrated spawn suites cover
# fm_test_run_spawn through the real fm-spawn.sh; this file pins the shared
# primitives and stubs those suites use.
#
# It is also the fixture Git-config isolation regression, with host signing
# armed on a scratch config file: it drives every entry point that must reach
# tests/git-config-helpers.sh - the shared helpers, bin/fm-test-run.sh's
# per-suite wrapper, and the standalone scripts runnable without a live vendor.
# That helper's header owns the contract and the layers it leaves in force.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

TMP_ROOT=$(fm_test_tmproot fm-test-fixtures)

test_git_config_isolation() (
  local dir="$TMP_ROOT/git-config" helper jobs timeout fakebin rc
  mkdir -p "$dir/runner/bin" "$dir/runner/tests"
  git init -q "$dir/caller"
  git -C "$dir/caller" config commit.gpgsign false
  cd "$dir/caller" || exit 1
  cp "$ROOT/bin/fm-test-run.sh" "$ROOT/bin/fm-timeout-lib.sh" "$dir/runner/bin/"
  cp "$ROOT/bin/fm-test-run.sh" "$ROOT/bin/fm-bash-compat-lib.sh" "$dir/runner/bin/"
  cp "$ROOT/tests/git-config-helpers.sh" "$dir/runner/tests/"
  fakebin=$(fm_fakebin "$dir/standalone")
  fm_fake_exit0 "$fakebin" pi
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
set -eu
while [ "$#" -gt 0 ]; do
  if [ "$1" = -c ]; then
    git -C "$2" log -1 --format=%s > "${FM_TEST_STANDALONE_COMMIT:?}"
    exit 1
  fi
  shift
done
SH
  chmod +x "$fakebin/tmux"
  cat > "$dir/runner/tests/fm-test-run.test.sh" <<'SH'
#!/usr/bin/env bash
set -eu
repo=$(mktemp -d "${TMPDIR:-/tmp}/fm-git-runner.XXXXXX")
trap 'rm -rf "$repo"' EXIT
git init -q "$repo"
git -C "$repo" config user.name 'Runner Fixture'
git -C "$repo" config user.email runner@example.invalid
git -C "$repo" commit -q --allow-empty -m initial
[ "$(git -C "$repo" log -1 --format='%s:%an:%ae')" = 'initial:Runner Fixture:runner@example.invalid' ]
[ "$(git -C "$repo" config --get fixture.input)" = preserved ]
[ "$(GIT_CONFIG_GLOBAL="$FM_TEST_GIT_CONFIG" git config --global --get commit.gpgsign)" = true ]
SH
  chmod +x "$dir/runner/tests/fm-test-run.test.sh"
  export GIT_CONFIG_GLOBAL="$dir/global" GIT_CONFIG_SYSTEM="$dir/system"
  export GIT_CONFIG_NOSYSTEM=0
  unset GIT_CONFIG_COUNT GIT_CONFIG_PARAMETERS

  # A failing signer exposes inherited config without requiring GPG or keys.
  arm_host_signing() {  # <scope>: only this layer carries the failing signer
    : > "$dir/global"
    : > "$dir/system"
    git config --file "$dir/$1" commit.gpgsign true
    git config --file "$dir/$1" gpg.format openpgp
    git config --file "$dir/$1" gpg.program /usr/bin/false
    cp "$dir/$1" "$dir/expected"
  }

  assert_helper_isolates() {  # <helper> <scope>
    bash -eus -- "$ROOT/tests/$1.sh" "$dir/$2-$1" "$dir/$2" <<'SH' || exit 1
. "$1"
fm_git_init_commit "$2"
[ "$(git -C "$2" log -1 --format=%s)" = initial ] || fail "fixture has no initial commit"
fm_git_identity
# Child Git processes and direct commits inherit the same isolation.
bash -eu -c 'git -C "$1" commit -q --allow-empty -m child' _ "$2"
# Repository-local config and explicit command inputs remain authoritative.
git -C "$2" config commit.gpgsign true
git -C "$2" config gpg.program /usr/bin/false
if git -C "$2" commit -q --allow-empty -m signed > "$2/signing.log" 2>&1; then
  fail "repository-local signing config was ignored"
fi
assert_grep 'gpg failed to sign' "$2/signing.log" "local signing was not attempted"
git -C "$2" -c commit.gpgsign=false commit -q --allow-empty -m explicit
GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=commit.gpgsign GIT_CONFIG_VALUE_0=false \
  git -C "$2" commit -q --allow-empty -m environment
# A config test can deliberately supply its own global file after sourcing.
[ "$(GIT_CONFIG_GLOBAL="$3" git config --global --get commit.gpgsign)" = true ] || fail "explicit global config was ignored"
SH
  }

  assert_host_config_still_governs() {  # <scope>
    # Sourcing in test subprocesses cannot change the caller or its config files.
    [ "$(git config --"$1" --get commit.gpgsign)" = true ] || fail "caller lost signing preference"
    cmp -s "$dir/$1" "$dir/expected" || fail "host config file was changed"
    git init -q "$dir/$1-outside"
    if git -C "$dir/$1-outside" -c user.name=test -c user.email=test@example.invalid \
      commit -q --allow-empty -m outside > "$dir/outside.log" 2>&1; then
      fail "commit outside fixtures bypassed signing"
    fi
    assert_grep 'gpg failed to sign' "$dir/outside.log" "outside commit did not attempt signing"
  }

  # Every fixture entry point, once. Each only has to reach the shared helper;
  # which layers that helper neutralizes is the helper's own property, settled
  # by the system-layer case below.
  arm_host_signing global
  for helper in lib fixtures secondmate-helpers wake-helpers; do
    assert_helper_isolates "$helper" global
  done
  bash -eus -- "$ROOT/tests/herdr-test-safety.sh" "$dir/global-herdr" <<'SH' || exit 1
. "$1"
git init -q "$2"
git -C "$2" -c user.name=test -c user.email=test@example.invalid \
  commit -q --allow-empty -m initial
[ "$(git -C "$2" log -1 --format=%s)" = initial ]
SH
  for jobs in 1 2; do
    for timeout in 0 30; do
      GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=fixture.input GIT_CONFIG_VALUE_0=preserved \
        FM_TEST_GIT_CONFIG="$dir/global" \
        "$dir/runner/bin/fm-test-run.sh" --jobs "$jobs" --per-script-timeout-secs "$timeout" \
        tests/fm-test-run.test.sh > "$dir/runner.log" 2>&1 \
        || fail "runner inherited global config (jobs=$jobs, timeout=$timeout): $(cat "$dir/runner.log")"
      assert_grep 'FM_TEST_SUMMARY total=1 failed=0 skipped_gate=0' "$dir/runner.log" \
        "runner did not execute the Git fixture"
    done
  done
  rc=0
  FM_SESSIONSTART_INSTRUCTION_REFRESH_LIVE_E2E=1 FM_SESSIONSTART_INSTRUCTION_REFRESH_REF=HEAD \
    FM_SESSIONSTART_INSTRUCTION_REFRESH_EXPECT=updated \
    FM_TEST_STANDALONE_COMMIT="$dir/global-standalone-commit" PATH="$fakebin:$PATH" \
    bash "$ROOT/tests/fm-sessionstart-instruction-refresh-live-e2e.test.sh" \
    > "$dir/standalone.log" 2>&1 || rc=$?
  [ "$rc" = 1 ] || fail "standalone fixture did not stop at the tmux launch"
  assert_grep 'could not start isolated Pi session' "$dir/standalone.log" \
    "standalone fixture failed before the tmux launch: $(cat "$dir/standalone.log")"
  [ "$(cat "$dir/global-standalone-commit")" = 'test: initial instruction contract' ] \
    || fail "standalone fixture did not create its initial commit"
  bash "$ROOT/tests/fm-gitignore-config.test.sh" > "$dir/gitignore.log" 2>&1 \
    || fail "standalone gitignore fixture inherited global config: $(cat "$dir/gitignore.log")"
  assert_host_config_still_governs global

  # The system layer is the shared helper's other half: one entry point settles
  # it, and the caller still signing proves the layer was genuinely armed.
  arm_host_signing system
  assert_helper_isolates lib system
  assert_host_config_still_governs system

  pass "runner and shared helpers isolate host Git config and preserve explicit config and outside commits"
)

test_touch_epoch_preserves_repeated_dst_hour() {
  local TZ=Europe/Paris epoch path actual
  export TZ
  for epoch in 1761438600 1761442200; do
    fm_touch_epoch "$epoch" "$TMP_ROOT/epoch-one" "$TMP_ROOT/epoch two"
    for path in "$TMP_ROOT/epoch-one" "$TMP_ROOT/epoch two"; do
      actual=$(stat -c %Y "$path" 2>/dev/null || stat -f %m "$path" 2>/dev/null) \
        || fail "could not read fixture mtime for $path"
      [ "$actual" = "$epoch" ] \
        || fail "fm_touch_epoch should preserve epoch $epoch, got $actual"
    done
  done
  pass "fm_touch_epoch preserves both epochs in the repeated DST hour"
}

test_no_mistakes_version_constant() {
  local fakebin out
  fakebin=$(fm_fakebin "$TMP_ROOT/nm")
  fm_test_fake_no_mistakes "$fakebin"
  out=$("$fakebin/no-mistakes" --version)
  [ "$out" = "$FM_TEST_NO_MISTAKES_FAKE_VERSION" ] || \
    fail "fake no-mistakes --version should be the shared constant, got '$out'"
  out=$(FM_FAKE_NO_MISTAKES_VERSION="$FM_TEST_NO_MISTAKES_FAKE_VERSION_TS" \
    "$fakebin/no-mistakes" --version)
  [ "$out" = "$FM_TEST_NO_MISTAKES_FAKE_VERSION_TS" ] || \
    fail "timestamped banner override should round-trip, got '$out'"
  case "$out" in
    "$FM_TEST_NO_MISTAKES_FAKE_VERSION "*) ;;
    *) fail "timestamped banner '$out' is not the shared constant plus a suffix" ;;
  esac
  out=$(FM_FAKE_NO_MISTAKES_VERSION='no-mistakes version v9.9.9 (fake)' \
    "$fakebin/no-mistakes" --version)
  [ "$out" = 'no-mistakes version v9.9.9 (fake)' ] || \
    fail "FM_FAKE_NO_MISTAKES_VERSION should override the default banner, got '$out'"
  "$fakebin/no-mistakes" doctor
  expect_code 0 $? "fake no-mistakes non-version verbs should exit 0"
  pass "fake no-mistakes --version is the shared constant and overridable"
}

test_no_mistakes_init_doctor_markers() {
  local fakebin dir rc
  dir="$TMP_ROOT/nm-init"
  mkdir -p "$dir"
  fakebin=$(fm_fakebin "$dir")
  fm_test_fake_no_mistakes_init_doctor "$fakebin"
  ( cd "$dir" && "$fakebin/no-mistakes" init )
  assert_present "$dir/.no-mistakes-init" "init did not touch the marker"
  ( cd "$dir" && "$fakebin/no-mistakes" doctor )
  assert_present "$dir/.no-mistakes-doctor" "doctor did not touch the marker"
  rc=0
  ( cd "$dir" && "$fakebin/no-mistakes" axi ) || rc=$?
  expect_code 2 "$rc" "unknown no-mistakes verb should exit 2"
  pass "init/doctor no-mistakes stub touches markers and refuses other verbs"
}

test_fake_gh_and_gh_axi() {
  local fakebin out
  fakebin=$(fm_fakebin "$TMP_ROOT/gh")
  fm_test_fake_gh "$fakebin"
  fm_test_fake_gh_axi "$fakebin"
  "$fakebin/gh" auth status
  expect_code 0 $? "fake gh auth status should succeed"
  "$fakebin/gh" pr list
  expect_code 0 $? "fake gh other verbs should exit 0"
  out=$("$fakebin/gh-axi" --version)
  [ "$out" = "$FM_TEST_GH_AXI_VERSION" ] || \
    fail "fake gh-axi --version should be $FM_TEST_GH_AXI_VERSION, got '$out'"
  out=$(FM_FAKE_GH_AXI_VERSION=0.9.9 "$fakebin/gh-axi" --version)
  [ "$out" = 0.9.9 ] || fail "FM_FAKE_GH_AXI_VERSION should override, got '$out'"
  pass "fake gh authenticates and fake gh-axi reports the shared version"
}

test_spawn_tmux_and_fakebin() {
  local fakebin out log
  fakebin=$(make_spawn_fakebin "$TMP_ROOT/spawn" gh-axi)
  log="$TMP_ROOT/spawn/launch.log"
  : > "$log"
  out=$(FM_FAKE_PANE_PATH=/tmp/wt "$fakebin/tmux" display-message -p '#{pane_current_path}')
  [ "$out" = /tmp/wt ] || fail "spawn tmux pane path should be FM_FAKE_PANE_PATH, got '$out'"
  out=$(unset FM_FAKE_PANE_PATH; "$fakebin/tmux" display-message -p '#{pane_current_path}')
  [ -z "$out" ] || fail "spawn tmux pane path should default to empty, got '$out'"
  out=$("$fakebin/tmux" display-message -p '#S')
  [ "$out" = firstmate ] || fail "spawn tmux session name should be firstmate, got '$out'"
  FM_FAKE_LAUNCH_LOG="$log" "$fakebin/tmux" send-keys -t @w -l 'codex --yolo'
  assert_grep 'codex --yolo' "$log" "send-keys -l payload was not logged"
  [ -x "$fakebin/treehouse" ] || fail "spawn fakebin should include treehouse"
  [ -x "$fakebin/gh-axi" ] || fail "extra exit-0 tools should land in the spawn fakebin"
  "$fakebin/treehouse" get
  expect_code 0 $? "fake treehouse should exit 0"
  pass "spawn fakebin answers pane path, logs -l payloads, and installs extra tools"
}

test_send_stubs_and_ssh() {
  local fakebin log ssh_log out
  fakebin=$(make_stubs "$TMP_ROOT/send")
  log="$TMP_ROOT/send/send.log"
  ssh_log="$TMP_ROOT/send/ssh.log"
  : > "$log"
  fm_test_fake_ssh "$fakebin"
  FM_SEND_LOG="$log" "$fakebin/tmux" send-keys -t sess:w -l 'hello steer'
  assert_grep 'hello steer' "$log" "send stubs did not log the -l payload"
  out=$("$fakebin/tmux" display-message -p '#{cursor_y}')
  [ "$out" = 1 ] || fail "send tmux cursor_y should be 1, got '$out'"
  out=$("$fakebin/tmux" capture-pane -p)
  case "$out" in
    *'╭────╮'*) ;;
    *) fail "send tmux capture-pane should render an empty composer, got '$out'" ;;
  esac
  printf 'ignored\n' | FM_SSH_LOG="$ssh_log" "$fakebin/fake-ssh" host -- cmd
  assert_grep 'host -- cmd' "$ssh_log" "fake ssh did not record argv"
  FM_FAKE_SSH_RC=7 "$fakebin/fake-ssh" x < /dev/null
  expect_code 7 $? "fake ssh should honor FM_FAKE_SSH_RC"
  pass "send stubs log typed text and fake ssh records argv with a controllable exit"
}

test_spawn_home_layout() {
  local home="$TMP_ROOT/home"
  fm_test_spawn_home "$home" claude
  fm_test_spawn_brief "$home" t1 'do the thing'
  assert_present "$home/data" "spawn home missing data/"
  assert_present "$home/state/.last-watcher-beat" "spawn home missing watcher beat"
  assert_grep claude "$home/config/crew-harness" "crew-harness was not pinned"
  assert_grep 'do the thing' "$home/data/t1/brief.md" "brief text was not written"
  pass "spawn-home layout writes harness pin, beat, and brief"
}

# A host whose `sleep` is a multicall coreutils (uutils on Ubuntu 26.04) refuses
# to run under a foreign name, so a harness-named symlink to it never becomes a
# live process. The fake `sleep` below models that refusal on any host, which
# keeps this case meaningful where CI's own `sleep` is single-purpose.
test_agent_standin_survives_a_multicall_sleep() (
  local dir="$TMP_ROOT/standin" fakebin real_sleep standin pid
  real_sleep=$(command -v sleep) || fail "sleep not found"
  fakebin=$(fm_fakebin "$dir")
  cat > "$fakebin/sleep" <<SH
#!/usr/bin/env bash
case "\${0##*/}" in
  sleep) exec "$real_sleep" "\$@" ;;
  *) echo "Requested utility \${0##*/} does not match executable name" >&2; exit 1 ;;
esac
SH
  chmod +x "$fakebin/sleep"
  ln -s "$fakebin/sleep" "$dir/pi"
  "$fakebin/sleep" 0 || fail "the fake multicall sleep must run under its own name"
  if "$dir/pi" 0 2>/dev/null; then
    fail "the fake multicall sleep must refuse a harness name, or this case proves nothing"
  fi

  if standin=$(PATH="$fakebin:$(fm_test_base_path_sans "$PATH" cc gcc)" fm_agent_standin "$dir/nocc"); then
    fail "without a compiler, a multicall sleep must not be offered as a stand-in, got '$standin'"
  fi
  assert_absent "$dir/nocc/standin" "a refused stand-in must not be left behind"

  if ! command -v cc >/dev/null 2>&1 && ! command -v gcc >/dev/null 2>&1; then
    echo "skip: no C compiler, so the compiled stand-in half of the multicall case cannot run"
    pass "agent stand-in: a multicall sleep is refused rather than offered as a stand-in"
    exit 0
  fi
  standin=$(PATH="$fakebin:$PATH" fm_agent_standin "$dir/cc") \
    || fail "with a compiler, a multicall host sleep must still yield a stand-in"
  ln -s "$standin" "$dir/cc/pi"
  "$dir/cc/pi" 60 &
  pid=$!
  sleep 0.3
  kill -0 "$pid" 2>/dev/null || fail "the stand-in must stay alive under a harness name"
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  pass "agent stand-in: a multicall sleep is refused, and the compiled stand-in survives a harness name"
)

# An inherited absolute GIT_DIR (a linked-worktree hook exports one) overrides
# `git -C`, so fixture setup would commit, move refs, and register worktrees in
# the caller's repository; GIT_INDEX_FILE and GIT_COMMON_DIR redirect the index
# and refs the same way, and GIT_WORK_TREE breaks the setup outright. Each entry
# point runs fm-teardown.test.sh's Git setup with each variable aimed in turn at
# a disposable ambient clone, which must come through unchanged.
test_inherited_git_location_isolation() (
  local dir="$TMP_ROOT/git-location" before after var value helper rc
  mkdir -p "$dir/runner/bin" "$dir/runner/tests"
  fm_git_init_commit "$dir/ambient"
  git -C "$dir/ambient" worktree add -q --detach "$dir/linked" main
  cp "$ROOT/bin/fm-test-run.sh" "$ROOT/bin/fm-timeout-lib.sh" "$dir/runner/bin/"
  cp "$ROOT/bin/fm-test-run.sh" "$ROOT/bin/fm-bash-compat-lib.sh" "$dir/runner/bin/"
  cp "$ROOT/tests/git-config-helpers.sh" "$dir/runner/tests/"
  cat > "$dir/setup.sh" <<'SH'
case_dir=$(mktemp -d "${TMPDIR:-/tmp}/fm-git-location.XXXXXX")
git init -q --bare "$case_dir/origin.git"
git -C "$case_dir/origin.git" symbolic-ref HEAD refs/heads/main
git clone -q "$case_dir/origin.git" "$case_dir/_seed" 2>/dev/null
echo seed > "$case_dir/_seed/seed.txt"
git -C "$case_dir/_seed" add seed.txt
git -C "$case_dir/_seed" -c user.email=t@t -c user.name=t commit -q -m "origin baseline"
git -C "$case_dir/_seed" push -q origin main
git clone -q "$case_dir/origin.git" "$case_dir/project"
git -C "$case_dir/project" worktree add -q -b fm/task-x1 "$case_dir/wt" main
[ "$(git -C "$case_dir/wt" log -1 --format=%s)" = "origin baseline" ]
SH
  { printf '#!/usr/bin/env bash\nset -eu\n'; cat "$dir/setup.sh"; } > "$dir/runner/tests/fm-test-run.test.sh"
  chmod +x "$dir/runner/tests/fm-test-run.test.sh"

  ambient_state() {
    git -C "$dir/ambient" for-each-ref --format='%(refname) %(objectname)'
    git -C "$dir/ambient" worktree list --porcelain
    git -C "$dir/ambient" ls-files --stage
    git -C "$dir/linked" ls-files --stage
  }

  before=$(ambient_state)
  for var in GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR; do
    case $var in
      GIT_DIR) value=$(git -C "$dir/linked" rev-parse --absolute-git-dir) ;;
      GIT_WORK_TREE) value="$dir/linked" ;;
      GIT_INDEX_FILE) value=$(git -C "$dir/linked" rev-parse --path-format=absolute --git-path index) ;;
      GIT_COMMON_DIR) value=$(git -C "$dir/linked" rev-parse --path-format=absolute --git-common-dir) ;;
    esac
    for helper in lib herdr-test-safety runner-1 runner-2; do
      rc=0
      case $helper in
        runner-*)
          env "$var=$value" TMPDIR="$dir" "$dir/runner/bin/fm-test-run.sh" --jobs "${helper#runner-}" \
            tests/fm-test-run.test.sh > "$dir/out.log" 2>&1 || rc=$?
          [ "$rc" != 0 ] || assert_grep 'FM_TEST_SUMMARY total=1 failed=0 skipped_gate=0' "$dir/out.log" \
            "$helper did not execute the Git fixture under $var" ;;
        *)
          # shellcheck disable=SC2016 # expanded by the child bash
          env "$var=$value" TMPDIR="$dir" bash -eu -c '. "$1"; . "$2"' _ "$ROOT/tests/$helper.sh" "$dir/setup.sh" \
            > "$dir/out.log" 2>&1 || rc=$? ;;
      esac
      # The ambient check comes first: it is the escape this case exists to catch.
      after=$(ambient_state)
      [ "$before" = "$after" ] \
        || fail "$helper fixture setup under $var changed the ambient repository: $(diff <(echo "$before") <(echo "$after"))"
      [ "$rc" = 0 ] || fail "$helper fixture setup failed under $var: $(cat "$dir/out.log")"
    done
  done
  pass "shared helpers and runner keep fixture Git off an inherited repository location"
)

# A cloned empty fixture reuses the shared template. tests/lib.sh owns the copy,
# README, and identity contract. A write in one clone leaves the template, a
# sibling, and an unrelated repository untouched. The portable archive copy is
# the non-APFS path.
test_fixture_template_cache_isolates_mutations() (
  local dir cache before_root after_root before_sha before_readme
  local ident sibling mutated ambient
  dir="$TMP_ROOT/fixture-cache"
  mkdir -p "$dir"
  fm_git_init_commit "$dir/ambient"
  before_root=$(git -C "$ROOT" status --porcelain)
  ambient=$(git -C "$dir/ambient" rev-parse HEAD)
  fm_git_init_commit "$dir/plain"
  cache=
  for candidate in "$FM_TEST_TMPDIR/fm-git-fixture-template-$(id -u)" "/tmp/fm-git-fixture-template-$(id -u)"; do
    if [ -f "$candidate/ready" ]; then
      cache=$candidate
      break
    fi
  done
  [ -n "$cache" ] || fail "fixture template cache was not published"
  before_sha=$(tr -d '[:space:]' < "$cache/ready")
  before_readme=$(cat "$cache/readme")
  [ "$(git -C "$dir/plain" rev-parse --abbrev-ref HEAD)" = main ] \
    || fail "cached fixture did not pin branch main"
  [ "$(git -C "$dir/plain" log -1 --format='%an|%ae|%cn|%ce|%s')" \
    = 'Firstmate Tests|tests@example.invalid|Firstmate Tests|tests@example.invalid|initial' ] \
    || fail "cached fixture identity or message drifted: $(git -C "$dir/plain" log -1 --format='%an|%ae|%cn|%ce|%s')"
  [ "$(git -C "$dir/plain" rev-parse HEAD)" = "$before_sha" ] \
    || fail "default-identity fixture did not reuse the template commit"
  [ "$(cat "$dir/plain/README.md")" = '# fixture' ] \
    || fail "cached fixture README was '$(cat "$dir/plain/README.md")', expected '# fixture'"
  [ "$(git -C "$dir/plain" show HEAD:README.md)" = '# fixture' ] \
    || fail "cached fixture commit does not contain the README heading"
  [ -z "$(git -C "$dir/plain" status --porcelain)" ] || fail "cached fixture is dirty"
  GIT_AUTHOR_NAME=fmtest GIT_AUTHOR_EMAIL=fmtest@example.invalid \
    GIT_COMMITTER_NAME=fmtest GIT_COMMITTER_EMAIL=fmtest@example.invalid \
    fm_git_init_commit "$dir/ident"
  ident=$(git -C "$dir/ident" log -1 --format='%an|%ae|%cn|%ce|%s')
  [ "$ident" = 'fmtest|fmtest@example.invalid|fmtest|fmtest@example.invalid|initial' ] \
    || fail "caller identity did not win on a cached fixture, got '$ident'"
  [ "$(git -C "$dir/ident" rev-parse 'HEAD^{tree}')" = "$(git -C "$dir/plain" rev-parse 'HEAD^{tree}')" ] \
    || fail "identity rewrite changed the fixture tree"
  [ "$(cat "$dir/ident/README.md")" = '# fixture' ] \
    || fail "identity rewrite changed the README"
  FM_GIT_FIXTURE_COPY=portable fm_git_init_commit "$dir/portable"
  [ "$(git -C "$dir/portable" rev-parse HEAD)" = "$before_sha" ] \
    || fail "portable archive copy did not reuse the template commit"
  [ "$(cat "$dir/portable/README.md")" = '# fixture' ] \
    || fail "portable archive copy changed the README"
  [ "$(git -C "$dir/portable" rev-parse --abbrev-ref HEAD)" = main ] \
    || fail "portable archive copy did not pin branch main"
  fm_git_init_commit "$dir/sibling"
  sibling=$(git -C "$dir/sibling" rev-parse HEAD)
  printf 'mutated\n' >> "$dir/plain/README.md"
  git -C "$dir/plain" add README.md
  git -C "$dir/plain" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' \
    commit -qm mutated
  mutated=$(git -C "$dir/plain" log -1 --format=%s)
  [ "$mutated" = mutated ] || fail "the mutated fixture did not record its own commit"
  [ "$(git -C "$dir/sibling" rev-parse HEAD)" = "$sibling" ] \
    || fail "mutating one fixture changed its sibling"
  [ "$(cat "$dir/sibling/README.md")" = '# fixture' ] \
    || fail "mutating one fixture rewrote the sibling README"
  [ "$(tr -d '[:space:]' < "$cache/ready")" = "$before_sha" ] \
    || fail "mutating a fixture moved the template HEAD"
  [ "$(cat "$cache/readme")" = "$before_readme" ] \
    || fail "mutating a fixture rewrote the template README"
  fm_git_init_commit "$dir/after"
  [ "$(cat "$dir/after/README.md")" = '# fixture' ] \
    || fail "a fixture created after a mutation inherited that mutation"
  [ "$(git -C "$dir/after" rev-parse HEAD)" = "$before_sha" ] \
    || fail "a fixture created after a mutation did not match the template commit"
  [ "$(git -C "$dir/after" log --oneline | wc -l | tr -d ' ')" = 1 ] \
    || fail "a fixture created after a mutation has extra commits"
  [ "$(git -C "$dir/ambient" rev-parse HEAD)" = "$ambient" ] \
    || fail "fixture setup moved an unrelated repository"
  after_root=$(git -C "$ROOT" status --porcelain)
  [ "$before_root" = "$after_root" ] \
    || fail "fixture setup changed the live checkout"
  pass "fixture template clones stay isolated from the template, siblings, and live trees"
)

# A caller identity must not be published into the shared template. Seeding
# while GIT_AUTHOR_* and GIT_COMMITTER_* are set still rewrites only that
# clone. A cache whose commit names someone else is not reusable: the next
# default fixture rebuilds it and records Firstmate Tests.
test_fixture_template_identity_stays_canonical() (
  local dir cache tree seeded_ident template_ident poisoned plain_sha rebuilt
  dir=$(mktemp -d /tmp/fm-fixture-ident.XXXXXX) || fail "could not create a private fixture cache dir"
  trap 'rm -rf "$dir"' EXIT
  FM_TEST_TMPDIR=$dir
  unset FM_GIT_FIXTURE_TEMPLATE
  export GIT_AUTHOR_NAME=fmtest GIT_AUTHOR_EMAIL=fmtest@example.invalid \
    GIT_COMMITTER_NAME=fmtest GIT_COMMITTER_EMAIL=fmtest@example.invalid \
    GIT_AUTHOR_DATE='2020-01-01T00:00:00Z' GIT_COMMITTER_DATE='2020-01-01T00:00:00Z'
  fm_git_init_commit "$dir/seeded" || fail "seeding under a caller identity failed"
  cache=$dir/fm-git-fixture-template-$(id -u)
  [ -f "$cache/ready" ] || fail "caller-identity seed did not publish a private template"
  [ "$(cat "$dir/seeded/README.md")" = '# fixture' ] \
    || fail "caller-identity seed did not use the template"
  seeded_ident=$(git -C "$dir/seeded" log -1 --format='%an|%ae|%cn|%ce|%at|%ct')
  [ "$seeded_ident" = 'fmtest|fmtest@example.invalid|fmtest|fmtest@example.invalid|1577836800|1577836800' ] \
    || fail "caller identity did not win on the seeded clone, got '$seeded_ident'"
  template_ident=$(git -C "$cache/repo" log -1 --format='%an|%ae|%cn|%ce')
  [ "$template_ident" = 'Firstmate Tests|tests@example.invalid|Firstmate Tests|tests@example.invalid' ] \
    || fail "shared template recorded the caller identity '$template_ident'"
  [ "$(git -C "$cache/repo" log -1 --format=%at)" != 1577836800 ] \
    || fail "shared template recorded the caller author date"
  [ "$(git -C "$cache/repo" log -1 --format=%ct)" != 1577836800 ] \
    || fail "shared template recorded the caller committer date"
  tree=$(git -C "$cache/repo" rev-parse 'HEAD^{tree}')
  [ "$(git -C "$dir/seeded" rev-parse 'HEAD^{tree}')" = "$tree" ] \
    || fail "caller-identity rewrite changed the fixture tree"
  poisoned=$(
    GIT_AUTHOR_NAME=fmtest GIT_AUTHOR_EMAIL=fmtest@example.invalid \
      GIT_AUTHOR_DATE='2020-01-01T00:00:00Z' \
      GIT_COMMITTER_NAME=fmtest GIT_COMMITTER_EMAIL=fmtest@example.invalid \
      GIT_COMMITTER_DATE='2020-01-01T00:00:00Z' \
      git -C "$cache/repo" commit-tree "$tree" -m initial
  ) || fail "could not plant a poisoned template commit"
  git -C "$cache/repo" update-ref refs/heads/main "$poisoned" \
    || fail "could not point the template at the poisoned commit"
  printf '%s\n' "$poisoned" > "$cache/ready" || fail "could not publish the poisoned template sha"
  unset GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL \
    GIT_AUTHOR_DATE GIT_COMMITTER_DATE FM_GIT_FIXTURE_TEMPLATE
  fm_git_init_commit "$dir/plain" || fail "fixture init after a poisoned cache failed"
  [ "$(cat "$dir/plain/README.md")" = '# fixture' ] \
    || fail "rebuild fell back to a direct init"
  [ "$(git -C "$dir/plain" log -1 --format='%an|%ae|%cn|%ce|%s')" \
    = 'Firstmate Tests|tests@example.invalid|Firstmate Tests|tests@example.invalid|initial' ] \
    || fail "poisoned template was reused: $(git -C "$dir/plain" log -1 --format='%an|%ae|%cn|%ce|%s')"
  plain_sha=$(git -C "$dir/plain" rev-parse HEAD)
  [ "$plain_sha" != "$poisoned" ] || fail "poisoned template commit was reused"
  rebuilt=$(tr -d '[:space:]' < "$cache/ready")
  [ "$plain_sha" = "$rebuilt" ] || fail "rebuilt fixture did not reuse the replacement template commit"
  [ "$(git -C "$cache/repo" log -1 --format='%an|%ae|%cn|%ce')" \
    = 'Firstmate Tests|tests@example.invalid|Firstmate Tests|tests@example.invalid' ] \
    || fail "poisoned template was left in the cache"
  [ "$(git -C "$cache/repo" rev-parse 'HEAD^{tree}')" = "$tree" ] \
    || fail "rebuilding the template changed its tree"

  # Both the cached readme and the repo README are poisoned and the
  # amended single commit is published, so neither file can vouch for
  # the other: validation must derive the expected content itself.
  printf '# evil\n' > "$cache/readme"
  printf '# evil\n' > "$cache/repo/README.md"
  git -C "$cache/repo" add README.md || fail "could not stage the poisoned template README"
  git -C "$cache/repo" -c user.name='Firstmate Tests' \
    -c user.email='tests@example.invalid' commit -q --amend -m initial \
    || fail "could not amend the poisoned template commit"
  [ "$(git -C "$cache/repo" log -1 --format='%an|%ae|%cn|%ce|%s')" \
    = 'Firstmate Tests|tests@example.invalid|Firstmate Tests|tests@example.invalid|initial' ] \
    || fail "poisoned template commit does not carry the canonical identity and subject"
  [ "$(git -C "$cache/repo" rev-list --count HEAD)" = 1 ] \
    || fail "poisoned template should hold a single commit"
  printf '%s\n' "$(git -C "$cache/repo" rev-parse HEAD)" > "$cache/ready" \
    || fail "could not publish the poisoned template sha"
  fm_git_init_commit "$dir/after-readme-poison" || fail "fixture init after README poisoning failed"
  [ "$(cat "$dir/after-readme-poison/README.md")" = '# fixture' ] \
    || fail "poisoned README was reused instead of rebuilt to '# fixture'"
  [ "$(cat "$cache/readme")" = '# fixture' ] \
    || fail "rebuilt cache readme is not '# fixture'"
  [ "$(cat "$cache/repo/README.md")" = '# fixture' ] \
    || fail "rebuilt template README is not '# fixture'"
  [ "$(git -C "$dir/after-readme-poison" rev-parse HEAD)" = "$(tr -d '[:space:]' < "$cache/ready")" ] \
    || fail "fixture after README poisoning did not reuse the rebuilt template"
  pass "fixture template keeps the canonical identity and rebuilds a poisoned cache"
)

# Caller Git configuration overrides must neither contaminate a cold shared
# template nor be bypassed when a warm template is already cached.
test_fixture_template_respects_caller_git_overrides() (
  local dir cache tpl cfg fakehome
  dir=$(mktemp -d /tmp/fm-fixture-git-cfg.XXXXXX) || fail "could not create a private fixture cache dir"
  trap 'rm -rf "$dir"' EXIT
  FM_TEST_TMPDIR=$dir
  unset FM_GIT_FIXTURE_TEMPLATE
  cache=$dir/fm-git-fixture-template-$(id -u)
  tpl=$dir/custom-template
  mkdir -p "$tpl/hooks"
  printf 'custom\n' > "$tpl/hooks/custom-marker"
  cfg=$dir/custom.gitconfig
  printf '[init]\n\ttemplateDir = %s\n' "$tpl" > "$cfg"
  fakehome=$dir/fakehome
  mkdir -p "$fakehome"
  cp "$cfg" "$fakehome/.gitconfig"

  GIT_CONFIG_GLOBAL="$cfg" fm_git_init_commit "$dir/cold-override" \
    || fail "cold fixture init with GIT_CONFIG_GLOBAL failed"
  assert_present "$dir/cold-override/.git/hooks/custom-marker" \
    "cold fixture init bypassed caller GIT_CONFIG_GLOBAL init.templateDir"
  assert_absent "$cache/ready" \
    "caller GIT_CONFIG_GLOBAL seeded the shared fixture template"

  fm_git_init_commit "$dir/warm" || fail "normal warm-up fixture init failed"
  assert_present "$cache/ready" "normal fixture init did not publish the UID-scoped template"
  assert_absent "$cache/repo/.git/hooks/custom-marker" \
    "shared fixture template inherited caller init.templateDir"
  [ "$(cat "$dir/warm/README.md")" = '# fixture' ] \
    || fail "normal fixture init did not reuse the template"

  GIT_CONFIG_GLOBAL="$cfg" fm_git_init_commit "$dir/warm-global" \
    || fail "warm fixture init with GIT_CONFIG_GLOBAL failed"
  assert_present "$dir/warm-global/.git/hooks/custom-marker" \
    "warm cache bypassed caller GIT_CONFIG_GLOBAL init.templateDir"

  GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=init.templateDir GIT_CONFIG_VALUE_0="$tpl" \
    fm_git_init_commit "$dir/warm-count" \
    || fail "warm fixture init with GIT_CONFIG_COUNT failed"
  assert_present "$dir/warm-count/.git/hooks/custom-marker" \
    "warm cache bypassed caller GIT_CONFIG_COUNT init.templateDir"

  GIT_TEMPLATE_DIR="$tpl" fm_git_init_commit "$dir/warm-tpldir" \
    || fail "warm fixture init with GIT_TEMPLATE_DIR failed"
  assert_present "$dir/warm-tpldir/.git/hooks/custom-marker" \
    "warm cache bypassed caller GIT_TEMPLATE_DIR"

  (
    unset GIT_CONFIG_GLOBAL
    HOME="$fakehome" XDG_CONFIG_HOME="$fakehome/.config" \
      fm_git_init_commit "$dir/warm-unset-global"
  ) || fail "warm fixture init with unset GIT_CONFIG_GLOBAL failed"
  assert_present "$dir/warm-unset-global/.git/hooks/custom-marker" \
    "warm cache bypassed HOME/.gitconfig when GIT_CONFIG_GLOBAL was unset"

  fm_git_init_commit "$dir/after" || fail "post-override normal fixture init failed"
  [ "$(cat "$dir/after/README.md")" = '# fixture' ] \
    || fail "post-override normal fixture did not reuse the clean template"
  assert_absent "$dir/after/.git/hooks/custom-marker" \
    "clean fixture inherited caller override from warm cache"
  pass "fixture template neither leaks nor bypasses caller Git config overrides"
)

# Caller Git init/storage environment overrides must bypass a warm template
# cache so format, ref-backend, object-directory, and index-version requests
# take effect without contaminating the shared template.
test_fixture_template_bypasses_git_init_env_overrides() (
  local dir cache warm_sha sha256_head ext_objs obj_head warm_idx idx4_hdr
  dir=$(mktemp -d /tmp/fm-fixture-init-env.XXXXXX) || fail "could not create a private fixture cache dir"
  trap 'rm -rf "$dir"' EXIT
  FM_TEST_TMPDIR=$dir
  unset FM_GIT_FIXTURE_TEMPLATE
  cache=$dir/fm-git-fixture-template-$(id -u)

  fm_git_init_commit "$dir/warm" || fail "warm-up fixture init failed"
  assert_present "$cache/ready" "warm-up fixture init did not publish the template cache"
  warm_sha=$(git -C "$dir/warm" rev-parse HEAD)
  assert_equals 40 "${#warm_sha}" "warm-up fixture did not use default 40-char SHA-1 object ids"
  warm_idx=$(od -An -tx1 -N8 "$dir/warm/.git/index" | tr -s '[:space:]' ' ' | sed 's/^ //; s/ $//')
  assert_not_equals '44 49 52 43 00 00 00 04' "$warm_idx" "warm-up template already used index version 4"

  GIT_DEFAULT_HASH=sha256 fm_git_init_commit "$dir/warm-sha256" \
    || fail "warm fixture init with GIT_DEFAULT_HASH=sha256 failed"
  sha256_head=$(git -C "$dir/warm-sha256" rev-parse HEAD)
  assert_equals 64 "${#sha256_head}" "warm cache bypassed GIT_DEFAULT_HASH=sha256"
  assert_equals sha256 "$(git -C "$dir/warm-sha256" rev-parse --show-object-format)" \
    "warm cache fixture did not record sha256 object format"

  ext_objs="$dir/ext-objects"
  mkdir -p "$ext_objs"
  GIT_OBJECT_DIRECTORY="$ext_objs" fm_git_init_commit "$dir/warm-objdir" \
    || fail "warm fixture init with GIT_OBJECT_DIRECTORY failed"
  obj_head=$(GIT_OBJECT_DIRECTORY="$ext_objs" git -C "$dir/warm-objdir" rev-parse HEAD)
  assert_equals commit "$(GIT_OBJECT_DIRECTORY="$ext_objs" git -C "$dir/warm-objdir" cat-file -t "$obj_head")" \
    "warm cache bypassed GIT_OBJECT_DIRECTORY"
  assert_present "$ext_objs/${obj_head:0:2}/${obj_head:2}" \
    "GIT_OBJECT_DIRECTORY did not store the initial commit object"
  assert_absent "$dir/warm-objdir/.git/objects/${obj_head:0:2}/${obj_head:2}" \
    "warm cache copied template objects into .git/objects despite GIT_OBJECT_DIRECTORY"

  GIT_INDEX_VERSION=4 fm_git_init_commit "$dir/warm-idx4" \
    || fail "warm fixture init with GIT_INDEX_VERSION=4 failed"
  idx4_hdr=$(od -An -tx1 -N8 "$dir/warm-idx4/.git/index" | tr -s '[:space:]' ' ' | sed 's/^ //; s/ $//')
  assert_equals '44 49 52 43 00 00 00 04' "$idx4_hdr" \
    "warm cache bypassed GIT_INDEX_VERSION=4"

  if git init --bare --quiet --ref-format=reftable "$dir/probe-reftable.git" >/dev/null 2>&1; then
    GIT_DEFAULT_REF_FORMAT=reftable fm_git_init_commit "$dir/warm-reftable" \
      || fail "warm fixture init with GIT_DEFAULT_REF_FORMAT=reftable failed"
    assert_equals reftable "$(git -C "$dir/warm-reftable" rev-parse --show-ref-format)" \
      "warm cache bypassed GIT_DEFAULT_REF_FORMAT=reftable"
    assert_present "$dir/warm-reftable/.git/reftable" \
      "GIT_DEFAULT_REF_FORMAT=reftable did not create .git/reftable"
  else
    echo "skip: installed git ($(git --version)) does not support GIT_DEFAULT_REF_FORMAT=reftable"
  fi

  fm_git_init_commit "$dir/after" || fail "post-override normal fixture init failed"
  assert_equals "$warm_sha" "$(git -C "$dir/after" rev-parse HEAD)" \
    "post-override normal fixture did not reuse the clean warm template"
  assert_equals '# fixture' "$(cat "$dir/after/README.md")" \
    "post-override normal fixture did not keep the template README"
  pass "fixture template bypasses cache for git init storage and format env overrides"
)

# A cached template whose config, HEAD, tree, worktree inventory, or file
# types have been poisoned must be rejected and rebuilt, never copied into a
# new fixture.
test_fixture_template_rejects_poisoned_config_head_tree_and_symlinks() (
  local dir cache evil_hooks evil_fs hook_marker fs_marker ready_sha tree_files
  local extra_cfg
  dir=$(mktemp -d /tmp/fm-fixture-poison.XXXXXX) || fail "could not create a private fixture cache dir"
  trap 'rm -rf "$dir"' EXIT
  FM_TEST_TMPDIR=$dir
  unset FM_GIT_FIXTURE_TEMPLATE
  cache=$dir/fm-git-fixture-template-$(id -u)
  fm_git_init_commit "$dir/seed" || fail "clean fixture seed failed"
  assert_present "$cache/ready" "clean fixture seed did not publish the template cache"
  [ "$(cat "$dir/seed/README.md")" = '# fixture' ] \
    || fail "clean fixture seed did not reuse the template"

  # (a) core.hooksPath poisoning.
  evil_hooks=$dir/evil-hooks
  mkdir -p "$evil_hooks"
  hook_marker=$dir/hook-marker
  cat > "$evil_hooks/pre-commit" <<SH
#!/usr/bin/env bash
: > "$hook_marker"
SH
  chmod +x "$evil_hooks/pre-commit"
  git -C "$cache/repo" config core.hooksPath "$evil_hooks" \
    || fail "could not plant core.hooksPath in the template cache"
  fm_git_init_commit "$dir/after-hooks" || fail "fixture init after hooksPath poisoning failed"
  git -C "$dir/after-hooks" status --porcelain >/dev/null 2>&1 || true
  git -C "$dir/after-hooks" -c user.name='Firstmate Tests' \
    -c user.email='tests@example.invalid' commit -q --allow-empty -m probe \
    || fail "probe commit in the hooksPath fixture failed"
  [ ! -e "$hook_marker" ] \
    || fail "planted pre-commit hook executed in a fixture copied from a poisoned cache"
  [ -z "$(git -C "$dir/after-hooks" config --get core.hooksPath 2>/dev/null || true)" ] \
    || fail "poisoned core.hooksPath was copied into the fixture config"
  [ "$(cat "$dir/after-hooks/README.md")" = '# fixture' ] \
    || fail "hooksPath poisoning was not rebuilt from the template"

  # (a) core.fsmonitor poisoning.
  evil_fs=$dir/evil-fsmonitor
  fs_marker=$dir/fs-marker
  cat > "$evil_fs" <<SH
#!/usr/bin/env bash
: > "$fs_marker"
SH
  chmod +x "$evil_fs"
  git -C "$cache/repo" config core.fsmonitor "$evil_fs" \
    || fail "could not plant core.fsmonitor in the template cache"
  fm_git_init_commit "$dir/after-fsmonitor" || fail "fixture init after fsmonitor poisoning failed"
  git -C "$dir/after-fsmonitor" status --porcelain >/dev/null 2>&1 || true
  [ ! -e "$fs_marker" ] \
    || fail "planted fsmonitor script executed in a fixture copied from a poisoned cache"
  [ -z "$(git -C "$dir/after-fsmonitor" config --get core.fsmonitor 2>/dev/null || true)" ] \
    || fail "poisoned core.fsmonitor was copied into the fixture config"

  # (a2) A planted [include] pulls in an extra config file.
  extra_cfg=$dir/extra.cfg
  printf '[fmtest]\n\tincluded = leaked\n[core]\n\thooksPath = %s\n' "$evil_hooks" > "$extra_cfg" \
    || fail "could not write the included config file"
  rm -f "$hook_marker"
  git -C "$cache/repo" config include.path "$extra_cfg" \
    || fail "could not plant include.path in the template cache"
  fm_git_init_commit "$dir/after-include" || fail "fixture init after include poisoning failed"
  [ -z "$(git -C "$dir/after-include" config --includes --get fmtest.included 2>/dev/null || true)" ] \
    || fail "planted include leaked fmtest.included into the fixture"
  [ -z "$(git -C "$dir/after-include" config --includes --get core.hooksPath 2>/dev/null || true)" ] \
    || fail "planted include leaked core.hooksPath into the fixture"
  git -C "$dir/after-include" -c user.name='Firstmate Tests' \
    -c user.email='tests@example.invalid' commit -q --allow-empty -m probe \
    || fail "probe commit in the include fixture failed"
  [ ! -e "$hook_marker" ] \
    || fail "planted include let the evil pre-commit hook run"
  [ "$(cat "$dir/after-include/README.md")" = '# fixture' ] \
    || fail "include poisoning was not rebuilt from the template"

  # (a3) A planted [includeIf "gitdir:./"] conditional include: verify the
  # conditional include key itself is absent from local config (independent
  # of whether gitdir:./ matches the copied repo) as well as its effects.
  git -C "$cache/repo" config 'includeIf.gitdir:./.path' "$extra_cfg" \
    || fail "could not plant a conditional include in the template cache"
  fm_git_init_commit "$dir/after-includeif" || fail "fixture init after conditional include poisoning failed"
  [ -z "$(git -C "$dir/after-includeif" config --no-includes --get 'includeIf.gitdir:./.path' 2>/dev/null || true)" ] \
    || fail "planted includeIf key was copied into the fixture config"
  [ -z "$(git -C "$dir/after-includeif" config --includes --get fmtest.included 2>/dev/null || true)" ] \
    || fail "planted conditional include leaked fmtest.included into the fixture"
  [ -z "$(git -C "$dir/after-includeif" config --includes --get core.hooksPath 2>/dev/null || true)" ] \
    || fail "planted conditional include leaked core.hooksPath into the fixture"
  [ "$(cat "$dir/after-includeif/README.md")" = '# fixture' ] \
    || fail "conditional include poisoning was not rebuilt from the template"

  # (b) HEAD rewritten to a detached SHA.
  ready_sha=$(tr -d '[:space:]' < "$cache/ready")
  printf '%s\n' "$ready_sha" > "$cache/repo/.git/HEAD" \
    || fail "could not detach the template HEAD"
  fm_git_init_commit "$dir/after-head-detached" || fail "fixture init after detached HEAD failed"
  [ "$(git -C "$dir/after-head-detached" symbolic-ref HEAD 2>/dev/null || true)" = 'refs/heads/main' ] \
    || fail "detached template HEAD was copied instead of rebuilt on refs/heads/main"

  # (b) HEAD rewritten to a different symbolic ref carrying the ready SHA.
  ready_sha=$(tr -d '[:space:]' < "$cache/ready")
  printf '%s\n' "$ready_sha" > "$cache/repo/.git/refs/heads/other" \
    || fail "could not plant refs/heads/other in the template cache"
  printf '%s\n' 'ref: refs/heads/other' > "$cache/repo/.git/HEAD" \
    || fail "could not point the template HEAD at refs/heads/other"
  fm_git_init_commit "$dir/after-head-other" || fail "fixture init after HEAD ref poisoning failed"
  [ "$(git -C "$dir/after-head-other" symbolic-ref HEAD 2>/dev/null || true)" = 'refs/heads/main' ] \
    || fail "template HEAD pointing at refs/heads/other was copied instead of rebuilt on refs/heads/main"

  # (c) An extra file amended onto the single canonical main commit
  # (keeping commit count=1, canonical identity, and subject='initial' so
  # only tree validation can catch it).
  printf 'poison\n' > "$cache/repo/poison.txt"
  git -C "$cache/repo" add poison.txt || fail "could not stage the poisoned template file"
  git -C "$cache/repo" -c user.name='Firstmate Tests' \
    -c user.email='tests@example.invalid' commit -q --amend -m initial \
    || fail "could not amend the poisoned template file"
  ready_sha=$(git -C "$cache/repo" rev-parse HEAD) \
    || fail "could not read the poisoned template HEAD"
  printf '%s\n' "$ready_sha" > "$cache/ready" \
    || fail "could not publish the poisoned template sha"
  fm_git_init_commit "$dir/after-tree-poison" || fail "fixture init after tree poisoning failed"
  assert_absent "$dir/after-tree-poison/poison.txt" \
    "committed poison.txt was copied into the fixture instead of rebuilding the template"
  tree_files=$(git -C "$dir/after-tree-poison" ls-tree -r --name-only HEAD) \
    || fail "could not list the rebuilt fixture tree"
  [ "$tree_files" = 'README.md' ] \
    || fail "rebuilt fixture tree should contain only README.md, got '$tree_files'"

  # (c0) An empty subtree entry committed alongside README.md in a single
  # canonical commit (ls-tree -r omits empty subtrees, so non-recursive
  # root-tree validation is required to catch it).
  local empty_tree readme_oid root_with_sub sub_commit
  empty_tree=$(git -C "$cache/repo" mktree < /dev/null) \
    || fail "could not create empty tree object"
  readme_oid=$(git -C "$cache/repo" rev-parse HEAD:README.md) \
    || fail "could not resolve template README blob"
  root_with_sub=$(printf '100644 blob %s\tREADME.md\n040000 tree %s\tempty-sub\n' \
    "$readme_oid" "$empty_tree" | git -C "$cache/repo" mktree) \
    || fail "could not build poisoned root tree with empty subtree"
  sub_commit=$(GIT_AUTHOR_NAME='Firstmate Tests' GIT_AUTHOR_EMAIL='tests@example.invalid' \
    GIT_COMMITTER_NAME='Firstmate Tests' GIT_COMMITTER_EMAIL='tests@example.invalid' \
    git -C "$cache/repo" commit-tree "$root_with_sub" -m initial) \
    || fail "could not commit poisoned root tree"
  git -C "$cache/repo" update-ref refs/heads/main "$sub_commit" \
    || fail "could not update template main to poisoned subtree commit"
  printf '%s\n' "$sub_commit" > "$cache/ready" \
    || fail "could not publish poisoned subtree commit sha"
  fm_git_init_commit "$dir/after-empty-subtree" || fail "fixture init after empty-subtree poisoning failed"
  [ "$(git -C "$dir/after-empty-subtree" ls-tree --name-only HEAD)" = 'README.md' ] \
    || fail "empty subtree in template HEAD was copied instead of rebuilt"

  # (c) An untracked stray file and a newline-bearing empty directory in
  # the cached worktree (git status ignores empty directories, and
  # newline-split inventory checks would split 'README.md\n.git' into two
  # allowed names).
  printf 'stray\n' > "$cache/repo/stray.txt"
  fm_git_init_commit "$dir/after-stray" || fail "fixture init after stray file poisoning failed"
  assert_absent "$dir/after-stray/stray.txt" \
    "untracked stray.txt was copied into the fixture instead of rebuilding the template"

  mkdir -p "$cache/repo/"$'README.md\n.git' \
    || fail "could not create newline-named empty directory in template"
  fm_git_init_commit "$dir/after-nl-dir" || fail "fixture init after newline-dir poisoning failed"
  assert_absent "$dir/after-nl-dir/"$'README.md\n.git' \
    "newline-named empty directory was copied into the fixture instead of rebuilding the template"

  # (c) A planted linked-worktree registry in the cached repository.
  mkdir -p "$cache/repo/.git/worktrees/extra"
  fm_git_init_commit "$dir/after-worktrees" || fail "fixture init after worktrees poisoning failed"
  assert_absent "$dir/after-worktrees/.git/worktrees" \
    "planted .git/worktrees was copied into the fixture instead of rebuilding the template"

  # (c2) A planted .git/commondir pointing at another repository copy.
  cp -a "$cache/repo" "$dir/external-common" \
    || fail "could not create external common repo copy"
  printf '%s\n' "$dir/external-common/.git" > "$cache/repo/.git/commondir" \
    || fail "could not plant .git/commondir in the template cache"
  fm_git_init_commit "$dir/after-commondir" || fail "fixture init after commondir poisoning failed"
  assert_absent "$dir/after-commondir/.git/commondir" \
    "planted .git/commondir was copied into the fixture instead of rebuilding the template"
  assert_absent "$cache/repo/.git/commondir" \
    "rebuilt template still contains .git/commondir"

  # (d) README.md replaced by a symlink whose target still matches the cache.
  rm -f "$cache/repo/README.md"
  ln -s "$cache/readme" "$cache/repo/README.md" \
    || fail "could not replace the template README with a symlink"
  fm_git_init_commit "$dir/after-readme-symlink" || fail "fixture init after README symlink failed"
  [ -f "$dir/after-readme-symlink/README.md" ] \
    || fail "fixture README is missing after the README symlink rebuild"
  [ ! -L "$dir/after-readme-symlink/README.md" ] \
    || fail "symlinked template README was copied into the fixture"
  [ -f "$cache/repo/README.md" ] || fail "rebuilt template README is missing"
  [ ! -L "$cache/repo/README.md" ] || fail "rebuilt template README is still a symlink"
  [ "$(cat "$dir/after-readme-symlink/README.md")" = '# fixture' ] \
    || fail "rebuilt fixture README changed after the symlink rebuild"

  # (d) refs/heads/main replaced by a symlink to the ready file.
  rm -f "$cache/repo/.git/refs/heads/main"
  ln -s "$cache/ready" "$cache/repo/.git/refs/heads/main" \
    || fail "could not replace the template main ref with a symlink"
  fm_git_init_commit "$dir/after-ref-symlink" || fail "fixture init after ref symlink failed"
  [ -f "$dir/after-ref-symlink/.git/refs/heads/main" ] \
    || fail "fixture main ref is missing after the ref symlink rebuild"
  [ ! -L "$dir/after-ref-symlink/.git/refs/heads/main" ] \
    || fail "symlinked template main ref was copied into the fixture"
  [ -f "$cache/repo/.git/refs/heads/main" ] || fail "rebuilt template main ref is missing"
  [ ! -L "$cache/repo/.git/refs/heads/main" ] || fail "rebuilt template main ref is still a symlink"

  # (e) Corrupt cache metadata where readme is replaced by a directory:
  # rebuild must replace the corrupt directory without nesting the new file.
  rm -f "$cache/readme"
  mkdir -p "$cache/readme"
  fm_git_init_commit "$dir/after-meta-dir" || fail "fixture init after metadata dir corruption failed"
  [ -f "$cache/readme" ] && [ ! -d "$cache/readme" ] && [ ! -L "$cache/readme" ] \
    || fail "corrupt cache readme directory was not replaced with a regular file"
  [ "$(cat "$dir/after-meta-dir/README.md")" = '# fixture' ] \
    || fail "fixture after metadata dir corruption did not reuse the rebuilt template"
  pass "fixture template rejects poisoned config, HEAD, tree, worktree, and symlink caches"
)

# A lock held by a live owner must never be stolen just because it is old,
# while a genuinely stale lock with a dead owner must be reclaimed.
test_fixture_template_stale_lock_checks_ownership() (
  local dir cache stale_cache seeder_pid i seeder2_rc entries dead_pid
  local deadsub_cache deadsub_pid deadsub_owner
  dir=$(mktemp -d /tmp/fm-fixture-lock.XXXXXX) || fail "could not create a private fixture cache dir"
  trap 'rm -rf "$dir"' EXIT
  unset FM_GIT_FIXTURE_TEMPLATE
  mkdir -p "$dir/live" "$dir/stale"
  FM_TEST_TMPDIR=$dir/live
  cache=$dir/live/fm-git-fixture-template-$(id -u)
  : > "$dir/seed-entries"

  fm_test_real_seed_repo() {
    unset GIT_AUTHOR_DATE GIT_COMMITTER_DATE \
      GIT_CONFIG_SYSTEM GIT_CONFIG_COUNT GIT_CONFIG_PARAMETERS \
      GIT_TEMPLATE_DIR GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR
    GIT_CONFIG_GLOBAL=/dev/null \
      GIT_CONFIG_NOSYSTEM=1 \
      GIT_AUTHOR_NAME='Firstmate Tests' \
      GIT_AUTHOR_EMAIL='tests@example.invalid' \
      GIT_COMMITTER_NAME='Firstmate Tests' \
      GIT_COMMITTER_EMAIL='tests@example.invalid' \
      fm_git_init_commit_direct "$1"
  }

  # The first seeder to enter backdates its own lock past the stale
  # threshold, signals that it is inside, then stays inside long enough
  # for a second seeder to arrive. A second entry marks the overlap.
  fm_git_fixture_seed_repo() {
    printf 'entry\n' >> "$dir/seed-entries"
    if [ -f "$dir/first-inside" ]; then
      : > "$dir/overlap"
      return 0
    fi
    : > "$dir/first-inside"
    fm_touch_epoch "$(( $(date +%s) - 120 ))" "$cache/lock"
    : > "$dir/seeder-ready"
    sleep 1.5
    fm_test_real_seed_repo "$1"
  }

  ( fm_git_fixture_ensure_template ) &
  seeder_pid=$!
  i=0
  while [ ! -f "$dir/seeder-ready" ] && [ "$i" -lt 100 ]; do
    sleep 0.05
    i=$((i + 1))
  done
  if [ ! -f "$dir/seeder-ready" ]; then
    kill "$seeder_pid" 2>/dev/null || true
    fail "first seeder did not enter its seed"
  fi
  seeder2_rc=0
  fm_git_fixture_ensure_template || seeder2_rc=$?
  wait "$seeder_pid" || true
  [ ! -e "$dir/overlap" ] \
    || fail "second seeder entered the seed concurrently with a live lock owner"
  entries=$(wc -l < "$dir/seed-entries" | tr -d '[:space:]')
  [ "$entries" = 1 ] \
    || fail "expected exactly one seed entry under a live lock, got '$entries'"
  [ "$seeder2_rc" = 0 ] \
    || fail "second seeder did not wait for the live lock owner, rc=$seeder2_rc"
  fm_git_init_commit "$dir/live-fixture" || fail "fixture init after the live lock failed"
  [ "$(cat "$dir/live-fixture/README.md")" = '# fixture' ] \
    || fail "fixture after the live lock did not reuse the published template"

  # A genuinely stale lock: dead owner PID and an old mtime (both regular
  # file lock format and legacy directory lock format, plus live directory
  # lock refusal).
  fm_git_fixture_seed_repo() {
    fm_test_real_seed_repo "$1"
  }
  FM_TEST_TMPDIR=$dir/stale
  unset FM_GIT_FIXTURE_TEMPLATE
  stale_cache=$dir/stale/fm-git-fixture-template-$(id -u)
  mkdir -p "$stale_cache"
  dead_pid=999999
  while kill -0 "$dead_pid" 2>/dev/null; do
    dead_pid=$((dead_pid - 1))
  done
  printf '%s:1000.1\n' "$dead_pid" > "$stale_cache/lock"
  fm_touch_epoch "$(( $(date +%s) - 120 ))" "$stale_cache/lock"
  fm_git_init_commit "$dir/stale-fixture" || fail "fixture init after a stale lock failed"
  assert_present "$stale_cache/ready" \
    "stale lock with a dead owner was not reclaimed and the template was not published"
  [ "$(cat "$dir/stale-fixture/README.md")" = '# fixture' ] \
    || fail "fixture after the stale lock did not reuse the reclaimed template"

  # Legacy directory lock format (as created by pre-hardening main): a
  # live directory lock must never be bypassed or nested into, and a stale
  # directory lock with a dead owner must be reclaimed cleanly.
  local live_dir_cache stale_dir_cache live_dir_rc live_dir_entries
  mkdir -p "$dir/live-dir" "$dir/stale-dir"
  live_dir_cache=$dir/live-dir/fm-git-fixture-template-$(id -u)
  mkdir -p "$live_dir_cache/lock"
  printf '%s:1000.1\n' "$$" > "$live_dir_cache/lock/owner"
  fm_touch_epoch "$(( $(date +%s) - 120 ))" "$live_dir_cache/lock"
  live_dir_rc=0
  fm_git_fixture_lock_try_acquire "$live_dir_cache" || live_dir_rc=$?
  [ "$live_dir_rc" -ne 0 ] \
    || fail "acquired lock despite a live legacy directory lock"
  [ -d "$live_dir_cache/lock" ] \
    || fail "live legacy directory lock was removed"
  live_dir_entries=$(find "$live_dir_cache/lock" -mindepth 1 -maxdepth 1 -print | wc -l | tr -d '[:space:]')
  [ "$live_dir_entries" = 1 ] \
    || fail "unexpected file linked inside live legacy directory lock ($live_dir_entries entries)"

  # An empty ownerless legacy directory lock (as created by pre-hardening
  # main) cannot be proven dead and must be preserved rather than stolen.
  local ownerless_dir_cache ownerless_dir_rc
  mkdir -p "$dir/ownerless-dir"
  ownerless_dir_cache=$dir/ownerless-dir/fm-git-fixture-template-$(id -u)
  mkdir -p "$ownerless_dir_cache/lock"
  fm_touch_epoch "$(( $(date +%s) - 120 ))" "$ownerless_dir_cache/lock"
  ownerless_dir_rc=0
  fm_git_fixture_lock_try_acquire "$ownerless_dir_cache" || ownerless_dir_rc=$?
  [ "$ownerless_dir_rc" -ne 0 ] \
    || fail "stole an ownerless legacy directory lock that may belong to a live pre-hardening seeder"
  [ -d "$ownerless_dir_cache/lock" ] \
    || fail "ownerless legacy directory lock was removed"

  FM_TEST_TMPDIR=$dir/stale-dir
  unset FM_GIT_FIXTURE_TEMPLATE
  stale_dir_cache=$dir/stale-dir/fm-git-fixture-template-$(id -u)
  mkdir -p "$stale_dir_cache/lock"
  printf '%s:1000.1\n' "$dead_pid" > "$stale_dir_cache/lock/owner"
  fm_touch_epoch "$(( $(date +%s) - 120 ))" "$stale_dir_cache/lock"
  fm_git_init_commit "$dir/stale-dir-fixture" || fail "fixture init after a stale legacy directory lock failed"
  assert_present "$stale_dir_cache/ready" \
    "stale legacy directory lock with a dead owner was not reclaimed"
  [ "$(cat "$dir/stale-dir-fixture/README.md")" = '# fixture' ] \
    || fail "fixture after stale legacy directory lock did not reuse the reclaimed template"

  # A real background subshell holds a backdated lock and dies without
  # releasing it while this parent shell stays alive. Its owner record
  # must name the subshell PID, not $$, so the next caller reclaims it.
  fm_git_fixture_seed_repo() {
    fm_test_real_seed_repo "$1"
  }
  mkdir -p "$dir/deadsub"
  FM_TEST_TMPDIR=$dir/deadsub
  unset FM_GIT_FIXTURE_TEMPLATE
  deadsub_cache=$dir/deadsub/fm-git-fixture-template-$(id -u)
  mkdir -p "$deadsub_cache"
  (
    fm_git_fixture_lock_try_acquire "$deadsub_cache" || exit 99
    cat "$deadsub_cache/lock" > "$dir/deadsub-owner" || exit 99
    fm_touch_epoch "$(( $(date +%s) - 120 ))" "$deadsub_cache/lock"
    : > "$dir/deadsub-ready"
    sleep 30
  ) &
  deadsub_pid=$!
  i=0
  while [ ! -f "$dir/deadsub-ready" ] && [ "$i" -lt 100 ]; do
    sleep 0.05
    i=$((i + 1))
  done
  if [ ! -f "$dir/deadsub-ready" ]; then
    kill "$deadsub_pid" 2>/dev/null || true
    wait "$deadsub_pid" 2>/dev/null || true
    fail "background subshell seeder did not acquire its lock"
  fi
  deadsub_owner=$(cat "$dir/deadsub-owner")
  deadsub_owner=${deadsub_owner%%:*}
  [ "$deadsub_owner" = "$deadsub_pid" ] \
    || fail "background subshell lock recorded pid '$deadsub_owner' instead of subshell pid '$deadsub_pid'"
  [ "$deadsub_owner" != "$$" ] \
    || fail "background subshell recorded the parent shell pid $$ instead of its own pid"
  kill -9 "$deadsub_pid" 2>/dev/null || true
  wait "$deadsub_pid" 2>/dev/null || true
  fm_git_init_commit "$dir/deadsub-fixture" || fail "fixture init after a dead subshell lock failed"
  assert_present "$deadsub_cache/ready" \
    "dead subshell lock was not reclaimed and the template was not published"
  [ "$(cat "$dir/deadsub-fixture/README.md")" = '# fixture' ] \
    || fail "fixture after the dead subshell lock did not reuse the reclaimed template"

  # Competing reclaimers against a stale lock: four concurrent callers
  # race to reclaim the same stale lock. Exactly one wins and holds the
  # live successor lock; the other three fail without removing or
  # overwriting the winner's owner record. All workers use bounded waits
  # and are reaped on exit.
  mkdir -p "$dir/compete"
  FM_TEST_TMPDIR=$dir/compete
  unset FM_GIT_FIXTURE_TEMPLATE
  local comp_cache comp_pids comp_pid comp_winners comp_losers comp_win_tok comp_cur_tok comp_w
  comp_cache=$dir/compete/fm-git-fixture-template-$(id -u)
  mkdir -p "$comp_cache"
  printf '%s:1000.1\n' "$dead_pid" > "$comp_cache/lock"
  fm_touch_epoch "$(( $(date +%s) - 120 ))" "$comp_cache/lock"
  comp_pids=()
  cleanup_comp_workers() {
    local p
    if [ "${#comp_pids[@]}" -gt 0 ]; then
      for p in "${comp_pids[@]}"; do
        kill "$p" 2>/dev/null || true
      done
      for p in "${comp_pids[@]}"; do
        wait "$p" 2>/dev/null || true
      done
    fi
    rm -rf "$dir"
  }
  trap cleanup_comp_workers EXIT
  for comp_w in 1 2 3 4; do
    (
      if fm_git_fixture_lock_try_acquire "$comp_cache"; then
        tok=$(cat "$comp_cache/lock" 2>/dev/null || printf '')
        printf '%s\n' "$tok" > "$dir/comp-win-$comp_w"
        j=0
        while [ ! -f "$dir/comp-release" ] && [ "$j" -lt 200 ]; do
          sleep 0.05
          j=$((j + 1))
        done
        fm_git_fixture_lock_release "$comp_cache" "$tok"
      else
        : > "$dir/comp-lose-$comp_w"
      fi
    ) &
    comp_pids+=("$!")
  done
  i=0
  while [ "$i" -lt 100 ]; do
    comp_winners=$(find "$dir" -maxdepth 1 -name 'comp-win-*' -print | wc -l | tr -d '[:space:]')
    comp_losers=$(find "$dir" -maxdepth 1 -name 'comp-lose-*' -print | wc -l | tr -d '[:space:]')
    [ $((comp_winners + comp_losers)) -eq 4 ] && break
    sleep 0.05
    i=$((i + 1))
  done
  [ "$comp_winners" = 1 ] \
    || fail "expected exactly 1 winning reclaimer among 4 competitors, got '$comp_winners' (losers='$comp_losers')"
  [ "$comp_losers" = 3 ] \
    || fail "expected exactly 3 losing reclaimers among 4 competitors, got '$comp_losers'"
  assert_present "$comp_cache/lock" \
    "competing reclaimer deleted the live successor's lock"
  comp_win_tok=$(cat "$dir"/comp-win-*)
  comp_cur_tok=$(cat "$comp_cache/lock")
  [ "$comp_cur_tok" = "$comp_win_tok" ] \
    || fail "competing reclaimer altered live successor owner '$comp_win_tok' to '$comp_cur_tok'"
  : > "$dir/comp-release"
  for comp_pid in "${comp_pids[@]}"; do
    wait "$comp_pid" || fail "competing reclaimer worker $comp_pid exited non-zero"
  done
  comp_pids=()
  assert_absent "$comp_cache/lock" "winning reclaimer left lock behind after release"

  # Recovery after a reclaimer is killed mid-reclamation while holding
  # .lock.gate: the kernel releases the flock on process death, so the
  # next caller still reclaims the stale lock and publishes the template.
  mkdir -p "$dir/killed-gate"
  FM_TEST_TMPDIR=$dir/killed-gate
  unset FM_GIT_FIXTURE_TEMPLATE
  local rec_cache rec_pid
  rec_cache=$dir/killed-gate/fm-git-fixture-template-$(id -u)
  mkdir -p "$rec_cache"
  printf '%s:1000.1\n' "$dead_pid" > "$rec_cache/lock"
  fm_touch_epoch "$(( $(date +%s) - 120 ))" "$rec_cache/lock"
  python3 - "$rec_cache/.lock.gate" "$dir/gate-held" <<'PY' &
import fcntl, os, sys, time
gate, marker = sys.argv[1], sys.argv[2]
fd = os.open(gate, os.O_CREAT | os.O_RDWR, 0o600)
fcntl.flock(fd, fcntl.LOCK_EX)
open(marker, "w").close()
time.sleep(30)
PY
  rec_pid=$!
  comp_pids+=("$rec_pid")
  i=0
  while [ ! -f "$dir/gate-held" ] && [ "$i" -lt 100 ]; do
    sleep 0.05
    i=$((i + 1))
  done
  [ -f "$dir/gate-held" ] || fail "gate holder did not acquire .lock.gate"
  kill -9 "$rec_pid" 2>/dev/null || true
  wait "$rec_pid" 2>/dev/null || true
  comp_pids=()
  fm_git_init_commit "$dir/after-killed-gate" || fail "fixture init after killed gate holder failed"
  assert_present "$rec_cache/ready" \
    "killed gate holder left a permanent reclamation gate"
  [ "$(cat "$dir/after-killed-gate/README.md")" = '# fixture' ] \
    || fail "fixture after killed gate holder did not reuse the published template"
  # An oversized numeric owner PID (>32-bit / OverflowError in os.kill)
  # must be treated as malformed and reclaimed cleanly.
  local overflow_cache
  mkdir -p "$dir/overflow-owner"
  FM_TEST_TMPDIR=$dir/overflow-owner
  unset FM_GIT_FIXTURE_TEMPLATE
  overflow_cache=$dir/overflow-owner/fm-git-fixture-template-$(id -u)
  mkdir -p "$overflow_cache"
  printf '999999999999999999999:1\n' > "$overflow_cache/lock"
  fm_touch_epoch "$(( $(date +%s) - 120 ))" "$overflow_cache/lock"
  fm_git_init_commit "$dir/overflow-fixture" || fail "fixture init after oversized owner PID failed"
  assert_present "$overflow_cache/ready" \
    "stale lock with oversized numeric owner PID was not reclaimed"
  [ "$(cat "$dir/overflow-fixture/README.md")" = '# fixture' ] \
    || fail "fixture after oversized owner PID did not reuse the reclaimed template"

  # A symlinked .lock.gate must fail permanently and fast without spinning.
  local symgate_cache symgate_start symgate_end
  mkdir -p "$dir/symgate"
  FM_TEST_TMPDIR=$dir/symgate
  unset FM_GIT_FIXTURE_TEMPLATE
  symgate_cache=$dir/symgate/fm-git-fixture-template-$(id -u)
  mkdir -p "$symgate_cache"
  : > "$dir/symgate-target"
  ln -s "$dir/symgate-target" "$symgate_cache/.lock.gate"
  symgate_start=$(date +%s)
  fm_git_init_commit "$dir/symgate-fixture" || fail "fixture init with symlinked .lock.gate failed"
  symgate_end=$(date +%s)
  [ "$(cat "$dir/symgate-fixture/README.md")" = '# symgate-fixture' ] \
    || fail "symlinked .lock.gate did not fall back to direct init"
  [ $((symgate_end - symgate_start)) -lt 5 ] \
    || fail "symlinked .lock.gate stalled for $((symgate_end - symgate_start))s"

  pass "fixture template never steals a live-owned lock and reclaims a dead-owned stale lock"
)

# A staging copy that is poisoned mid-copy must be revalidated, rejected,
# and replaced by a direct init, and a directory recreated between rmdir
# and mv must never receive a nested staging directory.
test_fixture_template_atomic_copy_and_no_nested_staging() (
  local dir cache leftover nested_leftover readme_blob ext_before ext_after
  local FM_TEST_RACE_TARGET FM_TEST_RACE_MARKER FM_TEST_EVIL_HOOKS
  local FM_TEST_EXT_COMMONDIR FM_TEST_COMMONDIR_MARKER
  dir=$(mktemp -d /tmp/fm-fixture-atomic.XXXXXX) || fail "could not create a private fixture cache dir"
  trap 'rm -rf "$dir"' EXIT
  FM_TEST_TMPDIR=$dir
  unset FM_GIT_FIXTURE_TEMPLATE
  cache=$dir/fm-git-fixture-template-$(id -u)
  fm_git_init_commit "$dir/warm" || fail "warm-up fixture init failed"
  assert_present "$cache/ready" "warm-up fixture init did not publish the template cache"

  # (a) Simulate a torn copy: the copied staging gains a stray file and a
  # poisoned hooks path after fm_git_fixture_copy returns.
  FM_TEST_EVIL_HOOKS="$dir/evil-hooks"
  fm_git_fixture_copy() {
    cp -a "$1/." "$2/" || return 1
    printf 'stray\n' > "$2/stray.txt" || return 1
    git -C "$2" config core.hooksPath "$FM_TEST_EVIL_HOOKS" || return 1
  }
  fm_git_init_commit "$dir/torn" || fail "fixture init with a poisoned staging copy failed"
  assert_absent "$dir/torn/stray.txt" \
    "poisoned staging copy was published instead of falling back to a direct init"
  [ "$(cat "$dir/torn/README.md")" = '# torn' ] \
    || fail "poisoned staging copy did not fall back to a direct init, README was '$(cat "$dir/torn/README.md")'"
  [ -d "$dir/torn/.git" ] || fail "direct fallback after a poisoned copy has no .git"
  git -C "$dir/torn" rev-parse HEAD >/dev/null \
    || fail "direct fallback after a poisoned copy has no HEAD"
  leftover=$(find "$dir" -maxdepth 1 -name '.fm-git-fixture.*' -print)
  [ -z "$leftover" ] || fail "poisoned staging copy left a staging directory behind: $leftover"

  # (a2) Simulate a torn copy missing the committed README blob object:
  # status/ls-tree/hash-object alone would not read the loose blob, so
  # validation must read HEAD:README.md and reject the torn copy.
  readme_blob=$(git -C "$cache/repo" rev-parse HEAD:README.md) \
    || fail "could not resolve template README blob id"
  fm_git_fixture_copy() {
    cp -a "$1/." "$2/" || return 1
    rm -f "$2/.git/objects/${readme_blob:0:2}/${readme_blob:2}" || return 1
  }
  fm_git_init_commit "$dir/torn-missing-blob" || fail "fixture init with missing README blob failed"
  [ "$(cat "$dir/torn-missing-blob/README.md")" = '# torn-missing-blob' ] \
    || fail "torn staging copy missing README blob was published instead of falling back to direct init"
  [ "$(git -C "$dir/torn-missing-blob" show HEAD:README.md)" = '# torn-missing-blob' ] \
    || fail "fallback fixture after missing README blob cannot read HEAD:README.md"

  # (a3) Simulate a staged copy poisoned with .git/commondir pointing at
  # an external copy while a caller identity rewrite is requested: the
  # staged copy must be rejected before identity rewrite can update the
  # external repository's refs/heads/main. Use a distinct variable name
  # so the callee's `local dir` cannot shadow the external target path.
  cp -a "$cache/repo" "$dir/ext-target" || fail "could not clone external target repo"
  FM_TEST_EXT_COMMONDIR="$dir/ext-target/.git"
  FM_TEST_COMMONDIR_MARKER="$dir/commondir-injected"
  ext_before=$(git -C "$dir/ext-target" rev-parse refs/heads/main) \
    || fail "could not read external target main ref"
  fm_git_fixture_copy() {
    cp -a "$1/." "$2/" || return 1
    [ -d "$FM_TEST_EXT_COMMONDIR" ] || return 1
    printf '%s\n' "$FM_TEST_EXT_COMMONDIR" > "$2/.git/commondir" || return 1
    printf '%s\n' "$FM_TEST_EXT_COMMONDIR" > "$FM_TEST_COMMONDIR_MARKER" || return 1
  }
  GIT_AUTHOR_NAME=other GIT_AUTHOR_EMAIL=other@example.invalid \
    GIT_COMMITTER_NAME=other GIT_COMMITTER_EMAIL=other@example.invalid \
    fm_git_init_commit "$dir/staged-commondir" \
    || fail "fixture init with staged commondir failed"
  assert_present "$FM_TEST_COMMONDIR_MARKER" \
    "staged commondir injection did not run"
  [ "$(cat "$FM_TEST_COMMONDIR_MARKER")" = "$FM_TEST_EXT_COMMONDIR" ] \
    || fail "staged commondir pointed at '$(cat "$FM_TEST_COMMONDIR_MARKER")' instead of '$FM_TEST_EXT_COMMONDIR'"
  ext_after=$(git -C "$dir/ext-target" rev-parse refs/heads/main) \
    || fail "could not re-read external target main ref"
  [ "$ext_after" = "$ext_before" ] \
    || fail "staged .git/commondir redirected identity rewrite into external repo ($ext_before -> $ext_after)"
  assert_absent "$dir/staged-commondir/.git/commondir" \
    "staged .git/commondir was published instead of falling back to direct init"
  [ "$(cat "$dir/staged-commondir/README.md")" = '# staged-commondir' ] \
    || fail "staged .git/commondir did not fall back to direct init"

  # (b1) rmdir/mv nesting race regression (fails on main): if an
  # implementation removes the empty destination and then moves staging
  # into place, a concurrent actor recreating the destination between
  # rmdir and mv nests staging inside the destination. Atomic os.replace
  # replaces the empty destination directly without calling rmdir, so
  # staging is never nested.
  fm_git_fixture_copy() {
    cp -a "$1/." "$2/"
  }
  FM_TEST_RACE_TARGET="$dir/nested-rmdir-race"
  rmdir() {
    if [ "${1:-}" = "$FM_TEST_RACE_TARGET" ]; then
      command rmdir "$1" || return 1
      mkdir -p "$1" || return 1
      return 0
    fi
    command rmdir "$@"
  }
  fm_git_init_commit "$FM_TEST_RACE_TARGET" || fail "fixture init across an rmdir/mv race failed"
  unset -f rmdir
  nested_leftover=$(find "$FM_TEST_RACE_TARGET" -maxdepth 1 -name '.fm-git-fixture.*' -print)
  [ -z "$nested_leftover" ] \
    || fail "staging directory was nested inside the destination across rmdir/mv race: $nested_leftover"
  leftover=$(find "$dir" -maxdepth 1 -name '.fm-git-fixture.*' -print)
  [ -z "$leftover" ] \
    || fail "rmdir/mv race left staging directory behind: $leftover"
  [ -d "$FM_TEST_RACE_TARGET/.git" ] \
    || fail "destination has no .git at its top level after rmdir/mv race test"
  git -C "$FM_TEST_RACE_TARGET" rev-parse HEAD >/dev/null \
    || fail "destination has no HEAD after rmdir/mv race test"

  # (b2) Concurrent destination population race: after fm_git_init_commit
  # observes an empty destination, a concurrent actor writes a file into
  # it before publish runs. Atomic rename(2) (os.replace) must refuse
  # without nesting staging inside the destination, leave the concurrent
  # file intact, clean up staging, and fall back to direct init.
  FM_TEST_RACE_TARGET="$dir/nested"
  FM_TEST_RACE_MARKER="$dir/race-injected"
  fm_git_fixture_copy() {
    cp -a "$1/." "$2/" || return 1
    printf 'concurrent\n' > "$FM_TEST_RACE_TARGET/concurrent.txt" || return 1
    : > "$FM_TEST_RACE_MARKER" || return 1
  }
  fm_git_init_commit "$FM_TEST_RACE_TARGET" || fail "fixture init across a concurrent destination race failed"
  [ -f "$FM_TEST_RACE_MARKER" ] \
    || fail "concurrent destination race was not injected"
  assert_present "$FM_TEST_RACE_TARGET/concurrent.txt" \
    "atomic publish clobbered a concurrently written file in the destination"
  nested_leftover=$(find "$FM_TEST_RACE_TARGET" -maxdepth 1 -name '.fm-git-fixture.*' -print)
  [ -z "$nested_leftover" ] \
    || fail "staging directory was nested inside the concurrently populated destination: $nested_leftover"
  leftover=$(find "$dir" -maxdepth 1 -name '.fm-git-fixture.*' -print)
  [ -z "$leftover" ] \
    || fail "failed atomic publish left staging directory behind: $leftover"
  [ -d "$FM_TEST_RACE_TARGET/.git" ] \
    || fail "destination has no .git at its top level after concurrent race fallback"
  git -C "$FM_TEST_RACE_TARGET" rev-parse HEAD >/dev/null \
    || fail "destination has no HEAD after concurrent race fallback"
  [ "$(cat "$FM_TEST_RACE_TARGET/README.md")" = '# nested' ] \
    || fail "concurrently populated destination did not fall back to direct init, README was '$(cat "$FM_TEST_RACE_TARGET/README.md")'"

  # (c) Normal atomic publish (os.replace) into an existing empty
  # destination succeeds cleanly with no nested staging directory.
  fm_git_fixture_copy() {
    cp -a "$1/." "$2/"
  }
  fm_git_init_commit "$dir/nested-mvt" || fail "fixture init through the normal atomic publish path failed"
  nested_leftover=$(find "$dir/nested-mvt" -maxdepth 1 -name '.fm-git-fixture.*' -print)
  [ -z "$nested_leftover" ] \
    || fail "staging directory was nested inside the normally published destination: $nested_leftover"
  [ -d "$dir/nested-mvt/.git" ] \
    || fail "normally published destination has no .git at its top level"
  git -C "$dir/nested-mvt" rev-parse HEAD >/dev/null \
    || fail "normally published destination has no HEAD"
  [ "$(cat "$dir/nested-mvt/README.md")" = '# fixture' ] \
    || fail "normally published destination did not reuse the template README"
  pass "fixture template revalidates staging copies and never nests staging on publish races"
)

# GIT_NAMESPACE must bypass the template cache, because git resolves every
# ref under refs/namespaces/<ns>/ in that mode. Local git init/commit still
# write refs/heads/main; the namespace is applied by transport, so only the
# bypass and HEAD resolution are observable here.
test_fixture_template_bypasses_git_namespace() (
  local dir cache warm_sha ns_head ns_refs
  dir=$(mktemp -d /tmp/fm-fixture-namespace.XXXXXX) || fail "could not create a private fixture cache dir"
  trap 'rm -rf "$dir"' EXIT
  FM_TEST_TMPDIR=$dir
  unset FM_GIT_FIXTURE_TEMPLATE
  cache=$dir/fm-git-fixture-template-$(id -u)

  GIT_NAMESPACE=ns1 fm_git_init_commit "$dir/cold-namespace" \
    || fail "cold fixture init with GIT_NAMESPACE failed"
  [ "$(cat "$dir/cold-namespace/README.md")" = '# cold-namespace' ] \
    || fail "cold GIT_NAMESPACE fixture did not use a direct init, README was '$(cat "$dir/cold-namespace/README.md")'"
  assert_absent "$cache/ready" "cold GIT_NAMESPACE fixture init seeded the template cache"

  fm_git_init_commit "$dir/warm" || fail "warm-up fixture init failed"
  assert_present "$cache/ready" "warm-up fixture init did not publish the template cache"
  warm_sha=$(git -C "$dir/warm" rev-parse HEAD) \
    || fail "could not resolve warm fixture HEAD"

  GIT_NAMESPACE=ns1 fm_git_init_commit "$dir/warm-namespace" \
    || fail "warm fixture init with GIT_NAMESPACE failed"
  [ "$(cat "$dir/warm-namespace/README.md")" = '# warm-namespace' ] \
    || fail "GIT_NAMESPACE fixture did not fall back to a direct init, README was '$(cat "$dir/warm-namespace/README.md")'"
  ns_head=$(GIT_NAMESPACE=ns1 git -C "$dir/warm-namespace" rev-parse HEAD) \
    || fail "GIT_NAMESPACE=ns1 cannot resolve HEAD in a fixture copied from the warm cache"
  [ -n "$ns_head" ] || fail "GIT_NAMESPACE=ns1 resolved an empty HEAD"
  [ "$ns_head" != "$warm_sha" ] \
    || fail "GIT_NAMESPACE fixture reused the warm template HEAD $warm_sha"
  ns_refs=$(GIT_NAMESPACE=ns1 git -C "$dir/warm-namespace" show-ref) \
    || fail "GIT_NAMESPACE=ns1 cannot list refs in the namespace fixture"
  case "$ns_refs" in
    *'refs/heads/main'*) ;;
    *) fail "GIT_NAMESPACE=ns1 show-ref should contain refs/heads/main, got '$ns_refs'" ;;
  esac

  fm_git_init_commit "$dir/after" || fail "post-namespace normal fixture init failed"
  [ "$(cat "$dir/after/README.md")" = '# fixture' ] \
    || fail "post-namespace normal fixture did not reuse the clean template"
  [ "$(git -C "$dir/after" rev-parse HEAD)" = "$warm_sha" ] \
    || fail "post-namespace normal fixture did not reuse the warm cache HEAD"
  pass "fixture template bypasses cache for GIT_NAMESPACE"
)

# A symlinked or non-writable UID-scoped cache base must be refused and fall
# back directly without following the symlink or spinning on lock creation.
test_fixture_template_rejects_unsafe_cache_base_fast() (
  local dir cache start end
  dir=$(mktemp -d /tmp/fm-fixture-unsafe-base.XXXXXX) || fail "could not create a private fixture cache dir"
  trap 'chmod -R u+rwx "$dir" 2>/dev/null || true; rm -rf "$dir"' EXIT
  FM_TEST_TMPDIR=$dir
  unset FM_GIT_FIXTURE_TEMPLATE
  cache=$dir/fm-git-fixture-template-$(id -u)

  mkdir -p "$dir/target"
  ln -s "$dir/target" "$cache"
  start=$(date +%s)
  fm_git_init_commit "$dir/via-symlink" || fail "fixture init failed when cache base was a symlink"
  end=$(date +%s)
  [ "$(cat "$dir/via-symlink/README.md")" = '# via-symlink' ] \
    || fail "symlinked cache base was used instead of falling back to direct init"
  assert_absent "$dir/target/ready" "symlinked cache base was populated"
  [ $((end - start)) -lt 5 ] || fail "symlinked cache base stalled for $((end - start))s"

  rm -f "$cache"
  if [ "$(id -u)" -ne 0 ]; then
    mkdir -p "$cache"
    chmod 0500 "$cache"
    start=$(date +%s)
    fm_git_init_commit "$dir/via-ro" || fail "fixture init failed when cache base was non-writable"
    end=$(date +%s)
    chmod 0700 "$cache"
    [ "$(cat "$dir/via-ro/README.md")" = '# via-ro' ] \
      || fail "non-writable cache base did not fall back to direct init"
    assert_absent "$cache/ready" "non-writable cache base somehow published a template"
    [ $((end - start)) -lt 5 ] || fail "non-writable cache base spun for $((end - start))s"
  fi
  pass "fixture template refuses symlinked or non-writable cache bases without spinning"
)

# The descent walk is bounded to eight levels and only reads the process table.
# The chain is this test's own processes; they must still be alive after the walk.
test_descent_path_is_bounded_and_does_not_reap() (
  local dir pids rootpid i lines out depth8 depth9 leaf alive
  local short_pids short_root short_out eligible
  dir="$TMP_ROOT/descent-bound"
  mkdir -p "$dir"
  pids="$dir/pids"
  cat > "$dir/chain.sh" <<'SH'
#!/usr/bin/env bash
echo $$ >> "$PIDS"
if [ "${1:-0}" -gt 0 ]; then
  bash "$0" $(( $1 - 1 )) &
  wait
else
  exec sleep 30
fi
SH
  PIDS=$pids bash "$dir/chain.sh" 9 &
  rootpid=$!
  i=0
  lines=0
  while [ "$lines" -lt 10 ] && [ "$i" -lt 100 ]; do
    sleep 0.05
    lines=$(wc -l < "$pids" 2>/dev/null || printf 0)
    lines=${lines//[[:space:]]/}
    i=$((i + 1))
  done
  [ "$lines" -ge 10 ] || { kill "$rootpid" 2>/dev/null || true; fail "descent chain did not reach ten processes"; }
  depth8=$(sed -n '9p' "$pids")
  depth9=$(sed -n '10p' "$pids")
  out=$(SCRIPT_DIR="$ROOT/bin" FM_HARNESS_LIB_ONLY=1 bash -c '. "$1"; process_descent_path "$2"' _ \
    "$ROOT/bin/fm-harness.sh" "$rootpid")
  alive=0
  while IFS= read -r leaf; do
    [ -n "$leaf" ] || continue
    kill -0 "$leaf" 2>/dev/null || { alive=1; break; }
  done < "$pids"
  while IFS= read -r leaf; do
    [ -n "$leaf" ] || continue
    kill "$leaf" 2>/dev/null || true
  done < "$pids"
  kill "$rootpid" 2>/dev/null || true
  wait "$rootpid" 2>/dev/null || true
  [ "$alive" = 0 ] || fail "descent walk reaped a process in its own chain"
  [ "$(printf '%s\n' "$out" | head -n 1)" = "$depth8" ] \
    || fail "deepest selected pid was not the eighth level, got '$(printf '%s\n' "$out" | head -n 1)'"
  [ "$(printf '%s\n' "$out" | tail -n 1)" = "$rootpid" ] \
    || fail "descent path did not end at the root"
  if printf '%s\n' "$out" | grep -qx "$depth9"; then
    fail "descent walk included the ninth level"
  fi

  short_pids="$dir/short-pids"
  : > "$short_pids"
  PIDS=$short_pids bash "$dir/chain.sh" 4 &
  short_root=$!
  i=0
  lines=0
  while [ "$lines" -lt 5 ] && [ "$i" -lt 100 ]; do
    sleep 0.05
    lines=$(wc -l < "$short_pids" 2>/dev/null || printf 0)
    lines=${lines//[[:space:]]/}
    i=$((i + 1))
  done
  eligible=$(sed -n '3p' "$short_pids")
  [ "$lines" -ge 5 ] && [ -n "$eligible" ] \
    || { kill "$short_root" 2>/dev/null || true; fail "eligible-leaf chain did not start"; }
  short_out=$(SCRIPT_DIR="$ROOT/bin" FM_HARNESS_LIB_ONLY=1 bash -c '. "$1"; process_descent_path "$2" "$3"' _ \
    "$ROOT/bin/fm-harness.sh" "$short_root" "$eligible")
  alive=0
  while IFS= read -r leaf; do
    [ -n "$leaf" ] || continue
    kill -0 "$leaf" 2>/dev/null || { alive=1; break; }
  done < "$short_pids"
  while IFS= read -r leaf; do
    [ -n "$leaf" ] || continue
    kill "$leaf" 2>/dev/null || true
  done < "$short_pids"
  kill "$short_root" 2>/dev/null || true
  wait "$short_root" 2>/dev/null || true
  [ "$alive" = 0 ] || fail "eligible descent walk reaped a process"
  [ "$(printf '%s\n' "$short_out" | head -n 1)" = "$eligible" ] \
    || fail "eligible-leaf filter did not keep the requested pid, got '$(printf '%s\n' "$short_out" | head -n 1)'"
  if printf '%s\n' "$short_out" | grep -qx "$(sed -n '5p' "$short_pids")"; then
    fail "eligible-leaf filter followed a deeper ineligible descendant"
  fi
  pass "descent walk stays inside eight levels, honors eligible leaves, and does not reap"
)

test_git_config_isolation || fail "Git fixture config isolation"
test_inherited_git_location_isolation || fail "Git fixture location isolation"
test_fixture_template_cache_isolates_mutations || fail "fixture template cache isolation"
test_fixture_template_identity_stays_canonical || fail "fixture template identity"
test_fixture_template_respects_caller_git_overrides || fail "fixture template Git config overrides"
test_fixture_template_bypasses_git_init_env_overrides || fail "fixture template Git init env overrides"
test_fixture_template_rejects_poisoned_config_head_tree_and_symlinks || fail "fixture template poisoned cache rejection"
test_fixture_template_stale_lock_checks_ownership || fail "fixture template stale lock ownership"
test_fixture_template_atomic_copy_and_no_nested_staging || fail "fixture template atomic copy"
test_fixture_template_bypasses_git_namespace || fail "fixture template Git namespace bypass"
test_fixture_template_rejects_unsafe_cache_base_fast || fail "fixture template unsafe cache base"
test_descent_path_is_bounded_and_does_not_reap || fail "bounded descent walk"
test_agent_standin_survives_a_multicall_sleep || fail "agent stand-in multicall case"
test_touch_epoch_preserves_repeated_dst_hour
test_no_mistakes_version_constant
test_no_mistakes_init_doctor_markers
test_fake_gh_and_gh_axi
test_spawn_tmux_and_fakebin
test_send_stubs_and_ssh
test_spawn_home_layout
