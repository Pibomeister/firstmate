#!/usr/bin/env bash
# Tests for bin/fm-review-file-lib.sh: no merge without an exact-head
# non-author review, proven only by a review file saved for that head.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-review-file-lib)
URL=https://github.com/Example/Repo/pull/12
HEAD_A=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
HEAD_B=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb

make_home() {  # <name> [extra meta line ...]
  local home="$TMP_ROOT/$1"
  shift
  mkdir -p "$home/state" "$home/data"
  fm_write_meta "$home/state/task-r.meta" kind=ship mode=no-mistakes "${FM_TEST_AUTHOR_META[@]}" "$@"
  printf '%s\n' "$home"
}

# Run the check in a fresh shell, as a merge script would, and print the
# refusal or the proof on one line after the exit status.
check() {  # <home> <target> <head>
  FM_HOME="$1" bash -c '
    . "$1/bin/fm-pr-lib.sh" && . "$1/bin/fm-review-file-lib.sh" || exit 9
    if fm_review_file_check "$2" "$3" "$4"; then
      printf "ok %s\n" "$FM_REVIEW_FILE_PROOF"
    else
      printf "refused %s\n" "$FM_REVIEW_FILE_REFUSAL"
      exit 1
    fi' _ "$ROOT" "$2" "$3" "$1/state/task-r.meta"
}

expect_refused() {  # <label> <pattern> <home> <target> <head>
  local label=$1 pattern=$2 out rc=0
  shift 2
  out=$(check "$@") || rc=$?
  expect_code 1 "$rc" "$label: the check should refuse ($out)"
  assert_contains "$out" "$pattern" "$label: the refusal should name the missing requirement"
}

expect_ok() {  # <label> <home> <target> <head>
  local label=$1 out rc=0
  shift
  out=$(check "$@") || rc=$?
  expect_code 0 "$rc" "$label: the check should pass ($out)"
}

test_approving_non_author_file_passes() {
  local home
  home=$(make_home approve)
  fm_test_review_file "$home" "$URL" "$HEAD_A" >/dev/null || fail 'approve: could not write the review file'
  expect_ok approve "$home" "$URL" "$HEAD_A"
  fm_test_review_file "$home" "$URL" "$HEAD_B" verdict=APPROVE-WITH-NONBLOCKING >/dev/null
  expect_ok approve-nonblocking "$home" "$URL" "$HEAD_B"
  pass 'an approving review file from another model and seat at the exact head passes'
}

test_missing_file_refuses() {
  local home
  home=$(make_home missing)
  expect_refused missing 'no exact-head non-author review file exists' "$home" "$URL" "$HEAD_A"
  pass 'a merge with no review file is refused and the refusal names the missing file'
}

test_other_head_refuses() {
  local home path
  home=$(make_home other-head)
  fm_test_review_file "$home" "$URL" "$HEAD_A" >/dev/null
  # A review of another head never stands for this head.
  expect_refused other-head-path 'no exact-head non-author review file exists' "$home" "$URL" "$HEAD_B"
  # A file saved under this head that names another head is refused too.
  path=$(fm_test_review_file "$home" "$URL" "$HEAD_B" "head=$HEAD_A")
  [ -f "$path" ] || fail 'other-head: the review file was not written'
  expect_refused other-head-field "not the merge's expected head $HEAD_B" "$home" "$URL" "$HEAD_B"
  pass 'a review of another head does not authorize the merge head'
}

test_same_model_or_seat_refuses() {
  local home
  home=$(make_home same-model)
  fm_test_review_file "$home" "$URL" "$HEAD_A" model=CLAUDE-test-author tool=claude seat=claude:other >/dev/null
  expect_refused same-model "is the author's model" "$home" "$URL" "$HEAD_A"
  home=$(make_home same-seat)
  fm_test_review_file "$home" "$URL" "$HEAD_A" model=claude-other tool=claude seat=claude:default >/dev/null
  expect_refused same-seat "is the author's seat" "$home" "$URL" "$HEAD_A"
  # The author's seat includes the account the task record names.
  home=$(make_home same-account account=/accounts/charlie)
  fm_test_review_file "$home" "$URL" "$HEAD_A" author_seat=claude:/accounts/charlie \
    model=claude-other tool=claude seat=claude:/accounts/charlie >/dev/null
  expect_refused same-account "is the author's seat" "$home" "$URL" "$HEAD_A"
  home=$(make_home other-account account=/accounts/charlie)
  fm_test_review_file "$home" "$URL" "$HEAD_A" author_seat=claude:/accounts/charlie \
    model=claude-other tool=claude seat=claude:/accounts/personal >/dev/null
  expect_ok other-account "$home" "$URL" "$HEAD_A"
  pass 'a reviewer with the author model or the author seat is refused'
}

test_author_fields_must_match_the_task_record() {
  local home
  home=$(make_home author-model)
  fm_test_review_file "$home" "$URL" "$HEAD_A" author_model=gpt-test-reviewer >/dev/null
  expect_refused author-model 'but the task record names claude-test-author' "$home" "$URL" "$HEAD_A"
  home=$(make_home author-seat)
  fm_test_review_file "$home" "$URL" "$HEAD_A" author_seat=claude:elsewhere >/dev/null
  expect_refused author-seat 'but the task record names claude:default' "$home" "$URL" "$HEAD_A"
  home=$(make_home author-tool)
  fm_test_review_file "$home" "$URL" "$HEAD_A" author_tool=codex >/dev/null
  expect_refused author-tool 'but the task record names claude' "$home" "$URL" "$HEAD_A"
  # A record that names no harness cannot name the author at all.
  home="$TMP_ROOT/no-harness"
  mkdir -p "$home/state"
  fm_write_meta "$home/state/task-r.meta" kind=ship model=claude-test-author
  fm_test_review_file "$home" "$URL" "$HEAD_A" >/dev/null
  expect_refused no-harness 'names no author harness' "$home" "$URL" "$HEAD_A"
  pass 'the review file must name the author the task record names'
}

