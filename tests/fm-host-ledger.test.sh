#!/usr/bin/env bash
# Behavioral coverage for bin/fm-host-ledger.sh: a sample row is appended
# with the documented columns, a second sample counts new pids against the
# first, report summarizes peaks and local worker-hours, quota-axi's
# account-wide percent remaining and pace are recorded as reported and never
# turned into a per-host token rate, microbench and limits run, render-launchd emits a runnable 60-second
# LaunchAgent whose floor prune keeps the captured cleanup roots and floor, and usage errors exit 2.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

BASE_PATH=${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}
TMP_ROOT=$(fm_test_tmproot fm-host-ledger)
LEDGER="$ROOT/bin/fm-host-ledger.sh"
FAKE=$(fm_fakebin "$TMP_ROOT")
OUT=
RC=0

cat > "$FAKE/ps" <<'SH'
#!/usr/bin/env bash
cat "$FM_FAKE_PS_FILE"
SH
chmod +x "$FAKE/ps"

cat > "$FAKE/df" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "Filesystem 1024-blocks Used Available Capacity Mounted"
printf '/dev/fake 999999999 1 %s 1%% %s\n' "${FM_FAKE_DF_AVAIL:-104857600}" "${@: -1}"
SH
chmod +x "$FAKE/df"

cat > "$FAKE/sysctl" <<'SH'
#!/usr/bin/env bash
for arg in "$@"; do
  case "$arg" in
    vm.loadavg) printf '{ 3.25 2.50 2.00 }\n' ;;
    vm.swapusage) printf 'total = 2048.00M  used = 512.50M  free = 1535.50M  (encrypted)\n' ;;
  esac
done
SH
chmod +x "$FAKE/sysctl"

# quota-axi stub: FM_FAKE_QUOTA_JSON names a file to print; unset means the
# read fails. Each call's arguments are appended to FM_FAKE_QUOTA_ARGS.
cat > "$FAKE/quota-axi" <<'SH'
#!/usr/bin/env bash
[ -z "${FM_FAKE_QUOTA_ARGS:-}" ] || printf '%s\n' "$*" >> "$FM_FAKE_QUOTA_ARGS"
[ -n "${FM_FAKE_QUOTA_JSON:-}" ] || { echo "quota-axi: vendor unreachable" >&2; exit 1; }
cat "$FM_FAKE_QUOTA_JSON"
SH
chmod +x "$FAKE/quota-axi"

run_ledger() {  # <ps-file> <ledger-dir> [args...]
  local ps_file=$1 dir=$2
  shift 2
  RC=0
  OUT=$(FM_FAKE_PS_FILE="$ps_file" FM_HOST_LEDGER_DIR="$dir" FM_HOST_LEDGER_NO_TOP=1 \
    PATH="$FAKE:$BASE_PATH" bash "$LEDGER" "$@" 2>&1) || RC=$?
}

test_sample_appends_row_and_counts_new_pids() {
  local dir="$TMP_ROOT/ledger" ps1="$TMP_ROOT/ps1" ps2="$TMP_ROOT/ps2"
  mkdir -p "$dir"
  cat > "$ps1" <<'EOF'
  100     1  10000 /sbin/launchd
  200   100   5000 /usr/local/bin/claude
  300   100   3000 /bin/bash
EOF
  cat > "$ps2" <<'EOF'
  100     1  10000 /sbin/launchd
  200   100   6000 /usr/local/bin/claude
  300   100   3000 /bin/bash
  400   300   2000 /usr/local/bin/grok
  500   300   1000 /usr/bin/timeout
EOF
  run_ledger "$ps1" "$dir" sample
  [ "$RC" = 0 ] || fail "first sample: expected exit 0, got $RC"$'\n'"$OUT"
  assert_contains "$OUT" "host-ledger: " "first sample prints its row"
  assert_contains "$OUT" "claude=1:5000" "first sample records the claude RSS"
  assert_contains "$OUT" "104857600" "first sample records free disk"
  assert_contains "$OUT" "512.50" "first sample records swap used"
  run_ledger "$ps2" "$dir" sample
  [ "$RC" = 0 ] || fail "second sample: expected exit 0, got $RC"$'\n'"$OUT"
  assert_contains "$OUT" "grok=1:2000" "second sample records the new grok worker"
  # two new pids (400, 500), both children of bash (300)
  local row new_field parents_field
  row=$(tail -n 1 "$dir"/ledger-*.tsv)
  new_field=$(printf '%s' "$row" | awk -F '\t' '{ print $4 }')
  parents_field=$(printf '%s' "$row" | awk -F '\t' '{ print $13 }')
  assert_equals "2" "$new_field" "second sample counts exactly the two new pids"
  assert_equals "bash=2" "$parents_field" "new pids are grouped under their parent"
  run_ledger "$ps2" "$dir" report --hours 1
  [ "$RC" = 0 ] || fail "report: expected exit 0, got $RC"$'\n'"$OUT"
  assert_contains "$OUT" "host-ledger report: rows=2" "report counts both rows"
  assert_contains "$OUT" "host-ledger cli: claude peak_count=1 peak_rss_kib=6000" "report keeps the peak RSS per CLI"
  pass "sample appends rows, counts new pids by parent, and report summarizes peaks"
}

