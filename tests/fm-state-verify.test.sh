#!/usr/bin/env bash
# Behavioral tests for bin/fm-state-verify.sh and tools/replay/replay_captain_session.py.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

VERIFY="$ROOT/bin/fm-state-verify.sh"
REPLAY="$ROOT/tools/replay/replay_captain_session.py"
TMP_ROOT=$(fm_test_tmproot fm-state-verify-tests)

make_clean_home() {
  local dir=$1
  mkdir -p "$dir/state" "$dir/data/orders/pending" "$dir/data/orders/acked" \
    "$dir/data/orders/done" "$dir/data/orders/parked" "$dir/config"
  printf '12345\n' > "$dir/state/.lock"
  printf 'session-abc\nanchor_pid=12345\nbackend=orca\nterminal=term_1\n' > "$dir/state/.lock-session"
  printf 'backend=orca\ntarget=term_1\nat=1700000000\n' > "$dir/state/captain-handle"
  {
    printf '2023-11-14T22:13:20Z\t1700000000\treceived\tgoal-1\tsummary=fix tests\n'
    printf '2023-11-14T22:14:20Z\t1700000060\tqueued\tgoal-1\treason=waiting\n'
    printf '2023-11-14T22:15:20Z\t1700000120\tdispatched\tgoal-1\ttask=task-1\n'
    printf '2023-11-14T22:16:20Z\t1700000180\tfailover\tgoal-1\ttask=task-1 from=claude to=codex reason=quota\n'
  } > "$dir/state/dispatch-log.tsv"
  printf 'kind=ship\nmode=no-mistakes\nbranch=fm/test-1\npr=https://github.com/example/repo/pull/1\n' > "$dir/state/task-1.meta"
  printf '2023-11-14T22:15:20Z started: working\n' > "$dir/state/task-1.status"
  printf '1700000100\t3\tsignal\ttask-1\tdone: ready\n' > "$dir/state/.wake-queue"
  printf '3\n' > "$dir/state/.wake-queue.seq"
  printf '1700000050\tack\tgen-1\t2\t1,2\t["task-0","task-0"]\n' > "$dir/state/wake-ledger.tsv"
  printf 'id=1700000000-aaaaaaaa\nsha256=%064d\nat=2023-11-14T22:13:20Z\nfrom=scheduler\nkind=order\n--\nRun checks\n' 0 \
    > "$dir/data/orders/pending/1700000000-aaaaaaaa.order"
  printf 'id=1700000001-bbbbbbbb\nsha256=%064d\nat=2023-11-14T22:13:21Z\nfrom=scheduler\nkind=hold\n--\nHold deploys\n' 1 \
    > "$dir/data/orders/done/1700000001-bbbbbbbb.order"
  printf 'lifted after release\n' > "$dir/data/orders/done/1700000001-bbbbbbbb.outcome"
  printf '2023-11-14T22:13:20Z\t1700000000\t1700000000-aaaaaaaa\tsent\taaaaaaaa\tkind=order\n' > "$dir/data/orders/log.tsv"
  printf '2023-11-14T22:13:21Z\t1700000001\t1700000001-bbbbbbbb\tdone\tbbbbbbbb\tlifted\n' >> "$dir/data/orders/log.tsv"
  cat > "$dir/config/merge-gate.json" <<'JSON'
{"schema":"fm-merge-gate-config.v1","repository":"example/repo","ticket_prefix":"TKT","base_branch":"main","closing_keyword":"Closes","check_app_id":42,"checks":["ci"],"red_paths":["auth/"],"allowed_paths":["^docs/.*\\.md$"],"green_max_lines":200,"green_max_files":6,"yellow_max_lines":80,"yellow_max_files":2}
JSON
}

