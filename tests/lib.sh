#!/usr/bin/env bash
# tests/lib.sh - shared primitives for firstmate behavior tests.
#
# Source this from a test file:
#   # shellcheck source=tests/lib.sh
#   . "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
#
# It provides the boilerplate every test file used to re-roll: ok/not-ok
# reporters, TAP plan and completion (fm_test_run), a self-cleaning temp root,
# fakebin/PATH-shim helpers, deterministic git identity and fixture builders,
# state/<id>.meta writers, and the common string/exit-code/file assertions. Shared fake-toolchain and spawn-world
# builders live in tests/fixtures.sh; wake-queue mocks in wake-helpers.sh;
# secondmate-lifecycle mocks in secondmate-helpers.sh; supervision-host
# fixtures in supervision-host-helpers.sh. Suite-specific fakes
# that encode a single test's terminal or lifecycle assumptions still belong
# with the tests that own them.
#
# ROOT is exported as the firstmate repo root (this file lives in tests/), so a
# sourcing test can use "$ROOT/bin/..." without recomputing it.

# Idempotent guard: behavior-area helper files (secondmate-helpers.sh,
# wake-helpers.sh, fixtures.sh) source this library for ROOT/fail/pass, and the
# test that includes them may also source it directly. Re-sourcing must not wipe
# the registered-cleanup array or reset state.
if [ -n "${FM_TEST_LIB_SOURCED:-}" ]; then
  return 0
fi
FM_TEST_LIB_SOURCED=1

# Pin the fixture umask. Firstmate's state-root and process-event contracts
# refuse group- or world-writable state directories, and a permissive ambient
# umask (e.g. 0002) makes every `mkdir state` fixture fail that contract before
# the behavior under test can even run. 022 is the conventional default this
# suite's fixtures were written against.
umask 022

# Fixture Git isolation for every suite that reaches this library; the helper's
# header owns the invariant and the layers it deliberately leaves in force.
# shellcheck source=tests/git-config-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/git-config-helpers.sh"

# Exempt firstmate's own test suite from the gate-lifecycle refusal
# (bin/fm-gate-refuse-lib.sh). The no-mistakes gate runs this suite FROM a gate
# worktree - the exact environment that guard refuses - so without this every
# test that drives the real fm-spawn/fm-send/fm-teardown would be refused during
# firstmate's own validation. A confused gate agent never sources this helper, so
# the boundary against the real hazard is unaffected. tests/fm-gate-refuse.test.sh
# strips this to verify real refusal.
export FM_GATE_REFUSE_BYPASS=1

# Arms the test-only seams bin/ scripts expose (e.g. fm-afk-launch.sh's
# FM_TEST_HARNESS harness pin). Normal primary launches do not arm it, so a
# leaked harness pin alone stays inert outside a suite.
export FM_TEST_SEAM=1

# Keep suites off the host-wide cache (bin/fm-nm-run-lib.sh), so a run never
# shares or overwrites a real fleet's host copy. A case that covers sharing
# unsets FM_HOST_CACHE and points XDG_STATE_HOME at its own directory.
export FM_HOST_CACHE=off

# A real watcher publishes the heartbeat ledger detached on each poll, and that
# run reads the same fake endpoints the watcher suites count. Keep those counts
# to the watcher's own reads. tests/fm-heartbeat.test.sh unsets this to cover
# the real publisher.
export FM_HEARTBEAT_BIN=true

# Keep bin/fm-disk-alarm.sh off the host's real volume, so a launch in a test
# does not depend on free space on the machine running the suite. A path that
# is not a directory reads as absent. A case that verifies a level sets its own.
export FM_DISK_ALARM_VOLUME=/nonexistent/fm-test-disk-alarm-volume

# Keep the launch quota floor (bin/fm-quota-floor-lib.sh) off the host's real
# quota-axi, so a launch in a test never depends on the accounts of the machine
# running the suite. An absent command reads as quota-axi not installed. A case
# that verifies the floor points this at its own fake.
export FM_QUOTA_FLOOR_BIN=/nonexistent/fm-test-quota-axi

# Keep the watcher's heartbeat off the developer's real ak learn health record.
# tests/fm-watch-ak-learn.test.sh names its own fixture directory.
export FM_AK_LEARN_DIR=

# Clear the task-worker marker bin/fm-spawn.sh exports into ship and scout
# panes. This suite builds git-init fixture repositories whose primary checkout
# it runs a copied bin/fm-test-run.sh in, and that runner refuses the primary
# under the marker. A case that verifies the refusal sets FM_TASK_ID itself.
unset FM_TASK_ID

# Clear the operational home a Firstmate session exports into every pane it
# launches. bin/ scripts resolve FM_HOME ahead of the FM_ROOT_OVERRIDE a fixture
# names, so an inherited value points a script at the operator's real config
# and state instead of the fixture's (bin/fm-guard.sh read the real home's
# config/x-mode.env this way). A case that needs a home sets FM_HOME itself.
unset FM_HOME

# Clear the tasks-axi env overrides. An operator shell exports TASKS_AXI_FILE
# (and may export TASKS_AXI_BACKEND) at its real home's backlog, and tasks-axi
# resolves that env AHEAD of the .tasks.toml a fixture copies, so a suite that
# seeds a temp home with bare `tasks-axi` would silently write the operator's
# live backlog instead - tests/fm-public-followup.test.sh did exactly that. Every
# fixture addresses its own data/backlog.md through its copied .tasks.toml, an
# explicit --file, or bin/fm-tasks-axi.sh; a case that verifies the wrapper
# against an ambient override sets TASKS_AXI_FILE itself.
unset TASKS_AXI_FILE TASKS_AXI_BACKEND

# Clear the Rex block identity an operator's terminal exports. Run directly
# inside a Rex block, the suite would otherwise auto-detect the rex backend
# (bin/fm-backend.sh's fm_backend_detect) and place fixture tasks into the
# operator's live Rex session. REX_BIN_DIR stays so the real-server smoke test
# can find the CLI; a case that verifies detection sets these itself.
unset REX_SESSION REX_BLOCK

# Clear the Orca terminal identity for the same reason: run inside an Orca
# terminal, away-mode supervisor discovery (bin/fm-supervisor-target-lib.sh)
# would otherwise resolve the operator's live terminal. A case that verifies
# that discovery sets it itself.
unset ORCA_TERMINAL_HANDLE

# Scrub ambient harness and terminal-session variables inherited from an
# operator's live agent or multiplexer session (matching the hermetic boundary
# in tools/eval/measure_wake_drain.py and bin/fm-env-scrub.sh). Without this,
# running a test directly from a live agent or multiplexer session leaks the
# operator's harness identity, session IDs, and terminal handles into fixtures
# (docs/learnings/overnight-learnings.md).
#
# Intentionally preserved:
#   - TMUX_TMPDIR: fm_tmux_isolation_gate inspects it to protect live servers.
#   - REX_BIN_DIR: real-server Rex smoke tests locate the CLI through it.
#   - HERDR_LAB_HELPER and HERDR_TEST_*: test-harness controls for Herdr suites.
#   - PI_CODEX_NATIVE_PACKAGE: operator package-path override for native Pi tests.
#   - FM_TEST_*, FM_LIVE, FM_*_LIVE*, FM_*_E2E, FM_*_OVERRIDE, FM_ORCA_*,
#     FM_BASH_COMPAT_*, and other test/runtime control variables.
# Set FM_TEST_KEEP_AMBIENT_ENV=1 to opt out when explicitly testing ambient
# inheritance.
fm_test_scrub_ambient_env() {
  local name
  while IFS= read -r name; do
    case "$name" in
      TMUX_TMPDIR | REX_BIN_DIR | HERDR_LAB_HELPER | HERDR_TEST_* | PI_CODEX_NATIVE_PACKAGE) continue ;;
      CLAUDE* | CODEX* | PI_* | HERDR_* | TMUX* | CMUX* | ZELLIJ* | PASEO_* | T3CODE_* | ORCA_* | REX_* | \
        TERM_PROGRAM | \
        CURSOR_AGENT | CURSOR_INVOKED_AS | GEMINI_CLI | GROK_AGENT | ATLASSIAN_AGENT_TYPE | ROVODEV_CLI | \
        FM_TASK_INBOX | FM_PUBLIC_FOLLOWUP_PRIMARY_HOME | \
        FM_SESSION_* | FM_LEASE_HOLDER_SESSION | \
        FM_SUPERVISOR_TARGET | FM_SUPERVISOR_BACKEND | FM_PI_HARNESS | \
        AK_LIFECYCLE_POLICY | AK_LIFECYCLE_SUPERVISOR | AK_LIFECYCLE_SUPERVISOR_DECLARATION)
        unset -v -- "$name" 2>/dev/null || true
        ;;
    esac
  done < <(compgen -e)
}
if [ "${FM_TEST_KEEP_AMBIENT_ENV:-0}" != 1 ]; then
  fm_test_scrub_ambient_env
fi

# Write the tracked default backlog configuration into a fixture home. Never copy
# "$ROOT/.tasks.toml": an operator's primary checkout keeps a gitignored override
# there (for example a beads backend at its live backlog), so a copy points the
# fixture at the operator's queue and produces false failures. This mirrors the
# tracked .tasks.toml defaults.
fm_test_tasks_toml() {  # <destination-file>
  cat > "$1" <<'TOML'
backend = "markdown"

[markdown]
path = "data/backlog.md"
archive = "data/done-archive.md"
done_keep = 10
TOML
}

# Resolve the repo root from this library's own location. Consumed by sourcing
# test files, not by this library, so it reads as "unused" here.
# shellcheck disable=SC2034
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# --- reporters --------------------------------------------------------------

fail() {
  printf 'not ok - %s\n' "$1" >&2
  exit 1
}

pass() {
  printf 'ok - %s\n' "$1"
}

# fm_test_run <test-function>...
# Print a TAP plan 1..N derived from the function names (N is $#), run each
# function (each must emit exactly one `ok - ` line via pass), then print
# FM_TEST_COMPLETE. Adding a test is adding a name to this call; N is not a
# separately maintained numeral. The names given are the names run.
# bin/fm-test-tap-verify.sh is the completeness checker the stock macOS Bash
# job uses against that plan and marker when that job is restored.
fm_test_run() {
  local name kind
  [ "$#" -gt 0 ] || fail "fm_test_run: no tests registered"
  printf '1..%s\n' "$#"
  while [ "$#" -gt 0 ]; do
    name=$1
    shift
    kind=$(type -t "$name" 2>/dev/null || true)
    [ "$kind" = function ] || fail "fm_test_run: $name is not a function"
    "$name"
  done
  printf 'FM_TEST_COMPLETE\n'
}

# Harness argument assertions reuse the emitted prefix rather than duplicating
# its per-spawn env-file path. The dispatch suite executes it separately to prove
# credential preservation, hooks-path selection and invalid-count refusal.
# The launch after its home/task environment scrub prefix, when it has one.
fm_test_launch_without_env_scrub() {  # <launch>
  local launch=$1 end=' || return 1 2>/dev/null || exit 1; '
  case "$launch" in
    *"/bin/fm-env-scrub.sh' "*'unset-file '*"$end"*) launch=${launch#*"$end"} ;;
  esac
  printf '%s' "$launch"
}

