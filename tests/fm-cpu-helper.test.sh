#!/usr/bin/env bash
# tests/fm-cpu-helper.test.sh - behavioral contract tests for bin/fm-cpu-helper.py
# and the CPU optimization fast paths across session-lock, PR read, nm-run,
# and composer libraries.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-cpu-helper)
HELPER="$ROOT/bin/fm-cpu-helper.py"

test_python_syntax() {
  python3 -B - "$HELPER" "$ROOT/bin/fm-nm-snapshot.py" <<'PY' \
    || fail "python syntax validation failed"
import ast, sys
for p in sys.argv[1:]:
    ast.parse(open(p, "r", encoding="utf-8").read(), filename=p)
PY
  pass "python helpers parse cleanly without mutating the repo tree"
}

test_git_batch_refs_packed_worktree_detached() {
  local repo="$TMP_ROOT/repo" linked_wt="$TMP_ROOT/wt" out="$TMP_ROOT/git-batch.tsv"
  mkdir -p "$repo"
  git -C "$repo" init -q -b main
  git -C "$repo" config user.email test@example.com
  git -C "$repo" config user.name Test
  printf 'hello\n' > "$repo/a.txt"
  git -C "$repo" add a.txt
  git -C "$repo" commit -q -m "init"
  local sha_main sha_wt
  sha_main=$(git -C "$repo" rev-parse HEAD)

  # Create a second branch, pack all refs, and attach a linked worktree.
  git -C "$repo" checkout -q -b fm/packed-branch
  printf 'two\n' > "$repo/b.txt"
  git -C "$repo" add b.txt
  git -C "$repo" commit -q -m "second"
  sha_wt=$(git -C "$repo" rev-parse HEAD)
  git -C "$repo" tag -a v1 -m "annotated tag"
  git -C "$repo" update-ref refs/remotes/origin/fm/packed-branch "$sha_main"
  git -C "$repo" update-ref refs/remotes/no-mistakes/fm/packed-branch "$sha_wt"
  git -C "$repo" pack-refs --all --prune
  git -C "$repo" checkout -q --detach "$sha_main"
  git -C "$repo" worktree add -q "$linked_wt" fm/packed-branch

  # Verify git-batch CLI on detached HEAD main repo + packed linked worktree.
  python3 -B "$HELPER" git-batch "$out" "$repo" "$linked_wt" \
    || fail "git-batch exited non-zero"

  local got_repo got_wt
  got_repo=$(awk -F '\t' -v p="$repo" '$1 == p { print $2 "|" $3 }' "$out")
  got_wt=$(awk -F '\t' -v p="$linked_wt" '$1 == p { print $2 "|" $3 }' "$out")
  [ "$got_repo" = "|$sha_main" ] \
    || fail "detached repo git-batch mismatch: got '$got_repo', want '|$sha_main'"
  [ "$got_wt" = "fm/packed-branch|$sha_wt" ] \
    || fail "packed linked worktree git-batch mismatch: got '$got_wt', want 'fm/packed-branch|$sha_wt'"

  # Verify fm_nm_worktree_git_preloaded_into preserves empty branch on detached HEAD
  # (consecutive tabs must not collapse head_sha into branch).
  local preload_check
  preload_check=$(
    # shellcheck source=bin/fm-nm-run-lib.sh
    . "$ROOT/bin/fm-nm-run-lib.sh"
    FM_GIT_PRELOAD_FILE="$out"
    b1=unset h1=unset b2=unset h2=unset
    fm_nm_worktree_git_preloaded_into "$repo" b1 h1 || exit 1
    fm_nm_worktree_git_preloaded_into "$linked_wt" b2 h2 || exit 2
    printf '%s|%s|%s|%s\n' "$b1" "$h1" "$b2" "$h2"
  ) || fail "fm_nm_worktree_git_preloaded_into failed"
  [ "$preload_check" = "|$sha_main|fm/packed-branch|$sha_wt" ] \
    || fail "preloaded detached-HEAD tab parsing mismatch: got '$preload_check'"

  # Verify heartbeat-batch CLI prefers no-mistakes remote over origin for push ref.
  local snap="$TMP_ROOT/hb-snap.json" hb_cfg="$TMP_ROOT/hb-cfg.json" hb_out="$TMP_ROOT/hb-batch"
  cat > "$snap" <<EOF
{"schema":"fm-fleet-snapshot.v1","generated":"2026-12-03T12:00:00Z","tasks":[{"id":"t1","branch":"fm/packed-branch","backend":"tmux","harness":"claude","kind":"ship","paths":{"worktree":{"path":"$linked_wt"}},"endpoint":{"exists":false},"current_state":{"state":"working","source":"status-log","detail":"ok"}}]}
EOF
  cat > "$hb_cfg" <<EOF
{"claude_dir":"$TMP_ROOT/no-claude","state":"$TMP_ROOT","read_timeout":3,"deadline_secs":30,"primary_session_id":"","snapshot_ok":true,"snapshot_file":"$snap"}
EOF
  python3 -B "$HELPER" heartbeat-batch "$hb_cfg" "$hb_out" \
    || fail "heartbeat-batch failed"
  python3 -B - "$hb_out/tasks.tsv" "$sha_wt" <<'PY' || fail "heartbeat-batch push ref check failed"
import sys
line = open(sys.argv[1], "r", encoding="utf-8").readline().rstrip("\n")
fields = line.split("\x1f")
# fields[23..27] = git_br, git_br_rc, git_sha, push_ref, push_sha
assert fields[23] == "fm/packed-branch", fields[23:28]
assert fields[24] == "0", fields[23:28]
assert fields[25] == sys.argv[2], fields[23:28]
assert fields[26] == "no-mistakes/fm/packed-branch", fields[23:28]
assert fields[27] == sys.argv[2], fields[23:28]
PY

  pass "git-batch, heartbeat-batch, and preloaded lookup handle loose, packed, detached, and linked worktree refs"
}

