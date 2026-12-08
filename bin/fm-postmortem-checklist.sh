#!/usr/bin/env bash
# fm-postmortem-checklist.sh - the overnight postmortem receipt checklist.
#
# The 07:45 overnight-postmortem order is a checklist with one row per
# machine: M3, Studio, Hetzner, and the local home. A row closes only when
# that machine's artifact receipt verifies: the recorded artifact path
# exists as a readable regular file and its sha256 content hash matches
# the hash the receipt recorded (the artifact receipt shape shared with
# the delegated-agent progress contract: path plus content hash). A row
# with no receipt, a missing artifact, or a mismatched hash stays open.
#
# Usage:
#   fm-postmortem-checklist.sh start [--night <YYYY-MM-DD>]
#       Open the checklist for a night. Idempotent; prints the night.
#   fm-postmortem-checklist.sh receipt --machine <name> --path <path> \
#       --hash <sha256> [--night <YYYY-MM-DD>]
#       Record one machine's artifact receipt. Recording never closes a
#       row by itself; it prints that row's verified state after recording.
#   fm-postmortem-checklist.sh check [--night <YYYY-MM-DD>]
#       Print one tab-separated row per machine,
#       <machine><TAB>closed|open<TAB><path-or-reason>, in machine order.
#       Exit 0 only when every row is closed, 1 when any row is open,
#       2 when no checklist exists for the night.
#   fm-postmortem-checklist.sh open [--night <YYYY-MM-DD>]
#       Print only the open rows, in the same shape as `check`.
#       Exit 0; an unopened night lists every machine as missing.
#   fm-postmortem-checklist.sh collect [--since <epoch>]
#       Open mornings due at 07:45 and print retained open rows.
#       Nights name the morning of collection; --night defaults to today.
#       Inbox note bodies may contain a tab-separated receipt line:
#       postmortem-receipt<TAB>night<TAB>machine<TAB>absolute-path<TAB>sha256
#       Pending and handled notes both count; their id supplies the epoch.
#
# Collection uses the process-local timezone; 07:45 is a due time, not a
# scheduled invocation. `collect` opens today's checklist once due, even
# when --since is later than 07:45 (or in the future due to clock skew).
# It also backfills due mornings from --since through now (bounded to at
# most 31 days of backfill) and rechecks every ledger night through today.
# Historical rows can reopen if their artifacts change.
# Output contains only open rows, with the night prefixed to each detail.
# Collection exits 0 even with open rows, and nonzero on collection failure.
# Unreadable receipt inputs, symlinks, non-regular/oversized files, or failed
# hash verification keep rows open.
#
# State: an append-only tab-separated ledger at
# ${FM_STATE_OVERRIDE:-$FM_HOME/state}/postmortem-checklist.tsv. Rows are
# <night><TAB><machine><TAB><event><TAB><path><TAB><hash><TAB><epoch>
# with event `opened` (machine `-`, from `start`) or `receipt`.
# The last ledger receipt by append order competes with inbox receipts
# by epoch; conflicting ties between candidates stay open.
# Identical path/hash ties agree; hash letter case does not matter.
# A checklist exists for `check` and `start` once a ledger row names it,
# so a CLI receipt before `start` opens the other machines' rows too.
# Inbox receipts alone do not create a checklist.
# CLI receipt paths are stored as absolute paths against the caller's
# working directory; inbox receipts must already use absolute paths.
# --night requires a valid Gregorian YYYY-MM-DD date; collection skips
# invalid dates in existing ledger rows without discarding valid history.
#
# This script records and verifies receipts only. It never writes any
# machine's postmortem content. bin/fm-afk-return.sh reads the open rows
# through `collect` and names each unclosed machine in the morning return
# brief's "Waiting on you" section. A return at or after 07:45 names missing
# machines without requiring a manual `start`; no separate timer is armed.
# Regression coverage: tests/fm-postmortem-checklist.test.sh and
# tests/fm-afk-return.test.sh.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/fm-bash-compat-lib.sh
[ ! -f "$SCRIPT_DIR/fm-bash-compat-lib.sh" ] || . "$SCRIPT_DIR/fm-bash-compat-lib.sh"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
LEDGER="$STATE/postmortem-checklist.tsv"
RECEIPT_ROWS=""
RECEIPTS_READABLE=0
MAX_ARTIFACT_BYTES=16777216
MAX_STATE_BYTES=16777216
MAX_BACKFILL_DAYS=31

