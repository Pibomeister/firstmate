#!/usr/bin/env bash
# Behavioral coverage for bin/fm-host-audit.sh: one run writes one heartbeat
# line and one report covering disk, growth, load, memory, processes, working
# copies and stale claims; an unreadable probe reads as unknown; the run keeps
# its time budget and skips heavy scans under load; wake and page levels reach
# the wake queue and durable orders; nothing is removed.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

BASE_PATH=${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}
TMP_ROOT=$(fm_test_tmproot fm-host-audit)
AUDIT="$ROOT/bin/fm-host-audit.sh"
FAKE=$(fm_fakebin "$TMP_ROOT")
REAL_GIT=$(command -v git)
OUT=
RC=0
GIB=1048576

fm_git_identity

cat > "$FAKE/df" <<'SH'
#!/usr/bin/env bash
[ "${FM_FAKE_DF_AVAIL:-}" = fail ] && exit 1
printf '%s\n' "Filesystem 1024-blocks Used Available Capacity Mounted"
printf '/dev/fake 999999999 1 %s 1%% /\n' "$FM_FAKE_DF_AVAIL"
SH
cat > "$FAKE/sysctl" <<'SH'
#!/usr/bin/env bash
case "$*" in
  *vm.swapusage*)
    [ "${FM_FAKE_SWAP_MIB:-}" = fail ] && exit 1
    printf 'total = 99999.00M  used = %s.00M  free = 1.00M\n' "${FM_FAKE_SWAP_MIB:-100}"
    ;;
  *) exit 1 ;;
esac
SH
cat > "$FAKE/ps" <<'SH'
#!/usr/bin/env bash
case "$*" in
  *command=*)
    [ -n "${FM_FAKE_PS_FAIL:-}" ] && exit 1
    cat "$FM_FAKE_PS_TABLE"
    ;;
  *) exec /bin/ps "$@" ;;
esac
SH
# tmux: the session inventory lists only the windows named in FM_FAKE_WINDOWS.
cat > "$FAKE/tmux" <<'SH'
#!/usr/bin/env bash
case "$*" in
  *list-windows*)
    [ -n "${FM_FAKE_TMUX_FAIL:-}" ] && { echo "tmux broke" >&2; exit 1; }
    printf '%s\n' ${FM_FAKE_WINDOWS:-}
    ;;
  *pane_current_command*) printf 'claude\n' ;;
  *) exit 0 ;;
esac
SH
chmod +x "$FAKE/df" "$FAKE/sysctl" "$FAKE/ps" "$FAKE/tmux"

# --- fixture -----------------------------------------------------------------

# new_world <name>: an isolated home, ledger, worktree root and audit directory.
new_world() {
  W="$TMP_ROOT/$1"
  H="$W/home"
  mkdir -p "$H/state" "$H/data" "$H/config" "$W/ledger" "$W/workspaces" "$W/audit"
  : > "$W/ps.table"
  NOW=$(date +%s)
}

# ledger_row <age-secs> <load1> <free-gib>
ledger_row() {
  local file="$W/ledger/ledger-2099-01-01.tsv"
  [ -s "$file" ] || printf 'ts_epoch\tload1\tprocs\tnew_pids\tinterval_s\tnew_per_s\tcpu_user\tcpu_sys\tcpu_idle\tswap_used_mib\tdisk_free_kib\n' > "$file"
  printf '%s\t%s\t1\t0\t60\t0\t0\t0\t0\t0\t%s\n' "$((NOW - $1))" "$2" "$(($3 * GIB))" >> "$file"
}

# memory_record <status> [age-secs]
memory_record() {
  printf '%s\t100\t1\t1\tx\t%s\tnone\n' "$((NOW - ${2:-30}))" "$1" > "$H/state/memory-guard.tsv"
}

# healthy_world <name>: every measure readable and quiet.
healthy_world() {
  new_world "$1"
  ledger_row 21600 4 500
  ledger_row 1800 4 500
  ledger_row 60 4 500
  memory_record ok
}