# The launch with its OSC 7501 arm/disarm frame (bin/fm-spawn.sh) removed:
# the arm line's exports stay, the agent command line stays, the disarm goes.
# The agent-exit snippet writer shares that arm line and goes with it.
fm_test_launch_unframe() {  # <launch>
  local launch=$1 nl=$'\n' head body last
  [ -n "$launch" ] || return 0
  case "$launch" in
    *fm-osc7501.sh*' arm --task '*" || true$nl"*"$nl"*fm-osc7501.sh*' disarm --state '*' || true'*) ;;
    *) fail "launch has no OSC 7501 arm/disarm frame: $launch" ;;
  esac
  head=${launch%%"$nl"*}
  body=${launch#*"$nl"}
  last=${body##*"$nl"}
  body=${body%"$nl"*}
  head=${head%; *fm-osc7501.sh*}
  head=${head%; *fm-agent-exit-snippet.sh*}
  printf '%s; %s%s' "$head" "$body" "${last##*' || true'}"
}

fm_test_launch_git_prefix() {  # <launch>
  local launch helper tail end=' || return 1 2>/dev/null || exit 1; '
  launch=$(fm_test_launch_without_env_scrub "$1")
  case "$launch" in
    *' env-file '*"$end"*) ;;
    *) fail "launch has no complete Git configuration prefix" ;;
  esac
  helper=${launch%%' env-file '*}
  helper=${helper##*; }
  tail=${launch#*' env-file '}
  tail=${tail%%"$end"*}
  printf '%s env-file %s%s' "$helper" "$tail" "$end"
}

# The command a pane runs after the launch's Git configuration prefix and its
# leading export statements, for suites that split it into arguments.
fm_test_launch_command() {  # <launch>
  local command end=' || return 1 2>/dev/null || exit 1; '
  command=$(fm_test_launch_without_env_scrub "$1")
  case "$command" in *"$end"*) command=${command#*"$end"} ;; esac
  # A launch whose agent-kit supervisor declaration was refused carries an
  # unset prefix among the exports; strip it too, so callers that eval the
  # result never run the worker command itself.
  while [[ "$command" == export\ *\;* || "$command" == unset\ *\;* ]]; do
    command=${command#*; }
  done
  printf '%s' "$command"
}

# --- self-cleaning temp root ------------------------------------------------
#
# fm_test_tmproot <prefix> echoes a fresh temp dir and registers it for removal
# on EXIT/INT/TERM. A test file that needs extra teardown (e.g. killing a
# daemon) should define its own EXIT trap and call fm_test_cleanup from inside
# it so registered dirs are still removed.
#
# The call site is almost always `TMP_ROOT=$(fm_test_tmproot prefix)`, which
# forks a subshell to capture stdout. Anything that function does to the
# current shell's state - an array append, a trap - dies with that subshell
# and never reaches the real caller, so registration cannot go through
# in-process state. `$$` is the one thing bash keeps stable across that
# boundary (it always resolves to the invoking shell's PID, not the
# subshell's - see `man bash` on `$$`), so fm_test_tmproot records the
# directory in a `$$`-keyed registry file instead, and the trap that reaps
# that file is armed once, here, at source time - which always runs in the
# real caller, never a subshell.

# fm_test_tmpdir: directory used for registries and fixture roots.
# Resolves absolute or relative TMPDIR to an existing physical directory,
# falling back to /tmp if resolution fails or the directory contains .git.
# Keep registries out of git worktree roots so concurrent git add -A cannot
# accidentally stage live test state.
fm_test_tmpdir() {
  local base=${TMPDIR:-/tmp} physical
  base=${base%/}
  [ -n "$base" ] || base=/tmp
  case "$base" in
    /*) ;;
    *)
      if physical=$(CDPATH='' cd -- "$base" 2>/dev/null && pwd -P); then
        base=$physical
      else
        base=/tmp
      fi
      ;;
  esac
  if physical=$(CDPATH='' cd -- "$base" 2>/dev/null && pwd -P); then
    base=$physical
  else
    base=/tmp
  fi
  if [ -e "$base/.git" ]; then
    printf '%s\n' /tmp
    return 0
  fi
  printf '%s\n' "$base"
}

FM_TEST_TMPDIR=$(fm_test_tmpdir) || return 1

FM_TEST_CLEANUP_DIRS=()
FM_TEST_CLEANUP_REGISTRY=$(mktemp "$FM_TEST_TMPDIR/.fm-test-cleanup.$$.XXXXXX") || return 1

fm_test_pid_identity() {
  local pid=$1
  FM_STATE_OVERRIDE="$FM_TEST_TMPDIR" bash -c \
    '. "$1"; fm_pid_identity "$2"' _ "$ROOT/bin/fm-wake-lib.sh" "$pid"
}

FM_TEST_OWNER_IDENTITY=$(fm_test_pid_identity "$$") || {
  rm -f "$FM_TEST_CLEANUP_REGISTRY"
  return 1
}

# --- process-event runner reaping -------------------------------------------
#
# A process-event runner is detached into its own process group and reparents to
# init, so removing a fixture directory does not stop one: only sweeping the home
# that owns it does. Registration goes through a `$$`-keyed registry file for the
# same reason the temp roots do - a fixture home is almost always built inside a
# command substitution (`home=$(make_home x)`), and an array append there never
# reaches the caller, so a suite that tracked its homes in a shell array was
# silently tracking nothing and left every runner it started behind.
#
# The sweep is scoped to the exact home (and its claim root when the suite uses a
# private one). It never matches on a script or process name, which would reach
# into another home's live runners.

FM_TEST_PROCEVENT_REGISTRY=$(mktemp "$FM_TEST_TMPDIR/.fm-test-procevent.$$.XXXXXX") || return 1

fm_test_track_procevent_home() {  # <home> [claim-root]
  [ -n "${1:-}" ] || return 1
  printf '%s\t%s\n' "$1" "${2-}" >> "$FM_TEST_PROCEVENT_REGISTRY"
}

fm_test_reap_procevent_homes() {
  local home claim_root seen=$'\n'
  [ -f "$FM_TEST_PROCEVENT_REGISTRY" ] || return 0
  while IFS=$'\t' read -r home claim_root; do
    [ -n "$home" ] || continue
    case "$seen" in *$'\n'"$home"$'\n'*) continue ;; esac
    seen+="$home"$'\n'
    [ -d "$home/state/procevent" ] || continue
    if [ -n "$claim_root" ]; then
      FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_PROCEVENT_CLAIM_ROOT="$claim_root" \
        "$ROOT/bin/fm-procevent.sh" sweep-home >/dev/null 2>&1 || true
    else
      FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
        "$ROOT/bin/fm-procevent.sh" sweep-home >/dev/null 2>&1 || true
    fi
  done < "$FM_TEST_PROCEVENT_REGISTRY"
  rm -f "$FM_TEST_PROCEVENT_REGISTRY"
}

# --- armed watcher reaping ----------------------------------------------------
#
# A real bin/fm-watch.sh a suite arms for a temporary home is a long-lived
# process that outlives the test on its own; only stopping the exact watcher the
# home's lock names ends it. Registration goes through a `$$`-keyed registry
# file for the same reason the runners above do. The reap is scoped to each
# tracked state directory: it reads the home that watcher recorded in its own
# lock and drives the arm's home-scoped --stop against it, which identity-checks
# the pid before signalling, so it never matches on a script or process name and
# never reaches another home's watcher. A tracked state directory a test already
# deleted has no lock and is skipped; that watcher exits on its own home-gone
# check within one poll.

FM_TEST_WATCHER_REGISTRY=$(mktemp "$FM_TEST_TMPDIR/.fm-test-watcher.$$.XXXXXX") || return 1

fm_test_track_watcher_state() {  # <state-dir>
  [ -n "${1:-}" ] || return 1
  printf '%s\n' "$1" >> "$FM_TEST_WATCHER_REGISTRY"
}

fm_test_reap_watchers() {
  local state lock_home seen=$'\n'
  [ -f "$FM_TEST_WATCHER_REGISTRY" ] || return 0
  while IFS= read -r state; do
    [ -n "$state" ] || continue
    case "$seen" in *$'\n'"$state"$'\n'*) continue ;; esac
    seen+="$state"$'\n'
    [ -f "$state/.watch.lock/pid" ] || continue
    # A fixture that fabricates a lock naming this test process (the
    # drain-liveness assertion writes $$ with the runner's own identity) is not
    # an armed watcher. Stopping it would signal the runner, and the suite's
    # TERM trap re-enters this reap, looping forever. Never reap our own pid.
    [ "$(cat "$state/.watch.lock/pid" 2>/dev/null || true)" != "$$" ] || continue
    lock_home=$(cat "$state/.watch.lock/fm-home" 2>/dev/null || true)
    [ -n "$lock_home" ] || continue
    FM_HOME="$lock_home" FM_STATE_OVERRIDE="$state" \
      "$ROOT/bin/fm-watch-arm.sh" --stop >/dev/null 2>&1 || true
  done < "$FM_TEST_WATCHER_REGISTRY"
  rm -f "$FM_TEST_WATCHER_REGISTRY"
}

# Ceiling on how long a fixture's blocking stub may keep polling. A stub that
# waits for a trigger file by re-running `sleep` is a high-frequency source of
# process spawns, and one that outlives its test - because the test was killed
# before any cleanup ran - is what turned leftover fixtures into a host-wide
# process storm. Every blocking stub this suite writes stops itself at this
# bound, so an escaped one is bounded in duration and cost on its own, before
# its owner's guard reaps it.
FM_TEST_STUB_MAX_BLOCK_SECONDS=${FM_TEST_STUB_MAX_BLOCK_SECONDS:-120}
export FM_TEST_STUB_MAX_BLOCK_SECONDS
# The suite's own pid, for a polling fixture to stop once its suite is gone
# (`kill -0 "$FM_TEST_SUITE_PID"` in its loop condition), which bounds it to one
# poll past a runner killed too hard for any cleanup to run.
FM_TEST_SUITE_PID=$$
export FM_TEST_SUITE_PID

# Remove a fixture tree even when it holds a read-only directory, such as the
# spawn-owned state/<id>.git-hooks strip directory.
fm_test_remove_tree() {
  local dir=$1
  if [ -d "$dir" ] && [ ! -L "$dir" ]; then
    find "$dir" -type d -exec chmod u+rwx {} + 2>/dev/null || true
  fi
  rm -rf "$dir"
}

# --- fixture-root process reaping -------------------------------------------
#
# A fixture process whose command line names a fixture root - a stub, a script
# run from a fixture checkout whose bin links back here, or a fake harness
# session - can reparent to init and keep polling after its test ends, and
# removing the root only turns its wait into one that can never finish. Before a
# root is removed, every process naming that exact mktemp root is signalled,
# TERM and then KILL, each followed by a bounded 2s wait. The match is the
# unique per-run root path, never a script or process name, so it cannot reach
# another home's processes; this shell and its ancestors are never signalled.
fm_test_reap_root_processes() {  # <root>
  local root=${1%/} chain pid pids signal i
  [ -n "$root" ] && [ "$root" != / ] || return 0
  chain=" "
  pid=$$
  while [ -n "$pid" ] && [ "$pid" -gt 1 ] 2>/dev/null; do
    chain="$chain$pid "
    pid=$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d '[:space:]')
  done
  for signal in TERM KILL; do
    i=0
    while [ "$i" -lt 20 ]; do
      pids=$(ps -ww -eo pid=,args= 2>/dev/null \
        | FM_TEST_REAP_ROOT="$root/" awk -v chain="$chain" \
          'index($0, ENVIRON["FM_TEST_REAP_ROOT"]) && index(chain, " " $1 " ") == 0 { print $1 }')
      [ -n "$pids" ] || return 0
      # shellcheck disable=SC2086 # one argument per pid
      [ "$i" -gt 0 ] || kill -s "$signal" $pids 2>/dev/null
      sleep 0.1
      i=$((i + 1))
    done
  done
}

fm_test_cleanup() {
  local d
  fm_test_reap_watchers
  fm_test_reap_procevent_homes
  for d in "${FM_TEST_CLEANUP_DIRS[@]:-}"; do
    [ -n "$d" ] && fm_test_remove_tree "$d"
  done
  if [ -f "$FM_TEST_CLEANUP_REGISTRY" ]; then
    while IFS= read -r d; do
      [ -n "$d" ] || continue
      fm_test_reap_root_processes "$d"
      fm_test_remove_tree "$d"
    done < "$FM_TEST_CLEANUP_REGISTRY"
    rm -f "$FM_TEST_CLEANUP_REGISTRY"
  fi
}

fm_test_tmproot() {
  local prefix=${1:-fm-test} root tmp_base
  tmp_base=$(fm_test_tmpdir)
  tmp_base=${tmp_base%/}
  root=$(mktemp -d "$tmp_base/${prefix}.XXXXXX") || return 1
  root=$(cd -P -- "$root" && pwd -P) || return 1
  if ! printf '%s\n%s\n' "$$" "$FM_TEST_OWNER_IDENTITY" > "$root/.fm-test-fixture" ||
    ! printf '%s\n' "$root" >> "$FM_TEST_CLEANUP_REGISTRY"; then
    rm -rf "$root"
    return 1
  fi
  printf '%s\n' "$root"
}

trap fm_test_cleanup EXIT
trap 'fm_test_cleanup; exit 130' INT
trap 'fm_test_cleanup; exit 143' TERM
trap 'fm_test_cleanup; exit 129' HUP
trap 'fm_test_cleanup; exit 131' QUIT

# fm_test_reap_orphans: best-effort sweep for fixture roots left behind by a
# prior run that was killed hard enough to skip the traps above (e.g. a
# SIGKILL timeout). Only removes directories carrying the .fm-test-fixture
# marker fm_test_tmproot writes, so it never touches unrelated fm-* tmp dirs
# from real (non-test) firstmate commands. The marker identifies the owning
# shell across PID reuse, so the same live owner always wins over the age
# fallback for dead or unowned roots.
FM_TEST_ORPHAN_MAX_AGE_SECONDS=${FM_TEST_ORPHAN_MAX_AGE_SECONDS:-3600}

fm_test_reap_orphans() {
  local marker dir mtime now owner_pid owner_identity current_identity
  now=$(date +%s)
  for marker in "$FM_TEST_TMPDIR"/fm-*/.fm-test-fixture; do
    [ -e "$marker" ] || continue
    owner_pid=$(sed -n '1p' "$marker" 2>/dev/null) || owner_pid=
    owner_identity=$(sed -n '2,$p' "$marker" 2>/dev/null) || owner_identity=
    case "$owner_pid" in
      '' | *[!0-9]*) ;;
      *)
        current_identity=$(fm_test_pid_identity "$owner_pid" 2>/dev/null) || current_identity=
        if [ -n "$owner_identity" ] && [ "$current_identity" = "$owner_identity" ]; then
          continue
        fi
        ;;
    esac
    mtime=$(stat -c %Y "$marker" 2>/dev/null || stat -f %m "$marker" 2>/dev/null) || continue
    [ $((now - mtime)) -ge "$FM_TEST_ORPHAN_MAX_AGE_SECONDS" ] || continue
    dir=$(dirname "$marker")
    fm_test_reap_root_processes "$dir"
    fm_test_remove_tree "$dir"
  done
}