test_block_and_malformed_files_refuse() {
  local home path
  home=$(make_home block)
  fm_test_review_file "$home" "$URL" "$HEAD_A" verdict=BLOCK >/dev/null
  expect_refused block 'says BLOCK' "$home" "$URL" "$HEAD_A"
  home=$(make_home malformed)
  fm_test_review_file "$home" "$URL" "$HEAD_A" -verdict >/dev/null
  expect_refused no-verdict 'names no verdict' "$home" "$URL" "$HEAD_A"
  fm_test_review_file "$home" "$URL" "$HEAD_A" verdict=LGTM >/dev/null
  expect_refused bad-verdict 'has verdict "LGTM"' "$home" "$URL" "$HEAD_A"
  fm_test_review_file "$home" "$URL" "$HEAD_A" format=v0 >/dev/null
  expect_refused bad-format 'is format "v0"' "$home" "$URL" "$HEAD_A"
  path=$(fm_test_review_file "$home" "$URL" "$HEAD_A")
  printf 'model=claude-test-author\n' >> "$path"
  expect_refused twice 'names model twice' "$home" "$URL" "$HEAD_A"
  path=$(fm_test_review_file "$home" "$URL" "$HEAD_A")
  printf 'looks fine to me\n' >> "$path"
  expect_refused not-kv 'not key=value' "$home" "$URL" "$HEAD_A"
  fm_test_review_file "$home" "$URL" "$HEAD_A" model=default >/dev/null
  expect_refused default-reviewer 'no concrete reviewer model' "$home" "$URL" "$HEAD_A"
  fm_test_review_file "$home" "$URL" "$HEAD_A" target=https://github.com/example/other/pull/12 >/dev/null
  expect_refused other-target 'reviewed target' "$home" "$URL" "$HEAD_A"
  path=$(fm_test_review_file "$home" "$URL" "$HEAD_A")
  mv "$path" "$path.real"
  ln -s "$path.real" "$path"
  expect_refused symlink 'not a readable regular file' "$home" "$URL" "$HEAD_A"
  pass 'a BLOCK, malformed, other-target, or linked review file refuses the merge'
}

test_local_target_uses_its_own_path() {
  local home
  home=$(make_home local)
  expect_refused local-missing 'no exact-head non-author review file exists' "$home" local:task-r "$HEAD_A"
  fm_test_review_file "$home" local:task-r "$HEAD_A" >/dev/null
  expect_ok local "$home" local:task-r "$HEAD_A"
  # A pull request's review does not stand for a local landing, or the reverse.
  expect_refused local-not-pr 'no exact-head non-author review file exists' "$home" "$URL" "$HEAD_A"
  pass 'a local landing reads its review file from the task path'
}

test_unnamed_author_model_needs_another_tool() {
  local home
  # The spawn records model=default when no model was chosen, so the record
  # does not say which model wrote the head.
  for model in model=default ''; do
    home="$TMP_ROOT/unnamed-model${model:+-$model}"
    mkdir -p "$home/state"
    fm_write_meta "$home/state/task-r.meta" kind=ship harness=claude ${model:+"$model"}
    # The file's own claim about the author's model is not trusted, so a
    # reviewer on the author's tool is refused even on another seat.
    fm_test_review_file "$home" "$URL" "$HEAD_A" tool=claude model=claude-opus seat=claude:other \
      author_model=claude-sonnet >/dev/null
    expect_refused "unnamed-model-same-tool${model:+-$model}" 'a reviewer on another tool than the author' \
      "$home" "$URL" "$HEAD_A"
    fm_test_review_file "$home" "$URL" "$HEAD_A" tool=CLAUDE model=claude-opus seat=claude:other \
      author_model=default >/dev/null
    expect_refused "unnamed-model-same-tool-case${model:+-$model}" 'a reviewer on another tool than the author' \
      "$home" "$URL" "$HEAD_A"
    # A reviewer on another tool proves the head.
    fm_test_review_file "$home" "$URL" "$HEAD_A" tool=codex model=gpt-test-reviewer seat=codex:default \
      author_model=claude-sonnet >/dev/null
    expect_ok "unnamed-model-other-tool${model:+-$model}" "$home" "$URL" "$HEAD_A"
  done
  pass 'with no author model in the task record, only a reviewer on another tool proves the head'
}

test_malformed_reviewer_seat_refuses() {
  local home seat
  home=$(make_home malformed-seat)
  for seat in codex 'codex:' ':personal' 'codex: ' 'co dex:personal'; do
    fm_test_review_file "$home" "$URL" "$HEAD_A" "seat=$seat" >/dev/null
    expect_refused "malformed-seat-$seat" 'which is not <harness>:<account>' "$home" "$URL" "$HEAD_A"
  done
  pass 'a reviewer seat outside the <harness>:<account> form refuses the merge'
}

test_blank_identity_value_refuses() {
  local home key
  home=$(make_home blank-value)
  for key in format target head tool model seat author_tool author_model author_seat verdict; do
    fm_test_review_file "$home" "$URL" "$HEAD_A" "$key=   " >/dev/null
    expect_refused "blank-$key" "names an empty $key" "$home" "$URL" "$HEAD_A"
  done
  pass 'a review file with a blank or space-only required value refuses the merge'
}

check_cross_host() {  # <home> <target> <head> <pr-body> <commit-sha> <commit-name> <commit-email> [commit-msg] [meta]
  FM_HOME="$1" bash -c '
    . "$1/bin/fm-pr-lib.sh" && . "$1/bin/fm-review-file-lib.sh" || exit 9
    if fm_review_file_check_cross_host "$2" "$3" "$4" "$5" "$6" "$7" "${8-}" "${9-}"; then
      printf "ok %s\n" "$FM_REVIEW_FILE_PROOF"
    else
      printf "refused %s\n" "$FM_REVIEW_FILE_REFUSAL"
      exit 1
    fi' _ "$ROOT" "$2" "$3" "$4" "$5" "$6" "$7" "${8-}" "${9-}"
}

make_author_block() {  # <head> <tool> <model> <seat> <commit-name> <commit-email>
  bash -c '
    . "$1/bin/fm-pr-lib.sh" && . "$1/bin/fm-review-file-lib.sh" || exit 9
    fm_author_record_format "$2" "$3" "$4" "$5" "$6" "$7"' \
    _ "$ROOT" "$1" "$2" "$3" "$4" "$5" "$6"
}

expect_cross_host_refused() {  # <label> <pattern> <check_cross_host args...>
  local label=$1 pattern=$2 out rc=0
  shift 2
  out=$(check_cross_host "$@") || rc=$?
  expect_code 1 "$rc" "$label: cross-host check should refuse ($out)"
  assert_contains "$out" "$pattern" "$label: refusal did not match expected reason"
}