# run_audit [args...]: FREE_GIB, CORES, SWAP_MIB, WINDOWS steer the fakes.
run_audit() {
  local avail=${FREE_GIB:-500}
  [ "$avail" = fail ] || avail=$((avail * GIB))
  avail=${FREE_KIB:-$avail}
  RC=0
  OUT=$(env -u TMUX -u TMUX_TMPDIR -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE -u FM_CONFIG_OVERRIDE \
    HOME="$W/user" FM_TEST_SEAM=1 FM_HOME="$H" FM_HOST_AUDIT_DIR="$W/audit" \
    FM_HOST_AUDIT_CORES="${CORES:-8}" FM_HOST_AUDIT_VOLUME="$W" \
    FM_HOST_AUDIT_MEMINFO="$W/no-meminfo" FM_HOST_LEDGER_DIR="$W/ledger" \
    FM_FAKE_DF_AVAIL="$avail" FM_FAKE_SWAP_MIB="${SWAP_MIB:-100}" \
    FM_FAKE_PS_TABLE="$W/ps.table" FM_FAKE_WINDOWS="${WINDOWS:-}" \
    FM_FAKE_TMUX_FAIL="${TMUX_FAIL:-}" FM_FAKE_PS_FAIL="${PS_FAIL:-}" \
    PATH="$FAKE:${EXTRA_PATH:+$EXTRA_PATH:}$BASE_PATH:$(dirname "$REAL_GIT")" \
    bash "$AUDIT" "$@" 2>&1) || RC=$?
}

