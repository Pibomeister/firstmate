# shellcheck shell=bash
# Shared fast-forward machinery for firstmate self-sync.
# Usage: . bin/fm-ff-lib.sh   (after FM_ROOT and FM_HOME are set)
#
# This is the one implementation of "advance a firstmate checkout to a base by a
# clean fast-forward, never forcing, merging, or stashing" used by every sync
# path:
#   - /updatefirstmate (bin/fm-update.sh) pulls from origin: base_mode "origin".
#     With an optional config/self-update-source, it instead fetches that one
#     remote branch for the primary and passes it as a local base, and its
#     secondmates follow the primary's resulting commit (bin/fm-update.sh owns it).
#   - the local-HEAD secondmate sync (bin/fm-spawn.sh on launch, bin/fm-bootstrap.sh
#     on startup) follows the PRIMARY checkout's current default-branch commit:
#     base_mode is that local commit, with no network or origin fetch and no
#     origin dependency.
#
# A REMOTE secondmate home follows that same primary commit. Its host cannot read
# this object store, so bin/fm-spawn.sh and bin/fm-bootstrap.sh hand the commit to
# bin/fm-remote-secondmate-control.sh, which imports it on that host and then runs
# THIS ff_target with it as the base, so the guards below stay the only copy of the
# ancestry rules.
#
# A linked-worktree secondmate home already holds the primary's commit in the
# shared object store, so its local-HEAD sync is a purely local fast-forward
# with no fetch. A local standalone .git clone has its own object store: when it
# lacks the target commit, the local sync detects it explicitly and imports that
# one commit from the primary checkout on local disk (objects only via
# --no-write-fetch-head --refmap=, mutating neither refs nor FETCH_HEAD before
# safety checks) and advances under the exact same guards.
# During /updatefirstmate (base_mode "origin"), once the primary refreshes
# origin, a local standalone clone tracking the same repository (or with no
# origin remote) reuses that freshly fetched primary origin target locally
# instead of running a second network fetch; a standalone clone with a different
# origin still fetches its own remote.
# A tracked-files fast-forward never touches the gitignored operational dirs
# (data/, state/, config/, projects/, .no-mistakes/), so it cannot disturb a
# secondmate's backlog, projects, or in-flight work.
# The seeded .fm-secondmate-home identity marker is gitignored too; the local
# sync tolerates only that marker during the one-time upgrade of pre-ignore
# homes, linked worktrees and standalone .git clones alike.
# A clean secondmate divergence is reconciled only when a three-way tree proof
# shows that its complete local result is already present in the target, as
# happens after an upstream squash merge. Every other divergence stays put and
# records an inspectable state/.secondmate-update-reconcile/<id>.pending marker
# in the supervising home until a later successful convergence clears it.
# Locally leased homes start at a detached HEAD on the default branch, so their
# fast-forward advances HEAD only and never moves the shared default branch or
# any other worktree's checkout. A standalone remote home may instead advance
# its checked-out default branch under the same guard.

# shellcheck source=bin/fm-bash-compat-lib.sh
. "$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; CDPATH='' cd -- "${d:-/}" && pwd)/fm-bash-compat-lib.sh"
SUB_HOME_MARKER="${SUB_HOME_MARKER:-.fm-secondmate-home}"
# shellcheck source=bin/fm-secondmate-registry-lib.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/fm-secondmate-registry-lib.sh"

# --- helpers ---------------------------------------------------------------

first_line() {
  printf '%s\n' "$1" | sed -n '1s/[[:space:]]\{1,\}/ /g;1p'
}

ff_is_hex_sha() { # <str>
  case "$1" in
    *[!0-9a-fA-F]* | '') return 1 ;;
  esac
  [ "${#1}" -eq 40 ] || [ "${#1}" -eq 64 ]
}

ff_is_safe_commit_arg() { # <commit-ish>
  case "$1" in
    '' | -* | +* | ^* | *:* | *[[:space:]]*) return 1 ;;
  esac
  return 0
}

