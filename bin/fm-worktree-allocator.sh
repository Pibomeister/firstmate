#!/usr/bin/env bash
# Sourced by spawn, relaunch, and teardown. Treehouse records predate the
# allocator field. Only Worktrunk allocations have a separate ownership record.

fm_worktree_allocator() { # <config directory>
  local allocator=${FM_WORKTREE_ALLOCATOR:-}
  if [ -z "$allocator" ] && [ -f "$1/worktree-allocator" ]; then
    IFS= read -r allocator < "$1/worktree-allocator" || [ -n "$allocator" ] || return 1
  fi
  case "${allocator:-treehouse}" in
    treehouse|worktrunk) printf '%s\n' "${allocator:-treehouse}" ;;
    *) printf 'error: unknown worktree allocator %s; choose treehouse or worktrunk\n' "$allocator" >&2; return 1 ;;
  esac
}

fm_worktrunk_binary() {
  local binary version major minor
  binary=$(command -v "${FM_WORKTRUNK_BIN:-wt}") || {
    echo 'error: Worktrunk wt v0.83.0 or newer is required' >&2
    return 1
  }
  version=$("$binary" --version 2>/dev/null) || return 1
  if [[ ! "$version" =~ ^wt[[:space:]]v?([0-9]+)\.([0-9]+)\.[0-9]+ ]] ; then
    echo 'error: wt is not the Worktrunk CLI; set FM_WORKTRUNK_BIN to its executable' >&2
    return 1
  fi
  major=${BASH_REMATCH[1]}
  minor=${BASH_REMATCH[2]}
  if [ "$major" -eq 0 ] && [ "$minor" -lt 83 ]; then
    echo 'error: Worktrunk wt v0.83.0 or newer is required' >&2
    return 1
  fi
  printf '%s\n' "$binary"
}

fm_worktrunk_common_dir() { # <worktree>
  local path
  path=$(git -C "$1" rev-parse --path-format=absolute --git-common-dir) || return 1
  (CDPATH='' cd -- "$path" && pwd -P)
}

fm_worktrunk_managed_path() { # <recorded worktree>
  case "$1" in */.firstmate-worktrunk/*/checkout) return 0 ;; *) return 1 ;; esac
}

fm_worktrunk_allocate() { # <project> <task id> <owning home> [copy ignored]
  local project id=$2 home common base binary root reservation path token branch reply gitdir
  local copy_ignored=${4:-0} source_branch
  case "$id" in ''|*[!a-zA-Z0-9._-]*|.|..) return 1 ;; esac
  project=$(CDPATH='' cd -- "$1" && pwd -P) || return 1
  home=$(CDPATH='' cd -- "$3" && pwd -P) || return 1
  case "$project$home" in *$'\n'*|*$'\r'*) return 1 ;; esac
  binary=$(fm_worktrunk_binary) || return 1
  common=$(fm_worktrunk_common_dir "$project") || return 1
  base=$(git -C "$project" rev-parse --verify 'HEAD^{commit}') || return 1

  # Each allocation uses its own directory. Even if the worker or Firstmate
  # exits unexpectedly, no later task can get the same checkout.
  root="$(dirname "$project")/.firstmate-worktrunk"
  if [ "$#" -ge 4 ] && [ -f "$home/.fm-secondmate-home" ]; then
    root="$home/projects/.firstmate-worktrunk"
  elif fm_worktrunk_managed_path "$project"; then
    # A secondmate can seed another home from its own linked checkout.
    # Keep both reservations independent so either can be retired cleanly.
    root=$(dirname "$(dirname "$project")")
  fi
  [ ! -L "$root" ] && (umask 077; mkdir -p -- "$root") || return 1
  reservation=$(mktemp -d "$root/$id.XXXXXXXX") || return 1
  path="$reservation/checkout"
  token=${reservation##*/}
  branch="firstmate/worktrunk/$token"
  jq -n --arg project "$common" --arg home "$home" --arg task "$id" \
    --arg checkout "$path" --arg token "$token" \
    '{version:1, project:$project, home:$home, task:$task, checkout:$checkout, token:$token}' \
    > "$reservation/owner.json" || return 1

  if reply=$("$binary" -C "$project" switch --create "$branch" --base "$base" \
      --path "$path" --no-hooks --no-cd --format json) &&
    jq -e --arg branch "$branch" --arg path "$path" \
      '.action == "created" and .created_branch == true and .branch == $branch and .path == $path' \
      >/dev/null <<< "$reply" &&
    [ "$(fm_worktrunk_common_dir "$path")" = "$common" ] &&
    [ "$(git -C "$path" rev-parse HEAD)" = "$base" ] &&
    gitdir=$(git -C "$path" rev-parse --absolute-git-dir) &&
    [ "$gitdir" != "$common" ] &&
    git -C "$path" -c core.hooksPath=/dev/null switch --quiet --detach &&
    git -C "$project" update-ref -d "refs/heads/$branch" "$base" &&
    printf '%s\n' "$token" > "$gitdir/firstmate-worktrunk-owner"; then
    if [ "$copy_ignored" = 1 ] && [ -f "$project/.worktreeinclude" ]; then
      source_branch=$(git -C "$project" branch --show-current) || source_branch=
      if [ -z "$source_branch" ] ||
        ! "$binary" -C "$path" step copy-ignored --from "$source_branch" --require-include >&2; then
        echo "warning: could not copy ignored files into $path; starting with the fresh checkout" >&2
      fi
    fi
    printf '%s\n' "$path"
  else
    # A failure can occur after Worktrunk created both the branch and checkout.
    # Preserve the journal and any resulting files for exact recovery.
    printf 'error: Worktrunk allocation for %s could not be verified; inspect %s\n' "$id" "$reservation" >&2
    return 1
  fi
}

