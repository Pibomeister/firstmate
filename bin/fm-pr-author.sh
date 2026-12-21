#!/usr/bin/env bash
# fm-pr-author.sh - format, record, and verify cross-host PR author provenance.
#
# Writes and verifies the fm-author-record-v1 block owned by
# bin/fm-review-file-lib.sh so a pull or merge request authored on one host can
# prove an independent non-author review on another host without hand-writing a
# local task record. Both record and verify check the block against the live
# head commit read from the forge. Only verify --check-review also checks
# the saved review file.
#
# Usage:
#   fm-pr-author.sh format
#     (--meta <meta-file> | --tool <harness> --model <model> --seat <harness:alias>)
#     (--worktree <git-dir> [--head <full-sha>]
#      | --head <full-sha> --commit-author-name <name> --commit-author-email <email>)
#
#   fm-pr-author.sh upsert-body <body-file>
#     (--record-file <path> | <format flags above>)
#
#   fm-pr-author.sh record <pr-url>
#     (--meta <meta-file> | --tool <harness> --model <model> --seat <harness:alias>)
#     [--worktree <git-dir>] [--head <full-sha>]
#     [--commit-author-name <name> --commit-author-email <email>]
#
#   fm-pr-author.sh verify <pr-url>
#     [--expected-head <full-sha>] [--check-review] [--meta <meta-file>]
#
#   fm-pr-author.sh -h | --help
set -eu

usage() {
  sed -n '2,${/^#/!q;p;}' "$0" | sed 's/^# \{0,1\}//'
}

case "${1:-}" in
  -h | --help | '')
    usage
    [ "${1:-}" = '' ] && exit 2
    exit 0
    ;;
esac

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"

# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-review-file-lib.sh
. "$SCRIPT_DIR/fm-review-file-lib.sh"

urlencode_segment() {
  local LC_ALL=C input=$1 encoded='' char octet hex
  while [ -n "$input" ]; do
    char=${input%"${input#?}"}
    input=${input#?}
    case "$char" in
      [-._~a-zA-Z0-9]) encoded=$encoded$char ;;
      *)
        printf -v octet '%d' "'$char"
        [ "$octet" -ge 0 ] || octet=$((octet + 256))
        printf -v hex '%02X' "$octet"
        encoded=$encoded%$hex
        ;;
    esac
  done
  printf '%s' "$encoded"
}

die_usage() {
  echo "error: $1" >&2
  exit 2
}

die() {
  echo "error: $1" >&2
  exit 1
}

OPT_META=
OPT_TOOL=
OPT_MODEL=
OPT_SEAT=
OPT_WORKTREE=
OPT_HEAD=
OPT_COMMIT_NAME=
OPT_COMMIT_EMAIL=
OPT_RECORD_FILE=
OPT_EXPECTED_HEAD=
OPT_CHECK_REVIEW=false

parse_author_opts() {
  local allow_record_file=${1:-false}
  shift || true
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --meta)
        [ -n "${2:-}" ] || die_usage "--meta requires a path"
        OPT_META=$2; shift 2 ;;
      --tool)
        [ -n "${2:-}" ] || die_usage "--tool requires a value"
        OPT_TOOL=$2; shift 2 ;;
      --model)
        [ -n "${2:-}" ] || die_usage "--model requires a value"
        OPT_MODEL=$2; shift 2 ;;
      --seat)
        [ -n "${2:-}" ] || die_usage "--seat requires a value"
        OPT_SEAT=$2; shift 2 ;;
      --worktree)
        [ -n "${2:-}" ] || die_usage "--worktree requires a directory"
        OPT_WORKTREE=$2; shift 2 ;;
      --head)
        [ -n "${2:-}" ] || die_usage "--head requires a full commit sha"
        OPT_HEAD=$2; shift 2 ;;
      --commit-author-name)
        [ -n "${2:-}" ] || die_usage "--commit-author-name requires a value"
        OPT_COMMIT_NAME=$2; shift 2 ;;
      --commit-author-email)
        [ -n "${2:-}" ] || die_usage "--commit-author-email requires a value"
        OPT_COMMIT_EMAIL=$2; shift 2 ;;
      --record-file)
        [ "$allow_record_file" = true ] || die_usage "unexpected option: $1"
        [ -n "${2:-}" ] || die_usage "--record-file requires a path"
        OPT_RECORD_FILE=$2; shift 2 ;;
      *)
        die_usage "unexpected argument: $1" ;;
    esac
  done
}

