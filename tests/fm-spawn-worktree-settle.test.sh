#!/usr/bin/env bash
# Regression test for the fm-spawn.sh treehouse-get worktree-detection settle
# loop (bin/fm-spawn.sh, the `for _ in $(seq 1 60)` loop after `treehouse get`).
#
# On some tmux/WSL setups a brand-new window's pane_current_path transiently
# reports a stale, unrelated-but-real path on the very first poll, before the
# pane actually settles into the worktree treehouse get moved it to. That stale
# path still passes the loop's "differs from the project" check and
# validate_spawn_worktree's "is a real, distinct worktree" check (it IS a real
# git checkout, just the wrong one), so a naive single-read loop silently
# records the wrong worktree= in state/<id>.meta. This test simulates that
# transient-then-settled pane_current_path sequence with a fake tmux and
# asserts the recorded worktree resolves to the real, settled worktree, never
# the stale first read.
#
# The same loop has a second transient to survive: `treehouse get` reports the
# REPOSITORY's primary checkout as its own cwd while it is still preparing a
# slot. From a linked spawning home that path is not the project, so a poll
# comparing only against the project adopted it and the isolation guard then
# refused the launch. The cases below cover both the transient and the pane
# that never leaves the primary at all.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

SPAWN="$ROOT/bin/fm-spawn.sh"
TMP_ROOT=$(fm_test_tmproot fm-spawn-worktree-settle)

# make_settle_fakebin <dir> builds a fake tmux whose `#{pane_current_path}`
# query returns FM_FAKE_PANE_STALE for the first FM_FAKE_PANE_STALE_READS
# calls, then FM_FAKE_PANE_PATH forever after - reproducing a pane that
# transiently reports a stale cwd before settling into the real worktree.
make_settle_fakebin() {
  local dir=$1 fakebin
  fakebin=$(fm_fakebin "$dir")
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
set -u
window_file="${FM_FAKE_PANE_COUNTFILE:?FM_FAKE_PANE_COUNTFILE unset}.window"
case "$*" in
  *"#{pane_current_path}"*)
    countfile="${FM_FAKE_PANE_COUNTFILE:?FM_FAKE_PANE_COUNTFILE unset}"
    n=0
    [ -f "$countfile" ] && n=$(cat "$countfile")
    n=$((n + 1))
    printf '%s\n' "$n" > "$countfile"
    if [ "$n" -le "${FM_FAKE_PANE_STALE_READS:-0}" ]; then
      printf '%s\n' "${FM_FAKE_PANE_STALE:-}"
    else
      printf '%s\n' "${FM_FAKE_PANE_PATH:-}"
    fi
    exit 0
    ;;
esac
case "${1:-}" in
  display-message) printf 'firstmate\n'; exit 0 ;;
  list-windows) [ ! -s "$window_file" ] || cat "$window_file"; exit 0 ;;
  new-window)
    name=
    previous=
    for arg in "$@"; do
      [ "$previous" = -n ] && name=$arg
      previous=$arg
    done
    printf '%s\n' "$name" > "$window_file"
    exit 0 ;;
  kill-window) : > "$window_file"; exit 0 ;;
  has-session|new-session) exit 0 ;;
  send-keys) exit 0 ;;
esac
exit 0
SH
  chmod +x "$fakebin/tmux"
  fm_fake_exit0 "$fakebin" treehouse
  printf '%s\n' "$fakebin"
}

# make_settle_case <name> <id> <stale_reads> builds a home, a primary project
# with a real worktree (the eventual settled path), and a separate real git
# repo standing in for the stale path (a real checkout of something else
# entirely, distinct from both the project and the worktree - mirroring the
# live incident where the stale read was another real firstmate home).
make_settle_case() {
  local name=$1 id=$2 stale_reads=$3 case_dir home proj wt stale fakebin countfile
  case_dir="$TMP_ROOT/$name"
  home="$case_dir/home"
  proj="$case_dir/project"
  wt="$case_dir/wt"
  stale="$case_dir/stale-other-checkout"
  countfile="$case_dir/pane-call-count"
  fakebin=$(make_settle_fakebin "$case_dir/fake")
  mkdir -p "$home/data" "$home/projects" "$home/state" "$home/config"
  printf 'codex\n' > "$home/config/crew-harness"
  fm_git_worktree "$proj" "$wt" "wt-$name"
  fm_git_init_commit "$stale"
  mkdir -p "$home/data/$id"
  cat > "$home/data/$id/brief.md" <<EOF
# Task
## Captain's intent
Exercise settled-worktree detection for $id.

## Firstmate spec
Record only the pane's stable worktree.
EOF
  touch "$home/state/.last-watcher-beat"
  printf '%s\n' "$case_dir|$home|$proj|$wt|$stale|$fakebin|$countfile|$stale_reads"
}

read_settle_record() {
  IFS='|' read -r _ HOME_DIR PROJ_DIR WT_DIR STALE_DIR FAKEBIN_DIR COUNTFILE STALE_READS <<EOF
$1
EOF
}