test_backlog_parse_parity_and_holds() {
  local bl="$TMP_ROOT/backlog.md" cfg="$TMP_ROOT/prep.json" out_bl="$TMP_ROOT/bl.json"
  local b64_reason
  # Encode a UTF-8 hold reason (contains em dash and accented character) as base64.
  b64_reason=$(python3 -B -c 'import base64; print(base64.b64encode("Needs captain sign-off — café".encode("utf-8")).decode("ascii"))')
  cat > "$bl" <<EOF
# Backlog

## In flight

- [ ] live-hold - SHIP live captain hold (since 2026-12-01) (hold: fm-hold-v1:${b64_reason}) (hold-kind: captain)
  Captain hold set: 2026-12-02T00:00:00Z
  waiting on review
- [ ] dated-hold - SCOUT future hold (since 2026-11-01) (hold: defer until release) (hold-kind: captain) (hold-until: 2026-12-20)
- [ ] aged-hold - SHIP old unstamped hold (since 2026-11-01) (hold: old unstamped hold) (hold-kind: captain)
- [ ] blocked-hold - SHIP blocked hold blocked-by: open-dep (since 2026-12-01) (hold: fm-hold-v1:!!!not-base64!!!) (hold-kind: captain)
- [ ] open-dep - SHIP open dependency (since 2026-12-01)
  local main
- free-form unstructured line

## Queued

- [ ] queued-scout - SCOUT queued task (since 2026-12-02)

## Done

- [x] finished-dep - SHIP completed dependency (since 2026-11-10) (done 2026-11-12)
EOF
  cat > "$cfg" <<EOF
{"backlog_path":"$bl","today":"2026-12-03","now":"2026-12-03T12:00:00Z","age_days":14,"out_backlog":"$out_bl"}
EOF
  python3 -B "$HELPER" snapshot-prep "$cfg" || fail "snapshot-prep failed"

  python3 -B - "$out_bl" <<'PY' || fail "backlog assertions failed"
import json, sys
data = json.load(open(sys.argv[1], encoding="utf-8"))
assert data["present"] is True
recs = {r["id"]: r for r in data["records"] if r["structured"]}
unstruct = [r for r in data["records"] if not r["structured"]]
assert len(unstruct) == 1 and unstruct[0]["raw"] == "- free-form unstructured line"

assert recs["live-hold"]["hold_bucket"] == "live"
assert recs["live-hold"]["captain_actionable"] is True
assert recs["live-hold"]["hold_reason"] == "Needs captain sign-off — café"
assert recs["live-hold"]["current_role"] == "held"

assert recs["dated-hold"]["kind"] == "scout"
assert recs["dated-hold"]["hold_bucket"] == "dated"
assert recs["dated-hold"]["captain_actionable"] is False

assert recs["aged-hold"]["hold_bucket"] == "aged"
assert recs["aged-hold"]["captain_actionable"] is False

assert recs["blocked-hold"]["hold_bucket"] == "blocked"
assert recs["blocked-hold"]["unresolved_blocker_ids"] == ["open-dep"]
assert recs["blocked-hold"]["hold_reason"] == "fm-hold-v1:!!!not-base64!!!"

assert recs["open-dep"]["local_note"] == "local main"
assert recs["open-dep"]["requires_child_metadata"] is True
assert recs["queued-scout"]["kind"] == "scout"
assert recs["finished-dep"]["state"] == "done"
PY
  pass "snapshot-prep backlog parser matches hold buckets, UTF-8 decode, malformed fallback, and local_note"
}

