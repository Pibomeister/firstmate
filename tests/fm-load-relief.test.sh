#!/usr/bin/env bash
# Behavior tests for bin/fm-load-relief.sh: a stubbed sustained-high load
# pauses exactly the lowest-priority live worker through the control seam,
# and a falling load resumes it through the send seam. Heavy-suite
# serialization itself is owned by tests/fm-test-queue.test.sh.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-load-relief)
RELIEF="$ROOT/bin/fm-load-relief.sh"

# The tasks seam prints the `show` shape tasks-axi itself prints (a
# two-space-indented priority: field, "-" when unset) from <home>/prios,
# one "<id> <priority>" per line; an id absent there is not in the backlog
# and gets tasks-axi's own NOT_FOUND answer on stdout with exit 1.
make_home() {  # <name>
  local home="$TMP_ROOT/$1"
  mkdir -p "$home/state" "$home/config" "$home/data"
  printf '4\nmax-load1 20\n' > "$home/config/lane-capacity"
  printf 'sustain-secs=60\n' > "$home/config/load-relief"
  cat > "$TMP_ROOT/$1-control" <<'SH'
#!/usr/bin/env bash
printf 'control %s\n' "$*" >> "$FM_RELIEF_LOG"
SH
  cat > "$TMP_ROOT/$1-send" <<'SH'
#!/usr/bin/env bash
printf 'send %s\n' "$*" >> "$FM_RELIEF_LOG"
SH
  cat > "$TMP_ROOT/$1-tasks" <<'SH'
#!/usr/bin/env bash
[ "$1" = show ] || exit 2
prio=$(awk -v id="$2" '$1 == id { print $2; found = 1 } END { exit !found }' "$FM_HOME/prios") || {
  printf 'error: "Task \\"%s\\" not found in this backlog"\ncode: NOT_FOUND\nhelp[1]: Run `tasks-axi list` to see existing tasks\n' "$2"; exit 1; }
printf 'task:\n  id: %s\n  title: t\n  state: in_flight\n  kind: task\n  priority: %s\n  body: ""\n' "$2" "$prio"
SH
  chmod +x "$TMP_ROOT/$1-control" "$TMP_ROOT/$1-send" "$TMP_ROOT/$1-tasks"
  : > "$TMP_ROOT/$1.log"
  : > "$home/prios"
  printf '%s\n' "$home"
}

add_worker() {  # <home> <id> <spawn-epoch> <priority|-|absent>
  fm_write_meta "$1/state/$2.meta" "kind=ship" "spawn_gen=s$3.1" "backend=tmux" "harness=claude"
  [ "$4" = absent ] || printf '%s "%s"\n' "$2" "$4" | sed 's/"\([0-9][0-9]*\)"$/\1/' >> "$1/prios"
}

run_relief() {  # <home> <name> <load> <now>
  printf '%s\n' "$3" > "$TMP_ROOT/load.txt"
  FM_HOME="$1" FM_TEST_SEAM=1 FM_LOAD_RELIEF_LOAD_FILE="$TMP_ROOT/load.txt" \
    FM_LOAD_RELIEF_NOW="$4" FM_LOAD_RELIEF_CORES=16 \
    FM_LOAD_RELIEF_CONTROL="$TMP_ROOT/$2-control" \
    FM_LOAD_RELIEF_SEND="$TMP_ROOT/$2-send" \
    FM_LOAD_RELIEF_TASKS="$TMP_ROOT/$2-tasks" \
    FM_RELIEF_LOG="$TMP_ROOT/$2.log" \
    "$RELIEF" check 2>&1
}

# Opens the sustained window at <t0> and returns the pass at <t0>+61.
sustained_pass() {  # <home> <name> <t0>
  run_relief "$1" "$2" 200 "$3" >/dev/null
  run_relief "$1" "$2" 200 "$(($3 + 61))"
}

test_sustained_high_pauses_lowest_then_falling_resumes() {
  local home out rc=0 log
  home=$(make_home relief)
  log="$TMP_ROOT/relief.log"
  add_worker "$home" high-prio 300 1
  add_worker "$home" low-prio 100 9
  add_worker "$home" done-low 400 99
  printf 'done [at=1]: finished\n' > "$home/state/done-low.status"

  out=$(run_relief "$home" relief 200 1000) || rc=$?
  expect_code 0 "$rc" "first high reading failed: $out"
  assert_contains "$out" "sustained window started" "first high reading did not open the window"
  assert_equals "" "$(cat "$log")" "a first high reading paused a worker before the window elapsed"

  out=$(run_relief "$home" relief 200 1030) || rc=$?
  expect_code 0 "$rc" "mid-window reading failed: $out"
  assert_equals "" "$(cat "$log")" "a mid-window high reading paused a worker early"

  out=$(run_relief "$home" relief 200 1061) || rc=$?
  expect_code 0 "$rc" "sustained reading failed: $out"
  assert_equals "control low-prio interrupt" "$(cat "$log")" "the pause did not interrupt exactly the highest-number priority worker"
  assert_present "$home/state/load-relief/paused/low-prio" "no durable pause record was written"
  assert_absent "$home/state/load-relief/paused/high-prio" "the high-priority worker was paused"
  assert_absent "$home/state/load-relief/paused/done-low" "a finished worker was paused"
  assert_contains "$(cat "$home/state/low-prio.status")" "paused [key=load-relief] [at=1061]: load relief" "the paused worker has no keyed paused status"

  out=$(run_relief "$home" relief 200 1091) || rc=$?
  assert_equals "control low-prio interrupt" "$(cat "$log")" "a pass inside the restarted window paused another worker"

  : > "$log"
  out=$(run_relief "$home" relief 5 1100) || rc=$?
  expect_code 0 "$rc" "falling reading failed: $out"
  assert_contains "$(cat "$log")" "send low-prio" "the resume did not steer the paused worker"
  assert_absent "$home/state/load-relief/paused/low-prio" "the pause record survived the resume"
  assert_contains "$(cat "$home/state/low-prio.status")" "resolved [key=load-relief] [at=1100]: load relief lifted" "the resumed worker has no keyed resolved status"
  pass "a sustained stubbed-high load pauses the highest priority number once per window and a falling load resumes it"
}

