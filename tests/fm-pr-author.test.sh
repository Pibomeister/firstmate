#!/usr/bin/env bash
# Tests for bin/fm-pr-author.sh: formatting, upserting, recording, and
# verifying cross-host fm-author-record-v1 PR provenance blocks against live
# commits and saved review files.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
fm_git_identity "Alex Example" "alex@example.invalid"

PR_AUTHOR="$ROOT/bin/fm-pr-author.sh"
TMP_ROOT=$(fm_test_tmproot fm-pr-author)
BASE_PATH=$PATH
JQ_BIN=$(command -v jq) || fail "tests/fm-pr-author.test.sh requires jq on PATH"

URL=https://github.com/example/repo/pull/531
MR_URL=https://gitlab.example/team/sub/firstmate/-/merge_requests/19
FJ_URL=https://forgejo.example/owner/firstmate/pulls/8
HEAD_A=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
HEAD_B=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb

setup_github_mock() {  # <case-dir> <head> <body-file> <author-name> <author-email> [commit-msg]
  local dir=$1 head=$2 body_file=$3 name=$4 email=$5 msg=${6:-feat: cross-host commit}
  mkdir -p "$dir/fakebin"
  ln -sf "$JQ_BIN" "$dir/fakebin/jq"
  printf '%s\n' "$head" > "$dir/gh-head"
  printf '%s\n' "$name" > "$dir/gh-commit-name"
  printf '%s\n' "$email" > "$dir/gh-commit-email"
  printf '%s\n' "$msg" > "$dir/gh-commit-msg"
  : > "$dir/gh.log"
  cat > "$dir/fakebin/gh" <<'SH'
#!/usr/bin/env bash
set -eu
printf '%s\n' "$*" >> "$FM_MOCK_DIR/gh.log"
case "${1:-} ${2:-}" in
  "pr view")
    head=$(cat "$FM_MOCK_DIR/gh-head")
    jq -Rn --arg head "$head" --rawfile body "$FM_MOCK_BODY" \
      '{headRefOid: $head, body: $body}'
    ;;
  "pr edit")
    shift 2
    body_src=
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --body-file) body_src=$2; shift 2 ;;
        *) shift ;;
      esac
    done
    [ -n "$body_src" ] || exit 2
    cp "$body_src" "$FM_MOCK_BODY"
    ;;
  "api repos/"*)
    [ "${GH_HOST:-}" = github.com ] || exit 1
    if [ -n "${FM_MOCK_COMMIT:-}" ]; then cat "$FM_MOCK_COMMIT"; exit 0; fi
    head=$(cat "$FM_MOCK_DIR/gh-head")
    name=$(cat "$FM_MOCK_DIR/gh-commit-name")
    email=$(cat "$FM_MOCK_DIR/gh-commit-email")
    msg=$(cat "$FM_MOCK_DIR/gh-commit-msg")
    jq -n --arg sha "$head" --arg name "$name" --arg email "$email" --arg msg "$msg" \
      '{sha: $sha, commit: {author: {name: $name, email: $email}, message: $msg}}'
    ;;
  *)
    exit 2
    ;;
esac
SH
  chmod +x "$dir/fakebin/gh"
}

check_author_messages() {
  local url=$1 body=$2 field=.commit.message mode rc out
  [ "$url" != "$MR_URL" ] || field=.message
  for mode in absent null empty; do
    jq -n --arg sha "$HEAD_A" --arg name "$GIT_AUTHOR_NAME" --arg email "$GIT_AUTHOR_EMAIL" \
      --arg mode "$mode" --arg field "$field" '
      if $field == ".message" then {id:$sha, author_name:$name, author_email:$email}
      else {sha:$sha, commit:{author:{name:$name, email:$email}}} end
      | if $mode == "absent" then . else setpath($field[1:] | split("."); if $mode == "null" then null else "" end) end' > "$dir/commit.json"
    rc=0
    out=$(PATH="$dir/fakebin:$BASE_PATH" FM_HOME="$home" FM_MOCK_HEAD="$HEAD_A" FM_MOCK_DIR="$dir" \
      FM_MOCK_BODY="$body" FM_MOCK_GL_BODY="$body" FM_MOCK_FJ_BODY="$body" FM_MOCK_COMMIT="$dir/commit.json" \
      bash "$PR_AUTHOR" verify "$url" --expected-head "$HEAD_A" 2>&1) || rc=$?
    if [ "$mode" = empty ]; then
      expect_code 0 "$rc" "$url empty message: $out"
    else
      expect_code 1 "$rc" "$url $mode message: $out"
      assert_contains "$out" 'commit message for' "$url wrong refusal: $out"
    fi
  done
}