# The fixed machine roster, in checklist order. The local home's row is
# named `local`.
MACHINES="M3 Studio Hetzner local"

usage() {
  sed -n '2,32p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

die() {  # <message> [code]
  printf 'fm-postmortem-checklist: %s\n' "$1" >&2
  exit "${2:-1}"
}

valid_night() {  # <YYYY-MM-DD>
  local year month day days
  case "$1" in
    [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]) ;;
    *) return 1 ;;
  esac
  year=$((10#${1:0:4})); month=$((10#${1:5:2})); day=$((10#${1:8:2}))
  [ "$year" -ge 1 ] && [ "$month" -ge 1 ] && [ "$month" -le 12 ] && [ "$day" -ge 1 ] || return 1
  case "$month" in
    4|6|9|11) days=30 ;;
    2)
      days=28
      if ((year % 400 == 0 || (year % 4 == 0 && year % 100 != 0))); then days=29; fi ;;
    *) days=31 ;;
  esac
  [ "$day" -le "$days" ]
}

valid_machine() {  # <name>
  local m
  for m in $MACHINES; do
    [ "$m" = "$1" ] && return 0
  done
  return 1
}

valid_hash() {  # <sha256 hex>
  case "$1" in
    *[!0-9a-fA-F]*) return 1 ;;
  esac
  [ "${#1}" -eq 64 ]
}

# Hash a verified regular artifact file without following symlinks or TOCTOU.
# Prints the sha256 hex digest on stdout and exits:
#   0: verified regular file hashed successfully
#   2: file does not exist (ENOENT / ENOTDIR)
#   3: unsafe / invalid target (symlink, non-regular, /dev|/proc|/sys, .., oversized, unreadable)
#   4: hash tool unavailable or returned failure
hash_verified_artifact() {  # <path>
  python3 - "$1" "$MAX_ARTIFACT_BYTES" <<'PYHASH'
import errno
import os
import shutil
import stat
import subprocess
import sys

path = sys.argv[1]
max_bytes = int(sys.argv[2])

if not path.startswith("/") or "\x00" in path:
    sys.exit(3)
if ".." in path.split("/"):
    sys.exit(3)
for blocked in ("/dev/", "/proc/", "/sys/"):
    if path.startswith(blocked) or path == blocked[:-1]:
        sys.exit(3)

flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)
try:
    fd = os.open(path, flags)
except OSError as exc:
    if exc.errno in (errno.ENOENT, errno.ENOTDIR):
        sys.exit(2)
    sys.exit(3)

try:
    st = os.fstat(fd)
    if not stat.S_ISREG(st.st_mode) or st.st_size > max_bytes:
        sys.exit(3)
    shasum_bin = shutil.which("shasum")
    sha256sum_bin = shutil.which("sha256sum")
    if shasum_bin:
        cmd = [shasum_bin, "-a", "256"]
    elif sha256sum_bin:
        cmd = [sha256sum_bin]
    else:
        sys.exit(4)
    proc = subprocess.Popen(
        cmd,
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
    )
    total = 0
    try:
        while True:
            chunk = os.read(fd, 65536)
            if not chunk:
                break
            total += len(chunk)
            if total > max_bytes:
                proc.kill()
                proc.wait()
                sys.exit(3)
            try:
                proc.stdin.write(chunk)
            except BrokenPipeError:
                break
        try:
            proc.stdin.close()
        except BrokenPipeError:
            pass
        out = proc.stdout.read()
        proc.stdout.close()
        rc = proc.wait()
    except OSError:
        proc.kill()
        proc.wait()
        sys.exit(4)
    if rc != 0:
        sys.exit(4)
    tokens = out.decode("ascii", errors="replace").split()
    if not tokens:
        sys.exit(4)
    print(tokens[0])
finally:
    os.close(fd)
PYHASH
}

night_exists() {  # <night>
  if [ "$RECEIPTS_READABLE" -eq 1 ]; then
    awk -F '\t' -v night="$1" '$1 == night && $3 != "inbox-receipt" { found = 1 } END { exit !found }' <<< "$RECEIPT_ROWS"
    return
  fi
  [ ! -L "$LEDGER" ] && [ -f "$LEDGER" ] || return 1
  awk -F '\t' -v night="$1" '$1 == night { found = 1 } END { exit !found }' "$LEDGER"
}

