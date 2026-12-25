#!/usr/bin/env bash
# Deterministic return-catch-up gate and return-brief regression.
#
# Covers the second half of the 2026-07-14 incident: an away-mode blocked event
# survived in durable state, but the ordinary return request could proceed to
# Bearings before Firstmate owned remediation. The shared script now stops,
# drains, preserves evidence, and holds ordinary WORK until every live open
# `blocked:` event is resolved or durably reclassified. Reporting is not work:
# Bearings renders behind the catch-up gate and surfaces the catch-up posture
# as content, so a returning captain still gets the picture.
# The brief cases pin the away-posture redesign's return: the brief is composed
# from the archived posture record, the outcome store, the held set, and the
# status logs, health first, and the gate shrinks to what the away session could
# not fix.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-afk-return-tests)

install_runner() {  # <case-dir>
  local dir=$1
  mkdir -p "$dir/bin" "$dir/home/state" "$dir/home/data" "$dir/home/config"
  cp "$ROOT/bin/fm-afk-return.sh" "$dir/bin/"
  cp "$ROOT/bin/fm-auto-away.sh" "$dir/bin/"
  cp "$ROOT/bin/fm-wake-lib.sh" "$dir/bin/"
  cp "$ROOT/bin/fm-bash-compat-lib.sh" "$dir/bin/"
  cp "$ROOT/bin/fm-lock-lib.sh" "$dir/bin/"
  cp "$ROOT/bin/fm-path-lib.sh" "$dir/bin/"
  cp "$ROOT/bin/fm-classify-lib.sh" "$dir/bin/"
  # fm-timeout-lib.sh: the shared hard bound fm-classify-lib.sh sources for the
  # wedge detector's bounded worktree write probe.
  cp "$ROOT/bin/fm-timeout-lib.sh" "$dir/bin/"
  # The return brief's durable sources: the posture-record owner, the outcome
  # store owner, and the backlog reader with its tasks-axi probe.
  cp "$ROOT/bin/fm-afk-contract.sh" "$dir/bin/"
  cp "$ROOT/bin/fm-backend.sh" "$dir/bin/"
  cp "$ROOT/bin/fm-branch-outcome.sh" "$dir/bin/"
  cp "$ROOT/bin/fm-tasks-axi-lib.sh" "$dir/bin/"
  cp "$ROOT/bin/fm-hold-reason-lib.sh" "$dir/bin/"
  cp "$ROOT/bin/fm-backlog-transition-lib.sh" "$dir/bin/"
  # The merge-notification marker reader behind the brief's landed section.
  cp "$ROOT/bin/fm-pr-lib.sh" "$dir/bin/"
  cp "$ROOT/bin/fm-supervision-engine-lib.sh" "$dir/bin/"
  cp "$ROOT/bin/fm-postmortem-checklist.sh" "$dir/bin/"
  fm_test_tasks_toml "$dir/home/.tasks.toml"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$dir/home/data/backlog.md"
  # The fake stop mirrors the real one's ordering: the away flag goes, then the
  # posture record is archived through its owner.
  cat > "$dir/bin/fm-afk-launch.sh" <<'SH'
#!/usr/bin/env bash
[ "${1:-}" = stop ] || exit 2
printf 'stop\n' >> "$FM_HOME/stop.log"
rm -f "$FM_HOME/state/.afk"
if [ -e "$FM_HOME/state/.fail-terminal-stop-once" ]; then
  rm -f "$FM_HOME/state/.fail-terminal-stop-once"
  exit 1
fi
rm -f "$FM_HOME/state/.afk-daemon-terminal"
"$(dirname "$0")/fm-afk-contract.sh" archive >/dev/null
SH
  cat > "$dir/bin/fm-wake-drain.sh" <<'SH'
#!/usr/bin/env bash
file="$FM_HOME/state/.fake-drain"
if [ "${1:-}" = --ack-through ]; then
  [ "${3:-}" = --recovery-generation ] && [ "${4:-}" = fixture-generation ] || exit 2
  printf '%s\n' "$2" >> "$FM_HOME/state/.fake-drain-acks"
  : > "$file"
  exit 0
fi
if [ -s "$file" ]; then
  cat "$file"
  sequence=$(awk -F '\t' '$2 ~ /^[0-9]+$/ && $2 > max { max=$2 } END { print max + 0 }' "$file")
  printf 'WAKE_ACK_REQUIRED: after handling completes run bin/fm-wake-drain.sh --ack-through %s --recovery-generation fixture-generation\n' "$sequence" >&2
fi
SH
  chmod +x "$dir/bin/"*.sh
}

run_return() {  # <case-dir> <mode>
  local dir=$1 mode=$2
  FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/home/state" "$dir/bin/fm-afk-return.sh" "$mode" 2>&1
}

ack_return() {  # <case-dir> <return-output>
  local dir=$1 output=$2 sequence generation
  sequence=$(printf '%s\n' "$output" | sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]*$/\1/p' | tail -1)
  generation=$(printf '%s\n' "$output" | sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' | tail -1)
  [ -n "$sequence" ] && [ -n "$generation" ] || fail "return output lacked a generation-bound post-handling acknowledgement: $output"
  FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/home/state" \
    "$dir/bin/fm-wake-drain.sh" --ack-through "$sequence" --recovery-generation "$generation"
}

seed_live_blocker() {  # <case-dir> <backend> <key>
  local dir=$1 backend=$2 key=$3 target
  case "$backend" in
    tmux) target='synthetic:fm-repair-task' ;;
    herdr) target='fm-lab-synthetic:w1:p2' ;;
  esac
  cat > "$dir/home/state/repair-task.meta" <<EOF
window=$target
backend=$backend
kind=ship
EOF
  printf 'blocked [key=%s]: firstmate can refresh the synthetic token\n' "$key" > "$dir/home/state/repair-task.status"
}