report() { cat "$W/audit/report-latest.txt"; }
measure() { report | grep -E "^measure=$1 " | head -n 1; }
heartbeats() { cat "$W/audit/heartbeat.log" 2>/dev/null | grep -c . || true; }
wakes() { cat "$H/state/.wake-queue" 2>/dev/null || true; }
orders() { cat "$H"/data/orders/pending/*.order 2>/dev/null || true; }
order_count() { find "$H/data/orders/pending" -name '*.order' 2>/dev/null | grep -c . || true; }

# --- tests -------------------------------------------------------------------

test_healthy_run_writes_one_heartbeat_and_a_full_report() {
  healthy_world healthy
  run_audit run
  expect_code 0 "$RC" "healthy run exits 0: $OUT"
  assert_equals 1 "$(heartbeats)" "one heartbeat line per run"
  assert_contains "$(cat "$W/audit/heartbeat.log")" "host-audit-heartbeat v1 start=" "heartbeat carries its start time"
  assert_contains "$(cat "$W/audit/heartbeat.log")" "result=ok worst=ok unknown=0" "a quiet run says so: $(report)"
  local m
  for m in disk_free disk_growth load memory processes working_copies stale_claims; do
    assert_contains "$(measure "$m")" "level=ok" "measure $m is in the report and quiet: $(report)"
  done
  assert_equals "" "$(wakes)" "a quiet audit wakes nobody"
  assert_equals 0 "$(order_count)" "a quiet audit sends no order"
  run_audit run
  assert_equals 2 "$(heartbeats)" "a second run appends one more heartbeat"
  pass "a healthy run writes one heartbeat and a report covering every measure"
}

test_disk_and_growth_thresholds() {
  healthy_world disk-note
  FREE_GIB=90 run_audit run
  assert_contains "$(measure disk_free)" "level=note free_gib=90.0" "under 100 GiB is a note"

  healthy_world disk-unrounded
  local key
  for key in note:100 wake:60 page:30; do
    RC=0
    FREE_KIB=$((${key#*:} * GIB - 1)) run_audit run
    assert_contains "$(measure disk_free)" "level=${key%:*} " "one KiB under ${key#*:} GiB is a ${key%:*}: $(report)"
  done

  healthy_world disk-decimal
  printf 'disk_page_gib=30.5\n' > "$H/config/host-audit"
  FREE_GIB=30 run_audit run
  assert_contains "$(measure disk_free)" "level=page" "a decimal page limit applies: $(report)"
  assert_contains "$(measure disk_growth)" "level=" "a decimal page limit keeps the growth measure: $(report)"

  healthy_world disk-zero-config
  printf 'probe_secs=0\ngrowth_window_secs=0\nbudget_secs=0\n' > "$H/config/host-audit"
  run_audit run
  expect_code 0 "$RC" "zero time settings do not break the run: $OUT"
  local zero
  for zero in probe_secs growth_window_secs budget_secs; do
    assert_contains "$OUT" "$zero needs a number above zero" "zero $zero is refused with a note"
  done
  assert_contains "$(measure disk_growth)" "level=ok lost_gib=0.0 window_h=6" "the default growth window is kept: $(report)"

  new_world disk-full-soon
  ledger_row 21600 4 59
  ledger_row 60 4 50
  memory_record ok
  FREE_GIB=50 run_audit run
  assert_contains "$(measure disk_growth)" "level=page lost_gib=9.0" "full within 48 hours pages under the note growth: $(report)"

  new_world disk-wake
  ledger_row 21600 4 54
  ledger_row 60 4 50
  memory_record ok
  FREE_GIB=50 run_audit run
  assert_contains "$(measure disk_free)" "level=wake" "under 60 GiB wakes: $(report)"
  assert_contains "$(wakes)" "host-audit" "the wake reaches the queue"
  assert_contains "$(wakes)" "disk_free=wake" "the wake names the condition"
  assert_equals 0 "$(order_count)" "wake levels send no order"

  new_world disk-growth
  ledger_row 21600 4 525
  ledger_row 60 4 500
  memory_record ok
  run_audit run
  assert_contains "$(measure disk_growth)" "level=wake lost_gib=25.0" "over 20 GiB lost in 6 hours wakes: $(report)"

  new_world disk-page
  ledger_row 21600 4 40
  ledger_row 60 4 25
  memory_record ok
  FREE_GIB=25 run_audit run
  assert_contains "$(measure disk_free)" "level=page" "under 30 GiB pages"
  assert_contains "$(measure disk_growth)" "level=page" "full in under 48 hours pages"
  assert_contains "$(orders)" "from=host-audit" "a page is a durable order"
  assert_equals 2 "$(order_count)" "one order per condition"
  FREE_GIB=24 run_audit run
  assert_equals 2 "$(order_count)" "a condition that still holds keeps one open order"
  pass "disk and growth readings follow the configured levels"
}

test_load_pages_only_twice_in_a_row() {
  new_world load
  ledger_row 21600 4 500
  ledger_row 1800 56 500
  ledger_row 60 56 500
  memory_record ok
  run_audit run
  assert_contains "$(measure load)" "level=wake per_core=7.00" "the first reading over the page line wakes"
  assert_equals 0 "$(order_count)" "one audit over the page line does not page"
  run_audit run
  assert_contains "$(measure load)" "level=page" "two audits in a row page"
  assert_contains "$(orders)" "load" "the order names load"
  pass "load pages only after two audits in a row"
}

test_memory_levels() {
  healthy_world memory
  SWAP_MIB=9000 run_audit run
  assert_contains "$(measure memory)" "level=note swap_used_mib=9000 guard=ok" "swap over 8 GB is a note"
  memory_record alarm
  run_audit run
  assert_contains "$(measure memory)" "level=wake" "a memory guard alarm wakes"
  run_audit run
  assert_contains "$(measure memory)" "level=page" "an alarm twice in a row pages"
  rm "$H/state/memory-guard.tsv"
  SWAP_MIB=9000 run_audit run
  assert_contains "$(measure memory)" "level=unknown swap_used_mib=9000 guard=unknown" "a swap note never hides a missing guard"
  pass "memory follows swap and the memory guard's alarm"
}

test_unreadable_probes_read_unknown() {
  new_world unknown
  SWAP_MIB=fail PS_FAIL=1 FREE_GIB=fail run_audit run
  expect_code 0 "$RC" "unknown probes do not fail the run: $OUT"
  local m
  for m in disk_free disk_growth load memory processes; do
    assert_contains "$(measure "$m")" "level=unknown" "$m with no probe is unknown, never ok: $(report)"
  done
  assert_contains "$(cat "$W/audit/heartbeat.log")" "result=partial" "the heartbeat says the run was partial"
  healthy_world stale-record
  memory_record ok 7200
  run_audit run
  assert_contains "$(measure memory)" "level=unknown" "an old memory-guard record proves nothing"
  pass "an unreadable or stale probe reads unknown"
}

# make_copy <name>: a linked worktree of the world's clone under the root.
make_clone() {
  "$REAL_GIT" init -q --bare -b main "$W/origin.git"
  "$REAL_GIT" clone -q "$W/origin.git" "$W/clone" 2>/dev/null
  "$REAL_GIT" -C "$W/clone" commit -q --allow-empty -m base
  "$REAL_GIT" -C "$W/clone" push -q origin HEAD:main
  "$REAL_GIT" -C "$W/clone" remote set-head origin main
}
make_copy() {
  "$REAL_GIT" -C "$W/clone" worktree add -q -b "task/$1" "$W/workspaces/proj/$1" main >/dev/null 2>&1
}

# record <id> <copy-name> [kind]
record() {
  fm_write_meta "$H/state/$1.meta" "window=fm:fm-$1" "worktree=$W/workspaces/proj/$2" \
    "kind=${3:-ship}" backend=tmux
}

# mark_merged <id> <pr-number>: the merge poll's own record of a merged PR.
mark_merged() {
  (
    # shellcheck source=bin/fm-pr-lib.sh
    . "$ROOT/bin/fm-pr-lib.sh"
    fm_pr_url_parse "https://github.com/acme/app/pull/$2" &&
      fm_pr_poll_merge_mark_notified "$H/state" "$1" "$FM_PR_PROVIDER" "$FM_PR_HOST" "$FM_PR_PATH" "$FM_PR_NUMBER"
  ) || fail "cannot record the merge of $1"
}

# record_pr <id> <pr-number> <head>
record_pr() {
  printf 'pr=https://github.com/acme/app/pull/%s\npr_head=%s\n' "$2" "$3" >> "$H/state/$1.meta"
}

test_working_copies_and_stale_claims() {
  healthy_world copies
  printf 'worktree_roots=%s\n' "$W/workspaces" > "$H/config/host-audit"
  make_clone
  local c
  for c in landed dirty local pushed live merged; do make_copy "$c"; done
  printf 'edit\n' > "$W/workspaces/proj/dirty/new.txt"
  "$REAL_GIT" -C "$W/workspaces/proj/local" commit -q --allow-empty -m only-here
  for c in pushed merged; do
    "$REAL_GIT" -C "$W/workspaces/proj/$c" commit -q --allow-empty -m "$c"
    "$REAL_GIT" -C "$W/workspaces/proj/$c" push -q origin "task/$c"
  done
  record t-landed landed
  record t-live live
  record t-paused dirty
  printf 'paused: waiting on a vendor\n' > "$H/state/t-paused.status"
  record t-old pushed
  fm_touch_epoch "$((NOW - 100 * 3600))" "$H/state/t-old.meta"
  record t-merged merged
  record_pr t-merged 1 "$("$REAL_GIT" -C "$W/workspaces/proj/merged" rev-parse HEAD)"
  mark_merged t-merged 1
  WINDOWS="fm-t-live fm-t-merged" run_audit run
  expect_code 0 "$RC" "copy scan exits 0: $OUT"
  local line
  line=$(measure working_copies)
  assert_contains "$line" "total=6 owned=5 unowned=1" "copies are counted by ownership: $line"
  assert_contains "$line" "landed=3 dirty=1 local_only=1 pushed=1 unknown=0" "copies are counted by state: $line"
  assert_contains "$line" "landed_unreleased=2" "a live task with no merge is not unreleased: $(report)"
  assert_contains "$line" "size_kib=" "copy sizes are reported"
  line=$(measure stale_claims)
  assert_contains "$line" "level=page" "a dead, undeclared claim older than 72 hours pages: $(report)"
  assert_contains "$line" "dead=2 " "only dead claims with no declared wait count: $line"
  assert_contains "$(report)" "claim id=t-old " "the stale claim is listed"
  assert_contains "$(report)" "claim id=t-landed " "a dead claim under 24 hours is listed"
  assert_not_contains "$(report)" "claim id=t-live " "a live session is not a stale claim"
  assert_not_contains "$(report)" "claim id=t-paused " "a declared wait is not a stale claim"
  assert_contains "$(orders)" "$W/audit/report-latest.txt" "the order points at the combined list"
  assert_present "$W/workspaces/proj/landed" "the audit removes no working copy"
  assert_present "$H/state/t-old.meta" "the audit removes no owner record"
  "$REAL_GIT" -C "$W/workspaces/proj/merged" commit -q --allow-empty -m after-merge
  WINDOWS="fm-t-live fm-t-merged" run_audit run
  assert_contains "$(report)" "copy state=local_only owned=yes release_due=no" "an unpushed commit after the merge is not landed: $(report)"
  assert_contains "$(measure working_copies)" "landed=2 dirty=1 local_only=2" "the follow-up commit counts as local only"
  pass "working copies and stale claims are classified without touching them"
}

test_landed_release_threshold_and_unreadable_liveness() {
  healthy_world landed-many
  printf 'worktree_roots=%s\nlanded_unreleased_wake=1\n' "$W/workspaces" > "$H/config/host-audit"
  make_clone
  make_copy a
  make_copy b
  record ta a
  record tb b
  run_audit run
  assert_contains "$(measure working_copies)" "level=wake" "more landed but unreleased copies than the limit wakes: $(report)"
  TMUX_FAIL=1 run_audit run
  assert_contains "$(measure working_copies)" "level=unknown" "unreadable sessions leave release unknown: $(report)"
  assert_contains "$(measure stale_claims)" "level=unknown dead=0 unknown=2" "an unreadable session is unknown, not dead: $(report)"
  pass "the release threshold wakes and an unreadable session stays unknown"
}

test_merged_proof_names_the_current_pr_and_head() {
  healthy_world merged-proof
  printf 'worktree_roots=%s\n' "$W/workspaces" > "$H/config/host-audit"
  make_clone
  make_copy a
  "$REAL_GIT" -C "$W/workspaces/proj/a" commit -q --allow-empty -m second
  "$REAL_GIT" -C "$W/workspaces/proj/a" push -q origin task/a
  record ta a
  record_pr ta 2 "$("$REAL_GIT" -C "$W/workspaces/proj/a" rev-parse HEAD)"
  mark_merged ta 1
  WINDOWS="fm-ta" run_audit run
  assert_contains "$(report)" "copy state=pushed owned=yes release_due=no" "an earlier PR's merge proves nothing about the next: $(report)"
  mark_merged ta 2
  WINDOWS="fm-ta" run_audit run
  assert_contains "$(report)" "copy state=landed owned=yes release_due=yes" "the current PR's merged head is landed: $(report)"
  record_pr ta 2 1111111111111111111111111111111111111111
  WINDOWS="fm-ta" run_audit run
  assert_contains "$(report)" "copy state=unknown" "a merged head missing locally cannot be compared: $(report)"
  assert_contains "$(measure working_copies)" "level=unknown" "and the measure says so"
  pass "a merge counts only for the current PR and a comparable head"
}

test_local_only_landing() {
  healthy_world local-landing
  printf 'worktree_roots=%s\n' "$W/workspaces" > "$H/config/host-audit"
  "$REAL_GIT" init -q -b main "$W/clone"
  "$REAL_GIT" -C "$W/clone" commit -q --allow-empty -m base
  make_copy a
  "$REAL_GIT" -C "$W/workspaces/proj/a" commit -q --allow-empty -m work
  record ta a
  printf 'mode=local-only\n' >> "$H/state/ta.meta"
  run_audit run
  assert_contains "$(report)" "copy state=local_only" "unmerged local work is not landed: $(report)"
  "$REAL_GIT" -C "$W/clone" merge -q --ff-only task/a
  run_audit run
  assert_contains "$(report)" "copy state=landed owned=yes release_due=yes" "work on the local default branch is landed: $(report)"
  pass "a local-only task lands on the local default branch"
}

test_record_on_another_tmux_server_is_not_gone() {
  healthy_world other-server
  fm_write_meta "$H/state/ta.meta" "window=fm:fm-ta" kind=ship backend=tmux "tmux_socket=$W/other.sock"
  run_audit run
  assert_contains "$(measure stale_claims)" "level=unknown dead=0 unknown=1" "another server's session cannot be judged: $(report)"
  fm_write_meta "$H/state/ta.meta" "window=fm:fm-ta" kind=ship backend=tmux "tmux_socket=/tmp/tmux-$(id -u)/default"
  run_audit run
  assert_contains "$(measure stale_claims)" "dead=1 unknown=0" "the addressed server's record is still judged: $(report)"
  pass "a record on another tmux server is unknown"
}

test_unreadable_copy_inputs_read_unknown() {
  healthy_world unreadable
  printf 'worktree_roots=%s\n' "$W/workspaces" > "$H/config/host-audit"
  local broken
  broken=$(fm_fakebin "$W/broken")
  printf '#!/usr/bin/env bash\nprintf "4\\tpartial\\n"\nexit 1\n' > "$broken/du"
  chmod +x "$broken/du"
  make_clone
  make_copy a
  EXTRA_PATH="$broken" run_audit run
  assert_contains "$(measure working_copies)" "level=unknown" "a failed size is not healthy: $(report)"
  assert_contains "$(measure working_copies)" "size_kib=partial:0" "a failed size is not summed"
  if [ "$(id -u)" -ne 0 ]; then
    mkdir -p "$W/workspaces/closed"
    chmod 000 "$W/workspaces/closed"
    run_audit run
    assert_contains "$(measure working_copies)" "level=unknown" "an unreadable directory is not healthy: $(report)"
    chmod 755 "$W/workspaces/closed"
    chmod 000 "$W/workspaces"
    run_audit run
    chmod 755 "$W/workspaces"
    assert_contains "$(measure working_copies)" "level=unknown" "an unreadable root is not healthy: $(report)"
    record ta a
    printf 'paused: waiting\n' > "$H/state/ta.status"
    chmod 000 "$H/state/ta.status"
    run_audit run
    chmod 600 "$H/state/ta.status"
    assert_contains "$(measure stale_claims)" "level=unknown dead=0 unknown=1" "an unreadable status log is not an undeclared claim: $(report)"
  fi
  pass "unreadable working-copy and claim inputs read unknown"
}

test_secondmate_home_is_never_release_due() {
  healthy_world mate-home
  printf 'worktree_roots=%s\n' "$W/workspaces" > "$H/config/host-audit"
  make_clone
  make_copy mate
  record mate mate secondmate
  printf 'home=%s\n' "$W/workspaces/proj/mate" >> "$H/state/mate.meta"
  run_audit run
  assert_contains "$(report)" "copy state=landed owned=yes release_due=no" "a persistent home is not releasable: $(report)"
  assert_contains "$(measure working_copies)" "landed_unreleased=0" "a persistent home is not counted"
  pass "a secondmate home is never release due"
}

test_unreadable_owner_records_never_read_as_unowned() {
  healthy_world owners
  printf 'worktree_roots=%s\n' "$W/workspaces" > "$H/config/host-audit"
  make_clone
  make_copy a
  printf -- '- mate - a mate (home: %s; scope: x; projects: p; added 2026-01-01)\n' "$W/clone/.git/config" > "$H/data/secondmates.md"
  run_audit run
  assert_contains "$(measure working_copies)" "level=unknown" "an unreadable mate home makes ownership unknown: $(report)"
  assert_contains "$(measure working_copies)" "owned=unknown" "ownership is not guessed"
  assert_contains "$(measure stale_claims)" "level=unknown" "claims are unknown when a home cannot be read"
  printf -- '- mate - a mate (home: %s; scope: x; projects: p)\n' "$W/clone" > "$H/data/secondmates.md"
  run_audit run
  assert_contains "$(measure working_copies)" "owned=unknown" "an unparsable mate entry makes ownership unknown: $(report)"
  assert_contains "$(measure stale_claims)" "level=unknown" "claims are unknown behind an unparsable entry"
  pass "an unreadable home makes ownership unknown"
}

test_processes_by_kind_and_ratio() {
  healthy_world procs
  {
    printf ' 1001 2048 10:00 claude --dangerously-skip-permissions\n'
    printf ' 1002 2048 02:00:00 /opt/homebrew/bin/codex exec\n'
    printf ' 1003 1024 3-00:00:00 node /x/mcp-server-foo\n'
    printf ' 1004 512 00:05 bash tests/fm-x.test.sh\n'
  } > "$W/ps.table"
  run_audit run
  assert_contains "$(measure processes)" "level=wake total=4 rss_mib=5 agents=2 live_tasks=0" "agents over 1.5 times the live tasks wake: $(report)"
  assert_contains "$(report)" "processes kind=agent count=2 rss_mib=4 under_1h=1 under_24h=1 over_24h=0" "agents by age"
  assert_contains "$(report)" "processes kind=mcp count=1 rss_mib=1 under_1h=0 under_24h=0 over_24h=1" "MCP servers by age"
  assert_contains "$(report)" "processes kind=test count=1" "test processes counted"
  record t1 a
  record t2 b
  WINDOWS="fm-t1 fm-t2" run_audit run
  assert_contains "$(measure processes)" "level=ok" "agents within 1.5 times the live tasks are quiet: $(report)"
  TMUX_FAIL=1 run_audit run
  assert_contains "$(measure processes)" "level=unknown" "unreadable sessions prove no live task: $(report)"
  {
    printf ' 2001 1 00:05 /x/bin/muse-bin-1.4.13\n'
    printf ' 2002 1 00:05 devin\n'
    printf ' 2003 1 00:05 kiro-cli chat\n'
    printf ' 2004 1 00:05 python3 /x/bin/hermes\n'
    printf ' 2005 1 00:05 node /x/bin/gemini\n'
    printf ' 2006 1 00:05 musescore\n'
  } > "$W/ps.table"
  TMUX_FAIL=1 run_audit run
  assert_contains "$(measure processes)" "level=wake total=6 rss_mib=0 agents=5" "every verified harness counts, and the wake stands: $(report)"
  pass "processes are counted by kind and age against live tasks"
}

test_overload_skips_heavy_scans_and_says_so() {
  new_world overload
  ledger_row 1800 80 500
  ledger_row 60 80 500
  printf 'worktree_roots=%s\n' "$W/workspaces" > "$H/config/host-audit"
  make_clone
  make_copy a
  run_audit run
  assert_contains "$(measure working_copies)" "size_kib=skipped" "sizes are skipped under load: $(report)"
  assert_contains "$(report)" "skipped: working-copy sizes" "the report says what it skipped"
  assert_contains "$(cat "$W/audit/heartbeat.log")" "result=partial" "a skipped scan makes the run partial"
  pass "an overloaded host skips the heavy scan and says so"
}

test_budget_bounds_a_hung_probe() {
  healthy_world budget
  printf 'worktree_roots=%s\nbudget_secs=4\nprobe_secs=60\n' "$W/workspaces" > "$H/config/host-audit"
  make_clone
  local c
  for c in a b c; do make_copy "$c"; done
  local slow
  slow=$(fm_fakebin "$W/slow")
  cat > "$slow/git" <<SH
#!/usr/bin/env bash
case "\$*" in *status*) sleep 30 ;; esac
exec "$REAL_GIT" "\$@"
SH
  chmod +x "$slow/git"
  local started
  started=$(date +%s)
  EXTRA_PATH="$slow" run_audit run
  local took=$(($(date +%s) - started))
  [ "$took" -le 20 ] || fail "a hung probe must not outlast the budget, took ${took}s"
  expect_code 0 "$RC" "budget run still completes: $OUT"
  assert_equals 1 "$(heartbeats)" "the heartbeat is still written"
  assert_contains "$(measure working_copies)" "level=unknown" "unscanned copies are unknown: $(report)"
  assert_contains "$(report)" "skipped: " "the report names what the budget cut"
  pass "the time budget bounds a hung probe"
}

test_unsent_order_is_retried() {
  new_world retry
  ledger_row 60 4 25
  memory_record ok
  mkdir -p "$W/workspaces/proj/a/.git"
  printf 'worktree_roots=%s\nbudget_secs=3\nprobe_secs=60\n' "$W/workspaces" > "$H/config/host-audit"
  local slow
  slow=$(fm_fakebin "$W/slow")
  printf '#!/usr/bin/env bash\nsleep 30\n' > "$slow/git"
  chmod +x "$slow/git"
  FREE_GIB=25 EXTRA_PATH="$slow" run_audit run
  expect_code 1 "$RC" "an order that cannot be sent fails the run: $OUT"
  assert_equals 0 "$(order_count)" "a spent budget sends no order"
  assert_contains "$OUT" "order not sent for disk_free; recorded for the next run" "the unsent order is named"
  assert_contains "$(cat "$W/audit/heartbeat.log")" "result=failed" "the heartbeat records the unsent order"
  rm "$H/config/host-audit"
  run_audit run
  expect_code 0 "$RC" "the next run delivers: $OUT"
  assert_equals 1 "$(order_count)" "the recorded order is sent on a later run"
  assert_contains "$(orders)" "disk_free is at the page level" "the retried order names its condition"
  rm "$H"/data/orders/pending/*.order
  run_audit run
  assert_equals 0 "$(order_count)" "a delivered order is not sent again"
  pass "an order that cannot be sent in time is retried on a later run"
}

test_dry_run_and_usage() {
  new_world quiet
  ledger_row 21600 4 40
  ledger_row 60 4 20
  FREE_GIB=20 run_audit run --dry-run
  expect_code 0 "$RC" "dry run exits 0: $OUT"
  assert_contains "$OUT" "measure=disk_free level=page" "a dry run prints the report"
  assert_contains "$OUT" "would order" "a dry run names what it would send"
  assert_equals 0 "$(order_count)" "a dry run sends no order"
  assert_equals "" "$(wakes)" "a dry run sends no wake"
  assert_equals 0 "$(heartbeats)" "a dry run cannot stand in for a scheduled heartbeat"
  run_audit --bogus
  expect_code 2 "$RC" "unknown flags are usage errors"
  RC=0
  OUT=$(env -u FM_HOME bash "$AUDIT" run 2>&1) || RC=$?
  expect_code 1 "$RC" "the audit refuses without a home"
  pass "a dry run writes and sends nothing, and a missing home is refused"
}

test_failed_publication_is_not_silent() {
  healthy_world failed
  mkdir -p "$W/audit/report-latest.txt"
  run_audit run
  expect_code 1 "$RC" "a report that cannot be written fails the run: $OUT"
  assert_contains "$(cat "$W/audit/heartbeat.log")" "result=failed" "the heartbeat records the failure"
  pass "a failed publication leaves a failed heartbeat"
}

test_healthy_run_writes_one_heartbeat_and_a_full_report
test_disk_and_growth_thresholds
test_load_pages_only_twice_in_a_row
test_memory_levels
test_unreadable_probes_read_unknown
test_working_copies_and_stale_claims
test_landed_release_threshold_and_unreadable_liveness
test_merged_proof_names_the_current_pr_and_head
test_local_only_landing
test_record_on_another_tmux_server_is_not_gone
test_unreadable_copy_inputs_read_unknown
test_secondmate_home_is_never_release_due
test_unreadable_owner_records_never_read_as_unowned
test_processes_by_kind_and_ratio
test_overload_skips_heavy_scans_and_says_so
test_budget_bounds_a_hung_probe
test_unsent_order_is_retried
test_dry_run_and_usage
test_failed_publication_is_not_silent