# Shape captured from a live quota-axi 0.1.69 --json read (schemaVersion 5):
# effectiveAvailability entries carry scope, effectivePercentRemaining and
# pace.status; credits is null or unit "credits"; an auth failure has no
# entries; a provider that is not set up says notSetUp.
quota_json() {  # <file> <claude-all-models-pct>
  cat > "$1" <<EOF
{"schemaVersion":5,"generatedAt":"2026-11-19T23:33:48.766Z","providers":[
 {"provider":"claude","accountKeys":["default"],"plan":"max","state":{"status":"fresh","stale":false,"reused":true},
  "quotaSemantics":{"status":"known","effectiveAvailability":[
   {"scope":"all_models","status":"known","effectivePercentRemaining":$2,"boundedBy":["seven_day"],"limitingWindowIds":["seven_day"],
    "pace":{"status":"ahead","aheadWindowIds":["seven_day"],"worstReservePercentPoints":-6.9265,"worstReserveWindowId":"seven_day"},
    "runway":{"status":"projected_exhaustion","usableRunwaySeconds":189123},"selection":{"status":"known","spendPriority":-0.2845}},
   {"scope":"model:fable","status":"known","effectivePercentRemaining":35,"boundedBy":["seven_day","model:fable"],
    "pace":{"status":"mixed","aheadWindowIds":["seven_day"]}}]},
  "windows":[{"id":"seven_day","label":"week","kind":"weekly","percentRemaining":$2,"pace":{"status":"ahead","burnMultiple":1.07}}]},
 {"provider":"codex","accountKeys":["default"],"plan":"pro","state":{"status":"fresh","stale":false},
  "quotaSemantics":{"status":"known","effectiveAvailability":[
   {"scope":"all_models","status":"known","effectivePercentRemaining":0,"boundedBy":["weekly"],
    "pace":{"status":"ahead","aheadWindowIds":["weekly"]},"runway":{"status":"exhausted_now","usableRunwaySeconds":0}}]},
  "windows":[{"id":"weekly","label":"week","kind":"weekly","percentRemaining":0,"pace":{"status":"ahead","burnMultiple":1.3542}}],
  "credits":{"remaining":17325.436353,"unlimited":false,"unit":"credits"}},
 {"provider":"kimi","accountKeys":[],"state":{"status":"auth_required","stale":false,"error":"kimi_code_cli_credential_invalid"},
  "quotaSemantics":{"status":"unknown","effectiveAvailability":[]},"windows":[],"credits":null},
 {"provider":"zai","accountKeys":[],"notSetUp":true,"state":{"status":"not_set_up"},"quotaSemantics":{"status":"unknown","effectiveAvailability":[]},"windows":[]}
]}
EOF
}

age_prev_pids() {  # <ledger-dir> <seconds>: backdate the previous snapshot
  perl -e 'my $t = time - $ARGV[1]; utime $t, $t, $ARGV[0] or die "utime: $!"' "$1/prev-pids.tsv" "$2"
}