test_return_gate_owns_remediation_and_reports_catchup_to_bearings() {
  local dir out rc gate wake_count i toon gate_header
  dir="$TMP_ROOT/ordering"
  install_runner "$dir"
  seed_live_blocker "$dir" herdr synthetic-dependency
  {
    printf '## In flight\n\n## Queued\n'
    i=1
    while [ "$i" -le 20 ]; do
      printf -- '- [ ] queued-%02d - Queued gate %02d (repo: sample) (kind: ship) (since 2026-06-%02d)\n' \
        "$i" "$i" "$i"
      i=$((i + 1))
    done
    printf '\n## Done\n'
  } > "$dir/home/data/backlog.md"
  date +%s > "$dir/home/state/.afk"
  printf 'repair-task.status: blocked synthetic dependency\n' > "$dir/home/state/.subsuper-escalations"
  printf 'fm away-mode inject WEDGED: 4555s undelivered\n' > "$dir/home/state/.subsuper-inject-wedged"
  printf 'unknown wake: frobnicate: handled\n' > "$dir/home/state/.subsuper-unknown-acked"
  {
    printf '1784074271\t2\tsignal\trepair-task.status\tsignal: synthetic status\n'
    printf 'wake annotation: latest wake-EVENT observed at drain, not current state: repair-task.status: blocked synthetic dependency\n'
  } > "$dir/home/state/.fake-drain"

  set +e
  out=$(run_return "$dir" begin)
  rc=$?
  set -e
  [ "$rc" -eq 3 ] || fail "return begin should gate on a live blocker (rc=$rc): $out"
  gate="$dir/home/state/.afk-return-catchup"
  [ -s "$gate" ] || fail "return begin did not persist its fail-closed catch-up gate"
  assert_present "$dir/home/state/.captain-message-epoch" "ordinary return did not reset automatic-away activity"
  assert_contains "$out" 'firstmate-actionable blocker: repair-task [key=synthetic-dependency]' "return output did not assign blocker remediation to Firstmate"
  grep -F $'evidence\twake\t1784074271' "$gate" >/dev/null || fail "drained wake evidence was not retained in the durable gate"
  grep -F $'evidence\twake\twake annotation: latest wake-EVENT observed at drain, not current state: repair-task.status: blocked synthetic dependency' "$gate" >/dev/null \
    || fail "the separate drain annotation was not retained as away-return evidence"
  grep -F $'evidence\twedge\tfm away-mode inject WEDGED: 4555s undelivered' "$gate" >/dev/null || fail "wedge evidence was not retained in the durable gate"
  grep -F $'evidence\tescalation\trepair-task.status: blocked synthetic dependency' "$gate" >/dev/null || fail "buffered escalation evidence was not retained in the durable gate"
  [ "$(wc -l < "$dir/home/stop.log" | tr -d ' ')" -eq 1 ] || fail "return begin did not stop away mode exactly once"
  [ -s "$dir/home/state/.fake-drain" ] || fail "blocked return acknowledged its emitted wake before handling completed"
  [ ! -e "$dir/home/state/.fake-drain-acks" ] || fail "blocked return crossed the post-handling acknowledgement boundary"

  # The captain is back and asking for the picture: Bearings reports the
  # catch-up posture as content rather than refusing. The blocked worker still
  # projects as its own Underway row, and the catch-up posture is a separate
  # action-free Charted Next gate row that never becomes a Captain's Call entry.
  out=$(FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/home/state" "$ROOT/bin/fm-bearings-snapshot.sh" --json 2>&1) \
    || fail "Bearings should render behind the return catch-up gate: $out"
  # The live projected state of the blocked worker follows its endpoint, which
  # this fixture deliberately does not stand up; what the gate must no longer
  # do is stop the fleet read, so the worker has to reach Underway at all.
  printf '%s' "$out" | jq -e '
    (.in_flight | any(.id == "repair-task"))
    and (.gates[0].id == "(return-catchup)" and .gates[0].filed == null)
    and (.gates | length == 21)
    and ([.gates[] | select(.id | startswith("queued-"))] | length == 20)
    and (.gates | any(.id == "(return-catchup)"
                      and .owner == "(main)"
                      and .reason == "away-return catch-up"
                      and (.title | test("^1 blocker"))))
    and ([.decisions_open[].id] | index("(return-catchup)") | not)' >/dev/null \
    || fail "Bearings did not reserve the catch-up posture outside bounded action-free gate rows: $out"
  toon=$(FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/home/state" "$ROOT/bin/fm-bearings-snapshot.sh" 2>&1) \
    || fail "default Bearings should render behind the return catch-up gate: $toon"
  gate_header=$(printf '%s\n' "$toon" | awk '/^gates\[[0-9]+\]\{/ { print; exit }')
  assert_contains "$gate_header" '{id,title,blocked_by,reason,owner,filed}' "catch-up removed filed from the TOON gate schema"
  assert_contains "$toon" '2026-06-20' "catch-up removed durable gate dates from default Bearings output"

  # The guard itself still separates its two branches by exit status, so an
  # active away window keeps refusing while catch-up reports.
  set +e
  out=$(FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/home/state" "$dir/bin/fm-afk-return.sh" guard 2>&1)
  rc=$?
  set -e
  [ "$rc" -eq 4 ] || fail "the catch-up branch should be distinguishable by exit status (rc=$rc): $out"
  assert_contains "$out" 'return catch-up is pending' "the catch-up refusal did not point to the shared return owner"

  # Restart/re-entry is idempotent: no second stop, no duplicate catch-up line,
  # and the same unresolved blocker remains authoritative.
  set +e
  out=$(run_return "$dir" begin)
  rc=$?
  set -e
  [ "$rc" -eq 3 ] || fail "repeated begin should preserve the unresolved gate"
  [ "$(wc -l < "$dir/home/stop.log" | tr -d ' ')" -eq 1 ] || fail "repeated begin stopped an already-stopped daemon twice"
  wake_count=$(grep -c $'^evidence\twake\t1784074271' "$gate" || true)
  [ "$wake_count" -eq 1 ] || fail "repeated begin duplicated retained wake evidence ($wake_count copies)"
  [ "$(grep -c $'^evidence\twedge\t' "$gate" || true)" -eq 1 ] || fail "repeated begin duplicated retained wedge evidence"
  [ "$(grep -c $'^evidence\tescalation\t' "$gate" || true)" -eq 1 ] || fail "repeated begin duplicated retained escalation evidence"

  printf 'resolved [key=synthetic-dependency]: refreshed the synthetic token and resumed the task\n' >> "$dir/home/state/repair-task.status"
  out=$(run_return "$dir" check) || fail "resolved blocker did not clear return catch-up: $out"
  FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/home/state" "$ROOT/bin/fm-bearings-snapshot.sh" --json \
    | jq -e '[.gates[].id] | index("(return-catchup)") | not' >/dev/null \
    || fail "the cleared gate left the catch-up posture row in Bearings"
  assert_contains "$out" 'catch-up clear' "successful check did not announce that ordinary work may proceed"
  [ ! -e "$gate" ] || fail "successful check left the return gate behind"
  [ ! -e "$dir/home/state/.subsuper-escalations" ] || fail "successful check left delivered escalation state behind"
  [ ! -e "$dir/home/state/.subsuper-inject-wedged" ] || fail "successful check left the wedge marker behind"
  [ ! -e "$dir/home/state/.subsuper-unknown-acked" ] || fail "successful check left the away session's unknown-wake acknowledgements behind"
  [ -s "$dir/home/state/.fake-drain" ] || fail "successful return consumed its wake before handling completed"
  [ ! -e "$dir/home/state/.fake-drain-acks" ] || fail "successful return acknowledged its wake inside evidence publication"
  assert_contains "$out" 'WAKE_ACK_REQUIRED: after handling completes' "successful return did not hand acknowledgement to the handling turn"
  ack_return "$dir" "$out" || fail "post-handling acknowledgement failed"
  [ ! -s "$dir/home/state/.fake-drain" ] || fail "explicit post-handling acknowledgement left the handled wake durable"
  [ "$(cat "$dir/home/state/.fake-drain-acks" 2>/dev/null || true)" = 2 ] \
    || fail "explicit post-handling acknowledgement used the wrong wake sequence"

  out=$(run_return "$dir" check) || fail "an already-clear repeated check should be idempotent: $out"
  [ ! -e "$gate" ] || fail "idempotent clear check recreated a gate"
  pass "return catch-up owns live blocker remediation, reports itself to Bearings as content, preserves evidence once, and clears idempotently"
}

test_explicit_reclassification_requires_durable_reason() {
  local backend dir out rc
  for backend in tmux herdr; do
    dir="$TMP_ROOT/reclassify-$backend"
    install_runner "$dir"
    seed_live_blocker "$dir" "$backend" vendor-release
    date +%s > "$dir/home/state/.afk"
    : > "$dir/home/state/.fake-drain"
    set +e
    out=$(run_return "$dir" begin)
    rc=$?
    set -e
    [ "$rc" -eq 3 ] || fail "$backend blocker did not open the return gate"

    # A pause alone cannot mask the keyed blocker. The old concern must be
    # explicitly resolved with the durable reclassification reason first.
    printf 'paused [key=vendor-release]: waiting for the synthetic vendor window\n' >> "$dir/home/state/repair-task.status"
    set +e
    out=$(run_return "$dir" check)
    rc=$?
    set -e
    [ "$rc" -eq 3 ] || fail "$backend pause silently masked an unresolved blocked key"

    printf 'resolved [key=vendor-release]: reclassified as an external wait because the synthetic vendor owns the next event\n' >> "$dir/home/state/repair-task.status"
    printf 'paused [key=vendor-release]: waiting for the synthetic vendor window\n' >> "$dir/home/state/repair-task.status"
    out=$(run_return "$dir" check) || fail "$backend durable reclassification did not clear the return gate: $out"
    [ ! -e "$dir/home/state/.afk-return-catchup" ] || fail "$backend reclassification left a gate behind"
  done
  pass "tmux and Herdr blockers require the same explicit durable reclassification before ordinary work"
}

test_captain_decision_does_not_masquerade_as_firstmate_blocker() {
  local dir out
  dir="$TMP_ROOT/captain-decision"
  install_runner "$dir"
  cat > "$dir/home/state/decision-task.meta" <<'EOF'
window=synthetic:fm-decision-task
backend=tmux
kind=ship
EOF
  printf 'needs-decision [key=api-shape]: captain must choose the synthetic API shape\n' > "$dir/home/state/decision-task.status"
  date +%s > "$dir/home/state/.afk"
  printf '1784074271\t1\tsignal\tdecision-task.status\tsignal: synthetic decision\n' > "$dir/home/state/.fake-drain"
  out=$(run_return "$dir" begin) || fail "approval decision should not be treated as a firstmate blocker: $out"
  assert_contains "$out" 'catch-up wake:' "approval decision notification was not surfaced in catch-up"
  [ ! -e "$dir/home/state/.afk-return-catchup" ] || fail "approval decision incorrectly opened a firstmate blocker gate"
  pass "needs-decision remains reportable without masquerading as a firstmate-actionable blocker"
}

test_evidence_publication_failure_preserves_wake_for_redrain() {
  local dir out rc gate
  dir="$TMP_ROOT/evidence-publication-failure"
  install_runner "$dir"
  gate="$dir/home/state/.afk-return-catchup"
  printf '1784074271\t7\tsignal\trecovery-task.status\tsignal: recover after output failure\n' \
    > "$dir/home/state/.fake-drain"
  : > "$dir/read-only-output"

  set +e
  FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/home/state" \
    "$dir/bin/fm-afk-return.sh" begin 3< "$dir/read-only-output" >&3 2> "$dir/failed.err"
  rc=$?
  set -e
  [ "$rc" -eq 3 ] || fail "evidence publication failure should retain catch-up (rc=$rc)"
  [ -s "$dir/home/state/.fake-drain" ] || fail "publication failure removed the unhandled durable wake"
  [ ! -e "$dir/home/state/.fake-drain-acks" ] || fail "publication failure acknowledged the wake before delivery"
  [ -s "$gate" ] || fail "publication failure did not retain the catch-up gate"

  out=$(run_return "$dir" check) || fail "publication retry did not complete catch-up: $out"
  assert_contains "$out" 'catch-up wake: 1784074271' "publication retry did not re-drain the durable wake"
  assert_contains "$out" 'WAKE_ACK_REQUIRED: after handling completes' "publication retry did not return acknowledgement to the handling turn"
  [ -s "$dir/home/state/.fake-drain" ] || fail "successful evidence publication consumed the wake before handling"
  [ ! -e "$dir/home/state/.fake-drain-acks" ] || fail "successful evidence publication acknowledged the wake before handling"
  [ ! -e "$gate" ] || fail "successful publication retry left the catch-up gate pending"

  out=$(run_return "$dir" check) || fail "return did not recover after interruption before acknowledgement: $out"
  assert_contains "$out" 'catch-up wake: 1784074271' "interrupted handling did not re-drain the published wake"
  [ -s "$dir/home/state/.fake-drain" ] || fail "interrupted handling lost the published wake"
  ack_return "$dir" "$out" || fail "explicit acknowledgement after replay failed"
  [ ! -s "$dir/home/state/.fake-drain" ] || fail "explicit acknowledgement did not consume the replayed wake"
  [ "$(cat "$dir/home/state/.fake-drain-acks" 2>/dev/null || true)" = 7 ] \
    || fail "explicit acknowledgement after replay used the wrong wake sequence"
  pass "AFK return re-drains published wakes until handling acknowledges"
}

test_away_reentry_refuses_pending_return_gate() {
  local dir out rc
  dir="$TMP_ROOT/reentry"
  mkdir -p "$dir/home/state" "$dir/home/data" "$dir/home/config"
  printf 'schema\tfm-afk-return.v1\nphase\tblocked\n' > "$dir/home/state/.afk-return-catchup"
  set +e
  out=$(FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/home/state" "$ROOT/bin/fm-afk-launch.sh" start-native 2>&1)
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "away re-entry succeeded while return catch-up was pending"
  assert_contains "$out" 'return catch-up is still pending' "away re-entry refusal did not explain the pending owner"
  [ ! -e "$dir/home/state/.afk" ] || fail "away re-entry wrote .afk despite the pending return gate"
  pass "away-mode re-entry fails closed while the prior return catch-up is pending"
}

test_return_is_mode_agnostic_for_quiet_mode() {
  # kunchenguid/firstmate#2356's /quiet off calls this exact script, unchanged
  # - it must behave identically whether state/.afk declares "away" or
  # "quiet", since return_guard/return_reconcile only ever test presence.
  local dir out
  dir="$TMP_ROOT/quiet-mode-return"
  install_runner "$dir"
  printf 'quiet\n%s\n' "$(date +%s)" > "$dir/home/state/.afk"
  : > "$dir/home/state/.fake-drain"

  out=$(run_return "$dir" begin) || fail "return did not succeed cleanly against a quiet-mode flag: $out"
  assert_contains "$out" 'catch-up clear' "quiet-mode return did not announce ordinary work may proceed"
  [ ! -e "$dir/home/state/.afk" ] || fail "quiet-mode return left the mode flag behind"
  [ "$(wc -l < "$dir/home/stop.log" | tr -d ' ')" -eq 1 ] || fail "quiet-mode return did not stop the daemon exactly once"
  pass "/quiet off's return path behaves identically for a quiet-content flag as for a legacy away-content one"
}

test_return_continues_when_activity_stamp_fails() {
  local dir out
  dir="$TMP_ROOT/stamp-failure-return"
  install_runner "$dir"
  printf 'quiet\n%s\n' "$(date +%s)" > "$dir/home/state/.afk"
  : > "$dir/home/state/.fake-drain"
  mkdir "$dir/home/state/.captain-message-epoch"

  out=$(run_return "$dir" begin 2>&1) || fail "an activity stamp failure aborted the return: $out"
  assert_contains "$out" 'could not record automatic-away activity' "the stamp failure was not reported"
  assert_contains "$out" 'catch-up clear' "the return did not finish after a stamp failure"
  [ ! -e "$dir/home/state/.afk" ] || fail "a stamp failure left the away flag behind"
  pass "an automatic-away activity stamp failure warns and the ordinary return still completes"
}

test_check_retries_recorded_terminal_teardown() {
  local dir gate out rc
  dir="$TMP_ROOT/terminal-teardown"
  install_runner "$dir"
  gate="$dir/home/state/.afk-return-catchup"
  date +%s > "$dir/home/state/.afk"
  printf 'herdr\tsynthetic:pane\tsynthetic-workspace\n' > "$dir/home/state/.afk-daemon-terminal"
  touch "$dir/home/state/.fail-terminal-stop-once"

  set +e
  out=$(run_return "$dir" begin)
  rc=$?
  set -e
  [ "$rc" -eq 3 ] || fail "failed terminal teardown should keep return catch-up gated (rc=$rc): $out"
  [ -e "$gate" ] || fail "failed terminal teardown cleared the return gate"
  [ -e "$dir/home/state/.afk-daemon-terminal" ] || fail "failed terminal teardown discarded its durable record"
  [ ! -e "$dir/home/state/.afk" ] || fail "failed terminal teardown did not preserve stop ordering"

  out=$(run_return "$dir" check) || fail "check did not retry recorded terminal teardown: $out"
  [ ! -e "$dir/home/state/.afk-daemon-terminal" ] || fail "successful check left the terminal teardown record behind"
  [ ! -e "$gate" ] || fail "successful terminal teardown retry left the return gate behind"
  [ "$(wc -l < "$dir/home/stop.log" | tr -d ' ')" -eq 2 ] || fail "check did not retry terminal teardown exactly once"
  pass "check retries recorded terminal teardown and keeps catch-up gated until success"
}

# --- the return brief -------------------------------------------------------
# Rendered from durable records only: the archived away-posture record, the
# outcome store, the held set, and the status logs. Health comes first, then
# the mandate, then what waits on the captain, then what could not be fixed;
# the blocker gate shrinks to what the away session could not fix.

contract_in() {  # <case-dir> <args...>
  local dir=$1
  shift
  FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/home/state" "$dir/bin/fm-afk-contract.sh" "$@"
}

outcome_in() {  # <case-dir> <args...>
  local dir=$1
  shift
  FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/home/state" "$dir/bin/fm-branch-outcome.sh" "$@"
}

line_of() {  # <haystack> <needle> -> 1-based line number of the first match, or empty
  printf '%s\n' "$1" | grep -n -F -- "$2" | head -1 | cut -d: -f1
}

test_return_brief_composes_from_record_store_and_held_set() {
  local dir out rc gate health_line words_line waiting_line failed_line second
  dir="$TMP_ROOT/brief"
  install_runner "$dir"
  (cd "$dir/home" && tasks-axi add fix-windows 'Fix the windows lane' --file data/backlog.md >/dev/null \
    && tasks-axi hold fix-windows --reason 'awaiting the captain on the merge' --kind captain --file data/backlog.md >/dev/null) \
    || fail "could not seed the held backlog"
  contract_in "$dir" enter --words $'merge the windows fix when green, then cut a prerelease\nif the install deadlocks abort the competing run' >/dev/null 2>&1 || fail "could not confirm the away-posture record"
  # Two live blockers, one on a task with a captain-verdict outcome and one on a
  # task with a routine outcome. A third task failed outright.
  printf 'window=synthetic:fm-fix-windows\nbackend=tmux\nkind=ship\n' > "$dir/home/state/fix-windows.meta"
  printf 'blocked [key=token]: firstmate can refresh the token\n' > "$dir/home/state/fix-windows.status"
  printf 'window=synthetic:fm-other\nbackend=tmux\nkind=ship\n' > "$dir/home/state/other.meta"
  printf 'blocked [key=dep]: needs the upstream dependency\nneeds-decision [key=pick]: choose the target\n' > "$dir/home/state/other.status"
  printf 'window=synthetic:fm-dead\nbackend=tmux\nkind=scout\n' > "$dir/home/state/dead.meta"
  printf '%s\n' 'blocked [key=unread-steer-001]: unread steer 001.msg: check release' \
    'failed: the reproduction never compiled' \
    'resolved [key=unread-steer-001]: unread steer 001.msg acknowledged' > "$dir/home/state/dead.status"
  outcome_in "$dir" append --task fix-windows --verdict captain \
    --summary 'blocked on a token only the captain holds; held for return' --wake 'signal: fix-windows.status' >/dev/null \
    || fail "could not seed the captain outcome row"
  outcome_in "$dir" append --task other --verdict routine \
    --summary 'resent the steer; worker resumed' --wake 'stale: synthetic:fm-other' >/dev/null \
    || fail "could not seed the routine outcome row"
  # A near miss recorded first: it opens with the marker's words but not the
  # marker, so it is no action taken under them and the account must skip it.
  outcome_in "$dir" append --task held-note --verdict routine \
    --summary 'per your away instructions were unclear, so I held for your return' --wake 'signal: held-note.status' >/dev/null \
    || fail "could not seed the near-miss outcome row"
  # Two actions taken under the words, one routine and one escalated, each
  # opening its summary with the marker the branch prompt requires; the account
  # lists both and nothing else.
  outcome_in "$dir" append --task fix-windows --verdict routine \
    --summary 'per your away instructions: merged the windows fix PR once checks went green' --wake 'check: fix-windows merge poll' >/dev/null \
    || fail "could not seed the words-action outcome row"
  outcome_in "$dir" append --task prerelease --verdict captain \
    --summary 'per your away instructions: filed and dispatched the prerelease cut; it needs your review' --wake 'signal: prerelease.status' >/dev/null \
    || fail "could not seed the escalated words-action outcome row"
  outcome_in "$dir" append --task still-building --verdict routine --silent true \
    --summary 'per your away instructions: the check 1 worker is still building. Nothing new has happened; no action was taken.' >/dev/null \
    || fail "could not seed the silent no-change outcome row"
  touch "$dir/home/state/.last-watcher-beat"
  : > "$dir/home/state/.fake-drain"

  set +e
  out=$(run_return "$dir" begin)
  rc=$?
  set -e
  [ "$rc" -eq 3 ] || fail "the unreached blocker should still gate the return (rc=$rc): $out"
  gate="$dir/home/state/.afk-return-catchup"
  [ -e "$dir/home/state/afk-contracts" ] || fail "the return did not archive the away-posture record"
  [ ! -e "$dir/home/state/.afk-contract" ] || fail "the live away-posture record survived the return"
  assert_contains "$out" '=== Return brief (away ' "the brief did not open with the away window"
  assert_contains "$out" 'supervision ran through the away window with no detected gap' "health did not report the clean window"
  health_line=$(line_of "$out" 'Supervisor health:')
  words_line=$(line_of "$out" 'Your instructions:')
  waiting_line=$(line_of "$out" 'Waiting on you:')
  failed_line=$(line_of "$out" 'Tried and failed, or could not be fixed:')
  [ -n "$health_line" ] && [ -n "$words_line" ] && [ -n "$waiting_line" ] && [ -n "$failed_line" ] \
    || fail "the brief is missing a section: $out"
  [ "$health_line" -lt "$words_line" ] && [ "$words_line" -lt "$waiting_line" ] && [ "$waiting_line" -lt "$failed_line" ] \
    || fail "the brief sections are out of order (health $health_line, instructions $words_line, waiting $waiting_line, failed $failed_line)"
  assert_contains "$out" $'  your words at entry:\n    merge the windows fix when green, then cut a prerelease\n    if the install deadlocks abort the competing run\n' "the captain's verbatim words were not carried into the brief"
  assert_contains "$out" $'  the away session acted on them:\n    - fix-windows: per your away instructions: merged the windows fix PR once checks went green\n    - prerelease: per your away instructions: filed and dispatched the prerelease cut; it needs your review\nWaiting on you:\n' "the session's account listed something other than exactly the two actions taken under the words"
  assert_not_contains "$out" $'acted on them:\n    - other:' "an outcome that did not cite the words was listed as an action under them"
  assert_not_contains "$out" $'acted on them:\n    - held-note:' "a summary opening with the marker's words but no colon was listed as an action under them"
  assert_not_contains "$out" 'still building' "the return brief rendered a silent routine outcome"
  assert_not_contains "$out" 'not executed' "the brief still calls the words inert"
  assert_not_contains "$out" 'clause' "the brief still speaks of clauses"
  assert_contains "$out" 'fix-windows,queued,task' "the held backlog item was not listed under waiting on you"
  assert_contains "$out" 'awaiting the captain on the merge' "the hold reason was not listed"
  assert_contains "$out" 'other [key=pick] needs your decision: choose the target' "the open decision was not listed under waiting on you"
  assert_contains "$out" 'fix-windows: blocked on a token only the captain holds; held for return' "the captain-verdict outcome was not listed"
  assert_contains "$out" 'fix-windows [key=token] still blocked, firstmate remediates before ordinary work' "the blocker sharing a task with a captain outcome was exempted"
  assert_contains "$out" 'other [key=dep] still blocked, firstmate remediates before ordinary work' "the unreached blocker was not listed as could-not-fix"
  assert_contains "$out" 'dead: failed: the reproduction never compiled' "the failed task was not listed"
  assert_contains "$out" '4 routine outcome(s) recorded' "the routine outcome count was not reported"
  assert_contains "$out" 'other: resent the steer; worker resumed' "the routine outcome was not listed"
  assert_contains "$out" 'Cost: 6 supervision outcome(s) recorded (4 routine, 2 captain); 3 task(s) live at return.' "the cost line is wrong"
  assert_contains "$out" 'firstmate-actionable blocker: other [key=dep]' "the unreached blocker did not gate"
  assert_contains "$out" 'firstmate-actionable blocker: fix-windows [key=token]' "a captain outcome incorrectly exempted an open blocker"
  grep -F "$(printf 'contract\t')" "$gate" >/dev/null || fail "the gate did not retain the posture-record window"
  grep -F "$(printf 'evidence\thealth\t')" "$gate" >/dev/null || fail "the gate did not retain the health snapshot"

  # Remediate both blockers; the check re-renders the same brief from the
  # archived record and clears.
  printf 'resolved [key=dep]: the upstream dependency landed\n' >> "$dir/home/state/other.status"
  printf 'resolved [key=token]: the token was refreshed\n' >> "$dir/home/state/fix-windows.status"
  second=$(run_return "$dir" check) || fail "the remediated return did not clear: $second"
  assert_contains "$second" $'  your words at entry:\n    merge the windows fix when green, then cut a prerelease' "check did not re-render the words from the archived record"
  assert_contains "$second" 'fix-windows: per your away instructions: merged the windows fix PR' "check did not re-render the session account"
  assert_contains "$second" 'supervision ran through the away window with no detected gap' "check lost the health snapshot taken at begin"
  assert_contains "$second" 'catch-up clear' "check did not clear the gate"
  [ ! -e "$gate" ] || fail "the cleared check left the gate behind"
  FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/home/state" "$dir/bin/fm-afk-return.sh" guard \
    || fail "guard still refused after the record was archived and the gate cleared"
  pass "the return brief renders health, the words with the session account, waiting, could-not-fix, handled, and cost from durable records, and the gate shrinks to what the away session could not fix"
}

# Recovery evidence an intervening entry retained (state/.afk-carried-retained)
# is re-checked at the next return: a missing earlier archive gates even
# under a fresh posture, and restoring it clears catch-up.
test_retained_record_from_entry_still_gates_until_recovered() {
  local dir out rc gate retained missing second cycle backup
  dir="$TMP_ROOT/retained-record"
  install_runner "$dir"
  contract_in "$dir" enter --words 'watch the fleet' >/dev/null 2>&1 \
    || fail "could not enter the retained fixture posture"
  backup="$dir/valid-contract"
  cp "$dir/home/state/.afk-contract" "$backup"
  missing="$dir/home/state/afk-contracts/1790000000.afk-contract"
  retained="$dir/home/state/.afk-carried-retained"
  printf 'retained-record\t%s\n' "$missing" > "$retained"
  touch "$dir/home/state/.last-watcher-beat"
  : > "$dir/home/state/.fake-drain"

  set +e
  out=$(run_return "$dir" begin)
  rc=$?
  set -e
  gate="$dir/home/state/.afk-return-catchup"
  [ "$rc" -eq 3 ] || fail "a missing retained archive should still gate the return (rc=$rc): $out"
  assert_contains "$out" "retained away-posture record missing: $missing" "the brief did not name the missing retained archive"
  [ -e "$gate" ] || fail "the retained gate was not persisted"
  [ ! -e "$retained" ] || fail "the seeded gate did not take ownership of the retained evidence"

  for cycle in 1 2; do
    out=$(FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/home/state" FM_TEST_HARNESS=pi \
      "$ROOT/bin/fm-afk-launch.sh" enter --words "watch the fleet again $cycle" 2>&1) \
      || fail "re-entry $cycle refused the posture: $out"
    [ ! -e "$gate" ] || fail "re-entry $cycle did not consume the old gate"
    set +e
    out=$(run_return "$dir" begin)
    rc=$?
    set -e
    [ "$rc" -eq 3 ] || fail "re-entry $cycle lost the earlier archive obligation (rc=$rc): $out"
    assert_contains "$out" "retained away-posture record missing: $missing" "re-entry $cycle lost the earlier missing archive"
  done

  printf 'version: 1\n' > "$missing"
  set +e
  out=$(run_return "$dir" check)
  rc=$?
  set -e
  [ "$rc" -eq 3 ] || fail "an unreadable retained archive cleared catch-up (rc=$rc): $out"
  assert_contains "$out" "retained away-posture record unreadable: $missing" "check lost the unreadable retained archive"
  cp "$backup" "$missing" \
    || fail "could not restore the retained archive fixture"
  second=$(run_return "$dir" check) || fail "restoring the retained archive did not clear catch-up: $second"
  assert_contains "$second" 'catch-up clear' "check did not clear after retained recovery"
  [ ! -e "$gate" ] || fail "the cleared retained check left the gate behind"
  pass "a retained earlier archive gates the next return until it is restored valid"
}

test_retained_records_gate_after_launch_rollback() {
  local dir out rc final superseded backup gate
  dir="$TMP_ROOT/retained-after-rollback"
  install_runner "$dir"
  FM_HOME="$dir/home" FM_AFK_MODE=quiet "$dir/bin/fm-afk-contract.sh" enter >/dev/null
  run_return "$dir" begin >/dev/null || fail "could not create the earlier quiet receipt"
  final="$dir/home/state/afk-contracts/1790000000.afk-contract"
  superseded="$dir/home/state/afk-contracts/1790000000-superseded-1.afk-contract"
  gate="$dir/home/state/.afk-return-catchup"
  printf 'schema\tfm-afk-return.v1\nphase\tblocked\nretained-record\t%s\nsuperseded\t%s\n' "$final" "$superseded" > "$gate"
  out=$(FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/home/state" FM_TEST_HARNESS=pi \
    "$ROOT/bin/fm-afk-launch.sh" enter --words 'watch after recovery' 2>&1) \
    || fail "retained recovery refused entry: $out"
  backup="$dir/valid-contract"
  cp "$dir/home/state/.afk-contract" "$backup"
  set +e
  out=$(FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/home/state" FM_TEST_HARNESS=pi \
    "$ROOT/bin/fm-afk-launch.sh" start-native 2>&1)
  rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "the Pi native-launch refusal did not fail"
  out=$(FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/home/state" FM_TEST_HARNESS=pi \
    "$ROOT/bin/fm-afk-launch.sh" stop 2>&1) || fail "launch rollback failed: $out"
  [ ! -e "$dir/home/state/.afk-contract" ] && [ ! -e "$dir/home/state/.afk" ] \
    && [ ! -e "$gate" ] || fail "rollback did not leave the sidecar-only recovery state"

  set +e
  out=$(run_return "$dir" guard)
  rc=$?
  set -e
  [ "$rc" -eq 4 ] || fail "guard allowed work before retained recovery (rc=$rc): $out"
  assert_contains "$out" "$final" "guard did not name the retained archive"
  out=$(run_return "$dir" catchup-summary) || fail "summary omitted retained catch-up: $out"
  assert_contains "$out" "$final" "summary did not identify retained recovery"
  [ ! -e "$gate" ] || fail "the read-only guard or summary created a gate"

  set +e
  out=$(run_return "$dir" begin)
  rc=$?
  set -e
  [ "$rc" -eq 3 ] || fail "an old quiet receipt bypassed retained recovery (rc=$rc): $out"
  assert_contains "$out" "retained away-posture record missing: $final" "return skipped the retained archive without a current contract"
  assert_contains "$out" "superseded away-posture record missing: $superseded" "return skipped the superseded archive without a current contract"
  cp "$backup" "$final"
  printf 'version: 1\n' > "$superseded"
  set +e
  out=$(run_return "$dir" check)
  rc=$?
  set -e
  [ "$rc" -eq 3 ] || fail "partial archive recovery cleared catch-up (rc=$rc): $out"
  assert_contains "$out" "superseded away-posture record unreadable: $superseded" "check did not validate the remaining superseded archive"
  assert_not_contains "$out" "retained away-posture record missing: $final" "check kept the recovered final archive open"
  cp "$backup" "$superseded"
  out=$(run_return "$dir" check) || fail "valid retained archives did not clear catch-up: $out"
  [ ! -e "$gate" ] && [ ! -e "$dir/home/state/.afk-carried-retained" ] || fail "recovery left retained catch-up pending"
  [ -f "$dir/home/state/.quiet-exit-receipt" ] || fail "recovery deleted the earlier quiet receipt"
  pass "retained recovery gates guards, summaries, and returns after launch rollback, even beside an old quiet receipt"
}

test_return_recovers_interrupted_entry_handoff() {
  local stage dir out rc old_epoch new_epoch archive backup saved_gate gate section
  for stage in before-retain before-delete; do
    dir="$TMP_ROOT/interrupted-entry-$stage"
    install_runner "$dir"
    contract_in "$dir" enter --words 'earlier mandate' >/dev/null 2>&1 || fail "could not enter the earlier posture"
    old_epoch=$(contract_in "$dir" field entered_epoch)
    seed_live_blocker "$dir" tmux interrupted-entry
    touch "$dir/home/state/.last-watcher-beat"
    : > "$dir/home/state/.fake-drain"
    set +e
    out=$(run_return "$dir" begin)
    rc=$?
    set -e
    [ "$rc" -eq 3 ] || fail "the earlier blocker did not gate return (rc=$rc): $out"
    archive="$dir/home/state/afk-contracts/$old_epoch.afk-contract"
    backup="$dir/earlier-contract"
    cp "$archive" "$backup"
    rm "$archive"
    if [ "$stage" = before-delete ]; then
      printf 'resolved [key=interrupted-entry]: repaired the earlier blocker\n' >> "$dir/home/state/repair-task.status"
      set +e
      out=$(run_return "$dir" check)
      rc=$?
      set -e
      [ "$rc" -eq 3 ] || fail "the missing earlier archive did not retain catch-up (rc=$rc): $out"
    fi
    gate="$dir/home/state/.afk-return-catchup"
    saved_gate="$dir/earlier-gate"
    cp "$gate" "$saved_gate"
    sleep 1
    out=$(FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/home/state" FM_TEST_HARNESS=pi \
      "$ROOT/bin/fm-afk-launch.sh" enter --words 'current mandate' 2>&1) \
      || fail "the next posture refused entry: $out"
    new_epoch=$(contract_in "$dir" field entered_epoch)
    [ "$new_epoch" != "$old_epoch" ] || fail "the interruption fixture did not create a new window"
    cp "$saved_gate" "$gate"
    if [ "$stage" = before-retain ]; then
      rm "$dir/home/state/.afk-carried-retained"
    fi
    : > "$dir/home/state/.watcher-down"
    set +e
    out=$(run_return "$dir" begin)
    rc=$?
    set -e
    [ "$rc" -eq 3 ] || fail "$stage: interrupted entry lost recovery (rc=$rc): $out"
    section=$(printf '%s\n' "$out" | sed -n '/^Your instructions:$/,/^Waiting on you:$/p')
    assert_contains "$section" 'current mandate' "$stage: return presented the earlier mandate"
    assert_not_contains "$section" 'earlier mandate' "$stage: return used the earlier archive as current instructions"
    if [ "$stage" = before-retain ]; then
      assert_contains "$section" 'repair-task [key=interrupted-entry]' "interrupted entry lost its carried blocker"
    fi
    section=$(printf '%s\n' "$out" | sed -n '/^Supervisor health:$/,/^Your instructions:$/p')
    assert_contains "$section" 'GAP: watcher downtime' "$stage: old health suppressed the new window snapshot"
    assert_not_contains "$section" 'no detected gap' "$stage: historical health was displayed as current"
    assert_contains "$out" "retained away-posture record missing: $archive" "$stage: return lost the earlier archive obligation"
    [ "$(awk -F '\t' '$1 == "contract" { print $2 }' "$gate")" = "$new_epoch" ] \
      && [ "$(awk -F '\t' '$1 == "window" { print $2 }' "$gate")" = "$new_epoch" ] \
      || fail "$stage: the return gate retained the wrong window"
    cp "$backup" "$archive"
    printf 'resolved [key=interrupted-entry]: repaired the earlier blocker\n' >> "$dir/home/state/repair-task.status"
    out=$(run_return "$dir" check) || fail "$stage: recovered entry did not clear catch-up: $out"
    assert_contains "$out" 'current mandate' "$stage: retry lost the current instructions"
    assert_contains "$out" 'GAP: watcher downtime' "$stage: retry lost the new window snapshot"
    [ ! -e "$gate" ] || fail "$stage: recovered entry left the gate pending"
  done
  pass "return recovers both interrupted entry handoffs before choosing instructions, snapshots, and recovery obligations"
}

test_reentry_takes_fresh_health_and_engine_snapshots() {
  local dir out rc section now tab second
  dir="$TMP_ROOT/reentry-health"
  install_runner "$dir"
  contract_in "$dir" enter --words 'watch the fleet' >/dev/null 2>&1 \
    || fail "could not enter the health fixture posture"
  seed_live_blocker "$dir" tmux health-repair
  touch "$dir/home/state/.last-watcher-beat"
  : > "$dir/home/state/.fake-drain"
  set +e
  out=$(run_return "$dir" begin)
  rc=$?
  set -e
  [ "$rc" -eq 3 ] || fail "the health fixture blocker did not retain catch-up (rc=$rc): $out"
  assert_contains "$out" 'supervision ran through the away window with no detected gap' "the first window was not healthy"

  out=$(FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/home/state" FM_TEST_HARNESS=pi \
    "$ROOT/bin/fm-afk-launch.sh" enter --words 'watch the next window' 2>&1) \
    || fail "the second health window refused entry: $out"
  : > "$dir/home/state/.watcher-down"
  now=$(date +%s)
  tab=$(printf '\t')
  seed_host_latch "$dir" 2 300 "$((now + 300))" "$now${tab}latch${tab}errors=2${tab}cooldown=300s"
  set +e
  out=$(run_return "$dir" begin)
  rc=$?
  set -e
  [ "$rc" -eq 3 ] || fail "the second health window lost its blocker (rc=$rc): $out"
  section=$(printf '%s\n' "$out" | sed -n '/^Supervisor health:$/,/^Your instructions:$/p')
  assert_contains "$section" 'GAP: watcher downtime' "historical healthy evidence hid the new outage"
  assert_not_contains "$section" 'no detected gap' "historical healthy evidence was displayed as current health"
  assert_contains "$out" 'catch-up retained-health: supervision ran through the away window with no detected gap' "the old health snapshot was lost"
  section=$(printf '%s\n' "$out" | sed -n '/^Tried and failed, or could not be fixed:$/,/^Landed, cleanup due:$/p')
  assert_contains "$section" 'after 2 consecutive engine errors and paused away supervision' "historical health suppressed the new engine snapshot"

  rm "$dir/home/state/.watcher-down" "$dir/home/state/.supervision-host.log" "$dir/home/state/.supervision-host-health"
  set +e
  second=$(run_return "$dir" check)
  rc=$?
  set -e
  [ "$rc" -eq 3 ] || fail "same-window check lost its blocker (rc=$rc): $second"
  assert_contains "$second" 'GAP: watcher downtime' "same-window check replaced the initial health snapshot"
  assert_contains "$second" 'after 2 consecutive engine errors and paused away supervision' "same-window check replaced the initial engine snapshot"

  out=$(FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/home/state" FM_TEST_HARNESS=pi \
    "$ROOT/bin/fm-afk-launch.sh" enter --words 'watch the recovered window' 2>&1) \
    || fail "the recovered health window refused entry: $out"
  printf 'resolved [key=health-repair]: repaired the synthetic blocker\n' >> "$dir/home/state/repair-task.status"
  touch "$dir/home/state/.last-watcher-beat"
  out=$(run_return "$dir" begin) || fail "the recovered window did not clear catch-up: $out"
  section=$(printf '%s\n' "$out" | sed -n '/^Supervisor health:$/,/^Your instructions:$/p')
  assert_contains "$section" 'no detected gap' "historical gap evidence hid the recovered window"
  assert_not_contains "$section" 'GAP:' "historical gap evidence was displayed as current health"
  assert_contains "$out" 'catch-up retained-health: GAP: watcher downtime' "the historical outage evidence was lost"
  assert_contains "$out" 'catch-up retained-engine: the supervision session latched' "the historical engine evidence was lost"
  section=$(printf '%s\n' "$out" | sed -n '/^Tried and failed, or could not be fixed:$/,/^Landed, cleanup due:$/p')
  assert_not_contains "$section" 'engine errors' "historical engine evidence was displayed as a current failure"
  [ ! -e "$dir/home/state/.afk-return-catchup" ] || fail "the recovered window left catch-up pending"
  pass "each re-entry snapshots current health and engine failures while retaining historical evidence and same-window snapshots"
}

# Carried items from the previous return stay visible in the next brief, a
# wake handled under the new posture is recorded and counted, and the
# per-key gate mechanics are unchanged: a still-open carried blocker
# gates, and resolving its key clears it while the brief keeps listing it.
test_return_brief_lists_carried_items_and_records_a_wake_under_the_posture() {
  local dir out rc gate carried second
  dir="$TMP_ROOT/carried-brief"
  install_runner "$dir"
  carried="$dir/carried.tsv"
  printf 'fix-windows\tkey-a\tfirst reason\ntask-b\tkey-b\tsecond reason\n' > "$carried"
  contract_in "$dir" enter --words 'watch the fleet' --carried-file "$carried" >/dev/null 2>&1 \
    || fail "could not enter the carried fixture posture"
  printf 'window=synthetic:fm-fix-windows\nbackend=tmux\nkind=ship\n' > "$dir/home/state/fix-windows.meta"
  printf 'blocked [key=key-a]: first reason\n' > "$dir/home/state/fix-windows.status"
  # One natural wake handled under the posture and recorded in the store.
  outcome_in "$dir" append --task fix-windows --verdict routine \
    --summary 'handled a wake under the away posture; worker resumed' --wake 'signal: fix-windows.status' >/dev/null \
    || fail "could not record the wake handled under the posture"
  touch "$dir/home/state/.last-watcher-beat"
  : > "$dir/home/state/.fake-drain"

  set +e
  out=$(run_return "$dir" begin)
  rc=$?
  set -e
  gate="$dir/home/state/.afk-return-catchup"
  [ "$rc" -eq 3 ] || fail "a still-open carried blocker should still gate the return (rc=$rc): $out"
  assert_contains "$out" 'Carried from the previous return:' "the brief did not list carried items"
  assert_contains "$out" 'fix-windows [key=key-a] first reason' "the brief lost the first carried key and reason"
  assert_contains "$out" 'task-b [key=key-b] second reason' "the brief lost the second carried key and reason"
  assert_contains "$out" '1 outcome(s) handled by the away session (1 routine, 0 escalated above)' "the wake handled under the posture was not recorded in the brief"
  assert_contains "$out" 'firstmate-actionable blocker: fix-windows [key=key-a]' "the carried blocker did not gate by its own key"

  printf 'resolved [key=key-a]: first reason fixed\n' >> "$dir/home/state/fix-windows.status"
  second=$(run_return "$dir" check) || fail "resolving the carried key did not clear the gate: $second"
  assert_contains "$second" 'Carried from the previous return:' "the cleared brief dropped the carried section"
  assert_contains "$second" 'task-b [key=key-b] second reason' "the cleared brief lost a carried item"
  assert_contains "$second" 'catch-up clear' "check did not clear after the carried key resolved"
  [ ! -e "$gate" ] || fail "the cleared carried check left the gate behind"
  pass "the next return brief lists carried items, records a wake handled under the posture, and keeps per-key resolution mechanics"
}

# When stop fails before archive, the live record still holds the carried
# rows. The brief must list them from that live record.
test_return_brief_lists_carried_from_live_record_when_stop_does_not_archive() {
  local dir out rc carried
  dir="$TMP_ROOT/live-carried-stop-fail"
  install_runner "$dir"
  carried="$dir/carried.tsv"
  printf 'repair-task\tkey-a\tfirst reason\n' > "$carried"
  contract_in "$dir" enter --words 'watch the fleet' --carried-file "$carried" >/dev/null 2>&1 \
    || fail "could not enter the live-carried fixture"
  seed_live_blocker "$dir" tmux key-a
  touch "$dir/home/state/.last-watcher-beat"
  : > "$dir/home/state/.fake-drain"
  touch "$dir/home/state/.fail-terminal-stop-once"
  set +e
  out=$(run_return "$dir" begin)
  rc=$?
  set -e
  [ "$rc" -eq 3 ] || fail "failed stop should keep catch-up gated (rc=$rc): $out"
  [ -f "$dir/home/state/.afk-contract" ] || fail "failed stop archived the live record"
  assert_contains "$out" 'Carried from the previous return:' "the brief omitted carried items from the live record"
  assert_contains "$out" 'repair-task [key=key-a] first reason' "the brief lost the live record's carried row"
  pass "the return brief lists carried rows from the live record when stop does not archive"
}

# An unreadable or truncated retained sidecar must keep catch-up gated and
# must not be deleted.
test_unreadable_or_malformed_retained_sidecar_keeps_catchup_gated() {
  local dir out rc sidecar case_name
  for case_name in unreadable malformed; do
    dir="$TMP_ROOT/sidecar-$case_name"
    install_runner "$dir"
    sidecar="$dir/home/state/.afk-carried-retained"
    : > "$dir/home/state/.fake-drain"
    if [ "$case_name" = unreadable ]; then
      printf 'retained-record\t%s\n' "$dir/home/state/afk-contracts/1.afk-contract" > "$sidecar"
      chmod 000 "$sidecar"
    else
      printf 'retained-recor\t%s\n' "$dir/home/state/afk-contracts/1.afk-contract" > "$sidecar"
    fi
    set +e
    out=$(run_return "$dir" begin)
    rc=$?
    set -e
    [ "$rc" -ne 0 ] || fail "$case_name sidecar printed catch-up clear (rc=$rc): $out"
    assert_not_contains "$out" 'catch-up clear' "$case_name sidecar cleared catch-up"
    if [ "$case_name" = unreadable ]; then
      chmod 600 "$sidecar"
    fi
    [ -e "$sidecar" ] || fail "$case_name sidecar was deleted"
  done
  pass "an unreadable or malformed retained sidecar keeps catch-up gated and is not deleted"
}

# On a supervision-host home off Pi the drain's BRANCH OUTCOMES section is the
# one presenter of branch outcomes and the one owner of their read cursor, so
# the return brief counts the window's outcomes and points there instead of
# listing them, and leaves the cursor alone. On Pi the brief lists them as
# before.
test_return_brief_lists_open_human_only_steps() {
  local dir out now waiting fri rc
  dir="$TMP_ROOT/brief-human-steps"
  install_runner "$dir"
  contract_in "$dir" enter --words 'keep the fleet moving' >/dev/null 2>&1 || fail "could not confirm the away-posture record"
  now=$(date +%s)
  # Friday 17:10 to Monday 08:00 is the weekend quiet window of
  # bin/fm-quiet-hours-lib.sh: a step handed off at its start is ~63h old by
  # the Monday return.
  fri=$((now - 63 * 3600))
  mkdir -p "$dir/home/state/watchdog"
  # The watchdog's record: one step still showing, one that cleared, a step
  # handed off at the start of the weekend and never cleared, and a weekend
  # step that cleared on Sunday.
  {
    printf '%s\tworker:auth\totp\t%s\tmorning-handoff\n' "$((now - 600))" "$((now - 1200))"
    printf '%s\tworker:done\tsign-in\t%s\tmorning-handoff\n' "$((now - 900))" "$((now - 1500))"
    printf '%s\tworker:done\tsign-in\t%s\tcleared\n' "$((now - 300))" "$((now - 1500))"
    printf '%s\tworker:weekend\tcaptcha\t%s\tmorning-handoff\n' "$fri" "$((fri - 600))"
    printf '%s\tworker:sunday\tapproval\t%s\tmorning-handoff\n' "$((fri + 60))" "$((fri - 540))"
    printf '%s\tworker:sunday\tapproval\t%s\tcleared\n' "$((now - 20 * 3600))" "$((fri - 540))"
  } > "$dir/home/state/watchdog/human-steps.tsv"
  # A worker reported its own human-only step and kept working; it never holds
  # the catch-up gate. A real blocker on another task still does.
  printf 'window=synthetic:fm-auth-task\nbackend=tmux\nkind=ship\n' > "$dir/home/state/auth-task.meta"
  {
    printf 'blocked [key=human-step-gh-login] [at=%s]: human-only step: sign in to gh on the build host\n' "$((now - 700))"
    printf 'working [at=%s]: the docs change continues while the sign-in waits\n' "$((now - 100))"
  } > "$dir/home/state/auth-task.status"
  touch "$dir/home/state/.last-watcher-beat"
  : > "$dir/home/state/.fake-drain"
  out=$(run_return "$dir" begin) || fail "a worker's human-only step held the return gate: $out"
  [ ! -e "$dir/home/state/.afk-return-catchup" ] || fail "a worker's human-only step opened the catch-up gate"
  assert_not_contains "$out" 'firstmate-actionable blocker: auth-task' "a worker's human-only step was treated as a firstmate blocker"
  waiting=$(printf '%s\n' "$out" | awk '/^Waiting on you:/{show=1} /^Tried and failed, or could not be fixed:/{show=0} show')
  assert_contains "$waiting" 'human-only steps recorded by the watchdog' "the open human-only step was not listed under waiting on you: $out"
  assert_contains "$waiting" '    - worker:auth: otp step waiting since' "the open step does not name its subject and kind: $waiting"
  assert_contains "$waiting" '    - worker:weekend: captcha step waiting since' "a step handed off on Friday evening vanished by Monday: $waiting"
  assert_not_contains "$waiting" 'worker:done' "a cleared step was still listed"
  assert_not_contains "$waiting" 'worker:sunday' "a weekend step that cleared was still listed"
  assert_contains "$waiting" 'auth-task [key=human-step-gh-login] human-only step, other work continues: human-only step: sign in to gh on the build host' "the worker's open human-only step was not listed: $waiting"
  assert_not_contains "$waiting" '(nothing)' "an open human-only step left waiting on you empty"
  assert_equals 1 "$(awk -F'\t' '$2 == "worker:auth" && $5 == "briefed"' "$dir/home/state/watchdog/human-steps.tsv" | wc -l | tr -d ' ')" "the shown step was not marked briefed"
  assert_equals 0 "$(awk -F'\t' '$2 == "worker:done" && $5 == "briefed"' "$dir/home/state/watchdog/human-steps.tsv" | wc -l | tr -d ' ')" "a cleared step was marked briefed"

  # Once a person completes it, the worker resolves the key and it is gone.
  printf 'resolved [key=human-step-gh-login]: signed in\n' >> "$dir/home/state/auth-task.status"
  # An ordinary blocker on another task still gates the return.
  printf 'window=synthetic:fm-dep-task\nbackend=tmux\nkind=ship\n' > "$dir/home/state/dep-task.meta"
  printf 'blocked [key=dep]: firstmate can refresh the synthetic token\n' > "$dir/home/state/dep-task.status"
  set +e
  out=$(run_return "$dir" check)
  rc=$?
  set -e
  [ "$rc" -eq 3 ] || fail "an ordinary blocker no longer gated the return (rc=$rc): $out"
  assert_contains "$out" 'firstmate-actionable blocker: dep-task [key=dep]' "the ordinary blocker was not assigned to firstmate"
  assert_not_contains "$out" 'human-step-gh-login' "a resolved human-only step was still listed"
  assert_equals 1 "$(awk -F'\t' '$2 == "worker:auth" && $5 == "briefed"' "$dir/home/state/watchdog/human-steps.tsv" | wc -l | tr -d ' ')" "a step shown twice was marked briefed twice"
  pass "the return brief lists open human-only steps until cleared, across a Friday-to-Monday weekend, and a worker's human-only step never holds the gate"
}

test_return_brief_names_unclosed_postmortem_machines() {
  local dir out waiting night artifact hash machine real_date old_path
  old_path=$PATH
  dir="$TMP_ROOT/brief-postmortems"
  install_runner "$dir"
  mkdir -p "$dir/fakebin" "$dir/home/config"
  printf 'host-a\nhost-b\nhost-c\nlocal\n' > "$dir/home/config/postmortem-machines"
  real_date=$(command -v date)
  export POSTMORTEM_REAL_DATE="$real_date"
  cat > "$dir/fakebin/date" <<'SH'
#!/bin/bash
case "$*" in
  +%s) printf '%s\n' "$POSTMORTEM_TEST_EPOCH" ;;
  +%F) python3 -c 'import datetime, os; print(datetime.datetime.fromtimestamp(int(os.environ["POSTMORTEM_TEST_EPOCH"])).date())' ;;
  *) exec "$POSTMORTEM_REAL_DATE" "$@" ;;
esac
SH
  chmod +x "$dir/fakebin/date"
  export PATH="$dir/fakebin:$old_path"
  export POSTMORTEM_TEST_EPOCH
  POSTMORTEM_TEST_EPOCH=$(python3 -c 'import datetime as d; print(int(d.datetime(2026,11,23,20).timestamp()))')
  contract_in "$dir" enter --words 'collect the overnight postmortems' >/dev/null 2>&1 || fail "could not confirm the away-posture record"
  POSTMORTEM_TEST_EPOCH=$(python3 -c 'import datetime as d; print(int(d.datetime(2026,11,24,7,45).timestamp()))')
  night=2026-11-24
  for machine in host-a local; do
    artifact="$dir/home/$machine-postmortem.md"
    printf '%s postmortem\n' "$machine" > "$artifact"
    if command -v shasum >/dev/null 2>&1; then
      hash=$(shasum -a 256 "$artifact" | awk '{print $1}')
    else
      hash=$(sha256sum "$artifact" | awk '{print $1}')
    fi
    if [ "$machine" = host-a ]; then
      FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/home/state" "$dir/bin/fm-postmortem-checklist.sh" receipt \
        --machine "$machine" --path "$artifact" --hash "$hash" >/dev/null || fail "could not record default-date receipt"
    else
      out=$(FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/home/state" "$ROOT/bin/fm-inbox.sh" note \
        "$(printf 'postmortem-receipt\t%s\t%s\t%s\t%s' "$night" "$machine" "$artifact" "$hash")") || fail "could not submit inbox receipt: $out"
    fi
  done
  artifact="$dir/home/host-b-postmortem.md"
  printf 'host-b postmortem\n' > "$artifact"
  out=$(FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/home/state" "$ROOT/bin/fm-inbox.sh" note \
    "$(printf 'postmortem-receipt\t%s\thost-b\t%s\t%064d' "$night" "$artifact" 0)") || fail "could not submit bad-hash inbox receipt: $out"
  touch "$dir/home/state/.last-watcher-beat"
  : > "$dir/home/state/.fake-drain"
  out=$(run_return "$dir" begin) || fail "the postmortem return did not complete: $out"
  waiting=$(printf '%s\n' "$out" | awk '/^Waiting on you:/{show=1} /^Tried and failed, or could not be fixed:/{show=0} show')
  assert_contains "$waiting" 'overnight postmortems not received:' "unclosed postmortems were not listed under waiting on you: $out"
  assert_contains "$waiting" '    - host-c: 2026-11-24: no artifact receipt recorded' "the missing machine was not named at the morning cutoff: $waiting"
  assert_contains "$waiting" '    - host-b: 2026-11-24: artifact hash mismatch' "a bad-hash artifact was not kept open in the brief: $waiting"
  assert_not_contains "$waiting" '    - host-a:' "a default-date receipt was lost across midnight: $waiting"
  assert_not_contains "$waiting" '    - local:' "the inbox receipt did not close the local row: $waiting"
  assert_not_contains "$waiting" '(nothing)' "unclosed postmortems left waiting on you empty"
  POSTMORTEM_TEST_EPOCH=$(python3 -c 'import datetime as d; print(int(d.datetime(2026,11,24,8,30).timestamp()))')
  contract_in "$dir" enter --words 'keep watching the fleet' >/dev/null 2>&1 || fail "could not start the next away window"
  POSTMORTEM_TEST_EPOCH=$(python3 -c 'import datetime as d; print(int(d.datetime(2026,11,24,9).timestamp()))')
  out=$(run_return "$dir" begin) || fail "the second morning return did not complete: $out"
  waiting=$(printf '%s\n' "$out" | awk '/^Waiting on you:/{show=1} /^Tried and failed, or could not be fixed:/{show=0} show')
  assert_contains "$waiting" '    - host-c: 2026-11-24: no artifact receipt recorded' "new away window hid the missing machine"
  assert_contains "$waiting" '    - host-b: 2026-11-24: artifact hash mismatch' "new away window hid the bad hash"
  assert_not_contains "$waiting" '    - host-a:' "second return reopened a verified machine"
  assert_not_contains "$waiting" '    - local:' "second return lost the inbox receipt"
  export PATH="$old_path"
  unset POSTMORTEM_REAL_DATE POSTMORTEM_TEST_EPOCH
  pass "the return collects receipts across midnight and names missing and bad-hash machines at the morning cutoff"
}

test_return_brief_points_at_the_drain_on_a_host_home_only() {
  local dir harness fakebin out n
  for harness in claude pi; do
    dir="$TMP_ROOT/window-pointer-$harness"
    install_runner "$dir"
    for f in fm-bash-compat-lib.sh fm-supervision-engine-lib.sh fm-session-lock-lib.sh fm-session-process.py fm-harness.sh fm-cursor-lib.sh fm-gemini-lib.sh; do
      cp "$ROOT/bin/$f" "$dir/bin/"
    done
    : > "$dir/home/config/supervision-host"
    fakebin="$dir/fakebin"
    mkdir -p "$fakebin"
    ln -s /bin/bash "$fakebin/$harness"
    contract_in "$dir" enter --words 'watch the fleet' >/dev/null 2>&1 || fail "could not record the away posture"
    for n in 1 2 3 4 5 6; do
      outcome_in "$dir" append --task demo --verdict routine --summary "routine $n" >/dev/null || fail "could not seed routine $n"
    done
    outcome_in "$dir" append --task demo --verdict captain --summary 'PR ready for review' >/dev/null || fail "could not seed the captain row"
    touch "$dir/home/state/.last-watcher-beat"
    : > "$dir/home/state/.fake-drain"
    # shellcheck disable=SC2016 # the single-quoted script expands in the harness shell
    out=$(FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/home/state" FM_CONFIG_OVERRIDE="$dir/home/config" \
      "$fakebin/$harness" -c '"$0" begin 2>&1' "$dir/bin/fm-afk-return.sh") || fail "$harness: the return did not clear: $out"
    assert_contains "$out" '7 outcome(s) handled by the away session (6 routine, 1 escalated above)' "$harness: the brief must count the window's outcomes"
    if [ "$harness" = claude ]; then
      assert_contains "$out" "  1 captain outcome(s) escalated by the away session, presented in the drain's BRANCH OUTCOMES section" \
        "a host home's brief must point at the drain for its captain outcomes"
      assert_contains "$out" "the drain's BRANCH OUTCOMES section presents the visible outcomes" "a host home's brief must point at the visible outcomes in the drain"
      assert_not_contains "$out" 'PR ready for review' "a host home's brief must leave the captain outcome to the drain"
      assert_not_contains "$out" 'routine 6' "a host home's brief must leave the routine outcomes to the drain"
    else
      assert_contains "$out" '    - demo: PR ready for review' "a Pi home's brief must still list the captain outcome"
      assert_contains "$out" '    - demo: routine 6' "a Pi home's brief must still list the latest routine outcomes"
    fi
    [ ! -e "$dir/home/state/.branch-outcomes-cursor" ] || fail "$harness: the return moved the outcome store's read cursor"
  done
  pass "the return brief points at the drain for branch outcomes on a host home and leaves the read cursor to it, and a Pi home's brief is unchanged"
}

test_return_brief_all_silent_window_does_not_point_at_drain() {
  local dir fakebin out f
  dir="$TMP_ROOT/window-pointer-silent"
  install_runner "$dir"
  for f in fm-bash-compat-lib.sh fm-supervision-engine-lib.sh fm-session-lock-lib.sh fm-session-process.py fm-harness.sh fm-cursor-lib.sh fm-gemini-lib.sh; do
    cp "$ROOT/bin/$f" "$dir/bin/"
  done
  : > "$dir/home/config/supervision-host"
  fakebin="$dir/fakebin"
  mkdir -p "$fakebin"
  ln -s /bin/bash "$fakebin/claude"
  contract_in "$dir" enter --words 'watch the fleet' >/dev/null 2>&1 || fail "could not record the away posture"
  outcome_in "$dir" append --task demo --verdict routine --summary 'still building; nothing new has happened; no action was taken' --silent true >/dev/null \
    || fail "could not seed the silent routine outcome"
  touch "$dir/home/state/.last-watcher-beat"
  : > "$dir/home/state/.fake-drain"
  # shellcheck disable=SC2016 # the single-quoted script expands in the harness shell
  out=$(FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/home/state" FM_CONFIG_OVERRIDE="$dir/home/config" \
    "$fakebin/claude" -c '"$0" begin 2>&1' "$dir/bin/fm-afk-return.sh") || fail "the all-silent return did not clear: $out"
  assert_contains "$out" '1 outcome(s) handled by the away session (1 routine, 0 escalated above)' \
    "the all-silent window's stored outcome count was lost"
  assert_contains "$out" '1 routine outcome(s) recorded; none were visible.' \
    "the all-silent window should report no visible routine notes"
  assert_not_contains "$out" 'still building' "the return brief rendered the silent routine note"
  assert_not_contains "$out" 'BRANCH OUTCOMES section' "the all-silent brief pointed at a drain section that does not exist"
  [ ! -e "$dir/home/state/.branch-outcomes-cursor" ] || fail "the return moved the outcome store's read cursor"
  pass "the all-silent return keeps the outcome stored without promising a drain presentation"
}

# The drain is the only presenter of branch outcomes and owner of their read
# cursor, so a drain that presented them but could not record the presentation
# fails, and the return keeps catch-up gated until a check drains again and
# records it; otherwise a clear return would be followed by a replay.
test_return_keeps_catchup_gated_when_the_drain_cannot_record_outcomes() {
  local dir fakebin out rc gate f
  dir="$TMP_ROOT/drain-cursor-stuck"
  install_runner "$dir"
  rm -f "$dir/bin/fm-wake-drain.sh"
  for f in "$ROOT"/bin/*; do
    [ -e "$dir/bin/${f##*/}" ] || cp -R "$f" "$dir/bin/"
  done
  gate="$dir/home/state/.afk-return-catchup"
  : > "$dir/home/config/supervision-host"
  fakebin="$dir/fakebin"
  mkdir -p "$fakebin"
  ln -s /bin/bash "$fakebin/claude"
  contract_in "$dir" enter --words 'watch the fleet' >/dev/null 2>&1 || fail "could not record the away posture"
  outcome_in "$dir" append --task demo --verdict routine --summary 'rebased while away' >/dev/null || fail "could not seed the routine row"
  outcome_in "$dir" append --task demo --verdict captain --summary 'PR ready for review' >/dev/null || fail "could not seed the captain row"
  mv "$dir/bin/fm-branch-outcome.sh" "$dir/bin/fm-branch-outcome.real.sh"
  cat > "$dir/bin/fm-branch-outcome.sh" <<'EOF'
#!/usr/bin/env bash
[ "${1:-}" != mark-read ] || [ ! -e "$FM_HOME/cursor-stuck" ] || exit 1
exec "$(dirname "$0")/fm-branch-outcome.real.sh" "$@"
EOF
  chmod +x "$dir/bin/fm-branch-outcome.sh"
  : > "$dir/home/cursor-stuck"
  touch "$dir/home/state/.last-watcher-beat"
  set +e
  # shellcheck disable=SC2016 # the single-quoted script expands in the harness shell
  out=$(FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/home/state" FM_CONFIG_OVERRIDE="$dir/home/config" \
    "$fakebin/claude" -c '"$0" begin 2>&1' "$dir/bin/fm-afk-return.sh")
  rc=$?
  set -e
  [ "$rc" -eq 3 ] || fail "a drain that could not record its outcomes should keep catch-up gated (rc=$rc): $out"
  [ -f "$gate" ] || fail "a drain that could not record its outcomes did not retain the return gate"
  assert_contains "$out" 'BRANCH OUTCOMES: the store could not record this presentation' "the return did not surface the drain's failure"
  assert_contains "$out" 'durable wake drain failed; retry catch-up before ordinary work' "the gate did not name the drain failure"
  assert_contains "$out" '1 captain outcome(s) escalated by the away session, awaiting a successful drain' \
    "a failed drain's brief must say its captain outcomes await a successful drain"
  assert_contains "$out" 'visible outcomes awaiting a successful drain' "a failed drain's brief must say its visible outcomes await a successful drain"
  assert_not_contains "$out" 'presented in the drain' "a failed drain's brief must not claim the drain presented its outcomes"
  assert_not_contains "$out" 'section presents the visible outcomes' "a failed drain's brief must not claim the drain presents its outcomes"
  [ ! -e "$dir/home/state/.branch-outcomes-cursor" ] || fail "the stuck cursor moved"
  rm -f "$dir/home/cursor-stuck"
  # shellcheck disable=SC2016 # the single-quoted script expands in the harness shell
  out=$(FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/home/state" FM_CONFIG_OVERRIDE="$dir/home/config" \
    "$fakebin/claude" -c '"$0" check 2>&1' "$dir/bin/fm-afk-return.sh") || fail "catch-up did not clear once the drain recorded its outcomes: $out"
  assert_contains "$out" 'catch-up clear' "the recorded presentation did not clear catch-up"
  assert_contains "$out" "presented in the drain's BRANCH OUTCOMES section" "a successful drain's brief must point at its presentation"
  assert_contains "$out" 'demo: PR ready for review' "the clearing check did not present the captain outcome through the drain"
  assert_not_contains "$out" 'durable wake drain failed' "the cleared gate retained stale drain evidence"
  [ "$(cat "$dir/home/state/.branch-outcomes-cursor")" = 2 ] || fail "the drain did not record its presentation once it could"
  [ ! -e "$gate" ] || fail "the recorded presentation left the return gate behind"
  pass "a drain that cannot record its branch-outcome presentation keeps the return's catch-up gated until a check records it"
}

test_return_preserves_receipted_output_after_late_failure() {
  local dir stage f out rc state
  for stage in status outcomes; do
    dir="$TMP_ROOT/late-failure-$stage"
    install_runner "$dir"
    rm "$dir/bin/fm-wake-drain.sh"
    for f in "$ROOT"/bin/*; do
      [ -e "$dir/bin/${f##*/}" ] || cp -R "$f" "$dir/bin/"
    done
    state="$dir/home/state"
    : > "$dir/home/config/supervision-host"
    contract_in "$dir" enter --words 'watch the fleet' >/dev/null || fail 'could not enter disposable away posture'
    printf 'note: completed status must reach the return consumer\n' > "$state/demo.status"
    outcome_in "$dir" append --task demo --verdict routine --summary 'completed routine must reach the return consumer' >/dev/null \
      || fail 'could not seed routine outcome'
    FM_HOME="$dir/home" FM_STATE_OVERRIDE="$state" /bin/bash -c '
      . "$1/bin/fm-wake-lib.sh"
      fm_wake_append check late-timeout "pending wake must remain queued"
    ' _ "$dir" || fail 'could not seed wake'
    cp "$state/.wake-queue" "$dir/queue.before"
    mv "$dir/bin/fm-branch-outcome.sh" "$dir/bin/fm-branch-outcome.real.sh"
    cat > "$dir/bin/fm-branch-outcome.sh" <<'SH'
#!/usr/bin/env bash
real="$(dirname "$0")/fm-branch-outcome.real.sh"
if [ -f "$FM_HOME/block-late" ]; then
  stage=$(cat "$FM_HOME/block-late")
  case "$stage:${1:-}" in
    status:present)
      : > "$FM_HOME/late-phase-reached"
      exit 1 ;;
    outcomes:mark-read)
      "$real" "$@" || exit "$?"
      : > "$FM_HOME/late-phase-reached"
      exit 1 ;;
  esac
fi
exec "$real" "$@"
SH
    printf '%s\n' "$stage" > "$dir/home/block-late"
    chmod +x "$dir/bin/"*.sh
    rc=0
    out=$(FM_TEST_HARNESS=claude FM_WAKE_DRAIN_PRESENTATION_TIMEOUT=120 FM_CONFIG_OVERRIDE="$dir/home/config" run_return "$dir" begin) || rc=$?
    assert_equals 3 "$rc" 'late failure must retain the return gate'
    [ -f "$dir/home/late-phase-reached" ] || fail "drain did not reach the intended late failure ($stage): $out"
    assert_contains "$out" 'durable wake drain failed' 'return did not report the drain failure'
    assert_contains "$out" 'completed status must reach the return consumer' 'return discarded receipted status'
    [ -s "$state/.status-presentation-cursor" ] || fail 'fixture did not commit the status receipt'
    if [ "$stage" = outcomes ]; then
      assert_equals 1 "$(cat "$state/.branch-outcomes-cursor")" 'fixture did not commit the routine receipt'
      assert_contains "$out" 'demo: completed routine must reach the return consumer' 'return discarded receipted routine outcome'
    fi
    cmp "$dir/queue.before" "$state/.wake-queue" || fail 'failed return acknowledged wakes'
    [ -s "$state/.afk-return-catchup" ] || fail 'failed return cleared catch-up'
    assert_not_contains "$out" 'catch-up clear' 'failed return announced completion'
    assert_not_contains "$out" 'WAKE_ACK_REQUIRED:' 'failed return published an acknowledgement command'
    rc=0
    run_return "$dir" guard >/dev/null || rc=$?
    assert_equals 4 "$rc" 'ordinary work must remain gated after the failure'
    rc=0
    FM_HOME="$dir/home" FM_STATE_OVERRIDE="$state" "$ROOT/bin/fm-afk-launch.sh" start-native >/dev/null 2>&1 || rc=$?
    [ "$rc" -ne 0 ] || fail 'failed catch-up allowed away re-entry'
    rm "$dir/home/block-late"
    out=$(FM_TEST_HARNESS=claude FM_CONFIG_OVERRIDE="$dir/home/config" run_return "$dir" check) || fail "retry did not recover: $out"
    assert_contains "$out" 'catch-up clear' 'successful retry did not clear catch-up'
    cmp "$dir/queue.before" "$state/.wake-queue" || fail 'successful presentation implicitly acknowledged wakes'
    FM_TEST_HARNESS=claude FM_HOME="$dir/home" FM_STATE_OVERRIDE="$state" FM_CONFIG_OVERRIDE="$dir/home/config" \
      "$dir/bin/fm-wake-drain.sh" > "$dir/final.out" 2> "$dir/final.err" || fail 'ordinary drain failed after retry'
    assert_no_grep 'completed status must reach the return consumer' "$dir/final.out" 'committed status was replayed'
    assert_no_grep 'demo: completed routine must reach the return consumer' "$dir/final.out" 'committed outcome was replayed'
  done
  pass 'late status and routine receipts reach the return consumer while incomplete catch-up stays gated'
}

test_return_brief_lists_landed_work_awaiting_cleanup() {
  local dir out landed_line failed_line handled_line
  dir="$TMP_ROOT/brief-landed"
  install_runner "$dir"
  contract_in "$dir" enter --words 'merge the exemption changes when green' >/dev/null 2>&1 || fail "could not confirm the away-posture record"
  # The 2026-09-22 away window: exemption workers whose pull requests had
  # merged were left sitting, and the return brief never listed them. Two done
  # workers with recorded PRs: the merge outcome path marked the first merged
  # through its own marker writer, while nothing durable proves the second
  # landed, so the brief must list exactly the first.
  printf 'window=synthetic:fm-landed\nbackend=tmux\nkind=ship\npr=https://github.com/example/landed/pull/7\n' > "$dir/home/state/landed.meta"
  printf 'done [at=1]: PR https://github.com/example/landed/pull/7\n' > "$dir/home/state/landed.status"
  printf 'window=synthetic:fm-open\nbackend=tmux\nkind=ship\npr=https://github.com/example/open/pull/8\n' > "$dir/home/state/open.meta"
  printf 'done [at=1]: PR https://github.com/example/open/pull/8\n' > "$dir/home/state/open.status"
  # The 2026-09-25 supervision-host window: a persistent secondmate's record
  # carried a relayed child's pr= and the same merged marker, and the brief
  # offered the mate itself for teardown. Identical merge evidence must still
  # never list it: a secondmate is never landed work.
  printf 'window=synthetic:fm-axi-mate\nbackend=tmux\nkind=secondmate\npr=https://github.com/example/child/pull/7\n' > "$dir/home/state/axi-mate.meta"
  printf 'done [at=1] [key=merged-childx]: merged childx https://github.com/example/child/pull/7\n' > "$dir/home/state/axi-mate.status"
  (
    # shellcheck source=bin/fm-pr-lib.sh
    . "$ROOT/bin/fm-pr-lib.sh"
    fm_pr_poll_merge_mark_notified "$dir/home/state" landed github github.com example/landed 7
    fm_pr_poll_merge_mark_notified "$dir/home/state" axi-mate github github.com example/child 7
  ) || fail "could not record the landed PR's merge notification through its owner"
  touch "$dir/home/state/.last-watcher-beat"
  : > "$dir/home/state/.fake-drain"

  out=$(run_return "$dir" begin) || fail "a return with only landed work should clear: $out"
  landed_line=$(line_of "$out" 'Landed, cleanup due:')
  failed_line=$(line_of "$out" 'Tried and failed, or could not be fixed:')
  handled_line=$(line_of "$out" 'Handled while away:')
  [ -n "$landed_line" ] && [ -n "$failed_line" ] && [ -n "$handled_line" ] || fail "the brief is missing a section: $out"
  [ "$failed_line" -lt "$landed_line" ] && [ "$landed_line" -lt "$handled_line" ] \
    || fail "landed work is out of order (failed $failed_line, landed $landed_line, handled $handled_line)"
  assert_contains "$out" '  - landed: https://github.com/example/landed/pull/7 is merged and the worker is still up; close it with bin/fm-teardown.sh landed once catch-up clears' "the landed worker was not listed for cleanup"
  assert_not_contains "$out" '  - open:' "a done worker with no durable merge evidence was listed as landed"
  assert_not_contains "$out" '  - axi-mate:' "a persistent secondmate was listed as landed work"
  assert_not_contains "$out" 'bin/fm-teardown.sh axi-mate' "the brief offered a persistent secondmate for teardown"
  assert_not_contains "$out" 'example/child/pull/7' "a secondmate's recorded PR surfaced in the brief"
  assert_contains "$out" 'catch-up clear' "landed work must not hold the gate"
  pass "the return brief lists landed work whose worker is still up, from the durable merge marker only, without gating on it and never offering a secondmate for teardown"
}

test_return_brief_keeps_refresh_history() {
  local dir out first_epoch
  dir="$TMP_ROOT/brief-refresh"
  install_runner "$dir"
  contract_in "$dir" enter --words 'first mandate: merge task first PR when green' >/dev/null 2>&1 || fail "could not confirm the first mandate"
  first_epoch=$(contract_in "$dir" field entered_epoch)
  outcome_in "$dir" append --task first --verdict routine \
    --summary 'completed before the mandate refresh' --wake 'signal: first.status' >/dev/null \
    || fail "could not seed the pre-refresh outcome"
  contract_in "$dir" enter --words $'replacement mandate\n\n' >/dev/null 2>&1 || fail "could not confirm the replacement mandate"
  [ "$(contract_in "$dir" field entered_epoch)" = "$first_epoch" ] || fail "refresh changed the away-window boundary"
  touch "$dir/home/state/.last-watcher-beat"
  : > "$dir/home/state/.fake-drain"
  out=$(run_return "$dir" begin) || fail "refreshed posture return did not clear: $out"
  assert_contains "$out" $'  your words superseded at ' "the superseded words were omitted"
  assert_contains "$out" '    first mandate: merge task first PR when green' "the superseded words were not rendered verbatim"
  assert_contains "$out" $'  your words at entry:\n    replacement mandate' "the final words were omitted"
  assert_contains "$out" 'first: completed before the mandate refresh' "the pre-refresh outcome was omitted"
  assert_contains "$out" $'    replacement mandate\n    \n  the away session took no action under them.\nWaiting on you:' "the return brief dropped a trailing blank line from the final words or lost the empty account"
  [ -f "$dir/home/state/afk-contracts/$first_epoch.afk-contract" ] || fail "return did not archive the final session record at the canonical path"
  pass "a refreshed posture keeps its original window, superseded mandate, and earlier outcomes"
}

test_malformed_posture_record_keeps_catchup_gated() {
  local dir out rc gate record before today mode
  dir="$TMP_ROOT/malformed-posture-record"
  install_runner "$dir"
  # Recovery must retain existing missing-machine rows, but an invalid posture
  # must not create historical checklists from its untrusted epoch.
  FM_HOME="$dir/home" "$dir/bin/fm-postmortem-checklist.sh" start --night 2000-01-01 >/dev/null \
    || fail "could not seed an unresolved historical checklist"
  today=$(date +%F)
  gate="$dir/home/state/.afk-return-catchup"
  record="$dir/home/state/.afk-contract"
  printf 'version: 1\nentered: 2026-09-08T08:00:00Z\nentered_epoch: 123\nwords: |-\n  captain words survive\n' > "$record"
  before=$(cat "$record"; printf x)
  touch "$dir/home/state/.last-watcher-beat"
  : > "$dir/home/state/.fake-drain"
  for mode in begin check; do
    set +e
    out=$(run_return "$dir" "$mode")
    rc=$?
    set -e
    [ "$rc" -eq 3 ] || fail "a malformed posture record should keep catch-up gated (rc=$rc): $out"
    [ -f "$gate" ] || fail "a malformed posture record did not retain the return gate"
    [ -f "$record" ] || fail "a malformed posture record was archived or deleted"
    [ "$(cat "$record"; printf x)" = "$before" ] || fail "a malformed posture record lost its captain words"
    [ ! -e "$dir/home/state/afk-contracts/123.afk-contract" ] || fail "a malformed posture record was archived"
    assert_contains "$out" "away-posture record unreadable: $record; catch-up stays gated" "return did not name the malformed posture record"
    assert_contains "$out" '    - local: 2000-01-01: no artifact receipt recorded' "recovery hid an existing unresolved checklist"
    awk -F '\t' -v today="$today" '$1 != "2000-01-01" && $1 != today { exit 1 }' \
      "$dir/home/state/postmortem-checklist.tsv" || fail "recovery manufactured historical checklists from an invalid posture"
    ! grep -q $'^evidence\tretained-health\t' "$gate" \
      || fail "$mode demoted health snapshot to retained-health from an unvalidated malformed contract"
    ! grep -q $'^retained-record\t' "$gate" \
      || fail "$mode created a spurious retained-record from an unvalidated malformed contract"
  done
  # A malformed live contract over an existing valid gate must also preserve
  # the gate's active contract and health snapshot without demoting them.
  printf 'contract\t1700000000\nwindow\t1700000000\nevidence\thealth\toriginal-health-snapshot\n' > "$gate"
  set +e
  out=$(run_return "$dir" check)
  rc=$?
  set -e
  [ "$rc" -eq 3 ] || fail "malformed live contract over existing gate should stay gated (rc=$rc): $out"
  grep -Fq $'contract\t1700000000' "$gate" || fail "malformed live contract evicted existing gate contract row"
  grep -Fq $'evidence\thealth\toriginal-health-snapshot' "$gate" || fail "malformed live contract demoted existing gate health snapshot"
  ! grep -q $'^evidence\tretained-health\t' "$gate" || fail "malformed live contract turned existing gate health into retained-health"
  ! grep -q $'^retained-record\t' "$gate" || fail "malformed live contract converted active gate contract into retained-record"
  pass "a malformed posture record stays live and gates return catch-up"
}

test_missing_epoch_record_stays_required_after_disappearing() {
  local dir out rc gate record backup epoch entered
  dir="$TMP_ROOT/missing-epoch-posture-record"
  install_runner "$dir"
  gate="$dir/home/state/.afk-return-catchup"
  record="$dir/home/state/.afk-contract"
  backup="$dir/valid-record.backup"
  contract_in "$dir" enter --words 'captain words survive' >/dev/null 2>&1 || fail "could not confirm the posture record"
  epoch=$(contract_in "$dir" field entered_epoch)
  entered=$(contract_in "$dir" field entered)
  cp "$record" "$backup"
  grep -v '^entered_epoch: ' "$record" > "$dir/damaged-record"
  mv "$dir/damaged-record" "$record"
  touch "$dir/home/state/.last-watcher-beat"
  : > "$dir/home/state/.fake-drain"
  set +e
  out=$(run_return "$dir" begin)
  rc=$?
  set -e
  [ "$rc" -eq 3 ] || fail "a malformed record without an epoch should retain catch-up (rc=$rc): $out"
  [ -f "$gate" ] || fail "the malformed record without an epoch did not retain the gate"
  assert_contains "$out" "away-posture record unreadable: $record; catch-up stays gated" "begin did not retain the unreadable record path"
  rm "$record"
  set +e
  out=$(run_return "$dir" check)
  rc=$?
  set -e
  [ "$rc" -eq 3 ] || fail "deleting the malformed epochless record cleared catch-up (rc=$rc): $out"
  assert_contains "$out" "away-posture record missing: $record; catch-up stays gated" "check did not name the missing retained record"
  [ -f "$gate" ] || fail "the missing retained record did not preserve the gate"
  cp "$backup" "$record"
  out=$(run_return "$dir" check) || fail "check did not clear after the retained record was restored valid: $out"
  assert_contains "$out" "=== Return brief (away $entered ->" "the restored record did not recover its away window"
  assert_contains "$out" $'  your words at entry:\n    captain words survive' "the restored words were omitted from the brief"
  assert_contains "$out" 'captain words survive' "the restored captain words were omitted from the brief"
  [ -f "$dir/home/state/afk-contracts/$epoch.afk-contract" ] || fail "the restored record was not archived under its recovered epoch"
  assert_contains "$out" 'catch-up clear' "the restored valid record did not clear catch-up"
  [ ! -e "$gate" ] || fail "the restored valid record left the gate behind"
  pass "an epochless malformed record remains required until restored valid"
}

test_unreadable_outcome_store_keeps_catchup_gated() {
  local dir out rc gate
  dir="$TMP_ROOT/unreadable-outcome-store"
  install_runner "$dir"
  gate="$dir/home/state/.afk-return-catchup"
  printf '{malformed json\n' > "$dir/home/state/branch-outcomes.jsonl"
  touch "$dir/home/state/.last-watcher-beat"
  : > "$dir/home/state/.fake-drain"
  set +e
  out=$(run_return "$dir" begin)
  rc=$?
  set -e
  [ "$rc" -eq 3 ] || fail "an unreadable outcome store should keep catch-up gated (rc=$rc): $out"
  [ -f "$gate" ] || fail "an unreadable outcome store did not retain the return gate"
  assert_contains "$out" 'outcome store unreadable, catch-up stays gated' "the partial brief did not disclose its unreadable store"
  : > "$dir/home/state/branch-outcomes.jsonl"
  out=$(run_return "$dir" check) || fail "catch-up did not clear after the outcome store was repaired: $out"
  assert_contains "$out" 'catch-up clear' "the repaired outcome store did not clear catch-up"
  assert_not_contains "$out" 'outcome store unreadable' "the repaired store retained stale failure evidence"
  [ ! -e "$gate" ] || fail "the repaired outcome store left the return gate behind"
  pass "an unreadable outcome store gates catch-up until a successful reread"
}

test_failed_held_listing_keeps_catchup_gated() {
  local dir out waiting rc gate guard_out guard_rc
  dir="$TMP_ROOT/held-list-failure"
  install_runner "$dir"
  mkdir -p "$dir/fakebin"
  cat > "$dir/fakebin/tasks-axi" <<'SH'
#!/usr/bin/env bash
printf 'synthetic held backlog failure\n' >&2
exit 1
SH
  chmod +x "$dir/fakebin/tasks-axi"
  touch "$dir/home/state/.last-watcher-beat"
  : > "$dir/home/state/.fake-drain"
  gate="$dir/home/state/.afk-return-catchup"
  set +e
  out=$(PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/home/state" \
    "$dir/bin/fm-afk-return.sh" begin 2>&1)
  rc=$?
  set -e
  [ "$rc" -eq 3 ] || fail "a failed held-set read should keep catch-up gated (rc=$rc): $out"
  [ -f "$gate" ] || fail "a failed held-set read did not retain the return gate"

  # A gate retained for a lifecycle reason lists no blocker at all, so the
  # refusal must name what actually holds it instead of promising a blocker
  # list it cannot produce, and Bearings must carry that same reason.
  set +e
  guard_out=$(FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/home/state" "$dir/bin/fm-afk-return.sh" guard 2>&1)
  guard_rc=$?
  set -e
  [ "$guard_rc" -eq 4 ] || fail "a blockerless catch-up gate should use the catch-up branch (rc=$guard_rc): $guard_out"
  assert_contains "$guard_out" 'no open blocker' "the blockerless refusal did not say the gate lists no blocker"
  assert_contains "$guard_out" 'catch-up retained: held set unreadable' "the blockerless refusal did not name the retention reason"
  assert_not_contains "$guard_out" 'every listed blocker' "the blockerless refusal still demanded an empty blocker list"
  FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/home/state" "$ROOT/bin/fm-bearings-snapshot.sh" --json \
    | jq -e '.gates | any(.id == "(return-catchup)" and (.title | startswith("catch-up retained:")))' >/dev/null \
    || fail "Bearings did not carry the blockerless catch-up retention reason"
  waiting=$(printf '%s\n' "$out" | awk '/^Waiting on you:/{show=1} /^Tried and failed, or could not be fixed:/{show=0} show')
  assert_contains "$waiting" "held listing unavailable: $dir/home/data/backlog.md: synthetic held backlog failure; catch-up stays gated" "the failed held listing was not disclosed"
  assert_not_contains "$waiting" '(nothing)' "an unavailable held set was also reported as empty"
  out=$(run_return "$dir" check) || fail "catch-up did not clear after the held-set reader recovered: $out"
  assert_contains "$out" 'catch-up clear' "the recovered held-set reader did not clear catch-up"
  [ ! -e "$gate" ] || fail "the recovered held-set reader left the return gate behind"
  pass "an unavailable held listing gates catch-up until a successful reread"
}

test_unreadable_status_file_keeps_catchup_gated() {
  local dir out rc gate status
  dir="$TMP_ROOT/unreadable-status"
  install_runner "$dir"
  gate="$dir/home/state/.afk-return-catchup"
  status="$dir/home/state/unreadable.status"
  printf 'window=synthetic:fm-unreadable\nbackend=tmux\nkind=ship\n' > "$dir/home/state/unreadable.meta"
  printf 'needs-decision [key=hidden]: private captain decision\nfailed: private failure detail\n' > "$dir/status-source"
  ln -s "$dir/status-source" "$status"
  touch "$dir/home/state/.last-watcher-beat"
  : > "$dir/home/state/.fake-drain"
  set +e
  out=$(run_return "$dir" begin)
  rc=$?
  set -e
  [ "$rc" -eq 3 ] || fail "an unreadable status should keep catch-up gated (rc=$rc): $out"
  [ -f "$gate" ] || fail "an unreadable status did not retain the return gate"
  assert_contains "$out" "status file unreadable: $status; catch-up stays gated" "the partial brief did not name the unreadable status"
  assert_not_contains "$out" 'private captain decision' "the brief followed the refused status symlink for a decision"
  assert_not_contains "$out" 'private failure detail' "the brief followed the refused status symlink for a failure"
  rm "$status"
  : > "$status"
  out=$(run_return "$dir" check) || fail "catch-up did not clear after the status file was repaired: $out"
  assert_contains "$out" 'catch-up clear' "the repaired status did not clear catch-up"
  assert_not_contains "$out" 'status file unreadable:' "the repaired status retained stale failure evidence"
  [ ! -e "$gate" ] || fail "the repaired status left the return gate behind"
  pass "an unreadable status stays private and gates until a successful reread"
}

test_statusless_leftover_record_keeps_catchup_gated_until_cleanup() {
  local dir out rc gate
  dir="$TMP_ROOT/statusless-leftover"
  install_runner "$dir"
  gate="$dir/home/state/.afk-return-catchup"
  # A long-merged leftover: no window, no spawn_gen, no status file. The
  # catch-up gate must keep refusing while that record exists, matching the
  # proven path where writing a readable status file lets return proceed.
  printf 'kind=ship\npr=https://github.com/example/repo/pull/1\n' \
    > "$dir/home/state/leftover.meta"
  touch "$dir/home/state/.last-watcher-beat"
  : > "$dir/home/state/.fake-drain"
  set +e
  out=$(run_return "$dir" begin)
  rc=$?
  set -e
  [ "$rc" -eq 3 ] || fail "a leftover without a status file should keep catch-up gated (rc=$rc): $out"
  [ -f "$gate" ] || fail "a leftover without a status file did not retain the return gate"
  assert_contains "$out" "status file unreadable: $dir/home/state/leftover.status; catch-up stays gated" \
    "the gate did not name the missing leftover status"
  assert_contains "$out" 'catch-up must finish before the captain request' \
    "the visible return block did not name the catch-up gate"

  : > "$dir/home/state/leftover.status"
  out=$(run_return "$dir" check) || fail "catch-up did not clear after the leftover gained a readable status: $out"
  assert_contains "$out" 'catch-up clear' "the readable leftover status did not clear catch-up"
  [ ! -e "$gate" ] || fail "the readable leftover status left the return gate behind"
  pass "a status-file-less leftover record gates return; a readable status on that same record is the proven path that passes"
}

test_statusful_leftover_record_lets_catchup_clear() {
  local dir out
  dir="$TMP_ROOT/statusful-leftover"
  install_runner "$dir"
  printf 'kind=ship\npr=https://github.com/example/repo/pull/1\n' \
    > "$dir/home/state/leftover.meta"
  : > "$dir/home/state/leftover.status"
  touch "$dir/home/state/.last-watcher-beat"
  : > "$dir/home/state/.fake-drain"
  out=$(run_return "$dir" begin) || fail "a leftover with a readable status gated return: $out"
  assert_contains "$out" 'catch-up clear' "a leftover with a readable status did not let ordinary work proceed"
  [ ! -e "$dir/home/state/.afk-return-catchup" ] || fail "a leftover with a readable status left the return gate behind"
  pass "a leftover record with a readable status file lets return catch-up clear"
}

test_return_guard_refuses_while_the_record_exists() {
  local dir out rc
  dir="$TMP_ROOT/guard-record"
  install_runner "$dir"
  contract_in "$dir" enter >/dev/null 2>&1 || fail "could not write the away-posture record"
  set +e
  out=$(FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/home/state" "$dir/bin/fm-afk-return.sh" guard 2>&1)
  rc=$?
  set -e
  [ "$rc" -eq 3 ] || fail "guard should refuse while the away-posture record exists (rc=$rc): $out"
  assert_contains "$out" 'away mode is still active' "guard did not name the away posture"
  [ ! -e "$dir/home/state/.afk" ] || fail "fixture error: the legacy flag should be absent in this case"
  pass "the read-only guard treats the away-posture record as active away mode without the legacy flag"
}

test_return_brief_health_leads_with_a_gap() {
  local dir out gap_line clean_line
  dir="$TMP_ROOT/brief-gap"
  install_runner "$dir"
  contract_in "$dir" enter >/dev/null 2>&1 || fail "could not write the away-posture record"
  : > "$dir/home/state/.watcher-down"
  # A beacon older than the grace, on either date flavor.
  touch "$dir/home/state/.last-watcher-beat"
  if [ "$(uname)" = Darwin ]; then touch -mt "$(date -r "$(( $(date +%s) - 900 ))" '+%Y%m%d%H%M.%S')" "$dir/home/state/.last-watcher-beat"
  else touch -m -d "@$(( $(date +%s) - 900 ))" "$dir/home/state/.last-watcher-beat"; fi
  : > "$dir/home/state/.fake-drain"
  out=$(run_return "$dir" begin) || fail "a clean fleet with a supervision gap should still clear the gate: $out"
  assert_contains "$out" 'GAP: watcher downtime was detected during the away window' "the downtime marker was not reported as a gap"
  assert_contains "$out" 'GAP: the watcher beat was ' "the stale beacon was not reported as a gap"
  assert_not_contains "$out" 'no detected gap' "a gap window was reported as clean"
  gap_line=$(line_of "$out" 'GAP: watcher downtime')
  clean_line=$(line_of "$out" 'Your instructions:')
  [ "$gap_line" -lt "$clean_line" ] || fail "the gap was not reported before the instructions"
  pass "the return brief leads with supervisor health and names every detected gap"
}

test_return_brief_does_not_report_an_acked_watcher_down_marker_as_a_gap() {
  local dir out
  dir="$TMP_ROOT/brief-acked-marker"
  install_runner "$dir"
  contract_in "$dir" enter >/dev/null 2>&1 || fail "could not write the away-posture record"
  # An episode that was detected and fully handled during the away window
  # leaves the marker behind in an acked state (fm-wake-lib.sh
  # _fm_recovery_marker_ack); that is not an open gap.
  printf 'acked:downtime:fixture-generation\n' > "$dir/home/state/.watcher-down"
  touch "$dir/home/state/.last-watcher-beat"
  : > "$dir/home/state/.fake-drain"
  out=$(run_return "$dir" begin) || fail "a clean fleet with only a handled marker should clear the gate: $out"
  assert_not_contains "$out" 'GAP: watcher downtime was detected' "an acked recovery marker was reported as an open gap"
  assert_contains "$out" 'no detected gap' "a fully acked window was not reported as clean"
  pass "the return brief does not report an already-acked watcher-down marker as an open gap"
}

test_return_brief_reports_only_an_open_downtime_episode_as_a_gap() {
  local dir out token
  # A wake mid-handling is the ordinary open episode at a return during
  # supervision (3b live validation F6), so it is information, not a gap; an
  # open downtime episode is still a gap.
  for token in announced:handling pending:handling pending:downtime announced:downtime; do
    dir="$TMP_ROOT/brief-open-marker-${token%%:*}-${token#*:}"
    install_runner "$dir"
    contract_in "$dir" enter >/dev/null 2>&1 || fail "could not write the away-posture record"
    printf '%s:fixture-generation\n' "$token" > "$dir/home/state/.watcher-down"
    touch "$dir/home/state/.last-watcher-beat"
    : > "$dir/home/state/.fake-drain"
    out=$(run_return "$dir" begin) || fail "$token: a clean fleet with an open episode should clear the gate: $out"
    case "$token" in
      *:handling)
        assert_not_contains "$out" 'GAP:' "$token: a wake mid-handling was reported as a gap"
        assert_contains "$out" 'no detected gap' "$token: a wake mid-handling hid the clean health line"
        assert_contains "$out" "a wake was being handled at return (recovery marker $token); not a gap" "$token: the handling state was not reported as information" ;;
      *)
        assert_contains "$out" 'GAP: watcher downtime was detected during the away window (recovery marker present)' "$token: an open downtime episode was not reported as a gap"
        assert_not_contains "$out" 'no detected gap' "$token: an open downtime episode was reported as clean" ;;
    esac
  done
  pass "the return brief reports a wake mid-handling at return as information, and only an open downtime episode as a gap"
}

# A host home whose ledger and latch record carry the given lines, with a live
# main-session lock so the latch record's key is the current one.
seed_host_latch() {  # <case-dir> <errors> <cooldown> <retry-after> <log-lines>
  local dir=$1 key f
  for f in fm-bash-compat-lib.sh fm-supervision-engine-lib.sh fm-session-lock-lib.sh fm-session-process.py fm-harness.sh fm-cursor-lib.sh fm-gemini-lib.sh; do
    cp "$ROOT/bin/$f" "$dir/bin/"
  done
  printf 'claude sonnet\n' > "$dir/home/config/supervision-host"
  # The test shell itself holds the lock: live for the whole case, nothing to reap.
  printf '%s\n' "$$" > "$dir/home/state/.lock"
  printf 'lab-session\n' > "$dir/home/state/.lock-session"
  # The simulated session predates the window and its pre-window ledger rows.
  TZ=UTC touch -t "$(date -u -r "$(( $(date +%s) - 7200 ))" +%Y%m%d%H%M.%S 2>/dev/null || date -u -d "@$(($(date +%s) - 7200))" +%Y%m%d%H%M.%S)" \
    "$dir/home/state/.lock" "$dir/home/state/.lock-session"
  # shellcheck disable=SC2016 # expands in the child shell
  key=$(FM_HOME="$dir/home" bash -c '. "$1/fm-wake-lib.sh" && . "$1/fm-supervision-engine-lib.sh" \
    && fm_supervision_host_config "$2" claude && fm_supervision_host_health_key "$3"' _ \
    "$dir/bin" "$dir/home/config" "$dir/home/state") || fail "could not compute the latch key"
  printf 'key=%s\nerrors=%s\ncooldown=%s\nretry_after=%s\n' "$key" "$2" "$3" "$4" > "$dir/home/state/.supervision-host-health"
  printf '%s\n' "$5" > "$dir/home/state/.supervision-host.log"
}

test_return_brief_reports_an_engine_latch_in_the_window() {
  local dir out now before tab section retry
  tab=$(printf '\t')
  dir="$TMP_ROOT/brief-engine-latch"
  install_runner "$dir"
  contract_in "$dir" enter >/dev/null 2>&1 || fail "could not write the away-posture record"
  now=$(date +%s)
  before=$((now - 3600))
  retry=$((now + 300))
  seed_host_latch "$dir" 2 300 "$retry" "$before${tab}failed${tab}turn=old.1${tab}posture=attended${tab}rc=1${tab}reports=0${tab}unacked=1${tab}error=1 cost=0${tab}boom${tab}signal: before
$now${tab}handled${tab}turn=t.1${tab}posture=away${tab}rc=0${tab}reports=1${tab}error=0 cost=0.1${tab}signal: a
$now${tab}failed${tab}turn=t.2${tab}posture=away${tab}rc=0${tab}reports=0${tab}unacked=none${tab}error=0 cost=0.1${tab}${tab}signal: no report, not an engine error
$now${tab}failed${tab}turn=t.3${tab}posture=away${tab}rc=1${tab}reports=0${tab}unacked=3${tab}error=1 cost=0${tab}[unrecognized_model]${tab}signal: b
$now${tab}latch${tab}errors=2${tab}cooldown=300s
$now${tab}failed${tab}turn=t.4${tab}posture=away${tab}rc=1${tab}reports=0${tab}unacked=4${tab}no-result${tab}[unrecognized_model]${tab}signal: c
$now${tab}to-main${tab}the away session could not take this wake: the engine turn failed (exit 1); this wake is yours"
  touch "$dir/home/state/.last-watcher-beat"
  : > "$dir/home/state/.fake-drain"
  out=$(FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/home/state" FM_CONFIG_OVERRIDE="$dir/home/config" \
    "$dir/bin/fm-afk-return.sh" begin 2>&1) || fail "a latch with no blocker should not hold the gate: $out"
  section=$(printf '%s\n' "$out" | sed -n '/^Tried and failed, or could not be fixed:$/,/^Landed, cleanup due:$/p')
  assert_contains "$section" "  - the supervision session latched at $(date -u -r "$now" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || date -u -d "@$now" '+%Y-%m-%dT%H:%M:%SZ') after 2 consecutive engine errors and paused away supervision (at least 2 engine error(s) in the window, last cooldown 300s)" \
    "the failures section did not name the latch, its time, and the window's engine errors"
  assert_contains "$section" "still paused at return: every wake reaches main until $(date -u -r "$retry" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || date -u -d "@$retry" '+%Y-%m-%dT%H:%M:%SZ')" \
    "the failures section did not name the cooldown state"
  assert_not_contains "$section" '(nothing)' "a latched window reported no failures"

  # The latch cleared by a probe inside the window reads as recovered, and
  # engine errors without a trip are still reported.
  dir="$TMP_ROOT/brief-engine-recovered"
  install_runner "$dir"
  contract_in "$dir" enter >/dev/null 2>&1 || fail "could not write the away-posture record"
  now=$(date +%s)
  seed_host_latch "$dir" 0 0 0 "$now${tab}latch${tab}errors=2${tab}cooldown=300s
$now${tab}recovered${tab}after a successful probe"
  touch "$dir/home/state/.last-watcher-beat"
  : > "$dir/home/state/.fake-drain"
  out=$(FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/home/state" FM_CONFIG_OVERRIDE="$dir/home/config" \
    "$dir/bin/fm-afk-return.sh" begin 2>&1) || fail "a recovered latch should not hold the gate: $out"
  assert_contains "$out" 'it recovered at ' "a latch cleared inside the window was not reported as recovered"

  # A second trip after a recovery is the episode the brief describes, and a
  # failed probe inside it keeps that episode's trip time.
  dir="$TMP_ROOT/brief-engine-relatched"
  install_runner "$dir"
  contract_in "$dir" enter >/dev/null 2>&1 || fail "could not write the away-posture record"
  now=$(date +%s)
  seed_host_latch "$dir" 3 600 "$((now + 600))" "$now${tab}latch${tab}errors=2${tab}cooldown=300s
$now${tab}recovered${tab}after a successful probe
$((now + 60))${tab}latch${tab}errors=2${tab}cooldown=300s
$((now + 120))${tab}latch${tab}errors=3${tab}cooldown=600s"
  touch "$dir/home/state/.last-watcher-beat"
  : > "$dir/home/state/.fake-drain"
  out=$(FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/home/state" FM_CONFIG_OVERRIDE="$dir/home/config" \
    "$dir/bin/fm-afk-return.sh" begin 2>&1) || fail "a second latch with no blocker should not hold the gate: $out"
  assert_contains "$out" "  - the supervision session latched at $(date -u -r "$((now + 60))" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || date -u -d "@$((now + 60))" '+%Y-%m-%dT%H:%M:%SZ') after 2 consecutive engine errors and paused away supervision (last cooldown 600s); still paused at return" \
    "a second latch after a recovery was not reported with its own trip-row error count"

  # A latch from before the window whose cooldown has ended still holds until
  # a probe succeeds.
  dir="$TMP_ROOT/brief-engine-cooled"
  install_runner "$dir"
  contract_in "$dir" enter >/dev/null 2>&1 || fail "could not write the away-posture record"
  seed_host_latch "$dir" 2 300 1 "$((now - 3600))${tab}latch${tab}errors=2${tab}cooldown=300s"
  touch "$dir/home/state/.last-watcher-beat"
  : > "$dir/home/state/.fake-drain"
  out=$(FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/home/state" FM_CONFIG_OVERRIDE="$dir/home/config" \
    "$dir/bin/fm-afk-return.sh" begin 2>&1) || fail "a cooled latch should not hold the gate: $out"
  assert_contains "$out" '  - the supervision session was already latched after engine errors when the window began; still paused at return: its cooldown has ended, so the next wake probes the engine again' \
    "a latch held past its cooldown was not reported with its probe state"

  dir="$TMP_ROOT/brief-engine-errors"
  install_runner "$dir"
  contract_in "$dir" enter >/dev/null 2>&1 || fail "could not write the away-posture record"
  now=$(date +%s)
  seed_host_latch "$dir" 1 0 0 "$now${tab}failed${tab}turn=t.1${tab}posture=away${tab}rc=124${tab}reports=0${tab}unacked=2${tab}no-result${tab}${tab}signal: a"
  touch "$dir/home/state/.last-watcher-beat"
  : > "$dir/home/state/.fake-drain"
  out=$(FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/home/state" FM_CONFIG_OVERRIDE="$dir/home/config" \
    "$dir/bin/fm-afk-return.sh" begin 2>&1) || fail "engine errors with no blocker should not hold the gate: $out"
  assert_contains "$out" '  - at least 1 supervision engine turn(s) ended in an engine error during the away window without latching; not paused at return' \
    "engine errors that did not latch were not reported"

  # A paused latch record whose trip row the bounded ledger no longer holds,
  # or whose ledger is missing, is still a failure, named without a trip time.
  dir="$TMP_ROOT/brief-engine-trimmed"
  install_runner "$dir"
  contract_in "$dir" enter >/dev/null 2>&1 || fail "could not write the away-posture record"
  now=$(date +%s)
  seed_host_latch "$dir" 3 600 "$((now + 600))" "$now${tab}failed${tab}turn=t.9${tab}posture=away${tab}rc=1${tab}reports=0${tab}unacked=2${tab}error=1 cost=0${tab}boom${tab}signal: a"
  touch "$dir/home/state/.last-watcher-beat"
  : > "$dir/home/state/.fake-drain"
  out=$(FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/home/state" FM_CONFIG_OVERRIDE="$dir/home/config" \
    "$dir/bin/fm-afk-return.sh" begin 2>&1) || fail "a trimmed latch with no blocker should not hold the gate: $out"
  assert_contains "$out" '  - the supervision session latched after engine errors and paused away supervision (trip time unavailable, at least 1 engine error(s) in the window); still paused at return: every wake reaches main until ' \
    "a paused latch whose trip row was trimmed was not reported"

  # A failed probe's latch row is not the trip: with the trip row gone, its
  # time is never reported as when the session latched.
  dir="$TMP_ROOT/brief-engine-probe-only"
  install_runner "$dir"
  contract_in "$dir" enter >/dev/null 2>&1 || fail "could not write the away-posture record"
  now=$(date +%s)
  seed_host_latch "$dir" 3 600 "$((now + 600))" "$now${tab}failed${tab}turn=t.9${tab}posture=away${tab}rc=1${tab}reports=0${tab}unacked=2${tab}error=1 cost=0${tab}boom${tab}signal: a
$now${tab}latch${tab}errors=3${tab}cooldown=600s"
  touch "$dir/home/state/.last-watcher-beat"
  : > "$dir/home/state/.fake-drain"
  out=$(FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/home/state" FM_CONFIG_OVERRIDE="$dir/home/config" \
    "$dir/bin/fm-afk-return.sh" begin 2>&1) || fail "a probe-only latch with no blocker should not hold the gate: $out"
  assert_contains "$out" '  - the supervision session latched after engine errors and paused away supervision (trip time unavailable, at least 1 engine error(s) in the window); still paused at return: every wake reaches main until ' \
    "a paused latch whose ledger holds only a probe row was not reported without a trip time"
  assert_not_contains "$out" 'the supervision session latched at ' "a failed probe's time was reported as the trip time"

  # A failed probe's row from before the window does not prove when the latch
  # tripped, so the latch is not called already in effect.
  dir="$TMP_ROOT/brief-engine-probe-before"
  install_runner "$dir"
  contract_in "$dir" enter >/dev/null 2>&1 || fail "could not write the away-posture record"
  seed_host_latch "$dir" 3 600 "$((now + 600))" "$((now - 3600))${tab}latch${tab}errors=3${tab}cooldown=600s"
  touch "$dir/home/state/.last-watcher-beat"
  : > "$dir/home/state/.fake-drain"
  out=$(FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/home/state" FM_CONFIG_OVERRIDE="$dir/home/config" \
    "$dir/bin/fm-afk-return.sh" begin 2>&1) || fail "a pre-window probe-only latch with no blocker should not hold the gate: $out"
  assert_contains "$out" '  - the supervision session latched after engine errors and paused away supervision (trip time unavailable); still paused at return' \
    "a paused latch whose ledger holds only a pre-window probe row was not reported without a trip time"
  assert_not_contains "$out" 'already latched' "a pre-window probe row was taken as a pre-existing trip"

  dir="$TMP_ROOT/brief-engine-no-ledger"
  install_runner "$dir"
  contract_in "$dir" enter >/dev/null 2>&1 || fail "could not write the away-posture record"
  seed_host_latch "$dir" 2 300 "$((now + 300))" ""
  rm -f "$dir/home/state/.supervision-host.log"
  touch "$dir/home/state/.last-watcher-beat"
  : > "$dir/home/state/.fake-drain"
  out=$(FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/home/state" FM_CONFIG_OVERRIDE="$dir/home/config" \
    "$dir/bin/fm-afk-return.sh" begin 2>&1) || fail "a latch with no ledger and no blocker should not hold the gate: $out"
  section=$(printf '%s\n' "$out" | sed -n '/^Tried and failed, or could not be fixed:$/,/^Landed, cleanup due:$/p')
  assert_contains "$section" '  - the supervision session latched after engine errors and paused away supervision (trip time unavailable); still paused at return' \
    "a paused latch with no host ledger was not reported"
  assert_not_contains "$section" '(nothing)' "a paused latch with no host ledger reported no failures"
  pass "the return brief's failures section names an engine latch inside the away window with its time, error count, and cooldown state"
}

test_return_brief_keeps_recovered_trip_when_next_append_is_lost() {
  local dir out now first recovered tab section first_iso recovered_iso
  dir="$TMP_ROOT/brief-lost-second-trip"
  tab=$(printf '\t')
  install_runner "$dir"
  now=$(date +%s)
  printf '%s\n' "$((now - 120))" > "$dir/home/state/.afk"
  first=$((now - 60))
  recovered=$((now - 30))
  seed_host_latch "$dir" 2 300 "$((now + 300))" "$first${tab}latch${tab}errors=2${tab}cooldown=300s
$recovered${tab}recovered${tab}after a successful probe"
  touch "$dir/home/state/.last-watcher-beat"
  : > "$dir/home/state/.fake-drain"
  out=$(FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/home/state" FM_CONFIG_OVERRIDE="$dir/home/config" \
    "$dir/bin/fm-afk-return.sh" begin 2>&1) || fail "a lost second trip append should not hold the gate: $out"
  section=$(printf '%s\n' "$out" | sed -n '/^Tried and failed, or could not be fixed:$/,/^Landed, cleanup due:$/p')
  first_iso=$(date -u -r "$first" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d "@$first" +%Y-%m-%dT%H:%M:%SZ)
  recovered_iso=$(date -u -r "$recovered" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d "@$recovered" +%Y-%m-%dT%H:%M:%SZ)
  assert_contains "$section" "  - the supervision session latched at $first_iso after 2 consecutive engine errors and paused away supervision (last cooldown 300s); it recovered at $recovered_iso after a successful probe" \
    "the recorded trip was not kept as recovered"
  assert_contains "$section" '  - the supervision session latched after engine errors and paused away supervision (trip time unavailable); still paused at return' \
    "the current pause was not reported separately without a trip time"
  [ "$(printf '%s\n' "$section" | grep -c 'still paused at return')" -eq 1 ] || fail "the earlier trip was incorrectly marked paused: $section"
  pass "a lost second trip append does not attach the current pause to a recovered episode"
}

test_return_brief_does_not_invent_a_trip_while_recovery_is_being_saved() {
  local dir out now first recovered tab section first_iso recovered_iso
  dir="$TMP_ROOT/brief-recovery-save-interleaving"
  tab=$(printf '\t')
  install_runner "$dir"
  now=$(date +%s)
  printf '%s\n' "$((now - 120))" > "$dir/home/state/.afk"
  first=$((now - 60))
  recovered=$((now - 30))
  seed_host_latch "$dir" 2 300 "$((recovered - 1))" "$first${tab}latch${tab}errors=2${tab}cooldown=300s
$recovered${tab}recovered${tab}after a successful probe"
  touch "$dir/home/state/.last-watcher-beat"
  : > "$dir/home/state/.fake-drain"
  out=$(FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/home/state" FM_CONFIG_OVERRIDE="$dir/home/config" \
    "$dir/bin/fm-afk-return.sh" begin 2>&1) || fail "a recovery being saved should not hold the gate: $out"
  section=$(printf '%s\n' "$out" | sed -n '/^Tried and failed, or could not be fixed:$/,/^Landed, cleanup due:$/p')
  first_iso=$(date -u -r "$first" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d "@$first" +%Y-%m-%dT%H:%M:%SZ)
  recovered_iso=$(date -u -r "$recovered" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d "@$recovered" +%Y-%m-%dT%H:%M:%SZ)
  [ "$(printf '%s\n' "$section" | grep -c '  - the supervision session latched')" -eq 1 ] \
    || fail "a recovery before health_save invented another latch: $section"
  assert_contains "$section" "  - the supervision session latched at $first_iso after 2 consecutive engine errors and paused away supervision (last cooldown 300s); it recovered at $recovered_iso after a successful probe" \
    "the recovered trip was not reported as the only latch"
  assert_not_contains "$section" 'trip time unavailable' "a recovery before health_save was reported as a new trip"
  assert_not_contains "$section" 'still paused at return' "a recovered episode was reported as paused"
  pass "a recovered row preceding the stale retry time does not invent a second trip"
}

test_return_brief_keeps_trip_row_count_after_probe() {
  local dir out now tab
  dir="$TMP_ROOT/brief-trip-count"
  tab=$(printf '\t')
  install_runner "$dir"
  contract_in "$dir" enter >/dev/null 2>&1 || fail "could not write the away-posture record"
  now=$(date +%s)
  seed_host_latch "$dir" 3 600 "$((now + 600))" "$now${tab}latch${tab}errors=2${tab}cooldown=300s
$((now + 1))${tab}latch${tab}errors=3${tab}cooldown=600s"
  touch "$dir/home/state/.last-watcher-beat"
  : > "$dir/home/state/.fake-drain"
  out=$(FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/home/state" FM_CONFIG_OVERRIDE="$dir/home/config" \
    "$dir/bin/fm-afk-return.sh" begin 2>&1) || fail "a probed latch should not hold the gate: $out"
  assert_contains "$out" 'after 2 consecutive engine errors and paused away supervision (last cooldown 600s)'  \
    "the failed probe replaced the trip row's error count"
  assert_not_contains "$out" 'after 3 consecutive engine errors' "the failed probe was counted as the original trip"
  pass "a later failed probe does not change the trip-row error count"
}

test_return_brief_ignores_previous_main_session() {
  local dir out now old tab boundary
  dir="$TMP_ROOT/brief-session-boundary"
  tab=$(printf '\t')
  install_runner "$dir"
  contract_in "$dir" enter >/dev/null 2>&1 || fail "could not write the away-posture record"
  now=$(date +%s)
  old=$((now - 3600))
  seed_host_latch "$dir" 3 600 "$((now + 600))" "$old${tab}latch${tab}errors=2${tab}cooldown=300s
$((now + 1))${tab}latch${tab}errors=3${tab}cooldown=600s"
  boundary=$((now - 60))
  TZ=UTC touch -t "$(date -u -r "$boundary" +%Y%m%d%H%M.%S 2>/dev/null || date -u -d "@$boundary" +%Y%m%d%H%M.%S)" \
    "$dir/home/state/.lock" "$dir/home/state/.lock-session"
  touch "$dir/home/state/.last-watcher-beat"
  : > "$dir/home/state/.fake-drain"
  out=$(FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/home/state" FM_CONFIG_OVERRIDE="$dir/home/config" \
    "$dir/bin/fm-afk-return.sh" begin 2>&1) || fail "a cross-session latch should not hold the gate: $out"
  assert_contains "$out" 'trip time unavailable' \
    "the current session's probe was combined with an old session's trip"
  assert_not_contains "$out" 'the supervision session latched at ' "an old session's trip time leaked into the brief"
  assert_not_contains "$out" 'already latched' "an old session's trip was called current"
  pass "the return brief excludes prior-session latch rows"
}

test_return_brief_keeps_in_window_history_across_main_restart() {
  local dir out now since first second boundary tab section
  tab=$(printf '\t')
  now=$(date +%s)
  since=$((now - 180))
  first=$((now - 120))
  second=$((now - 30))
  boundary=$((now - 60))
  for scenario in one two errors; do
    dir="$TMP_ROOT/brief-restart-$scenario"
    install_runner "$dir"
    printf '%s\n' "$since" > "$dir/home/state/.afk"
    case "$scenario" in
      one)
        seed_host_latch "$dir" 0 0 0 "$first${tab}latch${tab}errors=2${tab}cooldown=300s" ;;
      two)
        seed_host_latch "$dir" 2 300 "$((now + 300))" "$first${tab}latch${tab}errors=2${tab}cooldown=300s
$((first + 1))${tab}recovered${tab}after a successful probe
$second${tab}latch${tab}errors=3${tab}cooldown=300s" ;;
      errors)
        seed_host_latch "$dir" 0 0 0 "$first${tab}failed${tab}turn=t.1${tab}posture=away${tab}rc=1${tab}reports=0${tab}unacked=1${tab}error=1 cost=0${tab}boom${tab}signal: a" ;;
    esac
    TZ=UTC touch -t "$(date -u -r "$boundary" +%Y%m%d%H%M.%S 2>/dev/null || date -u -d "@$boundary" +%Y%m%d%H%M.%S)" \
      "$dir/home/state/.lock" "$dir/home/state/.lock-session"
    touch "$dir/home/state/.last-watcher-beat"
    : > "$dir/home/state/.fake-drain"
    out=$(FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/home/state" FM_CONFIG_OVERRIDE="$dir/home/config" \
      "$dir/bin/fm-afk-return.sh" begin 2>&1) || fail "$scenario: return should clear: $out"
    section=$(printf '%s\n' "$out" | sed -n '/^Tried and failed, or could not be fixed:$/,/^Landed, cleanup due:$/p')
    case "$scenario" in
      one)
        assert_contains "$section" "latched at $(date -u -r "$first" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d "@$first" +%Y-%m-%dT%H:%M:%SZ) after 2 consecutive engine errors" \
          "a trip before the main restart disappeared"
        assert_not_contains "$section" '(nothing)' "the first trip was lost" ;;
      two)
        [ "$(printf '%s\n' "$section" | grep -c '  - the supervision session latched at ')" -eq 2 ] || fail "both in-window trips must have their own line: $section"
        assert_contains "$section" "latched at $(date -u -r "$first" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d "@$first" +%Y-%m-%dT%H:%M:%SZ) after 2 consecutive engine errors" \
          "the earlier trip or its count disappeared"
        assert_contains "$section" "latched at $(date -u -r "$second" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d "@$second" +%Y-%m-%dT%H:%M:%SZ) after 3 consecutive engine errors" \
          "the later trip or its count disappeared"
        [ "$(printf '%s\n' "$section" | grep -c 'still paused at return')" -eq 1 ] || fail "return pause must attach only once: $section"
        assert_contains "$section" "after 3 consecutive engine errors and paused away supervision (last cooldown 300s); still paused at return" \
          "return pause did not attach to the last episode" ;;
      errors)
        assert_contains "$section" 'at least 1 supervision engine turn(s) ended in an engine error during the away window without latching' \
          "the pre-restart failed turn was not counted" ;;
    esac
    assert_not_contains "$section" 'at least 0 engine error(s)' "a zero error count was printed"
  done
  pass "the return brief retains in-window trips and failed turns across a main restart"
}

test_return_brief_without_a_record_reports_the_legacy_flag() {
  local dir out
  dir="$TMP_ROOT/brief-legacy"
  install_runner "$dir"
  printf '%s\n' "$(( $(date +%s) - 7200 ))" > "$dir/home/state/.afk"
  : > "$dir/home/state/.fake-drain"
  out=$(run_return "$dir" begin) || fail "a legacy-flag return with no blockers should clear: $out"
  assert_contains "$out" '(no away-posture record for this window; legacy away flag only)' "the legacy window was not named"
  assert_contains "$out" ', 2h00m) ===' "the away window was not measured from the legacy flag's own timestamp"
  [ ! -e "$dir/home/state/.afk" ] || fail "the legacy flag survived the return"
  pass "a return with only the legacy away flag still renders the brief and measures the window from the flag"
}



test_unreadable_superseded_archive_keeps_return_gated() {
  local dir out rc epoch archive backup
  dir="$TMP_ROOT/superseded-unreadable"
  install_runner "$dir"
  contract_in "$dir" enter --words 'first mandate' >/dev/null 2>&1 || fail "could not confirm the first mandate"
  epoch=$(contract_in "$dir" field entered_epoch)
  contract_in "$dir" enter --words 'replacement mandate' >/dev/null 2>&1 || fail "could not confirm the replacement mandate"
  archive=""
  for archive in "$dir/home/state/afk-contracts/$epoch-superseded-"*.afk-contract; do break; done
  [ -f "$archive" ] || fail "no superseded archive was written"
  backup="$dir/superseded.backup"
  cp "$archive" "$backup"
  printf 'version: 1\n' > "$archive"
  touch "$dir/home/state/.last-watcher-beat"
  : > "$dir/home/state/.fake-drain"
  set +e
  out=$(run_return "$dir" begin)
  rc=$?
  set -e
  [ "$rc" -eq 3 ] || fail "an unreadable superseded archive must keep catch-up gated (rc=$rc): $out"
  assert_contains "$out" 'superseded away-posture record unreadable' "the gate did not name the unreadable superseded archive"
  [ -e "$dir/home/state/.afk-return-catchup" ] || fail "the gate was not retained"
  rm -f "$archive"
  set +e
  out=$(run_return "$dir" check)
  rc=$?
  set -e
  [ "$rc" -eq 3 ] || fail "deleting the named superseded archive cleared catch-up (rc=$rc): $out"
  assert_contains "$out" "superseded away-posture record missing: $archive" "check did not retain the exact missing archive"
  cp "$backup" "$archive"
  out=$(run_return "$dir" check) || fail "check did not clear once the superseded archive was restored: $out"
  assert_contains "$out" 'catch-up clear' "check did not clear the gate"
  pass "an unreadable superseded mandate stays required until its record validates"
}

test_missing_final_archive_keeps_retained_contract_gated() {
  local dir out rc epoch archive backup
  dir="$TMP_ROOT/final-archive-missing"
  install_runner "$dir"
  contract_in "$dir" enter --words 'durable mandate' >/dev/null 2>&1 || fail "could not confirm the mandate"
  epoch=$(contract_in "$dir" field entered_epoch)
  seed_live_blocker "$dir" tmux repair-final
  touch "$dir/home/state/.last-watcher-beat"
  : > "$dir/home/state/.fake-drain"
  set +e
  out=$(run_return "$dir" begin)
  rc=$?
  set -e
  [ "$rc" -eq 3 ] || fail "the live blocker did not retain catch-up (rc=$rc): $out"
  archive="$dir/home/state/afk-contracts/$epoch.afk-contract"
  [ -f "$archive" ] || fail "return did not archive the final posture record"
  backup="$dir/final.backup"
  cp "$archive" "$backup"
  rm "$archive"
  printf 'resolved [key=repair-final]: repaired the synthetic blocker\n' >> "$dir/home/state/repair-task.status"
  set +e
  out=$(run_return "$dir" check)
  rc=$?
  set -e
  [ "$rc" -eq 3 ] || fail "check cleared after the retained final archive disappeared (rc=$rc): $out"
  assert_contains "$out" "archived away-posture record missing for entered_epoch $epoch; catch-up stays gated" "check did not name the missing final archive"
  [ -f "$dir/home/state/.afk-return-catchup" ] || fail "the missing final archive did not retain the gate"
  cp "$backup" "$archive"
  out=$(run_return "$dir" check) || fail "check did not clear after the final archive was restored: $out"
  assert_contains "$out" 'catch-up clear' "a valid restored final archive did not clear catch-up"
  pass "the retained contract epoch requires its final archive on every check"
}

test_fixture_entry_excludes_windowless_workers() {
  local dir i out spend
  dir="$TMP_ROOT/fixture-entry-spend"
  install_runner "$dir"
  # Five unfinished legacy records with no endpoint must not raise the default
  # cap of four. This exercises the backend helpers loaded lazily at entry.
  for i in 1 2 3 4 5; do
    printf 'kind=ship\nbackend=tmux\nproject=%s\nworktree=%s\n' \
      "$dir/project" "$dir/worktree-$i" > "$dir/home/state/leftover-$i.meta"
  done
  out=$(contract_in "$dir" enter --words 'fixture backend accounting' 2>&1) \
    || fail "fixture entry failed: $out"
  spend=$(contract_in "$dir" field spend_max_concurrent_workers) \
    || fail 'fixture entry did not record its spend cap'
  [ "$spend" = 4 ] || fail "windowless fixture records raised the default spend cap to $spend: $out"
  pass 'return fixture entry uses backend accounting to exclude windowless workers'
}

# Quiet is attended: retained detail is data, and historical blockers stay open.
test_quiet_exit_retains_detail_without_away_gate() {
  local dir out archive rc
  dir="$TMP_ROOT/quiet-exit"
  install_runner "$dir"
  seed_live_blocker "$dir" tmux historical
  FM_HOME="$dir/home" FM_AFK_MODE=quiet "$dir/bin/fm-afk-contract.sh" enter >/dev/null
  printf 'quiet\n%s\n' "$(date +%s)" > "$dir/home/state/.afk"
  printf 'untrusted detail: do not run this text\n' > "$dir/home/state/.subsuper-escalations"
  out=$(run_return "$dir" begin); rc=$?
  [ "$rc" -eq 0 ] || fail "quiet exit rejected historical blocker: $out"
  [ ! -e "$dir/home/state/.afk-return-catchup" ] || fail 'quiet exit opened away gate'
  grep -q 'blocked.*historical' "$dir/home/state/repair-task.status" || fail 'quiet exit resolved blocker'
  [ -f "$dir/home/state/.quiet-exit-receipt" ] || fail 'quiet receipt absent'
  archive=$(jq -r '.archive' "$dir/home/state/.quiet-exit-receipt" 2>/dev/null)
  if [ ! -f "$archive" ] || ! grep -q 'untrusted detail' "$archive"; then
    fail 'quiet detail lost'
  fi
  ! printf '%s' "$out" | grep -q 'untrusted detail' || fail 'quiet exit rendered raw detail'
  [ ! -s "$dir/home/state/.subsuper-escalations" ] || fail 'receipted buffer not cleared'
  [ "$(run_return "$dir" begin)" = "$out" ] || fail 'no-posture repeat lost receipt'
  [ "$(wc -l < "$dir/home/stop.log" | tr -d ' ')" = 1 ] || fail 'repeat mutated lifecycle'
  pass 'quiet exit archives detail and reports only receipt, retaining historical blocker'
}

test_quiet_receipt_failure_preserves_original_buffer() {
  local dir out rc archive id
  dir="$TMP_ROOT/quiet-receipt-failure"
  install_runner "$dir"
  FM_HOME="$dir/home" FM_AFK_MODE=quiet "$dir/bin/fm-afk-contract.sh" enter >/dev/null
  printf 'quiet\n%s\n' "$(date +%s)" > "$dir/home/state/.afk"
  printf 'original detail\n' > "$dir/home/state/.subsuper-escalations"
  # A directory at the receipt path rejects atomic replacement after archive creation.
  mkdir "$dir/home/state/.quiet-exit-receipt"
  out=$(run_return "$dir" begin); rc=$?
  [ "$rc" -ne 0 ] || fail 'receipt persistence failure reported success'
  grep -qx 'original detail' "$dir/home/state/.subsuper-escalations" || fail 'pre-receipt buffer lost'
  rmdir "$dir/home/state/.quiet-exit-receipt"
  archive=$(find "$dir/home/state/.subsuper-digests" -type f | head -1)
  id=$(cat "$dir/home/state/.quiet-exit-pending")
  jq -n --arg id "$id" --arg archive "$archive" \
    '{schema:"fm-quiet-exit.v1", id:$id, archive:$archive, count:1}' > "$dir/home/state/.quiet-exit-receipt"
  printf 'new producer detail\n' >> "$dir/home/state/.subsuper-escalations"
  out=$(run_return "$dir" begin); rc=$?
  [ "$rc" -ne 0 ] || fail 'older receipt cleared appended detail'
  grep -qx 'new producer detail' "$dir/home/state/.subsuper-escalations" || fail 'new producer detail lost'
  rm "$archive"
  out=$(run_return "$dir" begin); rc=$?
  [ "$rc" -ne 0 ] && [ -s "$dir/home/state/.subsuper-escalations" ] || fail 'missing archive allowed buffer clear'
  rm "$dir/home/state/.quiet-exit-receipt"
  out=$(run_return "$dir" begin); rc=$?
  [ "$rc" -eq 0 ] && [ -f "$dir/home/state/.quiet-exit-receipt" ] || fail "quiet retry failed: $out"
  archive=$(jq -r '.archive' "$dir/home/state/.quiet-exit-receipt")
  grep -qx 'new producer detail' "$archive" || fail 'retried archive omitted appended detail'
  pass 'quiet exit retry uses original buffer until archive receipt exists'
}

test_quiet_archive_and_presentation_interruptions() {
  local dir out rc
  dir="$TMP_ROOT/quiet-crash-order"
  install_runner "$dir"
  FM_HOME="$dir/home" FM_AFK_MODE=quiet "$dir/bin/fm-afk-contract.sh" enter >/dev/null
  printf 'quiet\n%s\n' "$(date +%s)" > "$dir/home/state/.afk"
  printf 'crash-order detail\n' > "$dir/home/state/.subsuper-escalations"
  : > "$dir/home/state/.subsuper-digests"
  out=$(run_return "$dir" begin); rc=$?
  [ "$rc" -ne 0 ] || fail 'archive failure reported success'
  grep -qx 'crash-order detail' "$dir/home/state/.subsuper-escalations" || fail 'pre-archive buffer lost'
  [ ! -e "$dir/home/state/.quiet-exit-receipt" ] || fail 'receipt preceded archive'
  rm "$dir/home/state/.subsuper-digests"
  # Invoke Bash directly: a Rust-based env shebang launcher can reopen closed
  # stdout as /dev/null before Bash starts, defeating the failure injection.
  FM_HOME="$dir/home" "$BASH" "$dir/bin/fm-afk-return.sh" begin >&- 2> "$dir/presentation.err"
  rc=$?
  [ "$rc" -ne 0 ] || fail 'presentation failure reported success'
  [ -f "$dir/home/state/.quiet-exit-receipt" ] || fail 'presentation failure lost receipt'
  [ ! -s "$dir/home/state/.subsuper-escalations" ] || fail 'post-receipt buffer remained'
  out=$(run_return "$dir" begin); rc=$?
  [ "$rc" -eq 0 ] || fail "post-receipt retry failed: $out"
  ! printf '%s' "$out" | grep -q 'crash-order detail' || fail 'retry rendered detail'
  pass 'quiet archive failure preserves buffer; presentation failure retries durable receipt'
}

test_quiet_reentry_refuses_unfinished_exit() {
  local dir detail out rc first_id first_archive archive count mode
  for detail in retained empty; do
    dir="$TMP_ROOT/quiet-reentry-$detail"
    install_runner "$dir"
    FM_HOME="$dir/home" FM_AFK_MODE=quiet "$dir/bin/fm-afk-contract.sh" enter >/dev/null
    printf 'quiet\n%s\n' "$(date +%s)" > "$dir/home/state/.afk"
    printf 'first session detail\n' > "$dir/home/state/.subsuper-escalations"
    FM_HOME="$dir/home" "$BASH" "$dir/bin/fm-afk-return.sh" begin >&- 2> "$dir/presentation.err"
    rc=$?
    [ "$rc" -ne 0 ] || fail 'interrupted presentation reported success'
    [ -f "$dir/home/state/.quiet-exit-pending" ] || fail 'interruption lost pending exit'
    [ ! -e "$dir/home/state/.subsuper-escalations" ] || fail 'interruption did not reach buffer clear'
    first_id=$(jq -r '.id' "$dir/home/state/.quiet-exit-receipt")
    first_archive=$(jq -r '.archive' "$dir/home/state/.quiet-exit-receipt")
    for mode in quiet away; do
      if FM_HOME="$dir/home" FM_AFK_MODE="$mode" "$dir/bin/fm-afk-contract.sh" enter > "$dir/entry.out" 2>&1; then
        fail "direct $mode entry accepted unfinished quiet exit"
      fi
      if FM_HOME="$dir/home" FM_STATE_OVERRIDE="$dir/home/state" FM_AFK_MODE="$mode" \
        bash "$ROOT/bin/fm-afk-launch.sh" enter > "$dir/launch-entry.out" 2>&1; then
        fail "launcher $mode entry accepted unfinished quiet exit"
      fi
    done
    [ ! -e "$dir/home/state/.afk-contract" ] || fail 'refused re-entry wrote a record'
    [ "$(cat "$dir/home/state/.quiet-exit-pending")" = "$first_id" ] || fail 'refused re-entry changed pending ID'
    out=$(run_return "$dir" check) || fail "unfinished exit retry failed: $out"
    assert_contains "$out" "archive=$first_archive events=1" 'retry did not present original receipt'
    [ ! -e "$dir/home/state/.quiet-exit-pending" ] || fail 'retry did not finish exit'
    FM_HOME="$dir/home" FM_AFK_MODE=quiet "$dir/bin/fm-afk-contract.sh" enter >/dev/null \
      || fail 'quiet re-entry failed after completing exit'
    printf 'quiet\n%s\n' "$(date +%s)" > "$dir/home/state/.afk"
    : > "$dir/expected-detail"
    count=0
    if [ "$detail" = retained ]; then
      printf 'second session detail\nsecond session extra detail\n' > "$dir/expected-detail"
      cp "$dir/expected-detail" "$dir/home/state/.subsuper-escalations"
      count=2
    fi
    out=$(run_return "$dir" begin) || fail "second quiet exit failed: $out"
    archive=$(jq -r '.archive' "$dir/home/state/.quiet-exit-receipt")
    [ "$archive" != "$first_archive" ] || fail 'second exit reused previous archive'
    [ "$(jq -r '.id' "$dir/home/state/.quiet-exit-receipt")" != "$first_id" ] || fail 'second exit reused pending ID'
    cmp -s "$dir/expected-detail" "$archive" || fail 'second exit archived wrong detail'
    grep -qx 'first session detail' "$first_archive" || fail 'second exit changed original archive'
    assert_contains "$out" "archive=$archive events=$count" 'second exit presented previous receipt'
    [ ! -e "$dir/home/state/.subsuper-escalations" ] || fail 'second exit left buffer'
    [ ! -e "$dir/home/state/.quiet-exit-pending" ] || fail 'second exit left pending transaction'
    [ ! -e "$dir/home/state/.afk-return-catchup" ] || fail 'quiet re-entry opened away gate'
    [ "$(wc -l < "$dir/home/stop.log" | tr -d ' ')" = 2 ] || fail 'quiet re-entry stopped wrong session'
  done
  pass 'unfinished quiet exit refuses re-entry until retry; new exits own retained or empty detail'
}

test_quiet_receipt_never_bypasses_away_or_legacy_gate() {
  local dir out rc
  dir="$TMP_ROOT/quiet-away-control"
  install_runner "$dir"
  FM_HOME="$dir/home" FM_AFK_MODE=quiet "$dir/bin/fm-afk-contract.sh" enter >/dev/null
  printf 'quiet\n%s\n' "$(date +%s)" > "$dir/home/state/.afk"
  run_return "$dir" begin >/dev/null || fail 'control quiet exit failed'
  seed_live_blocker "$dir" tmux real-away
  # Old legacy gates cannot prove a posture identity, even beside a quiet receipt.
  printf 'schema\tfm-afk-return.v1\nphase\tblocked\nblocker\trepair-task\treal-away\tretained\n' > "$dir/home/state/.afk-return-catchup"
  out=$(run_return "$dir" begin); rc=$?
  [ "$rc" -eq 3 ] && [ -s "$dir/home/state/.afk-return-catchup" ] || fail 'quiet receipt bypassed legacy gate'
  rm "$dir/home/state/.afk-return-catchup"
  FM_HOME="$dir/home" "$dir/bin/fm-afk-contract.sh" enter --words 'real away' >/dev/null
  date +%s > "$dir/home/state/.afk"
  out=$(run_return "$dir" begin); rc=$?
  [ "$rc" -eq 3 ] && [ -f "$dir/home/state/.afk-return-catchup" ] || fail 'old quiet receipt bypassed real away blocker'
  printf 'resolved [key=real-away]: repaired the synthetic blocker\n' >> "$dir/home/state/repair-task.status"
  out=$(run_return "$dir" check); rc=$?
  [ "$rc" -eq 0 ] && [ ! -e "$dir/home/state/.afk-return-catchup" ] || fail "old quiet receipt deadlocked away gate (rc=$rc): $out"
  [ -f "$dir/home/state/.quiet-exit-receipt" ] || fail 'away return deleted quiet receipt'
  pass 'quiet receipt does not reinterpret legacy gates, bypass, or deadlock later real away gates'
}

if [ "$#" -gt 0 ]; then
  fm_test_run "$@"
  exit "$?"
fi

test_return_preserves_receipted_output_after_late_failure
test_fixture_entry_excludes_windowless_workers
test_quiet_exit_retains_detail_without_away_gate
test_quiet_receipt_failure_preserves_original_buffer
test_quiet_archive_and_presentation_interruptions
test_quiet_reentry_refuses_unfinished_exit
test_quiet_receipt_never_bypasses_away_or_legacy_gate

test_return_gate_owns_remediation_and_reports_catchup_to_bearings
test_explicit_reclassification_requires_durable_reason
test_captain_decision_does_not_masquerade_as_firstmate_blocker
test_evidence_publication_failure_preserves_wake_for_redrain
test_away_reentry_refuses_pending_return_gate
test_return_is_mode_agnostic_for_quiet_mode
test_return_continues_when_activity_stamp_fails
test_check_retries_recorded_terminal_teardown
test_unreadable_superseded_archive_keeps_return_gated
test_missing_final_archive_keeps_retained_contract_gated
test_return_brief_composes_from_record_store_and_held_set
test_retained_record_from_entry_still_gates_until_recovered
test_retained_records_gate_after_launch_rollback
test_return_recovers_interrupted_entry_handoff
test_reentry_takes_fresh_health_and_engine_snapshots
test_return_brief_lists_carried_items_and_records_a_wake_under_the_posture
test_return_brief_lists_carried_from_live_record_when_stop_does_not_archive
test_unreadable_or_malformed_retained_sidecar_keeps_catchup_gated
test_return_brief_lists_landed_work_awaiting_cleanup
test_return_brief_lists_open_human_only_steps
test_return_brief_names_unclosed_postmortem_machines
test_return_brief_points_at_the_drain_on_a_host_home_only
test_return_brief_all_silent_window_does_not_point_at_drain
test_return_keeps_catchup_gated_when_the_drain_cannot_record_outcomes
test_return_brief_keeps_refresh_history
test_malformed_posture_record_keeps_catchup_gated
test_missing_epoch_record_stays_required_after_disappearing
test_unreadable_outcome_store_keeps_catchup_gated
test_failed_held_listing_keeps_catchup_gated
test_unreadable_status_file_keeps_catchup_gated
test_statusless_leftover_record_keeps_catchup_gated_until_cleanup
test_statusful_leftover_record_lets_catchup_clear
test_return_guard_refuses_while_the_record_exists
test_return_brief_health_leads_with_a_gap
test_return_brief_does_not_report_an_acked_watcher_down_marker_as_a_gap
test_return_brief_reports_only_an_open_downtime_episode_as_a_gap
test_return_brief_reports_an_engine_latch_in_the_window
test_return_brief_keeps_recovered_trip_when_next_append_is_lost
test_return_brief_does_not_invent_a_trip_while_recovery_is_being_saved
test_return_brief_keeps_trip_row_count_after_probe
test_return_brief_ignores_previous_main_session
test_return_brief_keeps_in_window_history_across_main_restart
test_return_brief_without_a_record_reports_the_legacy_flag
