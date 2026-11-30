#!/usr/bin/env bash
# Behavioral coverage for bin/fm-host-cleanup.sh: report measures without
# deleting, clean without --apply is a dry run, clean --apply removes only
# whole entries whose newest content is past the age limit under the
# configured roots (never a partly fresh entry, never a cache entry off the
# allowlist such as an installed runtime, never worktree files) and
# prints the worktree size report, render-launchd emits a runnable 6-hour
# LaunchAgent, a free-space reading under the target exits 3, and floor runs
# that same guarded clean only when the faked free-space reading is under
# 40 GiB.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

BASE_PATH=${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}
TMP_ROOT=$(fm_test_tmproot fm-host-cleanup)
CLEANUP="$ROOT/bin/fm-host-cleanup.sh"
FAKE=$(fm_fakebin "$TMP_ROOT")
OUT=
RC=0

cat > "$FAKE/df" <<'SH'
#!/usr/bin/env bash
target=
for arg in "$@"; do target=$arg; done
if [ "$target" = "$FM_FAKE_VOLUME" ]; then
  printf '%s\n' "Filesystem 1024-blocks Used Available Capacity Mounted"
  printf '/dev/fake 999999999 1 %s 1%% %s\n' "$FM_FAKE_DF_AVAIL" "$target"
  exit 0
fi
exec /bin/df "$@"
SH
chmod +x "$FAKE/df"

# Fixture layout under $TMP_ROOT/world (old means mtime in 2025):
#   cache/pip                     old allowlisted file entry: removed whole
#   cache/sub/new.bin             fresh entry: kept
#   cache/pre-commit/repo1/hook.py + repo1/  old, pre-commit/db.db fresh:
#                                 a structured cache that must stay intact
#   cache/uv/a/b.bin + a/ + uv/   fully old allowlisted entry: removed whole
#   cache/ms-playwright/chromium/chrome + chromium/ + ms-playwright/
#                                 fully old installed runtime, not allowlisted:
#                                 kept whole and reported as kept
#   logs/old.log                  old log entry: removed
#   workspaces/proj/wt/tracked.txt  old worktree file: never in scope
WORLD="$TMP_ROOT/world"
mkdir -p "$WORLD/cache/sub" "$WORLD/cache/ms-playwright/chromium" "$WORLD/cache/pre-commit/repo1" "$WORLD/cache/uv/a" \
  "$WORLD/logs" "$WORLD/workspaces/proj/wt" "$WORLD/state" "$WORLD/vol"
printf 'old cache bytes\n' > "$WORLD/cache/pip"
printf 'new cache bytes\n' > "$WORLD/cache/sub/new.bin"
printf 'old hook env\n' > "$WORLD/cache/pre-commit/repo1/hook.py"
printf 'fresh index\n' > "$WORLD/cache/pre-commit/db.db"
printf 'stale bytes\n' > "$WORLD/cache/uv/a/b.bin"
printf 'browser binary\n' > "$WORLD/cache/ms-playwright/chromium/chrome"
printf 'old log bytes\n' > "$WORLD/logs/old.log"
printf 'project bytes\n' > "$WORLD/workspaces/proj/wt/tracked.txt"
touch -t 202501010000 "$WORLD/cache/pip" "$WORLD/logs/old.log" "$WORLD/workspaces/proj/wt/tracked.txt" \
  "$WORLD/cache/pre-commit/repo1/hook.py" "$WORLD/cache/pre-commit/repo1" \
  "$WORLD/cache/uv/a/b.bin" "$WORLD/cache/uv/a" "$WORLD/cache/uv" \
  "$WORLD/cache/ms-playwright/chromium/chrome" "$WORLD/cache/ms-playwright/chromium" \
  "$WORLD/cache/ms-playwright"

line_for() {  # <prefix>: print the first output line starting with prefix
  printf '%s\n' "$OUT" | grep -F -- "$1" | head -n 1
}