# A parent coordinator can reap once before it starts isolated child sections.
# Those children use their own EXIT cleanup and must not spend their bounded
# execution window repeating the same global stale-fixture scan.
if [ "${FM_TEST_SKIP_ORPHAN_REAP:-0}" != 1 ]; then
  fm_test_reap_orphans
fi

# --- live-capability gate ---------------------------------------------------
#
# fm_live_gate <policy> <vars> [tool ...]
#
# The single gate every live-harness guard opens with, so "can this host run
# this guard for real, and should it?" is decided in one place instead of in
# two dozen hand-rolled env checks. It returns 0 when the guard should run, and
# otherwise ends the script with one runner-readable line:
#
#   skip: live: <tool> absent                 this host cannot run the guard
#   skip: live: disabled by <VAR>=0           an explicit local opt-out
#   skip: live: opt-in; set <VAR>=1 to run    a guard that spends model tokens
#
# <policy> is default-on for a guard that spends no model tokens, so it runs
# wherever its tools are installed - notably on the machine the product and its
# validation actually run on - and opt-in for a guard that submits prompts,
# which stays deliberate. <vars> is the guard's own control variable, or a
# comma-separated list when a guard has more than one entry point.
#
# Setting any of those variables to 1 (or FM_LIVE=1, for every guard at once)
# both turns the guard on and makes an absent tool a hard failure rather than a
# skip, which is how "run it after a harness upgrade" keeps proving the guard
# actually ran. Setting one to 0 (or FM_LIVE=0) turns it off; a guard's own
# variable wins over FM_LIVE.
#
# Sourcing this library also exports FM_GATE_REFUSE_BYPASS=1, which is what
# lets a live guard drive the real fm-spawn/fm-send/fm-teardown from inside a
# no-mistakes gate worktree instead of being refused by
# bin/fm-gate-refuse-lib.sh.
#
# Every path that lets a live run proceed also exports DISABLE_AUTOUPDATER=1,
# so a live harness invocation never lets Claude Code's auto-updater rewrite
# the installed binary out from under the host.

fm_live_gate() {
  local policy=$1 vars=$2
  shift 2
  local var value rest primary requested=0 disabled_by='' tool
  local -a var_list=()

  case "$policy" in
    default-on | opt-in) ;;
    *) fail "fm_live_gate: unknown policy '$policy' (expected default-on or opt-in)" ;;
  esac

  rest=$vars
  while [ -n "$rest" ]; do
    var=${rest%%,*}
    if [ "$var" = "$rest" ]; then
      rest=''
    else
      rest=${rest#*,}
    fi
    [ -n "$var" ] && var_list+=("$var")
  done
  [ "${#var_list[@]}" -gt 0 ] || fail "fm_live_gate: at least one control variable is required"
  primary=${var_list[0]}

  for var in "${var_list[@]}"; do
    value=${!var:-}
    case "$value" in
      1) requested=1 ;;
      0) [ -n "$disabled_by" ] || disabled_by=$var ;;
    esac
  done

  if [ "$requested" -eq 0 ]; then
    if [ -n "$disabled_by" ]; then
      printf 'skip: live: disabled by %s=0\n' "$disabled_by"
      exit 0
    fi
    case "${FM_LIVE:-}" in
      0)
        printf 'skip: live: disabled by FM_LIVE=0\n'
        exit 0
        ;;
      1) requested=1 ;;
      *)
        if [ "$policy" = opt-in ]; then
          printf 'skip: live: opt-in; set %s=1 to run\n' "$primary"
          exit 0
        fi
        ;;
    esac
  fi

  for tool in "$@"; do
    command -v "$tool" >/dev/null 2>&1 && continue
    if [ "$requested" -eq 1 ]; then
      printf 'not ok - %s was requested but %s is not installed\n' "$primary" "$tool" >&2
      exit 1
    fi
    printf 'skip: live: %s absent\n' "$tool"
    exit 0
  done

  export DISABLE_AUTOUPDATER=1
  return 0
}

