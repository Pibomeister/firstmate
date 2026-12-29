#!/usr/bin/env bash
# fm-disk-alarm.sh - read free space on the host data volume before a launch.
#
# Usage:
#   fm-disk-alarm.sh
#       Print the reading and exit 0. ok, warn, pause, stop, absent, and
#       unreadable are all readings. This mode never refuses.
#   fm-disk-alarm.sh --gate crew
#       A fresh crewmate or scout launch. Exit 1 on pause, stop, or unreadable.
#       Exit 0 on ok, warn, and absent.
#   fm-disk-alarm.sh --gate lane
#       A new lane, worktree, or validation run. Exit 1 on stop or unreadable.
#       Exit 0 on ok, warn, pause, and absent.
#   fm-disk-alarm.sh --help
#   fm-disk-alarm.sh --gate placement
#       Placement only, for model reviews and full test suites. Exit 75 when
#       this host is an Apple M4 Max and UnrealEditor or UE4Editor (including
#       their -Cmd processes) runs, load1 is strictly over 60, or Data has
#       strictly under 50 GiB free. Unknown probes add no placement constraint.
#       Crew and lane disk refusals keep exit 1 and take precedence over
#       placement. Reports without a gate remain disk-only. An absent volume
#       disables placement too, including the suite's nonexistent-volume seam;
#       no host identity, load, or process probes run in that case.
#       Place deferred work on M2 Pro, Beelink, ZFlow, or M4 Pro; coordination
#       stays here. This gate never launches remotely or changes live workers.
#       Host identity and load come from sysctl on Darwin; other hosts retain
#       their existing disk admission. There is no priority bypass.
#       Placement-only calls on other hosts exit 0 silently without probing df.
#
# The volume is /System/Volumes/Data. On macOS (uname -s is Darwin), when that
# path is not a directory, including when it is a file, the alarm is not in
# force: both gates allow, and df is not called. On any other host, when that
# path is not a directory, the volume is ${FM_HOME:-$HOME} instead, and a
# fallback path that is missing or whose free space cannot be read is
# unreadable. A directory whose free space cannot be read is unreadable. Both
# gates refuse unreadable the same way they refuse a stop.
#
# Levels are strict less-than comparisons of df -Pk Available, in 1024-byte
# blocks. This header is the only statement of the numbers:
#   under 5 GiB  (5242880)  stop
#   under 10 GiB (10485760) pause
#   under 15 GiB (15728640) warn
#   otherwise               ok
# Exactly 15 GiB is ok. Exactly 10 GiB is warn. Exactly 5 GiB is pause.
# A stop includes pause and warn. A pause includes warn.
#
# Stdout is one machine line, except --help and a usage error, which print
# nothing on stdout and do not probe:
#   disk-alarm: level=<ok|warn|pause|stop|absent|unreadable> free_kib=<n|unknown> volume=<path>
#
# Stderr carries one human line for warn, pause, stop, and unreadable, including
# when a gate allows:
#   disk-alarm: WARN free space on <volume> is under 15 GiB (<gib> GiB free); tell the captain. Launch may continue.
#   disk-alarm: PAUSE free space on <volume> is under 10 GiB (<gib> GiB free); no new crewmate launch. Place this work on another host or cloud. Do not retry it on this host.
#   disk-alarm: STOP free space on <volume> is under 5 GiB (<gib> GiB free); no new lane, worktree, or gate. Place this work on another host or cloud. Do not retry it on this host.
#   disk-alarm: STOP free space on <volume> could not be read; no new lane, worktree, or gate. Place this work on another host or cloud. Do not retry it on this host.
# <gib> is free_kib / 1048576 printed to one decimal. A value that is still
# under a threshold can round to that threshold's whole number. The level and
# the "under N GiB" phrase are the decision.
#
# Exit 2 is a usage error: an unknown flag, --gate without crew or lane, or
# extra arguments. Usage errors do not probe.
#
# FM_DISK_ALARM_VOLUME replaces the volume only when FM_TEST_SEAM=1, and then
# no host fallback applies. Any other launch probes the volume chosen above.
#
# This script does not notify a leash. A separate host check does that.
# "tell the captain" is an instruction to whoever reads a warn line.
# A refusal is not a retry on this host. Place the work on another host or cloud.
# bin/fm-disk-retry.sh records a refused crew launch and dispatches it again
# when this gate admits a launch again.
set -u

WARN_KIB=15728640
PAUSE_KIB=10485760
STOP_KIB=5242880
KIB_PER_GIB=1048576
DEFAULT_VOLUME=/System/Volumes/Data

usage() {
  sed -n '2,/^set -u/p' "$0" | sed '$d; s/^# \{0,1\}//'
}

usage_error() {
  echo "usage: fm-disk-alarm.sh [--gate crew|lane|placement|--help]" >&2
  exit 2
}

kib_below() {
  awk -v a="$1" -v b="$2" 'BEGIN { exit !(a < b) }'
}

