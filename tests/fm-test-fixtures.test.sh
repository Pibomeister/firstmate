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