resolve_author_identity() {
  if [ -n "$OPT_META" ]; then
    if [ -n "$OPT_TOOL" ] || [ -n "$OPT_MODEL" ] || [ -n "$OPT_SEAT" ]; then
      die_usage "--meta cannot be combined with --tool, --model, or --seat"
    fi
    fm_review_file_author "$OPT_META" \
      || die "task record $OPT_META cannot be read or names no author harness"
    OPT_TOOL=$FM_REVIEW_FILE_AUTHOR_TOOL
    OPT_MODEL=${FM_REVIEW_FILE_AUTHOR_MODEL:-default}
    OPT_SEAT=$FM_REVIEW_FILE_AUTHOR_SEAT
  else
    [ -n "$OPT_TOOL" ] && [ -n "$OPT_MODEL" ] && [ -n "$OPT_SEAT" ] \
      || die_usage "specify --meta <file> or all of --tool, --model, and --seat"
    if _fm_rf_seat_has_private_path "$OPT_SEAT"; then
      die "author_seat \"$OPT_SEAT\" must not contain a local path (/, ~, or \\); use an alias or derive it via --meta"
    fi
  fi
}

# Verify a --record-file contains only one standalone fm-author-record-v1 block
# with no non-whitespace text outside it, so upsert-body never injects stray
# prose that subsequent upserts would duplicate.
validate_standalone_record_file() {  # <file>
  local file=$1 line trimmed in_block=0 block_count=0
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%$'\r'}
    trimmed=$(_fm_rf_trim "$line")
    if [ "$in_block" -eq 0 ]; then
      [ -n "$trimmed" ] || continue
      if [ "$trimmed" = "<!-- $FM_AUTHOR_RECORD_FORMAT" ]; then
        block_count=$((block_count + 1))
        [ "$block_count" -eq 1 ] || die "record file $file contains multiple $FM_AUTHOR_RECORD_FORMAT blocks"
        in_block=1
        continue
      fi
      die "record file $file must contain only a standalone $FM_AUTHOR_RECORD_FORMAT block"
    else
      if [ "$trimmed" = '-->' ]; then
        in_block=0
      fi
    fi
  done < "$file"
  [ "$block_count" -eq 1 ] && [ "$in_block" -eq 0 ] \
    || die "record file $file must contain one closed $FM_AUTHOR_RECORD_FORMAT block"
}

resolve_worktree_commit() {
  local wt_head wt_name wt_email
  [ -n "$OPT_WORKTREE" ] || return 0
  [ -d "$OPT_WORKTREE" ] || die "worktree directory not found: $OPT_WORKTREE"
  if [ -z "$OPT_HEAD" ]; then
    wt_head=$(git -C "$OPT_WORKTREE" rev-parse HEAD 2>/dev/null) \
      || die "could not resolve HEAD in worktree $OPT_WORKTREE"
    OPT_HEAD=$wt_head
  fi
  fm_pr_head_valid "$OPT_HEAD" || die "invalid head commit sha \"$OPT_HEAD\""
  wt_name=$(git -C "$OPT_WORKTREE" show -s --format=%an "$OPT_HEAD" 2>/dev/null) \
    || die "could not read commit author name for $OPT_HEAD in $OPT_WORKTREE"
  wt_email=$(git -C "$OPT_WORKTREE" show -s --format=%ae "$OPT_HEAD" 2>/dev/null) \
    || die "could not read commit author email for $OPT_HEAD in $OPT_WORKTREE"
  if [ -n "$OPT_COMMIT_NAME" ] \
    && [ "$(_fm_rf_lower "$(_fm_rf_trim "$OPT_COMMIT_NAME")")" != "$(_fm_rf_lower "$(_fm_rf_trim "$wt_name")")" ]; then
    die "--commit-author-name \"$OPT_COMMIT_NAME\" disagrees with commit $OPT_HEAD author \"$wt_name\""
  fi
  if [ -n "$OPT_COMMIT_EMAIL" ] \
    && [ "$(_fm_rf_lower "$(_fm_rf_trim "$OPT_COMMIT_EMAIL")")" != "$(_fm_rf_lower "$(_fm_rf_trim "$wt_email")")" ]; then
    die "--commit-author-email \"$OPT_COMMIT_EMAIL\" disagrees with commit $OPT_HEAD email \"$wt_email\""
  fi
  OPT_COMMIT_NAME=$wt_name
  OPT_COMMIT_EMAIL=$wt_email
}