load_receipts() {
  RECEIPT_ROWS=$(python3 - "$LEDGER" "$STATE/inbox" "$MAX_STATE_BYTES" <<'PYRECEIPTS'
import os
import stat
import sys
from pathlib import Path

ledger = Path(sys.argv[1])
inbox = Path(sys.argv[2])
max_bytes = int(sys.argv[3])


def read_bounded_regular(path, ignore_missing):
    try:
        st = os.lstat(str(path))
    except FileNotFoundError:
        if ignore_missing:
            return None
        sys.exit(1)
    if stat.S_ISLNK(st.st_mode) or not stat.S_ISREG(st.st_mode) or st.st_size > max_bytes:
        sys.exit(1)
    try:
        with open(str(path), "r", encoding="utf-8", errors="replace") as fh:
            fst = os.fstat(fh.fileno())
            if not stat.S_ISREG(fst.st_mode) or fst.st_size > max_bytes:
                sys.exit(1)
            data = fh.read(max_bytes + 1)
    except FileNotFoundError:
        if ignore_missing:
            return None
        sys.exit(1)
    if len(data) > max_bytes:
        sys.exit(1)
    return data


def split_lf(text):
    if not text:
        return []
    lines = text.split("\n")
    if lines and lines[-1] == "":
        lines.pop()
    return [line[:-1] if line.endswith("\r") else line for line in lines]


ledger_text = read_bounded_regular(ledger, ignore_missing=True)
if ledger_text is not None:
    for line in split_lf(ledger_text):
        print(line)

for directory in (inbox, inbox / "handled"):
    try:
        dst = os.lstat(str(directory))
    except FileNotFoundError:
        continue
    if stat.S_ISLNK(dst.st_mode) or not stat.S_ISDIR(dst.st_mode):
        sys.exit(1)
    try:
        entries = sorted(directory.iterdir(), key=lambda p: p.name)
    except FileNotFoundError:
        continue
    for note in entries:
        if not note.name.endswith(".note"):
            continue
        epoch = note.name.split("-", 1)[0]
        if not epoch.isascii() or not epoch.isdecimal() or not (1 <= len(epoch) <= 15):
            continue
        text = read_bounded_regular(note, ignore_missing=True)
        if text is None:
            continue
        body = False
        for line in split_lf(text):
            if line == "--":
                body = True
                continue
            fields = line.split("\t")
            if body and len(fields) == 5 and fields[0] == "postmortem-receipt":
                print("\t".join((fields[1], fields[2], "inbox-receipt", fields[3], fields[4], epoch)))
PYRECEIPTS
  ) || return 1
  RECEIPTS_READABLE=1
}

# The latest recorded receipt for one machine and night:
# prints <path><TAB><hash>, empty when none was recorded.
latest_receipt() {  # <night> <machine>
  [ "$RECEIPTS_READABLE" -eq 1 ] || return 1
  awk -F '\t' -v night="$1" -v machine="$2" '
    function consider(epoch, candidate_path, candidate_hash) {
      if (epoch !~ /^[0-9]{1,15}$/) return
      if (!seen || epoch + 0 > latest) {
        seen = 1; latest = epoch + 0; path = candidate_path; hash = tolower(candidate_hash); conflict = 0
      } else if (epoch + 0 == latest && (candidate_path != path || tolower(candidate_hash) != hash)) {
        conflict = 1
      }
    }
    $1 == night && $2 == machine && $3 == "receipt" {
      ledger_seen = 1; ledger_epoch = $6; ledger_path = $4; ledger_hash = $5
    }
    $1 == night && $2 == machine && $3 == "inbox-receipt" { consider($6, $4, $5) }
    END {
      if (ledger_seen) consider(ledger_epoch, ledger_path, ledger_hash)
      if (conflict) exit 1
      if (seen) printf "%s\t%s\n", path, hash
    }' <<< "$RECEIPT_ROWS"
}