default_branch() {
  local dir=$1 ref sym candidate origin_head="" has_main=0 has_master=0
  while IFS=' ' read -r ref sym; do
    case "$ref" in
      refs/remotes/origin/HEAD)
        case "$sym" in
          refs/remotes/origin/*)
            candidate=${sym#refs/remotes/origin/}
            if [ "$candidate" != "HEAD" ] && ff_is_safe_commit_arg "$candidate"; then
              origin_head=$candidate
            fi
            ;;
        esac
        ;;
      refs/heads/main) has_main=1 ;;
      refs/heads/master) has_master=1 ;;
    esac
  done < <(git -C "$dir" for-each-ref --format='%(refname) %(symref)' \
    refs/remotes/origin/HEAD refs/heads/main refs/heads/master 2>/dev/null || true)
  if [ -n "$origin_head" ]; then
    printf '%s\n' "$origin_head"
    return 0
  fi
  if [ "$has_main" -eq 1 ]; then
    printf 'main\n'
    return 0
  fi
  if [ "$has_master" -eq 1 ]; then
    printf 'master\n'
    return 0
  fi
  return 1
}

# True when <dir> is a standalone git clone (its own .git directory and object
# store) rather than a linked worktree (.git file pointing into a shared store).
# Pure filesystem test (zero subprocesses) that refuses symlinked .git entries.
is_standalone_git_clone() { # <dir>
  [ -d "$1/.git" ] && [ ! -L "$1/.git" ] && [ -f "$1/.git/HEAD" ] && [ ! -L "$1/.git/HEAD" ]
}

# Resolve the PRIMARY checkout's current default-branch commit - the local-HEAD
# sync target every secondmate follows. Reads the default branch *ref* rather than
# HEAD, so even a primary stranded on a feature branch (the worktree tangle of
# section 8) still yields the true default-branch tip instead of propagating a
# stray feature branch to the fleet. Echoes the commit SHA, or returns 1.
primary_head_commit() {
  local root=$1 default
  default=$(default_branch "$root") || return 1
  git -C "$root" rev-parse --verify --quiet "refs/heads/$default^{commit}" 2>/dev/null || return 1
}

resolve_path() {
  # Resolve to a canonical absolute path, falling back to the literal input
  # when the directory does not exist (so callers can still dedup/skip on it).
  ( CDPATH='' cd -- "$1" 2>/dev/null && pwd -P ) || printf '%s\n' "$1"
}

resolved_existing_dir() {
  local path=$1
  [ -d "$path" ] || return 1
  ( CDPATH='' cd -- "$path" && pwd -P )
}

path_is_ancestor_of() {
  local ancestor=$1 path=$2
  [ -n "$ancestor" ] || return 1
  [ -n "$path" ] || return 1
  [ "$ancestor" != "$path" ] || return 1
  case "$path" in
    "$ancestor"/*) return 0 ;;
  esac
  return 1
}

VALIDATED_HOME=""
VALIDATION_ERROR=""

validate_operational_dirs() {
  local abs_home=$1 abs_active_home=$2 abs_root=$3 name dir abs_dir
  for name in data state config projects; do
    dir="$abs_home/$name"
    if [ -L "$dir" ] && [ ! -e "$dir" ]; then
      VALIDATION_ERROR="secondmate $name directory must resolve inside the secondmate home"
      return 1
    fi
    if [ -d "$dir" ]; then
      abs_dir=$(cd "$dir" && pwd -P) || {
        VALIDATION_ERROR="secondmate $name directory cannot be resolved"
        return 1
      }
    elif [ -e "$dir" ]; then
      VALIDATION_ERROR="secondmate $name path is not a directory"
      return 1
    else
      abs_dir="$abs_home/$name"
    fi
    if ! path_is_ancestor_of "$abs_home" "$abs_dir"; then
      VALIDATION_ERROR="secondmate $name directory must resolve inside the secondmate home"
      return 1
    fi
    if [ "$abs_dir" = "$abs_active_home" ] || path_is_ancestor_of "$abs_active_home" "$abs_dir"; then
      VALIDATION_ERROR="secondmate $name directory cannot be inside the active firstmate home"
      return 1
    fi
    if [ "$abs_dir" = "$abs_root" ] || path_is_ancestor_of "$abs_root" "$abs_dir"; then
      VALIDATION_ERROR="secondmate $name directory cannot be inside the firstmate repo"
      return 1
    fi
  done
}

validate_secondmate_home() {
  local id=$1 home=$2 abs_home abs_active_home abs_root marker_id
  VALIDATED_HOME=""
  VALIDATION_ERROR=""
  abs_home=$(resolved_existing_dir "$home") || {
    VALIDATION_ERROR="not a directory"
    return 1
  }
  abs_active_home=$(resolved_existing_dir "$FM_HOME") || {
    VALIDATION_ERROR="active firstmate home is not a directory"
    return 1
  }
  abs_root=$(resolved_existing_dir "$FM_ROOT") || {
    VALIDATION_ERROR="firstmate repo is not a directory"
    return 1
  }
  if [ "$abs_home" = "/" ]; then
    VALIDATION_ERROR="secondmate home cannot be the filesystem root"
    return 1
  fi
  if [ "$abs_home" = "$abs_active_home" ]; then
    VALIDATION_ERROR="secondmate home cannot be the active firstmate home"
    return 1
  fi
  if [ "$abs_home" = "$abs_root" ]; then
    VALIDATION_ERROR="secondmate home cannot be the firstmate repo"
    return 1
  fi
  if path_is_ancestor_of "$abs_active_home" "$abs_home"; then
    VALIDATION_ERROR="secondmate home cannot be inside the active firstmate home"
    return 1
  fi
  if path_is_ancestor_of "$abs_root" "$abs_home"; then
    VALIDATION_ERROR="secondmate home cannot be inside the firstmate repo"
    return 1
  fi
  if path_is_ancestor_of "$abs_home" "$abs_active_home"; then
    VALIDATION_ERROR="secondmate home cannot be an ancestor of the active firstmate home"
    return 1
  fi
  if path_is_ancestor_of "$abs_home" "$abs_root"; then
    VALIDATION_ERROR="secondmate home cannot be an ancestor of the firstmate repo"
    return 1
  fi
  validate_operational_dirs "$abs_home" "$abs_active_home" "$abs_root" || return 1
  if [ -L "$abs_home/$SUB_HOME_MARKER" ]; then
    VALIDATION_ERROR="secondmate marker must not be a symlink"
    return 1
  fi
  if [ ! -f "$abs_home/$SUB_HOME_MARKER" ]; then
    VALIDATION_ERROR="not a seeded secondmate home"
    return 1
  fi
  marker_id=$(cat "$abs_home/$SUB_HOME_MARKER" 2>/dev/null || true)
  if [ "$marker_id" != "$id" ]; then
    VALIDATION_ERROR="marked for secondmate ${marker_id:-unknown}, expected $id"
    return 1
  fi
  if [ ! -f "$abs_home/AGENTS.md" ]; then
    VALIDATION_ERROR="not a firstmate home (missing AGENTS.md)"
    return 1
  fi
  if [ ! -d "$abs_home/bin" ]; then
    VALIDATION_ERROR="not a firstmate home (missing bin/)"
    return 1
  fi
  VALIDATED_HOME="$abs_home"
}

# A single fetch refreshes every worktree that shares an object store, so fetch
# each distinct git-common-dir at most once. Used ONLY by the origin base mode;
# the local-HEAD sync never fetches origin.
FETCHED=""
FF_FETCH_RAN=0
fetched_contains() { # <common-dir>
  [ -n "$1" ] || return 1
  case $'\n'"$FETCHED"$'\n' in
    *$'\n'"$1"$'\n'*) return 0 ;;
  esac
  return 1
}

fetch_once() {
  local dir=$1 common
  FF_FETCH_RAN=0
  common=$(git -C "$dir" rev-parse --path-format=absolute --git-common-dir 2>/dev/null || true)
  if fetched_contains "$common"; then
    return 0
  fi
  if ! git -C "$dir" remote get-url origin >/dev/null 2>&1; then
    return 2
  fi
  FF_FETCH_RAN=1
  if git -C "$dir" fetch origin --prune --quiet 2>/dev/null; then
    if [ -n "$common" ]; then
      FETCHED="${FETCHED}${FETCHED:+$'\n'}${common}"
    fi
    FF_IMPORT_SRC_CACHED=""
    return 0
  fi
  return 1
}

# Normalize a local path relative to <base-dir> to its physical directory when
# it exists, or a lexical collapse of . and .. when it does not yet exist.
ff_local_path_identity() { # <path> [<base-dir>]
  local p=$1 base=${2:-} abs seg out="" had_ifs=0 oldifs="" was_noglob=0
  case $p in
    \~/*)
      [ -n "${HOME:-}" ] || return 1
      p=${HOME}/${p#\~/}
      ;;
  esac
  if [ -n "$base" ] && [ -d "$base" ]; then
    base=$(resolved_existing_dir "$base") || base=${2:-}
  fi
  case $p in
    /*) abs=$p ;;
    *) abs=${base:+$base/}$p ;;
  esac
  if [ -d "$abs" ]; then
    ( CDPATH='' cd -- "$abs" 2>/dev/null && pwd -P ) && return 0
  fi
  case $abs in
    /*) ;;
    *) printf '%s\n' "$abs"; return 0 ;;
  esac
  if [ "${IFS+x}" = x ]; then
    had_ifs=1
    oldifs=$IFS
  fi
  case $- in *f*) was_noglob=1 ;; esac
  IFS='/'
  set -f
  for seg in $abs; do
    case $seg in
      '' | .) ;;
      ..) out=${out%/*} ;;
      *) out=$out/$seg ;;
    esac
  done
  if [ "$had_ifs" -eq 1 ]; then
    IFS=$oldifs
  else
    unset IFS
  fi
  [ "$was_noglob" -eq 1 ] || set +f
  printf '%s\n' "${out:-/}"
}

# Classify a Git remote URL as a local filesystem path (matching Git's own rule:
# file://, leading /, ./, ../, no colon, or a slash before the first colon) vs a
# network URL. Echoes the local path (with file:// stripped) on 0, or returns 1.
ff_extract_local_remote_path() { # <url>
  local url=$1 path prefix
  case $url in
    file://*)
      path=${url#file://}
      [ -n "$path" ] || return 1
      printf '%s\n' "$path"
      return 0
      ;;
    *://*)
      return 1
      ;;
    /* | ./* | ../*)
      printf '%s\n' "$url"
      return 0
      ;;
    *:*)
      prefix=${url%%:*}
      case $prefix in
        */*)
          printf '%s\n' "$url"
          return 0
          ;;
        *)
          return 1
          ;;
      esac
      ;;
    *)
      printf '%s\n' "$url"
      return 0
      ;;
  esac
}