LIVE_HEAD=
LIVE_BODY=
LIVE_COMMIT_SHA=
LIVE_COMMIT_NAME=
LIVE_COMMIT_EMAIL=
LIVE_COMMIT_MSG=
FORGEJO_LOGIN=

forge_read_pr_and_commit() {
  local pr_json commit_json project_url encoded_path
  LIVE_HEAD=
  LIVE_BODY=
  LIVE_COMMIT_SHA=
  LIVE_COMMIT_NAME=
  LIVE_COMMIT_EMAIL=
  LIVE_COMMIT_MSG=
  command -v jq >/dev/null 2>&1 || die "jq is required on PATH"
  case "$FM_PR_PROVIDER" in
    github)
      command -v gh >/dev/null 2>&1 || die "gh is required on PATH for GitHub pull requests"
      fm_pr_github_host_export "$FM_PR_HOST"
      pr_json=$(gh pr view "$FM_PR_URL" --json headRefOid,body 2>/dev/null) \
        || die "could not read GitHub pull request $FM_PR_URL"
      LIVE_HEAD=$(printf '%s' "$pr_json" | jq -r 'if type == "object" and (.headRefOid | type) == "string" then .headRefOid else error("bad head") end' 2>/dev/null) \
        || die "could not parse GitHub pull request head for $FM_PR_URL"
      LIVE_BODY=$(printf '%s' "$pr_json" | jq -r 'if type == "object" and (.body == null or (.body | type) == "string") then (.body // "") else error("bad body") end' 2>/dev/null) \
        || die "could not parse GitHub pull request body for $FM_PR_URL"
      fm_pr_head_valid "$LIVE_HEAD" || die "GitHub pull request $FM_PR_URL reported invalid head \"$LIVE_HEAD\""
      commit_json=$(gh api "repos/$FM_PR_OWNER/$FM_PR_REPO/commits/$LIVE_HEAD" 2>/dev/null) \
        || die "could not read GitHub commit $LIVE_HEAD for $FM_PR_URL"
      LIVE_COMMIT_SHA=$(printf '%s' "$commit_json" | jq -r 'if type == "object" and (.sha | type) == "string" then .sha else error("bad sha") end' 2>/dev/null) \
        || die "could not parse GitHub commit sha for $LIVE_HEAD"
      LIVE_COMMIT_NAME=$(printf '%s' "$commit_json" | jq -r 'if type == "object" and (.commit.author.name | type) == "string" then .commit.author.name else error("bad author name") end' 2>/dev/null) \
        || die "could not parse GitHub commit author name for $LIVE_HEAD"
      LIVE_COMMIT_EMAIL=$(printf '%s' "$commit_json" | jq -r 'if type == "object" and (.commit.author.email | type) == "string" then .commit.author.email else error("bad author email") end' 2>/dev/null) \
        || die "could not parse GitHub commit author email for $LIVE_HEAD"
      LIVE_COMMIT_MSG=$(printf '%s' "$commit_json" | jq -r 'if type == "object" and (.commit.message == null or (.commit.message | type) == "string") then (.commit.message // "") else error("bad message") end' 2>/dev/null) \
        || die "could not parse GitHub commit message for $LIVE_HEAD"
      ;;
    gitlab)
      command -v glab >/dev/null 2>&1 || die "glab is required on PATH for GitLab merge requests"
      project_url="https://$FM_PR_HOST/$FM_PR_PATH"
      pr_json=$(GITLAB_HOST="$FM_PR_HOST" glab mr view "$FM_PR_NUMBER" -R "$project_url" -F json 2>/dev/null) \
        || die "could not read GitLab merge request $FM_PR_URL"
      LIVE_HEAD=$(printf '%s' "$pr_json" | jq -r 'if type == "object" and (.sha | type) == "string" then .sha else error("bad sha") end' 2>/dev/null) \
        || die "could not parse GitLab merge request head for $FM_PR_URL"
      LIVE_BODY=$(printf '%s' "$pr_json" | jq -r 'if type == "object" and (.description == null or (.description | type) == "string") then (.description // "") else error("bad description") end' 2>/dev/null) \
        || die "could not parse GitLab merge request description for $FM_PR_URL"
      fm_pr_head_valid "$LIVE_HEAD" || die "GitLab merge request $FM_PR_URL reported invalid head \"$LIVE_HEAD\""
      encoded_path=$(urlencode_segment "$FM_PR_PATH")
      commit_json=$(GITLAB_HOST="$FM_PR_HOST" glab api "projects/$encoded_path/repository/commits/$LIVE_HEAD" 2>/dev/null) \
        || die "could not read GitLab commit $LIVE_HEAD for $FM_PR_URL"
      LIVE_COMMIT_SHA=$(printf '%s' "$commit_json" | jq -r 'if type == "object" and (.id | type) == "string" then .id else error("bad id") end' 2>/dev/null) \
        || die "could not parse GitLab commit id for $LIVE_HEAD"
      LIVE_COMMIT_NAME=$(printf '%s' "$commit_json" | jq -r 'if type == "object" and (.author_name | type) == "string" then .author_name else error("bad author_name") end' 2>/dev/null) \
        || die "could not parse GitLab commit author_name for $LIVE_HEAD"
      LIVE_COMMIT_EMAIL=$(printf '%s' "$commit_json" | jq -r 'if type == "object" and (.author_email | type) == "string" then .author_email else error("bad author_email") end' 2>/dev/null) \
        || die "could not parse GitLab commit author_email for $LIVE_HEAD"
      LIVE_COMMIT_MSG=$(printf '%s' "$commit_json" | jq -r 'if type == "object" and (.message == null or (.message | type) == "string") then (.message // "") else error("bad message") end' 2>/dev/null) \
        || die "could not parse GitLab commit message for $LIVE_HEAD"
      ;;
    forgejo)
      command -v tea >/dev/null 2>&1 || die "tea is required on PATH for Forgejo pull requests"
      FORGEJO_LOGIN=$(fm_pr_forgejo_login "$FM_PR_HOST") \
        || die "Forgejo pull request at $FM_PR_HOST requires exactly one 'tea login' registered for that host"
      pr_json=$(tea api --login "$FORGEJO_LOGIN" --repo "$FM_PR_OWNER/$FM_PR_REPO" \
        "/repos/{owner}/{repo}/pulls/$FM_PR_NUMBER" 2>/dev/null) \
        || die "could not read Forgejo pull request $FM_PR_URL"
      LIVE_HEAD=$(printf '%s' "$pr_json" | jq -r 'if type == "object" and (.head.sha | type) == "string" then .head.sha else error("bad head") end' 2>/dev/null) \
        || die "could not parse Forgejo pull request head for $FM_PR_URL"
      LIVE_BODY=$(printf '%s' "$pr_json" | jq -r 'if type == "object" and (.body == null or (.body | type) == "string") then (.body // "") else error("bad body") end' 2>/dev/null) \
        || die "could not parse Forgejo pull request body for $FM_PR_URL"
      fm_pr_head_valid "$LIVE_HEAD" || die "Forgejo pull request $FM_PR_URL reported invalid head \"$LIVE_HEAD\""
      commit_json=$(tea api --login "$FORGEJO_LOGIN" --repo "$FM_PR_OWNER/$FM_PR_REPO" \
        "/repos/{owner}/{repo}/git/commits/$LIVE_HEAD" 2>/dev/null) \
        || die "could not read Forgejo commit $LIVE_HEAD for $FM_PR_URL"
      LIVE_COMMIT_SHA=$(printf '%s' "$commit_json" | jq -r 'if type == "object" and (.sha | type) == "string" then .sha else error("bad sha") end' 2>/dev/null) \
        || die "could not parse Forgejo commit sha for $LIVE_HEAD"
      LIVE_COMMIT_NAME=$(printf '%s' "$commit_json" | jq -r 'if type == "object" and (.commit.author.name | type) == "string" then .commit.author.name else error("bad author name") end' 2>/dev/null) \
        || die "could not parse Forgejo commit author name for $LIVE_HEAD"
      LIVE_COMMIT_EMAIL=$(printf '%s' "$commit_json" | jq -r 'if type == "object" and (.commit.author.email | type) == "string" then .commit.author.email else error("bad author email") end' 2>/dev/null) \
        || die "could not parse Forgejo commit author email for $LIVE_HEAD"
      LIVE_COMMIT_MSG=$(printf '%s' "$commit_json" | jq -r 'if type == "object" and (.commit.message == null or (.commit.message | type) == "string") then (.commit.message // "") else error("bad message") end' 2>/dev/null) \
        || die "could not parse Forgejo commit message for $LIVE_HEAD"
      ;;
    *)
      die_usage "unsupported provider for PR author provenance: $FM_PR_PROVIDER"
      ;;
  esac
}