run_cleanup() {  # <df-avail-kib> [args...]
  local avail=$1
  shift
  RC=0
  OUT=$(FM_TEST_SEAM=1 FM_CLEANUP_VOLUME="$WORLD/vol" FM_FAKE_VOLUME="$WORLD/vol" \
    FM_FAKE_DF_AVAIL="$avail" \
    FM_CLEANUP_CACHE_ROOTS="$WORLD/cache" FM_CLEANUP_LOG_ROOTS="$WORLD/logs" \
    FM_CLEANUP_WORKTREE_ROOTS="$WORLD/workspaces" FM_CLEANUP_DIR="$WORLD/state" \
    FM_CLEANUP_TARGET_GIB=100 \
    PATH="$FAKE:$BASE_PATH" bash "$CLEANUP" "$@" 2>&1) || RC=$?
}

test_report_measures_and_deletes_nothing() {
  run_cleanup 209715200 report
  [ "$RC" = 0 ] || fail "report: expected exit 0 over target, got $RC"$'\n'"$OUT"
  assert_contains "$OUT" "host-cleanup report: free_kib=209715200" "report prints the free reading"
  assert_contains "$OUT" "host-cleanup cache: root=$WORLD/cache" "report names the cache root"
  assert_contains "$(line_for "host-cleanup cache: root=$WORLD/cache ")" "old_entries=2" "report counts exactly the two fully old cache entries"
  assert_contains "$(line_for "host-cleanup logs: root=$WORLD/logs ")" "old_entries=1" "report counts the one old log entry"
  assert_contains "$(line_for "host-cleanup kept: root=$WORLD/cache ")" "entry=ms-playwright size_kib=" "report names the old runtime as kept"
  assert_contains "$(line_for "host-cleanup kept: root=$WORLD/cache ")" "reason=not-allowlisted" "report says why the runtime is kept"
  assert_contains "$OUT" "host-cleanup worktrees: root=$WORLD/workspaces/proj/wt size_kib=" "report sizes the worktree"
  assert_present "$WORLD/cache/pip" "report deletes nothing"
  pass "report measures free space, old files, and worktrees without deleting"
}

test_report_under_target_exits_3() {
  run_cleanup 1048576 report
  assert_equals "3" "$RC" "one GiB free against a 100 GiB target exits 3"
  assert_contains "$OUT" "under the 100 GiB target" "the under-target state is stated, not hidden"
  pass "an under-target reading exits 3 and says why"
}

test_report_unreadable_free_reading_exits_3() {
  run_cleanup bogus report
  assert_equals "3" "$RC" "an unreadable free-space reading exits 3, never success"
  assert_contains "$OUT" "free_gib=unknown" "the unreadable reading is printed as unknown"
  run_cleanup bogus clean
  assert_equals "3" "$RC" "clean with an unreadable free-space reading exits 3"
  pass "an unreadable free-space reading exits 3 instead of looking healthy"
}

test_clean_dry_run_deletes_nothing() {
  run_cleanup 209715200 clean
  [ "$RC" = 0 ] || fail "dry run: expected exit 0, got $RC"$'\n'"$OUT"
  assert_contains "$OUT" "mode=dry-run" "clean without --apply is a dry run"
  assert_contains "$(line_for "host-cleanup clean: root=$WORLD/cache ")" "old_entries=2 " "dry run counts the same two old cache entries as report"
  assert_contains "$(line_for "host-cleanup clean: root=$WORLD/cache ")" "remaining_old_entries=2" "dry run leaves the old entries counted"
  assert_present "$WORLD/cache/uv/a/b.bin" "dry run keeps the fully old entry"
  assert_present "$WORLD/cache/pip" "dry run keeps the old cache file"
  assert_contains "$OUT" "host-cleanup worktrees: root=$WORLD/workspaces/proj/wt size_kib=" "dry run prints the worktree size report"
  assert_present "$WORLD/logs/old.log" "dry run keeps the old log file"
  pass "clean without --apply deletes nothing"
}