# fm_tmux_isolation_gate [<tmux-tmp-base>...] is the gate a test opens with
# before it starts, kills, or cleans up a tmux server of its own. tmux resolves
# its socket under TMUX_TMPDIR only while that directory exists and otherwise
# silently falls back to /tmp, so one wrong tmux call reaches the user's own
# server. The test runs only when no live tmux server answers on any socket in
# <base>/tmux-<uid> for each base (default: /tmp, plus TMUX_TMPDIR when set),
# which holds under a private /tmp such as
#   unshare -Urm sh -c 'mount -t tmpfs tmpfs /tmp && exec bin/fm-test-run.sh <test>'
# and on a disposable CI runner. Each probe is bounded by
# FM_TMUX_ISOLATION_PROBE_SECONDS (default 5): a server that does not answer
# in time, stopped or stuck, counts as live. Otherwise it ends the script with
#   skip: tmux isolation: <why>; <how to run it>
fm_tmux_isolation_gate() {
  local base socket probe rc why='' seconds=${FM_TMUX_ISOLATION_PROBE_SECONDS:-5}
  local -a bases=("$@")
  case $seconds in '' | *[!0-9]* | 0) seconds=5 ;; esac
  # shellcheck source=bin/fm-timeout-lib.sh
  declare -F fm_run_timed >/dev/null || . "$(dirname "${BASH_SOURCE[0]}")/../bin/fm-timeout-lib.sh"
  if [ "${#bases[@]}" -eq 0 ]; then
    bases=(/tmp)
    [ -z "${TMUX_TMPDIR:-}" ] || bases+=("$TMUX_TMPDIR")
  fi
  for base in "${bases[@]}"; do
    for socket in "${base%/}/tmux-$(id -u)"/*; do
      [ -S "$socket" ] || continue
      probe=$(fm_run_timed "$seconds" env -u TMUX tmux -S "$socket" list-sessions 2>&1 >/dev/null)
      rc=$?
      if fm_timed_out "$rc"; then
        why="the tmux server on $socket did not answer within ${seconds}s"
      elif [ "$rc" -eq 0 ] || [ "${probe#*no server running}" = "$probe" ]; then
        why="a live tmux server answers on $socket"
      else
        continue
      fi
      break 2
    done
  done
  [ -n "$why" ] || return 0
  printf 'skip: tmux isolation: %s; run under a private /tmp (unshare -Urm sh -c '"'"'mount -t tmpfs tmpfs /tmp && exec bin/fm-test-run.sh <test>'"'"')\n' "$why"
  exit 0
}

# --- fakebin / PATH shims ---------------------------------------------------
#
# fm_fakebin <dir> creates <dir>/fakebin and echoes it; prepend it to PATH to
# shadow real tools with stubs. fm_fake_exit0 drops trivial exit-0 stubs for the
# named tools into a fakebin dir. fm_fake_crash_injector drops the shim a fake
# uses to crash the process under test deterministically. fm_fake_version_tool
# drops a stub for a tool whose installed version bootstrap gates, so a fixture
# cannot be reported as an unparseable build simply for answering `--version`
# with nothing.

# --- fakebin / PATH shims ---------------------------------------------------
#
# fm_fakebin <dir> creates <dir>/fakebin and echoes it; prepend it to PATH to
# shadow real tools with stubs. fm_fake_exit0 drops trivial exit-0 stubs for the
# named tools into a fakebin dir. fm_fake_crash_injector drops the shim a fake
# uses to crash the process under test deterministically. fm_fake_version_tool
# drops a stub for a tool whose installed version bootstrap gates, so a fixture
# cannot be reported as an unparseable build simply for answering `--version`
# with nothing.

fm_fakebin() {
  local dir=$1 fakebin="$1/fakebin"
  mkdir -p "$fakebin"
  printf '%s\n' "$fakebin"
}

fm_fake_exit0() {
  local fakebin=$1 tool
  shift
  for tool in "$@"; do
    cat > "$fakebin/$tool" <<'SH'
#!/usr/bin/env bash
exit 0
SH
    chmod +x "$fakebin/$tool"
  done
}

# fm_fake_crash_injector <fakebin>
# Drops an `fm-crash-inject <pid>` shim that a PATH fake calls to simulate a
# hard crash of the process under test. It SIGKILLs <pid> and then returns only
# once that process is observably gone, so the fake never resumes work while its
# victim could still be running. Sleeping a fixed interval instead makes the
# injection a wall-clock bet that a loaded host loses: the fake wakes up and
# completes the very operation the case needs left unfinished. Exits non-zero
# with a diagnostic if the target outlives the signal, so a broken injection
# fails loudly rather than silently changing what the case measures.
fm_fake_crash_injector() {
  local fakebin=$1
  cat > "$fakebin/fm-crash-inject" <<'SH'
#!/usr/bin/env bash
set -u
target=${1:?fm-crash-inject: <pid> required}
case "$target" in
  ''|*[!0-9]*)
    echo "fm-crash-inject: '$target' is not a pid" >&2
    exit 1
    ;;
esac
kill -KILL "$target" 2>/dev/null || true
waited=0
while [ "$waited" -lt 600 ]; do
  case "$(ps -o state= -p "$target" 2>/dev/null | tr -d '[:space:]')" in
    ''|Z*) exit 0 ;;
  esac
  waited=$((waited + 1))
  sleep 0.05
done
echo "fm-crash-inject: pid $target still running 30s after SIGKILL" >&2
exit 1
SH
  chmod +x "$fakebin/fm-crash-inject"
}

# fm_fake_blind_ancestry <fakebin>
# Blind the parent-chain walks: a query of the FIELD-FIRST per-pid form those walks
# use - `ps -o comm=|args=|ppid= -p <pid>`, the shape in bin/fm-harness.sh,
# bin/fm-session-lock-lib.sh, bin/fm-sessionstart-nudge.sh and bin/fm-backend.sh's
# cmux ancestor detection - reports a bash ancestor terminating at pid 1, so ancestry
# proves nothing and the marker a case sets is the only evidence left. A case that pins
# its harness with a marker (CLAUDECODE=1 and friends) needs this, because a structural
# ancestor of a DIFFERENT harness outranks a marker - without it, the harness the SUITE
# was launched from decides the verdict.
# Every other ps query reaches the real ps untouched, and the pid-first form is
# deliberately among them: bin/fm-tmux-lib.sh and bin/backends/tmux.sh read pane and
# cursor identity with `ps -p <pid> -o args=`, so intercepting that shape too would make
# a pane assertion under a PATH-wide blind read `bash` and reject every cursor pane.
fm_fake_blind_ancestry() {
  local fakebin=$1 real_ps
  real_ps=$(command -v ps) || return 1
  cat > "$fakebin/ps" <<SH
#!/usr/bin/env bash
case "\$*" in
  '-o comm= -p '*) printf '%s\n' bash ;;
  '-o args= -p '*) printf '%s\n' bash ;;
  '-o ppid= -p '*) printf '%s\n' 1 ;;
  *) exec "$real_ps" "\$@" ;;
esac
SH
  chmod +x "$fakebin/ps"
}

# fm_fake_version_tool <fakebin> <tool> <override-env-var> <default-version>
# The stub answers `--version` with <override-env-var> when that variable is set
# and non-empty, and with <default-version> otherwise; every other invocation
# exits 0. A case that needs to drive a version floor exports the variable.
fm_fake_version_tool() {
  local fakebin=$1 tool=$2 override=$3 default=$4
  cat > "$fakebin/$tool" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = --version ]; then
  printf '%s\n' "\${$override:-$default}"
  exit 0
fi
exit 0
SH
  chmod +x "$fakebin/$tool"
}

# fm_fake_claude_outside_read_gate <fakebin>
# Drops a claude stub that models the 2.1.257 outside-read gate instead of
# answering like a generic exit-0 tool: it resolves its own cwd and every
# --add-dir argument to real paths, then fails with "would prompt" unless each
# required Firstmate channel path lies within one of them - the launch record
# its own doorbell argument names, plus every path listed one per line in the
# file FM_FAKE_CLAUDE_REQUIREMENTS names (absent file or unset var: doorbell
# record only). Paths need not exist; a nonexistent leaf resolves through its
# parent so a lazily created channel dir is still checked. Evaluating the
# captured launch command under this binary exercises the real spawn output
# the way Claude Code's working-directory check would consume it.
fm_fake_claude_outside_read_gate() {
  local fakebin=$1
  cat > "$fakebin/claude" <<'SH'
#!/usr/bin/env bash
set -u
cwd=$(pwd -P) || exit 3
allowed=$cwd
argv=("$@")
last=${argv[$((${#argv[@]} - 1))]:-}
for ((i = 0; i < ${#argv[@]}; i++)); do
  if [ "${argv[$i]}" = --add-dir ]; then
    d=${argv[$((i + 1))]:-}
    [ -n "$d" ] || { echo "fake-claude: --add-dir with no value" >&2; exit 3; }
    r=$(cd "$d" 2>/dev/null && pwd -P) || r=$d
    allowed="$allowed
$r"
    i=$((i + 1))
  fi
done
resolve_target() {  # <path> -> real path even when the leaf does not exist yet
  local p=$1
  if [ -d "$p" ]; then
    (cd "$p" && pwd -P)
  elif pdir=$(cd "$(dirname "$p")" 2>/dev/null && pwd -P); then
    printf '%s/%s\n' "$pdir" "$(basename "$p")"
  else
    return 1
  fi
}
covered() {  # <path>
  local want dir
  want=$(resolve_target "$1") || return 1
  while IFS= read -r dir; do
    case "$want/" in "$dir/"*) return 0 ;; esac
  done <<EOF2
$allowed
EOF2
  return 1
}
failures=
record=$(printf '%s' "$last" | sed -n "s/.*: Firstmate operational input waiting: read '\([^']*\)'.*/\1/p")
while IFS= read -r need; do
  [ -n "$need" ] || continue
  covered "$need" || failures="$failures$need
"
done <<EOF3
$record
$(cat "${FM_FAKE_CLAUDE_REQUIREMENTS:-/dev/null}" 2>/dev/null)
EOF3
if [ -n "$failures" ]; then
  printf 'fake-claude: would prompt outside working directories on:\n%s' "$failures" >&2
  exit 42
fi
exit 0
SH
  chmod +x "$fakebin/claude"
}

# fm_eval_launch <launch-command> <pane-path> <fakebin> [VAR=val ...]
# Runs a captured launch command the way the destination pane would: from the
# pane's cwd with the fakebin on PATH and any extra environment assignments.
# The command is text the suite already received from the spawn, so bash -c
# reproduces the pane's shell read of it.
fm_eval_launch() {
  local launch=$1 pane=$2 fakebin=$3
  shift 3
  (cd "$pane" && env "$@" PATH="$fakebin:${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}" bash -c "$launch")
}

# --- agent-named process stand-ins ------------------------------------------
#
# fm_agent_standin <dir> echoes the path of a long-running native executable
# that a liveness case symlinks under a harness name (`ln -s "$standin"
# "$bin/pi"`), so the kernel records the harness name as the process identity
# while a real process runs. Symlink it, never copy it: a copied platform binary
# fails code-signing validation and is killed on macOS arm64.
#
# The target must not dispatch on its own invoked name. A multicall coreutils
# (uutils, the Ubuntu 26.04 default, or busybox) resolves the applet from that
# name: a host `sleep` invoked through a symlink named `pi` refuses or runs the
# wrong applet and exits at once, so the agent-named process never exists. The
# helper compiles a dedicated spinner when a C compiler exists, falls back to the
# host `sleep` only when it demonstrably survives a foreign name, and otherwise
# returns nonzero so the caller can skip with a reason rather than fail.
# fm_agent_standin_alive <path> is that survival check: it starts <path> and
# succeeds only if it is still running a moment later.
fm_agent_standin_alive() {  # <path>
  local pid
  "$1" 60 >/dev/null 2>&1 &
  pid=$!
  sleep 0.2
  kill -0 "$pid" 2>/dev/null || { wait "$pid" 2>/dev/null; return 1; }
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
}

fm_agent_standin() {  # <dir> -> echoes the stand-in path; nonzero when none survives a foreign name
  local dir=$1 cc_bin sleep_bin
  mkdir -p "$dir" || return 1
  cc_bin=$(command -v cc 2>/dev/null || command -v gcc 2>/dev/null || true)
  if [ -n "$cc_bin" ] &&
    printf '%s\n' '#include <unistd.h>' 'int main(void){int i;for(i=0;i<600;i++)sleep(1);return 0;}' > "$dir/standin.c" &&
    "$cc_bin" -o "$dir/standin" "$dir/standin.c" 2>/dev/null &&
    fm_agent_standin_alive "$dir/standin"; then
    printf '%s\n' "$dir/standin"
    return 0
  fi
  rm -f "$dir/standin"
  sleep_bin=$(command -v sleep) || return 1
  ln -s "$sleep_bin" "$dir/standin" 2>/dev/null || return 1
  if ! fm_agent_standin_alive "$dir/standin"; then
    rm -f "$dir/standin"
    return 1
  fi
  printf '%s\n' "$dir/standin"
}

# --- portable file timestamps -----------------------------------------------

# fm_touch_epoch <epoch> <path> [path...]: set each path's modification time to
# an absolute epoch second on every supported host.
#
# There is no portable touch(1) flag that takes an epoch: `touch -d @<epoch>` is
# a GNU extension and BSD touch rejects it outright ("out of range or illegal
# time specification"), leaving the file at its current mtime. A test that wants
# a beacon aged 700 seconds then silently measures a brand-new one.
# `touch -t [[CC]YY]MMDDhhmm[.SS]` is POSIX and both accept it, so the only
# host-specific step left is turning the epoch into that stamp, and date(1)
# spells that two incompatible ways. Probe them in this order: GNU date rejects
# `-r <seconds>` (its -r takes a file), while BSD date rejects `-d` as an
# illegal option, so whichever runs is the one that understood the request.
# TZ is pinned to UTC for date and touch so repeated DST hours stay unambiguous.
fm_touch_epoch() {
  local epoch=$1 stamp
  shift
  stamp=$(TZ=UTC0 date -d "@$epoch" +%Y%m%d%H%M.%S 2>/dev/null) \
    || stamp=$(TZ=UTC0 date -r "$epoch" +%Y%m%d%H%M.%S 2>/dev/null) \
    || fail "fm_touch_epoch: date(1) accepted neither -d @<epoch> nor -r <epoch>"
  TZ=UTC0 touch -t "$stamp" "$@" \
    || fail "fm_touch_epoch: touch -t $stamp failed for $*"
}

