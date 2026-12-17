#!/usr/bin/env bash
# fm-host-cache-lib.sh - the per-user, machine-wide cache directory that every
# Firstmate home on a host shares for inputs that are the same for all of them.
#
# Every home on a host (the primary, each local secondmate, holds) reads some
# inputs that do not depend on the home at all. Keeping one copy of those per
# host, instead of one per home, lets N homes pay for one read. Only such
# host-wide data belongs here, never anything private to one home: today that
# is the no-mistakes status snapshot (bin/fm-nm-run-lib.sh), a read-only copy of
# one no-mistakes database, kept per account and daemon database.
# Nothing here may drive a kill, teardown, cleanup, or relaunch: those paths
# read their facts fresh, never from this cache.
#
#   fm_host_cache_dir_into <out-var>
#                       set <out-var> to the cache directory, creating it
#                       owner-only (mode 700) on first use; fail when the cache
#                       is off or the directory is unusable (not a directory, a
#                       symlink, or not owned by this user), so the caller falls
#                       back to its per-home copy. An existing directory costs
#                       no process.
#
# The directory is FM_HOST_CACHE_DIR when set, else
# ${XDG_STATE_HOME:-$HOME/.local/state}/firstmate/host-cache.
# FM_HOST_CACHE_DIR=off turns the shared cache off; tests/lib.sh sets that so a
# suite never shares a host's real cache, and a case that covers sharing sets
# its own directory.
# Writers own atomicity: each producer writes a same-directory temporary file
# and renames it into place, so concurrent readers see a complete old or new
# copy.
#
# Sourcing this file defines the function and has no other side effect.

fm_host_cache_dir_into() {  # <out-var>
  local dir=${FM_HOST_CACHE_DIR:-} base
  [ "$dir" != off ] || return 1
  if [ -z "$dir" ]; then
    base=${XDG_STATE_HOME:-}
    case "$base" in /*) ;; *) base=${HOME:+$HOME/.local/state} ;; esac
    case "$base" in /*) ;; *) return 1 ;; esac
    dir=$base/firstmate/host-cache
  fi
  case "$dir" in /*) ;; *) return 1 ;; esac
  if [ ! -d "$dir" ]; then
    (umask 077; mkdir -p -- "$dir") 2>/dev/null || return 1
  fi
  [ -d "$dir" ] && [ ! -L "$dir" ] && [ -O "$dir" ] || return 1
  printf -v "$1" '%s' "$dir"
}