run_settle_spawn() {
  local id=$1
  local mode=${SPAWN_MODE:-no-mistakes}
  FM_ROOT_OVERRIDE='' FM_HOME="$HOME_DIR" \
    FM_STATE_OVERRIDE="$HOME_DIR/state" FM_DATA_OVERRIDE="$HOME_DIR/data" \
    FM_PROJECTS_OVERRIDE="$HOME_DIR/projects" FM_CONFIG_OVERRIDE="$HOME_DIR/config" \
    FM_SPAWN_NO_GUARD=1 TMUX="fake,1,0" \
    FM_FAKE_PANE_PATH="$WT_DIR" FM_FAKE_PANE_STALE="$STALE_DIR" \
    FM_FAKE_PANE_STALE_READS="$STALE_READS" FM_FAKE_PANE_COUNTFILE="$COUNTFILE" \
    PATH="$FAKEBIN_DIR:$PATH" \
    "$SPAWN" "$id" "$PROJ_DIR" --mode "$mode" --yolo off 2>&1
}

run_secondmate_spawn() {
  local id=$1 sm=$2
  FM_ROOT_OVERRIDE='' FM_HOME="$HOME_DIR" \
    FM_STATE_OVERRIDE="$HOME_DIR/state" FM_DATA_OVERRIDE="$HOME_DIR/data" \
    FM_PROJECTS_OVERRIDE="$HOME_DIR/projects" FM_CONFIG_OVERRIDE="$HOME_DIR/config" \
    FM_SPAWN_NO_GUARD=1 TMUX="fake,1,0" \
    FM_FAKE_PANE_PATH="$sm" FM_FAKE_PANE_STALE="$sm" \
    FM_FAKE_PANE_STALE_READS=0 FM_FAKE_PANE_COUNTFILE="$COUNTFILE" \
    PATH="$FAKEBIN_DIR:$PATH" \
    "$SPAWN" "$id" "$sm" --secondmate 2>&1
}

write_board_config() {  # <home> [on|off]
  if [ "${2:-on}" = on ]; then
    printf 'url=http://127.0.0.1:9/api/board\nprofile=tester\ndispatch-record=on\n'
  else
    printf 'url=http://127.0.0.1:9/api/board\nprofile=tester\n'
  fi > "$1/config/board"
  chmod 600 "$1/config/board"
}

run_board_teardown() {
  local stub=$1 store=$2 id=$3
  shift 3
  env FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$HOME_DIR/state" \
    FM_DATA_OVERRIDE="$HOME_DIR/data" FM_CONFIG_OVERRIDE="$HOME_DIR/config" \
    FM_BOARD_CLI="$stub" BOARD_STUB_STORE="$store" \
    BOARD_STUB_REV_CONFLICT="${BOARD_STUB_REV_CONFLICT:-}" \
    BOARD_STUB_HANG="${BOARD_STUB_HANG:-}" \
    BOARD_STUB_LOG="${BOARD_STUB_LOG:-}" \
    FM_DISPATCH_BOARD_TIMEOUT="${FM_DISPATCH_BOARD_TIMEOUT:-}" \
    FM_FAKE_PANE_COUNTFILE="$COUNTFILE" \
    PATH="$FAKEBIN_DIR:$PATH" bash "$ROOT/bin/fm-teardown.sh" "$id" "$@" \
    >"$HOME_DIR/teardown.out" 2>"$HOME_DIR/teardown.err"
}

# A single stale first read (the exact incident) must not be accepted: the
# loop should keep polling until two consecutive reads agree, landing on the
# real settled worktree instead.
test_single_stale_first_read_is_not_accepted() {
  local rec id out status
  id=settle-single-stale-z1
  rec=$(make_settle_case settle-single "$id" 1)
  read_settle_record "$rec"

  out=$(run_settle_spawn "$id")
  status=$?
  expect_code 0 "$status" "spawn should succeed once the pane settles"
  assert_contains "$out" "spawned $id" "spawn did not report success"
  assert_grep "worktree=$WT_DIR" "$HOME_DIR/state/$id.meta" \
    "meta did not record the settled worktree"
  assert_no_grep "worktree=$STALE_DIR" "$HOME_DIR/state/$id.meta" \
    "meta wrongly recorded the transient stale path as the worktree"
  pass "a single transient stale pane_current_path read is not accepted as the worktree"
}

# A pane that reports the real worktree from the very first read costs exactly
# one confirming read - not a whole extra polling cycle on top of it. Counting
# the pane reads measures the loop itself; wall-clock time would fold in every
# other cost of a spawn (fetch, trust registration) and drift with the machine.
test_already_settled_pane_costs_one_confirm_read() {
  local rec id out status reads
  id=settle-already-settled-z2
  rec=$(make_settle_case settle-already-settled "$id" 0)
  read_settle_record "$rec"

  out=$(run_settle_spawn "$id")
  status=$?
  expect_code 0 "$status" "spawn should succeed when the pane is already settled"$'\n'"$out"
  assert_grep "worktree=$WT_DIR" "$HOME_DIR/state/$id.meta" \
    "meta did not record the already-settled worktree"
  reads=$(cat "$COUNTFILE")
  [ "$reads" -eq 3 ] || fail "already-settled pane took $reads reads to confirm - expected the first read, one confirmation, and the launch-boundary cwd check"
  pass "an already-settled pane confirms on the next read, not a whole extra cycle"
}