test_clean_home_and_readonly_guarantee() {
  local home="$TMP_ROOT/clean-ro" out rc=0
  make_clean_home "$home"

  # Usage and help contracts.
  out=$(bash "$VERIFY" --help) || fail "--help failed"
  printf '%s' "$out" | grep -q 'read-only boundary invariant verifier' || fail "unexpected --help text"
  bash "$VERIFY" --unknown-flag >/dev/null 2>&1 || rc=$?
  expect_code 2 "$rc" "unknown flag must exit 2"

  # Verify clean home in read-only mode (verifier must never write or mkdir).
  chmod -R a-w "$home"
  out=$(bash "$VERIFY" --home "$home") || {
    chmod -R u+w "$home"
    fail "clean read-only home failed text verify: $out"
  }
  printf '%s\n' "$out" | grep -q '^state-verify: ok checks=7 violations=0$' || {
    chmod -R u+w "$home"
    fail "unexpected clean summary: $out"
  }

  out=$(bash "$VERIFY" --home "$home" --json) || {
    chmod -R u+w "$home"
    fail "clean read-only home failed json verify: $out"
  }
  chmod -R u+w "$home"

  printf '%s\n' "$out" | jq -e '
    .schema == "fm-state-verify.v1" and
    .ok == true and
    .checks_run == 7 and
    .violation_count == 0 and
    (.violations | length == 0)
  ' >/dev/null || fail "invalid clean json output: $out"

  # Windows tagged PID in state/.lock and newline-less .wake-queue.seq are accepted.
  printf 'win:4321\n' > "$home/state/.lock"
  printf 'session-win\nanchor_pid=win:4321\n' > "$home/state/.lock-session"
  printf '3' > "$home/state/.wake-queue.seq"
  bash "$VERIFY" --home "$home" >/dev/null || fail "Windows tagged lock pid and newline-less seq should pass"

  pass "${FUNCNAME[0]}"
}

test_symlink_and_missing_home_refusal() {
  local missing="$TMP_ROOT/does-not-exist" home="$TMP_ROOT/sym-home" link_home="$TMP_ROOT/sym-link"
  local eq_home="$TMP_ROOT/env=prod"
  local out rc=0

  out=$(bash "$VERIFY" --home "$missing" --json) || rc=$?
  expect_code 1 "$rc" "missing home must exit 1"
  printf '%s\n' "$out" | jq -e '.ok == false and (.violations | any(.code == "home_missing"))' >/dev/null \
    || fail "missing home should report home_missing: $out"

  make_clean_home "$home"
  ln -s "$home" "$link_home"
  rc=0
  out=$(bash "$VERIFY" --home "$link_home" --json) || rc=$?
  expect_code 1 "$rc" "symlinked FM_HOME must exit 1"
  printf '%s\n' "$out" | jq -e '.violations | any(.code == "symlink_refusal")' >/dev/null \
    || fail "symlinked FM_HOME should report symlink_refusal: $out"

  # Trailing slash on a symlinked --home must still refuse (not follow).
  rc=0
  out=$(bash "$VERIFY" --home "$link_home/" --json) || rc=$?
  expect_code 1 "$rc" "trailing-slash symlinked FM_HOME must exit 1"
  printf '%s\n' "$out" | jq -e '.violations | any(.code == "symlink_refusal")' >/dev/null \
    || fail "trailing-slash symlinked FM_HOME should report symlink_refusal: $out"

  # A home path containing '=' must not bypass AWK checks, and backslashes in
  # malformed values must serialize as valid JSON without escape corruption.
  make_clean_home "$eq_home"
  printf 'bad\\t\\n\\value\\\n' > "$eq_home/state/.lock"
  printf 'not_a_kv_line\n' > "$eq_home/state/task-1.meta"
  rc=0
  out=$(bash "$VERIFY" --home "$eq_home" --json) || rc=$?
  expect_code 1 "$rc" "home with = and backslash details must fail closed"
  printf '%s\n' "$out" | jq -e '
    .ok == false and
    (.violations | any(.code == "lock_invalid_pid" and (.detail | contains("\\t\\n\\value\\")))) and
    (.violations | any(.code == "meta_malformed_line"))
  ' >/dev/null || fail "expected uncorrupted json violations for eq_home: $out"

  # Symlinked state files must be refused.
  printf '99999\n' > "$TMP_ROOT/external-lock"
  rm "$home/state/.lock"
  ln -s "$TMP_ROOT/external-lock" "$home/state/.lock"
  rm "$home/state/task-1.status"
  ln -s "$TMP_ROOT/external-lock" "$home/state/task-1.status"
  rc=0
  out=$(bash "$VERIFY" --home "$home" --json) || rc=$?
  expect_code 1 "$rc" "symlinked state files must exit 1"
  printf '%s\n' "$out" | jq -e '
    (.violations | map(select(.code == "symlink_refusal")) | length) == 2
  ' >/dev/null || fail "expected 2 symlink_refusal violations: $out"

  pass "${FUNCNAME[0]}"
}

