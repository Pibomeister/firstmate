#!/usr/bin/env bash
# Public adapter/runner regression: one detached attachment delivers an advisory
# gate or CI-ready return to its task inbox, without worker-side polling.
set -u
# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

TMP_ROOT=$(fm_test_tmproot fm-pipeline-wait)
export FM_PROCEVENT_CLAIM_ROOT="$TMP_ROOT/claims"
FAKE=$(fm_fakebin "$TMP_ROOT/fake")
fm_test_fake_tmux_send "$FAKE"
export PATH="$FAKE:$PATH"
cat > "$FAKE/no-mistakes" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$NM_FIXTURE_ROOT/calls"
case "$*" in
  'axi run --wait 24h') ;;
  'axi status') cat "$NM_FIXTURE_ROOT/status"; exit 0 ;;
  'axi logs --step ci --run RUN1 --full') cat "$NM_FIXTURE_ROOT/ci-log"; exit 0 ;;
  'daemon status') cat "$NM_FIXTURE_ROOT/daemon" 2>/dev/null || printf '● daemon running\n'; exit 0 ;;
  *) exit 90 ;;
esac
# The CLI's bare reattach outside the run's submitted or current head.
if [ -e "$NM_FIXTURE_ROOT/refuse" ]; then
  printf 'error: "--intent or --intent-file is required to start a run"\n'
  printf 'help[1]: "Pass the user\047s goal with --intent TEXT"\n'
  exit 2
fi
if [ -e "$NM_FIXTURE_ROOT/timeout" ]; then
  rm -f "$NM_FIXTURE_ROOT/timeout"
  printf 'error: wait of 24h0m0s elapsed while driving the run\n'
  printf 'help[1]: "This bounded hold ended; it is not a pipeline failure"\n'
  exit 1
fi
while [ ! -e "$NM_FIXTURE_ROOT/trigger" ]; do
  [ "$SECONDS" -lt 60 ] || exit 75
  sleep 0.05
done
cat "$NM_FIXTURE_ROOT/return"
exit "$(cat "$NM_FIXTURE_ROOT/exit")"
SH
chmod +x "$FAKE/no-mistakes"

adapter() { FM_HOME="$HOME_FIXTURE" "$ROOT/bin/fm-procevent-no-mistakes.sh" "$@"; }
runner() { FM_HOME="$HOME_FIXTURE" "$ROOT/bin/fm-procevent.sh" "$@"; }
attaches() { grep -c '^axi run ' "$HOME_FIXTURE/calls"; }
prepare() {
  HOME_FIXTURE="$TMP_ROOT/$1"
  export NM_FIXTURE_ROOT="$HOME_FIXTURE"
  mkdir -p "$HOME_FIXTURE/state" "$HOME_FIXTURE/workdir"
  printf 'window=fmtest:fm-ship\nworktree=%s/workdir\nproject=fmtest\n' "$HOME_FIXTURE" > "$HOME_FIXTURE/state/ship.meta"
  printf '0\n' > "$HOME_FIXTURE/exit"
  : > "$HOME_FIXTURE/calls"
  fm_test_track_procevent_home "$HOME_FIXTURE"
}
await_result() {
  local i=0
  while [ "$i" -lt 1000 ]; do
    for RESULT in "$HOME_FIXTURE/state/procevent-inbox/"*.result; do
      [ -f "$RESULT" ] && return 0
    done
    i=$((i + 1)); sleep 0.05
  done
  fail 'attachment did not capture its return'
}

prepare gate
printf 'gate: review\nfindings[1]{id,action,description}:\n  r1,ask-user,decision required\n' > "$HOME_FIXTURE/return"
out=$(adapter arm ship 2>&1) || fail "arm did not confirm a listener: $out"
case "$out" in *'armed: '*) ;; *) fail "arm returned no confirmed listener: $out" ;; esac
adapter arm ship > "$TMP_ROOT/rearm.out" 2>&1 && fail 'duplicate arm started a second attachment'
FM_HOME="$HOME_FIXTURE/" "$ROOT/bin/fm-procevent-no-mistakes.sh" arm ship \
  > "$TMP_ROOT/alias.out" 2>&1 && fail 'equivalent home spelling started a second attachment'