test_clean_apply_deletes_only_old_cache_and_logs() {
  run_cleanup 209715200 clean --apply
  [ "$RC" = 0 ] || fail "apply: expected exit 0, got $RC"$'\n'"$OUT"
  assert_contains "$OUT" "mode=apply" "apply mode is named in the output"
  assert_absent "$WORLD/cache/pip" "the old cache file is deleted"
  assert_absent "$WORLD/logs/old.log" "the old log file is deleted"
  assert_present "$WORLD/cache/sub/new.bin" "a fresh cache file survives"
  assert_absent "$WORLD/cache/uv" "a fully old entry is removed whole"
  assert_present "$WORLD/cache/pre-commit/repo1/hook.py" "an old file inside a partly fresh entry survives"
  assert_present "$WORLD/cache/pre-commit/db.db" "the fresh index of that entry survives"
  assert_present "$WORLD/cache/ms-playwright/chromium/chrome" "a fully old installed runtime that is not allowlisted survives whole"
  assert_contains "$(line_for "host-cleanup kept: root=$WORLD/cache ")" "entry=ms-playwright size_kib=" "apply names the kept runtime"
  assert_contains "$(line_for "host-cleanup clean: root=$WORLD/cache ")" "remaining_old_entries=0" "apply leaves no old cache entry behind"
  assert_present "$WORLD/workspaces/proj/wt/tracked.txt" "an old worktree file is never in scope"
  assert_contains "$OUT" "host-cleanup worktrees: root=$WORLD/workspaces/proj/wt size_kib=" "the scheduled apply run prints the worktree size report"
  assert_grep "clean free_before_kib=209715200 free_after_kib=209715200" "$WORLD/state/cleanup.log" "apply appends the before/after line"
  pass "clean --apply removes only whole old cache and log entries and logs the run"
}

npm_home() {  # <home> <index-age: old|fresh>: build a default-root npm cache
  local home=$1
  mkdir -p "$home/.npm/_cacache/content-v2/sha512/ab" "$home/.npm/_cacache/index-v5/cd" "$home/vol"
  printf 'blob\n' > "$home/.npm/_cacache/content-v2/sha512/ab/blob"
  printf 'index\n' > "$home/.npm/_cacache/index-v5/cd/entry"
  touch -t 202501010000 "$home/.npm/_cacache/content-v2/sha512/ab/blob" \
    "$home/.npm/_cacache/content-v2/sha512/ab" "$home/.npm/_cacache/content-v2/sha512" \
    "$home/.npm/_cacache/content-v2"
  if [ "$2" = old ]; then
    touch -t 202501010000 "$home/.npm/_cacache/index-v5/cd/entry" \
      "$home/.npm/_cacache/index-v5/cd" "$home/.npm/_cacache/index-v5" "$home/.npm/_cacache"
  fi
}

run_default_roots() {  # <home> [args...]: run with the default roots under home
  local home=$1
  shift
  RC=0
  OUT=$(env -u FM_CLEANUP_CACHE_ROOTS -u FM_CLEANUP_LOG_ROOTS -u FM_CLEANUP_WORKTREE_ROOTS \
    -u FM_CLEANUP_DIR -u XDG_STATE_HOME HOME="$home" \
    FM_TEST_SEAM=1 FM_CLEANUP_VOLUME="$home/vol" FM_FAKE_VOLUME="$home/vol" \
    FM_FAKE_DF_AVAIL=209715200 FM_CLEANUP_TARGET_GIB=100 \
    PATH="$FAKE:$BASE_PATH" bash "$CLEANUP" "$@" 2>&1) || RC=$?
}