# make_primary_case <name> <id> <stale_reads> builds the linked-home shape: the
# spawning project is itself a LINKED worktree of the repository, and the path
# the pane transiently reports is that repository's PRIMARY checkout. `treehouse
# get` reports the repository it is preparing a slot from as its own cwd while
# it is still fetching and checking out, so the pane reads the primary for the
# first seconds. The primary is not the spawning project, so a poll that only
# compares against the project accepts it as the worktree, and the isolation
# guard then refuses the launch even though treehouse went on to enter a real
# slot. The settled path is a second linked worktree of the same repository.
make_primary_case() {
  local name=$1 id=$2 stale_reads=$3 case_dir home primary proj wt fakebin countfile
  case_dir="$TMP_ROOT/$name"
  home="$case_dir/home"
  primary="$case_dir/primary"
  proj="$case_dir/mate"
  wt="$case_dir/slot"
  countfile="$case_dir/pane-call-count"
  fakebin=$(make_settle_fakebin "$case_dir/fake")
  fm_test_spawn_home "$home" codex
  fm_git_worktree "$primary" "$proj" "mate-$name"
  git -C "$primary" worktree add --quiet -b "slot-$name" "$wt"
  fm_test_spawn_brief "$home" "$id" "Exercise primary-checkout transient detection for $id."
  printf '%s\n' "$case_dir|$home|$proj|$wt|$primary|$fakebin|$countfile|$stale_reads"
}

# The exact incident: the pane reports the repository primary for the first
# reads, then settles into the slot treehouse actually created. The primary must
# never be adopted as the worktree, so the spawn lands on the settled slot.
test_transient_primary_checkout_is_not_accepted() {
  local rec id out status
  id=settle-primary-transient-z3
  rec=$(make_primary_case settle-primary-transient "$id" 3)
  read_settle_record "$rec"
  fm_test_fake_sleep_noop "$FAKEBIN_DIR"

  out=$(run_settle_spawn "$id")
  status=$?
  expect_code 0 "$status" "spawn should succeed once the pane leaves the primary checkout"$'\n'"$out"
  assert_grep "worktree=$WT_DIR" "$HOME_DIR/state/$id.meta" \
    "meta did not record the settled worktree"
  assert_no_grep "worktree=$STALE_DIR" "$HOME_DIR/state/$id.meta" \
    "meta wrongly recorded the repository primary checkout as the worktree"
  pass "a transient primary-checkout pane read is not accepted as the worktree"
}

# A pane that never leaves the primary checkout must still fail at the deadline
# rather than waiting forever or recording the primary.
test_primary_checkout_that_never_settles_fails_at_the_deadline() {
  local rec id out status
  id=settle-primary-stuck-z4
  rec=$(make_primary_case settle-primary-stuck "$id" 100000)
  read_settle_record "$rec"
  fm_test_fake_sleep_noop "$FAKEBIN_DIR"

  out=$(run_settle_spawn "$id")
  status=$?
  [ "$status" -ne 0 ] || fail "spawn accepted a pane that never left the primary checkout"$'\n'"$out"
  assert_contains "$out" "did not enter an isolated worktree" \
    "spawn did not explain that the pane never reached an isolated worktree"
  assert_contains "$out" "$STALE_DIR" \
    "the refusal did not name the path the pane kept reporting"
  assert_contains "$out" "repository's primary checkout" \
    "the refusal did not say why that path was rejected"
  [ ! -e "$HOME_DIR/state/$id.meta" ] || fail "refused spawn published task metadata"
  pass "a pane stuck on the primary checkout fails loudly at the deadline"
}

test_unborn_head_project_is_refused_at_once() {
  local rec id out status started elapsed
  id=settle-unborn-head-z5
  rec=$(make_settle_case settle-unborn "$id" 0)
  read_settle_record "$rec"
  PROJ_DIR="$TMP_ROOT/settle-unborn/unborn-project"
  git init -q "$PROJ_DIR"

  started=$SECONDS
  out=$(run_settle_spawn "$id")
  status=$?
  elapsed=$((SECONDS - started))
  expect_code 1 "$status" "spawn into a project with no commit should be refused"
  assert_contains "$out" "unborn HEAD" "the refusal did not name the unborn HEAD cause"
  assert_contains "$out" "make one commit" "the refusal did not name the remedy"
  [ "$elapsed" -lt 30 ] || fail "refusal took ${elapsed}s instead of failing before the treehouse wait"
  [ ! -e "$HOME_DIR/state/$id.meta" ] || fail "refused spawn published task metadata"
  [ -z "$(git -C "$PROJ_DIR" rev-list --all 2>/dev/null)" ] || fail "spawn committed into the project"
  pass "a project with an unborn HEAD is refused at once with its cause named"
}