forge_write_pr_body() {  # <body-file>
  local body_file=$1 project_url payload
  case "$FM_PR_PROVIDER" in
    github)
      gh pr edit "$FM_PR_URL" --body-file "$body_file" >/dev/null \
        || die "could not update GitHub pull request body for $FM_PR_URL"
      ;;
    gitlab)
      project_url="https://$FM_PR_HOST/$FM_PR_PATH"
      GITLAB_HOST="$FM_PR_HOST" glab mr update "$FM_PR_NUMBER" -R "$project_url" \
        --description "$(cat "$body_file")" >/dev/null \
        || die "could not update GitLab merge request description for $FM_PR_URL"
      ;;
    forgejo)
      payload=$(tea api --login "$FORGEJO_LOGIN" --repo "$FM_PR_OWNER/$FM_PR_REPO" \
        -X PATCH "/repos/{owner}/{repo}/pulls/$FM_PR_NUMBER" \
        -f "body=$(cat "$body_file")" 2>/dev/null) \
        || die "could not update Forgejo pull request body for $FM_PR_URL"
      printf '%s' "$payload" | jq -e 'type == "object" and (.body | type) == "string"' >/dev/null 2>&1 \
        || die "Forgejo did not confirm the updated pull request body for $FM_PR_URL"
      ;;
  esac
}