test_format_from_meta_and_worktree() {
  local dir="$TMP_ROOT/format-meta" wt head out rc=0
  mkdir -p "$dir/state"
  wt="$dir/wt"
  fm_git_init_commit "$wt"
  head=$(git -C "$wt" rev-parse HEAD)
  fm_write_meta "$dir/state/task-1.meta" kind=ship harness=agy model=gemini-neon-high account=default

  out=$(bash "$PR_AUTHOR" format --meta "$dir/state/task-1.meta" --worktree "$wt" 2>&1) || rc=$?
  expect_code 0 "$rc" "format from meta+worktree should succeed: $out"
  assert_contains "$out" "format=fm-author-record-v1" "missing format line"
  assert_contains "$out" "head=$head" "missing head sha"
  assert_contains "$out" "author_tool=agy" "missing author_tool"
  assert_contains "$out" "author_model=gemini-neon-high" "missing author_model"
  assert_contains "$out" "author_seat=agy:default" "missing author_seat"
  assert_contains "$out" "commit_author_name=Alex Example" "missing commit_author_name"
  assert_contains "$out" "commit_author_email=alex@example.invalid" "missing commit_author_email"
  case "$out" in
    *host=*|*task_id=*) fail "format output must not contain host= or task_id=: $out" ;;
  esac

  # Supplying a conflicting --commit-author-email against the worktree commit refuses.
  rc=0
  out=$(bash "$PR_AUTHOR" format --meta "$dir/state/task-1.meta" --worktree "$wt" \
    --commit-author-email spoof@example.invalid 2>&1) || rc=$?
  expect_code 1 "$rc" "conflicting commit email against worktree must refuse"
  assert_contains "$out" "disagrees with commit $head email" "refusal did not explain email mismatch"
  pass 'fm-pr-author format derives exact commit and task author fields and rejects mismatches'
}

test_upsert_body_appends_and_replaces_idempotently() {
  local dir="$TMP_ROOT/upsert" body_file out rc=0 count
  mkdir -p "$dir"
  body_file="$dir/pr-body.md"
  printf '## Summary\nCross-host author proof.\n' > "$body_file"

  out=$(bash "$PR_AUTHOR" upsert-body "$body_file" \
    --head "$HEAD_A" --tool agy --model gemini-neon-high --seat agy:default \
    --commit-author-name "Alex Example" --commit-author-email "alex@example.invalid" 2>&1) || rc=$?
  expect_code 0 "$rc" "first upsert-body should succeed: $out"
  assert_grep "Cross-host author proof." "$body_file" "upsert dropped PR prose"
  assert_grep "head=$HEAD_A" "$body_file" "upsert did not write HEAD_A"

  rc=0
  out=$(bash "$PR_AUTHOR" upsert-body "$body_file" \
    --head "$HEAD_B" --tool agy --model gemini-neon-high --seat agy:default \
    --commit-author-name "Alex Example" --commit-author-email "alex@example.invalid" 2>&1) || rc=$?
  expect_code 0 "$rc" "second upsert-body should succeed: $out"
  assert_grep "head=$HEAD_B" "$body_file" "second upsert did not replace head"
  assert_no_grep "head=$HEAD_A" "$body_file" "second upsert left stale head"
  count=$(grep -c '^<!-- fm-author-record-v1$' "$body_file")
  expect_code 1 "$count" "expected exactly one fm-author-record-v1 block"
  pass 'fm-pr-author upsert-body appends once and replaces cleanly in place'
}