# --- deterministic git identity and fixtures --------------------------------

# fm_git_identity [name] [email]: export a fixed author/committer identity so
# fixture commits never depend on the host git config.
fm_git_identity() {
  export GIT_AUTHOR_NAME=${1:-fmtest} GIT_AUTHOR_EMAIL=${2:-fmtest@example.invalid}
  export GIT_COMMITTER_NAME=$GIT_AUTHOR_NAME GIT_COMMITTER_EMAIL=$GIT_AUTHOR_EMAIL
}

# fm_git_init_commit <dir>: create a git repo at <dir> with a README and one
# commit. Uses an inline identity so it works whether or not fm_git_identity was
# called. The initial branch is pinned rather than inherited from
# init.defaultBranch, so a fixture that names main resolves the same on a
# developer machine and on a runner that still defaults to master.
#
# An empty destination is cloned from a lazy UID-scoped template outside every
# checkout (fm-git-fixture-template-$(id -u)): APFS clonefile when that copy
# works, and a plain archive copy otherwise (or when
# FM_GIT_FIXTURE_COPY=portable). That clone's committed README heading is the
# stable line "# fixture", which is what lets the copy reuse one tree. Seeding
# isolates Git config and location variables and pins the template commit to
# Firstmate Tests <tests@example.invalid> even when the seeder has GIT_AUTHOR_*
# or GIT_COMMITTER_* set, and a cache whose author or committer name or email is
# not that identity is rebuilt. A caller whose name or email differs still wins
# on its own clone, by rewriting only the commit, and that commit records the
# caller's dates. A matching name and email keeps the template commit, including
# its dates.
#
# The direct init path runs instead - keeping the directory name as the README
# heading - when the destination already holds files (a template copy would
# delete them), when the caller overrides isolated Git config, template,
# repository-location, or init/storage/format variables (anything other than
# GIT_CONFIG_NOSYSTEM=1 and GIT_CONFIG_GLOBAL=/dev/null, or any of
# GIT_CONFIG_SYSTEM, GIT_CONFIG_COUNT, GIT_CONFIG_PARAMETERS, GIT_TEMPLATE_DIR,
# GIT_DIR, GIT_WORK_TREE, GIT_INDEX_FILE, GIT_COMMON_DIR, GIT_NAMESPACE,
# GIT_DEFAULT_HASH, GIT_DEFAULT_REF_FORMAT, GIT_OBJECT_DIRECTORY,
# GIT_ALTERNATE_OBJECT_DIRECTORIES, GIT_INDEX_VERSION, or GIT_QUARANTINE_PATH
# set), when the cache base is unsafe or unavailable (symlink, not caller-owned,
# or not writable, failing fast without spinning on locks), or when the template
# requires a porcelain commit (gpgsign or executable commit hooks). The
# template, sibling fixtures, and any live checkout are never written by the
# copy.
#
# Template validation (fm_git_fixture_repo_ok) checks the cached template and
# every copied staging repo before use: .git and its config/HEAD/ref files
# must be caller-owned, non-symlink regular files or directories; .git/config
# is allowlist-checked with an isolated `git config --file` read before any
# `git -C` command can act on it, so planted core.fsmonitor, core.hooksPath,
# or include.path entries never execute; HEAD must name refs/heads/main, the
# tree must hold only README.md in one commit, the worktree inventory must be
# exactly .git and README.md with no .git/worktrees, and no executable hooks
# Template locks are regular files published atomically via hardlink with an
# owner record (PID plus nonce) already written inside, so a lock is never
# observed in an ownerless state. Acquire, release, and stale reclamation
# (>30s with a dead, missing, or malformed owner) are serialized under a
# kernel-managed flock on $base/.lock.gate, which the OS releases
# automatically if any holder or reclaimer dies unexpectedly.
# Staging copies are revalidated after the copy and published with an atomic
# non-nesting replace, falling back to a direct init on any failure.
FM_GIT_FIXTURE_RECIPE=v3

# Bash keeps $$ identical in subshells and background jobs, so per-process
# fixture state must not key off it. BASHPID is the real PID where bash
# provides it (4+); on Bash 3.2 (stock macOS) an exec'd sh inside command
# substitution reports its PPID, which is the calling shell. Calling into a
# variable avoids spawning a command-substitution subshell whose own PID
# would otherwise be captured and immediately exit.
fm_git_fixture_pid_val=
fm_git_fixture_set_pid() {
  if [ -n "${BASHPID:-}" ]; then
    fm_git_fixture_pid_val=$BASHPID
  else
    fm_git_fixture_pid_val=$(exec sh -c 'echo "$PPID"') || return 1
  fi
  [ -n "$fm_git_fixture_pid_val" ]
}

fm_git_init_commit_direct() {
  local dir=$1 name
  mkdir -p "$dir" || return 1
  git -C "$dir" init -q -b main || return 1
  name=$(basename -- "$dir")
  printf '# %s\n' "$name" > "$dir/README.md" || return 1
  git -C "$dir" add README.md || return 1
  git -C "$dir" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' commit -qm initial
}

fm_git_fixture_cache_base() {
  local uid base
  uid=$(id -u)
  base=$FM_TEST_TMPDIR/fm-git-fixture-template-$uid
  if env -u GIT_CONFIG_SYSTEM -u GIT_CONFIG_COUNT -u GIT_CONFIG_PARAMETERS \
    -u GIT_TEMPLATE_DIR -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE -u GIT_COMMON_DIR \
    -u GIT_NAMESPACE -u GIT_OBJECT_DIRECTORY -u GIT_ALTERNATE_OBJECT_DIRECTORIES \
    -u GIT_INDEX_VERSION -u GIT_QUARANTINE_PATH -u GIT_DEFAULT_HASH -u GIT_DEFAULT_REF_FORMAT \
    GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 \
    git -C "$FM_TEST_TMPDIR" rev-parse --show-toplevel >/dev/null 2>&1; then
    base=/tmp/fm-git-fixture-template-$uid
  fi
  printf '%s\n' "$base"
}

fm_git_fixture_base_ok() {  # <base>
  local base=$1
  [ -d "$base" ] && [ ! -L "$base" ] && [ -O "$base" ] && [ -w "$base" ]
}

fm_git_fixture_file_ok() {  # <path>
  [ -f "$1" ] && [ ! -L "$1" ] && [ -O "$1" ]
}

fm_git_fixture_dir_ok() {  # <path>
  [ -d "$1" ] && [ ! -L "$1" ] && [ -O "$1" ]
}

# Isolated git for fixture validation and identity rewrites: no ambient
# config, location, namespace, object, or format override can redirect it,
# and fsmonitor/hook execution is disabled on every invocation.
fm_git_fixture_git() {  # <repo> <git-args...>
  local repo=$1
  shift
  env -u GIT_CONFIG_SYSTEM -u GIT_CONFIG_COUNT -u GIT_CONFIG_PARAMETERS \
    -u GIT_TEMPLATE_DIR -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE -u GIT_COMMON_DIR \
    -u GIT_NAMESPACE -u GIT_OBJECT_DIRECTORY -u GIT_ALTERNATE_OBJECT_DIRECTORIES \
    -u GIT_INDEX_VERSION -u GIT_QUARANTINE_PATH -u GIT_DEFAULT_HASH -u GIT_DEFAULT_REF_FORMAT \
    GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_OPTIONAL_LOCKS=0 \
    git -C "$repo" -c core.fsmonitor=false -c core.hooksPath=/dev/null "$@"
}

# Allowlist-check .git/config by reading the file directly. This runs before
# any `git -C` command on the repo, so a planted core.fsmonitor,
# core.hooksPath, include.path, or signing/filter/credential key can never
# execute or load during validation.
fm_git_fixture_config_ok() {  # <repo>
  local repo=$1 keys key
  keys=$(env -u GIT_CONFIG_SYSTEM -u GIT_CONFIG_COUNT -u GIT_CONFIG_PARAMETERS \
    -u GIT_TEMPLATE_DIR -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE -u GIT_COMMON_DIR \
    -u GIT_NAMESPACE -u GIT_OBJECT_DIRECTORY -u GIT_ALTERNATE_OBJECT_DIRECTORIES \
    -u GIT_INDEX_VERSION -u GIT_QUARANTINE_PATH -u GIT_DEFAULT_HASH -u GIT_DEFAULT_REF_FORMAT \
    GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 \
    git config --file "$repo/.git/config" --no-includes --name-only --list 2>/dev/null) || return 1
  while IFS= read -r key; do
    [ -n "$key" ] || continue
    case "$key" in
      core.repositoryformatversion | core.filemode | core.bare | core.logallrefupdates | \
        core.ignorecase | core.precomposeunicode | core.symlinks) ;;
      *) return 1 ;;
    esac
  done <<EOF
$keys
EOF
  return 0
}

fm_git_fixture_hooks_ok() {  # <repo>
  local repo=$1 hook name
  if [ -L "$repo/.git/hooks" ]; then
    return 1
  fi
  [ -d "$repo/.git/hooks" ] || return 0
  for hook in "$repo/.git/hooks/"*; do
    [ -e "$hook" ] || [ -L "$hook" ] || continue
    name=${hook##*/}
    case "$name" in
      *.sample) continue ;;
    esac
    if [ -L "$hook" ]; then
      return 1
    fi
    if [ -f "$hook" ] && [ -x "$hook" ]; then
      return 1
    fi
  done
  return 0
}