test_priority_tie_pauses_newest_dispatch() {
  local home
  home=$(make_home tie)
  add_worker "$home" old-run 100 5
  add_worker "$home" new-run 900 5
  add_worker "$home" mid-run 500 5
  add_worker "$home" urgent 950 2
  sustained_pass "$home" tie 1000 >/dev/null
  assert_equals "control new-run interrupt" "$(cat "$TMP_ROOT/tie.log")" "a priority tie did not pause the newest dispatch"
  pass "a priority tie pauses the newest dispatch first"
}

test_unprioritized_pauses_first_and_absent_never() {
  local home
  home=$(make_home noprio)
  printf 'sustain-secs=60\npause-per-check=4\n' > "$home/config/load-relief"
  add_worker "$home" numbered 900 4
  add_worker "$home" old-unset 100 -
  add_worker "$home" new-unset 200 -
  add_worker "$home" not-in-backlog 950 absent
  sustained_pass "$home" noprio 1000 >/dev/null
  assert_equals "$(printf 'control new-unset interrupt\ncontrol old-unset interrupt\ncontrol numbered interrupt')" \
    "$(cat "$TMP_ROOT/noprio.log")" "pause order was not unprioritized newest-first, then numbered"
  [ ! -f "$home/state/load-relief/paused/not-in-backlog" ] || fail "a task with no backlog item was paused"
  pass "an item with no numeric priority pauses before a numbered one, newest first; no backlog item is never paused"
}

test_pr_ready_lane_is_not_paused() {
  local home
  home=$(make_home prready)
  add_worker "$home" ready 900 9
  printf 'pr=https://example.invalid/pr/1\n' >> "$home/state/ready.meta"
  add_worker "$home" working 100 1
  sustained_pass "$home" prready 1000 >/dev/null
  assert_equals "control working interrupt" "$(cat "$TMP_ROOT/prready.log")" "a lane with a ready PR was paused"
  pass "a lane with a ready PR is never paused, even as the first candidate"
}

test_waiting_worker_is_not_paused_and_decision_survives() {
  local home
  home=$(make_home waiting)
  add_worker "$home" asks 900 9
  add_worker "$home" busy 100 3
  printf 'needs-decision: which schema?\n' > "$home/state/asks.status"
  sustained_pass "$home" waiting 1000 >/dev/null
  assert_equals "control busy interrupt" "$(cat "$TMP_ROOT/waiting.log")" "a worker waiting on a decision was paused"
  run_relief "$home" waiting 5 1100 >/dev/null
  assert_equals "needs-decision: which schema?" "$(cat "$home/state/asks.status")" "the resume touched a waiting worker's status"
  pass "a worker waiting on a captain decision is never paused"
}

test_late_steer_ack_keeps_finished_scout_ineligible() {
  local home
  home=$(make_home late-ack)
  fm_write_meta "$home/state/scout.meta" "kind=scout" "spawn_gen=s900.1" "backend=tmux" "harness=claude"
  printf 'scout 9\n' >> "$home/prios"
  add_worker "$home" active 100 1
  printf '%s\n' 'blocked [key=unread-steer-001]: unread steer 001.msg: review release' \
    'done: report filed' 'resolved [key=unread-steer-001]: unread steer 001.msg acknowledged' > "$home/state/scout.status"
  sustained_pass "$home" late-ack 1000 >/dev/null || fail "sustained load check failed"
  assert_equals "control active interrupt" "$(cat "$TMP_ROOT/late-ack.log")" "late acknowledgement made a finished scout interruptible"
  assert_absent "$home/state/load-relief/paused/scout" "a finished scout acquired a pause record"
  assert_not_contains "$(cat "$home/state/scout.status")" 'paused' "load relief paused a finished scout"
  pass "a late steer acknowledgement keeps a finished scout out of load relief"
}

test_finished_pause_record_dropped_without_steer() {
  local home
  home=$(make_home gone)
  add_worker "$home" ended 100 9
  add_worker "$home" removed 200 8
  mkdir -p "$home/state/load-relief/paused"
  printf 'id=ended\n' > "$home/state/load-relief/paused/ended"
  printf 'id=removed\n' > "$home/state/load-relief/paused/removed"
  printf 'done [at=5]: shipped\n' >> "$home/state/ended.status"
  rm "$home/state/removed.meta"
  run_relief "$home" gone 5 1000 >/dev/null
  assert_equals "" "$(cat "$TMP_ROOT/gone.log")" "a finished or removed task was steered to resume"
  assert_absent "$home/state/load-relief/paused/ended" "a finished task's pause record was kept"
  assert_absent "$home/state/load-relief/paused/removed" "a removed task's pause record was kept"
  pass "a pause record for a finished or removed task is dropped without a steer"
}

test_tab_separated_max_load1_sets_ceiling() {
  local home out
  home=$(make_home tabbed)
  printf '4\nmax-load1\t50\n' > "$home/config/lane-capacity"
  add_worker "$home" w 100 9
  out=$(run_relief "$home" tabbed 40 1000)
  assert_not_contains "$out" "sustained window started" "a tab-separated max-load1 50 was ignored for the 16-core fallback"
  pass "max-load1 parses with the same tab-tolerant grammar as fm-capacity"
}

pause_record() {  # <home> <id> <paused-epoch> [priority]; binds the worker's spawn_gen
  local gen=
  [ ! -f "$1/state/$2.meta" ] || gen=$(sed -n 's/^spawn_gen=//p' "$1/state/$2.meta" | head -1)
  mkdir -p "$1/state/load-relief/paused"
  printf 'id=%s\npaused_epoch=%s\nspawn_gen=%s\n%s' "$2" "$3" "$gen" "${4:+priority=$4
}" > "$1/state/load-relief/paused/$2"
}

test_resume_waits_below_hysteresis_and_staggers() {
  local home log
  home=$(make_home stagger)
  log="$TMP_ROOT/stagger.log"
  add_worker "$home" p-low 100 4
  add_worker "$home" p-high 200 1
  add_worker "$home" legacy-old 300 -
  add_worker "$home" legacy-new 400 -
  pause_record "$home" p-low 1000 4
  pause_record "$home" p-high 1001 1
  pause_record "$home" legacy-old 900
  pause_record "$home" legacy-new 950
  run_relief "$home" stagger 17 2000 >/dev/null
  assert_equals "" "$(cat "$log")" "a load of 17 under ceiling 20 but over its 75% resume level (15) resumed a worker"
  run_relief "$home" stagger 5 2010 >/dev/null
  assert_equals "send p-high" "$(cut -d' ' -f1-2 "$log")" "the first resume pass did not lift exactly the highest-priority pause"
  run_relief "$home" stagger 5 2020 >/dev/null
  run_relief "$home" stagger 5 2030 >/dev/null
  run_relief "$home" stagger 5 2040 >/dev/null
  assert_equals "send p-high
send p-low
send legacy-new
send legacy-old" "$(cut -d' ' -f1-2 "$log")" "resume did not go one per pass, by priority, then newest unprioritized pause"
  pass "resume waits under 75% of the ceiling and lifts one pause per pass, highest priority first"
}