test_account_wide_quota_recorded_and_never_rated_per_host() {
  local dir="$TMP_ROOT/quota" ps="$TMP_ROOT/ps-quota" q1="$TMP_ROOT/q1.json" q2="$TMP_ROOT/q2.json"
  local args="$TMP_ROOT/quota-args" row
  mkdir -p "$dir"
  cat > "$ps" <<'EOF'
  100     1  10000 /sbin/launchd
  200   100   5000 /usr/local/bin/claude
  300   100   3000 /bin/bash
EOF
  quota_json "$q1" 40
  quota_json "$q2" 35
  FM_FAKE_QUOTA_JSON="$q1" FM_FAKE_QUOTA_ARGS="$args" run_ledger "$ps" "$dir" sample
  [ "$RC" = 0 ] || fail "first quota sample: expected exit 0, got $RC"$'\n'"$OUT"
  assert_equals "quota_account_wide" "$(head -n 1 "$dir"/ledger-*.tsv | awk -F '\t' '{ print $14 }')" \
    "the header labels the quota column account-wide"
  row=$(tail -n 1 "$dir"/ledger-*.tsv)
  assert_equals "claude/all_models=40/ahead,claude/model:fable=35/mixed,codex/all_models=0/ahead" \
    "$(printf '%s' "$row" | awk -F '\t' '{ print $14 }')" \
    "each known scope's effectivePercentRemaining and pace are recorded as quota-axi reported them"
  assert_equals "7" "$(printf '%s' "$row" | awk -F '\t' '{ print $15 }')" \
    "the seven known CLI providers without an entry (kimi failed auth among them) are unreported"
  assert_contains "$(cat "$args")" "--json" "quota-axi is read as JSON"
  assert_contains "$(cat "$args")" "--no-credential-refresh" "the read never refreshes credentials"
  assert_contains "$(cat "$args")" "--max-age" "the read reuses quota-axi's cache"
  age_prev_pids "$dir" 252
  FM_FAKE_QUOTA_JSON="$q2" run_ledger "$ps" "$dir" sample
  [ "$RC" = 0 ] || fail "second quota sample: expected exit 0, got $RC"$'\n'"$OUT"
  run_ledger "$ps" "$dir" report --hours 1
  [ "$RC" = 0 ] || fail "quota report: expected exit 0, got $RC"$'\n'"$OUT"
  assert_contains "$OUT" "host-ledger quota account-wide: claude/all_models last_pct_remaining=35 min_pct_remaining=35 last_pace=ahead" \
    "report carries the latest and lowest account-wide percent as reported"
  # one claude worker across the ~252 s second interval is 0.07 local worker-hours
  assert_contains "$OUT" "host-ledger cli: claude peak_count=1 peak_rss_kib=5000 local_worker_hours=0.07" \
    "local worker-hours are recorded next to the account-wide figures"
  assert_contains "$OUT" "host-ledger tokens_per_active_agent_hour: unreported: no per-host token source" \
    "tokens per active-agent-hour is stated as unreported"
  if printf '%s\n' "$OUT" | grep -Eq 'tokens_per_active_agent_hour[=:] *[0-9]'; then
    fail "report must never print a numeric tokens per active-agent-hour from account-wide inputs"$'\n'"$OUT"
  fi
  pass "account-wide quota is recorded as reported and never divided by local worker-hours"
}

test_gap_interval_is_unknown_and_credits_no_worker_hours() {
  local dir="$TMP_ROOT/gap" ps="$TMP_ROOT/ps-quota" row
  mkdir -p "$dir"
  run_ledger "$ps" "$dir" sample
  [ "$RC" = 0 ] || fail "first gap sample: expected exit 0, got $RC"$'\n'"$OUT"
  age_prev_pids "$dir" 108
  run_ledger "$ps" "$dir" sample
  [ "$RC" = 0 ] || fail "in-bound sample: expected exit 0, got $RC"$'\n'"$OUT"
  row=$(tail -n 1 "$dir"/ledger-*.tsv)
  case "$(printf '%s' "$row" | awk -F '\t' '{ print $5 }')" in
    1[0-2][0-9]) ;;
    *) fail "a two-minute interval is recorded, got: $row" ;;
  esac
  # eight hours of sleep: the 60 s job could not have sampled it
  age_prev_pids "$dir" 28800
  run_ledger "$ps" "$dir" sample
  [ "$RC" = 0 ] || fail "gap sample: expected exit 0, got $RC"$'\n'"$OUT"
  row=$(tail -n 1 "$dir"/ledger-*.tsv)
  assert_equals "unknown" "$(printf '%s' "$row" | awk -F '\t' '{ print $5 }')" "an eight-hour gap records interval_s as unknown"
  assert_equals "unknown" "$(printf '%s' "$row" | awk -F '\t' '{ print $6 }')" "an eight-hour gap records new_per_s as unknown"
  run_ledger "$ps" "$dir" report --hours 1
  # one claude worker over only the ~108 s in-bound interval is ~0.03 h, never the 8 h gap
  assert_contains "$OUT" "host-ledger cli: claude peak_count=1 peak_rss_kib=5000 local_worker_hours=0.03" \
    "the gap adds no local worker-hours"
  pass "a sample gap past 300 s is unknown and credits no worker-hours"
}