# Validate a fixture repo (cached template or copied staging) against the
# cache base that published it: <repo> <base>, where <base> holds readme,
# recipe, and ready. Every check is filesystem-first; the config allowlist
# is verified before the first `git -C` invocation.
fm_git_fixture_repo_ok() {  # <repo> <base>
  local repo=${1:-} base=${2:-}
  local ready sha ready_sha head_content blob tree_listing expected_tree
  local status_out show_ref ident entries entry ref_entries ref_entry count
  local lockfile forbidden
  [ -n "$repo" ] && [ -n "$base" ] || return 1
  fm_git_fixture_base_ok "$base" || return 1
  fm_git_fixture_dir_ok "$repo" || return 1
  fm_git_fixture_dir_ok "$repo/.git" || return 1
  for lockfile in "$repo/.git/"*.lock "$repo/.git/refs/heads/"*.lock; do
    if [ -e "$lockfile" ] || [ -L "$lockfile" ]; then
      return 1
    fi
  done
  for forbidden in \
    "$repo/.git/worktrees" \
    "$repo/.git/commondir" \
    "$repo/.git/gitdir" \
    "$repo/.git/objects/info/alternates"; do
    if [ -e "$forbidden" ] || [ -L "$forbidden" ]; then
      return 1
    fi
  done
  fm_git_fixture_file_ok "$repo/.git/config" || return 1
  fm_git_fixture_file_ok "$repo/.git/HEAD" || return 1
  fm_git_fixture_file_ok "$repo/.git/refs/heads/main" || return 1
  fm_git_fixture_file_ok "$repo/README.md" || return 1
  fm_git_fixture_dir_ok "$repo/.git/objects" || return 1
  fm_git_fixture_dir_ok "$repo/.git/refs" || return 1
  fm_git_fixture_dir_ok "$repo/.git/refs/heads" || return 1
  ready=$base/ready
  fm_git_fixture_file_ok "$ready" || return 1
  fm_git_fixture_file_ok "$base/recipe" || return 1
  fm_git_fixture_file_ok "$base/readme" || return 1
  [ "$(cat "$base/recipe")" = "$FM_GIT_FIXTURE_RECIPE" ] || return 1
  sha=$(<"$repo/.git/refs/heads/main")
  ready_sha=$(<"$ready")
  sha=${sha//[[:space:]]/}
  ready_sha=${ready_sha//[[:space:]]/}
  [ -n "$sha" ] && [ "$sha" = "$ready_sha" ] || return 1
  head_content=$(cat "$repo/.git/HEAD") || return 1
  [ "$head_content" = 'ref: refs/heads/main' ] || return 1
  fm_git_fixture_config_ok "$repo" || return 1
  fm_git_fixture_hooks_ok "$repo" || return 1
  printf '# fixture\n' | cmp -s - "$repo/README.md" || return 1
  printf '# fixture\n' | cmp -s - "$base/readme" || return 1
  entries=$(find "$repo" -mindepth 1 -maxdepth 1 -print 2>/dev/null) || return 1
  while IFS= read -r entry; do
    [ -n "$entry" ] || continue
    case "${entry##*/}" in
      .git | README.md) ;;
      *) return 1 ;;
    esac
  done <<EOF
$entries
EOF
  ref_entries=$(find "$repo/.git/refs/heads" -mindepth 1 -maxdepth 1 -print 2>/dev/null) || return 1
  while IFS= read -r ref_entry; do
    [ -n "$ref_entry" ] || continue
    [ "${ref_entry##*/}" = main ] || return 1
  done <<EOF
$ref_entries
EOF
  [ "$(fm_git_fixture_git "$repo" symbolic-ref -q HEAD 2>/dev/null)" = 'refs/heads/main' ] || return 1
  [ "$(fm_git_fixture_git "$repo" rev-parse --verify HEAD 2>/dev/null)" = "$ready_sha" ] || return 1
  show_ref=$(fm_git_fixture_git "$repo" show-ref 2>/dev/null) || return 1
  [ "$show_ref" = "$ready_sha refs/heads/main" ] || return 1
  count=$(fm_git_fixture_git "$repo" rev-list --count HEAD 2>/dev/null) || return 1
  [ "$count" = 1 ] || return 1
  blob=$(printf '# fixture\n' | fm_git_fixture_git "$repo" hash-object -t blob --stdin 2>/dev/null) || return 1
  [ -n "$blob" ] || return 1
  tree_listing=$(fm_git_fixture_git "$repo" ls-tree -r --full-tree HEAD 2>/dev/null) || return 1
  expected_tree=$(printf '100644 blob %s\tREADME.md' "$blob")
  [ "$tree_listing" = "$expected_tree" ] || return 1
  fm_git_fixture_git "$repo" cat-file blob "HEAD:README.md" 2>/dev/null | cmp -s - "$base/readme" || return 1
  status_out=$(fm_git_fixture_git "$repo" status --porcelain --untracked-files=all --ignored 2>/dev/null) || return 1
  [ -z "$status_out" ] || return 1
  ident=$(fm_git_fixture_git "$repo" log -1 --format='%an|%ae|%cn|%ce|%s' 2>/dev/null) || return 1
  [ "$ident" = 'Firstmate Tests|tests@example.invalid|Firstmate Tests|tests@example.invalid|initial' ]
}

fm_git_fixture_template_ok() {  # <repo>
  local repo=${1:-} base
  [ -n "$repo" ] || return 1
  base=$(dirname -- "$repo")
  fm_git_fixture_repo_ok "$repo" "$base"
}

fm_git_fixture_mtime() {  # <path>
  local mtime
  mtime=$(stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null || printf '0')
  case "$mtime" in
    '' | *[!0-9]*) mtime=0 ;;
  esac
  printf '%s\n' "$mtime"
}

# True when the owner record at <owner-file> names a live PID.
fm_git_fixture_owner_live() {  # <owner-file>
  local owner_content lock_pid
  fm_git_fixture_file_ok "$1" || return 1
  owner_content=$(cat "$1" 2>/dev/null) || return 1
  lock_pid=${owner_content%%:*}
  case "$lock_pid" in
    '' | *[!0-9]*) return 1 ;;
    *[1-9]*) ;;
    *) return 1 ;;
  esac
  kill -0 "$lock_pid" 2>/dev/null
}

# True when the lock owner record (regular file lock, or legacy lock/owner)
# names a live PID on this host.
fm_git_fixture_lock_owner_live() {  # <base>
  if fm_git_fixture_file_ok "$1/lock"; then
    fm_git_fixture_owner_live "$1/lock"
  elif fm_git_fixture_dir_ok "$1/lock"; then
    fm_git_fixture_owner_live "$1/lock/owner"
  else
    return 1
  fi
}

fm_git_fixture_lock_token=

# Run <acquire|release> on $base/lock inside a kernel-managed flock on
# $base/.lock.gate using python3 when util-linux flock is unavailable (macOS).
fm_git_fixture_lock_python() {  # <acquire|release> <base> <token>
  python3 - "$1" "$2" "$3" <<'PY'
import fcntl, os, shutil, sys, tempfile, time

op, base, token = sys.argv[1], sys.argv[2], sys.argv[3]
gate = os.path.join(base, ".lock.gate")
lock = os.path.join(base, "lock")
uid = os.getuid()

def owner_live(path):
    try:
        st = os.lstat(path)
    except OSError:
        return False
    if os.path.islink(path) or st.st_uid != uid:
        return False
    target = os.path.join(path, "owner") if os.path.isdir(path) else path
    try:
        tst = os.lstat(target)
        if os.path.islink(target) or tst.st_uid != uid:
            return False
        with open(target, "r", encoding="utf-8", errors="replace") as fh:
            raw = fh.read().strip()
    except OSError:
        return False
    pid_s = raw.split(":", 1)[0]
    if not pid_s.isdigit():
        return False
    pid = int(pid_s)
    if pid <= 0:
        return False
    try:
        os.kill(pid, 0)
        return True
    except PermissionError:
        return True
    except OSError:
        return False

flags = os.O_CREAT | os.O_RDWR | getattr(os, "O_NOFOLLOW", 0)
try:
    fd = os.open(gate, flags, 0o600)
except OSError:
    sys.exit(1)

try:
    gst = os.fstat(fd)
    if gst.st_uid != uid:
        sys.exit(1)
    deadline = time.monotonic() + 5.0
    while True:
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            break
        except BlockingIOError:
            if time.monotonic() >= deadline:
                sys.exit(1)
            time.sleep(0.01)

    if op == "release":
        try:
            lst = os.lstat(lock)
            if not os.path.islink(lock) and lst.st_uid == uid and os.path.isfile(lock):
                with open(lock, "r", encoding="utf-8", errors="replace") as fh:
                    if fh.read().strip() == token:
                        os.unlink(lock)
        except OSError:
            pass
        sys.exit(0)

    if op != "acquire":
        sys.exit(1)

    if os.path.islink(lock):
        sys.exit(1)
    try:
        tmp_fd, tmp_path = tempfile.mkstemp(prefix=".lock.", dir=base)
    except OSError:
        sys.exit(1)
    try:
        os.write(tmp_fd, (token + "\n").encode("utf-8"))
        os.close(tmp_fd)
        tmp_fd = -1
        try:
            os.link(tmp_path, lock)
            sys.exit(0)
        except FileExistsError:
            pass
        try:
            lst = os.lstat(lock)
        except FileNotFoundError:
            try:
                os.link(tmp_path, lock)
                sys.exit(0)
            except OSError:
                sys.exit(1)
        if os.path.islink(lock):
            sys.exit(1)
        if (time.time() - lst.st_mtime) <= 30 or owner_live(lock):
            sys.exit(1)
        if os.path.isdir(lock):
            trash = tempfile.mkdtemp(prefix=".stale.", dir=base)
            try:
                os.rename(lock, os.path.join(trash, "lock"))
            finally:
                shutil.rmtree(trash, ignore_errors=True)
        else:
            os.unlink(lock)
        os.link(tmp_path, lock)
        sys.exit(0)
    except OSError:
        sys.exit(1)
    finally:
        if tmp_fd >= 0:
            try:
                os.close(tmp_fd)
            except OSError:
                pass
        try:
            os.unlink(tmp_path)
        except OSError:
            pass
finally:
    try:
        os.close(fd)
    except OSError:
        pass
PY
}

fm_git_fixture_lock_acquire_locked() {  # <base> <token>
  local base=$1 token=$2 tmp now mtime trash
  [ ! -L "$base/lock" ] || return 1
  tmp=$(mktemp "$base/.lock.XXXXXX" 2>/dev/null) || return 1
  if ! printf '%s\n' "$token" > "$tmp" 2>/dev/null; then
    rm -f "$tmp" 2>/dev/null || true
    return 1
  fi
  if ln "$tmp" "$base/lock" 2>/dev/null; then
    rm -f "$tmp" 2>/dev/null || true
    return 0
  fi
  if [ -L "$base/lock" ]; then
    rm -f "$tmp" 2>/dev/null || true
    return 1
  fi
  if [ -e "$base/lock" ]; then
    mtime=$(fm_git_fixture_mtime "$base/lock")
    now=$(date +%s)
    if [ $((now - mtime)) -le 30 ] || fm_git_fixture_lock_owner_live "$base"; then
      rm -f "$tmp" 2>/dev/null || true
      return 1
    fi
    if [ -d "$base/lock" ]; then
      if ! trash=$(mktemp -d "$base/.stale.XXXXXX" 2>/dev/null); then
        rm -f "$tmp" 2>/dev/null || true
        return 1
      fi
      if ! mv "$base/lock" "$trash/lock" 2>/dev/null; then
        rm -rf "${trash:?}" 2>/dev/null || true
        rm -f "$tmp" 2>/dev/null || true
        return 1
      fi
      rm -rf "${trash:?}" 2>/dev/null || true
    else
      rm -f "$base/lock" 2>/dev/null || { rm -f "$tmp" 2>/dev/null || true; return 1; }
    fi
  fi
  if ln "$tmp" "$base/lock" 2>/dev/null; then
    rm -f "$tmp" 2>/dev/null || true
    return 0
  fi
  rm -f "$tmp" 2>/dev/null || true
  return 1
}

fm_git_fixture_lock_release_locked() {  # <base> <token>
  local base=$1 token=$2 current=''
  if fm_git_fixture_file_ok "$base/lock"; then
    current=$(cat "$base/lock" 2>/dev/null) || current=''
    if [ "$current" = "$token" ]; then
      rm -f "$base/lock" 2>/dev/null || true
    fi
  fi
  return 0
}

