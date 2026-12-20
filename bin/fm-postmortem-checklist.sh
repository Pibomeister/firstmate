#!/usr/bin/env bash
# fm-postmortem-checklist.sh - the overnight postmortem receipt checklist.
#
# Tracks one checklist row per configured machine (default: local; configure
# additional hosts such as host-a, host-b, local via FM_POSTMORTEM_MACHINES
# or $FM_HOME/config/postmortem-machines). A row closes only when that
# machine's artifact receipt verifies: the recorded artifact path resolves
# outside /dev, /proc, and /sys, opens without following symlinks as a
# readable regular file within the size bound, and its sha256 content hash
# matches the hash the receipt recorded (the artifact receipt shape shared
# with the delegated-agent progress contract: path plus content hash). A row
# with no receipt, a missing artifact, an invalid target, or a mismatched
# hash stays open.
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
#       Open mornings due at the morning cutoff (7:45 local time) and print
#       retained open rows. Nights name the morning of collection; --night
#       defaults to today. Inbox note bodies may contain a tab-separated
#       receipt line:
#       postmortem-receipt<TAB>night<TAB>machine<TAB>absolute-path<TAB>sha256
#       Pending and handled notes both count; their id supplies the epoch.
#
# Configuration:
#   FM_POSTMORTEM_MACHINES (whitespace- or comma-separated machine names)
#       overrides $FM_HOME/config/postmortem-machines (whitespace- or
#       comma-separated names; # comments and blank lines are ignored).
#       When neither supplies names, the roster defaults to `local`.
#
# Collection uses the process-local timezone; the morning cutoff (7:45 local)
# is a due time, not a scheduled invocation. `collect` opens today's checklist
# once due, even when --since is later than the morning cutoff (or in the
# future due to clock skew). It also backfills due mornings from --since
# through now (bounded to at most 31 days of backfill) and rechecks every
# ledger night through today. Historical rows can reopen if their artifacts
# change. Output contains only open rows, with the night prefixed to each
# detail. Collection exits 0 even with open rows, and nonzero on collection
# failure. Unreadable receipt inputs, symlinks, FIFOs, non-regular/oversized
# files, or failed hash verification keep rows open.
#
# State: an append-only tab-separated ledger at
# ${FM_STATE_OVERRIDE:-$FM_HOME/state}/postmortem-checklist.tsv. Rows are
# <night><TAB><machine><TAB><event><TAB><path><TAB><hash><TAB><epoch>
# with event `opened` (machine `-`, from `start`) or `receipt`.
# All state, config, and append operations open targets directly with
# O_NOFOLLOW | O_NONBLOCK and verify S_ISREG on the opened file descriptor
# before reading or writing, bounding reads in bytes.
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
# brief's "Waiting on you" section. A return at or after the morning cutoff
# names missing machines without requiring a manual `start`; no separate
# timer is armed.
# Regression coverage: tests/fm-postmortem-checklist.test.sh and
# tests/fm-afk-return.test.sh.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/fm-bash-compat-lib.sh
[ ! -f "$SCRIPT_DIR/fm-bash-compat-lib.sh" ] || . "$SCRIPT_DIR/fm-bash-compat-lib.sh"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG_DIR="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
MACHINES_CONFIG="$CONFIG_DIR/postmortem-machines"
LEDGER="$STATE/postmortem-checklist.tsv"
RECEIPT_ROWS=""
RECEIPTS_READABLE=0
MAX_ARTIFACT_BYTES=16777216
MAX_STATE_BYTES=16777216
MAX_BACKFILL_DAYS=31
MACHINES="local"