test_atomic_private_write_and_symlink_refusal() {
  local ddir="$TMP_ROOT/data-dir" real_sub="$TMP_ROOT/real-sub"
  local link_target="$TMP_ROOT/symlink-target.json" link_out="$TMP_ROOT/symlink-out.json"
  local safe_out="$TMP_ROOT/safe-ledger.json" primary_file="$TMP_ROOT/primary.json"
  local pub_cfg="$TMP_ROOT/pub-cfg.json" pub_link_cfg="$TMP_ROOT/pub-link-cfg.json"
  mkdir -p "$ddir" "$real_sub"
  printf '# report\n' > "$real_sub/report.md"
  ln -s "$real_sub" "$ddir/linked-scout"
  printf 'keep-me\n' > "$link_target"
  ln -s "$link_target" "$link_out"
  printf '{"composer_state":"unknown"}\n' > "$primary_file"

  # 1. heartbeat-publish CLI writes mode 0600 and refuses symlink destinations.
  cat > "$pub_cfg" <<EOF
{"generated":"2026-12-03T12:00:00Z","generated_epoch":1796299200,"fm_home":"$TMP_ROOT","stale_after_secs":null,"throttled":false,"snapshot_ok":false,"snapshot_file":"","snapshot_failure":"none","primary_file":"$primary_file","rows_file":"","ready_pr_file":"","weekly_raw_file":"","stopped":false,"failures_file":"","ledger_path":"$safe_out"}
EOF
  python3 -B "$HELPER" heartbeat-publish "$pub_cfg" || fail "heartbeat-publish failed on regular path"
  python3 -B - "$safe_out" <<'PY' || fail "heartbeat-publish mode check failed"
import json, os, stat, sys
mode = stat.S_IMODE(os.stat(sys.argv[1]).st_mode)
assert mode == 0o600, f"expected 0600, got {oct(mode)}"
data = json.load(open(sys.argv[1], encoding="utf-8"))
assert data["schema"] == "fm-heartbeat.v1"
PY

  cat > "$pub_link_cfg" <<EOF
{"generated":"2026-12-03T12:00:00Z","generated_epoch":1796299200,"fm_home":"$TMP_ROOT","stale_after_secs":null,"throttled":false,"snapshot_ok":false,"snapshot_file":"","snapshot_failure":"none","primary_file":"$primary_file","rows_file":"","ready_pr_file":"","weekly_raw_file":"","stopped":false,"failures_file":"","ledger_path":"$link_out"}
EOF
  if python3 -B "$HELPER" heartbeat-publish "$pub_link_cfg" 2>/dev/null; then
    fail "heartbeat-publish did not refuse symlink ledger destination"
  fi
  [ "$(cat "$link_target")" = "keep-me" ] || fail "symlink target content was modified"

  # 2. scout_reports in assemble-final must ignore symlinked directories under data_dir.
  local cfg="$TMP_ROOT/final-cfg.json" bl="$TMP_ROOT/bl-empty.json" tasks="$TMP_ROOT/tasks-empty.json"
  local contrib="$TMP_ROOT/contrib-empty.json" out_snap="$TMP_ROOT/snap.json"
  printf '{"path":"%s","present":false,"records":[]}\n' "$TMP_ROOT/no-bl" > "$bl"
  printf '[]\n' > "$tasks"
  printf '{"records":[],"summary":{"total":0,"by_kind":{},"by_state":{},"by_repo":{}}}\n' > "$contrib"
  cat > "$cfg" <<EOF
{
  "generated":"2026-12-03T12:00:00Z",
  "fm_home":"$TMP_ROOT",
  "session_backend":"unknown",
  "session_target":"unknown",
  "fm_root":"$TMP_ROOT",
  "config":"$TMP_ROOT",
  "data":"$ddir",
  "state":"$TMP_ROOT",
  "projects":"$TMP_ROOT",
  "backlog_file":"$bl",
  "tasks_file":"$tasks",
  "contributions_file":"$contrib"
}
EOF
  python3 -B "$HELPER" assemble-final "$cfg" > "$out_snap" || fail "assemble-final failed"
  python3 -B - "$out_snap" <<'PY' || fail "symlinked data_dir leaked into scout_reports"
import json, sys
snap = json.load(open(sys.argv[1], encoding="utf-8"))
assert snap["scout_reports"] == [], f"expected empty scout_reports, got {snap['scout_reports']}"
PY
  pass "private 0600 atomic publish refuses symlinks and scout_reports ignores symlinked dirs"
}