# Acquire $base/lock atomically (hardlink with owner record already written)
# under a kernel-managed flock on $base/.lock.gate.
fm_git_fixture_lock_try_acquire() {  # <base>; sets fm_git_fixture_lock_token
  local base=$1 my_pid token gate
  fm_git_fixture_set_pid || return 1
  my_pid=$fm_git_fixture_pid_val
  fm_git_fixture_lock_token=
  gate=$base/.lock.gate
  if [ -L "$base/lock" ] || [ -L "$gate" ]; then
    return 1
  fi
  token="$my_pid:$(date +%s).$RANDOM$RANDOM"
  if command -v flock >/dev/null 2>&1; then
    if (
      flock -w 5 9 || exit 1
      fm_git_fixture_file_ok "$gate" || exit 1
      fm_git_fixture_lock_acquire_locked "$base" "$token"
    ) 9>>"$gate"; then
      fm_git_fixture_lock_token=$token
      return 0
    fi
    return 1
  fi
  if command -v python3 >/dev/null 2>&1; then
    if fm_git_fixture_lock_python acquire "$base" "$token"; then
      fm_git_fixture_lock_token=$token
      return 0
    fi
    return 1
  fi
  return 1
}

fm_git_fixture_lock_release() {  # <base> <token>
  local base=$1 token=$2 gate
  [ -n "$token" ] || return 1
  gate=$base/.lock.gate
  [ ! -L "$gate" ] || return 0
  if command -v flock >/dev/null 2>&1; then
    (
      flock -w 5 9 || exit 1
      fm_git_fixture_file_ok "$gate" || exit 1
      fm_git_fixture_lock_release_locked "$base" "$token"
    ) 9>>"$gate"
    return 0
  fi
  if command -v python3 >/dev/null 2>&1; then
    fm_git_fixture_lock_python release "$base" "$token" || true
  fi
  return 0
}

fm_git_fixture_seed_repo() {  # <dest>
  unset GIT_AUTHOR_DATE GIT_COMMITTER_DATE \
    GIT_CONFIG_SYSTEM GIT_CONFIG_COUNT GIT_CONFIG_PARAMETERS \
    GIT_TEMPLATE_DIR GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR \
    GIT_NAMESPACE
  GIT_CONFIG_GLOBAL=/dev/null \
    GIT_CONFIG_NOSYSTEM=1 \
    GIT_AUTHOR_NAME='Firstmate Tests' \
    GIT_AUTHOR_EMAIL='tests@example.invalid' \
    GIT_COMMITTER_NAME='Firstmate Tests' \
    GIT_COMMITTER_EMAIL='tests@example.invalid' \
    fm_git_init_commit_direct "$1"
}

# Build and validate a fresh template in $base/work.<pid>, then publish
# it: any old repo is moved aside rather than deleted in place, and
# readme, recipe, and ready land through temp files plus mv -f.
fm_git_fixture_seed_and_publish() {  # <base> <repo>
  local base=$1 repo=$2 work old my_pid
  fm_git_fixture_set_pid || return 1
  my_pid=$fm_git_fixture_pid_val
  work=$base/work.$my_pid
  old=$base/old.$my_pid
  if [ -L "$work" ]; then
    return 1
  fi
  rm -rf "${work:?}" || return 1
  mkdir -p "$work" || return 1
  if ! ( fm_git_fixture_seed_repo "$work/fixture" ); then
    rm -rf "${work:?}"
    return 1
  fi
  cp "$work/fixture/README.md" "$work/readme" || { rm -rf "${work:?}"; return 1; }
  printf '%s\n' "$FM_GIT_FIXTURE_RECIPE" > "$work/recipe" || { rm -rf "${work:?}"; return 1; }
  cp "$work/fixture/.git/refs/heads/main" "$work/ready" || { rm -rf "${work:?}"; return 1; }
  if ! fm_git_fixture_repo_ok "$work/fixture" "$work"; then
    rm -rf "${work:?}"
    return 1
  fi
  if [ -e "$repo" ] || [ -L "$repo" ]; then
    rm -rf "${old:?}" || { rm -rf "${work:?}"; return 1; }
    mv "$repo" "$old" || { rm -rf "${work:?}"; return 1; }
    rm -rf "${old:?}" || { rm -rf "${work:?}"; return 1; }
  fi
  mv "$work/fixture" "$repo" || { rm -rf "${work:?}"; return 1; }
  cp "$repo/README.md" "$base/.readme.$my_pid" || { rm -rf "${work:?}"; return 1; }
  mv -f "$base/.readme.$my_pid" "$base/readme" || { rm -rf "${work:?}"; return 1; }
  printf '%s\n' "$FM_GIT_FIXTURE_RECIPE" > "$base/.recipe.$my_pid" || { rm -rf "${work:?}"; return 1; }
  mv -f "$base/.recipe.$my_pid" "$base/recipe" || { rm -rf "${work:?}"; return 1; }
  cp "$repo/.git/refs/heads/main" "$base/.ready.$my_pid" || { rm -rf "${work:?}"; return 1; }
  mv -f "$base/.ready.$my_pid" "$base/ready" || { rm -rf "${work:?}"; return 1; }
  rm -rf "${work:?}"
  fm_git_fixture_repo_ok "$repo" "$base"
}

fm_git_fixture_ensure_template() {
  local base repo lock_token seed_rc i
  if [ -n "${FM_GIT_FIXTURE_TEMPLATE:-}" ] && fm_git_fixture_template_ok "$FM_GIT_FIXTURE_TEMPLATE"; then
    return 0
  fi
  FM_GIT_FIXTURE_TEMPLATE=
  base=$(fm_git_fixture_cache_base)
  repo=$base/repo
  if fm_git_fixture_template_ok "$repo"; then
    FM_GIT_FIXTURE_TEMPLATE=$repo
    return 0
  fi
  if [ -L "$base" ]; then
    return 1
  fi
  mkdir -p "$base" 2>/dev/null || return 1
  fm_git_fixture_base_ok "$base" || return 1
  i=0
  while [ "$i" -lt 200 ]; do
    if fm_git_fixture_template_ok "$repo"; then
      FM_GIT_FIXTURE_TEMPLATE=$repo
      return 0
    fi
    fm_git_fixture_base_ok "$base" || return 1
    if [ -L "$base/lock" ]; then
      return 1
    fi
    if fm_git_fixture_lock_try_acquire "$base"; then
      lock_token=$fm_git_fixture_lock_token
      seed_rc=0
      if ! fm_git_fixture_template_ok "$repo"; then
        fm_git_fixture_seed_and_publish "$base" "$repo" || seed_rc=1
      fi
      fm_git_fixture_lock_release "$base" "$lock_token"
      [ "$seed_rc" -eq 0 ] || return 1
      if fm_git_fixture_template_ok "$repo"; then
        FM_GIT_FIXTURE_TEMPLATE=$repo
        return 0
      fi
      return 1
    fi
    sleep 0.05
    i=$((i + 1))
  done
  fm_git_fixture_template_ok "$repo" || return 1
  FM_GIT_FIXTURE_TEMPLATE=$repo
}

fm_git_fixture_dir_nonempty() {  # <dir>
  [ -n "$(find "$1" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" ]
}

fm_git_fixture_copy() {  # <template> <staging>
  local template=$1 staging=$2
  if [ "${FM_GIT_FIXTURE_COPY:-}" != portable ] && [ "$(uname -s)" = Darwin ]; then
    if cp -cR "$template/." "$staging/" 2>/dev/null; then
      return 0
    fi
    find "$staging" -mindepth 1 -delete 2>/dev/null || true
  fi
  cp -a "$template/." "$staging/"
}

fm_git_fixture_caller_has_git_overrides() {
  [ "${GIT_CONFIG_NOSYSTEM:-}" != 1 ] && return 0
  [ "${GIT_CONFIG_GLOBAL:-}" != /dev/null ] && return 0
  [ -n "${GIT_CONFIG_SYSTEM:-}${GIT_CONFIG_COUNT:-}${GIT_CONFIG_PARAMETERS:-}${GIT_TEMPLATE_DIR:-}${GIT_DIR:-}${GIT_WORK_TREE:-}${GIT_INDEX_FILE:-}${GIT_COMMON_DIR:-}${GIT_NAMESPACE:-}" ] && return 0
  [ -n "${GIT_DEFAULT_HASH:-}${GIT_DEFAULT_REF_FORMAT:-}${GIT_OBJECT_DIRECTORY:-}${GIT_ALTERNATE_OBJECT_DIRECTORIES:-}${GIT_INDEX_VERSION:-}${GIT_QUARANTINE_PATH:-}" ] && return 0
  return 1
}

fm_git_fixture_needs_porcelain_commit() {  # <repo>
  local hook
  if grep -E -q '^[[:space:]]*gpgsign[[:space:]]*=[[:space:]]*true' "$1/.git/config" 2>/dev/null; then
    return 0
  fi
  for hook in "$1"/.git/hooks/pre-commit "$1"/.git/hooks/prepare-commit-msg \
    "$1"/.git/hooks/commit-msg "$1"/.git/hooks/post-commit; do
    [ -f "$hook" ] && [ -x "$hook" ] && return 0
  done
  return 1
}

# True when a fresh commit would record the same author and committer name and
# email the template was built with. A different name or email needs a new
# commit object; the tree stays the template's. Dates alone do not.
fm_git_fixture_identity_is_template() {
  local author_name author_email committer_name committer_email
  author_name=${GIT_AUTHOR_NAME-Firstmate Tests}
  author_email=${GIT_AUTHOR_EMAIL-tests@example.invalid}
  committer_name=${GIT_COMMITTER_NAME-Firstmate Tests}
  committer_email=${GIT_COMMITTER_EMAIL-tests@example.invalid}
  [ "$author_name" = "Firstmate Tests" ] && [ "$author_email" = "tests@example.invalid" ] \
    && [ "$committer_name" = "Firstmate Tests" ] && [ "$committer_email" = "tests@example.invalid" ]
}

