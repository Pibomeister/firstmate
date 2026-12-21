#!/usr/bin/env bash
# fm-review-file-lib.sh - the exact-head non-author review a merge needs.
#
# No merge lands without a review, saved before the merge, of the exact head
# the merge lands, by a reviewer whose model and seat both differ from the
# author's. bin/fm-pr-merge.sh, bin/fm-merge-local.sh, and bin/fm-self-land.sh
# require fm_review_file_check before merging, except that fm-pr-merge.sh
# uses fm_review_file_check_cross_host for --cross-host merges.
# There is no waiver flag.
#
# Callers source bin/fm-pr-lib.sh first and set FM_HOME.
#
# Local author proof reads the author from the task record (state/<task-id>.meta)
# of the merge:
#   author tool   its harness= line
#   author model  its model= line; "default", "-", or no line means the record
#                 does not name the model
#   author seat   "<harness>:<alias>", where <alias> comes from account= through
#                 fm_review_file_seat_public ("default" when unset, a declared
#                 non-path alias from config/claude-accounts when one matches,
#                 or deterministic "acct-<12hex>" for a local path so no path
#                 or username ever leaves the host)
# A record with no harness= line refuses, because the author cannot be named.
#
# Cross-host author proof lets another host review and merge a pull or merge
# request without hand-writing a local task record. It never trusts the PR body
# alone: it requires a three-way match across (1) exactly one fm-author-record-v1
# block in the live PR body, (2) the live head commit read from the forge
# (exact head SHA, commit author name and email, and no contradicting commit
# author identity or commit trailers), and (3) the saved fm-review-file-v1 file
# at the exact head, which in cross-host mode must also bind commit_author_name
# and commit_author_email to that commit. If a local task record is also
# supplied and names harness=, its author must match the cross-host record too;
# when the local record has an unnamed model while the PR body names a concrete
# model, both the local different-tool rule and three-way model agreement hold.
#
# PR author provenance block (fm-author-record-v1), embedded once in a PR body:
#   <!-- fm-author-record-v1
#   format=fm-author-record-v1
#   head=<full commit sha>
#   author_tool=<the author's harness>
#   author_model=<the author's model, or - / default when unnamed>
#   author_seat=<harness>:<alias>
#   commit_author_name=<git commit author name at head>
#   commit_author_email=<git commit author email at head>
#   -->
# Duplicate keys, control characters, empty required values, raw local paths
# (/, ~, \) in author_seat, malformed lines, unclosed blocks, or multiple
# blocks refuse.
#
# The review file is the only proof. There is one per merge target and head,
# in this home:
#   data/review-file/<provider>/<host>/<path>/<number>/<head>.review
#     for a pull or merge request; GitHub, GitLab, and Forgejo paths use
#     lowercase identity, as the merge review receipts do
#   data/review-file/local/<task-id>/<head>.review
#     for a local-only landing through bin/fm-merge-local.sh
# The reviewer writes it as key=value lines. Blank lines and lines that start
# with # are ignored, a key named twice is an error, and unknown keys are
# ignored. Leading and trailing spaces are trimmed from each value. Every
# key below is required and holds one value that is not empty after trimming:
#   format=fm-review-file-v1
#   target=<canonical pull request URL>, or local:<task-id>
#   head=<the full commit sha that was reviewed>
#   tool=<the reviewer's tool or harness>
#   model=<the reviewer's model>
#   seat=<the reviewer's seat: <harness>:<account>, or <harness>:default>
#   author_tool=<the author's harness>
#   author_model=<the author's model>
#   author_seat=<the author's seat, in the same form>
#   verdict=APPROVE | APPROVE-WITH-NONBLOCKING | BLOCK
# Cross-host review files additionally require:
#   commit_author_name=<git commit author name at head>
#   commit_author_email=<git commit author email at head>
# The file proves the rule when its target and head are the merge's, its
# author fields match the task record (or verified cross-host provenance), its
# verdict approves, and the reviewer's model and seat each differ from the
# author's, and its seat has the <harness>:<account> form with neither part
# empty. When the author source names no concrete author model, the file's
# author_model is not trusted: the reviewer's tool must then differ from the
# author's harness instead. Tools, models, and seats compare without regard to
# letter case, and a reviewer model of "default" proves nothing. A file that is
# malformed, says BLOCK, or fails any of these refuses the merge. An approved
# two-model merge review (bin/fm-merge-review.sh) is a separate requirement and
# never stands in for this file.
#
# Limits. The file is a local record: the check proves it is whole and bound
# to the head, the target, and the author, not who wrote it. Two names for
# one model, such as an alias and a full id, compare as different models.
#
# Functions:
#   fm_review_file_seat_public <seat> [config-dir]
#     Canonicalize "<harness>:<account>" to a public-safe "<harness>:<alias>"
#     by preserving non-path aliases, resolving a matching declared alias from
#     config/claude-accounts, or hashing any local path to "acct-<12hex>".
#   fm_review_file_author <meta>
#     Set FM_REVIEW_FILE_AUTHOR_TOOL, FM_REVIEW_FILE_AUTHOR_MODEL (empty when
#     the record does not name it), and FM_REVIEW_FILE_AUTHOR_SEAT (canonical
#     public seat). Return 1 when a readable record names no harness, or 2
#     when the record is missing, non-regular, unreadable, or invalid.
#   fm_review_file_path <target> <head>
#     Print the review file path for a pull request URL or local:<task-id>.
#   fm_review_file_check <target> <head> <meta>
#     Return 0 when the rule holds, with FM_REVIEW_FILE_PROOF saying what
#     proved it. Return 1 otherwise, with FM_REVIEW_FILE_REFUSAL naming the
#     missing requirement.
#   fm_author_record_format <head> <tool> <model> <seat> <commit-name> <commit-email>
#     Validate fields (rejecting local paths in seat) and print one canonical
#     fm-author-record-v1 comment block.
#   fm_author_record_parse_body <pr-body>
#     Parse exactly one fm-author-record-v1 block from a PR body, setting
#     FM_AUTHOR_RECORD_* on success or FM_AUTHOR_RECORD_ERROR on refusal.
#   fm_author_record_upsert_body <body-file> <record-block>
#     Replace the single existing fm-author-record-v1 block in <body-file> or
#     append one, printing the updated body to stdout.
#   fm_author_record_verify_commit <head> <pr-body> <commit-sha> <commit-name> <commit-email> [commit-message] [meta]
#     Verify the PR body's fm-author-record-v1 block against the live head
#     commit (and optional local task meta) without checking the review file.
#   fm_review_file_preflight_cross_host <target> <head> [meta]
#     Pre-forge check that the saved review file exists and is valid for
#     cross-host verification at <head>.
#   fm_review_file_check_cross_host <target> <head> <pr-body> <commit-sha> <commit-name> <commit-email> [commit-message] [meta]
#     Full three-way cross-host verification (PR body record, live commit,
#     saved review file, and optional local task meta).

FM_REVIEW_FILE_FORMAT=fm-review-file-v1
FM_AUTHOR_RECORD_FORMAT=fm-author-record-v1

_fm_rf_lower() {  # <text>
  printf '%s' "$1" | LC_ALL=C tr '[:upper:]' '[:lower:]'
}

_fm_rf_trim() {  # <text>
  local s=$1
  s=${s%$'\r'}
  s=${s#"${s%%[![:space:]]*}"}
  s=${s%"${s##*[![:space:]]}"}
  printf '%s' "$s"
}

_fm_rf_has_cntrl() {  # <text>
  case "$1" in
    *[[:cntrl:]]*) return 0 ;;
  esac
  return 1
}