test_session_lock_proc_fake_ps_guard() {
  local fake_bin="$TMP_ROOT/fake-ps-bin"
  mkdir -p "$fake_bin"
  cat > "$fake_bin/ps" <<'SH'
#!/usr/bin/env bash
case "$*" in
  *"-o comm="*) printf 'fake-comm-sentinel\n' ;;
  *"-o ppid="*) printf '99999\n' ;;
  *) printf 'fake-args-sentinel\n' ;;
esac
SH
  chmod +x "$fake_bin/ps"

  # Call public fm_ps_comm with real PATH first (priming cache), verify vanished
  # PID does not abort under set -u, then prepend fake_bin.
  local out orig_path=$PATH
  out=$(
    set -u
    # shellcheck source=bin/fm-session-lock-lib.sh
    . "$ROOT/bin/fm-session-lock-lib.sh"
    fm_ps_comm "$$" >/dev/null 2>&1 || true
    fm_ps_comm "99999999" >/dev/null 2>&1 || true
    fm_ps_args "99999999" >/dev/null 2>&1 || true
    # shellcheck disable=SC2030
    PATH="$fake_bin:$orig_path"
    printf '%s|%s\n' "$(fm_ps_comm "$$")" "$(fm_ps_ppid "$$")"
  ) || fail "fm-session-lock-lib fake-ps check failed"
  [ "$out" = "fake-comm-sentinel|99999" ] \
    || fail "fake ps earlier in PATH did not bypass /proc cache: got '$out'"
  pass "fm-session-lock-lib /proc cache invalidates on PATH change, respects fake ps, and survives set -u missing pid"
}