test_failed_interrupt_keeps_uncertain_record() {
  local home out
  home=$(make_home failint)
  add_worker "$home" w 100 4
  cat > "$TMP_ROOT/failint-control" <<'SH'
#!/usr/bin/env bash
[ -f "$FM_HOME/state/load-relief/paused/$1" ] && printf 'record-present %s\n' "$1" >> "$FM_RELIEF_LOG"
echo "control blew up after the key" >&2
exit 1
SH
  out=$(sustained_pass "$home" failint 1000)
  assert_equals "record-present w" "$(cat "$TMP_ROOT/failint.log")" "the pause record was not written before the interrupt"
  assert_present "$home/state/load-relief/paused/w" "a record was dropped after an interrupt whose delivery is unproven"
  assert_contains "$(cat "$home/state/load-relief/paused/w")" "state=uncertain" "the kept record is not marked uncertain"
  assert_contains "$out" "control blew up after the key" "the control error was not surfaced"
  assert_contains "$(cat "$home/state/w.status")" "paused [key=load-relief] [at=1061]: load relief: load 200 at or over ceiling 20 for 61s; interrupt delivery unproven (control exit 1)" "the uncertain pause did not reach supervision as a keyed status line"
  run_relief "$home" failint 5 2000 >/dev/null
  assert_contains "$(cat "$TMP_ROOT/failint.log")" "send w" "the resume pass did not resolve the uncertain pause"
  assert_absent "$home/state/load-relief/paused/w" "the uncertain record survived its resume"
  pass "a nonzero interrupt keeps an uncertain pause record, surfaces the error, and the resume pass resolves it"
}

test_failed_interrupts_stay_within_pause_limit() {
  local home
  home=$(make_home failmany)
  add_worker "$home" a 100 7
  add_worker "$home" b 200 8
  add_worker "$home" c 300 9
  cat > "$TMP_ROOT/failmany-control" <<'SH'
#!/usr/bin/env bash
printf 'control %s\n' "$*" >> "$FM_RELIEF_LOG"
exit 1
SH
  sustained_pass "$home" failmany 1000 >/dev/null
  assert_equals "control c interrupt" "$(cat "$TMP_ROOT/failmany.log")" "a pass with failing interrupts tried more workers than pause-per-check allows"
  assert_absent "$home/state/load-relief/paused/a" "a second candidate got an uncertain record in the same pass"
  assert_absent "$home/state/load-relief/paused/b" "a second candidate got an uncertain record in the same pass"
  pass "an uncertain interrupt counts toward pause-per-check, so one pass never reaches past the limit"
}

test_default_backend_and_harness_variant_are_paused() {
  local home
  home=$(make_home defaultbackend)
  add_worker "$home" w 100 4
  printf 'kind=ship\nspawn_gen=s100.1\nharness=claude-opus\n' > "$home/state/w.meta"
  sustained_pass "$home" defaultbackend 1000 >/dev/null
  assert_equals "control w interrupt" "$(cat "$TMP_ROOT/defaultbackend.log")" "a default-tmux worker with no backend= line and a harness variant was not paused"
  assert_present "$home/state/load-relief/paused/w" "no pause record for the default-backend worker"
  pass "a meta with no backend= is the default tmux backend and a harness variant maps to its family"
}

test_buried_decision_is_never_paused() {
  local home
  home=$(make_home buried)
  add_worker "$home" asks 900 9
  add_worker "$home" busy 100 3
  printf 'working [at=1]: investigating\nneeds-decision [key=schema] [at=2]: which schema?\nresolved [key=other] [at=3]: unrelated answer\nworking [at=4]: still waiting\n' > "$home/state/asks.status"
  sustained_pass "$home" buried 1000 >/dev/null
  assert_equals "control busy interrupt" "$(cat "$TMP_ROOT/buried.log")" "a worker with a buried open decision was paused"
  pass "a buried open decision keeps a worker unpaused even when its latest verb is working"
}

test_decision_after_pause_defers_resume() {
  local home log
  home=$(make_home afterpause)
  log="$TMP_ROOT/afterpause.log"
  add_worker "$home" w 100 4
  sustained_pass "$home" afterpause 1000 >/dev/null
  assert_present "$home/state/load-relief/paused/w" "setup pause missing"
  printf 'needs-decision [key=dec1] [at=2000]: which schema?\n' >> "$home/state/w.status"
  : > "$log"
  run_relief "$home" afterpause 5 2001 >/dev/null
  assert_equals "" "$(cat "$log")" "a worker that raised a decision after its pause was resumed"
  assert_present "$home/state/load-relief/paused/w" "the deferred resume dropped the pause record"
  printf 'resolved [key=dec1] [at=2002]: use schema A\n' >> "$home/state/w.status"
  run_relief "$home" afterpause 5 2003 >/dev/null
  assert_contains "$(cat "$log")" "send w" "an answered decision did not let the resume through"
  pass "a decision raised after a pause defers its resume until answered"
}

test_uninterruptible_worker_is_not_a_candidate() {
  local home out
  home=$(make_home orcaonly)
  add_worker "$home" orca-claude 100 9
  printf 'kind=ship\nspawn_gen=s100.1\nbackend=orca\nharness=claude\n' > "$home/state/orca-claude.meta"
  out=$(sustained_pass "$home" orcaonly 1000)
  assert_equals "" "$(cat "$TMP_ROOT/orcaonly.log")" "an Orca claude worker, whose interrupt key cannot be delivered, was interrupted"
  assert_contains "$out" "no live worker to pause" "the pass did not report having no eligible worker"
  out=$(run_relief "$home" orcaonly 200 1090)
  assert_contains "$out" "no pause yet" "the no-eligible pass did not restart the sustained window"
  pass "a worker whose backend cannot deliver its interrupt is never a candidate and the window restarts"
}