# One machine's verified row: <machine><TAB>closed|open<TAB><detail>.
machine_row() {  # <night> <machine>
  local night=$1 machine=$2 receipt path hash actual hash_rc
  if ! receipt=$(latest_receipt "$night" "$machine"); then
    printf '%s\topen\tartifact receipt could not be verified\n' "$machine"
    return 0
  fi
  if [ -z "$receipt" ]; then
    printf '%s\topen\tno artifact receipt recorded\n' "$machine"
    return 0
  fi
  path=$(printf '%s' "$receipt" | cut -f1)
  hash=$(printf '%s' "$receipt" | cut -f2)
  hash=$(printf '%s' "$hash" | tr 'A-F' 'a-f')
  if [[ "$path" != /* ]] || ! valid_hash "$hash"; then
    printf '%s\topen\tinvalid artifact receipt\n' "$machine"
    return 0
  fi
  actual=$(hash_verified_artifact "$path")
  hash_rc=$?
  if [ "$hash_rc" -eq 2 ]; then
    printf '%s\topen\tartifact missing at recorded path: %s\n' "$machine" "$path"
    return 0
  elif [ "$hash_rc" -eq 3 ]; then
    printf '%s\topen\tinvalid artifact target (symlink, unsafe path, or oversized file): %s\n' "$machine" "$path"
    return 0
  elif [ "$hash_rc" -ne 0 ] || ! valid_hash "$actual"; then
    printf '%s\topen\tartifact hash verification failed for %s\n' "$machine" "$path"
    return 0
  fi
  actual=$(printf '%s' "$actual" | tr 'A-F' 'a-f')
  if [ "$actual" != "$hash" ]; then
    printf '%s\topen\tartifact hash mismatch for %s\n' "$machine" "$path"
    return 0
  fi
  printf '%s\tclosed\t%s\n' "$machine" "$path"
}

print_rows() {  # <night> <all|open>
  local night=$1 mode=$2 machine row state open_count=0
  for machine in $MACHINES; do
    row=$(machine_row "$night" "$machine") || row="$machine"$'\topen\tartifact verification failed'
    state=$(printf '%s' "$row" | cut -f2)
    [ "$state" = open ] && open_count=$((open_count + 1))
    if [ "$mode" = all ] || [ "$state" = open ]; then
      printf '%s\n' "$row"
    fi
  done
  if [ "$mode" = all ]; then
    [ "$open_count" -eq 0 ]
  else
    return 0
  fi
}

append_row() {  # <night> <machine> <event> <path> <hash>
  mkdir -p "$STATE" || die "cannot create state directory $STATE"
  [ ! -L "$LEDGER" ] || die "refusing symlink ledger $LEDGER"
  [ ! -e "$LEDGER" ] || [ -f "$LEDGER" ] || die "ledger is not a regular file: $LEDGER"
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" "$5" "$(date +%s)" >> "$LEDGER" \
    || die "cannot append to $LEDGER"
}

parse_night() {  # consumes [--night <date>] from $@; prints the night
  local night=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --night)
        [ $# -ge 2 ] || die "--night needs a YYYY-MM-DD date" 2
        night=$2; shift 2 ;;
      *) die "unknown argument: $1" 2 ;;
    esac
  done
  [ -n "$night" ] || night=$(date +%F)
  valid_night "$night" || die "night must be YYYY-MM-DD, got: $night" 2
  printf '%s' "$night"
}

cmd_start() {
  local night
  night=$(parse_night "$@") || exit $?
  if ! night_exists "$night"; then
    append_row "$night" - opened "" ""
  fi
  printf 'night=%s machines=%s\n' "$night" "$MACHINES"
}

cmd_receipt() {
  local machine="" path="" hash="" night=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --machine) [ $# -ge 2 ] || die "--machine needs a name" 2; machine=$2; shift 2 ;;
      --path) [ $# -ge 2 ] || die "--path needs a path" 2; path=$2; shift 2 ;;
      --hash) [ $# -ge 2 ] || die "--hash needs a sha256 hash" 2; hash=$2; shift 2 ;;
      --night) [ $# -ge 2 ] || die "--night needs a YYYY-MM-DD date" 2; night=$2; shift 2 ;;
      *) die "unknown argument: $1" 2 ;;
    esac
  done
  [ -n "$machine" ] || die "receipt needs --machine <name>" 2
  valid_machine "$machine" || die "unknown machine: $machine (expected one of: $MACHINES)" 2
  [ -n "$path" ] || die "receipt needs --path <path>" 2
  case "$path" in
    /*) ;;
    *) path="$PWD/$path" ;;
  esac
  case "$path" in
    *$'\t'*|*$'\r'*|*$'\n'*|*$'\v'*|*$'\f'*) die "artifact path contains a ledger delimiter" 2 ;;
    */../*|*/..) die "artifact path must not contain .. segments" 2 ;;
  esac
  [ -n "$hash" ] || die "receipt needs --hash <sha256>" 2
  valid_hash "$hash" || die "hash must be 64 hex sha256 characters" 2
  hash=$(printf '%s' "$hash" | tr 'A-F' 'a-f')
  [ -n "$night" ] || night=$(date +%F)
  valid_night "$night" || die "night must be YYYY-MM-DD, got: $night" 2
  append_row "$night" "$machine" receipt "$path" "$hash"
  load_receipts || :
  machine_row "$night" "$machine"
}

cmd_check() {  # <all|open> [args...]
  local mode=$1
  shift
  local night
  night=$(parse_night "$@") || exit $?
  load_receipts || :
  if [ "$mode" = all ] && [ "$RECEIPTS_READABLE" -eq 1 ]; then
    night_exists "$night" || die "no postmortem checklist for night $night" 2
  fi
  print_rows "$night" "$mode"
}

cmd_collect() {
  local since="" now nights night machine state detail rc=0 dates_rc=0
  now=$(date +%s) || return 1
  while [ $# -gt 0 ]; do
    case "$1" in
      --since) [ $# -ge 2 ] || die "--since needs an epoch" 2; since=$2; shift 2 ;;
      *) die "unknown argument: $1" 2 ;;
    esac
  done
  if [ -n "$since" ]; then
    case "$since" in
      *[!0-9]*) die "--since must be a non-negative integer epoch, got: $since" 2 ;;
    esac
  fi
  if ! load_receipts; then
    print_rows "" open
    return 1
  fi
  nights=$(python3 - "$since" "$now" "$MAX_BACKFILL_DAYS" 3<<< "$RECEIPT_ROWS" <<'PYDATES'
import datetime as dt
import os
import sys

end = dt.datetime.fromtimestamp(int(sys.argv[2]))
max_days = int(sys.argv[3])
if sys.argv[1]:
    try:
        start = dt.datetime.fromtimestamp(int(sys.argv[1]))
    except (ValueError, OverflowError, OSError):
        sys.exit(2)
else:
    start = end.replace(hour=0, minute=0, second=0, microsecond=0)
nights = set()
for row in os.fdopen(3, encoding="utf-8", errors="replace"):
    fields = row.rstrip("\r\n").split("\t")
    if len(fields) >= 3 and fields[2] != "inbox-receipt":
        try:
            night = dt.date.fromisoformat(fields[0])
        except ValueError:
            continue
        if night <= end.date():
            nights.add(night)
today_due = dt.datetime.combine(end.date(), dt.time(7, 45))
if today_due <= end:
    nights.add(end.date())
if start <= end:
    earliest_day = end.date() - dt.timedelta(days=max_days)
    day = max(start.date(), earliest_day)
    while day <= end.date():
        due = dt.datetime.combine(day, dt.time(7, 45))
        if due <= end and due >= start:
            nights.add(day)
        day += dt.timedelta(days=1)
for night in sorted(nights):
    print(night.isoformat())
PYDATES
  ) || dates_rc=$?
  if [ "$dates_rc" -eq 2 ]; then
    die "--since epoch out of range: $since" 2
  elif [ "$dates_rc" -ne 0 ]; then
    for machine in $MACHINES; do
      printf '%s\topen\tpostmortem collection failed; receipts unverified\n' "$machine"
    done
    return 1
  fi
  while IFS= read -r night; do
    [ -n "$night" ] || continue
    (cmd_start --night "$night") >/dev/null || rc=1
    print_rows "$night" open | while IFS=$'\t' read -r machine state detail; do
      printf '%s\t%s\t%s: %s\n' "$machine" "$state" "$night" "$detail"
    done || rc=1
  done <<< "$nights"
  return "$rc"
}

case "${1:-}" in
  collect) shift; cmd_collect "$@" ;;
  start) shift; cmd_start "$@" ;;
  receipt) shift; cmd_receipt "$@" ;;
  check) shift; cmd_check all "$@" ;;
  open) shift; cmd_check open "$@" ;;
  --help|-h|help|"") usage ;;
  *) die "unknown command: $1 (expected start, receipt, check, open, or collect)" 2 ;;
esac