for f in "$HOME_FIXTURE/state/procevent-inbox/"*.result; do
  [ ! -e "$f" ] || fail 'result appeared before the external condition cleared'
done
: > "$HOME_FIXTURE/trigger"
await_result
[ "$(adapter classify "$RESULT")" = gate ] || fail 'gate was not classified'
adapter read "$RESULT" | grep 'r1,ask-user,decision required' >/dev/null || fail 'finding changed in capture'
SOURCE=${RESULT##*/}; SOURCE=${SOURCE%.*.result}
SEQ=${RESULT%.result}; SEQ=${SEQ##*.}
runner reconcile >/dev/null 2>&1
runner reconcile >/dev/null 2>&1
[ "$(wc -l < "$HOME_FIXTURE/calls" | tr -d ' ')" = 1 ] || fail 'reconcile repeated an attachment with an open result'
set -- "$HOME_FIXTURE/state/ship.inbox/"*.msg
[ "$#" = 1 ] && [ -f "$1" ] || fail 'result did not reach exactly one task inbox record'
REC=$1
grep 'advisory' "$REC" >/dev/null || fail 'completion was not identified as advisory'
[ ! -e "${RESULT%.result}.handled" ] || fail 'capture was acknowledged before worker handling'
# A response-not-sent crash leaves both records recoverable; a later durable
# handling/escalation may acknowledge the source while the inbox still survives.
runner handled "$SOURCE" "$SEQ" >/dev/null || fail 'source acknowledgement failed'
[ -f "$REC" ] || fail 'source acknowledgement removed the unhandled inbox record'
runner reconcile >/dev/null 2>&1
[ -f "$REC" ] || fail 'partial acknowledgement lost the inbox recovery record'
mv "$REC" "$HOME_FIXTURE/state/ship.inbox/handled/"
runner handled "$SOURCE" "$SEQ" >/dev/null || fail 'repeat source acknowledgement failed'
runner reconcile >/dev/null 2>&1
for f in "$HOME_FIXTURE/state/ship.inbox/"*.msg; do [ ! -e "$f" ] || fail 'handled inbox record was resurrected'; done
pass 'gate capture remains recoverable until explicit handling; reconciliation and acknowledgements are idempotent'

prepare timeout-ci
: > "$HOME_FIXTURE/timeout"
printf 'outcome: checks-passed\nhelp[1]:\n  PR https://example.test/owner/repo/pull/1\n' > "$HOME_FIXTURE/return"
out=$(adapter arm ship 2>&1) || fail "CI attachment failed: $out"
: > "$HOME_FIXTURE/trigger"
await_result
[ "$(adapter classify "$RESULT")" = checks-passed ] || fail 'CI readiness waited for a terminal run instead'
[ "$(attaches)" = 2 ] || fail 'elapsed hold did not reattach inside the listener'
pass 'elapsed hold reattaches without a worker turn and CI-ready returns before merge'

for shape in error unknown empty; do
  prepare "$shape"
  case "$shape" in
    error) printf 'error: daemon unavailable\n' > "$HOME_FIXTURE/return"; printf '1\n' > "$HOME_FIXTURE/exit" ;;
    unknown) printf 'unrecognized response\n' > "$HOME_FIXTURE/return" ;;
    empty) : > "$HOME_FIXTURE/return" ;;
  esac
  : > "$HOME_FIXTURE/trigger"
  out=$(adapter arm ship 2>&1) || fail "completed $shape attachment did not arm/capture: $out"
  await_result
  expected=unknown; [ "$shape" != error ] || expected=error
  [ "$(adapter classify "$RESULT")" = "$expected" ] || fail "$shape result was silently treated as running or successful"
  grep 'attachment-exit:' "$RESULT" >/dev/null || fail 'capture omitted the CLI return status'