fm_git_fixture_rewrite_identity() {  # <repo>
  local dir=$1 tree commit
  tree=$(fm_git_fixture_git "$dir" rev-parse 'HEAD^{tree}') || return 1
  commit=$(fm_git_fixture_git "$dir" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' \
    commit-tree "$tree" -m initial) || return 1
  fm_git_fixture_git "$dir" update-ref refs/heads/main "$commit"
}

fm_git_init_commit_from_template() {  # <empty-dir>
  local dir=$1 parent staging template_base staging_base
  if fm_git_fixture_caller_has_git_overrides; then
    return 1
  fi
  fm_git_fixture_ensure_template || return 1
  if fm_git_fixture_needs_porcelain_commit "$FM_GIT_FIXTURE_TEMPLATE"; then
    return 1
  fi
  parent=$(dirname -- "$dir")
  staging=$(mktemp -d "$parent/.fm-git-fixture.XXXXXX") || return 1
  if ! fm_git_fixture_copy "$FM_GIT_FIXTURE_TEMPLATE" "$staging"; then
    rm -rf "${staging:?}"
    return 1
  fi
  # Revalidate the copy before touching identity or the destination: a
  # torn or poisoned copy falls back to a direct init instead of publishing.
  template_base=$(dirname -- "$FM_GIT_FIXTURE_TEMPLATE")
  if ! fm_git_fixture_repo_ok "$staging" "$template_base"; then
    rm -rf "${staging:?}"
    return 1
  fi
  if ! fm_git_fixture_identity_is_template; then
    if ! fm_git_fixture_rewrite_identity "$staging"; then
      rm -rf "${staging:?}"
      return 1
    fi
  fi
  staging_base=${staging##*/}
  # GNU mv -T replaces the empty destination in one rename and never
  # nests, without needing rmdir first. Where -T is unsupported (BSD mv),
  # it fails with the staging untouched and the rmdir+mv path below runs.
  if mv -T "$staging" "$dir" 2>/dev/null; then
    if [ ! -e "$dir/$staging_base" ] && [ ! -L "$dir/$staging_base" ] && [ -d "$dir/.git" ]; then
      return 0
    fi
    if [ -e "$dir/$staging_base" ] || [ -L "$dir/$staging_base" ]; then
      rm -rf "${dir:?}/${staging_base:?}"
    fi
    return 1
  fi
  if [ ! -e "$staging" ] && [ ! -L "$staging" ]; then
    if [ ! -e "$dir" ] && [ ! -L "$dir" ]; then
      mkdir -p "$dir" 2>/dev/null || true
    fi
    return 1
  fi
  if ! rmdir "$dir" 2>/dev/null; then
    rm -rf "${staging:?}"
    return 1
  fi
  if ! mv "$staging" "$dir" 2>/dev/null; then
    if [ -e "$staging" ] || [ -L "$staging" ]; then
      rm -rf "${staging:?}" 2>/dev/null || true
    fi
    if [ ! -e "$dir" ] && [ ! -L "$dir" ]; then
      mkdir -p "$dir" 2>/dev/null || true
    fi
    return 1
  fi
  # A destination recreated between rmdir and mv receives the staging as a
  # nested directory instead of as itself; drop the nest and fall back.
  if [ -e "$dir/$staging_base" ] || [ -L "$dir/$staging_base" ]; then
    rm -rf "${dir:?}/${staging_base:?}"
    return 1
  fi
  [ -d "$dir/.git" ] || return 1
  return 0
}

fm_git_init_commit() {
  local dir=$1
  mkdir -p "$dir" || return 1
  if fm_git_fixture_dir_nonempty "$dir"; then
    fm_git_init_commit_direct "$dir"
    return
  fi
  if ! fm_git_init_commit_from_template "$dir"; then
    fm_git_init_commit_direct "$dir"
  fi
}

# fm_git_add_origin <repo> <bare>: clone <repo> bare into <bare> and register it
# as <repo>'s origin via a file:// URL (so later clones resolve an absolute path).
fm_git_add_origin() {
  local repo=$1 remote=$2 remote_abs
  git clone --quiet --bare "$repo" "$remote"
  remote_abs=$(cd "$remote" && pwd)
  git -C "$repo" remote add origin "file://$remote_abs"
}

# fm_git_worktree <repo> <worktree> <branch>: initialize <repo> with one commit
# and a local bare origin, then add a worktree on a fresh branch.
fm_git_worktree() {
  local repo=$1 worktree=$2 branch=$3
  fm_git_init_commit "$repo"
  fm_git_add_origin "$repo" "$repo.origin.git"
  git -C "$repo" worktree add --quiet -b "$branch" "$worktree"
}

# --- state/<id>.meta writers ------------------------------------------------

# fm_write_meta <file> <key=val> ...: write the given key=val lines to a meta
# file (truncating any prior content).
fm_write_meta() {
  local file=$1 kv
  shift
  : > "$file"
  for kv in "$@"; do
    printf '%s\n' "$kv" >> "$file"
  done
}

# fm_test_review_file <home> <target> <head> [key=value | -key ...]: write the
# exact-head non-author review file bin/fm-review-file-lib.sh reads before a
# merge of <target> (a pull request URL or local:<task-id>) at <head>, and echo
# its path. The defaults are an approving codex review of a task whose record
# holds the lines FM_TEST_AUTHOR_META lists. --meta=<file> first takes the
# author from that task record instead. key=value replaces or adds a key;
# -key drops it.
# shellcheck disable=SC2034 # The suites that source this file write it into task records.
FM_TEST_AUTHOR_META=(harness=claude model=claude-test-author)
fm_test_review_file() {
  local home=$1 target=$2 head=$3 path kv key i found author_tool=claude author_model=claude-test-author
  local author_seat=claude:default seat=codex:default tool=codex model=gpt-test-reviewer author
  shift 3
  path=$(FM_HOME="$home" bash -c '. "$1/bin/fm-pr-lib.sh" && . "$1/bin/fm-review-file-lib.sh" && fm_review_file_path "$2" "$3"' \
    _ "$ROOT" "$target" "$head") || return 1
  case "${1:-}" in
    --meta=*)
      author=$(bash -c '. "$1/bin/fm-review-file-lib.sh" && fm_review_file_author "$2" &&
        printf "%s\n%s\n%s\n" "$FM_REVIEW_FILE_AUTHOR_TOOL" "$FM_REVIEW_FILE_AUTHOR_MODEL" "$FM_REVIEW_FILE_AUTHOR_SEAT"' \
        _ "$ROOT" "${1#--meta=}") || return 1
      author_tool=$(sed -n 1p <<< "$author")
      [ -z "$(sed -n 2p <<< "$author")" ] || author_model=$(sed -n 2p <<< "$author")
      author_seat=$(sed -n 3p <<< "$author")
      [ "$author_seat" != "$seat" ] || seat=codex:reviewer
      # A task record without a model needs a reviewer on another tool.
      if [ "$author_tool" = "$tool" ]; then
        tool=droid model=glm-test-reviewer seat=droid:default
      fi
      shift
      ;;
  esac
  local -a lines=(format=fm-review-file-v1 "target=$target" "head=$head" "tool=$tool" "model=$model"
    "seat=$seat" "author_tool=$author_tool" "author_model=$author_model" "author_seat=$author_seat" verdict=APPROVE)
  for kv in "$@"; do
    case "$kv" in
      -*)
        key=${kv#-}
        for i in "${!lines[@]}"; do
          [ "${lines[$i]%%=*}" != "$key" ] || unset 'lines[i]'
        done
        ;;
      *)
        key=${kv%%=*}
        found=false
        for i in "${!lines[@]}"; do
          if [ "${lines[$i]%%=*}" = "$key" ]; then
            lines[i]=$kv
            found=true
          fi
        done
        [ "$found" = true ] || lines+=("$kv")
        ;;
    esac
  done
  mkdir -p "${path%/*}" || return 1
  printf '%s\n' "${lines[@]}" > "$path" || return 1
  printf '%s\n' "$path"
}

# fm_write_secondmate_meta <file> <home> [window] [projects] [harness]: write the
# standard kind=secondmate meta block used across the secondmate suites. Window
# defaults to firstmate:fm-<id>, projects defaults to alpha, and harness defaults
# to echo to match the common case.
fm_write_secondmate_meta() {
  local file=$1 home=$2 id window projects=${4:-alpha} harness=${5:-echo}
  id=$(basename "$file" .meta)
  window=${3:-firstmate:fm-$id}
  fm_write_meta "$file" \
    "window=$window" \
    "endpoint_task_id=$id" \
    "worktree=$home" \
    "project=$home" \
    "harness=$harness" \
    "kind=secondmate" \
    "mode=secondmate" \
    "yolo=off" \
    "home=$home" \
    "projects=$projects"
}

# --- common assertions ------------------------------------------------------

# assert_equals <expected> <actual> <msg>
assert_equals() {
  [ "$1" = "$2" ] || fail "$3 (expected '$1', got '$2')"
}

# assert_not_equals <unexpected> <actual> <msg>
assert_not_equals() {
  [ "$1" != "$2" ] || fail "$3 (unexpectedly got '$1')"
}

# assert_contains <haystack> <needle> <msg>
assert_contains() {
  case "$1" in
    *"$2"*) : ;;
    *) fail "$3 (missing: '$2')"$'\n'"--- output ---"$'\n'"$1" ;;
  esac
}

# assert_not_contains <haystack> <needle> <msg>
assert_not_contains() {
  case "$1" in
    *"$2"*) fail "$3 (unexpected: '$2')"$'\n'"--- output ---"$'\n'"$1" ;;
    *) : ;;
  esac
}

# expect_code <expected> <actual> <label>
expect_code() {
  local expected=$1 actual=$2 label=$3
  [ "$actual" = "$expected" ] || fail "$label: expected exit $expected, got $actual"
}

# assert_grep <pattern> <file> <msg>: fixed-string grep must match in <file>.
# `--` guards patterns that begin with '-' (e.g. backlog/registry lines).
assert_grep() {
  grep -F -- "$1" "$2" >/dev/null || fail "$3"
}

# assert_no_grep <pattern> <file> <msg>: fixed-string grep must NOT match.
assert_no_grep() {
  ! grep -F -- "$1" "$2" >/dev/null || fail "$3"
}

# assert_absent <path> <msg>: path must not exist.
assert_absent() {
  [ ! -e "$1" ] || fail "$2"
}

# assert_present <path> <msg>: path must exist.
assert_present() {
  [ -e "$1" ] || fail "$2"
}

# fm_test_base_path_sans <base_path> <tool...>: returns the path to a single
# curated directory that resolves every tool <base_path> would have resolved,
# except the named ones. Some hosts have real system binaries (node, orca,
# ...) sitting in BASE_PATH; a fixture that simulates a tool as missing by
# omitting it from fakebin still falls through to that host binary via
# BASE_PATH, silently defeating the simulation. Dropping whole directories
# out of BASE_PATH is not a safe fix: on a usr-merged host /bin, /sbin, and
# /usr/sbin are symlinks that collapse to the same directory as /usr/bin, so
# dropping any one of them because it resolves the excluded tool drops every
# other tool a test still needs (git, awk, sed, ...) too. Building a curated
# directory instead hides only the named tool(s). Use only at the specific
# assertions that simulate a tool as absent - every other case keeps using
# bare BASE_PATH.
fm_test_base_path_sans() {
  local base_path=$1 dir src entry name tool skip
  shift
  local tools=("$@")
  dir=$(fm_test_tmproot fm-base-path-sans) || return 1
  local dirs
  IFS=: read -ra dirs <<< "$base_path"
  for src in "${dirs[@]}"; do
    [ -d "$src" ] || continue
    for entry in "$src"/*; do
      [ -e "$entry" ] || [ -L "$entry" ] || continue
      name=${entry##*/}
      [ -e "$dir/$name" ] && continue
      skip=0
      for tool in "${tools[@]}"; do
        if [ "$name" = "$tool" ]; then
          skip=1
          break
        fi
      done
      [ "$skip" -eq 1 ] && continue
      ln -s "$entry" "$dir/$name" 2>/dev/null || true
    done
  done
  printf '%s\n' "$dir"
}