fm_worktrunk_require_owner() { # <project> <worktree> <task id> <owning home>
  local path=$2 owner common home gitdir token marker
  fm_worktrunk_managed_path "$path" || return 1
  [ ! -L "$path" ] && [ "$(CDPATH='' cd -- "$path" 2>/dev/null && pwd -P)" = "$path" ] || return 1
  [ "$(git -C "$path" rev-parse --show-toplevel)" = "$path" ] || return 1
  common=$(fm_worktrunk_common_dir "$1") || return 1
  home=$(CDPATH='' cd -- "$4" && pwd -P) || return 1
  gitdir=$(git -C "$path" rev-parse --absolute-git-dir) || return 1
  [ "$gitdir" != "$common" ] && [ "$(fm_worktrunk_common_dir "$path")" = "$common" ] || return 1
  owner="${path%/*}/owner.json"
  marker="$gitdir/firstmate-worktrunk-owner"
  [ -f "$owner" ] && [ ! -L "$owner" ] && [ -f "$marker" ] && [ ! -L "$marker" ] || return 1
  IFS= read -r token < "$marker" || return 1
  [ -n "$token" ] || return 1
  jq -e --arg path "$path" --arg task "$3" --arg home "$home" \
    --arg project "$common" --arg token "$token" \
    '.version == 1 and .checkout == $path and .task == $task and
     .home == $home and .project == $project and .token == $token' "$owner" >/dev/null
}

fm_worktrunk_checkout_absent() { # <project> <worktree>
  local path=$2 rows
  fm_worktrunk_managed_path "$path" || return 1
  [ ! -e "$path" ] && [ ! -L "$path" ] || return 1
  rows=$(set -o pipefail; git -C "$1" worktree list --porcelain -z | tr '\000' '\n') || return 1
  ! grep -Fxq -- "worktree $path" <<< "$rows"
}

fm_worktrunk_remove() ( # <project> <worktree> <task id> <owning home> [--force]
  local project=$1 path=$2 binary reply common backup_lock dirty branch head refs
  local -a options=()
  case "${5:-}" in
    '') ;;
    --force) options+=(--force) ;;
    *) return 1 ;;
  esac
  fm_worktrunk_require_owner "$project" "$path" "$3" "$4" || {
    printf 'error: cannot verify Worktrunk ownership for %s at %s\n' "$3" "$path" >&2
    return 1
  }
  binary=$(fm_worktrunk_binary) || return 1
  branch=$(git -C "$path" branch --show-current) || return 1
  if [ -z "$branch" ]; then
    common=$(fm_worktrunk_common_dir "$project") || return 1
    head=$(git -C "$path" rev-parse --verify HEAD) || return 1
    refs=$(git --git-dir="$common" for-each-ref --contains="$head" --format='%(refname)') || return 1
    if ! grep -Eqv '^refs/(bisect/|rewritten/|worktree/)|^$' <<< "$refs"; then
      printf 'REFUSED: detached HEAD at %s has no durable ref\n' "$path" >&2
      return 1
    fi
  fi
  dirty=$(GIT_OPTIONAL_LOCKS=0 git -C "$path" status --porcelain=v2 --ignore-submodules=none --untracked-files=all) || return 1
  if grep -Eq '^[12u] [^ ]+ S' <<< "$dirty"; then
    printf 'REFUSED: Worktrunk removal cannot preserve submodule changes at %s\n' "$path" >&2
    return 1
  fi
  if [ "${5:-}" = --force ]; then
    [ -n "${common:-}" ] || common=$(fm_worktrunk_common_dir "$project") || return 1
    backup_lock="$common/firstmate-worktrunk-backup.lock"
    fm_lock_try_acquire "$backup_lock" || {
      printf 'REFUSED: Worktrunk backup lock is held for %s\n' "$project" >&2
      return 1
    }
    trap 'fm_lock_release "$backup_lock"' EXIT
    if [ -n "$dirty" ]; then
      refs=$(git -C "$project" for-each-ref --format='%(refname)' refs/wt-backup) || return 1
      if grep -Fxq "refs/wt-backup/${branch:-HEAD}" <<< "$refs"; then
        printf 'REFUSED: Worktrunk removal would replace recovery ref refs/wt-backup/%s in %s\n' "${branch:-HEAD}" "$project" >&2
        return 1
      fi
    else
      options=()
    fi
  fi
  reply=$("$binary" -C "$project" remove --foreground --no-delete-branch \
    --no-hooks --format json "${options[@]}" "$path") || return 1
  jq -e --arg path "$path" \
    'length == 1 and .[0].kind == "worktree" and .[0].path == $path and
     .[0].branch_outcome == "not_attempted"' >/dev/null <<< "$reply" || return 1
  fm_worktrunk_checkout_absent "$project" "$path" || return 1
  rm -- "${path%/*}/owner.json" || return 1
  rmdir -- "${path%/*}"
)