done
pass 'CLI errors, unknown and empty returns wake visibly with the return status'

prepare invalid
adapter arm missing > "$TMP_ROOT/missing.out" 2>&1 && fail 'missing task endpoint was accepted'
rm -f "$HOME_FIXTURE/state/ship.meta"
printf 'window=fmtest:fm-ship\nworktree=/nonexistent/fm-l3\nproject=fmtest\n' > "$HOME_FIXTURE/state/ship.meta"
adapter arm ship > "$TMP_ROOT/missing-dir.out" 2>&1 && fail 'missing worktree was accepted'
pass 'unusable task routing refuses before a successful wait'

# Run the real watcher reconciliation between registration and readiness, so
# the attachment has already completed when ensure-listening takes its stamp.
prepare precompleted
printf 'outcome: checks-passed\n' > "$HOME_FIXTURE/return"
: > "$HOME_FIXTURE/trigger"
export FM_TEST_REAL_BASH
FM_TEST_REAL_BASH=$(command -v bash)
export FM_TEST_CODE_ROOT="$ROOT"
cat > "$FAKE/bash" <<'SH'
#!/bin/bash
if [ "${1-}" = "$FM_TEST_CODE_ROOT/bin/fm-procevent.sh" ] && [ "${2-}" = ensure-listening ]; then
  "$FM_TEST_REAL_BASH" "$1" reconcile >/dev/null 2>&1 || exit 91
  ready=0
  for ignored in $(seq 1 200); do
    for result in "$NM_FIXTURE_ROOT/state/procevent-inbox/"*.result; do
      [ ! -f "$result" ] || ready=1
    done
    if [ "$ready" -eq 1 ] && [ ! -e "$FM_PROCEVENT_CLAIM_ROOT/${3-}.claim" ]; then break; fi
    ready=0
    sleep 0.05
  done
  [ "$ready" -eq 1 ] || exit 92
  : > "$NM_FIXTURE_ROOT/captured-before-readiness"
fi
exec "$FM_TEST_REAL_BASH" "$@"
SH
chmod +x "$FAKE/bash"
out=$(adapter arm ship 2>&1) || fail "an already-captured completion failed readiness: $out"
[ -e "$HOME_FIXTURE/captured-before-readiness" ] || fail 'readiness race fixture did not complete before the check'
[ "$(wc -l < "$HOME_FIXTURE/calls" | tr -d ' ')" = 1 ] || fail 'readiness restarted a completed attachment'
pass 'a watcher-captured result confirms readiness without starting another attachment'
rm -f "$FAKE/bash"

# A refused bare reattach is quiet only while this branch's run keeps working.
REAL_SLEEP=$(command -v sleep)
cat > "$FAKE/sleep" <<SH
#!/usr/bin/env bash
[ "\$1" != 60 ] || set -- 1
exec "$REAL_SLEEP" "\$@"
SH
chmod +x "$FAKE/sleep"
REFUSAL='error: "--intent or --intent-file is required to start a run"'
status_running() {  # <ci-step-status>
  cat <<EOF
run:
  id: "RUN1"
  branch: fm/task
  status: running
  head: "abc1234"
  findings: none
  steps[2]{step,status,findings,duration_ms}:
    review,completed,0,0
    ci,$1,0,0
EOF
}
status_gate() { status_running pending; printf 'gate:\n  step: review\n'; }
prepare_refused() {  # <case>
  prepare "$1"
  git init -q -b fm/task "$HOME_FIXTURE/workdir"
  fm_git_identity
  git -C "$HOME_FIXTURE/workdir" commit -q --allow-empty -m base
  : > "$HOME_FIXTURE/refuse"
}
arm_refused() { out=$(adapter arm ship 2>&1) || fail "refused attachment did not arm: $out"; }
still_waiting() {
  local i=0
  while [ "$(attaches)" -lt 2 ]; do
    i=$((i + 1)); [ "$i" -lt 400 ] || fail 'refused attach on a working run did not retry'
    sleep 0.05
  done
  for f in "$HOME_FIXTURE/state/procevent-inbox/"*.result; do
    [ ! -e "$f" ] || fail 'refused attach woke the worker while its run was still working'
  done
}
captured() { adapter read "$RESULT" | grep -F -- "$1" >/dev/null || fail "capture omitted: $1"; }
captured_refusal() {
  [ "$(adapter classify "$RESULT")" = error ] || fail 'refused attach was not classified as an error'
  captured "$REFUSAL"
  captured "local-checkout: branch=fm/task head=$(git -C "$HOME_FIXTURE/workdir" rev-parse HEAD)"
}
read_only_calls() {
  if grep -E -- '--intent|rerun|respond' "$HOME_FIXTURE/calls" >/dev/null; then
    fail 'listener sent an intent, rerun or respond'
  fi
}