test_clean_lists_each_root_once() {
  local world="$TMP_ROOT/scan" spy="$TMP_ROOT/scan-bin" log="$TMP_ROOT/scan.log" mode count args
  mkdir -p "$spy"
  cat > "$spy/find" <<'SH'
#!/usr/bin/env bash
if [ "$2" = -mindepth ] && [ "$3" = 1 ]; then printf '%s\n' "$1" >> "$FM_FIND_LOG"; fi
exec /usr/bin/find "$@"
SH
  chmod +x "$spy/find"
  for mode in dry-run apply; do
    args=(clean)
    [ "$mode" = apply ] && args+=(--apply)
    rm -rf "$world"
    mkdir -p "$world/cache/fresh" "$world/logs" "$world/state" "$world/vol"
    printf 'old\n' > "$world/cache/pip"
    printf 'new\n' > "$world/cache/fresh/new.bin"
    touch -t 202501010000 "$world/cache/pip"
    : > "$log"
    RC=0
    OUT=$(FM_TEST_SEAM=1 FM_CLEANUP_VOLUME="$world/vol" FM_FAKE_VOLUME="$world/vol" \
      FM_FAKE_DF_AVAIL=209715200 FM_FIND_LOG="$log" \
      FM_CLEANUP_CACHE_ROOTS="$world/cache" FM_CLEANUP_LOG_ROOTS="$world/logs" \
      FM_CLEANUP_WORKTREE_ROOTS="$world/none" FM_CLEANUP_DIR="$world/state" \
      FM_CLEANUP_TARGET_GIB=100 \
      PATH="$spy:$FAKE:$BASE_PATH" bash "$CLEANUP" "${args[@]}" 2>&1) || RC=$?
    [ "$RC" = 0 ] || fail "$mode clean: expected exit 0, got $RC"$'\n'"$OUT"
    count=$(grep -cxF "$world/cache" "$log" || true)
    assert_equals "1" "$count" "$mode clean lists the cache root's entries once"
  done
  assert_contains "$(printf '%s\n' "$OUT" | grep -F "root=$world/cache ")" "old_entries=1 old_kib=" "the apply pass counts the one old entry"
  assert_contains "$(printf '%s\n' "$OUT" | grep -F "root=$world/cache ")" "remaining_old_entries=0" "the apply pass reports it gone without a rescan"
  assert_absent "$world/cache/pip" "the old entry is deleted"
  assert_present "$world/cache/fresh/new.bin" "the fresh entry is kept"
  pass "clean walks each root once per run"
}

test_npm_cacache_is_one_entry_under_default_roots() {
  local fresh="$TMP_ROOT/home-fresh" old="$TMP_ROOT/home-old"
  npm_home "$fresh" fresh
  run_default_roots "$fresh" clean --apply
  [ "$RC" = 0 ] || fail "npm fresh index: expected exit 0, got $RC"$'\n'"$OUT"
  assert_present "$fresh/.npm/_cacache/content-v2/sha512/ab/blob" "old npm content survives while its index is fresh"
  assert_present "$fresh/.npm/_cacache/index-v5/cd/entry" "the fresh npm index survives"
  npm_home "$old" old
  run_default_roots "$old" clean --apply
  [ "$RC" = 0 ] || fail "npm fully old: expected exit 0, got $RC"$'\n'"$OUT"
  assert_absent "$old/.npm/_cacache" "a fully old npm cache is removed whole"
  pass "npm's _cacache is judged and removed as one whole entry under the default roots"
}