test_lock_and_handle_invariants() {
  local home="$TMP_ROOT/lock-bad" out rc=0
  make_clean_home "$home"

  # Invalid lock PID + malformed sidecar + broken captain-handle.
  printf 'not-a-pid\n' > "$home/state/.lock"
  printf 'sess-1\nnot-key-value\nanchor_pid=badpid\n' > "$home/state/.lock-session"
  printf 'backend=orca\nat=not-digits\n' > "$home/state/captain-handle"

  out=$(bash "$VERIFY" --home "$home" --json) || rc=$?
  expect_code 1 "$rc" "bad lock and handle must exit 1"
  printf '%s\n' "$out" | jq -e '
    (.violations | any(.code == "lock_invalid_pid")) and
    (.violations | any(.code == "lock_session_malformed")) and
    (.violations | any(.code == "lock_session_invalid_pid")) and
    (.violations | any(.code == "captain_handle_malformed"))
  ' >/dev/null || fail "missing expected lock/handle violations: $out"

  # Orphan .lock-session without .lock.
  rm "$home/state/.lock"
  printf 'sess-1\nanchor_pid=42\n' > "$home/state/.lock-session"
  printf 'backend=orca\ntarget=term_1\nat=1700000000\n' > "$home/state/captain-handle"
  rc=0
  out=$(bash "$VERIFY" --home "$home" --json) || rc=$?
  expect_code 1 "$rc" "orphan lock sidecar must exit 1"
  printf '%s\n' "$out" | jq -e '.violations | any(.code == "lock_orphan_sidecar")' >/dev/null \
    || fail "expected lock_orphan_sidecar: $out"

  pass "${FUNCNAME[0]}"
}

test_order_exclusivity_and_hygiene() {
  local home="$TMP_ROOT/orders-bad" out rc=0
  make_clean_home "$home"

  # Duplicate order across pending/ and acked/.
  cp "$home/data/orders/pending/1700000000-aaaaaaaa.order" \
     "$home/data/orders/acked/1700000000-aaaaaaaa.order"
  # Premature outcome in pending/.
  printf 'too early\n' > "$home/data/orders/pending/1700000000-aaaaaaaa.outcome"
  # Orphan outcome in done/.
  printf 'orphan\n' > "$home/data/orders/done/1700000099-cccccccc.outcome"
  # Missing outcome in parked/ + invalid kind.
  printf 'id=1700000002-dddddddd\nkind=bogus\n--\nbody\n' \
    > "$home/data/orders/parked/1700000002-dddddddd.order"
  # Malformed order event log row.
  printf '2023-11-14T22:13:20Z\tnot-epoch\t1700000000-aaaaaaaa\tbogus\taaaaaaaa\tx\n' \
    >> "$home/data/orders/log.tsv"

  out=$(bash "$VERIFY" --home "$home" --json) || rc=$?
  expect_code 1 "$rc" "broken orders must exit 1"
  printf '%s\n' "$out" | jq -e '
    (.violations | any(.code == "order_duplicate_state")) and
    (.violations | any(.code == "order_premature_outcome")) and
    (.violations | any(.code == "order_orphan_outcome")) and
    (.violations | any(.code == "order_missing_outcome")) and
    (.violations | any(.code == "order_invalid_kind")) and
    (.violations | any(.code == "order_log_malformed"))
  ' >/dev/null || fail "missing expected order violations: $out"

  pass "${FUNCNAME[0]}"
}