expect_cross_host_ok() {  # <label> <check_cross_host args...>
  local label=$1 out rc=0
  shift
  out=$(check_cross_host "$@") || rc=$?
  expect_code 0 "$rc" "$label: cross-host check should pass ($out)"
}

test_cross_host_three_way_proof_passes_without_local_meta() {
  local home="$TMP_ROOT/cross-host-ok" block body crlf_body
  mkdir -p "$home/data"
  block=$(make_author_block "$HEAD_A" agy gemini-neon-high agy:default \
    "Alex Example" "alex@example.invalid") \
    || fail 'cross-host-ok: fm_author_record_format failed'
  body=$'## Summary\nCross-host PR.\n\n'"$block"
  fm_test_review_file "$home" "$URL" "$HEAD_A" \
    tool=codex model=gpt-5.4 seat=codex:m4 \
    author_tool=agy author_model=gemini-neon-high author_seat=agy:default \
    "commit_author_name=Alex Example" "commit_author_email=ALEX@EXAMPLE.INVALID" >/dev/null
  expect_cross_host_ok cross-host-ok "$home" "$URL" "$HEAD_A" "$body" \
    "$HEAD_A" "Alex Example" "alex@example.invalid" "feat: cross-host change"
  # CRLF PR bodies (as GitHub API returns) also verify cleanly.
  crlf_body=$(printf '%s\n' "$body" | sed 's/$/\r/')
  expect_cross_host_ok cross-host-crlf "$home" "$URL" "$HEAD_A" "$crlf_body" \
    "$HEAD_A" "Alex Example" "alex@example.invalid"
  # APPROVE-WITH-NONBLOCKING also passes.
  fm_test_review_file "$home" "$URL" "$HEAD_A" \
    verdict=APPROVE-WITH-NONBLOCKING \
    tool=codex model=gpt-5.4 seat=codex:m4 \
    author_tool=agy author_model=gemini-neon-high author_seat=agy:default \
    "commit_author_name=Alex Example" "commit_author_email=alex@example.invalid" >/dev/null
  expect_cross_host_ok cross-host-nonblocking "$home" "$URL" "$HEAD_A" "$body" \
    "$HEAD_A" "Alex Example" "alex@example.invalid"
  pass 'cross-host three-way verification passes without a local task record'
}

test_cross_host_never_trusts_pr_body_alone() {
  local home="$TMP_ROOT/cross-host-body-only" block body
  mkdir -p "$home/data"
  block=$(make_author_block "$HEAD_A" agy gemini-neon-high agy:default \
    "Alex Example" "alex@example.invalid")
  body=$'PR description\n\n'"$block"
  # No saved review file: PR body alone must refuse.
  expect_cross_host_refused no-review-file 'no exact-head non-author review file exists' \
    "$home" "$URL" "$HEAD_A" "$body" "$HEAD_A" "Alex Example" "alex@example.invalid"
  # Saved review file missing commit_author_name/commit_author_email must refuse.
  fm_test_review_file "$home" "$URL" "$HEAD_A" \
    tool=codex model=gpt-5.4 seat=codex:m4 \
    author_tool=agy author_model=gemini-neon-high author_seat=agy:default >/dev/null
  expect_cross_host_refused review-missing-commit-name 'names no commit_author_name' \
    "$home" "$URL" "$HEAD_A" "$body" "$HEAD_A" "Alex Example" "alex@example.invalid"
  fm_test_review_file "$home" "$URL" "$HEAD_A" \
    tool=codex model=gpt-5.4 seat=codex:m4 \
    author_tool=agy author_model=gemini-neon-high author_seat=agy:default \
    "commit_author_name=Alex Example" >/dev/null
  expect_cross_host_refused review-missing-commit-email 'names no commit_author_email' \
    "$home" "$URL" "$HEAD_A" "$body" "$HEAD_A" "Alex Example" "alex@example.invalid"
  pass 'cross-host verification never trusts the PR body alone without a commit-bound review file'
}