# Conservative equivalence check for reusing <src>'s fetched origin target.
# Network URLs must match byte for byte: publication-scope normalization drops
# SSH login and path namespace details that can select a different repository.
# Local origins resolve relative to their own checkout and must name the same
# path as <src>'s origin or <src> itself (as fm-home-seed.sh can create).
# Unproven equivalence falls back to fetching <dir>'s own origin.
origin_matches_import_source() { # <dir> <dir-url> <src> <src-url>
  local dir=$1 dir_url=$2 src=$3 src_url=$4 dir_local src_local dir_id src_id src_abs
  [ -n "$dir_url" ] || return 1
  if ! dir_local=$(ff_extract_local_remote_path "$dir_url"); then
    [ "$dir_url" = "$src_url" ]
    return
  fi
  dir_id=$(ff_local_path_identity "$dir_local" "$dir") || return 1
  src_abs=$(resolve_path "$src")
  [ "$src_abs" = "/" ] || src_abs=${src_abs%/}
  [ "$dir_id" = "$src_abs" ] && return 0
  [ -n "$src_url" ] || return 1
  src_local=$(ff_extract_local_remote_path "$src_url") || return 1
  src_id=$(ff_local_path_identity "$src_local" "$src") || return 1
  [ "$dir_id" = "$src_id" ]
}

# Import one commit into <dir>'s object store from local repository <src>
# without creating or moving any ref or writing FETCH_HEAD (objects only).
# Echoes the verified commit SHA on success.
import_local_commit() { # <dir> <src> <commit>
  local dir=$1 src=$2 commit=$3 commit_sha rev src_default
  [ -n "$src" ] || return 1
  src=$(resolved_existing_dir "$src") || return 1
  ! [ "$dir" -ef "$src" ] || return 1
  ff_is_safe_commit_arg "$commit" || return 1
  commit_sha=$(git -C "$src" rev-parse --verify --quiet "$commit^{commit}" 2>/dev/null || true)
  ff_is_hex_sha "$commit_sha" || return 1
  git -C "$dir" fetch --quiet --no-tags --no-write-fetch-head --recurse-submodules=no --refmap= -- "$src" "$commit_sha" >/dev/null 2>&1 || true
  rev=$(git -C "$dir" rev-parse --verify --quiet "$commit_sha^{commit}" 2>/dev/null || true)
  if [ "$rev" = "$commit_sha" ]; then
    printf '%s\n' "$rev"
    return 0
  fi
  # Fallback for older Git upload-pack builds that decline bare-SHA wants over
  # local transport: fetch the source default branch without a destination
  # refspec (objects only, no ref or FETCH_HEAD write) and re-verify the commit.
  src_default=$(default_branch "$src" 2>/dev/null || true)
  if [ -n "$src_default" ]; then
    git -C "$dir" fetch --quiet --no-tags --no-write-fetch-head --recurse-submodules=no --refmap= -- "$src" "refs/heads/$src_default" >/dev/null 2>&1 || true
    rev=$(git -C "$dir" rev-parse --verify --quiet "$commit_sha^{commit}" 2>/dev/null || true)
    if [ "$rev" = "$commit_sha" ]; then
      printf '%s\n' "$rev"
      return 0
    fi
  fi
  return 1
}

# Per-source cache for import_fetched_origin_from so a multi-mate /updatefirstmate
# sweep inspects the primary checkout at most once.
FF_IMPORT_SRC_CACHED=""
FF_IMPORT_SRC_COMMON=""
FF_IMPORT_SRC_DEFAULT=""
FF_IMPORT_SRC_ORIGIN_REV=""
FF_IMPORT_SRC_ORIGIN_URL=""
FF_ORIGIN_BASE=""
FF_ORIGIN_BASE_REV=""
FF_IMPORT_RAN=0