test_pr_lib_gh_auth_short_circuit() {
  local bin4="$TMP_ROOT/gh-exit4" bin1="$TMP_ROOT/gh-exit1" log="$TMP_ROOT/gh-axi.log"
  mkdir -p "$bin4" "$bin1"
  cat > "$bin4/gh" <<'SH'
#!/usr/bin/env bash
printf 'HTTP 401: Bad credentials\n' >&2
exit 4
SH
  cat > "$bin4/gh-axi" <<SH
#!/usr/bin/env bash
printf 'called\n' >> "$log"
exit 1
SH
  cat > "$bin1/gh" <<'SH'
#!/usr/bin/env bash
exit 1
SH
  cat > "$bin1/gh-axi" <<SH
#!/usr/bin/env bash
printf 'called\n' >> "$log"
printf 'state: OPEN\n'
exit 0
SH
  chmod +x "$bin4/gh" "$bin4/gh-axi" "$bin1/gh" "$bin1/gh-axi"

  # Case A: GH_BIN unset + gh exit 4 -> must short-circuit and NOT invoke gh-axi.
  # shellcheck disable=SC2031
  local orig_path=$PATH
  : > "$log"
  (
    # shellcheck disable=SC2030,SC2031
    PATH="$bin4:$orig_path"
    unset GH_BIN
    # shellcheck source=bin/fm-pr-lib.sh
    . "$ROOT/bin/fm-pr-lib.sh"
    fm_pr_github_read_record "github.com" "o" "r" "1" >/dev/null 2>&1 || true
  )
  [ ! -s "$log" ] || fail "gh exit 4 with GH_BIN unset unexpectedly called gh-axi"

  # Case B: GH_BIN unset + gh exit 1 empty output -> must STILL fall back to gh-axi.
  : > "$log"
  (
    # shellcheck disable=SC2030,SC2031
    PATH="$bin1:$orig_path"
    unset GH_BIN
    # shellcheck source=bin/fm-pr-lib.sh
    . "$ROOT/bin/fm-pr-lib.sh"
    fm_pr_github_read_record "github.com" "o" "r" "1" >/dev/null 2>&1 || true
  )
  [ -s "$log" ] || fail "gh exit 1 empty output failed to fall back to gh-axi"

  # Case C: GH_BIN explicitly set + gh exit 4 -> must respect GH_BIN and NOT short-circuit.
  : > "$log"
  (
    # shellcheck disable=SC2030,SC2031
    PATH="$bin4:$orig_path"
    GH_BIN="$bin4/gh"
    # shellcheck source=bin/fm-pr-lib.sh
    . "$ROOT/bin/fm-pr-lib.sh"
    fm_pr_github_read_record "github.com" "o" "r" "1" >/dev/null 2>&1 || true
  )
  [ -s "$log" ] || fail "explicit GH_BIN did not bypass auth short-circuit"

  pass "fm-pr-lib gh auth short-circuit skips doomed gh-axi while preserving fallbacks and GH_BIN"
}

test_composer_unicode_and_ghost_strip_parity() {
  local cases_file="$TMP_ROOT/ghost-cases.txt" py_out="$TMP_ROOT/ghost-py.txt" awk_out="$TMP_ROOT/ghost-awk.txt"
  local esc=$'\033'
  {
    printf 'plain line with ❯ and ─ box\n'
    printf '%s[2mdim suggestion%s[0m real text\n' "$esc" "$esc"
    printf '%s[0;2mdim again%s[22m bright\n' "$esc" "$esc"
    printf '%s[38;2;80;80;80mdark truecolor%s[39m default fg\n' "$esc" "$esc"
    printf '%s[38;2;90;160;255m⟩ muse bright%s[0m\n' "$esc" "$esc"
    printf '%s[38:2::40:40:40mcolon dark%s[32m base green\n' "$esc" "$esc"
    printf '%s[38;5;240m256-color kept%s[0m\n' "$esc" "$esc"
    printf '%s[48;2;10;10;10mbg skipped%s[58;5;12mul skipped%s[0m\n' "$esc" "$esc" "$esc"
    printf '%s[38;2;20;20;20mdark%s[91mbright red ends dark\n' "$esc" "$esc"
    printf 'lone%sXesc dropped\n' "$esc"
  } > "$cases_file"

  python3 -B - "$HELPER" "$cases_file" "$py_out" <<'PY' || fail "python ghost strip failed"
import importlib.util, sys
spec = importlib.util.spec_from_file_location("h", sys.argv[1])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
text = open(sys.argv[2], "r", encoding="utf-8").read()
open(sys.argv[3], "w", encoding="utf-8").write(mod._strip_ghost_screen(text))
PY

  (
    # shellcheck source=bin/fm-composer-lib.sh
    . "$ROOT/bin/fm-composer-lib.sh"
    unset FM_COMPOSER_HARNESS FM_COMPOSER_GHOST_LUMA_MAX
    fm_composer_strip_ghost < "$cases_file" > "$awk_out"
  ) || fail "awk ghost strip failed"

  diff -u "$awk_out" "$py_out" || fail "_strip_ghost_screen diverged from fm_composer_strip_ghost"

  # Verify Unicode whitespace normalization under LC_ALL=C (NBSP, U+2000, U+3000)
  (
    # shellcheck source=bin/fm-composer-lib.sh
    . "$ROOT/bin/fm-composer-lib.sh"
    v=$'❯\302\240\342\200\200\343\200\200'
    LC_ALL=C fm_composer_normalize_trim_var v
    [ "$v" = '❯' ] || exit 1
    w='  hello─│❯  '
    LC_ALL=C fm_composer_normalize_trim_var w
    [ "$w" = 'hello─│❯' ] || exit 2
  ) || fail "fm_composer_normalize_trim_var failed on Unicode whitespace or box-drawing"

  pass "python _strip_ghost_screen matches awk fm_composer_strip_ghost and Unicode trim stays exact"
}