usage() {
  sed -n '2,43p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

die() {  # <message> [code]
  printf 'fm-postmortem-checklist: %s\n' "$1" >&2
  exit "${2:-1}"
}

load_machines() {
  local loaded rc=0
  loaded=$(python3 - "${FM_POSTMORTEM_MACHINES:-}" "$MACHINES_CONFIG" "$MAX_STATE_BYTES" <<'PYMACHINES'
import errno
import os
import re
import stat
import sys

env_raw = sys.argv[1]
cfg_path = sys.argv[2]
max_bytes = int(sys.argv[3])
name_re = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$")


def parse_tokens(text):
    tokens = []
    seen = set()
    for line in text.splitlines():
        line = line.split("#", 1)[0]
        for token in re.split(r"[\s,]+", line.strip()):
            if not token:
                continue
            if not name_re.match(token):
                sys.stderr.write(f"fm-postmortem-checklist: invalid machine name in roster: {token}\n")
                sys.exit(2)
            if token not in seen:
                seen.add(token)
                tokens.append(token)
    return tokens


if env_raw:
    machines = parse_tokens(env_raw)
    if not machines:
        sys.stderr.write("fm-postmortem-checklist: FM_POSTMORTEM_MACHINES contains no valid machine names\n")
        sys.exit(2)
    print(" ".join(machines))
    sys.exit(0)

flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)
try:
    fd = os.open(cfg_path, flags)
except OSError as exc:
    if exc.errno == errno.ENOENT:
        print("local")
        sys.exit(0)
    sys.stderr.write(f"fm-postmortem-checklist: cannot open roster config {cfg_path}\n")
    sys.exit(1)

try:
    fst = os.fstat(fd)
    if not stat.S_ISREG(fst.st_mode) or fst.st_size > max_bytes:
        sys.stderr.write(f"fm-postmortem-checklist: unsafe or oversized roster config {cfg_path}\n")
        sys.exit(1)
    chunks = []
    total = 0
    while True:
        chunk = os.read(fd, min(65536, max_bytes + 1 - total))
        if not chunk:
            break
        total += len(chunk)
        if total > max_bytes:
            sys.stderr.write(f"fm-postmortem-checklist: oversized roster config {cfg_path}\n")
            sys.exit(1)
        chunks.append(chunk)
except OSError:
    sys.stderr.write(f"fm-postmortem-checklist: cannot read roster config {cfg_path}\n")
    sys.exit(1)
finally:
    os.close(fd)

text = b"".join(chunks).decode("utf-8", errors="replace")
machines = parse_tokens(text)
print(" ".join(machines) if machines else "local")
PYMACHINES
  ) || rc=$?
  if [ "$rc" -ne 0 ]; then
    exit "$rc"
  fi
  MACHINES="$loaded"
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

if not path.startswith("/") or "\x00" in path or path.endswith("/"):
    sys.exit(3)
if ".." in path.split("/"):
    sys.exit(3)


def normalize_posix(candidate):
    return "/" + os.path.normpath(candidate).lstrip("/")


def is_blocked(candidate):
    normalized = normalize_posix(candidate)
    for blocked in ("/dev", "/proc", "/sys"):
        if normalized == blocked or normalized.startswith(blocked + "/"):
            return True
    return False


norm = normalize_posix(path)
parent = os.path.dirname(norm)
try:
    real_parent = os.path.realpath(parent)
    real_target = os.path.realpath(norm)
except OSError:
    sys.exit(3)

for candidate in (norm, parent, real_parent, real_target):
    if is_blocked(candidate):
        sys.exit(3)

flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)
try:
    fd = os.open(norm, flags)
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

# Return codes: 0 found, 1 not found (or ledger missing), 2 invalid/unreadable ledger.
night_exists() {  # <night>
  if [ "$RECEIPTS_READABLE" -eq 1 ]; then
    awk -F '\t' -v night="$1" '$1 == night && $3 != "inbox-receipt" { found = 1 } END { exit !found }' <<< "$RECEIPT_ROWS"
    return
  fi
  python3 - "$LEDGER" "$1" "$MAX_STATE_BYTES" <<'PYEXISTS'
import errno
import os
import stat
import sys

ledger = sys.argv[1]
night = sys.argv[2]
max_bytes = int(sys.argv[3])

flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)
try:
    fd = os.open(ledger, flags)
except OSError as exc:
    if exc.errno == errno.ENOENT:
        sys.exit(1)
    sys.exit(2)

try:
    fst = os.fstat(fd)
    if not stat.S_ISREG(fst.st_mode) or fst.st_size > max_bytes:
        sys.exit(2)
    chunks = []
    total = 0
    while True:
        chunk = os.read(fd, min(65536, max_bytes + 1 - total))
        if not chunk:
            break
        total += len(chunk)
        if total > max_bytes:
            sys.exit(2)
        chunks.append(chunk)
except OSError:
    sys.exit(2)
finally:
    os.close(fd)

text = b"".join(chunks).decode("utf-8", errors="replace")
for line in text.splitlines():
    if line.split("\t", 1)[0] == night:
        sys.exit(0)
sys.exit(1)
PYEXISTS
}