test_cross_host_rejects_spoofed_pr_body_and_commit_mismatches() {
  local home="$TMP_ROOT/cross-host-spoof" block body spoof_block spoof_body dup_body unclosed_body
  mkdir -p "$home/data"
  fm_test_review_file "$home" "$URL" "$HEAD_A" \
    tool=codex model=gpt-5.4 seat=codex:m4 \
    author_tool=agy author_model=gemini-neon-high author_seat=agy:default \
    "commit_author_name=Alex Example" "commit_author_email=alex@example.invalid" >/dev/null

  # Missing PR author block refuses.
  expect_cross_host_refused missing-block 'contains no fm-author-record-v1 block' \
    "$home" "$URL" "$HEAD_A" "Just prose, no author block." \
    "$HEAD_A" "Alex Example" "alex@example.invalid"

  # Multiple fm-author-record-v1 blocks (injection attack) refuse.
  block=$(make_author_block "$HEAD_A" agy gemini-neon-high agy:default \
    "Alex Example" "alex@example.invalid")
  spoof_block=$(make_author_block "$HEAD_A" claude claude-opus claude:default \
    "Alex Example" "alex@example.invalid")
  dup_body="$block"$'\n\n'"$spoof_block"
  expect_cross_host_refused duplicate-block 'contains multiple fm-author-record-v1 blocks' \
    "$home" "$URL" "$HEAD_A" "$dup_body" "$HEAD_A" "Alex Example" "alex@example.invalid"

  # Unclosed block refuses.
  unclosed_body=$'<!-- fm-author-record-v1\nformat=fm-author-record-v1\nhead='"$HEAD_A"
  expect_cross_host_refused unclosed-block 'unclosed fm-author-record-v1 block' \
    "$home" "$URL" "$HEAD_A" "$unclosed_body" "$HEAD_A" "Alex Example" "alex@example.invalid"

  # PR body binds stale/other head.
  spoof_block=$(make_author_block "$HEAD_B" agy gemini-neon-high agy:default \
    "Alex Example" "alex@example.invalid")
  expect_cross_host_refused stale-pr-head "binds head \"$HEAD_B\", not the merge's expected head $HEAD_A" \
    "$home" "$URL" "$HEAD_A" "$spoof_block" "$HEAD_A" "Alex Example" "alex@example.invalid"

  # Live commit SHA disagrees with merge head.
  expect_cross_host_refused wrong-commit-sha "is for \"$HEAD_B\", not the merge's expected head $HEAD_A" \
    "$home" "$URL" "$HEAD_A" "$block" "$HEAD_B" "Alex Example" "alex@example.invalid"

  # PR body commit author disagrees with live commit author.
  spoof_block=$(make_author_block "$HEAD_A" agy gemini-neon-high agy:default \
    "Other Person" "other@example.invalid")
  expect_cross_host_refused commit-author-mismatch 'but commit '"$HEAD_A"' is authored by "Alex Example <alex@example.invalid>"' \
    "$home" "$URL" "$HEAD_A" "$spoof_block" "$HEAD_A" "Alex Example" "alex@example.invalid"

  # PR body author_tool/model/seat disagrees with saved review file.
  spoof_block=$(make_author_block "$HEAD_A" claude claude-opus claude:default \
    "Alex Example" "alex@example.invalid")
  expect_cross_host_refused body-vs-review-tool 'but the cross-host PR author record names claude' \
    "$home" "$URL" "$HEAD_A" "$spoof_block" "$HEAD_A" "Alex Example" "alex@example.invalid"

  # Saved review file commit author disagrees with live commit author.
  fm_test_review_file "$home" "$URL" "$HEAD_A" \
    tool=codex model=gpt-5.4 seat=codex:m4 \
    author_tool=agy author_model=gemini-neon-high author_seat=agy:default \
    "commit_author_name=Wrong Author" "commit_author_email=wrong@example.invalid" >/dev/null
  expect_cross_host_refused review-commit-mismatch 'names commit author "Wrong Author <wrong@example.invalid>"' \
    "$home" "$URL" "$HEAD_A" "$block" "$HEAD_A" "Alex Example" "alex@example.invalid"

  # PR body author_seat prefix mismatching author_tool refuses.
  spoof_body=$'<!-- fm-author-record-v1\nformat=fm-author-record-v1\nhead='"$HEAD_A"$'\nauthor_tool=agy\nauthor_model=gemini-neon-high\nauthor_seat=codex:default\ncommit_author_name=Alex Example\ncommit_author_email=alex@example.invalid\n-->'
  expect_cross_host_refused seat-tool-mismatch 'does not match author_tool "agy"' \
    "$home" "$URL" "$HEAD_A" "$spoof_body" "$HEAD_A" "Alex Example" "alex@example.invalid"

  # Self-review where reviewer model/seat matches PR author record refuses.
  fm_test_review_file "$home" "$URL" "$HEAD_A" \
    tool=agy model=gemini-neon-high seat=agy:other \
    author_tool=agy author_model=gemini-neon-high author_seat=agy:default \
    "commit_author_name=Alex Example" "commit_author_email=alex@example.invalid" >/dev/null
  expect_cross_host_refused self-review-model "is the author's model" \
    "$home" "$URL" "$HEAD_A" "$block" "$HEAD_A" "Alex Example" "alex@example.invalid"

  # Unnamed author_model in PR body forces reviewer on another tool.
  spoof_block=$(make_author_block "$HEAD_A" agy default agy:default \
    "Alex Example" "alex@example.invalid")
  fm_test_review_file "$home" "$URL" "$HEAD_A" \
    tool=agy model=gemini-other seat=agy:other \
    author_tool=agy author_model=default author_seat=agy:default \
    "commit_author_name=Alex Example" "commit_author_email=alex@example.invalid" >/dev/null
  expect_cross_host_refused unnamed-author-same-tool 'a reviewer on another tool than the author' \
    "$home" "$URL" "$HEAD_A" "$spoof_block" "$HEAD_A" "Alex Example" "alex@example.invalid"

  pass 'spoofed PR bodies, head mismatches, commit-author mismatches, and self-reviews refuse'
}

test_cross_host_rejects_commit_ai_identity_and_trailer_contradictions() {
  local home="$TMP_ROOT/cross-host-commit-contradict" block msg
  mkdir -p "$home/data"
  block=$(make_author_block "$HEAD_A" codex gpt-5.4 codex:default \
    "Claude" "noreply@anthropic.com")
  fm_test_review_file "$home" "$URL" "$HEAD_A" \
    tool=claude model=claude-opus seat=claude:default \
    author_tool=codex author_model=gpt-5.4 author_seat=codex:default \
    "commit_author_name=Claude" "commit_author_email=noreply@anthropic.com" >/dev/null
  # Live commit author is Claude <noreply@anthropic.com>, contradicting claimed author_tool=codex.
  expect_cross_host_refused ai-commit-author 'identifies tool "claude", contradicting' \
    "$home" "$URL" "$HEAD_A" "$block" "$HEAD_A" "Claude" "noreply@anthropic.com"

  # Human commit author with contradicting AI Co-Authored-By trailer refuses.
  block=$(make_author_block "$HEAD_A" codex gpt-5.4 codex:default \
    "Alex Example" "alex@example.invalid")
  fm_test_review_file "$home" "$URL" "$HEAD_A" \
    tool=claude model=claude-opus seat=claude:default \
    author_tool=codex author_model=gpt-5.4 author_seat=codex:default \
    "commit_author_name=Alex Example" "commit_author_email=alex@example.invalid" >/dev/null
  msg=$'feat: something\n\nCo-Authored-By: Claude <noreply@anthropic.com>'
  expect_cross_host_refused ai-coauthor-trailer 'co-author trailer identifies tool "claude", contradicting' \
    "$home" "$URL" "$HEAD_A" "$block" "$HEAD_A" "Alex Example" "alex@example.invalid" "$msg"

  # Explicit FM-Author-* commit trailers contradicting PR body refuse.
  msg=$'feat: something\n\nFM-Author-Tool: claude\nFM-Author-Model: claude-opus\nFM-Author-Seat: claude:default'
  expect_cross_host_refused fm-trailer-tool 'FM-Author-Tool names "claude", contradicting' \
    "$home" "$URL" "$HEAD_A" "$block" "$HEAD_A" "Alex Example" "alex@example.invalid" "$msg"

  msg=$'feat: something\n\nFM-Author-Tool: codex\nFM-Author-Model: gpt-4o\nFM-Author-Seat: codex:default'
  expect_cross_host_refused fm-trailer-model 'FM-Author-Model names "gpt-4o", contradicting' \
    "$home" "$URL" "$HEAD_A" "$block" "$HEAD_A" "Alex Example" "alex@example.invalid" "$msg"

  msg=$'feat: something\n\nFM-Author-Tool: codex\nFM-Author-Model: gpt-5.4\nFM-Author-Seat: codex:work'
  expect_cross_host_refused fm-trailer-seat 'FM-Author-Seat names "codex:work", contradicting' \
    "$home" "$URL" "$HEAD_A" "$block" "$HEAD_A" "Alex Example" "alex@example.invalid" "$msg"

  msg=$'feat: something\n\nFM-Author-Tool: codex\nFM-Author-Tool: claude'
  expect_cross_host_refused fm-trailer-dup 'names FM-Author-Tool twice' \
    "$home" "$URL" "$HEAD_A" "$block" "$HEAD_A" "Alex Example" "alex@example.invalid" "$msg"

  # Matching FM-Author-* trailers pass.
  msg=$'feat: something\n\nFM-Author-Tool: codex\nFM-Author-Model: gpt-5.4\nFM-Author-Seat: codex:default'
  expect_cross_host_ok fm-trailer-match "$home" "$URL" "$HEAD_A" "$block" \
    "$HEAD_A" "Alex Example" "alex@example.invalid" "$msg"

  pass 'commit author AI identities and FM-Author-* trailers catch PR body spoofing'
}

