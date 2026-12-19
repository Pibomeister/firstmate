#!/usr/bin/env bash
# Tests for bin/fm-pr-author.sh: formatting, upserting, recording, and
# verifying cross-host fm-author-record-v1 PR provenance blocks against live
# commits and saved review files.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
fm_git_identity "Eduardo Picazo" "edy7picazo@gmail.com"

PR_AUTHOR="$ROOT/bin/fm-pr-author.sh"
TMP_ROOT=$(fm_test_tmproot fm-pr-author)
BASE_PATH=$PATH
JQ_BIN=$(command -v jq) || fail "tests/fm-pr-author.test.sh requires jq on PATH"

URL=https://github.com/Pibomeister/firstmate/pull/531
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

test_format_from_meta_and_worktree() {
  local dir="$TMP_ROOT/format-meta" wt head out rc=0
  mkdir -p "$dir/state"
  wt="$dir/wt"
  fm_git_init_commit "$wt"
  head=$(git -C "$wt" rev-parse HEAD)
  fm_write_meta "$dir/state/task-1.meta" kind=ship harness=agy model=gemini-neon-high account=default

  out=$(bash "$PR_AUTHOR" format --meta "$dir/state/task-1.meta" --worktree "$wt" \
    --host beelink --task-id fm-author-record-1218 2>&1) || rc=$?
  expect_code 0 "$rc" "format from meta+worktree should succeed: $out"
  assert_contains "$out" "format=fm-author-record-v1" "missing format line"
  assert_contains "$out" "head=$head" "missing head sha"
  assert_contains "$out" "author_tool=agy" "missing author_tool"
  assert_contains "$out" "author_model=gemini-neon-high" "missing author_model"
  assert_contains "$out" "author_seat=agy:default" "missing author_seat"
  assert_contains "$out" "commit_author_name=Eduardo Picazo" "missing commit_author_name"
  assert_contains "$out" "commit_author_email=edy7picazo@gmail.com" "missing commit_author_email"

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
    --commit-author-name "Eduardo Picazo" --commit-author-email "edy7picazo@gmail.com" 2>&1) || rc=$?
  expect_code 0 "$rc" "first upsert-body should succeed: $out"
  assert_grep "Cross-host author proof." "$body_file" "upsert dropped PR prose"
  assert_grep "head=$HEAD_A" "$body_file" "upsert did not write HEAD_A"

  rc=0
  out=$(bash "$PR_AUTHOR" upsert-body "$body_file" \
    --head "$HEAD_B" --tool agy --model gemini-neon-high --seat agy:default \
    --commit-author-name "Eduardo Picazo" --commit-author-email "edy7picazo@gmail.com" 2>&1) || rc=$?
  expect_code 0 "$rc" "second upsert-body should succeed: $out"
  assert_grep "head=$HEAD_B" "$body_file" "second upsert did not replace head"
  assert_no_grep "head=$HEAD_A" "$body_file" "second upsert left stale head"
  count=$(grep -c '^<!-- fm-author-record-v1$' "$body_file")
  expect_code 1 "$count" "expected exactly one fm-author-record-v1 block"
  pass 'fm-pr-author upsert-body appends once and replaces cleanly in place'
}