test_security_boundaries_refs_tsv_transcript_and_select_branch() {
  local work="$TMP_ROOT/sec-bounds"
  mkdir -p "$work"
  python3 -B - "$HELPER" "$work" <<'PY' || fail "python security boundary checks failed"
import importlib.util, os, sys
spec = importlib.util.spec_from_file_location("h", sys.argv[1])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
work = sys.argv[2]

# 1. _resolve_ref_pure rejects leading slash, .., control chars, and symlinked loose refs
gitdir = os.path.join(work, "repo", ".git")
os.makedirs(os.path.join(gitdir, "refs", "heads"), exist_ok=True)
outside = os.path.join(work, "outside-sha")
with open(outside, "w") as fh:
    fh.write("a" * 40 + "\n")
assert mod._resolve_ref_pure(gitdir, gitdir, outside, {}) is None, "absolute ref must be refused"
assert mod._resolve_ref_pure(gitdir, gitdir, "refs/heads/../../../outside-sha", {}) is None, "dotdot ref must be refused"
sym_ref = os.path.join(gitdir, "refs", "heads", "sym")
os.symlink(outside, sym_ref)
assert mod._resolve_ref_pure(gitdir, gitdir, "refs/heads/sym", {}) is None, "symlink loose ref must be refused"

# 2. _format_git_head_tsv_row skips control-char paths/branches and bad SHAs
assert mod._format_git_head_tsv_row("/tmp/a\n/victim", "main", "a" * 40) == ""
assert mod._format_git_head_tsv_row("/tmp/a\tb", "main", "a" * 40) == ""
assert mod._format_git_head_tsv_row("/tmp/ok", "main", "not-a-sha") == ""
assert mod._format_git_head_tsv_row("/tmp/ok", "main", "a" * 40) == f"/tmp/ok\tmain\t{'a'*40}\n"

# 3. _transcript_metrics skips control-char timestamps and keeps valid ISO-8601
tf = os.path.join(work, "tr.jsonl")
with open(tf, "w") as fh:
    fh.write('{"type":"assistant","timestamp":"2026-10-30T11:59:00.000Z","message":{"usage":{"input_tokens":42}}}\n')
    fh.write('{"type":"turn_ended","timestamp":"2026-10-30\\u0000bad"}\n')
    fh.write('{"type":"turn_ended","timestamp":"2026-10-30\\u001fbad"}\n')
ts, ep, tok = mod._transcript_metrics(tf)
assert ts == "2026-10-30T11:59:00.000Z" and ep.isdigit() and tok == "42", f"bad metrics: {(ts, ep, tok)!r}"
PY

  # 4. fm_nm_select_run requires matching NM_SNAPSHOT_SELECT_BRANCH
  (
    # shellcheck source=bin/fm-nm-run-lib.sh
    . "$ROOT/bin/fm-nm-run-lib.sh"
    NM_SNAPSHOT_OVERVIEW_OUT="count: 1 of 1 total
runs[1]{id,branch,status,head,pr}:
  01ABC,branch-a,running,1234567,none"
    NM_SNAPSHOT_SELECT_OUT="selected|01ABC|running|01ABC"
    NM_SNAPSHOT_SELECT_BRANCH="branch-a"
    out_a=$(fm_nm_select_run "branch-a" "$NM_SNAPSHOT_OVERVIEW_OUT" "$work")
    [ "$out_a" = "selected|01ABC|running|01ABC" ] || exit 1
    out_b=$(fm_nm_select_run "branch-b" "$NM_SNAPSHOT_OVERVIEW_OUT" "$work")
    [ "$out_b" = "absent" ] || exit 2
  ) || fail "fm_nm_select_run failed branch-binding check"

  # 5. fm_tmux_preload_target_exists resists pipe characters in window names
  (
    # shellcheck source=bin/fm-backend.sh
    . "$ROOT/bin/fm-backend.sh"
    pf="$work/tmux-panes.list"
    printf 'sess\x1f@1\x1f0\x1f%%1\x1f0\x1ffoo|%%99|0\n' > "$pf"
    fm_tmux_preload_target_exists "sess:foo|%99|0" "$pf" || exit 1
    ! fm_tmux_preload_target_exists "%99" "$pf" || exit 2
  ) || fail "fm_tmux_preload_target_exists failed pipe-injection check"

  # 6. fm_ps_* rejects non-numeric PID strings
  (
    # shellcheck source=bin/fm-session-lock-lib.sh
    . "$ROOT/bin/fm-session-lock-lib.sh"
    ! fm_ps_comm "../self" >/dev/null 2>&1 || exit 1
    ! fm_ps_ppid "../self" >/dev/null 2>&1 || exit 2
  ) || fail "fm_ps_* accepted non-numeric PID"

  pass "security boundaries hold for git refs, git-heads TSV, transcript timestamps, select branch, tmux panes, and proc PIDs"
}