test_cross_host_cannot_override_local_meta_and_upsert_is_idempotent() {
  local home="$TMP_ROOT/cross-host-local-meta" block body_file updated block2
  mkdir -p "$home/state" "$home/data"
  fm_write_meta "$home/state/task-r.meta" kind=ship harness=claude model=claude-opus
  block=$(make_author_block "$HEAD_A" agy gemini-neon-high agy:default \
    "Alex Example" "alex@example.invalid")
  fm_test_review_file "$home" "$URL" "$HEAD_A" \
    tool=codex model=gpt-5.4 seat=codex:m4 \
    author_tool=agy author_model=gemini-neon-high author_seat=agy:default \
    "commit_author_name=Alex Example" "commit_author_email=alex@example.invalid" >/dev/null
  # Local meta names claude; PR body claims agy -> must refuse.
  expect_cross_host_refused local-meta-mismatch 'but the local task record names claude' \
    "$home" "$URL" "$HEAD_A" "$block" "$HEAD_A" "Alex Example" "alex@example.invalid" "" "$home/state/task-r.meta"

  # Local meta with harness=claude and unnamed model=default must still require
  # a reviewer on another tool even when the PR body claims author_model=claude-haiku.
  fm_write_meta "$home/state/task-unnamed.meta" kind=ship harness=claude model=default
  local claude_block
  claude_block=$(make_author_block "$HEAD_A" claude claude-haiku claude:default \
    "Alex Example" "alex@example.invalid")
  fm_test_review_file "$home" "$URL" "$HEAD_A" \
    tool=claude model=claude-opus seat=claude:other \
    author_tool=claude author_model=claude-haiku author_seat=claude:default \
    "commit_author_name=Alex Example" "commit_author_email=alex@example.invalid" >/dev/null
  expect_cross_host_refused local-unnamed-model-same-tool 'must review, not claude' \
    "$home" "$URL" "$HEAD_A" "$claude_block" "$HEAD_A" "Alex Example" "alex@example.invalid" "" "$home/state/task-unnamed.meta"
  fm_test_review_file "$home" "$URL" "$HEAD_A" \
    tool=codex model=gpt-5.4 seat=codex:m4 \
    author_tool=claude author_model=claude-haiku author_seat=claude:default \
    "commit_author_name=Alex Example" "commit_author_email=alex@example.invalid" >/dev/null
  expect_cross_host_ok local-unnamed-model-other-tool \
    "$home" "$URL" "$HEAD_A" "$claude_block" "$HEAD_A" "Alex Example" "alex@example.invalid" "" "$home/state/task-unnamed.meta"

  # Restore agy review file for the tracking-meta check below.
  fm_test_review_file "$home" "$URL" "$HEAD_A" \
    tool=codex model=gpt-5.4 seat=codex:m4 \
    author_tool=agy author_model=gemini-neon-high author_seat=agy:default \
    "commit_author_name=Alex Example" "commit_author_email=alex@example.invalid" >/dev/null

  # Local tracking meta without harness= defers to cross-host proof cleanly.
  fm_write_meta "$home/state/task-track.meta" kind=ship mode=no-mistakes
  expect_cross_host_ok tracking-meta-no-harness \
    "$home" "$URL" "$HEAD_A" "$block" "$HEAD_A" "Alex Example" "alex@example.invalid" "" "$home/state/task-track.meta"

  # fm_author_record_upsert_body appends once and replaces cleanly in place.
  body_file="$home/body.md"
  printf '## Intent\nKeep this prose.\n' > "$body_file"
  updated=$(bash -c '
    . "$1/bin/fm-pr-lib.sh" && . "$1/bin/fm-review-file-lib.sh" || exit 9
    fm_author_record_upsert_body "$2" "$3"' _ "$ROOT" "$body_file" "$block") \
    || fail 'upsert-append failed'
  printf '%s\n' "$updated" > "$body_file"
  assert_grep 'Keep this prose.' "$body_file" 'upsert dropped existing PR prose'
  assert_grep "head=$HEAD_A" "$body_file" 'upsert did not append author record'
  block2=$(make_author_block "$HEAD_B" agy gemini-neon-high agy:default \
    "Alex Example" "alex@example.invalid")
  updated=$(bash -c '
    . "$1/bin/fm-pr-lib.sh" && . "$1/bin/fm-review-file-lib.sh" || exit 9
    fm_author_record_upsert_body "$2" "$3"' _ "$ROOT" "$body_file" "$block2") \
    || fail 'upsert-replace failed'
  printf '%s\n' "$updated" > "$body_file"
  assert_grep 'Keep this prose.' "$body_file" 'upsert replace dropped prose'
  assert_grep "head=$HEAD_B" "$body_file" 'upsert did not update head'
  assert_no_grep "head=$HEAD_A" "$body_file" 'upsert left stale head behind'
  pass 'cross-host proof never overrides a local task author and body upsert is idempotent'
}

preflight_cross_host() {  # <home> <target> <head> [meta]
  FM_HOME="$1" bash -c '
    . "$1/bin/fm-pr-lib.sh" && . "$1/bin/fm-review-file-lib.sh" || exit 9
    if fm_review_file_preflight_cross_host "$2" "$3" "${4-}"; then
      printf "ok %s\n" "$FM_REVIEW_FILE_PROOF"
    else
      printf "refused %s\n" "$FM_REVIEW_FILE_REFUSAL"
      exit 1
    fi' _ "$ROOT" "$2" "$3" "${4-}"
}

test_public_seat_redaction_aliasing_and_backward_compat() {
  local home="$TMP_ROOT/seat-redaction" fake_home="$TMP_ROOT/seat-fake-home"
  local pub_path pub_path2 pub_ord pub_named block out rc=0
  mkdir -p "$home/state" "$home/data" "$home/config" "$fake_home/.claude"

  pub_path=$(FM_HOME="$home" bash -c '
    . "$1/bin/fm-review-file-lib.sh" && fm_review_file_seat_public claude:/accounts/work-a' _ "$ROOT")
  assert_equals "claude:acct-ae92277d099c" "$pub_path" "SHA-256 prefix of /accounts/work-a without newline"
  pub_path2=$(FM_HOME="$home" bash -c '
    . "$1/bin/fm-review-file-lib.sh" && fm_review_file_seat_public claude:/Accounts/Work-A/' _ "$ROOT")
  assert_equals "$pub_path" "$pub_path2" "case and trailing slash must preserve identity"
  pub_path2=$(FM_HOME="$home" bash -c '
    . "$1/bin/fm-review-file-lib.sh" && fm_review_file_seat_public claude:/accounts/work-b' _ "$ROOT") || fail 'second account failed'
  [ "$pub_path" != "$pub_path2" ] || fail 'distinct accounts collapsed'

  printf 'ordinary\n%s/.claude\n/accounts/work-a\n' "$fake_home" > "$home/config/claude-accounts"
  pub_ord=$(HOME="$fake_home" FM_HOME="$home" bash -c '
    . "$1/bin/fm-review-file-lib.sh" && fm_review_file_seat_public "claude:$HOME/.CLAUDE/"' _ "$ROOT")
  pub_named=$(HOME="$fake_home" FM_HOME="$home" bash -c '
    . "$1/bin/fm-review-file-lib.sh" && fm_review_file_seat_public claude:ordinary' _ "$ROOT")
  assert_equals "claude:ordinary" "$pub_named" "explicit name must survive"
  [ "$pub_ord" != "$pub_named" ] || fail 'explicit path collided with ordinary'
  pub_path2=$(HOME="$fake_home" FM_HOME="$home" bash -c '
    . "$1/bin/fm-review-file-lib.sh" && fm_review_file_seat_public "claude:$HOME/.claude"' _ "$ROOT")
  assert_equals "$pub_ord" "$pub_path2" "path variants must hash alike"
  printf 'alias=/accounts/work-a\nother\t/accounts/work-a\n' > "$home/config/claude-accounts"
  pub_named=$(FM_HOME="$home" bash -c '
    . "$1/bin/fm-review-file-lib.sh" && fm_review_file_seat_public claude:/accounts/work-a' _ "$ROOT")
  assert_equals "$pub_path" "$pub_named" "unsupported declarations must not change seat identity"

  fm_write_meta "$home/state/task-r.meta" kind=ship harness=claude model=claude-opus \
    account=/accounts/Work-A
  fm_test_review_file "$home" "$URL" "$HEAD_A" \
    tool=codex model=gpt-5.4 seat=codex:default \
    author_tool=claude author_model=claude-opus "author_seat=$pub_path" >/dev/null
  expect_ok redacted-review-matches-local-path-meta "$home" "$URL" "$HEAD_A"
  fm_test_review_file "$home" "$URL" "$HEAD_A" \
    tool=codex model=gpt-5.4 seat=codex:/accounts/work-b \
    author_tool=claude author_model=claude-opus author_seat=claude:/accounts/WORK-A >/dev/null
  out=$(check "$home" "$URL" "$HEAD_A") || fail "legacy path review failed: $out"
  assert_contains "$out" "seat codex:acct-" "reviewer must use a public seat"
  assert_contains "$out" "seat $pub_path" "author must use a public seat"
  case "$out" in *"$home"*|*/accounts/*) fail 'local proof exposed a path' ;; esac

  # Reviewer using the raw local path when author seat is redacted (or vice versa) MUST refuse as same seat.
  fm_test_review_file "$home" "$URL" "$HEAD_A" \
    tool=claude model=claude-sonnet seat=claude:/accounts/work-a \
    author_tool=claude author_model=claude-opus "author_seat=$pub_path" >/dev/null
  expect_refused mixed-raw-vs-hash-same-seat "is the author's seat" "$home" "$URL" "$HEAD_A"

  # Cross-host PR body with canonical public seat matches local meta with raw path!
  block=$(make_author_block "$HEAD_A" claude claude-opus "$pub_path" \
    "Alex Example" "alex@example.invalid") \
    || fail 'seat-redaction: format with canonical seat failed'
  fm_test_review_file "$home" "$URL" "$HEAD_A" \
    tool=codex model=gpt-5.4 seat=codex:default \
    author_tool=claude author_model=claude-opus "author_seat=$pub_path" \
    "commit_author_name=Alex Example" "commit_author_email=alex@example.invalid" >/dev/null
  expect_cross_host_ok cross-host-redacted-seat-matches-meta \
    "$home" "$URL" "$HEAD_A" "$block" "$HEAD_A" "Alex Example" "alex@example.invalid" "" "$home/state/task-r.meta"

  # R4: fm_author_record_format and fm_author_record_parse_body MUST refuse raw paths (/, ~, \).
  for bad_seat in 'claude:/Users/private-user/.claude' 'claude:~/.claude' 'claude:C:\Users\alice\.claude'; do
    rc=0
    out=$(bash -c '
      . "$1/bin/fm-pr-lib.sh" && . "$1/bin/fm-review-file-lib.sh" || exit 9
      fm_author_record_format "$2" claude claude-opus "$3" "Alex Example" "alex@example.invalid" \
        || { printf "%s\n" "$FM_AUTHOR_RECORD_ERROR"; exit 1; }' _ "$ROOT" "$HEAD_A" "$bad_seat") || rc=$?
    expect_code 1 "$rc" "format must refuse raw path seat $bad_seat"
    case "$out" in *"$bad_seat"*) fail 'format exposed rejected seat' ;; esac
    assert_contains "$out" "must not contain a local path" "format error did not cite local path for $bad_seat"
  done

  # R10: fm_author_record_format emits neither host= nor task_id= and rejects >6 args.
  case "$block" in
    *host=*|*task_id=*) fail "R10: block unexpectedly contained host= or task_id=: $block" ;;
  esac
  rc=0
  out=$(bash -c '
    . "$1/bin/fm-pr-lib.sh" && . "$1/bin/fm-review-file-lib.sh" || exit 9
    fm_author_record_format "$2" agy gemini-neon-high agy:default "Alex Example" "alex@example.invalid" extra-host \
      || { printf "%s\n" "$FM_AUTHOR_RECORD_ERROR"; exit 1; }' _ "$ROOT" "$HEAD_A") || rc=$?
  expect_code 1 "$rc" "R10: fm_author_record_format must reject extra host/task_id arguments"

  pass 'public seat redaction/aliasing, path refusal, backward compatibility, and R10 field removal hold'
}

test_unnamed_local_model_enforces_three_way_concrete_body_model() {
  local home="$TMP_ROOT/r1-unnamed-local" block out rc=0
  mkdir -p "$home/state" "$home/data"
  fm_write_meta "$home/state/task-unnamed.meta" kind=ship harness=claude model=default
  block=$(make_author_block "$HEAD_A" claude claude-haiku claude:default \
    "Alex Example" "alex@example.invalid")

  # R1a: different-tool reviewer whose author_model disagrees with concrete PR body model MUST refuse.
  fm_test_review_file "$home" "$URL" "$HEAD_A" \
    tool=codex model=gpt-5.4 seat=codex:m4 \
    author_tool=claude author_model=claude-sonnet author_seat=claude:default \
    "commit_author_name=Alex Example" "commit_author_email=alex@example.invalid" >/dev/null
  expect_cross_host_refused r1-body-vs-review-mismatch 'but the cross-host PR author record names claude-haiku' \
    "$home" "$URL" "$HEAD_A" "$block" "$HEAD_A" "Alex Example" "alex@example.invalid" "" "$home/state/task-unnamed.meta"

  # R1b: different-tool reviewer running the SAME concrete model as PR body MUST refuse in BOTH preflight AND final check!
  fm_test_review_file "$home" "$URL" "$HEAD_A" \
    tool=pi model=claude-haiku seat=pi:other \
    author_tool=claude author_model=claude-haiku author_seat=claude:default \
    "commit_author_name=Alex Example" "commit_author_email=alex@example.invalid" >/dev/null
  rc=0
  out=$(preflight_cross_host "$home" "$URL" "$HEAD_A" "$home/state/task-unnamed.meta") || rc=$?
  expect_code 1 "$rc" "R1 preflight must refuse different-tool reviewer using same concrete model: $out"
  assert_contains "$out" "is the author's model" "R1 preflight refusal did not cite same model"

  expect_cross_host_refused r1-diff-tool-same-model "is the author's model" \
    "$home" "$URL" "$HEAD_A" "$block" "$HEAD_A" "Alex Example" "alex@example.invalid" "" "$home/state/task-unnamed.meta"

  # R1c: same-tool reviewer with different model STILL refuses in preflight AND final check!
  fm_test_review_file "$home" "$URL" "$HEAD_A" \
    tool=claude model=claude-opus seat=claude:other \
    author_tool=claude author_model=claude-haiku author_seat=claude:default \
    "commit_author_name=Alex Example" "commit_author_email=alex@example.invalid" >/dev/null
  rc=0
  out=$(preflight_cross_host "$home" "$URL" "$HEAD_A" "$home/state/task-unnamed.meta") || rc=$?
  expect_code 1 "$rc" "R1 preflight must refuse same-tool reviewer when local meta model=default: $out"
  assert_contains "$out" "must review, not claude" "R1 preflight refusal did not cite different-tool rule"

  # R1d: different tool, different model, different seat, matching concrete author_model passes both!
  fm_test_review_file "$home" "$URL" "$HEAD_A" \
    tool=codex model=gpt-5.4 seat=codex:m4 \
    author_tool=claude author_model=claude-haiku author_seat=claude:default \
    "commit_author_name=Alex Example" "commit_author_email=alex@example.invalid" >/dev/null
  rc=0
  out=$(preflight_cross_host "$home" "$URL" "$HEAD_A" "$home/state/task-unnamed.meta") || rc=$?
  expect_code 0 "$rc" "R1 preflight should accept valid cross-host review: $out"
  expect_cross_host_ok r1-valid-diff-tool-and-model \
    "$home" "$URL" "$HEAD_A" "$block" "$HEAD_A" "Alex Example" "alex@example.invalid" "" "$home/state/task-unnamed.meta"

  pass 'unnamed local model preserves different-tool rule while enforcing three-way concrete model agreement'
}

test_explicit_missing_or_unreadable_meta_fails_closed() {
  local home="$TMP_ROOT/r5-meta-fail-closed" block out rc=0
  mkdir -p "$home/state" "$home/data"
  block=$(make_author_block "$HEAD_A" agy gemini-neon-high agy:default \
    "Alex Example" "alex@example.invalid")
  fm_test_review_file "$home" "$URL" "$HEAD_A" \
    tool=codex model=gpt-5.4 seat=codex:m4 \
    author_tool=agy author_model=gemini-neon-high author_seat=agy:default \
    "commit_author_name=Alex Example" "commit_author_email=alex@example.invalid" >/dev/null

  # Missing explicit meta fails closed in both preflight and final verification.
  rc=0
  out=$(preflight_cross_host "$home" "$URL" "$HEAD_A" "$home/state/does-not-exist.meta") || rc=$?
  expect_code 1 "$rc" "R5 preflight must fail closed on missing explicit meta"
  assert_contains "$out" "is missing or not a readable regular file" "R5 preflight refusal mismatch"
  expect_cross_host_refused r5-missing-meta "is missing or not a readable regular file" \
    "$home" "$URL" "$HEAD_A" "$block" "$HEAD_A" "Alex Example" "alex@example.invalid" "" "$home/state/does-not-exist.meta"

  # Symlink explicit meta fails closed.
  fm_write_meta "$home/state/real.meta" kind=ship mode=no-mistakes
  ln -s "$home/state/real.meta" "$home/state/link.meta"
  expect_cross_host_refused r5-symlink-meta "is missing or not a readable regular file" \
    "$home" "$URL" "$HEAD_A" "$block" "$HEAD_A" "Alex Example" "alex@example.invalid" "" "$home/state/link.meta"

  # Unreadable explicit meta fails closed (skip only if running as root).
  if [ "$(id -u)" -ne 0 ]; then
    fm_write_meta "$home/state/unreadable.meta" kind=ship harness=agy
    chmod 000 "$home/state/unreadable.meta"
    expect_cross_host_refused r5-unreadable-meta "is missing or not a readable regular file" \
      "$home" "$URL" "$HEAD_A" "$block" "$HEAD_A" "Alex Example" "alex@example.invalid" "" "$home/state/unreadable.meta"
    chmod 600 "$home/state/unreadable.meta"
  fi

  # Readable tracking meta without harness= still succeeds cleanly.
  expect_cross_host_ok r5-readable-tracking-meta \
    "$home" "$URL" "$HEAD_A" "$block" "$HEAD_A" "Alex Example" "alex@example.invalid" "" "$home/state/real.meta"

  pass 'explicit missing, symlink, or unreadable meta fails closed while readable tracking meta defers'
}

test_trailer_scan_scoped_to_trailer_section_and_local_whitespace_commit_author() {
  local home="$TMP_ROOT/r7-r9" block msg
  mkdir -p "$home/state" "$home/data"
  block=$(make_author_block "$HEAD_A" codex gpt-5.4 codex:default \
    "Alex Example" "alex@example.invalid")
  fm_test_review_file "$home" "$URL" "$HEAD_A" \
    tool=claude model=claude-opus seat=claude:default \
    author_tool=codex author_model=gpt-5.4 author_seat=codex:default \
    "commit_author_name=Alex Example" "commit_author_email=alex@example.invalid" >/dev/null

  # R7: prose in an earlier body paragraph mentioning FM-Author-Tool / Co-Authored-By
  # must NOT trigger false trailer rejection when the final paragraph has no contradiction.
  msg=$'fix: explain trailers\n\nEarlier body paragraph discusses:\nFM-Author-Tool: claude\nCo-Authored-By: Claude <noreply@anthropic.com>\n\nSigned-off-by: Alex Example <alex@example.invalid>'
  expect_cross_host_ok r7-body-prose-ignored "$home" "$URL" "$HEAD_A" "$block" \
    "$HEAD_A" "Alex Example" "alex@example.invalid" "$msg"

  msg=$'subject\n\nThis example appears in the final paragraph.\nFM-Author-Tool: claude'
  expect_cross_host_ok final-prose "$home" "$URL" "$HEAD_A" "$block" \
    "$HEAD_A" "Alex Example" "alex@example.invalid" "$msg"
  msg=$'subject\n\nNotes: example\n FM-Author-Tool: claude'
  expect_cross_host_ok continuation "$home" "$URL" "$HEAD_A" "$block" \
    "$HEAD_A" "Alex Example" "alex@example.invalid" "$msg"

  # R7: single-paragraph subject mentioning FM-Author-Tool is not a trailer block.
  msg='FM-Author-Tool: claude'
  expect_cross_host_ok r7-subject-ignored "$home" "$URL" "$HEAD_A" "$block" \
    "$HEAD_A" "Alex Example" "alex@example.invalid" "$msg"

  # R7: actual trailing trailer paragraph (even with trailing blank lines) STILL catches contradiction.
  msg=$'fix: real trailer\n\nBody text.\n\nCo-Authored-By: Claude <noreply@anthropic.com>\n\n'
  expect_cross_host_refused r7-real-trailer-caught 'co-author trailer identifies tool "claude", contradicting' \
    "$home" "$URL" "$HEAD_A" "$block" "$HEAD_A" "Alex Example" "alex@example.invalid" "$msg"

  # R9: local (non-cross-host) review file with whitespace-only commit_author_* is ignored,
  # while cross-host verification still refuses it.
  home=$(make_home r9-local)
  fm_test_review_file "$home" "$URL" "$HEAD_A" "commit_author_name=   " "commit_author_email=   " >/dev/null
  expect_ok r9-local-ignores-blank-commit-author "$home" "$URL" "$HEAD_A"

  home="$TMP_ROOT/r9-cross"
  mkdir -p "$home/data"
  fm_test_review_file "$home" "$URL" "$HEAD_A" \
    tool=claude model=claude-opus seat=claude:default \
    author_tool=codex author_model=gpt-5.4 author_seat=codex:default \
    "commit_author_name=   " "commit_author_email=alex@example.invalid" >/dev/null
  expect_cross_host_refused r9-cross-refuses-blank-commit-author 'names an empty commit_author_name' \
    "$home" "$URL" "$HEAD_A" "$block" "$HEAD_A" "Alex Example" "alex@example.invalid"

  pass 'trailer scanning stays scoped to the commit trailer section and blank commit_author_* fails cross-host only'
}

fm_test_run test_approving_non_author_file_passes test_missing_file_refuses \
  test_other_head_refuses test_same_model_or_seat_refuses \
  test_author_fields_must_match_the_task_record test_block_and_malformed_files_refuse \
  test_local_target_uses_its_own_path test_unnamed_author_model_needs_another_tool \
  test_malformed_reviewer_seat_refuses test_blank_identity_value_refuses \
  test_cross_host_three_way_proof_passes_without_local_meta \
  test_cross_host_never_trusts_pr_body_alone \
  test_cross_host_rejects_spoofed_pr_body_and_commit_mismatches \
  test_cross_host_rejects_commit_ai_identity_and_trailer_contradictions \
  test_cross_host_cannot_override_local_meta_and_upsert_is_idempotent \
  test_public_seat_redaction_aliasing_and_backward_compat \
  test_unnamed_local_model_enforces_three_way_concrete_body_model \
  test_explicit_missing_or_unreadable_meta_fails_closed \
  test_trailer_scan_scoped_to_trailer_section_and_local_whitespace_commit_author