test_dispatch_log_and_meta_hygiene() {
  local home="$TMP_ROOT/dispatch-meta-bad" out rc=0
  make_clean_home "$home"

  # Duplicate received + dispatched before received + backward epoch.
  {
    printf '2023-11-14T22:13:25Z\t1700000005\treceived\tgoal-1\tsummary=dup\n'
    printf '2023-11-14T22:13:30Z\t1700000010\tdispatched\tgoal-orphan\ttask=task-x\n'
    printf '2023-11-14T22:13:10Z\t1699999990\tblocked\tgoal-1\treason=timewarp\n'
  } >> "$home/state/dispatch-log.tsv"

  # Conflicting duplicate key in task-1.meta.
  printf 'pr=https://github.com/example/repo/pull/2\n' >> "$home/state/task-1.meta"
  # Identical duplicate key in task-2.meta should NOT conflict.
  printf 'kind=scout\nmode=direct-PR\nmode=direct-PR\n' > "$home/state/task-2.meta"
  # Invalid kind and malformed line in task-3.meta.
  printf 'kind=wizard\nnot_a_kv_line\n' > "$home/state/task-3.meta"

  out=$(bash "$VERIFY" --home "$home" --json) || rc=$?
  expect_code 1 "$rc" "broken dispatch-log and meta must exit 1"
  printf '%s\n' "$out" | jq -e '
    (.violations | any(.code == "dispatch_log_duplicate_received")) and
    (.violations | any(.code == "dispatch_log_missing_received")) and
    (.violations | any(.code == "dispatch_log_epoch_before_received")) and
    (.violations | any(.code == "meta_duplicate_key_conflict" and (.path | endswith("task-1.meta")))) and
    (.violations | any(.path | endswith("task-2.meta")) | not) and
    (.violations | any(.code == "meta_invalid_kind")) and
    (.violations | any(.code == "meta_malformed_line"))
  ' >/dev/null || fail "missing expected dispatch/meta violations: $out"

  pass "${FUNCNAME[0]}"
}

test_wake_disjointness_and_merge_gate_config() {
  local home="$TMP_ROOT/wake-cfg-bad" out rc=0
  make_clean_home "$home"

  # Put sequence 2 back into .wake-queue (already acked in wake-ledger.tsv) and duplicate seq 3.
  printf '1700000101\t2\tcheck\torder-1\tcheck: overlap\n' >> "$home/state/.wake-queue"
  printf '1700000102\t3\tsignal\ttask-1\tdup seq\n' >> "$home/state/.wake-queue"
  # Counter behind active queue and ledger.
  printf '1\n' > "$home/state/.wake-queue.seq"
  # Invalid merge-gate config where yellow_max_lines > green_max_lines.
  jq '.green_max_lines = 40 | .yellow_max_lines = 80' "$home/config/merge-gate.json" > "$home/config/merge-gate.json.tmp"
  mv "$home/config/merge-gate.json.tmp" "$home/config/merge-gate.json"

  out=$(bash "$VERIFY" --home "$home" --json) || rc=$?
  expect_code 1 "$rc" "wake overlap and bad merge-gate config must exit 1"
  printf '%s\n' "$out" | jq -e '
    (.violations | any(.code == "wake_queue_ledger_overlap")) and
    (.violations | any(.code == "wake_queue_duplicate_seq")) and
    (.violations | any(.code == "wake_seq_behind_queue")) and
    (.violations | any(.code == "wake_seq_behind_ledger")) and
    (.violations | any(.code == "merge_gate_config_invalid"))
  ' >/dev/null || fail "missing expected wake/config violations: $out"

  pass "${FUNCNAME[0]}"
}

