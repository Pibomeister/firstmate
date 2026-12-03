#!/usr/bin/env bash
# tests/fm-cpu-helper.test.sh - behavioral contract tests for bin/fm-cpu-helper.py
# and the CPU optimization fast paths across session-lock, PR read, and composer
# libraries.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-cpu-helper)
HELPER="$ROOT/bin/fm-cpu-helper.py"

test_python_syntax() {
  python3 -m py_compile "$HELPER" "$ROOT/bin/fm-nm-snapshot.py" \
    || fail "python syntax compilation failed"
  pass "python helpers compile cleanly"
}

test_git_batch_refs_packed_worktree_detached() {
  local repo="$TMP_ROOT/repo" wt="$TMP_ROOT/wt" out="$TMP_ROOT/git-batch.tsv"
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
  git -C "$repo" worktree add -q "$wt" fm/packed-branch

  # Verify git-batch on detached HEAD main repo + packed linked worktree.
  python3 "$HELPER" git-batch "$out" "$repo" "$wt" \
    || fail "git-batch exited non-zero"

  local got_repo got_wt
  got_repo=$(awk -F '\t' -v p="$repo" '$1 == p { print $2 "|" $3 }' "$out")
  got_wt=$(awk -F '\t' -v p="$wt" '$1 == p { print $2 "|" $3 }' "$out")
  [ "$got_repo" = "|$sha_main" ] \
    || fail "detached repo git-batch mismatch: got '$got_repo', want '|$sha_main'"
  [ "$got_wt" = "fm/packed-branch|$sha_wt" ] \
    || fail "packed linked worktree git-batch mismatch: got '$got_wt', want 'fm/packed-branch|$sha_wt'"

  # Verify read_worktree_git prefers no-mistakes remote over origin for push ref.
  local push_pair
  push_pair=$(python3 - "$HELPER" "$wt" <<'PY'
import importlib.util, sys
spec = importlib.util.spec_from_file_location("h", sys.argv[1])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
info = mod.read_worktree_git(sys.argv[2], "fm/packed-branch", {}, with_push=True)
print(f"{info['push_ref']}|{info['push_sha']}|{info['branch_rc']}")
PY
  ) || fail "read_worktree_git failed"
  [ "$push_pair" = "no-mistakes/fm/packed-branch|$sha_wt|0" ] \
    || fail "push ref precedence mismatch: got '$push_pair'"

  pass "git-batch and read_worktree_git handle loose, packed, detached, and linked worktree refs"
}

test_backlog_parse_parity_and_holds() {
  local bl="$TMP_ROOT/backlog.md" cfg="$TMP_ROOT/prep.json" out_bl="$TMP_ROOT/bl.json"
  local b64_reason
  # "Needs captain sign-off — café" encoded as UTF-8 base64
  b64_reason=$(python3 -c 'import base64; print(base64.b64encode("Needs captain sign-off — café".encode("utf-8")).decode("ascii"))')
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
  python3 "$HELPER" snapshot-prep "$cfg" || fail "snapshot-prep failed"

  python3 - "$out_bl" <<'PY' || fail "backlog assertions failed"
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
  local safe_out="$TMP_ROOT/safe-out.json"
  mkdir -p "$ddir" "$real_sub"
  printf '# report\n' > "$real_sub/report.md"
  ln -s "$real_sub" "$ddir/linked-scout"
  printf 'keep-me\n' > "$link_target"
  ln -s "$link_target" "$link_out"

  # 1. _atomic_write_private must write 0600 and refuse symlink destinations.
  python3 - "$HELPER" "$safe_out" "$link_out" <<'PY' || fail "atomic write security check failed"
import importlib.util, os, stat, sys
spec = importlib.util.spec_from_file_location("h", sys.argv[1])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)

mod._atomic_write_private(sys.argv[2], '{"ok":true}\n')
mode = stat.S_IMODE(os.stat(sys.argv[2]).st_mode)
assert mode == 0o600, f"expected 0600, got {oct(mode)}"

refused = False
try:
    mod._atomic_write_private(sys.argv[3], '{"pwn":true}\n')
except OSError:
    refused = True
assert refused, "symlink target was not refused"
PY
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
  python3 "$HELPER" assemble-final "$cfg" > "$out_snap" || fail "assemble-final failed"
  python3 - "$out_snap" <<'PY' || fail "symlinked data_dir leaked into scout_reports"
import json, sys
snap = json.load(open(sys.argv[1], encoding="utf-8"))
assert snap["scout_reports"] == [], f"expected empty scout_reports, got {snap['scout_reports']}"
PY
  pass "private 0600 atomic writes refuse symlinks and scout_reports ignores symlinked dirs"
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

  # Source library with real PATH first (priming cache), then prepend fake_bin.
  local out orig_path=$PATH
  out=$(
    # shellcheck source=bin/fm-session-lock-lib.sh
    . "$ROOT/bin/fm-session-lock-lib.sh"
    _fm_ps_use_proc >/dev/null 2>&1 || true
    # shellcheck disable=SC2030
    PATH="$fake_bin:$orig_path"
    printf '%s|%s\n' "$(fm_ps_comm "$$")" "$(fm_ps_ppid "$$")"
  ) || fail "fm-session-lock-lib fake-ps check failed"
  [ "$out" = "fake-comm-sentinel|99999" ] \
    || fail "fake ps earlier in PATH did not bypass /proc cache: got '$out'"
  pass "fm-session-lock-lib /proc cache invalidates on PATH change and respects fake ps"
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

  python3 - "$HELPER" "$cases_file" "$py_out" <<'PY' || fail "python ghost strip failed"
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
    test_composer_unicode_and_ghost_strip_parity
fi