test_stale_high_since_restarts_window() {
  local home out
  home=$(make_home stale)
  add_worker "$home" w 100 4
  mkdir -p "$home/state/load-relief"
  printf '100\n' > "$home/state/load-relief/high-since"
  out=$(run_relief "$home" stale 200 100000)
  assert_contains "$out" "stale high-since restarted the window" "a stale high-since did not restart the window"
  assert_equals "" "$(cat "$TMP_ROOT/stale.log")" "a stale high-since paused a worker at once"
  pass "a stale high-since only restarts the sustained window"
}

test_resume_runs_without_lane_or_with_malformed_config() {
  local home log
  home=$(make_home stranded)
  log="$TMP_ROOT/stranded.log"
  add_worker "$home" w 100 4
  pause_record "$home" w 900 4
  rm "$home/config/lane-capacity"
  run_relief "$home" stranded 5 1000 >/dev/null
  assert_contains "$(cat "$log")" "send w" "a paused worker was stranded when lane-capacity was removed"
  add_worker "$home" w2 100 4
  pause_record "$home" w2 900 4
  printf '4\nmax-load1 20\n' > "$home/config/lane-capacity"
  printf 'bogus line\n' > "$home/config/load-relief"
  out=$(run_relief "$home" stranded 5 1010)
  assert_contains "$(cat "$log")" "send w2" "a paused worker was stranded by a malformed load-relief config"
  assert_contains "$out" "expected key=value" "the malformed config refusal was not printed"
  pass "the resume pass runs without lane-capacity and with a malformed relief config, printing the refusal"
}

test_replaced_worker_record_is_dropped() {
  local home
  home=$(make_home replaced)
  add_worker "$home" w 100 4
  mkdir -p "$home/state/load-relief/paused"
  printf 'id=w\npaused_epoch=900\npriority=4\nspawn_gen=s999.1\nstate=paused\n' > "$home/state/load-relief/paused/w"
  run_relief "$home" replaced 5 1000 >/dev/null
  assert_equals "" "$(cat "$TMP_ROOT/replaced.log")" "a replacement worker was steered by its predecessor's pause record"
  assert_absent "$home/state/load-relief/paused/w" "a mismatched-incarnation record was kept"
  pass "a pause record whose spawn_gen no longer matches is dropped without a steer"
}

test_resume_below_at_or_over_ceiling_refuses() {
  local home out rc
  home=$(make_home badresume)
  add_worker "$home" w 100 4
  printf 'ceiling=16\nresume-below=20\n' > "$home/config/load-relief"
  rc=0; out=$(run_relief "$home" badresume 18 1000) || rc=$?
  expect_code 1 "$rc" "a resume-below over the ceiling did not refuse: $out"
  assert_contains "$out" "resume-below 20 must be under the load ceiling 16" "the refusal did not name the bad resume level"
  printf 'ceiling=16\nresume-below=16\n' > "$home/config/load-relief"
  rc=0; out=$(run_relief "$home" badresume 18 1000) || rc=$?
  expect_code 1 "$rc" "a resume-below equal to the ceiling did not refuse: $out"
  assert_absent "$home/state/load-relief/high-since" "a refused check still acted"
  pass "an explicit resume-below at or over the ceiling refuses rather than silently disabling relief"
}

test_no_lane_capacity_is_a_noop() {
  local home out rc=0
  home=$(make_home noop)
  add_worker "$home" low-prio 100 9
  rm "$home/config/lane-capacity"
  out=$(run_relief "$home" noop 200 2000) || rc=$?
  expect_code 0 "$rc" "an unconfigured check failed: $out"
  assert_equals "" "$(cat "$TMP_ROOT/noop.log")" "an unconfigured check paused a worker"
  assert_absent "$home/state/load-relief/paused/low-prio" "an unconfigured check wrote a pause record"
  pass "without config/lane-capacity a check is a no-op"
}

test_spawn_gen_binding_is_passed_to_interrupt_and_resume() {
  local home log
  home=$(make_home genbind)
  log="$TMP_ROOT/genbind.log"
  add_worker "$home" w 100 4
  cat > "$TMP_ROOT/genbind-control" <<'SH'
#!/usr/bin/env bash
printf 'control %s gen=%s\n' "$*" "${FM_CONTROL_EXPECTED_SPAWN_GEN:-}" >> "$FM_RELIEF_LOG"
SH
  cat > "$TMP_ROOT/genbind-send" <<'SH'
#!/usr/bin/env bash
printf 'send %s gen=%s\n' "$1" "${FM_SEND_EXPECTED_SPAWN_GEN:-}" >> "$FM_RELIEF_LOG"
SH
  sustained_pass "$home" genbind 1000 >/dev/null
  assert_equals "control w interrupt gen=s100.1" "$(cat "$log")" "the interrupt was not bound to the selected spawn_gen"
  run_relief "$home" genbind 5 2000 >/dev/null
  assert_contains "$(cat "$log")" "send w gen=s100.1" "the resume steer was not bound to the pause record's spawn_gen"
  assert_absent "$home/state/load-relief/paused/w" "the bound resume did not lift the pause"
  pass "the interrupt and the resume steer both carry the selected worker's spawn_gen"
}

test_candidate_relaunched_after_selection_is_not_interrupted() {
  local home out
  home=$(make_home relaunched)
  printf 'sustain-secs=60\npause-per-check=2\n' > "$home/config/load-relief"
  add_worker "$home" first 300 9
  add_worker "$home" second 200 8
  cat > "$TMP_ROOT/relaunched-control" <<'SH'
#!/usr/bin/env bash
printf 'control %s\n' "$*" >> "$FM_RELIEF_LOG"
if [ "$1" = first ]; then
  sed -i.bak 's/^spawn_gen=.*/spawn_gen=s999.1/' "$FM_HOME/state/second.meta"
  rm -f "$FM_HOME/state/second.meta.bak"
fi
SH
  out=$(sustained_pass "$home" relaunched 1000)
  assert_equals "control first interrupt" "$(cat "$TMP_ROOT/relaunched.log")" "a candidate relaunched after selection was interrupted"
  assert_absent "$home/state/load-relief/paused/second" "a pause record was written for the relaunched candidate's predecessor"
  assert_contains "$out" "second was relaunched since selection" "the skipped relaunch was not reported"
  pass "a candidate whose spawn_gen changed after selection is not interrupted and gets no pause record"
}

