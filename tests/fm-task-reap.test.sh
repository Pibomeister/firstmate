#!/usr/bin/env bash
# Behavioral coverage for bin/fm-task-reap.sh against real processes: it stops a
# closed task's stamped processes and nothing else. A live task, a missing
# receipt, an unstamped process, another home's task of the same id, a young
# process, a shared daemon and a reused PID are all left running.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

command -v node >/dev/null 2>&1 || { echo "skip: node is required"; exit 0; }

TMP_ROOT=$(fm_test_tmproot fm-task-reap)
REAP="$ROOT/bin/fm-task-reap.sh"
SPAWNED="$TMP_ROOT/spawned"
: > "$SPAWNED"
OUT=
RC=0
PID=

# shellcheck disable=SC2329 # Invoked by the EXIT trap.
stop_spawned() {
  local p
  while IFS= read -r p; do kill -KILL "$p" 2>/dev/null; wait "$p" 2>/dev/null; done < "$SPAWNED"
}
trap 'stop_spawned; fm_test_cleanup' EXIT

# new_home <name>
new_home() {
  H="$TMP_ROOT/$1"
  mkdir -p "$H/state" "$H/data"
  H=$(cd "$H" && pwd -P)
}

closed_task() {  # <id>
  mkdir -p "$H/data/$1"
  printf 'closeout v1 task=%s\n' "$1" > "$H/data/$1/closeout.receipt"
}

# start_node <home> <task-id> <node args...>: a real process carrying the stamp a
# spawn gives a worker; node is used because macOS hides the environment of
# system binaries.
start_node() {
  local home=$1 id=$2
  shift 2
  env FM_TASK_ID="$id" FM_TASK_INBOX="$home/state/$id.inbox" node "$@" >/dev/null 2>&1 &
  PID=$!
  printf '%s\n' "$PID" >> "$SPAWNED"
  ready "$PID"
}

# start <home> <task-id> [script args...]
start() {
  local home=$1 id=$2
  shift 2
  local script=${1:-'setTimeout(function () {}, 120000)'}
  [ "$#" -eq 0 ] || shift
  start_node "$home" "$id" -e "$script" "$@"
}

ready() {  # <pid>
  local i=0
  while [ "$i" -lt 100 ]; do
    case "$(ps -o command= -p "$1" 2>/dev/null)" in *node*) return 0 ;; esac
    i=$((i + 1))
    sleep 0.1
  done
  fail "process $1 did not start"
}

alive() { kill -0 "$1" 2>/dev/null && [ "$(ps -o state= -p "$1" 2>/dev/null | cut -c1)" != Z ]; }

reap() {
  RC=0
  OUT=$(env -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE FM_HOME="$H" \
    PATH="${EXTRA_PATH:+$EXTRA_PATH:}$PATH" bash "$REAP" "$@" 2>&1) || RC=$?
}

test_closed_task_processes_are_stopped_and_nothing_else() {
  new_home main
  local mine stubborn plain other_task other_home
  closed_task t1
  start "$H" t1; mine=$PID
  start "$H" t1 'process.on("SIGTERM", function () {}); setTimeout(function () {}, 120000)'; stubborn=$PID
  node -e 'setTimeout(function () {}, 120000)' >/dev/null 2>&1 &
  plain=$!
  printf '%s\n' "$plain" >> "$SPAWNED"
  ready "$plain"
  start "$H" t10; other_task=$PID
  start "$TMP_ROOT/another-home" t1; other_home=$PID
  sleep 1

  reap task t1 --min-age 0 --dry-run
  expect_code 3 "$RC" "a dry run with work to do exits 3: $OUT"
  assert_contains "$OUT" "would-reap pid=$mine " "the dry run names the process"
  alive "$mine" || fail "a dry run must signal nothing"

  reap task t1 --min-age 0
  expect_code 0 "$RC" "every stamped process is gone: $OUT"
  ! alive "$mine" || fail "the stamped process survived"
  ! alive "$stubborn" || fail "a process ignoring TERM survived"
  assert_contains "$OUT" "reaped pid=$mine " "the reaped process is listed"
  alive "$plain" || fail "an unstamped process was stopped"
  alive "$other_task" || fail "another task's process was stopped"
  alive "$other_home" || fail "another home's task of the same id was stopped"
  pass "only the closed task's stamped processes are stopped"
}