test_failed_quota_read_is_unreported_and_row_still_written() {
  local dir="$TMP_ROOT/quota-fail" ps="$TMP_ROOT/ps-quota" bad="$TMP_ROOT/bad.json" row
  mkdir -p "$dir"
  run_ledger "$ps" "$dir" sample
  [ "$RC" = 0 ] || fail "failed quota read: expected exit 0, got $RC"$'\n'"$OUT"
  row=$(tail -n 1 "$dir"/ledger-*.tsv)
  assert_equals "unreported" "$(printf '%s' "$row" | awk -F '\t' '{ print $14 }')" "a failed read records the quota as unreported"
  assert_equals "9" "$(printf '%s' "$row" | awk -F '\t' '{ print $15 }')" "a failed read leaves every known provider unreported"
  printf 'not json {\n' > "$bad"
  FM_FAKE_QUOTA_JSON="$bad" run_ledger "$ps" "$dir" sample
  [ "$RC" = 0 ] || fail "unparsable quota read: expected exit 0, got $RC"$'\n'"$OUT"
  row=$(tail -n 1 "$dir"/ledger-*.tsv)
  assert_equals "unreported" "$(printf '%s' "$row" | awk -F '\t' '{ print $14 }')" "an unparsable read records the quota as unreported"
  assert_equals "9" "$(printf '%s' "$row" | awk -F '\t' '{ print $15 }')" "an unparsable read leaves every known provider unreported"
  assert_equals "3" "$(wc -l < "$dir"/ledger-*.tsv | tr -d ' ')" "both samples appended their rows after the header"
  run_ledger "$ps" "$dir" report --hours 1
  assert_contains "$OUT" "host-ledger tokens_per_active_agent_hour: unreported: no per-host token source" \
    "report states tokens per active-agent-hour as unreported"
  pass "a failed or unparsable quota-axi read degrades to unreported and still appends the row"
}

test_failed_ps_read_is_unknown_and_keeps_baseline() {
  local dir="$TMP_ROOT/ps-fail" ps1="$TMP_ROOT/ps-fail-1" ps2="$TMP_ROOT/ps-fail-2" row
  mkdir -p "$dir"
  cat > "$ps1" <<'EOF'
  100     1  10000 /sbin/launchd
  200   100   5000 /usr/local/bin/claude
EOF
  cat > "$ps2" <<'EOF'
  100     1  10000 /sbin/launchd
  200   100   5000 /usr/local/bin/claude
  400   100   2000 /usr/local/bin/grok
EOF
  run_ledger "$ps1" "$dir" sample
  [ "$RC" = 0 ] || fail "baseline sample: expected exit 0, got $RC"$'\n'"$OUT"
  run_ledger "$TMP_ROOT/no-such-ps-file" "$dir" sample
  [ "$RC" = 0 ] || fail "failed ps sample: expected exit 0, got $RC"$'\n'"$OUT"
  row=$(tail -n 1 "$dir"/ledger-*.tsv)
  assert_equals "unknown" "$(printf '%s' "$row" | awk -F '\t' '{ print $4 }')" \
    "a failed ps read records new pids as unknown, never zero"
  run_ledger "$ps2" "$dir" sample
  [ "$RC" = 0 ] || fail "recovery sample: expected exit 0, got $RC"$'\n'"$OUT"
  row=$(tail -n 1 "$dir"/ledger-*.tsv)
  assert_equals "1" "$(printf '%s' "$row" | awk -F '\t' '{ print $4 }')" \
    "the next good sample still counts against the pre-failure baseline"
  pass "a failed ps read is unknown and keeps the previous baseline"
}