make_board_stub() {
  local stub=$1
  cat > "$stub" <<'SH'
#!/usr/bin/env bash
set -eu
if [ -n "${BOARD_STUB_LOG:-}" ]; then
  printf '%s\n' "$*" >> "$BOARD_STUB_LOG"
fi
[ "${1:-}" = board ] && shift
cmd=${1:-}; [ $# -gt 0 ] && shift
if [ "${BOARD_STUB_HANG:-}" = 1 ] || [ "${BOARD_STUB_HANG_ON:-}" = "$cmd" ]; then
  sleep 30
  exit 1
fi
python3 - "$cmd" "$@" <<'PY'
import json, os, sys
store = os.environ.get("BOARD_STUB_STORE", "")
cmd = sys.argv[1]
args = sys.argv[2:]
def load():
    if not store or not os.path.exists(store):
        return {"next_id": 1, "idem": {}, "messages": {}}
    return json.load(open(store, encoding="utf-8"))
def save(data):
    json.dump(data, open(store, "w"))
def take_flag(flag):
    global args
    i = 0
    while i < len(args):
        if args[i] == flag and i + 1 < len(args):
            val = args[i + 1]
            args = args[:i] + args[i + 2:]
            return val
        i += 1
    return None
def take_labels():
    global args
    labels = {}
    i = 0
    while i < len(args):
        if args[i] == "--label" and i + 1 < len(args):
            raw = args[i + 1]
            if "=" in raw:
                k, v = raw.split("=", 1)
                labels[k] = v
            args = args[:i] + args[i + 2:]
            continue
        i += 1
    return labels
labels = take_labels()
path = None
i = 0
while i < len(args):
    if args[i] in ("--url", "--as", "--after", "--limit", "--if-revision", "--file") and i + 1 < len(args):
        if args[i] == "--file":
            path = args[i + 1]
        args = args[:i] + args[i + 2:]
        continue
    if args[i] in ("--json",):
        args = args[:i] + args[i + 1:]
        continue
    i += 1
if cmd == "read":
    data = load()
    target = next((a for a in args if not a.startswith("-")), "fm/dispatch")
    channel_msgs = [m for m in data.get("messages", {}).values()
                    if m.get("channel", "fm/dispatch") == target]
    if not channel_msgs:
        print("Couldn't find channel %s." % target, file=sys.stderr)
        sys.exit(1)
    threads = channel_msgs
    if labels:
        threads = [m for m in threads if all((m.get("labels") or {}).get(k) == v for k, v in labels.items())]
    print(json.dumps({"threads": [{"message": {"id": m["id"], "text": m["text"], "revision": m["revision"], "labels": m.get("labels") or {}}, "replies": 0} for m in threads], "cursor": 0, "older": None}))
    sys.exit(0)
if cmd == "post":
    text = open(path, encoding="utf-8").read() if path else ""
    data = load()
    mid = str(data["next_id"]); data["next_id"] += 1
    data["messages"][mid] = {"id": mid, "text": text, "revision": 1, "channel": "fm/dispatch", "replies": [], "labels": labels}
    save(data)
    print(json.dumps({"id": mid}))
    sys.exit(0)
if cmd == "edit":
    if os.environ.get("BOARD_STUB_REV_CONFLICT") == "1":
        print("revision conflict", file=sys.stderr)
        sys.exit(1)
    text = open(path, encoding="utf-8").read() if path else ""
    data = load()
    msg = data["messages"].get(args[0] if args else "")
    if not msg:
        print("no such message", file=sys.stderr)
        sys.exit(1)
    msg["text"] = text
    msg["revision"] = int(msg["revision"]) + 1
    save(data)
    print(json.dumps({"id": msg["id"]}))
    sys.exit(0)
if cmd == "reply":
    print(json.dumps({"id": "1"}))
    sys.exit(0)
if cmd == "label":
    print(json.dumps({"id": "1", "outcome": "labeled"}))
    sys.exit(0)
print("stub: unknown", cmd, file=sys.stderr)
sys.exit(1)
PY
SH
  chmod +x "$stub"
}

test_hanging_board_does_not_block_the_spawned_line() {
  local rec id out status started elapsed stub
  id=settle-board-hang-z6
  rec=$(make_settle_case settle-board-hang "$id" 0)
  read_settle_record "$rec"
  write_board_config "$HOME_DIR" on
  stub="$FAKEBIN_DIR/hang-board"
  make_board_stub "$stub"
  started=$SECONDS
  out=$(FM_BOARD_CLI="$stub" BOARD_STUB_HANG=1 FM_DISPATCH_BOARD_TIMEOUT=1 \
    BOARD_STUB_STORE="$HOME_DIR/board-store.json" run_settle_spawn "$id")
  status=$?
  elapsed=$((SECONDS - started))
  expect_code 0 "$status" "spawn should succeed while the board hangs"$'\n'"$out"
  assert_contains "$out" "spawned $id" "spawned line was missing while the board hung"
  assert_contains "$out" "dispatch record for $id was not written on the board" "a board timeout must be reported"
  [ "$elapsed" -lt 8 ] || fail "spawn waited ${elapsed}s on a hanging board"
  pass "a hanging board does not delay the spawned line"
}

test_spawn_writes_and_teardown_settles_the_dispatch_record() {
  local rec id out status stub store
  id=settle-board-record-z7
  rec=$(make_settle_case settle-board-record "$id" 0)
  read_settle_record "$rec"
  write_board_config "$HOME_DIR" on
  store="$HOME_DIR/board-store.json"
  stub="$FAKEBIN_DIR/board-cli"
  make_board_stub "$stub"
  out=$(FM_BOARD_CLI="$stub" BOARD_STUB_STORE="$store" run_settle_spawn "$id")
  status=$?
  expect_code 0 "$status" "spawn with a board should succeed"$'\n'"$out"
  assert_contains "$out" "spawned $id" "spawned line missing"
  out=$(FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$HOME_DIR/state" FM_BOARD_CLI="$stub" \
    BOARD_STUB_STORE="$store" bash "$ROOT/bin/fm-dispatch-record.sh" list)
  case "$out" in
    *"DISPATCH "*" task=$id "*"status=sent"*) ;;
    *) fail "spawn did not write a sent dispatch record: $out" ;;
  esac
  fm_fake_exit0 "$FAKEBIN_DIR" gh-axi
  fm_fake_exit0 "$FAKEBIN_DIR" gh
  fm_fake_exit0 "$FAKEBIN_DIR" no-mistakes
  if ! FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$HOME_DIR/state" \
    FM_DATA_OVERRIDE="$HOME_DIR/data" FM_CONFIG_OVERRIDE="$HOME_DIR/config" \
    FM_BOARD_CLI="$stub" BOARD_STUB_STORE="$store" PATH="$FAKEBIN_DIR:$PATH" \
    bash "$ROOT/bin/fm-teardown.sh" "$id" --force >"$HOME_DIR/teardown.out" 2>"$HOME_DIR/teardown.err"
  then
    fail "teardown --force should complete so it can settle the dispatch record: $(cat "$HOME_DIR/teardown.err")"
  fi
  out=$(FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$HOME_DIR/state" FM_BOARD_CLI="$stub" \
    BOARD_STUB_STORE="$store" bash "$ROOT/bin/fm-dispatch-record.sh" list)
  case "$out" in
    *"status=failed"*) ;;
    *) fail "teardown --force did not fail-settle the dispatch record: $out / $(cat "$HOME_DIR/teardown.err")" ;;
  esac
  pass "spawn writes a dispatch record and teardown settles it"
}