test_github_record_and_verify_roundtrip_and_spoofing_rejection() {
  local dir="$TMP_ROOT/gh-roundtrip" home body_file out rc=0
  local -x GH_HOST=enterprise.invalid
  home="$dir/home"
  mkdir -p "$home/data" "$home/state"
  body_file="$dir/pr-body.md"
  printf '## Intent\nBuilt on host-a.\n' > "$body_file"
  setup_github_mock "$dir" "$HEAD_A" "$body_file" "Alex Example" "alex@example.invalid"

  # Record stamps the PR body on GitHub.
  out=$(PATH="$dir/fakebin:$BASE_PATH" FM_HOME="$home" FM_MOCK_DIR="$dir" FM_MOCK_BODY="$body_file" \
    bash "$PR_AUTHOR" record "$URL" \
    --tool agy --model gemini-neon-high --seat agy:default 2>&1) || rc=$?
  expect_code 0 "$rc" "record should succeed: $out"
  assert_contains "$out" "recorded: fm-author-record-v1 on $URL" "record confirmation missing"
  assert_grep "Built on host-a." "$body_file" "record dropped human PR body prose"
  assert_grep "author_tool=agy" "$body_file" "record did not write author_tool"

  # Verify without --check-review succeeds and prints machine-readable fields.
  rc=0
  out=$(PATH="$dir/fakebin:$BASE_PATH" FM_HOME="$home" FM_MOCK_DIR="$dir" FM_MOCK_BODY="$body_file" \
    bash "$PR_AUTHOR" verify "$URL" --expected-head "$HEAD_A" 2>&1) || rc=$?
  expect_code 0 "$rc" "verify should succeed: $out"
  assert_contains "$out" "author_tool=agy" "verify output missing author_tool"
  assert_contains "$out" "author_model=gemini-neon-high" "verify output missing author_model"
  assert_contains "$out" "commit_author_email=alex@example.invalid" "verify output missing commit_author_email"

  check_author_messages "$URL" "$body_file"
  # Verify with --check-review MUST refuse without a saved review file (never trust PR body alone).
  rc=0
  out=$(PATH="$dir/fakebin:$BASE_PATH" FM_HOME="$home" FM_MOCK_DIR="$dir" FM_MOCK_BODY="$body_file" \
    bash "$PR_AUTHOR" verify "$URL" --expected-head "$HEAD_A" --check-review 2>&1) || rc=$?
  expect_code 1 "$rc" "verify --check-review must refuse without a saved review file"
  assert_contains "$out" "no exact-head non-author review file exists" "refusal did not name missing review file"

  # Save a matching cross-host review file -> verify --check-review passes!
  fm_test_review_file "$home" "$URL" "$HEAD_A" \
    tool=codex model=gpt-5.4 seat=codex:/accounts/work-a \
    author_tool=agy author_model=gemini-neon-high author_seat=agy:default \
    "commit_author_name=Alex Example" "commit_author_email=alex@example.invalid" >/dev/null
  rc=0
  out=$(PATH="$dir/fakebin:$BASE_PATH" FM_HOME="$home" FM_MOCK_DIR="$dir" FM_MOCK_BODY="$body_file" \
    bash "$PR_AUTHOR" verify "$URL" --expected-head "$HEAD_A" --check-review 2>&1) || rc=$?
  expect_code 0 "$rc" "verify --check-review should pass with saved review file: $out"
  assert_contains "$out" "review_proof=cross-host review file" "verify output missing review_proof"

  assert_contains "$out" "on seat codex:acct-ae92277d099c" "verify must publish the reviewer alias"
  case "$out" in *"$home"*|*/accounts/*) fail 'verify exposed a path' ;; esac

  # Spoof the PR body to claim a different author_tool -> verify --check-review refuses!
  sed 's/^author_tool=agy$/author_tool=claude/; s/^author_seat=agy:default$/author_seat=claude:default/' \
    "$body_file" > "$body_file.spoof"
  mv "$body_file.spoof" "$body_file"
  rc=0
  out=$(PATH="$dir/fakebin:$BASE_PATH" FM_HOME="$home" FM_MOCK_DIR="$dir" FM_MOCK_BODY="$body_file" \
    bash "$PR_AUTHOR" verify "$URL" --expected-head "$HEAD_A" --check-review 2>&1) || rc=$?
  expect_code 1 "$rc" "verify --check-review must refuse spoofed PR body"
  assert_contains "$out" "but the cross-host PR author record names claude" "refusal did not catch PR body spoof"

  # Record refuses to write a claim that contradicts an AI commit author on the live commit.
  printf '## Intent\nClean body.\n' > "$body_file"
  setup_github_mock "$dir" "$HEAD_A" "$body_file" "Claude" "noreply@anthropic.com"
  rc=0
  out=$(PATH="$dir/fakebin:$BASE_PATH" FM_HOME="$home" FM_MOCK_DIR="$dir" FM_MOCK_BODY="$body_file" \
    bash "$PR_AUTHOR" record "$URL" --tool codex --model gpt-5.4 --seat codex:default 2>&1) || rc=$?
  expect_code 1 "$rc" "record must refuse contradicting AI commit author"
  assert_contains "$out" 'identifies tool "claude", contradicting' "record refusal did not catch AI commit contradiction"
  assert_no_grep "pr edit" "$dir/gh.log" "record edited PR body despite commit contradiction"
  pass 'fm-pr-author record and verify round-trip cleanly on GitHub and reject spoofing'
}

test_gitlab_and_forgejo_record_and_verify() {
  local dir="$TMP_ROOT/other-forges" home gl_body fj_body out rc=0
  home="$dir/home"
  mkdir -p "$home/data" "$dir/fakebin"
  ln -sf "$JQ_BIN" "$dir/fakebin/jq"
  gl_body="$dir/gl-body.md"
  fj_body="$dir/fj-body.md"
  printf 'GitLab MR body.\n' > "$gl_body"
  printf 'Forgejo PR body.\n' > "$fj_body"

  cat > "$dir/fakebin/glab" <<'SH'
#!/usr/bin/env bash
set -eu
case "${1:-} ${2:-}" in
  "mr view")
    jq -Rn --arg sha "$FM_MOCK_HEAD" --rawfile desc "$FM_MOCK_GL_BODY" \
      '{sha: $sha, description: $desc}'
    ;;
  "mr update")
    shift 2
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --description) printf '%s\n' "$2" > "$FM_MOCK_GL_BODY"; shift 2 ;;
        *) shift ;;
      esac
    done
    ;;
  "api projects/"*)
    if [ -n "${FM_MOCK_COMMIT:-}" ]; then cat "$FM_MOCK_COMMIT"; exit 0; fi
    jq -n --arg id "$FM_MOCK_HEAD" '{id: $id, author_name: "Alex Example", author_email: "alex@example.invalid", message: "feat: gl"}'
    ;;
  *) exit 2 ;;
esac
SH
  chmod +x "$dir/fakebin/glab"

  cat > "$dir/fakebin/tea" <<'SH'
#!/usr/bin/env bash
set -eu
case "${1:-} ${2:-}" in
  "login list")
    printf '[{"name":"fm-fixture","url":"https://forgejo.example"}]\n'
    ;;
  "api --login")
    if printf '%s' "$*" | grep -q '/git/commits/'; then
      if [ -n "${FM_MOCK_COMMIT:-}" ]; then cat "$FM_MOCK_COMMIT"; exit 0; fi
      jq -n --arg sha "$FM_MOCK_HEAD" '{sha: $sha, commit: {author: {name: "Alex Example", email: "alex@example.invalid"}, message: "feat: fj"}}'
    elif printf '%s' "$*" | grep -q -- '-X PATCH'; then
      body_val=
      prev=
      for a in "$@"; do
        if [ "$prev" = "-f" ]; then body_val=${a#body=}; fi
        prev=$a
      done
      printf '%s\n' "$body_val" > "$FM_MOCK_FJ_BODY"
      jq -Rn --arg body "$body_val" '{body: $body}'
    else
      jq -Rn --arg sha "$FM_MOCK_HEAD" --rawfile body "$FM_MOCK_FJ_BODY" \
        '{head: {sha: $sha}, body: $body}'
    fi
    ;;
  *) exit 2 ;;
esac
SH
  chmod +x "$dir/fakebin/tea"

  # GitLab record + verify
  out=$(PATH="$dir/fakebin:$BASE_PATH" FM_HOME="$home" FM_MOCK_HEAD="$HEAD_A" FM_MOCK_GL_BODY="$gl_body" \
    bash "$PR_AUTHOR" record "$MR_URL" --tool agy --model gemini-neon-high --seat agy:default 2>&1) || rc=$?
  expect_code 0 "$rc" "GitLab record should succeed: $out"
  rc=0
  out=$(PATH="$dir/fakebin:$BASE_PATH" FM_HOME="$home" FM_MOCK_HEAD="$HEAD_A" FM_MOCK_GL_BODY="$gl_body" \
    bash "$PR_AUTHOR" verify "$MR_URL" --expected-head "$HEAD_A" 2>&1) || rc=$?
  expect_code 0 "$rc" "GitLab verify should succeed: $out"
  assert_contains "$out" "author_tool=agy" "GitLab verify missing author_tool"

  check_author_messages "$MR_URL" "$gl_body"
  # Forgejo record + verify
  rc=0
  out=$(PATH="$dir/fakebin:$BASE_PATH" FM_HOME="$home" FM_MOCK_HEAD="$HEAD_A" FM_MOCK_FJ_BODY="$fj_body" \
    bash "$PR_AUTHOR" record "$FJ_URL" --tool agy --model gemini-neon-high --seat agy:default 2>&1) || rc=$?
  expect_code 0 "$rc" "Forgejo record should succeed: $out"
  rc=0
  out=$(PATH="$dir/fakebin:$BASE_PATH" FM_HOME="$home" FM_MOCK_HEAD="$HEAD_A" FM_MOCK_FJ_BODY="$fj_body" \
    bash "$PR_AUTHOR" verify "$FJ_URL" --expected-head "$HEAD_A" 2>&1) || rc=$?
  expect_code 0 "$rc" "Forgejo verify should succeed: $out"
  check_author_messages "$FJ_URL" "$fj_body"
  assert_contains "$out" "author_seat=agy:default" "Forgejo verify missing author_seat"

  pass 'fm-pr-author record and verify work across GitLab and Forgejo too'
}

test_seat_redaction_path_rejection_removed_flags_meta_fail_closed_and_record_file() {
  local dir="$TMP_ROOT/r4-r5-r8-r10" home fake_home wt head body_file rec_file out rc=0
  home="$dir/home"
  fake_home="$dir/fake-home"
  wt="$dir/wt"
  mkdir -p "$home/state" "$home/data" "$home/config" "$fake_home/.claude"
  fm_git_init_commit "$wt"
  head=$(git -C "$wt" rev-parse HEAD)
  body_file="$dir/pr-body.md"
  printf '## Summary\nPrivacy check.\n' > "$body_file"
  setup_github_mock "$dir" "$head" "$body_file" "Alex Example" "alex@example.invalid"

  # R4: --meta with local path account redacts to claude:acct-<12hex> in format and record,
  # never leaking path or username into PR body or stdout, and verify --meta matches it!
  fm_write_meta "$home/state/task-path.meta" kind=ship harness=claude model=claude-opus \
    account=/Users/private-user/.claude-work
  out=$(FM_HOME="$home" bash "$PR_AUTHOR" format --meta "$home/state/task-path.meta" --worktree "$wt" 2>&1) || rc=$?
  expect_code 0 "$rc" "R4 format from path-account meta should succeed: $out"
  case "$out" in
    *private-user*|*claude-work*|*"author_seat=claude:/"*) fail "R4: format leaked local path: $out" ;;
  esac
  assert_contains "$out" "author_seat=claude:acct-" "R4: format did not redact path seat to acct-<12hex>"

  rc=0
  out=$(PATH="$dir/fakebin:$BASE_PATH" FM_HOME="$home" FM_MOCK_DIR="$dir" FM_MOCK_BODY="$body_file" \
    bash "$PR_AUTHOR" record "$URL" --meta "$home/state/task-path.meta" 2>&1) || rc=$?
  expect_code 0 "$rc" "R4 record from path-account meta should succeed: $out"
  assert_no_grep 'private-user' "$body_file" "R4: PR body leaked private username"
  assert_no_grep 'claude-work' "$body_file" "R4: PR body leaked private dir name"
  grep -qE '^author_seat=claude:acct-[0-9a-f]{12}$' "$body_file" || fail "R4: PR body missing redacted seat"

  rc=0
  out=$(PATH="$dir/fakebin:$BASE_PATH" FM_HOME="$home" FM_MOCK_DIR="$dir" FM_MOCK_BODY="$body_file" \
    bash "$PR_AUTHOR" verify "$URL" --expected-head "$head" --meta "$home/state/task-path.meta" 2>&1) || rc=$?
  expect_code 0 "$rc" "R4 verify --meta should match local path meta against redacted PR body seat: $out"

  # R4: explicit paths remain hashed even with ordinary configured.
  printf 'ordinary\n' > "$home/config/claude-accounts"
  fm_write_meta "$home/state/task-ord.meta" kind=ship harness=claude model=claude-opus \
    "account=$fake_home/.claude"
  rc=0
  out=$(HOME="$fake_home" FM_HOME="$home" bash "$PR_AUTHOR" format --meta "$home/state/task-ord.meta" --worktree "$wt" 2>&1) || rc=$?
  expect_code 0 "$rc" "R4 format with explicit path should succeed: $out"
  assert_contains "$out" "author_seat=claude:acct-" "R4: expected hashed path"

  # R4: explicit raw paths (/, ~, \) in --seat are refused by format and record before any forge call.
  for bad_seat in 'claude:/Users/private-user/.claude' 'claude:~/.claude' 'claude:C:\Users\alice\.claude'; do
    rc=0
    out=$(bash "$PR_AUTHOR" format --head "$head" --tool claude --model claude-opus --seat "$bad_seat" \
      --commit-author-name "Alex Example" --commit-author-email "alex@example.invalid" 2>&1) || rc=$?
    expect_code 1 "$rc" "R4 format must reject raw path --seat $bad_seat"
    case "$out" in *"$bad_seat"*) fail "format exposed a rejected path" ;; esac
    assert_contains "$out" "must not contain a local path" "R4 format refusal did not name local path"

    : > "$dir/gh.log"
    rc=0
    out=$(PATH="$dir/fakebin:$BASE_PATH" FM_HOME="$home" FM_MOCK_DIR="$dir" FM_MOCK_BODY="$body_file" \
      bash "$PR_AUTHOR" record "$URL" --tool claude --model claude-opus --seat "$bad_seat" 2>&1) || rc=$?
    expect_code 1 "$rc" "R4 record must reject raw path --seat $bad_seat"
    case "$out" in *"$bad_seat"*) fail "record exposed a rejected path" ;; esac
    [ ! -s "$dir/gh.log" ] || fail "R4 record called gh despite raw path --seat $bad_seat"
  done

  # R10: --host and --task-id are rejected with exit 2.
  for dropped_flag in --host --task-id; do
    rc=0
    out=$(bash "$PR_AUTHOR" format --head "$head" --tool agy --model gemini-neon-high --seat agy:default \
      --commit-author-name "Alex Example" --commit-author-email "alex@example.invalid" \
      "$dropped_flag" some-val 2>&1) || rc=$?
    expect_code 2 "$rc" "R10 format must reject dropped flag $dropped_flag"
    assert_contains "$out" "unexpected argument: $dropped_flag" "R10 refusal did not name $dropped_flag"
  done

  # R5: verify --meta <missing/symlink/unreadable> fails closed before any forge call.
  : > "$dir/gh.log"
  rc=0
  out=$(PATH="$dir/fakebin:$BASE_PATH" FM_HOME="$home" FM_MOCK_DIR="$dir" FM_MOCK_BODY="$body_file" \
    bash "$PR_AUTHOR" verify "$URL" --meta "$home/state/missing.meta" 2>&1) || rc=$?
  expect_code 1 "$rc" "R5 verify must fail closed on missing --meta"
  assert_contains "$out" "is missing or not a readable regular file" "R5 refusal mismatch"
  [ ! -s "$dir/gh.log" ] || fail "R5 verify called gh despite missing --meta"

  ln -s "$home/state/task-path.meta" "$home/state/symlink.meta"
  : > "$dir/gh.log"
  rc=0
  out=$(PATH="$dir/fakebin:$BASE_PATH" FM_HOME="$home" FM_MOCK_DIR="$dir" FM_MOCK_BODY="$body_file" \
    bash "$PR_AUTHOR" verify "$URL" --meta "$home/state/symlink.meta" 2>&1) || rc=$?
  expect_code 1 "$rc" "R5 verify must fail closed on symlink --meta"
  [ ! -s "$dir/gh.log" ] || fail "R5 verify called gh despite symlink --meta"

  # R8: upsert-body --record-file accepts a standalone record and rejects stray prose outside the block.
  rec_file="$dir/standalone.rec"
  bash "$PR_AUTHOR" format --head "$head" --tool agy --model gemini-neon-high --seat agy:default \
    --commit-author-name "Alex Example" --commit-author-email "alex@example.invalid" > "$rec_file"
  local option
  cp "$body_file" "$dir/original-body"
  for option in --meta --tool --model --seat --worktree --head --commit-author-name --commit-author-email; do
    rc=0
    out=$(bash "$PR_AUTHOR" upsert-body "$body_file" --record-file "$rec_file" "$option" claude:/accounts/work-a 2>&1) || rc=$?
    expect_code 2 "$rc" "record file ignored $option"
    cmp -s "$body_file" "$dir/original-body" || fail "mixed $option changed the body"
    rc=0
    out=$(bash "$PR_AUTHOR" upsert-body "$body_file" "$option" claude:/accounts/work-a --record-file "$rec_file" 2>&1) || rc=$?
    expect_code 2 "$rc" "record file ignored preceding $option"
    cmp -s "$body_file" "$dir/original-body" || fail "preceding $option changed the body"
  done
  rc=0
  out=$(bash "$PR_AUTHOR" upsert-body "$body_file" --record-file "$rec_file" 2>&1) || rc=$?
  expect_code 0 "$rc" "R8 standalone --record-file should succeed: $out"
  assert_grep 'author_tool=agy' "$body_file" "R8 standalone --record-file did not upsert block"

  printf 'Stray prose outside block\n' > "$dir/dirty.rec"
  cat "$rec_file" >> "$dir/dirty.rec"
  rc=0
  out=$(bash "$PR_AUTHOR" upsert-body "$body_file" --record-file "$dir/dirty.rec" 2>&1) || rc=$?
  expect_code 1 "$rc" "R8 --record-file with stray prose outside block must refuse"
  assert_contains "$out" "must contain only a standalone" "R8 refusal did not explain standalone requirement"
  assert_no_grep 'Stray prose outside block' "$body_file" "R8 dirty record file mutated body"

  pass 'fm-pr-author enforces R4 seat redaction/path rejection, R10 flag removal, R5 fail-closed meta, and R8 standalone record-file'
}

fm_test_run test_format_from_meta_and_worktree \
  test_upsert_body_appends_and_replaces_idempotently \
  test_github_record_and_verify_roundtrip_and_spoofing_rejection \
  test_gitlab_and_forgejo_record_and_verify \
  test_seat_redaction_path_rejection_removed_flags_meta_fail_closed_and_record_file