_fm_rf_tool_valid() {  # <tool>
  local LC_ALL=C
  [[ "$1" =~ ^[A-Za-z0-9._-]+$ ]]
}

_fm_rf_seat_valid() {  # <seat>
  local LC_ALL=C
  [[ "$1" =~ ^[A-Za-z0-9._-]+:[^[:space:]](.*[^[:space:]])?$ ]]
}

_fm_rf_seat_matches_tool() {  # <seat> <tool>
  [ "$(_fm_rf_lower "${1%%:*}")" = "$(_fm_rf_lower "$2")" ]
}

_fm_rf_account_has_private_path() {  # <account>
  case "$1" in
    */* | *~* | *\\*) return 0 ;;
  esac
  return 1
}

_fm_rf_seat_has_private_path() {  # <seat>
  _fm_rf_account_has_private_path "${1#*:}"
}

_fm_rf_strip_trailing_slashes() {  # <path>
  local p=$1
  while [ "${#p}" -gt 1 ] && [ "${p%/}" != "$p" ]; do
    p=${p%/}
  done
  printf '%s' "$p"
}

_fm_rf_sha256_12() {  # <text>
  local digest=''
  if command -v shasum >/dev/null 2>&1; then
    digest=$(printf '%s' "$1" | shasum -a 256 2>/dev/null | awk '{print $1}')
  elif command -v sha256sum >/dev/null 2>&1; then
    digest=$(printf '%s' "$1" | sha256sum 2>/dev/null | awk '{print $1}')
  elif command -v openssl >/dev/null 2>&1; then
    digest=$(printf '%s' "$1" | openssl dgst -sha256 2>/dev/null | awk '{print $NF}')
  fi
  digest=$(_fm_rf_lower "$digest")
  [[ "$digest" =~ ^[0-9a-f]{64}$ ]] || return 1
  printf '%s' "${digest:0:12}"
}

# Canonicalize "<harness>:<account>" to a public-safe "<harness>:<alias>".
# Non-path aliases (e.g. default, ordinary, acct-<12hex>) pass through as-is.
# Path-like accounts resolve to a matching declared alias in
# config/claude-accounts when one exists, or otherwise to a deterministic
# "acct-<12hex>" SHA-256 prefix so no local path or username ever leaves the host.
fm_review_file_seat_public() {  # <seat> [config-dir]
  local seat=$1 cfg_dir=${2:-${FM_CONFIG_OVERRIDE:-${FM_HOME:+$FM_HOME/config}}}
  local harness account norm accounts_file line alias='' entry_name entry_path hash12
  _fm_rf_seat_valid "$seat" || return 1
  harness=${seat%%:*}
  account=${seat#*:}
  if ! _fm_rf_account_has_private_path "$account"; then
    printf '%s:%s' "$harness" "$account"
    return 0
  fi
  norm=$(_fm_rf_strip_trailing_slashes "$account")
  accounts_file=${cfg_dir:+$cfg_dir/claude-accounts}
  if [ -n "$accounts_file" ] \
    && [ "$(_fm_rf_lower "$harness")" = claude ] \
    && [ ! -L "$accounts_file" ] && [ -f "$accounts_file" ] && [ -r "$accounts_file" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
      line=${line%$'\r'}
      case "$line" in '' | '#'*) continue ;; esac
      if [ "$line" = ordinary ]; then
        # shellcheck disable=SC2088 # Literal tilde path comparison.
        if [ "$norm" = '~/.claude' ] \
          || { [ -n "${HOME:-}" ] && [ "$norm" = "${HOME%/}/.claude" ]; }; then
          alias=ordinary
          break
        fi
        continue
      fi
      entry_name=''
      entry_path=''
      case "$line" in
        *=*)
          entry_name=${line%%=*}
          entry_path=${line#*=}
          ;;
        *$'\t'*)
          entry_name=${line%%$'\t'*}
          entry_path=${line#*$'\t'}
          ;;
      esac
      if [ -n "$entry_name" ] && [ -n "$entry_path" ] \
        && _fm_rf_tool_valid "$entry_name" \
        && ! _fm_rf_account_has_private_path "$entry_name"; then
        entry_path=$(_fm_rf_strip_trailing_slashes "$entry_path")
        if [ "$entry_path" = "$norm" ]; then
          alias=$entry_name
          break
        fi
      fi
    done < "$accounts_file"
  fi
  if [ -z "$alias" ]; then
    hash12=$(_fm_rf_sha256_12 "$norm") || return 1
    alias="acct-$hash12"
  fi
  printf '%s:%s' "$harness" "$alias"
}

_fm_rf_seat_key() {  # <seat> [config-dir]
  local pub
  pub=$(fm_review_file_seat_public "$1" "${2-}") || return 1
  _fm_rf_lower "$pub"
}

# Conservative AI identity detection for commit authors and Co-Authored-By
# trailers, aligned with bin/fm-git-strip-ai-trailers.sh. Matches only known
# product names and observed bot addresses, never guessing from arbitrary human
# domains. Prints the canonical tool name and returns 0 on match; returns 1 for
# ordinary human identities.
_fm_rf_commit_identity_tool() {  # <name> <email>
  local name email
  name=$(_fm_rf_lower "$(_fm_rf_trim "$1")")
  email=$(_fm_rf_lower "$(_fm_rf_trim "$2")")
  case "$email" in
    noreply@anthropic.com) printf '%s' claude; return 0 ;;
    noreply@openai.com) printf '%s' codex; return 0 ;;
    cursoragent@*) printf '%s' cursor; return 0 ;;
    copilot@github.com) printf '%s' copilot; return 0 ;;
    noreply@commandcode.ai) printf '%s' commandcode; return 0 ;;
    noreply@snowflake.com) printf '%s' cortex; return 0 ;;
  esac
  case "$name" in
    claude | 'claude code') printf '%s' claude; return 0 ;;
    codex | chatgpt | openai) printf '%s' codex; return 0 ;;
    cursor | 'cursor agent') printf '%s' cursor; return 0 ;;
    copilot | 'github copilot') printf '%s' copilot; return 0 ;;
    commandcodebot) printf '%s' commandcode; return 0 ;;
    'snowflake coco' | 'cortex code') printf '%s' cortex; return 0 ;;
    devin | 'devin-ai-integration[bot]') printf '%s' devin; return 0 ;;
    gemini | 'google gemini') printf '%s' gemini; return 0 ;;
    grok) printf '%s' grok; return 0 ;;
  esac
  return 1
}

# The last value of one key in a task record, as the merge gates read pr=.
_fm_rf_meta_get() {  # <meta> <key>
  sed -n "s/^$2=//p" "$1" 2>/dev/null | tail -n 1
}

fm_review_file_author() {  # <meta>
  local meta=$1 harness model account cfg_dir='' meta_dir meta_parent pub_seat
  FM_REVIEW_FILE_AUTHOR_TOOL=
  FM_REVIEW_FILE_AUTHOR_MODEL=
  FM_REVIEW_FILE_AUTHOR_SEAT=
  FM_REVIEW_FILE_AUTHOR_CONFIG_DIR=
  [ ! -L "$meta" ] && [ -f "$meta" ] && [ -r "$meta" ] || return 2
  harness=$(_fm_rf_meta_get "$meta" harness)
  model=$(_fm_rf_meta_get "$meta" model)
  account=$(_fm_rf_meta_get "$meta" account)
  [ -n "$harness" ] || return 1
  if [ -n "${FM_CONFIG_OVERRIDE:-}" ]; then
    cfg_dir=$FM_CONFIG_OVERRIDE
  elif [ -n "${FM_HOME:-}" ] && [ -f "$FM_HOME/config/claude-accounts" ]; then
    cfg_dir="$FM_HOME/config"
  else
    meta_dir=$(dirname "$meta")
    meta_parent=$(dirname "$meta_dir")
    if [ "$(basename "$meta_dir")" = state ] && [ -f "$meta_parent/config/claude-accounts" ]; then
      cfg_dir="$meta_parent/config"
    elif [ -n "${FM_HOME:-}" ]; then
      cfg_dir="$FM_HOME/config"
    fi
  fi
  pub_seat=$(fm_review_file_seat_public "$harness:${account:-default}" "$cfg_dir") || return 2
  case "$model" in '' | - | default) model= ;; esac
  FM_REVIEW_FILE_AUTHOR_TOOL=$harness
  FM_REVIEW_FILE_AUTHOR_MODEL=$model
  FM_REVIEW_FILE_AUTHOR_SEAT=$pub_seat
  FM_REVIEW_FILE_AUTHOR_CONFIG_DIR=$cfg_dir
}

fm_review_file_path() {  # <target> <head>
  local target=$1 head=$2 id
  fm_pr_head_valid "$head" || return 1
  case "$target" in
    local:*)
      id=${target#local:}
      fm_pr_task_id_valid "$id" || return 1
      printf '%s/data/review-file/local/%s/%s.review\n' "$FM_HOME" "$id" "$head"
      ;;
    *)
      (
        local path
        fm_pr_url_parse "$target" || exit 1
        path=$FM_PR_PATH
        case "$FM_PR_PROVIDER" in github | gitlab | forgejo) path=$(_fm_rf_lower "$path") ;; esac
        printf '%s/data/review-file/%s/%s/%s/%s/%s.review\n' \
          "$FM_HOME" "$FM_PR_PROVIDER" "$FM_PR_HOST" "$path" "$FM_PR_NUMBER" "$head"
      )
      ;;
  esac
}

# The canonical form of a target, for comparing a file's target with the
# merge's: a pull request URL as fm_pr_url_parse prints it, lowercased.
_fm_rf_target_key() {  # <target>
  case "$1" in
    local:*) printf '%s' "$1" ;;
    *) ( fm_pr_url_parse "$1" || exit 1; _fm_rf_lower "$FM_PR_URL" ) ;;
  esac
}

fm_author_record_format() {  # <head> <tool> <model> <seat> <commit-name> <commit-email>
  local head=${1-} tool=${2-} model=${3-} seat=${4-}
  local commit_name=${5-} commit_email=${6-}
  FM_AUTHOR_RECORD_ERROR=
  if [ "$#" -gt 6 ]; then
    FM_AUTHOR_RECORD_ERROR="fm_author_record_format accepts only 6 fields (head, tool, model, seat, commit_author_name, commit_author_email)"
    return 1
  fi
  head=$(_fm_rf_trim "$head")
  tool=$(_fm_rf_trim "$tool")
  model=$(_fm_rf_trim "$model")
  seat=$(_fm_rf_trim "$seat")
  commit_name=$(_fm_rf_trim "$commit_name")
  commit_email=$(_fm_rf_trim "$commit_email")

  if ! fm_pr_head_valid "$head"; then
    FM_AUTHOR_RECORD_ERROR="invalid head commit sha \"$head\""
    return 1
  fi
  if _fm_rf_has_cntrl "$tool" || ! _fm_rf_tool_valid "$tool"; then
    FM_AUTHOR_RECORD_ERROR="invalid author_tool \"$tool\""
    return 1
  fi
  if [ -z "$model" ] || _fm_rf_has_cntrl "$model"; then
    FM_AUTHOR_RECORD_ERROR="invalid author_model \"$model\""
    return 1
  fi
  if _fm_rf_has_cntrl "$seat" || ! _fm_rf_seat_valid "$seat"; then
    FM_AUTHOR_RECORD_ERROR="invalid author_seat \"$seat\", expected <harness>:<alias>"
    return 1
  fi
  if _fm_rf_seat_has_private_path "$seat"; then
    FM_AUTHOR_RECORD_ERROR="author_seat \"$seat\" must not contain a local path (/, ~, or \\); use an alias or derive it via --meta"
    return 1
  fi
  if ! _fm_rf_seat_matches_tool "$seat" "$tool"; then
    FM_AUTHOR_RECORD_ERROR="author_seat \"$seat\" does not match author_tool \"$tool\""
    return 1
  fi
  if [ -z "$commit_name" ] || _fm_rf_has_cntrl "$commit_name"; then
    FM_AUTHOR_RECORD_ERROR="invalid commit_author_name"
    return 1
  fi
  if [ -z "$commit_email" ] || _fm_rf_has_cntrl "$commit_email"; then
    FM_AUTHOR_RECORD_ERROR="invalid commit_author_email"
    return 1
  fi
  case "$commit_email" in
    *[[:space:]]*)
      FM_AUTHOR_RECORD_ERROR="commit_author_email must not contain whitespace"
      return 1
      ;;
  esac

  printf '<!-- %s\n' "$FM_AUTHOR_RECORD_FORMAT"
  printf 'format=%s\n' "$FM_AUTHOR_RECORD_FORMAT"
  printf 'head=%s\n' "$head"
  printf 'author_tool=%s\n' "$tool"
  printf 'author_model=%s\n' "$model"
  printf 'author_seat=%s\n' "$seat"
  printf 'commit_author_name=%s\n' "$commit_name"
  printf 'commit_author_email=%s\n' "$commit_email"
  printf -- '-->\n'
}

fm_author_record_parse_body() {  # <pr-body>
  local body=${1-} line trimmed key value seen=' '
  local in_block=0 block_count=0
  local f_format='' f_head='' f_tool='' f_model='' f_seat=''
  local f_commit_name='' f_commit_email=''
  FM_AUTHOR_RECORD_HEAD=
  FM_AUTHOR_RECORD_TOOL=
  FM_AUTHOR_RECORD_MODEL=
  FM_AUTHOR_RECORD_SEAT=
  FM_AUTHOR_RECORD_COMMIT_AUTHOR_NAME=
  FM_AUTHOR_RECORD_COMMIT_AUTHOR_EMAIL=
  FM_AUTHOR_RECORD_ERROR=

  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%$'\r'}
    trimmed=$(_fm_rf_trim "$line")
    if [ "$in_block" -eq 0 ]; then
      if [ "$trimmed" = "<!-- $FM_AUTHOR_RECORD_FORMAT" ]; then
        block_count=$((block_count + 1))
        if [ "$block_count" -gt 1 ]; then
          FM_AUTHOR_RECORD_ERROR="the PR body contains multiple $FM_AUTHOR_RECORD_FORMAT blocks"
          return 1
        fi
        in_block=1
      fi
      continue
    fi
    if [ "$trimmed" = '-->' ]; then
      in_block=0
      continue
    fi
    case "$line" in '' | '#'*) continue ;; esac
    if ! [[ "$line" =~ ^([a-z_]+)=(.+)$ ]]; then
      FM_AUTHOR_RECORD_ERROR="the PR body $FM_AUTHOR_RECORD_FORMAT block has a line that is not key=value"
      return 1
    fi
    key=${BASH_REMATCH[1]}
    value=${BASH_REMATCH[2]}
    if _fm_rf_has_cntrl "$value"; then
      FM_AUTHOR_RECORD_ERROR="the PR body $FM_AUTHOR_RECORD_FORMAT block has a control character in $key"
      return 1
    fi
    value=$(_fm_rf_trim "$value")
    case "$key:$value" in
      format: | head: | author_tool: | author_model: | author_seat: | commit_author_name: | commit_author_email:)
        FM_AUTHOR_RECORD_ERROR="the PR body $FM_AUTHOR_RECORD_FORMAT block names an empty $key"
        return 1
        ;;
    esac
    case "$seen" in
      *" $key "*)
        FM_AUTHOR_RECORD_ERROR="the PR body $FM_AUTHOR_RECORD_FORMAT block names $key twice"
        return 1
        ;;
    esac
    seen="$seen$key "
    case "$key" in
      format) f_format=$value ;;
      head) f_head=$value ;;
      author_tool) f_tool=$value ;;
      author_model) f_model=$value ;;
      author_seat) f_seat=$value ;;
      commit_author_name) f_commit_name=$value ;;
      commit_author_email) f_commit_email=$value ;;
    esac
  done <<EOF_BODY
$body
EOF_BODY

  if [ "$block_count" -eq 0 ]; then
    FM_AUTHOR_RECORD_ERROR="the PR body contains no $FM_AUTHOR_RECORD_FORMAT block"
    return 1
  fi
  if [ "$in_block" -ne 0 ]; then
    FM_AUTHOR_RECORD_ERROR="the PR body has an unclosed $FM_AUTHOR_RECORD_FORMAT block"
    return 1
  fi
  for key in format head author_tool author_model author_seat commit_author_name commit_author_email; do
    case "$seen" in
      *" $key "*) ;;
      *)
        FM_AUTHOR_RECORD_ERROR="the PR body $FM_AUTHOR_RECORD_FORMAT block names no $key"
        return 1
        ;;
    esac
  done
  if [ "$f_format" != "$FM_AUTHOR_RECORD_FORMAT" ]; then
    FM_AUTHOR_RECORD_ERROR="the PR body author record is format \"$f_format\", not $FM_AUTHOR_RECORD_FORMAT"
    return 1
  fi
  if ! fm_pr_head_valid "$f_head"; then
    FM_AUTHOR_RECORD_ERROR="the PR body author record names invalid head \"$f_head\""
    return 1
  fi
  if ! _fm_rf_tool_valid "$f_tool"; then
    FM_AUTHOR_RECORD_ERROR="the PR body author record names invalid author_tool \"$f_tool\""
    return 1
  fi
  if ! _fm_rf_seat_valid "$f_seat"; then
    FM_AUTHOR_RECORD_ERROR="the PR body author record names author_seat \"$f_seat\", which is not <harness>:<alias>"
    return 1
  fi
  if _fm_rf_seat_has_private_path "$f_seat"; then
    FM_AUTHOR_RECORD_ERROR="the PR body author record names author_seat \"$f_seat\", which contains a local path (/, ~, or \\)"
    return 1
  fi
  if ! _fm_rf_seat_matches_tool "$f_seat" "$f_tool"; then
    FM_AUTHOR_RECORD_ERROR="the PR body author record names author_seat \"$f_seat\", which does not match author_tool \"$f_tool\""
    return 1
  fi
  case "$f_commit_email" in
    *[[:space:]]*)
      FM_AUTHOR_RECORD_ERROR="the PR body author record names commit_author_email with whitespace"
      return 1
      ;;
  esac

  FM_AUTHOR_RECORD_HEAD=$f_head
  FM_AUTHOR_RECORD_TOOL=$f_tool
  FM_AUTHOR_RECORD_MODEL=$f_model
  FM_AUTHOR_RECORD_SEAT=$f_seat
  FM_AUTHOR_RECORD_COMMIT_AUTHOR_NAME=$f_commit_name
  FM_AUTHOR_RECORD_COMMIT_AUTHOR_EMAIL=$f_commit_email
}

fm_author_record_upsert_body() {  # <body-file> <record-block>
  local body_file=$1 record_block=$2 line trimmed
  local in_block=0 block_count=0 had_content=0 out=''
  FM_AUTHOR_RECORD_ERROR=
  if [ -L "$body_file" ] || [ ! -f "$body_file" ] || [ ! -r "$body_file" ]; then
    FM_AUTHOR_RECORD_ERROR="the body file $body_file is not a readable regular file"
    return 1
  fi
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%$'\r'}
    trimmed=$(_fm_rf_trim "$line")
    if [ "$in_block" -eq 0 ]; then
      if [ "$trimmed" = "<!-- $FM_AUTHOR_RECORD_FORMAT" ]; then
        block_count=$((block_count + 1))
        if [ "$block_count" -gt 1 ]; then
          FM_AUTHOR_RECORD_ERROR="the PR body contains multiple $FM_AUTHOR_RECORD_FORMAT blocks"
          return 1
        fi
        in_block=1
        out="$out$record_block"$'\n'
        had_content=1
        continue
      fi
      out="$out$line"$'\n'
      [ -z "$trimmed" ] || had_content=1
    else
      if [ "$trimmed" = '-->' ]; then
        in_block=0
      fi
    fi
  done < "$body_file"
  if [ "$in_block" -ne 0 ]; then
    FM_AUTHOR_RECORD_ERROR="the PR body has an unclosed $FM_AUTHOR_RECORD_FORMAT block"
    return 1
  fi
  if [ "$block_count" -eq 0 ]; then
    if [ "$had_content" -eq 1 ]; then
      printf '%s\n%s\n' "$out" "$record_block"
    else
      printf '%s\n' "$record_block"
    fi
  else
    printf '%s' "$out"
  fi
}

# Extract only the trailing trailer paragraph of a commit message (paragraph >= 2
# separated from subject/body by a blank line) so prose examples in the commit
# subject or body are never misread as git trailers.
_fm_rf_commit_trailer_section() {  # <commit-message>
  printf '%s\n' "$1" | awk '
    {
      sub(/\r$/, "")
      if ($0 ~ /^[[:space:]]*$/) {
        if (in_para) {
          para_count++
          last_para = cur_para
          cur_para = ""
          in_para = 0
        }
      } else {
        cur_para = (in_para ? cur_para "\n" $0 : $0)
        in_para = 1
      }
    }
    END {
      if (in_para) {
        para_count++
        last_para = cur_para
      }
      if (para_count >= 2) {
        print last_para
      }
    }
  '
}

# Cross-check claimed PR author provenance against the live head commit object
# (SHA, commit author name/email, known AI author or co-author identity, and
# any explicit FM-Author-* commit trailers). Sets _FM_RF_PROBLEM and returns 1
# on any mismatch or contradiction.
_fm_rf_check_commit_provenance() {
  local head=$1 commit_sha=$2 commit_name=$3 commit_email=$4 commit_message=$5
  local claimed_tool=$6 claimed_model=$7 claimed_seat=$8 claimed_commit_name=$9
  local claimed_commit_email=${10}
  local detected_tool trailer_section line trimmed lower_line rest co_name co_email co_tool
  local tr_tool='' tr_model='' tr_seat='' tr_val tr_seat_key claimed_seat_key
  _FM_RF_PROBLEM=

  if ! fm_pr_head_valid "$commit_sha" || [ "$commit_sha" != "$head" ]; then
    _FM_RF_PROBLEM="the live commit metadata is for \"$commit_sha\", not the merge's expected head $head"
    return 1
  fi
  commit_name=$(_fm_rf_trim "$commit_name")
  commit_email=$(_fm_rf_trim "$commit_email")
  if [ -z "$commit_name" ] || [ -z "$commit_email" ] \
    || _fm_rf_has_cntrl "$commit_name" || _fm_rf_has_cntrl "$commit_email"; then
    _FM_RF_PROBLEM="commit $head has an unreadable or empty commit author"
    return 1
  fi
  if [ "$(_fm_rf_lower "$(_fm_rf_trim "$claimed_commit_name")")" != "$(_fm_rf_lower "$commit_name")" ] \
    || [ "$(_fm_rf_lower "$(_fm_rf_trim "$claimed_commit_email")")" != "$(_fm_rf_lower "$commit_email")" ]; then
    _FM_RF_PROBLEM="the PR author record names commit author \"$claimed_commit_name <$claimed_commit_email>\", but commit $head is authored by \"$commit_name <$commit_email>\""
    return 1
  fi

  if detected_tool=$(_fm_rf_commit_identity_tool "$commit_name" "$commit_email"); then
    if [ "$(_fm_rf_lower "$detected_tool")" != "$(_fm_rf_lower "$claimed_tool")" ]; then
      _FM_RF_PROBLEM="commit $head author \"$commit_name <$commit_email>\" identifies tool \"$detected_tool\", contradicting the PR author record's author_tool \"$claimed_tool\""
      return 1
    fi
  fi

  if [ -n "$commit_message" ]; then
    trailer_section=$(_fm_rf_commit_trailer_section "$commit_message")
    if [ -n "$trailer_section" ]; then
      while IFS= read -r line || [ -n "$line" ]; do
        line=${line%$'\r'}
        trimmed=$(_fm_rf_trim "$line")
        [ -n "$trimmed" ] || continue
        lower_line=$(_fm_rf_lower "$trimmed")
        case "$lower_line" in
          co-authored-by:*)
            rest=$(_fm_rf_trim "${trimmed#*:}")
            co_name=$rest
            co_email=
            case "$rest" in
              *'<'*'>'*)
                co_email=${rest#*'<'}
                co_email=${co_email%%'>'*}
                co_name=$(_fm_rf_trim "${rest%%'<'*}")
                ;;
            esac
            if co_tool=$(_fm_rf_commit_identity_tool "$co_name" "$co_email"); then
              if [ "$(_fm_rf_lower "$co_tool")" != "$(_fm_rf_lower "$claimed_tool")" ]; then
                _FM_RF_PROBLEM="commit $head co-author trailer identifies tool \"$co_tool\", contradicting the PR author record's author_tool \"$claimed_tool\""
                return 1
              fi
            fi
            ;;
          fm-author-tool:*)
            tr_val=$(_fm_rf_trim "${trimmed#*:}")
            if [ -n "$tr_tool" ]; then
              _FM_RF_PROBLEM="commit $head message names FM-Author-Tool twice"
              return 1
            fi
            tr_tool=$tr_val
            ;;
          fm-author-model:*)
            tr_val=$(_fm_rf_trim "${trimmed#*:}")
            if [ -n "$tr_model" ]; then
              _FM_RF_PROBLEM="commit $head message names FM-Author-Model twice"
              return 1
            fi
            tr_model=$tr_val
            ;;
          fm-author-seat:*)
            tr_val=$(_fm_rf_trim "${trimmed#*:}")
            if [ -n "$tr_seat" ]; then
              _FM_RF_PROBLEM="commit $head message names FM-Author-Seat twice"
              return 1
            fi
            tr_seat=$tr_val
            ;;
        esac
      done <<EOF_MSG
$trailer_section
EOF_MSG
    fi
  fi

  if [ -n "$tr_tool" ] && [ "$(_fm_rf_lower "$tr_tool")" != "$(_fm_rf_lower "$claimed_tool")" ]; then
    _FM_RF_PROBLEM="commit $head trailer FM-Author-Tool names \"$tr_tool\", contradicting the PR author record's author_tool \"$claimed_tool\""
    return 1
  fi
  if [ -n "$tr_model" ] && [ "$(_fm_rf_lower "$tr_model")" != "$(_fm_rf_lower "$claimed_model")" ]; then
    _FM_RF_PROBLEM="commit $head trailer FM-Author-Model names \"$tr_model\", contradicting the PR author record's author_model \"$claimed_model\""
    return 1
  fi
  if [ -n "$tr_seat" ]; then
    tr_seat_key=$(_fm_rf_seat_key "$tr_seat" "${FM_REVIEW_FILE_AUTHOR_CONFIG_DIR:-}" 2>/dev/null) || tr_seat_key=$(_fm_rf_lower "$tr_seat")
    claimed_seat_key=$(_fm_rf_seat_key "$claimed_seat" "${FM_REVIEW_FILE_AUTHOR_CONFIG_DIR:-}" 2>/dev/null) || claimed_seat_key=$(_fm_rf_lower "$claimed_seat")
    if [ "$tr_seat_key" != "$claimed_seat_key" ]; then
      _FM_RF_PROBLEM="commit $head trailer FM-Author-Seat names \"$tr_seat\", contradicting the PR author record's author_seat \"$claimed_seat\""
      return 1
    fi
  fi
}

# Verify the PR body's fm-author-record-v1 block against the live head commit
# and optional local task meta. Populates FM_AUTHOR_RECORD_* and
# FM_REVIEW_FILE_AUTHOR_* on success; sets FM_REVIEW_FILE_REFUSAL on refusal.
fm_author_record_verify_commit() {  # <head> <pr-body> <commit-sha> <commit-name> <commit-email> [commit-message] [meta]
  local head=$1 pr_body=$2 commit_sha=$3 commit_name=$4 commit_email=$5
  local commit_message=${6-} meta=${7-}
  local meta_rc=0 meta_tool='' meta_model='' meta_seat='' model_norm
  local record_seat_key='' meta_seat_key=''
  FM_REVIEW_FILE_REFUSAL=
  FM_REVIEW_FILE_AUTHOR_TOOL=
  FM_REVIEW_FILE_AUTHOR_MODEL=
  FM_REVIEW_FILE_AUTHOR_SEAT=
  FM_REVIEW_FILE_AUTHOR_CONFIG_DIR=
  FM_REVIEW_FILE_REQUIRE_DIFF_TOOL=false
  FM_REVIEW_FILE_DIFF_TOOL_SOURCE="the cross-host PR author record"

  if ! fm_pr_head_valid "$head"; then
    FM_REVIEW_FILE_REFUSAL="the merge names no exact full commit head to verify author provenance against"
    return 1
  fi
  if ! fm_author_record_parse_body "$pr_body"; then
    FM_REVIEW_FILE_REFUSAL=$FM_AUTHOR_RECORD_ERROR
    return 1
  fi
  if [ "$FM_AUTHOR_RECORD_HEAD" != "$head" ]; then
    FM_REVIEW_FILE_REFUSAL="the PR author record binds head \"$FM_AUTHOR_RECORD_HEAD\", not the merge's expected head $head"
    return 1
  fi
  if ! _fm_rf_check_commit_provenance "$head" "$commit_sha" "$commit_name" "$commit_email" "$commit_message" \
    "$FM_AUTHOR_RECORD_TOOL" "$FM_AUTHOR_RECORD_MODEL" "$FM_AUTHOR_RECORD_SEAT" \
    "$FM_AUTHOR_RECORD_COMMIT_AUTHOR_NAME" "$FM_AUTHOR_RECORD_COMMIT_AUTHOR_EMAIL"; then
    FM_REVIEW_FILE_REFUSAL=$_FM_RF_PROBLEM
    return 1
  fi

  model_norm=$FM_AUTHOR_RECORD_MODEL
  case "$(_fm_rf_lower "$model_norm")" in '' | - | default) model_norm= ;; esac

  # If a local task record is supplied, a missing/unreadable/non-regular path
  # fails closed. A readable record without harness= (tracking meta) defers to
  # cross-host proof. A readable record naming harness= remains ground truth:
  # cross-host provenance can never contradict or weaken a local record.
  if [ -n "$meta" ]; then
    meta_rc=0
    fm_review_file_author "$meta" || meta_rc=$?
    if [ "$meta_rc" -eq 2 ]; then
      FM_REVIEW_FILE_REFUSAL="the local task record $meta is missing or not a readable regular file"
      return 1
    fi
    if [ "$meta_rc" -eq 0 ]; then
      meta_tool=$FM_REVIEW_FILE_AUTHOR_TOOL
      meta_model=$FM_REVIEW_FILE_AUTHOR_MODEL
      meta_seat=$FM_REVIEW_FILE_AUTHOR_SEAT
      if [ "$(_fm_rf_lower "$FM_AUTHOR_RECORD_TOOL")" != "$(_fm_rf_lower "$meta_tool")" ]; then
        FM_REVIEW_FILE_REFUSAL="the PR author record names author_tool \"$FM_AUTHOR_RECORD_TOOL\", but the local task record names $meta_tool"
        return 1
      fi
      record_seat_key=$(_fm_rf_seat_key "$FM_AUTHOR_RECORD_SEAT" "$FM_REVIEW_FILE_AUTHOR_CONFIG_DIR") || {
        FM_REVIEW_FILE_REFUSAL="the PR author record names an invalid author_seat \"$FM_AUTHOR_RECORD_SEAT\""
        return 1
      }
      meta_seat_key=$(_fm_rf_seat_key "$meta_seat" "$FM_REVIEW_FILE_AUTHOR_CONFIG_DIR") || {
        FM_REVIEW_FILE_REFUSAL="the local task record names an invalid author_seat \"$meta_seat\""
        return 1
      }
      if [ "$record_seat_key" != "$meta_seat_key" ]; then
        FM_REVIEW_FILE_REFUSAL="the PR author record names author_seat \"$FM_AUTHOR_RECORD_SEAT\", but the local task record names $meta_seat"
        return 1
      fi
      if [ -n "$meta_model" ]; then
        if [ "$(_fm_rf_lower "$FM_AUTHOR_RECORD_MODEL")" != "$(_fm_rf_lower "$meta_model")" ]; then
          FM_REVIEW_FILE_REFUSAL="the PR author record names author_model \"$FM_AUTHOR_RECORD_MODEL\", but the local task record names $meta_model"
          return 1
        fi
        FM_REVIEW_FILE_AUTHOR_TOOL=$meta_tool
        FM_REVIEW_FILE_AUTHOR_MODEL=$meta_model
        FM_REVIEW_FILE_AUTHOR_SEAT=$meta_seat
        FM_REVIEW_FILE_REQUIRE_DIFF_TOOL=false
      else
        # Local record has an unnamed model: preserve the different-tool rule
        # AND still enforce concrete PR-body model agreement when the PR body
        # names one.
        FM_REVIEW_FILE_AUTHOR_TOOL=$meta_tool
        FM_REVIEW_FILE_AUTHOR_MODEL=$model_norm
        FM_REVIEW_FILE_AUTHOR_SEAT=$meta_seat
        FM_REVIEW_FILE_REQUIRE_DIFF_TOOL=true
        FM_REVIEW_FILE_DIFF_TOOL_SOURCE="the local task record"
      fi
      return 0
    fi
  fi

  FM_REVIEW_FILE_AUTHOR_TOOL=$FM_AUTHOR_RECORD_TOOL
  FM_REVIEW_FILE_AUTHOR_MODEL=$model_norm
  FM_REVIEW_FILE_AUTHOR_SEAT=$(fm_review_file_seat_public "$FM_AUTHOR_RECORD_SEAT") || {
    FM_REVIEW_FILE_REFUSAL="the PR author record names an invalid author_seat \"$FM_AUTHOR_RECORD_SEAT\""
    return 1
  }
  if [ -z "$model_norm" ]; then
    FM_REVIEW_FILE_REQUIRE_DIFF_TOOL=true
    FM_REVIEW_FILE_DIFF_TOOL_SOURCE="the cross-host PR author record"
  fi
}

# Validate one review file against the merge. Sets _FM_RF_PROBLEM and returns
# 1 when the file does not prove the rule.
# Optional $4/$5 are expected commit author name/email (non-empty in cross-host
# mode); optional $6 is the author-source label for diagnostics.
_fm_rf_file_ok() {  # <file> <target> <head> [commit-name] [commit-email] [source-label]
  local file=$1 target=$2 head=$3 req_commit_name=${4-} req_commit_email=${5-}
  local source_label=${6:-the task record}
  local line key value seen=' '
  local f_format='' f_target='' f_head='' f_tool='' f_model='' f_seat=''
  local f_author_tool='' f_author_model='' f_author_seat='' f_verdict=''
  local f_commit_name='' f_commit_email=''
  local want got file_author_seat_key expected_author_seat_key reviewer_seat_key
  local diff_tool_source=${FM_REVIEW_FILE_DIFF_TOOL_SOURCE:-$source_label}
  _FM_RF_PROBLEM=
  if [ -L "$file" ] || [ ! -f "$file" ] || [ ! -r "$file" ]; then
    _FM_RF_PROBLEM="the review file $file is not a readable regular file"
    return 1
  fi
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%$'\r'}
    case "$line" in '' | '#'*) continue ;; esac
    if ! [[ "$line" =~ ^([a-z_]+)=(.+)$ ]]; then
      _FM_RF_PROBLEM="the review file $file has a line that is not key=value"
      return 1
    fi
    key=${BASH_REMATCH[1]}
    value=${BASH_REMATCH[2]}
    if _fm_rf_has_cntrl "$value"; then
      _FM_RF_PROBLEM="the review file $file has a control character in $key"
      return 1
    fi
    value=$(_fm_rf_trim "$value")
    case "$key:$value" in
      format: | target: | head: | tool: | model: | seat: | author_tool: | author_model: | author_seat: | verdict:)
        _FM_RF_PROBLEM="the review file $file names an empty $key"
        return 1
        ;;
      commit_author_name: | commit_author_email:)
        if [ -n "$req_commit_name" ] || [ -n "$req_commit_email" ]; then
          _FM_RF_PROBLEM="the review file $file names an empty $key"
          return 1
        fi
        ;;
    esac
    case "$seen" in
      *" $key "*)
        _FM_RF_PROBLEM="the review file $file names $key twice"
        return 1
        ;;
    esac
    seen="$seen$key "
    case "$key" in
      format) f_format=$value ;;
      target) f_target=$value ;;
      head) f_head=$value ;;
      tool) f_tool=$value ;;
      model) f_model=$value ;;
      seat) f_seat=$value ;;
      author_tool) f_author_tool=$value ;;
      author_model) f_author_model=$value ;;
      author_seat) f_author_seat=$value ;;
      verdict) f_verdict=$value ;;
      commit_author_name) f_commit_name=$value ;;
      commit_author_email) f_commit_email=$value ;;
    esac
  done < "$file"
  for key in format target head tool model seat author_tool author_model author_seat verdict; do
    case "$seen" in
      *" $key "*) ;;
      *)
        _FM_RF_PROBLEM="the review file $file names no $key"
        return 1
        ;;
    esac
  done
  [ "$f_format" = "$FM_REVIEW_FILE_FORMAT" ] || {
    _FM_RF_PROBLEM="the review file $file is format \"$f_format\", not $FM_REVIEW_FILE_FORMAT"
    return 1
  }
  want=$(_fm_rf_target_key "$target") || want=
  got=$(_fm_rf_target_key "$f_target") || got=
  [ -n "$want" ] && [ "$got" = "$want" ] || {
    _FM_RF_PROBLEM="the review file $file reviewed target \"$f_target\", not $target"
    return 1
  }
  [ "$f_head" = "$head" ] || {
    _FM_RF_PROBLEM="the review file $file reviewed head \"$f_head\", not the merge's expected head $head"
    return 1
  }
  case "$f_verdict" in
    APPROVE | APPROVE-WITH-NONBLOCKING) ;;
    BLOCK)
      _FM_RF_PROBLEM="the review file $file says BLOCK at head $head"
      return 1
      ;;
    *)
      _FM_RF_PROBLEM="the review file $file has verdict \"$f_verdict\", not APPROVE, APPROVE-WITH-NONBLOCKING, or BLOCK"
      return 1
      ;;
  esac
  if [ -n "$req_commit_name" ] || [ -n "$req_commit_email" ]; then
    [ -n "$f_commit_name" ] || {
      _FM_RF_PROBLEM="the cross-host review file $file names no commit_author_name"
      return 1
    }
    [ -n "$f_commit_email" ] || {
      _FM_RF_PROBLEM="the cross-host review file $file names no commit_author_email"
      return 1
    }
    if [ "$(_fm_rf_lower "$f_commit_name")" != "$(_fm_rf_lower "$(_fm_rf_trim "$req_commit_name")")" ] \
      || [ "$(_fm_rf_lower "$f_commit_email")" != "$(_fm_rf_lower "$(_fm_rf_trim "$req_commit_email")")" ]; then
      _FM_RF_PROBLEM="the review file $file names commit author \"$f_commit_name <$f_commit_email>\", but commit $head is authored by \"$req_commit_name <$req_commit_email>\""
      return 1
    fi
  fi
  [ "$(_fm_rf_lower "$f_author_tool")" = "$(_fm_rf_lower "$FM_REVIEW_FILE_AUTHOR_TOOL")" ] || {
    _FM_RF_PROBLEM="the review file $file names author tool \"$f_author_tool\", but $source_label names $FM_REVIEW_FILE_AUTHOR_TOOL"
    return 1
  }
  file_author_seat_key=$(_fm_rf_seat_key "$f_author_seat" "${FM_REVIEW_FILE_AUTHOR_CONFIG_DIR:-}") || {
    _FM_RF_PROBLEM="the review file $file names author seat \"$f_author_seat\", which is not <harness>:<account>"
    return 1
  }
  expected_author_seat_key=$(_fm_rf_seat_key "$FM_REVIEW_FILE_AUTHOR_SEAT" "${FM_REVIEW_FILE_AUTHOR_CONFIG_DIR:-}") || {
    _FM_RF_PROBLEM="$source_label names invalid author seat \"$FM_REVIEW_FILE_AUTHOR_SEAT\""
    return 1
  }
  [ "$file_author_seat_key" = "$expected_author_seat_key" ] || {
    _FM_RF_PROBLEM="the review file $file names author seat \"$f_author_seat\", but $source_label names $FM_REVIEW_FILE_AUTHOR_SEAT"
    return 1
  }
  if [ "${FM_REVIEW_FILE_REQUIRE_DIFF_TOOL:-false}" = true ] || [ -z "$FM_REVIEW_FILE_AUTHOR_MODEL" ]; then
    if [ "$(_fm_rf_lower "$f_tool")" = "$(_fm_rf_lower "$FM_REVIEW_FILE_AUTHOR_TOOL")" ]; then
      _FM_RF_PROBLEM="$diff_tool_source names no author model, so a reviewer on another tool than the author's $FM_REVIEW_FILE_AUTHOR_TOOL must review, not $f_tool"
      return 1
    fi
  fi
  if [ -n "$FM_REVIEW_FILE_AUTHOR_MODEL" ]; then
    [ "$(_fm_rf_lower "$f_author_model")" = "$(_fm_rf_lower "$FM_REVIEW_FILE_AUTHOR_MODEL")" ] || {
      _FM_RF_PROBLEM="the review file $file names author model \"$f_author_model\", but $source_label names $FM_REVIEW_FILE_AUTHOR_MODEL"
      return 1
    }
  fi
  case "$(_fm_rf_lower "$f_model")" in
    - | default)
      _FM_RF_PROBLEM="the review file $file names no concrete reviewer model, so it cannot prove the reviewer is not the author"
      return 1
      ;;
  esac
  [ -z "$FM_REVIEW_FILE_AUTHOR_MODEL" ] || [ "$(_fm_rf_lower "$f_model")" != "$(_fm_rf_lower "$FM_REVIEW_FILE_AUTHOR_MODEL")" ] || {
    _FM_RF_PROBLEM="the reviewer's model $f_model is the author's model; a non-author model must review"
    return 1
  }
  _fm_rf_seat_valid "$f_seat" || {
    _FM_RF_PROBLEM="the review file $file names seat \"$f_seat\", which is not <harness>:<account>"
    return 1
  }
  reviewer_seat_key=$(_fm_rf_seat_key "$f_seat" "${FM_REVIEW_FILE_AUTHOR_CONFIG_DIR:-}") || {
    _FM_RF_PROBLEM="the review file $file names seat \"$f_seat\", which is not <harness>:<account>"
    return 1
  }
  [ "$reviewer_seat_key" != "$expected_author_seat_key" ] || {
    _FM_RF_PROBLEM="the reviewer's seat $f_seat is the author's seat; a non-author seat must review"
    return 1
  }
  if [ -n "$req_commit_name" ]; then
    FM_REVIEW_FILE_PROOF="cross-host review file $file: $f_verdict at $head by $f_tool/$f_model on seat $f_seat; author $FM_REVIEW_FILE_AUTHOR_TOOL/${FM_REVIEW_FILE_AUTHOR_MODEL:-unnamed model} on seat $FM_REVIEW_FILE_AUTHOR_SEAT; commit author $f_commit_name <$f_commit_email>"
  else
    FM_REVIEW_FILE_PROOF="review file $file: $f_verdict at $head by $f_tool/$f_model on seat $f_seat; author $FM_REVIEW_FILE_AUTHOR_TOOL/${FM_REVIEW_FILE_AUTHOR_MODEL:-unnamed model} on seat $FM_REVIEW_FILE_AUTHOR_SEAT"
  fi
}

fm_review_file_check() {  # <target> <head> <meta>
  local target=$1 head=$2 meta=$3 file
  FM_REVIEW_FILE_REFUSAL=
  # shellcheck disable=SC2034 # The merge scripts that source this library print it.
  FM_REVIEW_FILE_PROOF=
  FM_REVIEW_FILE_REQUIRE_DIFF_TOOL=false
  FM_REVIEW_FILE_DIFF_TOOL_SOURCE="the task record"
  if ! fm_pr_head_valid "$head"; then
    FM_REVIEW_FILE_REFUSAL="the merge names no exact full commit head to bind a review to"
    return 1
  fi
  if ! fm_review_file_author "$meta"; then
    FM_REVIEW_FILE_REFUSAL="the task record $meta cannot be read or names no author harness, so a non-author review cannot be proven"
    return 1
  fi
  [ -n "$FM_REVIEW_FILE_AUTHOR_MODEL" ] || FM_REVIEW_FILE_REQUIRE_DIFF_TOOL=true
  file=$(fm_review_file_path "$target" "$head") || {
    FM_REVIEW_FILE_REFUSAL="no review file path can be formed for $target at $head"
    return 1
  }
  if [ -e "$file" ] || [ -L "$file" ]; then
    if _fm_rf_file_ok "$file" "$target" "$head"; then
      return 0
    fi
    FM_REVIEW_FILE_REFUSAL=$_FM_RF_PROBLEM
    return 1
  fi
  # shellcheck disable=SC2034 # The merge scripts that source this library print it.
  FM_REVIEW_FILE_REFUSAL="no exact-head non-author review file exists at $file (tool, model, seat, author, head $head, and verdict, saved before the merge)"
  return 1
}

# Pre-forge cross-host review-file check: verifies the saved review file exists,
# is well-formed, approves <head>, carries non-empty commit author fields, and
# is internally consistent (and matches local meta if one with harness= exists)
# before any forge read or write. Never replaces fm_review_file_check_cross_host.
fm_review_file_preflight_cross_host() {  # <target> <head> [meta]
  local target=$1 head=$2 meta=${3-} file line key value meta_rc=1
  local f_author_tool='' f_author_model='' f_author_seat='' f_commit_name='' f_commit_email=''
  local model_norm preflight_source="the review file's author record"
  FM_REVIEW_FILE_REFUSAL=
  # shellcheck disable=SC2034 # The merge scripts that source this library print it.
  FM_REVIEW_FILE_PROOF=
  FM_REVIEW_FILE_REQUIRE_DIFF_TOOL=false
  FM_REVIEW_FILE_DIFF_TOOL_SOURCE="the review file's author record"
  FM_REVIEW_FILE_AUTHOR_CONFIG_DIR=
  if ! fm_pr_head_valid "$head"; then
    FM_REVIEW_FILE_REFUSAL="the merge names no exact full commit head to bind a review to"
    return 1
  fi
  case "$target" in
    local:*)
      FM_REVIEW_FILE_REFUSAL="cross-host author proof applies only to pull or merge requests, not $target"
      return 1
      ;;
  esac
  if [ -n "$meta" ]; then
    meta_rc=0
    fm_review_file_author "$meta" || meta_rc=$?
    if [ "$meta_rc" -eq 2 ]; then
      FM_REVIEW_FILE_REFUSAL="the local task record $meta is missing or not a readable regular file"
      return 1
    fi
  fi
  file=$(fm_review_file_path "$target" "$head") || {
    FM_REVIEW_FILE_REFUSAL="no review file path can be formed for $target at $head"
    return 1
  }
  if [ ! -e "$file" ] && [ ! -L "$file" ]; then
    FM_REVIEW_FILE_REFUSAL="no exact-head non-author review file exists at $file (tool, model, seat, author, commit_author_name, commit_author_email, head $head, and verdict, saved before the merge)"
    return 1
  fi
  if [ -L "$file" ] || [ ! -f "$file" ] || [ ! -r "$file" ]; then
    FM_REVIEW_FILE_REFUSAL="the review file $file is not a readable regular file"
    return 1
  fi
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%$'\r'}
    case "$line" in '' | '#'*) continue ;; esac
    [[ "$line" =~ ^([a-z_]+)=(.+)$ ]] || break
    key=${BASH_REMATCH[1]}
    value=$(_fm_rf_trim "${BASH_REMATCH[2]}")
    case "$key" in
      author_tool) f_author_tool=$value ;;
      author_model) f_author_model=$value ;;
      author_seat) f_author_seat=$value ;;
      commit_author_name) f_commit_name=$value ;;
      commit_author_email) f_commit_email=$value ;;
    esac
  done < "$file"
  model_norm=$f_author_model
  case "$(_fm_rf_lower "$model_norm")" in '' | - | default) model_norm= ;; esac
  if [ "$meta_rc" -eq 0 ]; then
    preflight_source="the local task record"
    if [ -z "$FM_REVIEW_FILE_AUTHOR_MODEL" ]; then
      FM_REVIEW_FILE_REQUIRE_DIFF_TOOL=true
      FM_REVIEW_FILE_DIFF_TOOL_SOURCE="the local task record"
      # When local meta leaves model unnamed, still refuse a review file whose
      # own reviewer model equals the concrete author_model it claims.
      FM_REVIEW_FILE_AUTHOR_MODEL=$model_norm
    fi
  else
    if ! _fm_rf_tool_valid "$f_author_tool"; then
      FM_REVIEW_FILE_REFUSAL="the review file $file names no valid author_tool"
      return 1
    fi
    if ! _fm_rf_seat_valid "$f_author_seat" || ! _fm_rf_seat_matches_tool "$f_author_seat" "$f_author_tool"; then
      FM_REVIEW_FILE_REFUSAL="the review file $file names author_seat \"$f_author_seat\", which does not match author_tool \"$f_author_tool\""
      return 1
    fi
    FM_REVIEW_FILE_AUTHOR_TOOL=$f_author_tool
    FM_REVIEW_FILE_AUTHOR_MODEL=$model_norm
    FM_REVIEW_FILE_AUTHOR_SEAT=$(fm_review_file_seat_public "$f_author_seat") || {
      FM_REVIEW_FILE_REFUSAL="the review file $file names invalid author_seat \"$f_author_seat\""
      return 1
    }
    [ -n "$model_norm" ] || FM_REVIEW_FILE_REQUIRE_DIFF_TOOL=true
  fi
  if [ -z "$f_commit_name" ]; then
    FM_REVIEW_FILE_REFUSAL="the cross-host review file $file names no commit_author_name"
    return 1
  fi
  if [ -z "$f_commit_email" ]; then
    FM_REVIEW_FILE_REFUSAL="the cross-host review file $file names no commit_author_email"
    return 1
  fi
  if _fm_rf_file_ok "$file" "$target" "$head" "$f_commit_name" "$f_commit_email" "$preflight_source"; then
    return 0
  fi
  FM_REVIEW_FILE_REFUSAL=$_FM_RF_PROBLEM
  return 1
}

fm_review_file_check_cross_host() {  # <target> <head> <pr-body> <commit-sha> <commit-name> <commit-email> [commit-message] [meta]
  local target=$1 head=$2 pr_body=$3 commit_sha=$4 commit_name=$5 commit_email=$6
  local commit_message=${7-} meta=${8-} file
  FM_REVIEW_FILE_REFUSAL=
  # shellcheck disable=SC2034 # The merge scripts that source this library print it.
  FM_REVIEW_FILE_PROOF=
  if ! fm_pr_head_valid "$head"; then
    FM_REVIEW_FILE_REFUSAL="the merge names no exact full commit head to bind a review to"
    return 1
  fi
  case "$target" in
    local:*)
      FM_REVIEW_FILE_REFUSAL="cross-host author proof applies only to pull or merge requests, not $target"
      return 1
      ;;
  esac
  if ! fm_author_record_verify_commit "$head" "$pr_body" "$commit_sha" "$commit_name" "$commit_email" "$commit_message" "$meta"; then
    return 1
  fi
  file=$(fm_review_file_path "$target" "$head") || {
    FM_REVIEW_FILE_REFUSAL="no review file path can be formed for $target at $head"
    return 1
  }
  if [ -e "$file" ] || [ -L "$file" ]; then
    if _fm_rf_file_ok "$file" "$target" "$head" "$commit_name" "$commit_email" "the cross-host PR author record"; then
      return 0
    fi
    FM_REVIEW_FILE_REFUSAL=$_FM_RF_PROBLEM
    return 1
  fi
  # shellcheck disable=SC2034 # The merge scripts that source this library print it.
  FM_REVIEW_FILE_REFUSAL="no exact-head non-author review file exists at $file (tool, model, seat, author, commit_author_name, commit_author_email, head $head, and verdict, saved before the merge)"
  return 1
}