test_report_sizes_each_worktree_under_default_roots() {
  local home="$TMP_ROOT/home-worktrees"
  mkdir -p "$home/vol" "$home/orca/workspaces/proj/big" "$home/orca/workspaces/proj/small" \
    "$home/.no-mistakes/worktrees/repo1/run1" "$home/orca/workspaces/flat/bin" "$home/orca/workspaces/flat/node_modules"
  printf 'gitdir: elsewhere\n' > "$home/orca/workspaces/flat/.git"
  printf 'x\n' > "$home/orca/workspaces/flat/bin/tool"
  head -c 204800 /dev/zero > "$home/orca/workspaces/proj/big/blob"
  printf 'x\n' > "$home/orca/workspaces/proj/small/file"
  printf 'x\n' > "$home/.no-mistakes/worktrees/repo1/run1/file"
  run_default_roots "$home" report
  [ "$RC" = 0 ] || fail "worktree report: expected exit 0, got $RC"$'\n'"$OUT"
  local big small proj
  big=$(line_for "host-cleanup worktrees: root=$home/orca/workspaces/proj/big ")
  small=$(line_for "host-cleanup worktrees: root=$home/orca/workspaces/proj/small ")
  proj=$(line_for "host-cleanup worktrees: root=$home/orca/workspaces/proj ")
  [ -n "$big" ] || fail "each Orca worktree gets its own size line"$'\n'"$OUT"
  [ -n "$small" ] || fail "a sibling Orca worktree gets its own size line"$'\n'"$OUT"
  [ -z "$proj" ] || fail "the project directory is not reported as one worktree: $proj"
  big=${big##*size_kib=}
  small=${small##*size_kib=}
  [ "$big" -ge 200 ] && [ "$small" -lt 200 ] || fail "the large worktree is told apart from the small one: big=$big small=$small"
  assert_contains "$OUT" "host-cleanup worktrees: root=$home/.no-mistakes/worktrees/repo1/run1 size_kib=" "pipeline run worktrees are reported by default"
  local flat
  flat=$(printf '%s\n' "$OUT" | grep -cF "host-cleanup worktrees: root=$home/orca/workspaces/flat" || true)
  assert_equals "1" "$flat" "a worktree directly under the root gets exactly one line"
  assert_contains "$OUT" "host-cleanup worktrees: root=$home/orca/workspaces/flat size_kib=" "that one line names the worktree itself, not its subdirectories"
  assert_present "$home/orca/workspaces/proj/big/blob" "the worktree report deletes nothing"
  pass "report sizes each worktree two levels under the default Orca and pipeline roots"
}

test_render_launchd_runs_clean_apply_every_six_hours() {
  local plist="$TMP_ROOT/cleanup.plist" home="$TMP_ROOT/launchd-home"
  mkdir -p "$home/vol" "$home/orca/workspaces/proj/wt" "$home/state"
  HOME="$home" FM_CLEANUP_DIR="$home/state" PATH="$FAKE:$BASE_PATH" bash "$CLEANUP" render-launchd > "$plist" \
    || fail "render-launchd failed"
  FM_TEST_SEAM=1 FM_CLEANUP_VOLUME="$home/vol" FM_FAKE_VOLUME="$home/vol" FM_FAKE_DF_AVAIL=209715200 \
    python3 - "$plist" "$CLEANUP" "$home" <<'PY' || fail "rendered cleanup plist must run clean --apply every 6 h, logged"
import os, plistlib, subprocess, sys
with open(sys.argv[1], 'rb') as f:
    p = plistlib.load(f)
home = sys.argv[3]
assert p['Label'].startswith('dev.firstmate.host-cleanup-'), p['Label']
assert p['ProgramArguments'] == ['/bin/bash', sys.argv[2], 'clean', '--apply'], p['ProgramArguments']
assert p['StartInterval'] == 21600 and p['RunAtLoad'] is True, p
assert 'KeepAlive' not in p
log = os.path.join(home, 'state', 'cleanup-run.log')
assert p['StandardOutPath'] == log and p['StandardErrorPath'] == log, p
env = dict(os.environ, **p['EnvironmentVariables'])
assert env['HOME'] == home
out = subprocess.run(p['ProgramArguments'], env=env, cwd='/', capture_output=True, text=True, timeout=60)
assert out.returncode == 0, out
assert 'host-cleanup worktrees: root=%s/orca/workspaces/proj/wt ' % home in out.stdout, out.stdout
PY
  pass "render-launchd emits a 6-hour LaunchAgent whose logged run carries the worktree report"
}

seed_floor_world() {  # <world>: old allowlisted cache, fresh file, old runtime, old log, worktree
  local world=$1
  rm -rf "$world"
  mkdir -p "$world/cache/keep" "$world/cache/ms-playwright" "$world/logs" \
    "$world/workspaces/proj/wt" "$world/state" "$world/vol"
  printf 'old cache bytes\n' > "$world/cache/pip"
  printf 'fresh cache bytes\n' > "$world/cache/keep/new.bin"
  printf 'browser binary\n' > "$world/cache/ms-playwright/chrome"
  printf 'old log bytes\n' > "$world/logs/old.log"
  printf 'project bytes\n' > "$world/workspaces/proj/wt/tracked.txt"
  touch -t 202501010000 "$world/cache/pip" "$world/logs/old.log" \
    "$world/cache/ms-playwright/chrome" "$world/cache/ms-playwright" \
    "$world/workspaces/proj/wt/tracked.txt"
}

run_floor() {  # <world> <df-avail-kib> [args...]: floor against that world
  local world=$1 avail=$2
  shift 2
  RC=0
  OUT=$(FM_TEST_SEAM=1 FM_CLEANUP_VOLUME="$world/vol" FM_FAKE_VOLUME="$world/vol" \
    FM_FAKE_DF_AVAIL="$avail" \
    FM_CLEANUP_CACHE_ROOTS="$world/cache" FM_CLEANUP_LOG_ROOTS="$world/logs" \
    FM_CLEANUP_WORKTREE_ROOTS="$world/workspaces" FM_CLEANUP_DIR="$world/state" \
    FM_CLEANUP_TARGET_GIB=1 \
    PATH="$FAKE:$BASE_PATH" bash "$CLEANUP" floor "$@" 2>&1) || RC=$?
}

test_floor_skips_at_or_above_40_gib() {
  local world="$TMP_ROOT/floor-above"
  seed_floor_world "$world"
  run_floor "$world" 52428800
  [ "$RC" = 0 ] || fail "50 GiB floor: expected exit 0, got $RC"$'\n'"$OUT"
  assert_contains "$OUT" "free_kib=52428800" "a reading above 40 GiB is reported"
  assert_contains "$OUT" "floor_gib=40 action=skip reason=at-or-above" "50 GiB does not prune"
  assert_present "$world/cache/pip" "a reading above 40 GiB deletes nothing"
  run_floor "$world" 41943040
  [ "$RC" = 0 ] || fail "exact 40 GiB floor: expected exit 0, got $RC"$'\n'"$OUT"
  assert_contains "$OUT" "free_kib=41943040" "exactly 40 GiB is the reading"
  assert_contains "$OUT" "floor_gib=40 action=skip reason=at-or-above" "exactly 40 GiB does not prune"
  assert_present "$world/cache/pip" "exactly 40 GiB deletes nothing"
  assert_present "$world/logs/old.log" "exactly 40 GiB keeps the old log"
  [ ! -e "$world/state/cleanup.log" ] || fail "a skip must not write a clean log"$'\n'"$OUT"
  pass "floor deletes nothing at or above 40 GiB"
}

test_floor_prunes_only_under_40_gib() {
  local world="$TMP_ROOT/floor-under" dead
  seed_floor_world "$world"
  printf '%s\n' "$$" > "$world/state/.floor.lock"
  run_floor "$world" 20971520
  [ "$RC" = 0 ] || fail "busy floor: expected exit 0, got $RC"$'\n'"$OUT"
  assert_contains "$OUT" "action=skip reason=busy" "a live floor lock does not start a second clean"
  assert_present "$world/cache/pip" "a busy floor deletes nothing"
  rm -f "$world/state/.floor.lock"
  sleep 0.05 &
  dead=$!
  wait "$dead"
  printf '%s\n' "$dead" > "$world/state/.floor.lock"
  run_floor "$world" 20971520
  [ "$RC" = 0 ] || fail "20 GiB floor: expected exit 0, got $RC"$'\n'"$OUT"
  assert_contains "$OUT" "free_kib=20971520" "a reading under 40 GiB is reported"
  assert_contains "$OUT" "floor_gib=40 action=clean" "20 GiB runs the guarded clean"
  assert_absent "$world/cache/pip" "the old allowlisted cache entry is deleted"
  assert_absent "$world/logs/old.log" "the old log entry is deleted"
  assert_present "$world/cache/keep/new.bin" "a fresh cache entry survives"
  assert_present "$world/cache/ms-playwright/chrome" "an old runtime that is not allowlisted survives"
  assert_present "$world/workspaces/proj/wt/tracked.txt" "a worktree file is never in scope"
  assert_grep "clean free_before_kib=20971520" "$world/state/cleanup.log" "floor runs clean --apply"
  [ ! -e "$world/state/.floor.lock" ] || fail "floor releases its lock"
  seed_floor_world "$world"
  run_floor "$world" bogus
  [ "$RC" = 0 ] || fail "unreadable floor: expected exit 0, got $RC"$'\n'"$OUT"
  assert_contains "$OUT" "action=skip reason=unreadable" "an unreadable reading does not prune"
  assert_present "$world/cache/pip" "an unreadable reading deletes nothing"
  FM_CLEANUP_FLOOR_GIB=10 run_floor "$world" 20971520
  [ "$RC" = 0 ] || fail "lower floor: expected exit 0, got $RC"$'\n'"$OUT"
  assert_contains "$OUT" "floor_gib=10 action=skip reason=at-or-above" "20 GiB is above a 10 GiB floor"
  assert_present "$world/cache/pip" "a reading above the configured floor deletes nothing"
  FM_CLEANUP_FLOOR_GIB=10 run_floor "$world" 5242880
  [ "$RC" = 0 ] || fail "under configured floor: expected exit 0, got $RC"$'\n'"$OUT"
  assert_contains "$OUT" "floor_gib=10 action=clean" "5 GiB is under a 10 GiB floor"
  assert_absent "$world/cache/pip" "the configured floor runs the guarded clean"
  seed_floor_world "$world"
  FM_CLEANUP_FLOOR_GIB=0 run_floor "$world" 20971520
  assert_equals "2" "$RC" "a zero floor is a usage error"
  assert_present "$world/cache/pip" "a zero floor deletes nothing"
  FM_CLEANUP_FLOOR_GIB=abc run_floor "$world" 20971520
  assert_equals "2" "$RC" "a non-numeric floor is a usage error"
  assert_present "$world/cache/pip" "a non-numeric floor deletes nothing"
  run_floor "$world" 20971520 extra
  assert_equals "2" "$RC" "floor with an extra argument is a usage error"
  pass "floor prunes under 40 GiB through the guarded clean and skips otherwise"
}

test_usage_errors_exit_2() {
  run_cleanup 209715200 frobnicate
  assert_equals "2" "$RC" "an unknown mode is a usage error"
  run_cleanup 209715200 clean --bogus
  assert_equals "2" "$RC" "an unknown clean flag is a usage error"
  run_cleanup 209715200 --help
  assert_equals "0" "$RC" "--help succeeds"
  assert_contains "$OUT" "fm-host-cleanup.sh report" "--help prints the header"
  assert_contains "$OUT" "FM_CLEANUP_FLOOR_GIB" "--help names the floor setting"
  pass "usage errors exit 2 and --help prints the contract"
}

fm_test_run \
  test_report_measures_and_deletes_nothing \
  test_report_under_target_exits_3 \
  test_report_unreadable_free_reading_exits_3 \
  test_clean_dry_run_deletes_nothing \
  test_clean_apply_deletes_only_old_cache_and_logs \
  test_clean_lists_each_root_once \
  test_npm_cacache_is_one_entry_under_default_roots \
  test_report_sizes_each_worktree_under_default_roots \
  test_render_launchd_runs_clean_apply_every_six_hours \
  test_floor_skips_at_or_above_40_gib \
  test_floor_prunes_only_under_40_gib \
  test_usage_errors_exit_2