test_backlog_read_failure_blocks_pause_and_preserves_existing_pause() {
  local home log out
  home=$(make_home failread)
  log="$TMP_ROOT/failread.log"
  add_worker "$home" w 100 4
  cp "$TMP_ROOT/failread-tasks" "$TMP_ROOT/failread-tasks.good"
  cat > "$TMP_ROOT/failread-tasks" <<'SH'
#!/usr/bin/env bash
echo "backlog unavailable" >&2
exit 2
SH
  sustained_pass "$home" failread 1000 >/dev/null
  assert_equals "" "$(cat "$log")" "a worker was paused while its backlog read was failing"
  assert_absent "$home/state/load-relief/paused/w" "a pause record was written while the backlog read was failing"
  cp "$TMP_ROOT/failread-tasks.good" "$TMP_ROOT/failread-tasks"
  sustained_pass "$home" failread 2000 >/dev/null
  assert_present "$home/state/load-relief/paused/w" "setup pause missing once the backlog read recovered"
  cat > "$TMP_ROOT/failread-tasks" <<'SH'
#!/usr/bin/env bash
echo "backlog unavailable" >&2
exit 2
SH
  : > "$log"
  out=$(run_relief "$home" failread 5 3000)
  assert_equals "" "$(cat "$log")" "a paused worker was resumed while its hold lookup was failing"
  assert_present "$home/state/load-relief/paused/w" "a failed hold lookup dropped the pause record"
  assert_contains "$out" "backlog read for w failed" "the preserved pause was not reported"
  cp "$TMP_ROOT/failread-tasks.good" "$TMP_ROOT/failread-tasks"
  run_relief "$home" failread 5 3010 >/dev/null
  assert_contains "$(cat "$log")" "send w" "the pause did not resume once the backlog read recovered"
  assert_absent "$home/state/load-relief/paused/w" "the recovered resume kept the pause record"
  pass "a failed backlog read pauses nobody and preserves an existing pause until a read succeeds"
}

test_unrelated_resolution_does_not_hide_a_standing_external_pause() {
  local home log
  home=$(make_home waitfold)
  log="$TMP_ROOT/waitfold.log"
  add_worker "$home" asks 900 9
  add_worker "$home" busy 100 3
  printf 'paused [key=external] [at=1]: awaiting approval\nresolved [key=other] [at=2]: unrelated answer\n' > "$home/state/asks.status"
  sustained_pass "$home" waitfold 1000 >/dev/null
  assert_equals "control busy interrupt" "$(cat "$log")" "a worker under a standing external pause hidden by an unrelated resolution was paused"
  pause_record "$home" asks 900 9
  run_relief "$home" waitfold 5 2000 >/dev/null
  assert_not_contains "$(cat "$log")" "send asks" "a worker under a standing external pause was resumed after an unrelated resolution"
  assert_present "$home/state/load-relief/paused/asks" "the hidden external pause's relief record was dropped"
  printf 'resolved [key=external] [at=3]: approved\n' >> "$home/state/asks.status"
  run_relief "$home" waitfold 5 2010 >/dev/null
  assert_contains "$(cat "$log")" "send asks" "an answered external pause did not let the resume through"
  pass "an unrelated resolution hides neither a standing external pause from the pause pass nor from the resume pass"
}

run_levels() {  # <home>
  FM_HOME="$1" FM_TEST_SEAM=1 FM_LOAD_RELIEF_CORES=16 "$RELIEF" levels 2>&1
}

test_not_found_backlog_item_lifts_its_pause() {
  local home log
  home=$(make_home notfound)
  log="$TMP_ROOT/notfound.log"
  add_worker "$home" gone 100 absent
  pause_record "$home" gone 900 4
  sustained_pass "$home" notfound 1000 >/dev/null
  assert_not_contains "$(cat "$log")" "control gone" "a worker whose backlog item is not found was paused"
  run_relief "$home" notfound 5 2000 >/dev/null
  assert_contains "$(cat "$log")" "send gone" "a paused worker whose backlog item is gone stayed paused"
  assert_absent "$home/state/load-relief/paused/gone" "the pause record of a worker whose item is gone was kept"
  pass "a NOT_FOUND backlog answer is no hold: such a worker is never paused, and its existing pause is lifted"
}

test_overlapping_check_does_not_act() {
  local home log out rc i first_pid
  home=$(make_home overlap)
  log="$TMP_ROOT/overlap.log"
  add_worker "$home" w 100 4
  cat > "$TMP_ROOT/overlap-control" <<SH
#!/usr/bin/env bash
printf 'control %s\n' "\$*" >> "\$FM_RELIEF_LOG"
i=0
while [ ! -f "$TMP_ROOT/overlap.release" ] && [ "\$i" -lt 600 ]; do sleep 0.1; i=\$((i + 1)); done
SH
  run_relief "$home" overlap 200 1000 >/dev/null
  run_relief "$home" overlap 200 1061 > "$TMP_ROOT/overlap.first" &
  first_pid=$!
  i=0
  while ! grep -q 'control w interrupt' "$log" 2>/dev/null && [ "$i" -lt 300 ]; do sleep 0.1; i=$((i + 1)); done
  assert_contains "$(cat "$log")" "control w interrupt" "setup: the first check never reached its interrupt"
  rc=0; out=$(run_relief "$home" overlap 5 1062) || rc=$?
  expect_code 0 "$rc" "an overlapping check did not exit 0: $out"
  assert_contains "$out" "another check pass holds" "an overlapping check did not report the lock"
  assert_not_contains "$(cat "$log")" "send w" "an overlapping check resumed a worker another pass was pausing"
  : > "$TMP_ROOT/overlap.release"
  wait "$first_pid"
  assert_present "$home/state/load-relief/paused/w" "the first pass lost its pause record to the overlapping check"
  rc=0; out=$(run_relief "$home" overlap 5 1100) || rc=$?
  assert_contains "$(cat "$log")" "send w" "the lock was not released after the first pass"
  pass "a check that finds another pass holding the per-home lock exits 0 without acting"
}