test_live_or_unclosed_tasks_are_refused() {
  new_home live
  local p
  start "$H" t2; p=$PID
  reap task t2 --min-age 0
  expect_code 1 "$RC" "a task with no receipt is refused: $OUT"
  closed_task t2
  : > "$H/state/t2.meta"
  reap task t2 --min-age 0
  expect_code 1 "$RC" "a task with an owner record is refused: $OUT"
  alive "$p" || fail "a refused task's process was stopped"
  pass "a live task or one without a receipt is never reaped"
}

test_young_processes_and_shared_daemons_are_kept() {
  new_home young
  local young daemon mention
  closed_task t3
  start "$H" t3; young=$PID
  reap task t3
  expect_code 3 "$RC" "a young process leaves the task unfinished: $OUT"
  assert_contains "$OUT" "young pid=$young " "the young process is reported"
  alive "$young" || fail "a process under the default age was stopped"
  printf 'setTimeout(function () {}, 120000)\n' > "$H/chrome-devtools-axi-bridge.js"
  start_node "$H" t3 "$H/chrome-devtools-axi-bridge.js"; daemon=$PID
  # An argument that merely mentions a shared daemon protects nothing.
  start "$H" t3 'setTimeout(function () {}, 120000)' 'restart the no-mistakes daemon'; mention=$PID
  reap task t3 --min-age 0
  expect_code 3 "$RC" "a spared daemon leaves the task unfinished: $OUT"
  assert_contains "$OUT" "spared pid=$daemon " "the shared daemon is reported"
  alive "$daemon" || fail "a shared daemon was stopped"
  ! alive "$young" || fail "the task's own process should now be stopped"
  ! alive "$mention" || fail "a process naming a daemon in an argument was spared"
  pass "young processes and shared daemons are kept and reported"
}

test_reused_pid_is_not_signalled() {
  new_home reuse
  local p fake real
  closed_task t4
  start "$H" t4; p=$PID
  real=$(command -v ps)
  fake=$(fm_fakebin "$TMP_ROOT/reuse-bin")
  # The start time reads differently on every call, as it would when the PID
  # passed to another process after the listing.
  cat > "$fake/ps" <<SH
#!/usr/bin/env bash
case "\$*" in
  *lstart=*) printf 'start-%s-%s\n' "\$\$" "\$RANDOM" ;;
  *) exec "$real" "\$@" ;;
esac
SH
  chmod +x "$fake/ps"
  EXTRA_PATH="$fake" reap task t4 --min-age 0
  alive "$p" || fail "a process whose identity changed was signalled: $OUT"
  assert_contains "$OUT" "changed pid=$p " "the change is reported"
  expect_code 3 "$RC" "an unconfirmed process leaves the task unfinished: $OUT"
  pass "a PID whose start time changed is never signalled"
}

test_sweep_covers_closed_tasks_only() {
  new_home sweep
  local closed live
  closed_task done1
  closed_task busy1
  : > "$H/state/busy1.meta"
  start "$H" done1; closed=$PID
  start "$H" busy1; live=$PID
  sleep 2
  reap sweep --min-age 1
  expect_code 0 "$RC" "sweep exits 0: $OUT"
  ! alive "$closed" || fail "sweep left a closed task's old process"
  alive "$live" || fail "sweep stopped a live task's process"
  reap --bogus
  expect_code 2 "$RC" "unknown arguments are usage errors"
  reap task '../x'
  expect_code 2 "$RC" "a task id with a path is refused"
  pass "sweep reaps closed tasks and skips live ones"
}

test_closed_task_processes_are_stopped_and_nothing_else
test_live_or_unclosed_tasks_are_refused
test_young_processes_and_shared_daemons_are_kept
test_reused_pid_is_not_signalled
test_sweep_covers_closed_tasks_only