test_replay_prototype_determinism_and_sanitization() {
  if ! command -v python3 >/dev/null 2>&1; then
    printf 'skip: python3 not found\n'
    pass "${FUNCNAME[0]} (skipped: python3 absent)"
    return 0
  fi

  local trace="$TMP_ROOT/session.jsonl" bad_secret="$TMP_ROOT/secret.jsonl" bad_path="$TMP_ROOT/hostpath.jsonl"
  local bad_clock="$TMP_ROOT/badclock.jsonl" out rc=0

  # Compile in-memory with -B so no __pycache__ is created under $ROOT.
  python3 -B -c '
import pathlib, sys
src = pathlib.Path(sys.argv[1])
compile(src.read_text(encoding="utf-8"), str(src), "exec")
' "$REPLAY" || fail "in-memory compile failed for $REPLAY"

  cat > "$trace" <<'JSONL'
{"event":"header","schema":"fm-session-replay.v1","name":"t6-end-to-end","initial_epoch":1700000000}
{"event":"order_send","kind":"hold","from":"scheduler","body":"Hold production deploys until morning","alias":"hold1","expect_exit":0,"expect_stdout_contains":["nudge=none"]}
{"event":"order_send","kind":"order","from":"scheduler","body":"Run nightly invariant sweep","alias":"ord1","expect_exit":0,"expect_stdout_contains":["nudge=none"]}
{"event":"order_verify","target":"ord1","expect_exit":3,"expect_stdout_contains":["pending"]}
{"event":"order_pickup","expect_exit":0,"expect_stdout_contains":["Holds in force","Run nightly invariant sweep"]}
{"event":"dispatch_received","goal":"sweep-1","project":"demo","summary":"Run invariant sweep","expect_exit":0}
{"event":"tick","epoch":1700001000}
{"event":"dispatch_overdue","expect_exit":3,"expect_stdout_contains":["OVERDUE sweep-1"]}
{"event":"wake_enqueue","wake_kind":"signal","key":"task-1","payload":"done: sweep complete","expect_exit":0}
{"event":"wake_drain","expect_exit":0,"expect_stderr_contains":["WAKE_ACK_REQUIRED"]}
{"event":"wake_ack","seq":"last","generation":"last","expect_exit":0}
{"event":"order_ack","target":"ord1","expect_exit":0,"expect_stdout_contains":["acked"]}
{"event":"order_verify","target":"ord1","expect_exit":0,"expect_stdout_contains":["acked"]}
{"event":"order_finish","target":"ord1","outcome_state":"done","outcome":"all invariants green","expect_exit":0}
{"event":"dispatch_dispatched","goal":"sweep-1","task":"task-1","expect_exit":0}
{"event":"state_verify","expect_exit":0,"expect_stdout_contains":["\"ok\":true"]}
JSONL

  # Pollute ambient harness variables to prove the replay harness scrubs them.
  out=$(CLAUDE_CODE_SESSION_ID=ambient-leak TMUX=/tmp/ambient,1,0 ORCA_TERMINAL_HANDLE=term_leak \
    python3 -B "$REPLAY" --trace "$trace" --repo-root "$ROOT" --verify-determinism --json) \
    || fail "replay determinism run failed: $out"

  printf '%s\n' "$out" | jq -e '
    .schema == "fm-session-replay.v1" and
    .trace == "t6-end-to-end" and
    .step_count == 15 and
    .determinism_verified == true and
    .final_state_verify.ok == true and
    .final_state_verify.violation_count == 0 and
    (.transcript_sha256 | test("^[0-9a-f]{64}$"))
  ' >/dev/null || fail "unexpected replay JSON verdict: $out"

  # Negative control 1: secret-like token in trace is refused before execution.
  printf '{"event":"order_send","kind":"order","from":"x","body":"use ghp_1234567890abcdef1234567890abcdef"}\n' > "$bad_secret"
  rc=0
  out=$(python3 -B "$REPLAY" --trace "$bad_secret" --repo-root "$ROOT" 2>&1) || rc=$?
  expect_code 1 "$rc" "secret-like trace must be refused"
  printf '%s\n' "$out" | grep -q 'refused unsanitized secret-like content' \
    || fail "unexpected secret refusal message: $out"

  # Negative control 2: private host home path in trace is refused.
  printf '{"event":"order_send","kind":"order","from":"x","body":"read /Users/alice/private/key"}\n' > "$bad_path"
  rc=0
  out=$(python3 -B "$REPLAY" --trace "$bad_path" --repo-root "$ROOT" 2>&1) || rc=$?
  expect_code 1 "$rc" "host-path trace must be refused"
  printf '%s\n' "$out" | grep -q 'refused host-specific home path' \
    || fail "unexpected host-path refusal message: $out"

  # Negative control 2b: valid JSON-escaped Windows path and slash/unicode escapes are refused.
  printf '{"event":"order_send","kind":"order","from":"x","body":"read C:\\\\Users\\\\alice\\\\secret"}\n' > "$bad_path"
  rc=0
  out=$(python3 -B "$REPLAY" --trace "$bad_path" --repo-root "$ROOT" 2>&1) || rc=$?
  expect_code 1 "$rc" "JSON-escaped Windows host path must be refused"
  printf '%s\n' "$out" | grep -q 'refused host-specific home path' \
    || fail "unexpected Windows host-path refusal: $out"

  printf '{"event":"order_send","kind":"order","from":"x","body":"use ghp\\u005f1234567890abcdef1234567890abcdef"}\n' > "$bad_secret"
  rc=0
  out=$(python3 -B "$REPLAY" --trace "$bad_secret" --repo-root "$ROOT" 2>&1) || rc=$?
  expect_code 1 "$rc" "unicode-escaped secret must be refused"
  printf '%s\n' "$out" | grep -q 'refused unsanitized secret-like content' \
    || fail "unexpected unicode secret refusal: $out"

  printf '{"event":"order_send","kind":"order","from":"x","body":"read \\/Users\\/alice\\/private\\/key"}\n' > "$bad_path"
  rc=0
  out=$(python3 -B "$REPLAY" --trace "$bad_path" --repo-root "$ROOT" 2>&1) || rc=$?
  expect_code 1 "$rc" "slash-escaped Unix host path must be refused"
  printf '%s\n' "$out" | grep -q 'refused host-specific home path' \
    || fail "unexpected slash-escaped path refusal: $out"

  # Negative control 2c: body "-" must not read inherited caller stdin.
  local stdin_trace="$TMP_ROOT/stdin-dash.jsonl"
  printf '{"event":"order_send","kind":"order","from":"replay","body":"-","expect_exit":2}\n' > "$stdin_trace"
  out=$(printf 'LEAKED_CALLER_STDIN\n' | python3 -B "$REPLAY" --trace "$stdin_trace" --repo-root "$ROOT" --json) \
    || fail "body '-' with closed stdin should fail cleanly inside fm-order (exit 2): $out"
  printf '%s\n' "$out" | grep -q 'LEAKED_CALLER_STDIN' \
    && fail "replay leaked caller stdin into transcript"

  # Negative control 3: backward clock tick is refused.
  printf '{"event":"header","schema":"fm-session-replay.v1","initial_epoch":1700000100}\n{"event":"tick","epoch":1700000050}\n' > "$bad_clock"
  rc=0
  out=$(python3 -B "$REPLAY" --trace "$bad_clock" --repo-root "$ROOT" 2>&1) || rc=$?
  expect_code 1 "$rc" "backward tick must be refused"

  pass "${FUNCNAME[0]}"
}

fm_test_run \
  test_clean_home_and_readonly_guarantee \
  test_symlink_and_missing_home_refusal \
  test_lock_and_handle_invariants \
  test_order_exclusivity_and_hygiene \
  test_dispatch_log_and_meta_hygiene \
  test_wake_disjointness_and_merge_gate_config \
  test_replay_prototype_determinism_and_sanitization