test_stale_prescreen_classification() {
  local work="$TMP_ROOT/stale-prescreen" st out now_epoch old_epoch boundary_epoch young_epoch
  st="$work/state"
  out="$work/prescreen.tsv"
  mkdir -p "$st"
  now_epoch=1797336000
  old_epoch=$((now_epoch - 5 * 86400))
  boundary_epoch=$((now_epoch - 3 * 86400))
  young_epoch=$((now_epoch - 2 * 86400))

  printf 'window=fm:fm-a\nbackend=tmux\nspawn_gen=s%s.a\n' "$old_epoch" > "$st/old-dead.meta"
  printf 'backend=tmux\nspawn_gen=s%s.b\n' "$boundary_epoch" > "$st/exact-3d-no-win.meta"
  printf 'window=fm:fm-c\nbackend=tmux\nspawn_gen=s%s.c\n' "$young_epoch" > "$st/young-2d.meta"
  printf 'window=fm:fm-d\nbackend=tmux\nspawn_gen=s%s.d\npr=https://github.com/o/r/pull/1\n' "$old_epoch" > "$st/old-meta-pr.meta"
  printf 'window=fm:fm-e\nbackend=tmux\nspawn_gen=s%s.e\n' "$old_epoch" > "$st/old-done-pr.meta"
  printf 'done: PR https://github.com/o/r/pull/2 checks green\n' > "$st/old-done-pr.status"
  cp "$st/old-done-pr.meta" "$st/gitlab.meta"
  cp "$st/old-done-pr.meta" "$st/forgejo.meta"
  cp "$st/old-done-pr.meta" "$st/gerrit.meta"
  printf 'done: PR https://gitlab.example/o/r/-/merge_requests/42 checks green\n' > "$st/gitlab.status"
  printf 'done: PR https://forgejo.example/o/r/pulls/42 checks green\n' > "$st/forgejo.status"
  printf 'done: PR https://gerrit.example/c/project/+/42 published for review\n' > "$st/gerrit.status"
  printf 'backend=tmux\nspawn_gen=s%s.ga\n' "$old_epoch" > "$st/gitlab-at-colon.meta"
  printf 'done [at=10:30]: PR https://gitlab.example/o/r/-/merge_requests/42 checks green\n' > "$st/gitlab-at-colon.status"
  printf 'backend=tmux\nspawn_gen=s%s.fa\n' "$old_epoch" > "$st/forgejo-at-colon.meta"
  printf 'done [at=10:30]: PR https://forgejo.example/o/r/pulls/42 checks green\n' > "$st/forgejo-at-colon.status"
  printf 'backend=tmux\nspawn_gen=s%s.ra\n' "$old_epoch" > "$st/gerrit-at-colon.meta"
  printf 'done [at=10:30]: PR https://gerrit.example/c/project/+/42 published for review\n' > "$st/gerrit-at-colon.status"
  printf 'backend=tmux\nspawn_gen=s%s.ka\n' "$old_epoch" > "$st/done-key-at-colon.meta"
  printf 'done [at=10:30] [key=ship-1]: PR https://gitlab.example/o/r/-/merge_requests/99 ready\n' > "$st/done-key-at-colon.status"
  printf 'backend=tmux\nspawn_gen=s%s.kb\n' "$old_epoch" > "$st/done-note-key-at-colon.meta"
  printf 'done [at=10:30]: [key=ship-2] PR https://forgejo.example/o/r/pulls/99 ready\n' > "$st/done-note-key-at-colon.status"
  printf 'backend=tmux\ntmux_window_id=@42\nspawn_gen=s%s.wid\n' "$old_epoch" > "$st/tmux-wid-only.meta"
  printf 'window=fm:fm-f\nbackend=tmux\nspawn_gen=s%s.f\n' "$old_epoch" > "$st/old-working-pr-only.meta"
  printf 'working: saw https://github.com/o/r/pull/3\ndone: finished\n' > "$st/old-working-pr-only.status"
  printf 'window=fm:fm-g\nbackend=tmux\nkind=secondmate\nspawn_gen=s%s.g\n' "$old_epoch" > "$st/old-secondmate.meta"
  printf 'window=r:h\nremote_host=mac2\nspawn_gen=s%s.h\n' "$old_epoch" > "$st/old-remote.meta"
  printf 'terminal=orca-term-9\nbackend=orca\nspawn_gen=s%s.i\n' "$old_epoch" > "$st/old-orca.meta"
  printf 'terminal=term 9\nbackend=orca\nspawn_gen=s%s.ws\n' "$old_epoch" > "$st/old-orca-ws.meta"
  printf 'terminal= \nbackend=orca\nspawn_gen=s%s.wso\n' "$old_epoch" > "$st/old-orca-ws-only.meta"
  printf 'window=fm:fm-j\nbackend=tmux\nspawn_gen=nonnumeric\n' > "$st/mtime-old.meta"
  python3 -B -c 'import os,sys; t=int(sys.argv[2]); os.utime(sys.argv[1], (t,t))' "$st/mtime-old.meta" "$old_epoch"
  ln -s "$st/old-dead.meta" "$st/symlinked.meta"

  python3 -B "$HELPER" stale-prescreen "$st" "$now_epoch" 3 "$out" \
    || fail "stale-prescreen exited non-zero"

  python3 -B - "$out" <<'PY' || fail "stale-prescreen classification mismatch"
import sys
got = {}
with open(sys.argv[1], "r", encoding="utf-8") as fh:
    for line in fh:
        bucket, tid, be, tgt = line.rstrip("\n").split("\x1f")
        got[tid] = (bucket, be, tgt)

want = {
    "old-dead": ("probe", "tmux", "fm:fm-a"),
    "exact-3d-no-win": ("stale_unknown", "tmux", ""),
    "young-2d": ("keep", "", ""),
    "old-meta-pr": ("keep", "", ""),
    "old-done-pr": ("keep", "", ""),
    "gitlab": ("keep", "", ""),
    "forgejo": ("keep", "", ""),
    "gerrit": ("keep", "", ""),
    "gitlab-at-colon": ("keep", "", ""),
    "forgejo-at-colon": ("keep", "", ""),
    "gerrit-at-colon": ("keep", "", ""),
    "done-key-at-colon": ("keep", "", ""),
    "done-note-key-at-colon": ("keep", "", ""),
    "tmux-wid-only": ("probe", "tmux", "@42"),
    "old-working-pr-only": ("probe", "tmux", "fm:fm-f"),
    "old-secondmate": ("keep", "", ""),
    "old-remote": ("keep", "", ""),
    "old-orca": ("probe", "orca", "orca-term-9"),
    "old-orca-ws": ("keep", "", ""),
    "old-orca-ws-only": ("keep", "", ""),
    "mtime-old": ("probe", "tmux", "fm:fm-j"),
    "symlinked": ("keep", "", ""),
}
assert got == want, f"got={got!r}\nwant={want!r}"
PY
  pass "stale-prescreen classifies age, PR, kind, remote, backend targets, mtime fallback, and symlinks"
}

if [ -n "${FM_TEST_ONLY:-}" ]; then
  "$FM_TEST_ONLY"
else
  fm_test_run \
    test_python_syntax \
    test_git_batch_refs_packed_worktree_detached \
    test_backlog_parse_parity_and_holds \
    test_atomic_private_write_and_symlink_refusal \
    test_session_lock_proc_fake_ps_guard \
    test_pr_lib_gh_auth_short_circuit \
    test_composer_unicode_and_ghost_strip_parity \
    test_security_boundaries_refs_tsv_transcript_and_select_branch \
    test_stale_prescreen_classification
fi