test_spawn_posts_account_basename_not_an_absolute_path() {
  local rec id out stub store acct
  id=settle-board-acct-z15
  rec=$(make_settle_case settle-board-acct "$id" 0)
  read_settle_record "$rec"
  write_board_config "$HOME_DIR" on
  acct="$HOME_DIR/seats/acme-bot"
  mkdir -p "$acct"
  printf '%s\n' "$acct" > "$HOME_DIR/config/claude-account"
  printf 'claude\n' > "$HOME_DIR/config/crew-harness"
  fm_fake_exit0 "$FAKEBIN_DIR" claude
  store="$HOME_DIR/board-store.json"
  stub="$FAKEBIN_DIR/board-cli"
  make_board_stub "$stub"
  out=$(FM_BOARD_CLI="$stub" BOARD_STUB_STORE="$store" run_settle_spawn "$id")
  case "$out" in
    *"spawned $id"*) ;;
    *) fail "spawn with a pinned account should succeed: $out" ;;
  esac
  out=$(FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$HOME_DIR/state" FM_BOARD_CLI="$stub" \
    BOARD_STUB_STORE="$store" bash "$ROOT/bin/fm-dispatch-record.sh" list)
  case "$out" in
    *"account=acme-bot"*) ;;
    *) fail "spawn must post the account basename: $out" ;;
  esac
  case "$out" in
    *"$acct"*|*"$HOME_DIR/seats"*) fail "spawn posted an absolute account path: $out" ;;
  esac
  pass "spawn posts the account basename, not an absolute config path"
}