test_github_record_and_verify_roundtrip_and_spoofing_rejection() {
  local dir="$TMP_ROOT/gh-roundtrip" home body_file out rc=0
  home="$dir/home"
  mkdir -p "$home/data" "$home/state"
  body_file="$dir/pr-body.md"
  printf '## Intent\nBuilt on Beelink.\n' > "$body_file"
  setup_github_mock "$dir" "$HEAD_A" "$body_file" "Eduardo Picazo" "edy7picazo@gmail.com"

  # Record stamps the PR body on GitHub.
  out=$(PATH="$dir/fakebin:$BASE_PATH" FM_HOME="$home" FM_MOCK_DIR="$dir" FM_MOCK_BODY="$body_file" \
    bash "$PR_AUTHOR" record "$URL" \
    --tool agy --model gemini-neon-high --seat agy:default --host beelink 2>&1) || rc=$?
  expect_code 0 "$rc" "record should succeed: $out"
  assert_contains "$out" "recorded: fm-author-record-v1 on $URL" "record confirmation missing"
  assert_grep "Built on Beelink." "$body_file" "record dropped human PR body prose"
  assert_grep "author_tool=agy" "$body_file" "record did not write author_tool"

  # Verify without --check-review succeeds and prints machine-readable fields.
  rc=0
  out=$(PATH="$dir/fakebin:$BASE_PATH" FM_HOME="$home" FM_MOCK_DIR="$dir" FM_MOCK_BODY="$body_file" \
    bash "$PR_AUTHOR" verify "$URL" --expected-head "$HEAD_A" 2>&1) || rc=$?
  expect_code 0 "$rc" "verify should succeed: $out"
  assert_contains "$out" "author_tool=agy" "verify output missing author_tool"
  assert_contains "$out" "author_model=gemini-neon-high" "verify output missing author_model"
  assert_contains "$out" "commit_author_email=edy7picazo@gmail.com" "verify output missing commit_author_email"

  # Verify with --check-review MUST refuse without a saved review file (never trust PR body alone).
  rc=0
  out=$(PATH="$dir/fakebin:$BASE_PATH" FM_HOME="$home" FM_MOCK_DIR="$dir" FM_MOCK_BODY="$body_file" \
    bash "$PR_AUTHOR" verify "$URL" --expected-head "$HEAD_A" --check-review 2>&1) || rc=$?
  expect_code 1 "$rc" "verify --check-review must refuse without a saved review file"
  assert_contains "$out" "no exact-head non-author review file exists" "refusal did not name missing review file"

  # Save a matching cross-host review file -> verify --check-review passes!
  fm_test_review_file "$home" "$URL" "$HEAD_A" \
    tool=codex model=gpt-5.4 seat=codex:m4 \
    author_tool=agy author_model=gemini-neon-high author_seat=agy:default \
    "commit_author_name=Eduardo Picazo" "commit_author_email=edy7picazo@gmail.com" >/dev/null
  rc=0
  out=$(PATH="$dir/fakebin:$BASE_PATH" FM_HOME="$home" FM_MOCK_DIR="$dir" FM_MOCK_BODY="$body_file" \
    bash "$PR_AUTHOR" verify "$URL" --expected-head "$HEAD_A" --check-review 2>&1) || rc=$?
  expect_code 0 "$rc" "verify --check-review should pass with saved review file: $out"
  assert_contains "$out" "review_proof=cross-host review file" "verify output missing review_proof"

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
    jq -n --arg id "$FM_MOCK_HEAD" '{id: $id, author_name: "Eduardo Picazo", author_email: "edy7picazo@gmail.com", message: "feat: gl"}'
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
      jq -n --arg sha "$FM_MOCK_HEAD" '{sha: $sha, commit: {author: {name: "Eduardo Picazo", email: "edy7picazo@gmail.com"}, message: "feat: fj"}}'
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

  # Forgejo record + verify
  rc=0
  out=$(PATH="$dir/fakebin:$BASE_PATH" FM_HOME="$home" FM_MOCK_HEAD="$HEAD_A" FM_MOCK_FJ_BODY="$fj_body" \
    bash "$PR_AUTHOR" record "$FJ_URL" --tool agy --model gemini-neon-high --seat agy:default 2>&1) || rc=$?
  expect_code 0 "$rc" "Forgejo record should succeed: $out"
  rc=0
  out=$(PATH="$dir/fakebin:$BASE_PATH" FM_HOME="$home" FM_MOCK_HEAD="$HEAD_A" FM_MOCK_FJ_BODY="$fj_body" \
    bash "$PR_AUTHOR" verify "$FJ_URL" --expected-head "$HEAD_A" 2>&1) || rc=$?
  expect_code 0 "$rc" "Forgejo verify should succeed: $out"
  assert_contains "$out" "author_seat=agy:default" "Forgejo verify missing author_seat"

  pass 'fm-pr-author record and verify work across GitLab and Forgejo too'
}

fm_test_run test_format_from_meta_and_worktree \
  test_upsert_body_appends_and_replaces_idempotently \
  test_github_record_and_verify_roundtrip_and_spoofing_rejection \
  test_gitlab_and_forgejo_record_and_verify