load_receipts() {
  RECEIPT_ROWS=$(python3 - "$LEDGER" "$STATE/inbox" "$MAX_STATE_BYTES" <<'PYRECEIPTS'
import errno
import os
import stat
import sys
from pathlib import Path

ledger = Path(sys.argv[1])
inbox = Path(sys.argv[2])
max_bytes = int(sys.argv[3])


def read_bounded_regular(path, ignore_missing, dir_fd=None):
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)
    try:
        fd = os.open(str(path), flags, dir_fd=dir_fd)
    except OSError as exc:
        if exc.errno == errno.ENOENT and ignore_missing:
            return None
        sys.exit(1)
    try:
        fst = os.fstat(fd)
        if not stat.S_ISREG(fst.st_mode) or fst.st_size > max_bytes:
            sys.exit(1)
        chunks = []
        total = 0
        while True:
            chunk = os.read(fd, min(65536, max_bytes + 1 - total))
            if not chunk:
                break
            total += len(chunk)
            if total > max_bytes:
                sys.exit(1)
            chunks.append(chunk)
    except OSError:
        sys.exit(1)
    finally:
        os.close(fd)
    return b"".join(chunks).decode("utf-8", errors="replace")


def open_safe_dir(directory, dir_fd=None):
    flags = (
        os.O_RDONLY
        | getattr(os, "O_DIRECTORY", 0)
        | getattr(os, "O_NOFOLLOW", 0)
        | getattr(os, "O_NONBLOCK", 0)
    )
    try:
        dfd = os.open(str(directory), flags, dir_fd=dir_fd)
    except OSError as exc:
        if exc.errno == errno.ENOENT:
            return None
        sys.exit(1)
    try:
        if not stat.S_ISDIR(os.fstat(dfd).st_mode):
            sys.exit(1)
    except OSError:
        sys.exit(1)
    return dfd


def scan_notes(dfd):
    try:
        names = sorted(os.listdir(dfd))
    except OSError:
        sys.exit(1)
    for name in names:
        if not name.endswith(".note"):
            continue
        epoch = name.split("-", 1)[0]
        if not epoch.isascii() or not epoch.isdecimal() or not (1 <= len(epoch) <= 15):
            continue
        text = read_bounded_regular(name, ignore_missing=True, dir_fd=dfd)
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

inbox_fd = open_safe_dir(inbox)
if inbox_fd is not None:
    try:
        scan_notes(inbox_fd)
        handled_fd = open_safe_dir("handled", dir_fd=inbox_fd)
        if handled_fd is not None:
            try:
                scan_notes(handled_fd)
            finally:
                os.close(handled_fd)
    finally:
        os.close(inbox_fd)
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
  local epoch
  epoch=$(date +%s) || die "cannot read clock"
  mkdir -p "$STATE" || die "cannot create state directory $STATE"
  python3 - "$LEDGER" "$1" "$2" "$3" "$4" "$5" "$epoch" <<'PYAPPEND' || die "cannot append to $LEDGER"
import os
import stat
import sys

ledger, night, machine, event, path, digest, epoch = sys.argv[1:8]
row = f"{night}\t{machine}\t{event}\t{path}\t{digest}\t{epoch}\n".encode("utf-8")
flags = (
    os.O_WRONLY
    | os.O_APPEND
    | os.O_CREAT
    | getattr(os, "O_NOFOLLOW", 0)
    | getattr(os, "O_NONBLOCK", 0)
)
try:
    fd = os.open(ledger, flags, 0o600)
except OSError:
    sys.exit(1)

try:
    fst = os.fstat(fd)
    if not stat.S_ISREG(fst.st_mode):
        sys.exit(1)
    view = memoryview(row)
    written = 0
    while written < len(row):
        n = os.write(fd, view[written:])
        if n <= 0:
            sys.exit(1)
        written += n
except OSError:
    sys.exit(1)
finally:
    os.close(fd)
PYAPPEND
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
  local night exists_rc=0
  night=$(parse_night "$@") || exit $?
  night_exists "$night" || exists_rc=$?
  if [ "$exists_rc" -eq 2 ]; then
    die "refusing invalid or unreadable ledger: $LEDGER"
  elif [ "$exists_rc" -ne 0 ]; then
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
  local night exists_rc=0
  night=$(parse_night "$@") || exit $?
  load_receipts || :
  if [ "$mode" = all ] && [ "$RECEIPTS_READABLE" -eq 1 ]; then
    night_exists "$night" || exists_rc=$?
    [ "$exists_rc" -eq 0 ] || die "no postmortem checklist for night $night" 2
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
  collect) shift; load_machines; cmd_collect "$@" ;;
  start) shift; load_machines; cmd_start "$@" ;;
  receipt) shift; load_machines; cmd_receipt "$@" ;;
  check) shift; load_machines; cmd_check all "$@" ;;
  open) shift; load_machines; cmd_check open "$@" ;;
  --help|-h|help|"") usage ;;
  *) die "unknown command: $1 (expected start, receipt, check, open, or collect)" 2 ;;
esac