# When <src> already fetched origin during this pass, reuse its fetched
# origin/<src-default> locally for a standalone clone <dir> instead of issuing
# a redundant network fetch. Sets FF_ORIGIN_BASE and FF_ORIGIN_BASE_REV on 0;
# returns 1 so the caller falls back to fetch_once when <src> has not fetched
# origin or <dir> tracks a genuinely different upstream repository.
import_fetched_origin_from() { # <dir> <src> <default> <local-rev>
  local dir=$1 src=$2 default=$3 local_rev=$4 dir_url cur_origin_rev
  FF_ORIGIN_BASE=""
  FF_ORIGIN_BASE_REV=""
  FF_IMPORT_RAN=0
  [ -n "$src" ] || return 1
  src=$(resolved_existing_dir "$src") || return 1
  ! [ "$dir" -ef "$src" ] || return 1

  if [ "$FF_IMPORT_SRC_CACHED" != "$src" ]; then
    FF_IMPORT_SRC_CACHED=$src
    FF_IMPORT_SRC_COMMON=$(git -C "$src" rev-parse --path-format=absolute --git-common-dir 2>/dev/null || true)
    FF_IMPORT_SRC_DEFAULT=$(default_branch "$src" 2>/dev/null || true)
    FF_IMPORT_SRC_ORIGIN_URL=$(git -C "$src" remote get-url origin 2>/dev/null || true)
    FF_IMPORT_SRC_ORIGIN_REV=""
    if [ -n "$FF_IMPORT_SRC_DEFAULT" ]; then
      FF_IMPORT_SRC_ORIGIN_REV=$(git -C "$src" rev-parse --verify --quiet "refs/remotes/origin/$FF_IMPORT_SRC_DEFAULT^{commit}" 2>/dev/null || true)
    fi
  fi

  fetched_contains "$FF_IMPORT_SRC_COMMON" || return 1
  [ -n "$FF_IMPORT_SRC_DEFAULT" ] && ff_is_hex_sha "$FF_IMPORT_SRC_ORIGIN_REV" || return 1

  dir_url=$(git -C "$dir" remote get-url origin 2>/dev/null || true)
  if [ -z "$dir_url" ]; then
    # Origin-less standalone secondmate: import objects only without inventing a
    # fake refs/remotes/origin/* tracking ref or writing FETCH_HEAD.
    if [ "$local_rev" != "$FF_IMPORT_SRC_ORIGIN_REV" ] \
      && ! git -C "$dir" rev-parse --verify --quiet "$FF_IMPORT_SRC_ORIGIN_REV^{commit}" >/dev/null 2>&1; then
      FF_IMPORT_RAN=1
      git -C "$dir" fetch --quiet --no-tags --no-write-fetch-head --recurse-submodules=no --refmap= -- "$src" "$FF_IMPORT_SRC_ORIGIN_REV" >/dev/null 2>&1 || true
      if ! git -C "$dir" rev-parse --verify --quiet "$FF_IMPORT_SRC_ORIGIN_REV^{commit}" >/dev/null 2>&1; then
        git -C "$dir" fetch --quiet --no-tags --no-write-fetch-head --recurse-submodules=no --refmap= -- "$src" "refs/remotes/origin/$FF_IMPORT_SRC_DEFAULT" >/dev/null 2>&1 || return 1
        git -C "$dir" rev-parse --verify --quiet "$FF_IMPORT_SRC_ORIGIN_REV^{commit}" >/dev/null 2>&1 || return 1
      fi
    fi
    FF_ORIGIN_BASE="$FF_IMPORT_SRC_ORIGIN_REV"
    FF_ORIGIN_BASE_REV="$FF_IMPORT_SRC_ORIGIN_REV"
    return 0
  fi

  [ "$default" = "$FF_IMPORT_SRC_DEFAULT" ] || return 1
  origin_matches_import_source "$dir" "$dir_url" "$src" "$FF_IMPORT_SRC_ORIGIN_URL" || return 1
  cur_origin_rev=$(git -C "$dir" rev-parse --verify --quiet "refs/remotes/origin/$default^{commit}" 2>/dev/null || true)
  if [ "$cur_origin_rev" != "$FF_IMPORT_SRC_ORIGIN_REV" ]; then
    if ! git -C "$dir" rev-parse --verify --quiet "$FF_IMPORT_SRC_ORIGIN_REV^{commit}" >/dev/null 2>&1; then
      FF_IMPORT_RAN=1
      git -C "$dir" fetch --quiet --no-tags --no-write-fetch-head --recurse-submodules=no --refmap= -- "$src" "$FF_IMPORT_SRC_ORIGIN_REV" >/dev/null 2>&1 || true
      if ! git -C "$dir" rev-parse --verify --quiet "$FF_IMPORT_SRC_ORIGIN_REV^{commit}" >/dev/null 2>&1; then
        git -C "$dir" fetch --quiet --no-tags --no-write-fetch-head --recurse-submodules=no --refmap= -- "$src" "refs/remotes/origin/$FF_IMPORT_SRC_DEFAULT" >/dev/null 2>&1 || return 1
        git -C "$dir" rev-parse --verify --quiet "$FF_IMPORT_SRC_ORIGIN_REV^{commit}" >/dev/null 2>&1 || return 1
      fi
    fi
    git -C "$dir" update-ref "refs/remotes/origin/$default" "$FF_IMPORT_SRC_ORIGIN_REV" >/dev/null 2>&1 || return 1
  fi
  FF_ORIGIN_BASE="origin/$default"
  FF_ORIGIN_BASE_REV="$FF_IMPORT_SRC_ORIGIN_REV"
  return 0
}