test_render_launchd_runs_sample_every_minute() {
  local dir="$TMP_ROOT/launchd-ledger" plist="$TMP_ROOT/ledger.plist"
  mkdir -p "$dir"
  FM_HOST_LEDGER_DIR="$dir" PATH="$FAKE:$BASE_PATH" bash "$LEDGER" render-launchd > "$plist" \
    || fail "render-launchd failed"
  FM_FAKE_PS_FILE="$TMP_ROOT/ps1" FM_HOST_LEDGER_NO_TOP=1 \
    python3 - "$plist" "$LEDGER" "$dir" <<'PY' || fail "rendered ledger plist must run sample every 60 s"
import glob, os, plistlib, subprocess, sys
with open(sys.argv[1], 'rb') as f:
    p = plistlib.load(f)
assert p['Label'].startswith('dev.firstmate.host-ledger-'), p['Label']
assert p['ProgramArguments'] == ['/bin/bash', sys.argv[2], 'sample'], p['ProgramArguments']
assert p['StartInterval'] == 60 and p['RunAtLoad'] is True, p
assert 'KeepAlive' not in p
assert p['EnvironmentVariables']['FM_HOST_LEDGER_DIR'] == sys.argv[3]
env = dict(os.environ, **p['EnvironmentVariables'])
out = subprocess.run(p['ProgramArguments'], env=env, cwd='/', capture_output=True, text=True, timeout=60)
assert out.returncode == 0, out
assert glob.glob(os.path.join(sys.argv[3], 'ledger-*.tsv')), 'no ledger row written'
PY
  pass "render-launchd emits a 60-second LaunchAgent whose command appends a ledger row"
}

test_report_without_ledger_is_honest() {
  local dir="$TMP_ROOT/empty"
  mkdir -p "$dir"
  run_ledger "$TMP_ROOT/ps1" "$dir" report
  [ "$RC" = 0 ] || fail "empty report: expected exit 0, got $RC"$'\n'"$OUT"
  assert_contains "$OUT" "no ledger files" "an empty ledger reports no files instead of zeroed peaks"
  pass "report on an empty ledger says so"
}

test_microbench_and_limits_run() {
  run_ledger "$TMP_ROOT/ps1" "$TMP_ROOT/ledger" microbench --n 3
  [ "$RC" = 0 ] || fail "microbench: expected exit 0, got $RC"$'\n'"$OUT"
  assert_contains "$OUT" "cached_binary ms_per_exec=" "microbench times the cached binary"
  assert_contains "$OUT" "fresh_script_with_write ms_per_exec=" "microbench times fresh script paths"
  assert_contains "$OUT" "bash_c_true ms_per_exec=" "microbench keeps the bash -c row"
  assert_contains "$OUT" "builtin_true_in_one_bash ms_per_exec=" "microbench times the true builtin in one bash"
  assert_contains "$OUT" "external_true_in_one_bash ms_per_exec=" "microbench times the external true in that same bash"
  run_ledger "$TMP_ROOT/ps1" "$TMP_ROOT/ledger" microbench --n 0
  assert_equals "2" "$RC" "a zero --n is a usage error, not a division by zero"
  run_ledger "$TMP_ROOT/ps1" "$TMP_ROOT/ledger" limits
  [ "$RC" = 0 ] || fail "limits: expected exit 0, got $RC"$'\n'"$OUT"
  assert_contains "$OUT" "ulimit -n:" "limits prints the shell file limit"
  pass "microbench and limits produce their readings"
}

