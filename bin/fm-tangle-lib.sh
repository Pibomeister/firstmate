# shellcheck shell=bash
# Shared worktree-tangle guard for the firstmate-on-itself case.
# Usage: . bin/fm-tangle-lib.sh
#
# Firstmate is a treehouse-pooled git repo of itself: crewmate worktrees and
# secondmate homes are all linked `git worktree`s of the same repo, while the
# PRIMARY checkout (the repo root firstmate operates from) is a normal checkout
# on a real branch - normally the default branch, main. The "worktree tangle"
# failure mode is a crewmate spawned to work on firstmate ITSELF branching and
# committing in the primary checkout instead of its own disposable worktree,
# stranding the primary on a feature branch (e.g. fm/readme-restructure-d3).
#
# fm_primary_tangle_branch detects exactly that and nothing else: a NAMED,
# non-default branch checked out in the given root. It is deliberately silent for
# every legitimate state - the primary on its default branch, and detached HEAD,
# which is how every linked worktree and secondmate home legitimately sits on the
# default branch. Detached HEAD on the default is fine; a feature branch in a
# primary checkout is the alarm. A primary home that is itself a linked worktree
# sits on a named branch by design, so its .fm-primary-home marker (owned by
# bin/fm-primary-scope-lib.sh) names the expected branch in place of the default.

# shellcheck source=bin/fm-primary-scope-lib.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/fm-primary-scope-lib.sh"

# Resolve the default branch name of the git repo at <dir>: prefer origin/HEAD,
# then fall back to a local main/master. Echoes the name, or returns 1.
fm_default_branch() {
  local dir=$1 ref branch
  ref=$(git -C "$dir" symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null || true)
  if [ -n "$ref" ]; then
    printf '%s\n' "${ref#origin/}"
    return 0
  fi
  for branch in main master; do
    if git -C "$dir" show-ref --verify --quiet "refs/heads/$branch"; then
      printf '%s\n' "$branch"
      return 0
    fi
  done
  return 1
}

# Echo the branch the primary at <dir> should sit on: its linked-primary marker's
# branch when valid, otherwise its default branch. Returns 1 when neither resolves.
fm_primary_expected_branch() {
  fm_primary_home_branch "$1" || fm_default_branch "$1"
}

# If the git checkout at <root> is tangled - on a NAMED branch that is not its
# expected branch - echo the offending branch name and return 0. For every healthy
# state (not a git work tree, detached HEAD, or already on the expected branch)
# echo nothing and return 1. Detached HEAD is how linked worktrees and secondmate
# homes legitimately sit, so they never trip this; only a feature branch checked
# out in a primary checkout does.
fm_primary_tangle_branch() {
  local root=$1 cur default head_line orig_head expected=''
  # Zero-fork fast path for an ordinary git primary checkout with no linked-primary
  # marker: read .git/HEAD and .git/refs/remotes/origin/HEAD (or loose main/master)
  # directly; fall back to git for linked worktrees, detached HEAD edge cases,
  # packed-refs, or any non-standard layout.
  if [ -d "$root/.git" ] && [ -f "$root/.git/HEAD" ] && [ ! -e "$root/.fm-primary-home" ] && [ ! -L "$root/.fm-primary-home" ]; then
    if IFS= read -r head_line < "$root/.git/HEAD" 2>/dev/null; then
      case "$head_line" in
        'ref: refs/heads/'?*)
          cur=${head_line#'ref: refs/heads/'}
          if [ -f "$root/.git/refs/remotes/origin/HEAD" ] \
            && IFS= read -r orig_head < "$root/.git/refs/remotes/origin/HEAD" 2>/dev/null; then
            case "$orig_head" in
              'ref: refs/remotes/origin/'?*) expected=${orig_head#'ref: refs/remotes/origin/'} ;;
            esac
          elif [ -f "$root/.git/refs/heads/main" ]; then
            expected=main
          elif [ -f "$root/.git/refs/heads/master" ] && [ ! -f "$root/.git/packed-refs" ]; then
            expected=master
          fi
          if [ -n "$expected" ]; then
            [ "$cur" = "$expected" ] && return 1
            printf '%s\n' "$cur"
            return 0
          fi
          ;;
        *)
          # Detached HEAD (raw SHA) is never tangled.
          case "$head_line" in
            [0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F]*) return 1 ;;
          esac
          ;;
      esac
    fi
  fi
  git -C "$root" rev-parse --is-inside-work-tree >/dev/null 2>&1 || return 1
  cur=$(git -C "$root" symbolic-ref --quiet --short HEAD 2>/dev/null || true)
  [ -n "$cur" ] || return 1
  default=$(fm_primary_expected_branch "$root") || return 1
  [ "$cur" = "$default" ] && return 1
  printf '%s\n' "$cur"
  return 0
}