test_single_stale_first_read_is_not_accepted
test_already_settled_pane_costs_one_confirm_read
test_transient_primary_checkout_is_not_accepted
test_primary_checkout_that_never_settles_fails_at_the_deadline
test_unborn_head_project_is_refused_at_once
test_edit_hang_after_post_does_not_report_unwritten() {
  local rec id out status stub store
  id=settle-board-edit-hang-z8
  rec=$(make_settle_case settle-board-edit-hang "$id" 0)
  read_settle_record "$rec"
  write_board_config "$HOME_DIR" on
  store="$HOME_DIR/board-store.json"
  stub="$FAKEBIN_DIR/board-cli"
  make_board_stub "$stub"
  out=$(FM_BOARD_CLI="$stub" BOARD_STUB_STORE="$store" BOARD_STUB_HANG_ON=edit \
    FM_DISPATCH_BOARD_TIMEOUT=1 run_settle_spawn "$id")
  status=$?
  expect_code 0 "$status" "spawn should succeed when only edit would hang"$'\n'"$out"
  assert_contains "$out" "spawned $id" "spawned line missing"
  case "$out" in
    *'was not written'*) fail "a first spawn that posted was reported as not written: $out" ;;
  esac
  out=$(FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$HOME_DIR/state" FM_BOARD_CLI="$stub" \
    BOARD_STUB_STORE="$store" bash "$ROOT/bin/fm-dispatch-record.sh" list)
  case "$out" in
    *"DISPATCH "*" task=$id "*"status=sent"*) ;;
    *) fail "first spawn must post even when edit hangs: $out" ;;
  esac
  pass "a hang on edit after post does not report the dispatch record as unwritten"
}

test_teardown_completes_a_landed_local_only_record() {
  local rec id out status stub store wt_head
  id=settle-board-complete-z9
  rec=$(make_settle_case settle-board-complete "$id" 0)
  read_settle_record "$rec"
  write_board_config "$HOME_DIR" on
  store="$HOME_DIR/board-store.json"
  stub="$FAKEBIN_DIR/board-cli"
  make_board_stub "$stub"
  out=$(SPAWN_MODE=local-only FM_BOARD_CLI="$stub" BOARD_STUB_STORE="$store" run_settle_spawn "$id")
  status=$?
  expect_code 0 "$status" "local-only spawn with a board should succeed"$'\n'"$out"
  git -C "$PROJ_DIR" remote remove origin 2>/dev/null || true
  wt_head=$(git -C "$WT_DIR" rev-parse HEAD)
  git -C "$PROJ_DIR" update-ref refs/heads/main "$wt_head"
  fm_fake_exit0 "$FAKEBIN_DIR" gh-axi
  fm_fake_exit0 "$FAKEBIN_DIR" gh
  fm_fake_exit0 "$FAKEBIN_DIR" no-mistakes
  if ! run_board_teardown "$stub" "$store" "$id"; then
    fail "teardown of landed local-only work should complete: $(cat "$HOME_DIR/teardown.err")"
  fi
  [ ! -e "$HOME_DIR/state/$id.meta" ] || fail "teardown left task metadata"
  out=$(FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$HOME_DIR/state" FM_BOARD_CLI="$stub" \
    BOARD_STUB_STORE="$store" bash "$ROOT/bin/fm-dispatch-record.sh" list)
  case "$out" in
    *"status=done"*) ;;
    *) fail "normal teardown did not complete the dispatch record: $out / $(cat "$HOME_DIR/teardown.err")" ;;
  esac
  pass "teardown without --force completes a landed local-only dispatch record"
}

test_teardown_settles_a_secondmate_dispatch_record() {
  local rec id out status stub store sm
  id=settle-board-secondmate-z10
  rec=$(make_settle_case settle-board-secondmate "$id" 0)
  read_settle_record "$rec"
  write_board_config "$HOME_DIR" on
  store="$HOME_DIR/board-store.json"
  stub="$FAKEBIN_DIR/board-cli"
  make_board_stub "$stub"
  sm="$HOME_DIR/../secondmate-home"
  mkdir -p "$sm/bin" "$sm/data" "$sm/state" "$sm/config"
  printf '# Firstmate\n' > "$sm/AGENTS.md"
  printf '%s\n' "$id" > "$sm/.fm-secondmate-home"
  printf 'charter for %s\n' "$id" > "$sm/data/charter.md"
  printf '%s\n' 'projects/' 'state/' 'data/' 'config/' '.no-mistakes/' > "$sm/.gitignore"
  git -C "$sm" init -q -b main
  git -C "$sm" add AGENTS.md .gitignore .fm-secondmate-home data/charter.md
  git -C "$sm" -c user.email=t@t -c user.name=t commit -qm init
  mkdir -p "$HOME_DIR/data/$id"
  printf 'charter for %s\n' "$id" > "$HOME_DIR/data/$id/charter.md"
  out=$(FM_BOARD_CLI="$stub" BOARD_STUB_STORE="$store" run_secondmate_spawn "$id" "$sm")
  status=$?
  expect_code 0 "$status" "secondmate spawn with a board should succeed"$'\n'"$out"
  assert_contains "$out" "spawned $id" "secondmate spawned line missing"
  out=$(FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$HOME_DIR/state" FM_BOARD_CLI="$stub" \
    BOARD_STUB_STORE="$store" bash "$ROOT/bin/fm-dispatch-record.sh" list)
  case "$out" in
    *"DISPATCH "*" task=$id "*"status=sent"*) ;;
    *) fail "secondmate spawn did not write a sent dispatch record: $out" ;;
  esac
  fm_fake_exit0 "$FAKEBIN_DIR" gh-axi
  fm_fake_exit0 "$FAKEBIN_DIR" gh
  if ! run_board_teardown "$stub" "$store" "$id" --force; then
    fail "secondmate teardown --force should complete: $(cat "$HOME_DIR/teardown.err")"
  fi
  out=$(FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$HOME_DIR/state" FM_BOARD_CLI="$stub" \
    BOARD_STUB_STORE="$store" bash "$ROOT/bin/fm-dispatch-record.sh" list)
  case "$out" in
    *"status=failed"*) ;;
    *) fail "secondmate teardown did not settle the dispatch record: $out / $(cat "$HOME_DIR/teardown.err")" ;;
  esac
  pass "teardown settles a secondmate dispatch record"
}