# Which watched instruction paths changed between FROM (default HEAD) and BASE (comma list).
# These are the files a running agent actually reads or runs: its instructions
# (AGENTS.md, which CLAUDE.md imports via @AGENTS.md), its agent-loaded skills
# (.agents/skills/), and its tooling (bin/). Public skills/ is installer-facing
# and intentionally not part of this watched instruction surface. Neither is
# docs/learnings/: session start points at it and each AFK preflight prints it,
# both from disk, so a change to it needs no re-read.
changed_instr() {
  local dir=$1 base=$2 from=${3:-HEAD} path out="" has_agents=0 has_bin=0 has_skills=0
  while IFS= read -r -d '' path; do
    case "$path" in
      AGENTS.md) has_agents=1 ;;
      bin|bin/*) has_bin=1 ;;
      .agents/skills|.agents/skills/*) has_skills=1 ;;
    esac
  done < <(git -C "$dir" diff --name-only --no-renames -z "$from" "$base" \
    -- AGENTS.md bin .agents/skills 2>/dev/null || true)
  [ "$has_agents" -eq 1 ] && out="AGENTS.md"
  [ "$has_bin" -eq 1 ] && out="$out${out:+, }bin"
  [ "$has_skills" -eq 1 ] && out="$out${out:+, }.agents/skills"
  printf '%s' "$out"
}

# Translate one remote home sync leg's failure into an operator-actionable
# reason. The remote leg refuses a command shape it does not recognize with this
# status, which on this leg can only mean that host's Firstmate copy predates the
# parent-targeted sync it was just asked for; every other failure already carries
# its own diagnostic.
REMOTE_SYNC_UNSUPPORTED_STATUS=2
remote_sync_failure_reason() { # <exit-status> <output>
  if [ "$1" = "$REMOTE_SYNC_UNSUPPORTED_STATUS" ]; then
    printf '%s\n' "the Firstmate copy on that host is too old to sync to this primary's commit; run /updatefirstmate"
    return 0
  fi
  first_line "$2"
}

# Translate a remote inheritance push's combined output into an operator-
# actionable reason. The push prints one "unchanged: <item>" line per item that
# already matched before failing on the item that stopped it, so the plain
# first line usually names an unrelated unchanged item rather than the error;
# prefer the push's own "error: ..." line and fall back to the first line only
# when it emitted none (an interrupted or unrecognized-shape failure).
remote_inherit_failure_reason() { # <output>
  local err
  err=$(printf '%s\n' "$1" | grep -m1 '^error:') || true
  if [ -n "$err" ]; then
    first_line "$err"
  else
    first_line "$1"
  fi
}

dirty_status() {
  local dir=$1 ignore_seed_marker=${2:-no}
  if [ "$ignore_seed_marker" = yes ]; then
    git -C "$dir" status --porcelain 2>/dev/null | awk -v marker="?? $SUB_HOME_MARKER" '$0 != marker { print; exit }'
  else
    git -C "$dir" status --porcelain 2>/dev/null | head -1
  fi
}

secondmate_update_reconcile_marker_path() { # <state> <id>
  local state=$1 id=$2
  case "$id" in *[!A-Za-z0-9._-]*|'') return 1 ;; esac
  printf '%s/.secondmate-update-reconcile/%s.pending\n' "$state" "$id"
}

secondmate_update_reconcile_record() { # <state> <id> <local-commit> <target-commit> <target>
  local state=$1 id=$2 local_commit=$3 target_commit=$4 target=$5 marker parent tmp
  case "$target" in *$'\n'*|*$'\r'*) return 1 ;; esac
  if [ -e "$state" ] || [ -L "$state" ]; then
    state=$(resolved_existing_dir "$state") || return 1
  else
    mkdir -p "$state" || return 1
    state=$(resolved_existing_dir "$state") || return 1
  fi
  marker=$(secondmate_update_reconcile_marker_path "$state" "$id") || return 1
  parent=${marker%/*}
  if [ -e "$parent" ] || [ -L "$parent" ]; then
    [ -d "$parent" ] && [ ! -L "$parent" ] || return 1
  else
    mkdir -p "$parent" || return 1
  fi
  [ ! -L "$marker" ] || return 1
  tmp=$(umask 077; mktemp "$parent/.secondmate-update-reconcile.XXXXXX" 2>/dev/null) || return 1
  {
    printf 'schema=fm-secondmate-update-reconcile.v1\n'
    printf 'id=%s\n' "$id"
    printf 'status=diverged\n'
    printf 'local_commit=%s\n' "$local_commit"
    printf 'target_commit=%s\n' "$target_commit"
    printf 'target=%s\n' "$target"
  } > "$tmp" || { rm -f -- "$tmp"; return 1; }
  chmod 600 "$tmp" || { rm -f -- "$tmp"; return 1; }
  mv -f -- "$tmp" "$marker" || { rm -f -- "$tmp"; return 1; }
  printf '%s\n' "$marker"
}

secondmate_update_reconcile_clear() { # <state> <id>
  local state=$1 marker
  [ -e "$state" ] || [ -L "$state" ] || return 0
  state=$(resolved_existing_dir "$state") || return 1
  marker=$(secondmate_update_reconcile_marker_path "$state" "$2") || return 1
  [ -e "$marker" ] || [ -L "$marker" ] || return 0
  [ ! -L "$marker" ] || return 1
  rm -f -- "$marker"
}

# Prove that merging LOCAL into TARGET from their real merge base adds no tree
# change to TARGET. A temporary index performs the three-way comparison without
# touching the worktree or writing a merge commit. Conflicts or any remaining
# content difference are not redundant and therefore stay diverged.
divergence_is_redundant() { # <dir> <local-commit> <target-commit>
  local dir=$1 local_commit=$2 target_commit=$3 ancestor scratch index result=1
  ancestor=$(git -C "$dir" merge-base "$local_commit" "$target_commit" 2>/dev/null) || return 1
  scratch=$(mktemp -d "${TMPDIR:-/tmp}/fm-ff-redundant.XXXXXX" 2>/dev/null) || return 1
  index="$scratch/index"
  if GIT_INDEX_FILE="$index" git -C "$dir" read-tree -m \
      "$ancestor" "$target_commit" "$local_commit" 2>/dev/null \
    && ! GIT_INDEX_FILE="$index" git -C "$dir" ls-files -u | grep -q . \
    && GIT_INDEX_FILE="$index" git -C "$dir" diff --cached --quiet "$target_commit" --; then
    result=0
  fi
  rm -rf -- "$scratch"
  return "$result"
}

# List this home's LIVE secondmate direct reports from state/<id>.meta records.
# The meta file is the liveness signal; data/secondmates.md is only the fallback
# for durable fields such as home= when an older/incomplete meta lacks them.
# Output is pipe-delimited: id|home|window|meta-file.
live_secondmate_meta_records() {
  local state=$1 registry=${2:-} meta id home window
  [ -d "$state" ] || return 0
  for meta in "$state"/*.meta; do
    [ -f "$meta" ] || continue
    grep -q '^kind=secondmate$' "$meta" 2>/dev/null || continue
    id=$(basename "$meta" .meta)
    home=$(grep '^home=' "$meta" 2>/dev/null | tail -1 | cut -d= -f2- || true)
    if [ -z "$home" ] && [ -n "$registry" ]; then
      home=$(secondmate_registry_field "$registry" "$id" home || true)
    fi
    window=$(grep '^window=' "$meta" 2>/dev/null | tail -1 | cut -d= -f2- || true)
    printf '%s|%s|%s|%s\n' "$id" "$home" "$window" "$meta"
  done
}

# Inspect a worktree in one git invocation: sets FF_WT_CUR (branch name, empty
# when detached), FF_WT_HEAD (40-char commit SHA, empty when unborn), and
# FF_WT_DIRTY (first non-ignored dirty entry, honoring ignore_seed_marker).
# Returns 1 when <dir> is not inside a git work tree.
FF_WT_CUR=""
FF_WT_HEAD=""
FF_WT_DIRTY=""
inspect_worktree_state() { # <dir> <ignore-seed-marker:yes|no>
  local dir=$1 ignore_seed_marker=${2:-no} status_out line
  FF_WT_CUR=""
  FF_WT_HEAD=""
  FF_WT_DIRTY=""
  if ! status_out=$(git -C "$dir" status --porcelain=v2 --branch --untracked-files=normal 2>/dev/null); then
    return 1
  fi
  while IFS= read -r line; do
    case "$line" in
      '# branch.oid '*)
        FF_WT_HEAD=${line#'# branch.oid '}
        [ "$FF_WT_HEAD" != "(initial)" ] || FF_WT_HEAD=""
        ;;
      '# branch.head '*)
        FF_WT_CUR=${line#'# branch.head '}
        [ "$FF_WT_CUR" != "(detached)" ] || FF_WT_CUR=""
        ;;
      '#'*|'') ;;
      *)
        if [ -z "$FF_WT_DIRTY" ]; then
          if [ "$ignore_seed_marker" = yes ] && [ "$line" = "? $SUB_HOME_MARKER" ]; then
            continue
          fi
          FF_WT_DIRTY=$line
        fi
        ;;
    esac
  done <<< "$status_out"
  return 0
}

# Fast-forward one target to a base. Prints its status line. Sets globals for the
# caller:
#   FF_STATUS = updated|current|skipped
#   FF_INSTR  = comma list of changed instruction paths (only when updated)
#
# base_mode selects where the fast-forward base comes from:
#   origin       - fetch origin and advance to origin/<default> (the /updatefirstmate
#                  path); requires an origin remote and network reachability,
#                  unless FF_IMPORT_FROM already fetched origin in this pass and
#                  a local standalone clone can import that exact target locally.
#   <commit-ish> - advance to that LOCAL commit with no origin fetch and no
#                  network dependency (the local-HEAD secondmate sync). A linked
#                  worktree already holds the commit in the shared object store;
#                  when a standalone .git clone lacks it and FF_IMPORT_FROM names
#                  the local primary checkout, that one commit is imported from
#                  local disk (objects only via --no-write-fetch-head --refmap=,
#                  mutating neither refs nor FETCH_HEAD before safety checks)
#                  and fast-forwarded under the same guards.
# Guards are identical in both modes: never force/merge/stash; skip a dirty or
# wrong-branch target and leave its work untouched. An optional secondmate id
# enables the content-equivalent divergence proof and durable marker described
# in this file's header.
FF_STATUS=""
FF_INSTR=""
FF_IMPORT_FROM=""
ff_target() {
  local dir=$1 label=$2 base_mode=$3 allow_detached=${4:-no} ignore_seed_marker=${5:-no}
  local secondmate_id=${6:-} reconciliation_state=${7:-}
  FF_STATUS="skipped"
  FF_INSTR=""

  if [ ! -d "$dir" ]; then
    echo "$label: skipped: not a directory"
    return 0
  fi
  if ! inspect_worktree_state "$dir" "$ignore_seed_marker"; then
    echo "$label: skipped: not a git repo"
    return 0
  fi

  local default="" base="" cur=$FF_WT_CUR local_rev=$FF_WT_HEAD dirty=$FF_WT_DIRTY
  local base_rev="" instr="" before="" after="" out="" short_out="" fetch_rc=0 did_fetch=0
  local import_src=$FF_IMPORT_FROM
  if [ -z "$import_src" ] && [ -n "$secondmate_id" ] && [ -n "${FM_ROOT:-}" ]; then
    import_src=$FM_ROOT
  fi

  # Resolve the fast-forward base from base_mode (see header).
  if [ "$base_mode" = origin ]; then
    default=$(default_branch "$dir" 2>/dev/null || true)
    if [ -z "$default" ] && [ -n "$import_src" ] && { [ -n "$cur" ] || [ "$allow_detached" = yes ]; }; then
      default=$(default_branch "$import_src" 2>/dev/null || true)
    fi
    if [ -z "$default" ]; then
      echo "$label: skipped: cannot determine default branch"
      return 0
    fi
    if [ -n "$import_src" ]; then
      if [ -z "$cur" ] && [ "$allow_detached" != yes ]; then
        echo "$label: skipped: detached HEAD, expected $default"
        return 0
      fi
      if [ -n "$cur" ] && [ "$cur" != "$default" ]; then
        echo "$label: skipped: on $cur, expected $default"
        return 0
      fi
      if [ -n "$dirty" ]; then
        echo "$label: skipped: dirty working tree"
        return 0
      fi
      if [ -z "$local_rev" ]; then
        echo "$label: skipped: cannot read HEAD"
        return 0
      fi
      if is_standalone_git_clone "$dir" \
        && import_fetched_origin_from "$dir" "$import_src" "$default" "$local_rev"; then
        base="$FF_ORIGIN_BASE"
        base_rev="$FF_ORIGIN_BASE_REV"
        [ "$FF_IMPORT_RAN" -eq 1 ] && did_fetch=1
      else
        fetch_rc=0
        fetch_once "$dir" || fetch_rc=$?
        if [ "$fetch_rc" -eq 2 ]; then
          echo "$label: skipped: no origin remote"
          return 0
        elif [ "$fetch_rc" -ne 0 ]; then
          echo "$label: skipped: fetch failed"
          return 0
        fi
        [ "$FF_FETCH_RAN" -eq 1 ] && did_fetch=1
        base="origin/$default"
        base_rev=$(git -C "$dir" rev-parse --verify --quiet "refs/remotes/origin/$default^{commit}" 2>/dev/null || true)
      fi
    else
      fetch_rc=0
      fetch_once "$dir" || fetch_rc=$?
      if [ "$fetch_rc" -eq 2 ]; then
        echo "$label: skipped: no origin remote"
        return 0
      elif [ "$fetch_rc" -ne 0 ]; then
        echo "$label: skipped: fetch failed"
        return 0
      fi
      base="origin/$default"
      base_rev=$(git -C "$dir" rev-parse --verify --quiet "refs/remotes/origin/$default^{commit}" 2>/dev/null || true)
      if [ -z "$base_rev" ]; then
        echo "$label: skipped: $base does not exist"
        return 0
      fi
      if [ "$FF_FETCH_RAN" -eq 1 ]; then
        if ! inspect_worktree_state "$dir" "$ignore_seed_marker"; then
          echo "$label: skipped: not a git repo"
          return 0
        fi
        cur=$FF_WT_CUR
        local_rev=$FF_WT_HEAD
        dirty=$FF_WT_DIRTY
      fi
      if [ -z "$cur" ] && [ "$allow_detached" != yes ]; then
        echo "$label: skipped: detached HEAD, expected $default"
        return 0
      fi
      if [ -n "$cur" ] && [ "$cur" != "$default" ]; then
        echo "$label: skipped: on $cur, expected $default"
        return 0
      fi
      if [ -n "$dirty" ]; then
        echo "$label: skipped: dirty working tree"
        return 0
      fi
    fi
    if [ -z "$base_rev" ]; then
      echo "$label: skipped: $base does not exist"
      return 0
    fi
  else
    base="$base_mode"
    if ! ff_is_safe_commit_arg "$base"; then
      echo "$label: skipped: invalid target commit $base"
      return 0
    fi
    if [ -z "$cur" ] && [ "$allow_detached" != yes ]; then
      default=$(default_branch "$dir" 2>/dev/null || { [ -n "$import_src" ] && default_branch "$import_src" 2>/dev/null; } || true)
      if [ -z "$default" ]; then
        echo "$label: skipped: cannot determine default branch"
        return 0
      fi
      echo "$label: skipped: detached HEAD, expected $default"
      return 0
    fi
    if [ -n "$cur" ]; then
      default=$(default_branch "$dir" 2>/dev/null || { [ -n "$import_src" ] && default_branch "$import_src" 2>/dev/null; } || true)
      if [ -z "$default" ]; then
        echo "$label: skipped: cannot determine default branch"
        return 0
      fi
      if [ "$cur" != "$default" ]; then
        echo "$label: skipped: on $cur, expected $default"
        return 0
      fi
    fi
    if [ -n "$dirty" ]; then
      echo "$label: skipped: dirty working tree"
      return 0
    fi
    if [ -z "$local_rev" ]; then
      echo "$label: skipped: cannot read HEAD"
      return 0
    fi
    if [ "$local_rev" = "$base" ]; then
      base_rev="$local_rev"
    else
      base_rev=$(git -C "$dir" rev-parse --verify --quiet "$base^{commit}" 2>/dev/null || true)
      if [ -z "$base_rev" ] && [ -n "$import_src" ] && is_standalone_git_clone "$dir"; then
        did_fetch=1
        base_rev=$(import_local_commit "$dir" "$import_src" "$base" || true)
      fi
      if [ -z "$base_rev" ]; then
        if is_standalone_git_clone "$dir"; then
          echo "$label: skipped: $base does not exist (standalone clone could not import from ${import_src:-none})"
        else
          echo "$label: skipped: $base does not exist"
        fi
        return 0
      fi
    fi
  fi

  # Re-verify worktree state after any network fetch or local object import so
  # concurrent edits, branch switches, or new commits are never overwritten.
  if [ "$did_fetch" -eq 1 ]; then
    if ! inspect_worktree_state "$dir" "$ignore_seed_marker"; then
      echo "$label: skipped: not a git repo"
      return 0
    fi
    cur=$FF_WT_CUR
    local_rev=$FF_WT_HEAD
    dirty=$FF_WT_DIRTY
    if [ -z "$cur" ] && [ "$allow_detached" != yes ]; then
      if [ -z "$default" ]; then
        default=$(default_branch "$dir" 2>/dev/null || { [ -n "$import_src" ] && default_branch "$import_src" 2>/dev/null; } || true)
      fi
      echo "$label: skipped: detached HEAD, expected ${default:-default branch}"
      return 0
    fi
    if [ -n "$cur" ]; then
      if [ -z "$default" ]; then
        default=$(default_branch "$dir" 2>/dev/null || { [ -n "$import_src" ] && default_branch "$import_src" 2>/dev/null; } || true)
        if [ -z "$default" ]; then
          echo "$label: skipped: cannot determine default branch"
          return 0
        fi
      fi
      if [ "$cur" != "$default" ]; then
        echo "$label: skipped: on $cur, expected $default"
        return 0
      fi
    fi
    if [ -n "$dirty" ]; then
      echo "$label: skipped: dirty working tree"
      return 0
    fi
  fi

  if [ -z "$local_rev" ]; then
    echo "$label: skipped: cannot read HEAD"
    return 0
  fi
  if [ "$local_rev" = "$base_rev" ]; then
    FF_STATUS="current"
    [ -z "$reconciliation_state" ] || secondmate_update_reconcile_clear "$reconciliation_state" "$secondmate_id" || true
    echo "$label: already current"
    return 0
  fi
  if ! git -C "$dir" merge-base --is-ancestor "$local_rev" "$base_rev" 2>/dev/null; then
    if [ -n "$secondmate_id" ] && [ -n "$reconciliation_state" ] \
      && divergence_is_redundant "$dir" "$local_rev" "$base_rev"; then
      instr=$(changed_instr "$dir" "$base_rev" "$local_rev")
      if git -C "$dir" reset --keep "$base_rev" >/dev/null 2>&1; then
        short_out=$(git -C "$dir" show -s --format='%h' "$local_rev" HEAD 2>/dev/null || true)
        before=${short_out%%$'\n'*}
        after=${short_out#*$'\n'}
        FF_STATUS="updated"
        FF_INSTR="$instr"
        secondmate_update_reconcile_clear "$reconciliation_state" "$secondmate_id" || true
        if [ -n "$instr" ]; then
          echo "$label: reconciled redundant divergence $before..$after (instructions changed: $instr)"
        else
          echo "$label: reconciled redundant divergence $before..$after"
        fi
        return 0
      fi
      echo "$label: skipped: redundant divergence could not be reconciled with reset --keep"
      return 0
    fi
    if [ -n "$secondmate_id" ] && [ -n "$reconciliation_state" ]; then
      local marker
      if marker=$(secondmate_update_reconcile_record "$reconciliation_state" "$secondmate_id" "$local_rev" "$base_rev" "$base"); then
        echo "$label: skipped: diverged from $base; reconciliation required (record: $marker)"
      else
        echo "$label: skipped: diverged from $base; reconciliation required, but its durable record could not be written"
      fi
    else
      echo "$label: skipped: diverged from $base"
    fi
    return 0
  fi

  instr=$(changed_instr "$dir" "$base_rev" "$local_rev")
  if ! out=$(git -C "$dir" merge --ff-only "$base_rev" 2>&1); then
    echo "$label: skipped: fast-forward failed: $(first_line "$out")"
    return 0
  fi
  short_out=$(git -C "$dir" show -s --format='%h' "$local_rev" HEAD 2>/dev/null || true)
  before=${short_out%%$'\n'*}
  after=${short_out#*$'\n'}
  FF_STATUS="updated"
  FF_INSTR="$instr"
  [ -z "$reconciliation_state" ] || secondmate_update_reconcile_clear "$reconciliation_state" "$secondmate_id" || true
  if [ -n "$instr" ]; then
    echo "$label: updated $before..$after (instructions changed: $instr)"
  else
    echo "$label: updated $before..$after"
  fi
  return 0
}

# Sweep accumulators. The caller resets both before a sweep and reads
# FF_NUDGE_WINDOWS after.
FF_NUDGE_WINDOWS=""
FF_SEEN_HOMES=""

# Validate and fast-forward one secondmate home, accumulating its stable
# fm-<id> task selector into FF_NUDGE_WINDOWS when it should be live-converged.
# Args:
#   id home window base_mode nudge_requires_instr
# A home is nudged only when it ACTUALLY advanced (FF_STATUS=updated) and has a
# live window. With nudge_requires_instr=yes the advance must also have changed
# the instruction surface (FF_INSTR non-empty): an already-current home, or one
# whose only change was non-instruction tracked files, is left undisturbed. The
# firstmate repo itself (FM_ROOT) is never processed as its own secondmate, and
# each resolved home is processed at most once.
#
# Two optional caller hooks fire from here, each at most once per resolved home:
#   fm_ff_after_instruction_update <id> <home> <window> <instr>
#     the nudge-shaped hook: only for an advance that changed the instruction
#     surface, and only under nudge_requires_instr=yes.
#   fm_ff_after_secondmate_settled <id> <home> <window> <status> <instr>
#     the settled-state hook: for every home this sweep left AT the base with a
#     live window, whether it advanced (status=updated) or was already there
#     (status=current). A home that was SKIPPED is never settled, so a dirty,
#     diverged, offline, or unsafe home never reaches this hook and nothing here
#     forces, stashes, or discards its work. /updatefirstmate uses this hook to
#     reach every live mate that is genuinely on the new bytes, including the
#     ones that needed no advance to get there.
# An undefined hook is simply not called.
process_secondmate() {
  local id=$1 home=$2 window=${3:-} base_mode=$4 nudge_requires_instr=${5:-no} home_real fm_root_real prev_import
  [ -n "$id" ] || return 0
  [ -n "$home" ] || return 0
  fm_root_real=$(resolve_path "$FM_ROOT")
  home_real=$(resolve_path "$home")
  [ "$home_real" != "$fm_root_real" ] || return 0
  if ! validate_secondmate_home "$id" "$home"; then
    echo "secondmate $id: skipped: unsafe home: $VALIDATION_ERROR"
    return 0
  fi
  home_real="$VALIDATED_HOME"
  case " $FF_SEEN_HOMES " in
    *" $home_real "*) return 0 ;;
  esac
  FF_SEEN_HOMES="$FF_SEEN_HOMES $home_real"

  prev_import=$FF_IMPORT_FROM
  [ -n "$FF_IMPORT_FROM" ] || FF_IMPORT_FROM="$fm_root_real"
  ff_target "$home_real" "secondmate $id" "$base_mode" yes yes "$id" "${FM_STATE_OVERRIDE:-$FM_HOME/state}"
  FF_IMPORT_FROM=$prev_import
  if [ -n "$window" ] && { [ "$FF_STATUS" = "updated" ] || [ "$FF_STATUS" = "current" ]; } \
    && type fm_ff_after_secondmate_settled >/dev/null 2>&1; then
    fm_ff_after_secondmate_settled "$id" "$home_real" "$window" "$FF_STATUS" "$FF_INSTR"
  fi
  if [ "$FF_STATUS" = "updated" ] && [ -n "$window" ]; then
    if [ "$nudge_requires_instr" = yes ] && [ -z "$FF_INSTR" ]; then
      return 0
    fi
    FF_NUDGE_WINDOWS="$FF_NUDGE_WINDOWS fm-$id"
    if [ "$nudge_requires_instr" = yes ] && [ -n "$FF_INSTR" ] \
      && type fm_ff_after_instruction_update >/dev/null 2>&1; then
      fm_ff_after_instruction_update "$id" "$home_real" "$window" "$FF_INSTR"
    fi
  fi
}

# Sweep this home's LIVE secondmate direct reports - state/<id>.meta files with
# kind=secondmate - fast-forwarding each to base_mode. Passes base_mode and
# nudge_requires_instr through to process_secondmate. Accumulates into
# FF_NUDGE_WINDOWS / FF_SEEN_HOMES, which the caller resets before and reads after.
# The registry argument is only for home= fallback on older or incomplete meta records.
sweep_live_secondmate_metas() {
  local state=$1 base_mode=$2 nudge_requires_instr=${3:-no} registry=${4:-$FM_HOME/data/secondmates.md} id home window meta
  [ -d "$state" ] || return 0
  while IFS='|' read -r id home window meta; do
    if grep -q '^remote_host=.' "$meta" 2>/dev/null; then continue; fi
    process_secondmate "$id" "$home" "$window" "$base_mode" "$nudge_requires_instr"
  done < <(live_secondmate_meta_records "$state" "$registry")
}