test_sample_runs_disk_floor() {
  local high="$TMP_ROOT/floor-high" low="$TMP_ROOT/floor-low" ps="$TMP_ROOT/floor-ps" world avail
  cat > "$ps" <<'EOF'
  100     1  10000 /sbin/launchd
EOF
  for world in "$high" "$low"; do
    mkdir -p "$world/cache" "$world/logs" "$world/state" "$world/vol" "$world/wt" "$world/ledger"
    printf 'old\n' > "$world/cache/pip"
    printf 'proj\n' > "$world/wt/tracked.txt"
    touch -t 202501010000 "$world/cache/pip" "$world/wt/tracked.txt"
  done
  run_sample_floor() {  # <world> <df-avail-kib>
    world=$1 avail=$2
    RC=0
    OUT=$(FM_FAKE_PS_FILE="$ps" FM_HOST_LEDGER_DIR="$world/ledger" FM_HOST_LEDGER_NO_TOP=1 \
      FM_TEST_SEAM=1 FM_CLEANUP_VOLUME="$world/vol" FM_FAKE_VOLUME="$world/vol" \
      FM_FAKE_DF_AVAIL="$avail" \
      FM_CLEANUP_CACHE_ROOTS="$world/cache" FM_CLEANUP_LOG_ROOTS="$world/logs" \
      FM_CLEANUP_WORKTREE_ROOTS="$world/none" FM_CLEANUP_DIR="$world/state" \
      FM_CLEANUP_TARGET_GIB=1 FM_CLEANUP_FLOOR_GIB=40 \
      PATH="$FAKE:$BASE_PATH" bash "$LEDGER" sample 2>&1) || RC=$?
  }
  run_sample_floor "$high" 52428800
  [ "$RC" = 0 ] || fail "sample above floor: expected exit 0, got $RC"$'\n'"$OUT"
  assert_contains "$OUT" "52428800" "the sample records the 50 GiB reading"
  assert_present "$high/cache/pip" "a sample at 50 GiB free does not prune"
  [ ! -e "$high/state/cleanup.log" ] || fail "a sample above the floor must not clean"
  run_sample_floor "$low" 20971520
  [ "$RC" = 0 ] || fail "sample under floor: expected exit 0, got $RC"$'\n'"$OUT"
  assert_absent "$low/cache/pip" "a sample at 20 GiB free runs the guarded prune"
  assert_present "$low/wt/tracked.txt" "the sample prune does not touch files outside the cache and log roots"
  assert_grep "clean free_before_kib=20971520" "$low/state/cleanup.log" "the sample runs clean --apply"
  pass "sample runs the disk floor below 40 GiB and not above it"
}

seed_narrow_floor_home() {  # <home>: old files on the default roots and on a narrowed pair of roots
  local home=$1 mid_cache mid_log
  rm -rf "$home"
  mkdir -p "$home/Library/Caches" "$home/.cache" "$home/.npm" "$home/Library/Logs" \
    "$home/narrow" "$home/narrow-logs" "$home/state" "$home/ledger" "$home/wt"
  printf 'default cache\n' > "$home/Library/Caches/pip"
  printf 'default cache\n' > "$home/.cache/pip"
  printf 'default cache\n' > "$home/.npm/pip"
  printf 'default log\n' > "$home/Library/Logs/old.log"
  printf 'narrow cache\n' > "$home/narrow/pip"
  printf 'younger cache\n' > "$home/narrow/yarn"
  printf 'narrow log\n' > "$home/narrow-logs/old.log"
  printf 'younger log\n' > "$home/narrow-logs/recent.log"
  printf 'project\n' > "$home/wt/tracked.txt"
  touch -t 202501010000 "$home/Library/Caches/pip" "$home/.cache/pip" "$home/.npm/pip" \
    "$home/Library/Logs/old.log" "$home/narrow/pip" "$home/narrow-logs/old.log" "$home/wt/tracked.txt"
  mid_cache=$(python3 -c 'import datetime; print((datetime.datetime.now()-datetime.timedelta(days=3)).strftime("%Y%m%d%H%M"))')
  mid_log=$(python3 -c 'import datetime; print((datetime.datetime.now()-datetime.timedelta(days=10)).strftime("%Y%m%d%H%M"))')
  touch -t "$mid_cache" "$home/narrow/yarn"
  touch -t "$mid_log" "$home/narrow-logs/recent.log"
}