SUBCMD=$1
shift

case "$SUBCMD" in
  format)
    parse_author_opts false "$@"
    resolve_author_identity
    resolve_worktree_commit
    [ -n "$OPT_HEAD" ] && [ -n "$OPT_COMMIT_NAME" ] && [ -n "$OPT_COMMIT_EMAIL" ] \
      || die_usage "specify --worktree <git-dir> or all of --head, --commit-author-name, and --commit-author-email"
    fm_author_record_format "$OPT_HEAD" "$OPT_TOOL" "$OPT_MODEL" "$OPT_SEAT" \
      "$OPT_COMMIT_NAME" "$OPT_COMMIT_EMAIL" \
      || die "$FM_AUTHOR_RECORD_ERROR"
    ;;

  upsert-body)
    [ "$#" -ge 1 ] || die_usage "upsert-body requires <body-file>"
    BODY_FILE=$1
    shift
    parse_author_opts true "$@"
    if [ -n "$OPT_RECORD_FILE" ]; then
      [ ! -L "$OPT_RECORD_FILE" ] && [ -f "$OPT_RECORD_FILE" ] && [ -r "$OPT_RECORD_FILE" ] \
        || die "record file is not a readable regular file: $OPT_RECORD_FILE"
      validate_standalone_record_file "$OPT_RECORD_FILE"
      RECORD_BLOCK=$(cat "$OPT_RECORD_FILE")
      fm_author_record_parse_body "$RECORD_BLOCK" || die "$FM_AUTHOR_RECORD_ERROR"
      RECORD_BLOCK=$(fm_author_record_format "$FM_AUTHOR_RECORD_HEAD" "$FM_AUTHOR_RECORD_TOOL" \
        "$FM_AUTHOR_RECORD_MODEL" "$FM_AUTHOR_RECORD_SEAT" \
        "$FM_AUTHOR_RECORD_COMMIT_AUTHOR_NAME" "$FM_AUTHOR_RECORD_COMMIT_AUTHOR_EMAIL") \
        || die "$FM_AUTHOR_RECORD_ERROR"
    else
      resolve_author_identity
      resolve_worktree_commit
      [ -n "$OPT_HEAD" ] && [ -n "$OPT_COMMIT_NAME" ] && [ -n "$OPT_COMMIT_EMAIL" ] \
        || die_usage "specify --record-file <path>, --worktree <git-dir>, or --head with --commit-author-name and --commit-author-email"
      RECORD_BLOCK=$(fm_author_record_format "$OPT_HEAD" "$OPT_TOOL" "$OPT_MODEL" "$OPT_SEAT" \
        "$OPT_COMMIT_NAME" "$OPT_COMMIT_EMAIL") \
        || die "$FM_AUTHOR_RECORD_ERROR"
    fi
    [ ! -L "$BODY_FILE" ] && [ -f "$BODY_FILE" ] && [ -r "$BODY_FILE" ] \
      || die "body file is not a readable regular file: $BODY_FILE"
    TMP_BODY=$(mktemp "${BODY_FILE}.fm-author.XXXXXX") || die "could not create temporary body file"
    trap 'rm -f -- "${TMP_BODY:-}"' EXIT
    if ! fm_author_record_upsert_body "$BODY_FILE" "$RECORD_BLOCK" > "$TMP_BODY"; then
      die "$FM_AUTHOR_RECORD_ERROR"
    fi
    mv -f -- "$TMP_BODY" "$BODY_FILE" || die "could not update $BODY_FILE"
    TMP_BODY=
    ;;

  record)
    [ "$#" -ge 1 ] || die_usage "record requires <pr-url>"
    RAW_URL=$1
    shift
    fm_pr_url_parse "$RAW_URL" || die_usage "invalid pull request URL: $RAW_URL"
    [ "$FM_PR_PROVIDER" != gerrit ] || die_usage "Gerrit changes do not support PR body author provenance"
    parse_author_opts false "$@"
    resolve_author_identity
    resolve_worktree_commit
    forge_read_pr_and_commit
    if [ -n "$OPT_HEAD" ] && [ "$OPT_HEAD" != "$LIVE_HEAD" ]; then
      die "supplied head $OPT_HEAD disagrees with live head $LIVE_HEAD on $FM_PR_URL"
    fi
    OPT_HEAD=$LIVE_HEAD
    if [ -n "$OPT_COMMIT_NAME" ] \
      && [ "$(_fm_rf_lower "$(_fm_rf_trim "$OPT_COMMIT_NAME")")" != "$(_fm_rf_lower "$(_fm_rf_trim "$LIVE_COMMIT_NAME")")" ]; then
      die "supplied commit author name \"$OPT_COMMIT_NAME\" disagrees with live commit $LIVE_HEAD author \"$LIVE_COMMIT_NAME\""
    fi
    if [ -n "$OPT_COMMIT_EMAIL" ] \
      && [ "$(_fm_rf_lower "$(_fm_rf_trim "$OPT_COMMIT_EMAIL")")" != "$(_fm_rf_lower "$(_fm_rf_trim "$LIVE_COMMIT_EMAIL")")" ]; then
      die "supplied commit author email \"$OPT_COMMIT_EMAIL\" disagrees with live commit $LIVE_HEAD email \"$LIVE_COMMIT_EMAIL\""
    fi
    OPT_COMMIT_NAME=$LIVE_COMMIT_NAME
    OPT_COMMIT_EMAIL=$LIVE_COMMIT_EMAIL
    RECORD_BLOCK=$(fm_author_record_format "$OPT_HEAD" "$OPT_TOOL" "$OPT_MODEL" "$OPT_SEAT" \
      "$OPT_COMMIT_NAME" "$OPT_COMMIT_EMAIL") \
      || die "$FM_AUTHOR_RECORD_ERROR"
    TMP_CUR=$(mktemp "${TMPDIR:-/tmp}/fm-pr-author-cur.XXXXXX") || die "could not create temporary file"
    TMP_NEW=$(mktemp "${TMPDIR:-/tmp}/fm-pr-author-new.XXXXXX") || { rm -f -- "$TMP_CUR"; die "could not create temporary file"; }
    trap 'rm -f -- "${TMP_CUR:-}" "${TMP_NEW:-}"' EXIT
    printf '%s\n' "$LIVE_BODY" > "$TMP_CUR"
    if ! fm_author_record_upsert_body "$TMP_CUR" "$RECORD_BLOCK" > "$TMP_NEW"; then
      die "$FM_AUTHOR_RECORD_ERROR"
    fi
    NEW_BODY=$(cat "$TMP_NEW")
    fm_author_record_verify_commit "$LIVE_HEAD" "$NEW_BODY" \
      "$LIVE_COMMIT_SHA" "$LIVE_COMMIT_NAME" "$LIVE_COMMIT_EMAIL" "$LIVE_COMMIT_MSG" "$OPT_META" \
      || die "$FM_REVIEW_FILE_REFUSAL"
    forge_write_pr_body "$TMP_NEW"
    printf 'recorded: %s on %s head=%s author=%s/%s seat=%s commit_author=%s <%s>\n' \
      "$FM_AUTHOR_RECORD_FORMAT" "$FM_PR_URL" "$LIVE_HEAD" "$OPT_TOOL" "$OPT_MODEL" \
      "$OPT_SEAT" "$OPT_COMMIT_NAME" "$OPT_COMMIT_EMAIL"
    ;;

  verify)
    [ "$#" -ge 1 ] || die_usage "verify requires <pr-url>"
    RAW_URL=$1
    shift
    fm_pr_url_parse "$RAW_URL" || die_usage "invalid pull request URL: $RAW_URL"
    [ "$FM_PR_PROVIDER" != gerrit ] || die_usage "Gerrit changes do not support PR body author provenance"
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --expected-head)
          [ -n "${2:-}" ] || die_usage "--expected-head requires a full commit sha"
          OPT_EXPECTED_HEAD=$2; shift 2 ;;
        --check-review)
          OPT_CHECK_REVIEW=true; shift ;;
        --meta)
          [ -n "${2:-}" ] || die_usage "--meta requires a path"
          OPT_META=$2; shift 2 ;;
        *)
          die_usage "unexpected argument: $1" ;;
      esac
    done
    if [ -n "$OPT_EXPECTED_HEAD" ] && ! fm_pr_head_valid "$OPT_EXPECTED_HEAD"; then
      die_usage "--expected-head requires a full lowercase commit sha"
    fi
    if [ -n "$OPT_META" ]; then
      [ ! -L "$OPT_META" ] && [ -f "$OPT_META" ] && [ -r "$OPT_META" ] \
        || die "the local task record $OPT_META is missing or not a readable regular file"
    fi
    forge_read_pr_and_commit
    if [ -n "$OPT_EXPECTED_HEAD" ] && [ "$LIVE_HEAD" != "$OPT_EXPECTED_HEAD" ]; then
      die "live head is \"$LIVE_HEAD\", not expected head $OPT_EXPECTED_HEAD"
    fi
    if [ "$OPT_CHECK_REVIEW" = true ]; then
      fm_review_file_check_cross_host "$FM_PR_URL" "$LIVE_HEAD" "$LIVE_BODY" \
        "$LIVE_COMMIT_SHA" "$LIVE_COMMIT_NAME" "$LIVE_COMMIT_EMAIL" "$LIVE_COMMIT_MSG" "$OPT_META" \
        || die "$FM_REVIEW_FILE_REFUSAL"
    else
      fm_author_record_verify_commit "$LIVE_HEAD" "$LIVE_BODY" \
        "$LIVE_COMMIT_SHA" "$LIVE_COMMIT_NAME" "$LIVE_COMMIT_EMAIL" "$LIVE_COMMIT_MSG" "$OPT_META" \
        || die "$FM_REVIEW_FILE_REFUSAL"
    fi
    printf 'format=%s\n' "$FM_AUTHOR_RECORD_FORMAT"
    printf 'target=%s\n' "$FM_PR_URL"
    printf 'head=%s\n' "$LIVE_HEAD"
    printf 'author_tool=%s\n' "$FM_AUTHOR_RECORD_TOOL"
    printf 'author_model=%s\n' "$FM_AUTHOR_RECORD_MODEL"
    printf 'author_seat=%s\n' "$FM_AUTHOR_RECORD_SEAT"
    printf 'commit_author_name=%s\n' "$FM_AUTHOR_RECORD_COMMIT_AUTHOR_NAME"
    printf 'commit_author_email=%s\n' "$FM_AUTHOR_RECORD_COMMIT_AUTHOR_EMAIL"
    [ "$OPT_CHECK_REVIEW" != true ] || printf 'review_proof=%s\n' "$FM_REVIEW_FILE_PROOF"
    ;;

  *)
    die_usage "unknown subcommand: $SUBCMD"
    ;;
esac