test_failed_settle_lets_teardown_cleanup_continue() {
  local rec id out status stub store
  id=settle-board-fail-settle-z11
  rec=$(make_settle_case settle-board-fail-settle "$id" 0)
  read_settle_record "$rec"
  write_board_config "$HOME_DIR" on
  store="$HOME_DIR/board-store.json"
  stub="$FAKEBIN_DIR/board-cli"
  make_board_stub "$stub"
  out=$(FM_BOARD_CLI="$stub" BOARD_STUB_STORE="$store" run_settle_spawn "$id")
  status=$?
  expect_code 0 "$status" "spawn with a board should succeed"$'\n'"$out"
  fm_fake_exit0 "$FAKEBIN_DIR" gh-axi
  fm_fake_exit0 "$FAKEBIN_DIR" gh
  fm_fake_exit0 "$FAKEBIN_DIR" no-mistakes
  if ! BOARD_STUB_REV_CONFLICT=1 run_board_teardown "$stub" "$store" "$id" --force; then
    fail "teardown must continue after a failed settle: $(cat "$HOME_DIR/teardown.err")"
  fi
  [ ! -e "$HOME_DIR/state/$id.meta" ] || fail "failed settle blocked cleanup of task metadata"
  grep -q 'was not settled on the board' "$HOME_DIR/teardown.err" \
    || fail "failed settle must warn: $(cat "$HOME_DIR/teardown.err")"
  out=$(FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$HOME_DIR/state" FM_BOARD_CLI="$stub" \
    BOARD_STUB_STORE="$store" bash "$ROOT/bin/fm-dispatch-record.sh" list)
  case "$out" in
    *"status=sent"*) ;;
    *) fail "a failed settle must leave the live record: $out" ;;
  esac
  pass "a failed board settle warns and still finishes cleanup"
}

test_absent_dispatch_record_key_does_not_call_the_board_on_spawn_or_teardown() {
  local rec id out stub log store
  id=settle-board-off-z12
  rec=$(make_settle_case settle-board-off "$id" 0)
  read_settle_record "$rec"
  write_board_config "$HOME_DIR" off
  log="$HOME_DIR/board.log"
  : > "$log"
  store="$HOME_DIR/board-store.json"
  stub="$FAKEBIN_DIR/board-cli"
  make_board_stub "$stub"
  out=$(FM_BOARD_CLI="$stub" BOARD_STUB_STORE="$store" BOARD_STUB_LOG="$log" run_settle_spawn "$id")
  case "$out" in
    *"spawned $id"*) ;;
    *) fail "spawn without dispatch-record=on should succeed: $out" ;;
  esac
  [ ! -s "$log" ] || fail "spawn without dispatch-record=on still called the board: $(cat "$log")"
  fm_fake_exit0 "$FAKEBIN_DIR" gh-axi
  fm_fake_exit0 "$FAKEBIN_DIR" gh
  fm_fake_exit0 "$FAKEBIN_DIR" no-mistakes
  if ! BOARD_STUB_LOG="$log" run_board_teardown "$stub" "$store" "$id" --force; then
    fail "teardown without dispatch-record=on should complete: $(cat "$HOME_DIR/teardown.err")"
  fi
  [ ! -s "$log" ] || fail "teardown without dispatch-record=on still called the board: $(cat "$log")"
  pass "absent dispatch-record=on makes zero board calls on spawn and teardown"
}

test_hanging_teardown_settle_does_not_block_a_same_project_spawn() {
  local rec id id2 out stub store pid i
  id=settle-board-lock-z13
  id2=settle-board-lock-z13b
  rec=$(make_settle_case settle-board-lock "$id" 0)
  read_settle_record "$rec"
  write_board_config "$HOME_DIR" on
  store="$HOME_DIR/board-store.json"
  stub="$FAKEBIN_DIR/board-cli"
  make_board_stub "$stub"
  printf '{}\n' > "$(dirname "$(dirname "$WT_DIR")")/treehouse-state.json"
  out=$(FM_BOARD_CLI="$stub" BOARD_STUB_STORE="$store" run_settle_spawn "$id")
  case "$out" in
    *"spawned $id"*) ;;
    *) fail "first spawn should succeed: $out" ;;
  esac
  mkdir -p "$HOME_DIR/data/$id2"
  cp "$HOME_DIR/data/$id/brief.md" "$HOME_DIR/data/$id2/brief.md"
  fm_fake_exit0 "$FAKEBIN_DIR" gh-axi
  fm_fake_exit0 "$FAKEBIN_DIR" gh
  fm_fake_exit0 "$FAKEBIN_DIR" no-mistakes
  BOARD_STUB_HANG=1 FM_DISPATCH_BOARD_TIMEOUT=8 run_board_teardown "$stub" "$store" "$id" --force &
  pid=$!
  i=0
  while [ "$i" -lt 50 ]; do
    [ ! -e "$HOME_DIR/state/$id.meta" ] && break
    sleep 0.2
    i=$((i + 1))
  done
  [ ! -e "$HOME_DIR/state/$id.meta" ] || {
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    fail "teardown did not finish cleanup before the hanging settle"
  }
  out=$(FM_BOARD_CLI="$stub" BOARD_STUB_STORE="$store" run_settle_spawn "$id2")
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  case "$out" in
    *'another Treehouse slot allocation'*) fail "hanging settle still held the project lock: $out" ;;
  esac
  pass "a hanging teardown settle does not block a same-project spawn"
}