test_resume_waits_for_an_in_flight_lifecycle_action() {
  local home log holder
  home=$(make_home inflight)
  log="$TMP_ROOT/inflight.log"
  add_worker "$home" w 100 4
  pause_record "$home" w 900 4
  # A live process holds the worker's lifecycle lock, as an orphaned
  # interrupt from a dead pass would.
  sleep 60 &
  holder=$!
  mkdir -p "$home/state/.control-w.lock"
  printf '%s\n' "$holder" > "$home/state/.control-w.lock/pid"
  run_relief "$home" inflight 5 2000 >/dev/null
  assert_not_contains "$(cat "$log")" "send w" "a worker was resumed while a lifecycle action held its lock"
  assert_present "$home/state/load-relief/paused/w" "the pause record was dropped while a lifecycle action held the lock"
  kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null
  run_relief "$home" inflight 5 2010 >/dev/null
  assert_contains "$(cat "$log")" "send w" "the resume did not proceed once the lifecycle lock was free"
  assert_absent "$home/state/.control-w.lock" "the resume left the worker's lifecycle lock behind"
  pass "a resume waits while the worker's lifecycle lock is held, and proceeds and releases it afterwards"
}

test_control_refusal_before_delivery_records_no_pause() {
  local home code log
  for code in 5 6; do
    home=$(make_home "refuse$code")
    log="$TMP_ROOT/refuse$code.log"
    printf 'echo "error: refused" >&2\nexit %s\n' "$code" >> "$TMP_ROOT/refuse$code-control"
    add_worker "$home" w 100 4
    sustained_pass "$home" "refuse$code" 1000 >/dev/null
    assert_contains "$(cat "$log")" "control w interrupt" "the refused interrupt was never attempted (exit $code)"
    assert_absent "$home/state/load-relief/paused/w" "a control refusal before delivery left a pause record (exit $code)"
    assert_not_contains "$(cat "$home/state/w.status" 2>/dev/null)" "paused [key=load-relief]" "a control refusal before delivery wrote a pause line (exit $code)"
  done
  pass "an interrupt refused before anything was sent records no pause and writes no line"
}

test_interrupt_is_bound_to_its_own_pause_record() {
  local home log
  home=$(make_home tokbind)
  log="$TMP_ROOT/tokbind.log"
  add_worker "$home" w 100 4
  cat > "$TMP_ROOT/tokbind-control" <<'SH'
#!/usr/bin/env bash
printf 'control %s record=%s token=%s held=%s\n' "$*" "${FM_CONTROL_REQUIRE_RECORD:-}" "${FM_CONTROL_REQUIRE_TOKEN:-}" \
  "$(grep -c -xF -- "token=${FM_CONTROL_REQUIRE_TOKEN:-none}" "${FM_CONTROL_REQUIRE_RECORD:-/dev/null}" 2>/dev/null)" >> "$FM_RELIEF_LOG"
SH
  sustained_pass "$home" tokbind 1000 >/dev/null
  assert_contains "$(cat "$log")" "record=$home/state/load-relief/paused/w token=" "the interrupt was not bound to the worker's pause record"
  assert_contains "$(cat "$log")" "held=1" "the interrupt's token was not the one its pause record holds"
  assert_not_contains "$(cat "$log")" "token= " "the interrupt carried an empty token"
  printf 'echo "error: record changed" >&2\nexit 7\n' >> "$TMP_ROOT/tokbind-control"
  : > "$log"
  rm -f "$home/state/load-relief/paused/w"
  : > "$home/state/w.status"
  printf 'sustain-secs=60\n' > "$home/config/load-relief"
  rm -f "$home/state/load-relief/high-since"
  sustained_pass "$home" tokbind 3000 >/dev/null
  assert_absent "$home/state/load-relief/paused/w" "a token refusal left this pass's own pause record behind"
  assert_not_contains "$(cat "$home/state/w.status")" "paused [key=load-relief]" "an interrupt refused for a changed record wrote a pause line"
  pass "each interrupt is bound to its own pause record's token, and a token refusal writes no pause line"
}

test_generationless_worker_is_never_paused() {
  local home
  home=$(make_home nogen)
  fm_write_meta "$home/state/legacy.meta" "kind=ship" "backend=tmux" "harness=claude"
  printf 'legacy 9\n' >> "$home/prios"
  add_worker "$home" bound 100 1
  sustained_pass "$home" nogen 1000 >/dev/null
  assert_not_contains "$(cat "$TMP_ROOT/nogen.log")" "control legacy" "a worker with no spawn_gen was interrupted"
  assert_contains "$(cat "$TMP_ROOT/nogen.log")" "control bound interrupt" "the generation-bound worker was not paused instead"
  pass "a worker with no spawn_gen is never paused, so no interrupt runs unbound"
}

test_generationless_record_does_not_bind_a_bound_worker() {
  local home
  home=$(make_home nogenrec)
  add_worker "$home" w 100 4
  mkdir -p "$home/state/load-relief/paused"
  printf 'id=w\npaused_epoch=900\nstate=paused\n' > "$home/state/load-relief/paused/w"
  run_relief "$home" nogenrec 5 2000 >/dev/null
  assert_not_contains "$(cat "$TMP_ROOT/nogenrec.log")" "send w" "a record with no spawn_gen steered a generation-bound worker"
  assert_absent "$home/state/load-relief/paused/w" "a record with no spawn_gen was kept for a generation-bound worker"
  pass "a pause record whose spawn_gen differs from the worker's, even empty, is dropped rather than resumed"
}

test_outcome_during_interrupt_writes_no_pause() {
  local home how
  for how in finished pr; do
    home=$(make_home "admit$how")
    add_worker "$home" w 100 4
    if [ "$how" = finished ]; then
      printf 'done [at=1]: finished\n' > "$home/late-line"; printf 'w.status\n' > "$home/late-file"
    else
      printf 'pr=https://example.invalid/pull/1\n' > "$home/late-line"; printf 'w.meta\n' > "$home/late-file"
    fi
    # The outcome lands while the interrupt is being admitted.
    cat >> "$TMP_ROOT/admit$how-control" <<'SH'
cat "$FM_HOME/late-line" >> "$FM_HOME/state/$(cat "$FM_HOME/late-file")"
printf 'wait=%s\n' "${FM_LEASE_COMMAND_LOCK_WAIT:-}" >> "$FM_RELIEF_LOG"
SH
    sustained_pass "$home" "admit$how" 1000 >/dev/null
    assert_contains "$(cat "$TMP_ROOT/admit$how.log")" "control w interrupt" "the interrupt never ran ($how)"
    assert_contains "$(cat "$TMP_ROOT/admit$how.log")" "wait=1" "the interrupt's lease wait was not bounded ($how)"
    assert_absent "$home/state/load-relief/paused/w" "a worker whose outcome landed during the interrupt kept a pause record ($how)"
    assert_not_contains "$(cat "$home/state/w.status" 2>/dev/null)" "paused [key=load-relief]" "a pause line masked an outcome that landed during the interrupt ($how)"
  done
  pass "a worker that finishes or records its PR while its interrupt is admitted gets no record and no pause line"
}