prepare_refused refused-gate
status_running pending > "$HOME_FIXTURE/status"
arm_refused
still_waiting
# The listener is polling this file, so publish the new status whole.
status_gate > "$HOME_FIXTURE/status.new"
mv "$HOME_FIXTURE/status.new" "$HOME_FIXTURE/status"
await_result
captured_refusal
captured 'step: review'
set -- "$HOME_FIXTURE/state/procevent-inbox/"*.result
[ "$#" = 1 ] || fail 'refused attach captured more than once'
read_only_calls
pass 'refused attach waits on a working run and captures the refusal with the gate it reaches'

prepare_refused refused-reattach
status_running pending > "$HOME_FIXTURE/status"
printf 'outcome: checks-passed\n' > "$HOME_FIXTURE/return"
: > "$HOME_FIXTURE/trigger"
arm_refused
still_waiting
rm -f "$HOME_FIXTURE/refuse"
await_result
[ "$(adapter classify "$RESULT")" = checks-passed ] || fail 'drive return after a refused attach was not captured'
read_only_calls
pass 'a later accepted attach captures the drive return'

prepare_refused refused-daemon-down
status_running pending > "$HOME_FIXTURE/status"
arm_refused
still_waiting
printf '○ daemon not running\n' > "$HOME_FIXTURE/daemon"
await_result
captured_refusal
read_only_calls
pass 'refused attach stops waiting once the daemon is down, though the run record still says running'

for shape in none other-branch terminal; do
  prepare_refused "refused-$shape"
  case "$shape" in
    none) printf 'current_branch: fm/task\nruns_on_current_branch: 0\n' > "$HOME_FIXTURE/status" ;;
    other-branch) status_running pending | sed 's|fm/task|fm/other|' > "$HOME_FIXTURE/status" ;;
    terminal) { status_running completed | sed 's/status: running/status: completed/'; printf 'outcome: passed\n'; } > "$HOME_FIXTURE/status" ;;
  esac
  arm_refused
  await_result
  captured_refusal
  [ "$shape" != terminal ] || captured 'outcome: passed'
  [ "$(attaches)" = 1 ] || fail "$shape: refused attach retried without a working run"
  read_only_calls
done
pass 'refused attach with no working run on this branch wakes at once as an error'

for ci in green no-checks; do
  prepare_refused "refused-ci-$ci"
  status_running running > "$HOME_FIXTURE/status"
  printf 'CI checks running, waiting for results...\n' > "$HOME_FIXTURE/ci-log"
  arm_refused
  still_waiting
  case "$ci" in
    green) printf 'all CI checks passed - still monitoring until merged or closed\n' >> "$HOME_FIXTURE/ci-log" ;;
    no-checks) printf 'no CI checks reported - still monitoring until merged or closed\n' >> "$HOME_FIXTURE/ci-log" ;;
  esac
  await_result
  captured_refusal
  captured "ci-checks: $ci"
  read_only_calls
done
pass 'refused attach returns once the ci monitor reads green or no-checks, without waiting for merge'
