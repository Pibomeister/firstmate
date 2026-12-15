#!/usr/bin/env bash
# fm-load-lib.sh - host-load throttling for the periodic monitoring paths.
#
# This file is the single owner of the load probe, the throttle threshold,
# and the interval multiplier the heartbeat publication (and the fleet
# snapshot it starts) and the watcher cadences share. When the 1-minute
# load average is above the threshold, periodic monitoring
# runs at four times its ordinary interval;
# when the load falls back, the ordinary interval returns on the very next read, because nothing here is cached.
# The threshold is four times the online CPU count, capped at 200, so a
# host is throttled at the same oversubscription whatever its size (64 on
# a 16-core host, 96 on 24 cores) and never later than the original fixed
# 200. An unreadable CPU count keeps the fixed 200.
# An unreadable load never throttles: a broken probe must not stall
# supervision, so it reads as the ordinary interval.
#
#   fm_load1             print the 1-minute load average, or fail
#   fm_load_cpus         print the online CPU count, or fail
#   fm_load_threshold    print the throttle threshold
#   fm_load_throttled    succeed when the load is above the threshold
#   fm_load_factor       print the current interval multiplier (1 or the factor)
#
# Test seam: with FM_TEST_SEAM=1 the load comes only from FM_LOAD_FILE,
# whose first word stands in for the 1-minute load, read at every call,
# and the CPU count only from FM_LOAD_CPUS.
# Under the seam an unset or unreadable FM_LOAD_FILE is an unreadable load,
# never the host's real load, and an unset FM_LOAD_CPUS is an unreadable
# CPU count, so a suite driving the heartbeat, snapshot,
# or watcher for unrelated behavior stays deterministic on a loaded host.
# Outside the seam the probe reads /proc/loadavg, else sysctl vm.loadavg,
# and the CPU count from getconf _NPROCESSORS_ONLN, else sysctl hw.ncpu,
# cached in FM_LOAD_CPUS_CACHE by a direct call: a long-lived caller primes
# it once with `fm_load_cpus >/dev/null`, so its later command
# substitutions and subshells reuse the count without another probe.
#
# Sourcing this file defines the functions and has no other side effect.

fm_load1() {
  local v=
  if [ "${FM_TEST_SEAM:-}" = 1 ]; then
    [ -n "${FM_LOAD_FILE:-}" ] || return 1
    v=$(awk 'NR==1 { print $1 }' "$FM_LOAD_FILE" 2>/dev/null) || v=
  elif [ -r /proc/loadavg ]; then
    v=$(awk '{ print $1 }' /proc/loadavg 2>/dev/null) || v=
  else
    v=$(sysctl -n vm.loadavg 2>/dev/null | tr -d '{}' | awk '{ print $1 }') || v=
  fi
  case "$v" in
    ''|.|*[!0-9.]*|*.*.*) return 1 ;;
  esac
  printf '%s\n' "$v"
}

fm_load_cpus() {
  local n=
  if [ "${FM_TEST_SEAM:-}" = 1 ]; then
    n=${FM_LOAD_CPUS:-}
  elif [ -n "${FM_LOAD_CPUS_CACHE:-}" ]; then
    n=$FM_LOAD_CPUS_CACHE
  else
    n=$(getconf _NPROCESSORS_ONLN 2>/dev/null) || n=
    case "$n" in '' | *[!0-9]*) n=$(sysctl -n hw.ncpu 2>/dev/null) || n= ;; esac
    case "$n" in '' | 0* | *[!0-9]*) ;; *) FM_LOAD_CPUS_CACHE=$n ;; esac
  fi
  case "$n" in '' | 0* | *[!0-9]*) return 1 ;; esac
  printf '%s\n' "$n"
}

fm_load_threshold() {
  local cpus
  if cpus=$(fm_load_cpus) && [ "${#cpus}" -le 3 ] && [ $((cpus * 4)) -lt 200 ]; then
    printf '%s\n' "$((cpus * 4))"
  else
    printf '200\n'
  fi
}

fm_load_throttled() {
  local load
  load=$(fm_load1) || return 1
  awk -v l="$load" -v t="$(fm_load_threshold)" 'BEGIN { exit !(l + 0 > t + 0) }'
}

fm_load_factor() {
  if fm_load_throttled; then
    printf '4\n'
  else
    printf '1\n'
  fi
}