test_done_before_the_pause_line_is_not_resumed() {
  local home how
  for how in paused resolved; do
    home=$(make_home "tail$how")
    add_worker "$home" w 100 4
    pause_record "$home" w 900 4
    # The worker's done landed just before relief's own bookkeeping line.
    printf 'working [at=800]: on it\ndone [at=950]: finished\n%s [key=load-relief] [at=951]: load relief bookkeeping\n' "$how" > "$home/state/w.status"
    run_relief "$home" "tail$how" 5 2000 >/dev/null
    assert_not_contains "$(cat "$TMP_ROOT/tail$how.log")" "send w" "a worker whose done preceded a load-relief $how line was steered to resume"
    assert_absent "$home/state/load-relief/paused/w" "a finished worker kept its pause record behind a load-relief $how line"
    sustained_pass "$home" "tail$how" 3000 >/dev/null
    assert_not_contains "$(cat "$TMP_ROOT/tail$how.log")" "control w" "a finished worker was interrupted behind a load-relief $how line"
  done
  pass "a done that precedes relief's own paused or resolved line is still seen, so the finished worker is neither resumed nor paused"
}

test_done_during_resume_steer_stays_the_last_line() {
  local home
  home=$(make_home doneresume)
  add_worker "$home" w 100 4
  pause_record "$home" w 900 4
  printf 'paused [key=load-relief] [at=900]: load relief: interrupted in place\n' > "$home/state/w.status"
  cat > "$TMP_ROOT/doneresume-send" <<'SH'
#!/usr/bin/env bash
printf 'send %s\n' "$*" >> "$FM_RELIEF_LOG"
printf 'done [at=1999]: finished\n' >> "$FM_HOME/state/$1.status"
SH
  run_relief "$home" doneresume 5 2000 >/dev/null
  assert_contains "$(cat "$TMP_ROOT/doneresume.log")" "send w" "the resume steer never ran"
  assert_absent "$home/state/load-relief/paused/w" "the resumed worker's pause record was kept"
  assert_contains "$(tail -n 1 "$home/state/w.status")" "done [at=1999]" "a resolved line was appended after a done that landed during the resume steer"
  pass "a worker that finishes during its resume steer keeps done as its last status line"
}

test_relaunch_during_interrupt_writes_no_pause() {
  local home log out verdict
  for verdict in 1 0; do
    home=$(make_home "midrelaunch$verdict")
    log="$TMP_ROOT/midrelaunch$verdict.log"
    add_worker "$home" w 100 4
    cat > "$TMP_ROOT/midrelaunch$verdict-control" <<SH
#!/usr/bin/env bash
printf 'control %s\n' "\$*" >> "\$FM_RELIEF_LOG"
sed -i.bak 's/^spawn_gen=.*/spawn_gen=s999.1/' "\$FM_HOME/state/w.meta"
rm -f "\$FM_HOME/state/w.meta.bak"
exit $verdict
SH
    out=$(sustained_pass "$home" "midrelaunch$verdict" 1000)
    assert_equals "control w interrupt" "$(cat "$log")" "setup: the interrupt was not attempted"
    assert_absent "$home/state/load-relief/paused/w" "a pause record survived a relaunch during the interrupt (control exit $verdict)"
    assert_not_contains "$(cat "$home/state/w.status" 2>/dev/null)" "paused [key=load-relief]" "a pause line landed on the replacement worker (control exit $verdict)"
    assert_contains "$out" "w was relaunched during the interrupt" "the relaunch during the interrupt was not reported (control exit $verdict)"
  done
  pass "a worker relaunched during its interrupt gets no pause record and no paused line, refused or delivered"
}

test_eligibility_change_after_selection_blocks_the_interrupt() {
  local home log change
  for change in decision ready-pr finished; do
    home=$(make_home "late$change")
    log="$TMP_ROOT/late$change.log"
    printf 'sustain-secs=60\npause-per-check=2\n' > "$home/config/load-relief"
    add_worker "$home" first 300 9
    add_worker "$home" second 200 8
    case "$change" in
      decision) printf 'needs-decision [key=q] [at=5]: which way\n' > "$home/late-line"; printf 'second.status\n' > "$home/late-file" ;;
      ready-pr) printf 'pr=https://example.invalid/pr/2\n' > "$home/late-line"; printf 'second.meta\n' > "$home/late-file" ;;
      finished) printf 'done [at=5]: finished\n' > "$home/late-line"; printf 'second.status\n' > "$home/late-file" ;;
    esac
    cat > "$home/late-act" <<'ACT'
cat "$FM_HOME/late-line" >> "$FM_HOME/state/$(cat "$FM_HOME/late-file")"
ACT
    cat > "$TMP_ROOT/late$change-control" <<'SH'
#!/usr/bin/env bash
printf 'control %s\n' "$*" >> "$FM_RELIEF_LOG"
if [ "$1" = first ]; then . "$FM_HOME/late-act"; fi
exit 0
SH
    sustained_pass "$home" "late$change" 1000 >/dev/null
    assert_equals "control first interrupt" "$(cat "$log")" "a worker that became ineligible ($change) after selection was interrupted"
    assert_absent "$home/state/load-relief/paused/second" "a pause record was written for a worker that became ineligible ($change)"
  done
  pass "a decision, ready PR, or finished status that lands after selection blocks that worker's interrupt"
}

test_hold_raised_before_resume_steer_blocks_it() {
  local home log
  home=$(make_home latehold)
  log="$TMP_ROOT/latehold.log"
  add_worker "$home" w 100 4
  pause_record "$home" w 900 4
  # The first backlog read (selection) has no hold; every later one is held.
  cat > "$TMP_ROOT/latehold-tasks" <<'SH'
#!/usr/bin/env bash
[ "$1" = show ] || exit 2
n=$(cat "$FM_HOME/reads" 2>/dev/null || echo 0)
echo $((n + 1)) > "$FM_HOME/reads"
held=no
[ "$n" -ge 1 ] && held=yes
printf 'task:\n  id: %s\n  title: t\n  state: in_flight\n  kind: task\n  priority: 4\n  held: %s\n  body: ""\n' "$2" "$held"
SH
  run_relief "$home" latehold 5 2000 >/dev/null
  assert_equals "" "$(cat "$log")" "a worker held after selection was still steered to resume"
  assert_present "$home/state/load-relief/paused/w" "the held worker's pause record was dropped"
  pass "a captain hold raised between resume selection and the steer keeps the worker paused"
}