gib_of() {
  awk -v k="$1" -v d="$2" 'BEGIN { printf "%.1f", k / d }'
}

is_m4_max() {
  [ "$(uname -s 2>/dev/null)" = Darwin ] \
    && [ "$(sysctl -n machdep.cpu.brand_string 2>/dev/null)" = 'Apple M4 Max' ]
}

gate=
if [ $# -eq 0 ]; then
  :
elif [ $# -eq 1 ] && { [ "$1" = --help ] || [ "$1" = -h ]; }; then
  usage
  exit 0
elif [ $# -eq 2 ] && [ "$1" = --gate ]; then
  case "$2" in
    crew | lane | placement) gate=$2 ;;
    *) usage_error ;;
  esac
else
  usage_error
fi

volume=$DEFAULT_VOLUME
host_fallback=0
if [ "${FM_TEST_SEAM:-}" = 1 ] && [ -n "${FM_DISK_ALARM_VOLUME:-}" ]; then
  volume=$FM_DISK_ALARM_VOLUME
elif [ ! -d "$volume" ] && [ "$(uname -s 2>/dev/null)" != Darwin ]; then
  volume=${FM_HOME:-${HOME:-}}
  host_fallback=1
fi

if [ "$gate" = placement ]; then
  [ -d "$volume" ] || exit 0
  is_m4_max || exit 0
fi

level=absent
free=unknown
if [ "$host_fallback" = 1 ] && [ ! -d "$volume" ]; then
  level=unreadable
elif [ -d "$volume" ]; then
  avail=$(df -Pk "$volume" 2>/dev/null | awk 'NR == 2 { print $4 }') || avail=
  case "$avail" in
    '' | *[!0-9]*)
      level=unreadable
      free=unknown
      ;;
    *)
      free=$avail
      if kib_below "$free" "$STOP_KIB"; then
        level=stop
      elif kib_below "$free" "$PAUSE_KIB"; then
        level=pause
      elif kib_below "$free" "$WARN_KIB"; then
        level=warn
      else
        level=ok
      fi
      ;;
  esac
fi

printf 'disk-alarm: level=%s free_kib=%s volume=%s\n' "$level" "$free" "$volume"

if [ "$gate" != placement ]; then
case "$level" in
  warn)
    gib=$(gib_of "$free" "$KIB_PER_GIB")
    printf 'disk-alarm: WARN free space on %s is under 15 GiB (%s GiB free); tell the captain. Launch may continue.\n' \
      "$volume" "$gib" >&2
    ;;
  pause)
    gib=$(gib_of "$free" "$KIB_PER_GIB")
    printf 'disk-alarm: PAUSE free space on %s is under 10 GiB (%s GiB free); no new crewmate launch. Place this work on another host or cloud. Do not retry it on this host.\n' \
      "$volume" "$gib" >&2
    ;;
  stop)
    gib=$(gib_of "$free" "$KIB_PER_GIB")
    printf 'disk-alarm: STOP free space on %s is under 5 GiB (%s GiB free); no new lane, worktree, or gate. Place this work on another host or cloud. Do not retry it on this host.\n' \
      "$volume" "$gib" >&2
    ;;
  unreadable)
    printf 'disk-alarm: STOP free space on %s could not be read; no new lane, worktree, or gate. Place this work on another host or cloud. Do not retry it on this host.\n' \
      "$volume" >&2
    ;;
esac
fi

# Preserve disk-refusal status and the spawn caller's local retry record.
case "$gate:$level" in
  crew:pause | crew:stop | crew:unreadable | lane:stop | lane:unreadable) exit 1 ;;
esac

# Keep placement in the same executable as disk admission so spawn, review,
# validation, and retry callers cannot disagree about the host's verdict.
if [ -n "$gate" ] && [ "$level" != absent ] && is_m4_max; then
  reasons=
  if pgrep -x 'UnrealEditor|UE4Editor|UnrealEditor-Cmd|UE4Editor-Cmd' >/dev/null 2>&1; then
    reasons=unreal
  fi
  load=$(sysctl -n vm.loadavg 2>/dev/null | awk '{gsub(/[{}]/, ""); print $1}')
  case "$load" in
    '' | *[!0-9.]* | *.*.* | .) : ;;
    *)
      if awk -v value="$load" 'BEGIN { exit !(value > 60) }'; then
        reasons="${reasons:+$reasons,}load"
      fi
      ;;
  esac
  if [ "$free" != unknown ] && kib_below "$free" 52428800; then
    reasons="${reasons:+$reasons,}data"
  fi
  if [ -n "$reasons" ]; then
    printf 'deferred: placement: Apple M4 Max reason=%s; place new lanes, reviews and full test suites on M2 Pro, Beelink, ZFlow or M4 Pro; coordination stays on M4 Max.\n' "$reasons" >&2
    exit 75
  fi
fi

exit 0