run_rendered_ledger_sample() {  # <home> <df-avail-kib> <floor-gib>: launchd's sample, with only the rendered environment
  local home=$1 avail=$2 floor=$3 plist="$TMP_ROOT/narrow-ledger.plist" ps="$TMP_ROOT/narrow-ps"
  printf '  100     1  10000 /sbin/launchd\n' > "$ps"
  HOME="$home" \
    FM_HOST_LEDGER_DIR="$home/ledger" \
    FM_CLEANUP_DIR="$home/state" \
    FM_CLEANUP_AGE_DAYS=1 \
    FM_CLEANUP_LOG_AGE_DAYS=3 \
    FM_CLEANUP_TARGET_GIB=3 \
    FM_CLEANUP_FLOOR_GIB="$floor" \
    FM_CLEANUP_CACHE_ROOTS="$home/narrow" \
    FM_CLEANUP_LOG_ROOTS="$home/narrow-logs" \
    FM_CLEANUP_WORKTREE_ROOTS="$home/wt" \
    PATH="$FAKE:$BASE_PATH" \
    bash "$LEDGER" render-launchd > "$plist" || fail "render-launchd failed"
  FM_FAKE_DF_AVAIL="$avail" FM_FAKE_PS_FILE="$ps" FM_HOST_LEDGER_NO_TOP=1 \
    python3 - "$plist" <<'PY' || fail "rendered ledger sample failed"
import os, plistlib, subprocess, sys
with open(sys.argv[1], 'rb') as f:
    p = plistlib.load(f)
env = dict(p['EnvironmentVariables'])
for key in ('FM_FAKE_DF_AVAIL', 'FM_FAKE_PS_FILE', 'FM_HOST_LEDGER_NO_TOP'):
    env[key] = os.environ[key]
out = subprocess.run(p['ProgramArguments'], env=env, cwd='/', capture_output=True, text=True, timeout=60)
if out.returncode != 0:
    sys.stderr.write(out.stdout + out.stderr)
    raise SystemExit(out.returncode)
PY
}

test_launchd_floor_keeps_narrowed_cleanup_roots() {
  local home="$TMP_ROOT/narrow-home"
  seed_narrow_floor_home "$home"
  run_rendered_ledger_sample "$home" 20971520 40
  assert_absent "$home/narrow/pip" "the narrowed cache root's old allowlisted entry is deleted"
  assert_absent "$home/narrow/yarn" "a 3-day-old allowlisted entry is deleted at the captured 1-day age"
  assert_absent "$home/narrow-logs/old.log" "the narrowed log root's old entry is deleted"
  assert_absent "$home/narrow-logs/recent.log" "a 10-day-old log is deleted at the captured 3-day log age"
  assert_present "$home/Library/Caches/pip" "an old allowlisted entry under ~/Library/Caches is kept"
  assert_present "$home/.cache/pip" "an old allowlisted entry under ~/.cache is kept"
  assert_present "$home/.npm/pip" "an old allowlisted entry under ~/.npm is kept"
  assert_present "$home/Library/Logs/old.log" "an old log under ~/Library/Logs is kept"
  assert_present "$home/wt/tracked.txt" "a worktree file is kept"
  assert_grep "target_gib=3" "$home/state/cleanup.log" "clean records the captured target"
  assert_absent "$home/.local/state/firstmate/host-cleanup/cleanup.log" "the prune writes the captured state directory"
  seed_narrow_floor_home "$home"
  run_rendered_ledger_sample "$home" 20971520 10
  assert_present "$home/narrow/pip" "20 GiB stays at a captured 10 GiB floor, so the narrowed cache is kept"
  assert_present "$home/Library/Caches/pip" "a floor skip leaves the default cache roots in place"
  assert_present "$home/narrow-logs/old.log" "a floor skip leaves the narrowed log in place"
  assert_absent "$home/state/cleanup.log" "a floor skip writes no clean log"
  pass "the ledger LaunchAgent prunes only the captured cleanup roots, ages, and floor"
}

test_usage_errors_exit_2() {
  run_ledger "$TMP_ROOT/ps1" "$TMP_ROOT/ledger" frobnicate
  assert_equals "2" "$RC" "an unknown mode is a usage error"
  run_ledger "$TMP_ROOT/ps1" "$TMP_ROOT/ledger" report --hours nope
  assert_equals "2" "$RC" "a non-numeric --hours is a usage error"
  run_ledger "$TMP_ROOT/ps1" "$TMP_ROOT/ledger" --help
  assert_equals "0" "$RC" "--help succeeds"
  assert_contains "$OUT" "fm-host-ledger.sh sample" "--help prints the header"
  pass "usage errors exit 2 and --help prints the contract"
}

fm_test_run \
  test_sample_appends_row_and_counts_new_pids \
  test_account_wide_quota_recorded_and_never_rated_per_host \
  test_gap_interval_is_unknown_and_credits_no_worker_hours \
  test_failed_quota_read_is_unreported_and_row_still_written \
  test_failed_ps_read_is_unknown_and_keeps_baseline \
  test_render_launchd_runs_sample_every_minute \
  test_report_without_ledger_is_honest \
  test_microbench_and_limits_run \
  test_sample_runs_disk_floor \
  test_launchd_floor_keeps_narrowed_cleanup_roots \
  test_usage_errors_exit_2