test_teardown_without_dispatch_record_holds_the_project_lock_through_fleet_sync() {
  local rec id out stub store fake_root held
  id=settle-board-lock-hold-z14
  rec=$(make_settle_case settle-board-lock-hold "$id" 0)
  read_settle_record "$rec"
  write_board_config "$HOME_DIR" off
  store="$HOME_DIR/board-store.json"
  stub="$FAKEBIN_DIR/board-cli"
  make_board_stub "$stub"
  printf '{}\n' > "$(dirname "$(dirname "$WT_DIR")")/treehouse-state.json"
  out=$(FM_BOARD_CLI="$stub" BOARD_STUB_STORE="$store" run_settle_spawn "$id")
  case "$out" in
    *"spawned $id"*) ;;
    *) fail "spawn should succeed: $out" ;;
  esac
  fake_root="$HOME_DIR/fmroot"
  mkdir -p "$fake_root/bin"
  cat > "$fake_root/bin/fm-fleet-sync.sh" <<SH
#!/usr/bin/env bash
set -eu
held=0
meta=0
for p in '$HOME_DIR'/state/.treehouse-project-*.lock; do
  [ -e "\$p" ] || continue
  if [ -d "\$p" ] && [ -f "\$p/pid" ]; then
    held=1
  fi
done
for p in '$HOME_DIR'/state/.meta-*.lock; do
  [ -e "\$p" ] || continue
  if [ -d "\$p" ] && [ -f "\$p/pid" ]; then
    meta=1
  fi
done
printf 'lock_held=%s meta_held=%s\\n' "\$held" "\$meta" > '$HOME_DIR/fleet-sync.lock-state'
exit 0
SH
  chmod +x "$fake_root/bin/fm-fleet-sync.sh"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$fake_root/bin/fm-guard.sh"
  chmod +x "$fake_root/bin/fm-guard.sh"
  fm_fake_exit0 "$FAKEBIN_DIR" gh-axi
  fm_fake_exit0 "$FAKEBIN_DIR" gh
  fm_fake_exit0 "$FAKEBIN_DIR" no-mistakes
  if ! env FM_ROOT_OVERRIDE="$fake_root" FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$HOME_DIR/state" \
    FM_DATA_OVERRIDE="$HOME_DIR/data" FM_CONFIG_OVERRIDE="$HOME_DIR/config" \
    FM_BOARD_CLI="$stub" BOARD_STUB_STORE="$store" \
    FM_FAKE_PANE_COUNTFILE="$COUNTFILE" \
    PATH="$FAKEBIN_DIR:$PATH" bash "$ROOT/bin/fm-teardown.sh" "$id" --force \
    >"$HOME_DIR/teardown.out" 2>"$HOME_DIR/teardown.err"
  then
    fail "teardown without dispatch-record=on should complete: $(cat "$HOME_DIR/teardown.err")"
  fi
  [ -f "$HOME_DIR/fleet-sync.lock-state" ] || fail "clone refresh did not run: $(cat "$HOME_DIR/teardown.err")"
  held=$(cat "$HOME_DIR/fleet-sync.lock-state")
  assert_equals "lock_held=1 meta_held=0" "$held" \
    "a non-opted-in teardown must release the task lock before clone refresh and hold the project lock through it"
  pass "a non-opted-in teardown holds the project lock through clone refresh"
}

test_hanging_board_does_not_block_the_spawned_line
test_spawn_writes_and_teardown_settles_the_dispatch_record
test_spawn_posts_account_basename_not_an_absolute_path
test_edit_hang_after_post_does_not_report_unwritten
test_teardown_completes_a_landed_local_only_record
test_teardown_settles_a_secondmate_dispatch_record
test_failed_settle_lets_teardown_cleanup_continue
test_absent_dispatch_record_key_does_not_call_the_board_on_spawn_or_teardown
test_hanging_teardown_settle_does_not_block_a_same_project_spawn
test_teardown_without_dispatch_record_holds_the_project_lock_through_fleet_sync

echo "# all fm-spawn-worktree-settle tests passed"