test_relaunched_record_drop_clears_its_pause_line() {
  local home
  home=$(make_home dropclear)
  add_worker "$home" w 100 4
  mkdir -p "$home/state/load-relief/paused"
  printf 'id=w\npaused_epoch=900\npriority=4\nspawn_gen=s50.1\nstate=paused\n' > "$home/state/load-relief/paused/w"
  printf 'paused [key=load-relief] [at=900]: load relief: interrupted in place\n' > "$home/state/w.status"
  run_relief "$home" dropclear 200 1000 >/dev/null
  assert_absent "$home/state/load-relief/paused/w" "a mismatched record survived a high-load pass"
  assert_contains "$(cat "$home/state/w.status")" "resolved [key=load-relief]" "the false load-relief pause on the replacement was not resolved"
  assert_equals "" "$(cat "$TMP_ROOT/dropclear.log")" "dropping a mismatched record steered or interrupted a worker"
  pass "a record dropped because its worker was relaunched is swept at any load and resolves its pause line"
}

test_last_check_records_the_outcome() {
  local home out rc
  home=$(make_home lastcheck)
  printf 'bogus=1\n' > "$home/config/load-relief"
  rc=0; out=$(run_relief "$home" lastcheck 18 1000) || rc=$?
  expect_code 1 "$rc" "a malformed relief config did not refuse: $out"
  assert_contains "$out" "unknown key 'bogus'" "the refusal no longer reaches the caller's stderr"
  assert_contains "$(cat "$home/state/load-relief/last-check")" "exit=1" "last-check did not record the refusal's exit status"
  assert_contains "$(cat "$home/state/load-relief/last-check")" "stderr=fm-load-relief: config/load-relief line 1: unknown key 'bogus'" "last-check did not record the refusal text"
  printf 'sustain-secs=60\n' > "$home/config/load-relief"
  run_relief "$home" lastcheck 5 1010 >/dev/null
  assert_contains "$(cat "$home/state/load-relief/last-check")" "exit=0" "last-check did not record a clean pass"
  assert_absent "$home/state/load-relief/.check.lock" "a finished pass left its lock behind"
  pass "each non-dry check records its exit status and diagnostics in last-check and releases its lock"
}

test_levels_reports_the_relief_levels() {
  local home out rc
  home=$(make_home levels)
  out=$(run_levels "$home")
  assert_equals "$(printf 'ceiling=20\nresume_below=15\nbasis=max-load1\npaused=0')" "$out" "levels did not report the max-load1 ceiling"
  printf 'ceiling=30\nresume-below=10\n' > "$home/config/load-relief"
  pause_record "$home" w 900 4
  out=$(run_levels "$home")
  assert_equals "$(printf 'ceiling=30\nresume_below=10\nbasis=load-relief ceiling\npaused=1')" "$out" "levels did not report the load-relief ceiling and the paused count"
  : > "$home/config/load-relief"
  printf '4\n' > "$home/config/lane-capacity"
  out=$(run_levels "$home")
  assert_equals "$(printf 'ceiling=16\nresume_below=12\nbasis=logical cores\npaused=1')" "$out" "levels did not fall back to the core count"
  printf 'bogus=1\n' > "$home/config/load-relief"
  rc=0; out=$(run_levels "$home") || rc=$?
  expect_code 1 "$rc" "levels accepted a malformed relief config: $out"
  : > "$home/config/load-relief"
  printf '4\nmax-load1 0\n' > "$home/config/lane-capacity"
  rc=0; out=$(run_levels "$home") || rc=$?
  expect_code 1 "$rc" "levels accepted max-load1 0: $out"
  assert_contains "$out" "max-load1 '0' needs a positive number" "levels did not name the zero max-load1"
  pass "levels reports the ceiling, resume level, basis, and paused count, and refuses a malformed config"
}

test_spawn_gen_binding_is_passed_to_interrupt_and_resume
test_candidate_relaunched_after_selection_is_not_interrupted
test_not_found_backlog_item_lifts_its_pause
test_overlapping_check_does_not_act
test_relaunch_during_interrupt_writes_no_pause
test_done_before_the_pause_line_is_not_resumed
test_done_during_resume_steer_stays_the_last_line
test_generationless_worker_is_never_paused
test_generationless_record_does_not_bind_a_bound_worker
test_outcome_during_interrupt_writes_no_pause
test_interrupt_is_bound_to_its_own_pause_record
test_control_refusal_before_delivery_records_no_pause
test_resume_waits_for_an_in_flight_lifecycle_action
test_eligibility_change_after_selection_blocks_the_interrupt
test_hold_raised_before_resume_steer_blocks_it
test_relaunched_record_drop_clears_its_pause_line
test_last_check_records_the_outcome
test_levels_reports_the_relief_levels
test_backlog_read_failure_blocks_pause_and_preserves_existing_pause
test_unrelated_resolution_does_not_hide_a_standing_external_pause
test_sustained_high_pauses_lowest_then_falling_resumes
test_priority_tie_pauses_newest_dispatch
test_unprioritized_pauses_first_and_absent_never
test_pr_ready_lane_is_not_paused
test_waiting_worker_is_not_paused_and_decision_survives
test_late_steer_ack_keeps_finished_scout_ineligible
test_finished_pause_record_dropped_without_steer
test_tab_separated_max_load1_sets_ceiling
test_resume_waits_below_hysteresis_and_staggers
test_failed_interrupt_keeps_uncertain_record
test_failed_interrupts_stay_within_pause_limit
test_default_backend_and_harness_variant_are_paused
test_buried_decision_is_never_paused
test_decision_after_pause_defers_resume
test_uninterruptible_worker_is_not_a_candidate
test_stale_high_since_restarts_window
test_resume_runs_without_lane_or_with_malformed_config
test_replaced_worker_record_is_dropped
test_resume_below_at_or_over_ceiling_refuses
test_no_lane_capacity_is_a_noop
