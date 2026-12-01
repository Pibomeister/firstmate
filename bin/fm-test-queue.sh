#!/usr/bin/env bash
# fm-test-queue.sh - a machine-wide first-in, first-out line and load admission
# gate for heavy test and validation runs.
#
# Many workers share one machine. Without a line, each heavy test run polls the
# load average on its own, several start at the same moment, the load spikes
# again, and nobody is served in order. This script is the line: each run takes
# a ticket, waits its turn, runs, and leaves, and external heavy launchers such
# as no-mistakes call `admit` against the same shared load thresholds before
# starting a new local run.
#
# Usage:
#   fm-test-queue.sh run [--label <text>] -- <command> [args...]
#   fm-test-queue.sh admit [--wait [--timeout <secs>]] [--label <text>]
#   fm-test-queue.sh status
#   fm-test-queue.sh --help
#
# run takes the next ticket and waits until all three hold at once:
#   - its ticket is the oldest live waiting ticket (the head of the line);
#   - fewer than <slots> tickets are being served;
#   - the 1-minute load average is below <load_ceiling>, except that one
#     reserved slot serves the oldest waiting ticket while no ticket is being
#     served AND the 1-minute load average is below <hard_load_ceiling>:
#     between <load_ceiling> and <hard_load_ceiling>, the head still moves on
#     the reserved slot while further slots obey <load_ceiling>; at or above
#     <hard_load_ceiling>, even the reserved slot waits locally (while remote
#     offload is still attempted when configured). With one slot configured,
#     that slot is the reserved one.
# It then runs the command as an ordinary child in the wrapper's job, with the
# caller's stdin, stdout, and stderr, and exits with the command's exit status.
# A signal (INT, TERM, HUP, QUIT) sent only to the wrapper takes effect after
# the command exits; signals sent to the job reach its members normally.
# The slot stays occupied while the recorded wrapper, child, or leader group
# is live. Cleanup removes the ticket when no workload remains; tickets left
# after a crash or signal become stale and are reclaimed by the next run.
# While it waits, it prints a line to stderr whenever its position or the
# reason it waits changes.
# --label names the run in status output; it defaults to the command line.
#
# admit checks the same machine-wide load admission cap before starting a heavy
# external run (such as a new `no-mistakes axi run`) that does not wrap a single
# command in `run`. It prints one machine-readable stdout line:
#   test-queue-admit: verdict=<admit|defer> reason=<ok|probe-unavailable|load|cooldown|timeout>
#     load1=<X|unknown> hard_load_ceiling=<X> remote_hosts=<hosts|none> spool=<path>
# (one physical line). A check that has not already waited admits immediately
# (exit 0) when load1 is below both load_ceiling and hard_load_ceiling. When
# load1 is at or above hard_load_ceiling, admit defers. When admit_cooldown is
# greater than 0, an admission also takes that cooldown while load1 is in the
# busy band (load_ceiling <= load1 < hard_load_ceiling) and when this attempt
# already deferred and load1 has since fallen below load_ceiling: the admission
# updates $SPOOL/last-admit under the queue lock and the next one waits
# admit_cooldown seconds, so parked launchers do not stampede on the same poll.
# Inside that cooldown, or while load1 is at or above hard_load_ceiling, a bare
# `admit` prints a deferral line to stderr naming configured remote_hosts when
# present and exits 75 (EX_TEMPFAIL) so the caller can wait or route work to
# another host. `admit --wait` polls every FM_TEST_QUEUE_POLL seconds until
# admitted (exit 0) or until optional `--timeout <secs>` elapses (exit 75; 0
# waits indefinitely). admit_cooldown 0 disables the stagger. An unavailable
# load probe admits with a stderr warning so a broken probe never stalls work.
#
# A run nested inside a served run (FM_TEST_QUEUE_HELD names a served ticket
# that is still live under the lifetime rules below) runs at once without a second
# ticket, so a wrapped suite that wraps its own children cannot wait on itself.
#
# status prints the line. The first line is machine-readable, space-separated
# key=value pairs in this fixed order:
#   test-queue: slots=<N> load_ceiling=<X> load1=<X|unknown> serving=<N>
#     waiting=<N> stale=<N> spool=<path> hard_load_ceiling=<X>
# (one physical line), then one line per live ticket, served tickets first:
#   serving ticket=<N> pid=<pid> age=<duration> task=<id|-> label=<text>
#   waiting position=<N> ticket=<N> pid=<pid> age=<duration> task=<id|-> label=<text>
# A served ticket's age counts from the moment it was served, a waiting
# ticket's from the moment it took its ticket. stale counts tickets with no live
# recorded wrapper, child, or leader group; the next run reclaims them.
#
# Spool: one per user, shared by every firstmate home on the machine:
#   ${XDG_STATE_HOME:-$HOME/.local/state}/firstmate/test-queue
# FM_TEST_QUEUE_DIR overrides it. The spool holds tickets/<N> (one key=value
# file per ticket), next (the ticket counter), lock (an atomically published
# owner directory that serializes every change to the line), last-admit (epoch
# of the latest staggered `admit`), and workloads.tsv
# (the workload record below).
#
# Configuration: key=value lines in $SPOOL/config.
# Blank lines and # comments are ignored. All callers use this shared file;
# per-process slots, ceiling, and config-path overrides are not supported.
# Defaults:
#   slots=2
#   load_ceiling=16
#   hard_load_ceiling=<2 * online logical CPUs> (fallback 32 when the CPU count
#     is unreadable). Online CPUs come from getconf _NPROCESSORS_ONLN, else
#     sysctl hw.ncpu; under FM_TEST_SEAM=1, only FM_TEST_QUEUE_CPUS.
#   offload_threshold=8
#   admit_cooldown=15 (non-negative integer seconds; 0 disables stagger)
# When hard_load_ceiling is unset and below load_ceiling, it rises to
# load_ceiling. When load_ceiling is unset and hard_load_ceiling is set below
# it, load_ceiling lowers to hard_load_ceiling. Setting both with
# hard_load_ceiling < load_ceiling is rejected (exit 125).
# Optional remote_hosts is a comma-separated list of SSH aliases (for example
# m3,hetzner). Above offload_threshold (or at or above hard_load_ceiling), the
# head ticket with a free slot first tries those hosts in order, with
# noninteractive SSH.
# offload_projects is a comma-separated list of project names, matched against
# the last path segment of the caller checkout's origin URL without .git; it
# defaults to firstmate, whose suites are self-contained Bash. A project not on
# the list always uses local admission.
# These settings live in the shared config; an empty host or project list
# disables offload.
# A failed preparation falls back to ordinary local admission and retries after
# 60 seconds while waiting. Preparation includes the snapshot upload and the
# queue scripts, which travel beside the snapshot rather than inside it, so a
# failure before the suite starts never becomes a test result. Local fallback
# follows the admission rules above.
# Remote runs use the remote user's queue and its local load/slot policy;
# FM_TEST_QUEUE_REMOTE_DISABLE=1 prevents recursive offloading there.
# The transport snapshots the current Git checkout (shallow HEAD, tracked and
# nonignored untracked files, including edits and deletions) into a private
# remote temporary checkout. Rsync sends only changed data to a persistent
# per-repository mirror in ~/.cache/firstmate/test-mirrors on each remote host.
# Worktrees sharing a Git common directory reuse that mirror.
# A private copy isolates each run from later syncs and test-written files.
# A SHA-256 inventory verifies source paths, bytes, modes and symlinks before
# admission; Git HEAD, tree and index identity are checked separately.
# A mismatch falls back locally before any workload starts.
# Mirror locks serialize preparations; a busy lock falls back locally, and a lock
# abandoned for more than 30 minutes is reclaimed.
# Commands that need older history must fetch it explicitly. Git, rsync, Python 3,
# Bash and test dependencies must already exist remotely.
# Ignored dependencies, credentials and caller environment are not copied. Worktree paths in argv are rewritten to the remote checkout;
# other absolute paths must be valid remotely. stdin/stdout/stderr and exit
# status pass through. Once execution is attempted, an SSH error is returned,
# never retried locally, because the remote workload may already have started.
# Remote scratch is removed on wrapper exit after a normal result when SSH
# remains reachable. An ambiguous transport/signal result preserves the scratch
# path and reports it, so cleanup cannot disrupt a possibly running workload.
# slots is a positive integer and load_ceiling a positive number. An invalid
# value or an unknown config key is reported on stderr and stops the script
# before any ticket is taken.
# FM_TEST_QUEUE_POLL sets the wait between admission checks in seconds
# (default 5).
#
# Dead owners: every ticket records its wrapper's and direct child's pids and
# process start times. It also records the wrapper's pgid and parent pid when
# the wrapper leads that group (pgid equals pid) and the parent is outside it.
# A ticket stays live while any recorded identity or leader group remains
# alive, including after wrapper SIGKILL.
# Commands inherit the wrapper's job; the queue creates no process group and
# does not manage the terminal. If the wrapper and its direct child both die
# while grandchildren survive in a group the wrapper did not lead, the slot
# can be freed early.
# Stragglers: once the direct child has exited, members of a recorded leader
# group that the workload left behind are ended (TERM, then KILL after a
# 2-second grace) before the slot is released. When a led group's command is
# served, the wrapper starts a small holder in that group and records it with
# the group members already present, which are the pipeline stages its parent
# started beside it and anything a shell that exec'd into the wrapper had
# started. The holder's membership keeps the group id from being
# reused, so only a member reaps the group: the wrapper on exit, or the
# holder once both the wrapper and child are gone. The next run that finds
# both dead only wakes the holder if it is stopped, and the slot stays held
# until the holder is done. While the child has not yet recorded itself, the
# holder waits as long as anything else remains in the group.
# A straggler is a group member other than the wrapper, the holder, or a
# recorded pipeline stage and its own descendants, whose ancestry reaches the
# wrapper or leaves the group through any process other than the recorded
# parent, such as init after reparenting; a recorded parent that is init
# itself counts as none, and orphans that a subreaper parent adopts are
# spared as its own. Each signal goes only to a process
# whose group and start time still match a fresh snapshot; only the brief
# moment between that snapshot and the signal is left open, which no
# portable shell primitive closes. Tickets without a holder, written
# by an older queue, are never reaped. A leaked background process holding
# the caller's output therefore cannot hold a slot or keep the caller's pipe
# open. On a remote host the queue replaces the SSH session's shell, so it
# leads the session group there and the same rule closes the SSH output
# streams.
# Dead lock owners and old locks without a usable owner record are recovered
# only from the observed directory generation, after a 10-second grace period
# for an uninitialized owner record.
#
# Load probe: Darwin reads sysctl vm.loadavg, other systems /proc/loadavg. When
# no probe works, the load condition is skipped and only the line and the slots
# are enforced, with a one-line warning on stderr. Under FM_TEST_SEAM=1,
# FM_TEST_QUEUE_LOAD_FILE names a file whose
# first word stands in for the 1-minute load, read at every check.
#
# Workload record: run appends what the queue itself observed about each ticket
# to $SPOOL/workloads.tsv (mode 600, append only, never rotated), one row per
# event, nine tab-separated fields:
#   epoch  event  ticket  host  load1  status  reason  task  label
#   epoch   integer Unix seconds; on admit, the time the ticket was served
#   event   admit (the run was admitted), done (the wrapper ended after
#           admission), or leave (the wrapper ended before admission)
#   ticket  the ticket number, decimal
#   host    local, or remote:<ssh-alias> for an offloaded run; - on leave
#   load1   this host's 1-minute load as the queue read it: at the admission
#           check on admit, a fresh reading on done and leave; unknown when the
#           probe failed. It never describes a remote host.
#   status  - on admit; on done and leave, the status run returned to its caller
#   reason  - on admit and done; on leave, what the last admission check that
#           found this ticket saw: line, slots, load, or none
#   task    FM_TASK_ID, or - when empty
#   label   the run's label, cut to 200 bytes
# Tabs, carriage returns, and newlines in task and label become spaces.
# The record holds observations only. It never says why a run failed:
#   - done with status 0: run returned 0 for that workload.
#   - done with a nonzero status: run returned that status between the two
#     epochs, with this host's two readings. No cause follows from it, whatever
#     the readings; a status of 128+N does not say what sent the signal.
#   - leave: the run never started; reason is one check, not the whole wait.
#   - an admit with no later done for its ticket, a ticket number with neither
#     admit nor leave, a done without its admit, or a malformed row: the
#     outcome of that ticket is unknown.
#   - no record file: nothing is established about any run.
# Coverage is read from the rows and the counter, with no heartbeat row:
#   - A ticket has at most two rows: one admit or one leave, and one done after
#     an admit. admit rows are in ticket order; done and leave rows are not.
#   - next holds the number the next ticket takes. Every number below it, and
#     above the earliest recorded one, has an admit or a leave, or that ticket
#     is unaccounted.
#   - done and leave are written only when run ends through its own exits (the
#     command's status, one of the four signals above, or a queue error). A
#     wrapper that dies any other way, for example by SIGKILL, writes no row.
#   - A row that cannot be appended is skipped without changing the run or its
#     status, so a recorder failure shows as a missing row. A record that is
#     not a regular file takes no row.
#   - A repeated admit or leave number, an admit number below an earlier admit,
#     or a recorded number at or above next (read the record first, then next)
#     means the counter restarted; coverage across it is unknown. next is
#     rewritten in place, so a reader can find it empty for a moment: read it
#     again before using it.
#   - When the counter is lost while tickets exist, the next ticket takes the
#     highest remaining ticket's number plus two, read before stale tickets are
#     reclaimed. No remaining ticket's number is issued again. The skipped
#     number is a gap when that ticket was the newest one and a ticket at or
#     below it has a row. The number of a ticket no longer in the spool can be
#     issued again. The restart rule catches that when both tickets with that
#     number wrote an admit or a leave row, or when the new ticket writes admit
#     after a higher admit. Otherwise one ticket's rows can cover the other's
#     number, and then the record does not show that a ticket is unaccounted.
# A nested run takes no ticket and writes no row. An offloaded run also writes
# the remote user's record on the remote host; that file is not copied back.
# Runs that do not go through this queue are not in the record.
#
# Portable to macOS Bash 3.2: no flock(1), no associative arrays.
#
# Exit status: run exits with the command's status, 128+N when a signal N ends
# the wait or the run, 2 on a usage error, and 125 when the queue itself cannot
# run the command (invalid configuration, unwritable spool, or a lock that
# cannot be taken). admit exits 0 when admitted, 75 when deferred or timed out,
# 128+N on signal while waiting, 2 on a usage error, and 125 on invalid
# configuration or unwritable spool/lock. status exits 0, 2 on a usage error, or
# 125 on invalid configuration.
set -u
set +m
CALLER_LC_ALL_SET=${LC_ALL+x}
CALLER_LC_ALL=${LC_ALL-}
export LC_ALL=C

usage() {
  echo "usage: fm-test-queue.sh run [--label <text>] -- <command> [args...] | admit [--wait [--timeout <secs>]] [--label <text>] | status | --help" >&2
  exit 2
}

# FINAL_STATUS is the status run returns, set only by the wrapper's own exits.
# The exit handler records it and never reads $?: a wrapper killed by a signal
# it does not trap still runs the handler, with a $? that is not its status.
FINAL_STATUS=""
finish() {  # <status>
  FINAL_STATUS=$1
  exit "$1"
}

die() {  # <message>: the queue itself cannot proceed
  echo "fm-test-queue: $1" >&2
  finish 125
}

is_uint() {
  case "$1" in ''|*[!0-9]*) return 1 ;; esac
}

is_positive_number() {
  case "$1" in ''|.|*[!0-9.]*|*.*.*) return 1 ;; esac
  awk -v v="$1" 'BEGIN { exit !(v + 0 > 0) }'
}

SPOOL="${FM_TEST_QUEUE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/firstmate/test-queue}"
case "$SPOOL" in /*) ;; *) SPOOL="$PWD/$SPOOL" ;; esac
CONFIG_FILE="$SPOOL/config"
TICKETS="$SPOOL/tickets"
LOCK="$SPOOL/lock"
SCRIPT_DIR=$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
# shellcheck source=bin/fm-test-queue-remote.sh
. "$SCRIPT_DIR/fm-test-queue-remote.sh"

# --- configuration ----------------------------------------------------------
# Online logical CPU count, or fail when unreadable. Under FM_TEST_SEAM=1, reads
# only FM_TEST_QUEUE_CPUS so suites stay deterministic across host sizes.
host_cpus() {
  local n=""
  if [ "${FM_TEST_SEAM:-}" = 1 ]; then
    n=${FM_TEST_QUEUE_CPUS:-}
  else
    n=$(getconf _NPROCESSORS_ONLN 2>/dev/null) || n=""
    case "$n" in ''|0*|*[!0-9]*) n=$(sysctl -n hw.ncpu 2>/dev/null) || n="" ;; esac
  fi
  case "$n" in ''|0*|*[!0-9]*) return 1 ;; esac
  [ "${#n}" -le 4 ] || return 1
  printf '%s\n' "$n"
}

load_config() {
  local key value line cpus=""
  local load_set=0 hard_set=0
  SLOTS=2
  LOAD_CEILING=16
  HARD_LOAD_CEILING=32
  REMOTE_HOSTS=""
  OFFLOAD_THRESHOLD=8
  OFFLOAD_PROJECTS=firstmate
  ADMIT_COOLDOWN=15
  if cpus=$(host_cpus); then
    HARD_LOAD_CEILING=$((cpus * 2))
  fi
  if [ -f "$CONFIG_FILE" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
      line=${line%%#*}
      line=$(printf '%s' "$line" | tr -d '[:space:]')
      [ -n "$line" ] || continue
      key=${line%%=*}
      value=${line#*=}
      [ "$key" != "$line" ] || die "invalid line in $CONFIG_FILE: $line"
      case "$key" in
        slots) SLOTS=$value ;;
        load_ceiling) LOAD_CEILING=$value; load_set=1 ;;
        hard_load_ceiling) HARD_LOAD_CEILING=$value; hard_set=1 ;;
        remote_hosts) REMOTE_HOSTS=$value ;;
        offload_threshold) OFFLOAD_THRESHOLD=$value ;;
        offload_projects) OFFLOAD_PROJECTS=$value ;;
        admit_cooldown) ADMIT_COOLDOWN=$value ;;
        *) die "unknown key in $CONFIG_FILE: $key" ;;
      esac
    done < "$CONFIG_FILE"
  fi
  POLL=${FM_TEST_QUEUE_POLL:-5}
  { is_uint "$SLOTS" && [ "$SLOTS" -gt 0 ]; } || die "slots must be a positive integer, got '$SLOTS'"
  is_positive_number "$LOAD_CEILING" || die "load_ceiling must be a positive number, got '$LOAD_CEILING'"
  is_positive_number "$HARD_LOAD_CEILING" || die "hard_load_ceiling must be a positive number, got '$HARD_LOAD_CEILING'"
  is_positive_number "$OFFLOAD_THRESHOLD" || die "offload_threshold must be a positive number, got '$OFFLOAD_THRESHOLD'"
  is_uint "$ADMIT_COOLDOWN" || die "admit_cooldown must be a non-negative integer, got '$ADMIT_COOLDOWN'"
  if [ "$hard_set" = 0 ] && awk -v l="$LOAD_CEILING" -v h="$HARD_LOAD_CEILING" 'BEGIN { exit !(l + 0 > h + 0) }'; then
    HARD_LOAD_CEILING=$LOAD_CEILING
  elif [ "$load_set" = 0 ] && awk -v l="$LOAD_CEILING" -v h="$HARD_LOAD_CEILING" 'BEGIN { exit !(l + 0 > h + 0) }'; then
    LOAD_CEILING=$HARD_LOAD_CEILING
  elif awk -v l="$LOAD_CEILING" -v h="$HARD_LOAD_CEILING" 'BEGIN { exit !(l + 0 > h + 0) }'; then
    die "hard_load_ceiling ($HARD_LOAD_CEILING) must not be below load_ceiling ($LOAD_CEILING)"
  fi
  case "$REMOTE_HOSTS" in *[!a-zA-Z0-9@._,-]*|-*|*,-*|,*|*,|*,,*) die "remote_hosts must contain comma-separated SSH aliases" ;; esac
  case "$OFFLOAD_PROJECTS" in *[!a-zA-Z0-9._,-]*|,*|*,|*,,*) die "offload_projects must contain comma-separated project names" ;; esac
  is_positive_number "$POLL" || die "FM_TEST_QUEUE_POLL must be a positive number, got '$POLL'"
}

# --- probes -----------------------------------------------------------------
load1() {  # prints the 1-minute load average, or fails
  local v=""
  if [ "${FM_TEST_SEAM:-}" = 1 ] && [ -n "${FM_TEST_QUEUE_LOAD_FILE:-}" ]; then
    read -r v _ 2>/dev/null < "$FM_TEST_QUEUE_LOAD_FILE" || v=""
  elif [ -r /proc/loadavg ]; then
    read -r v _ 2>/dev/null < /proc/loadavg || v=""
  elif [ "$(uname -s 2>/dev/null)" = Darwin ]; then
    v=$(sysctl -n vm.loadavg 2>/dev/null | awk '{ gsub(/[{}]/, ""); print $1 }')
  fi
  case "$v" in ''|.|*[!0-9.]*) return 1 ;; esac
  printf '%s\n' "$v"
}

# The start time disambiguates a reused pid. An empty start time (ps missing)
# degrades to a plain liveness check.
pid_start() {  # <pid>
  TZ=UTC LC_ALL=C ps -p "$1" -o lstart= 2>/dev/null | sed 's/^[[:space:]]*//; s/[[:space:]]*$//'
}

# pid_running <pid> <recorded-start>: owner_alive, except that a zombie is
# not running. A killed wrapper stays a zombie while a caller that reads its
# output to the end before waiting is held by a straggler.
pid_running() {
  owner_alive "$1" "$2" || return 1
  case $(ps -p "$1" -o stat= 2>/dev/null) in
    *Z*) return 1 ;;
  esac
}

owner_alive() {  # <pid> <recorded-start>
  local now_start
  is_uint "$1" || return 1
  kill -0 "$1" 2>/dev/null || return 1
  [ -n "$2" ] || return 0
  now_start=$(pid_start "$1")
  [ -z "$now_start" ] || [ "$now_start" = "$2" ]
}

path_mtime() {
  stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null
}

human_age() {  # <seconds>
  local s=$1
  [ "$s" -ge 0 ] 2>/dev/null || s=0
  if [ "$s" -ge 3600 ]; then
    printf '%dh%02dm\n' $((s / 3600)) $((s % 3600 / 60))
  elif [ "$s" -ge 60 ]; then
    printf '%dm%02ds\n' $((s / 60)) $((s % 60))
  else
    printf '%ds\n' "$s"
  fi
}

# --- the lock ---------------------------------------------------------------
LOCK_TOKEN=""
LOCK_GENERATION=""
LOCK_CANDIDATE=""
HAVE_LOCK=0

path_identity() {
  stat -c '%d:%i' "$1" 2>/dev/null || stat -f '%d:%i' "$1" 2>/dev/null
}

lock_acquire() {
  local tries=0 pid start age m generation owner lock_pid=${1:-$$}
  LOCK_TOKEN="$lock_pid $(pid_start "$lock_pid")"
  LOCK_CANDIDATE=$(mktemp -d "$SPOOL/.lock.XXXXXXXX") || die "cannot prepare $LOCK"
  mkdir "$LOCK_CANDIDATE/lock" || die "cannot prepare $LOCK"
  (umask 077; printf '%s\n' "$LOCK_TOKEN" > "$LOCK_CANDIDATE/lock/owner") || die "cannot prepare $LOCK/owner"
  while :; do
    if [ ! -d "$LOCK" ] && mv "$LOCK_CANDIDATE/lock" "$SPOOL/" 2>/dev/null; then
      LOCK_GENERATION=$(path_identity "$LOCK") || die "cannot identify $LOCK"
      HAVE_LOCK=1
      rmdir "$LOCK_CANDIDATE"
      LOCK_CANDIDATE=""
      return 0
    fi
    generation=$(path_identity "$LOCK") || generation=""
    owner=$(cat "$LOCK/owner" 2>/dev/null) || owner=""
    pid="" start=""
    read -r pid start <<< "$owner"
    if is_uint "$pid" && [ "$pid" -gt 0 ] 2>/dev/null; then
      if ! owner_alive "$pid" "$start"; then
        lock_break "$generation" "$owner"
      fi
    elif [ -d "$LOCK" ]; then
      m=$(path_mtime "$LOCK") || m=""
      if [ -n "$m" ]; then
        age=$(( $(date +%s) - m ))
        if [ "$age" -gt 10 ]; then
          lock_break "$generation" "$owner"
        fi
      fi
    fi
    tries=$((tries + 1))
    [ "$tries" -lt 600 ] || die "could not take $LOCK (held by pid ${pid:-unknown})"
    sleep 0.05
  done
}

lock_break() (
  local owner=""
  [ -n "$1" ] || return 0
  cd "$LOCK" 2>/dev/null || return 0
  [ "$(path_identity .)" = "$1" ] || return 0
  owner=$(cat owner 2>/dev/null) || owner=""
  [ "$owner" = "$2" ] || return 0
  rm -f owner
  rmdir "$LOCK" 2>/dev/null || true
)

lock_release() {
  [ "$HAVE_LOCK" = 1 ] || return 0
  HAVE_LOCK=0
  lock_break "$LOCK_GENERATION" "$LOCK_TOKEN"
}

# --- tickets ----------------------------------------------------------------
# Each ticket is tickets/<10-digit number>, so lexical order is line order.
# Fields: pid, start, child_pid, child_start, pgid, caller_pid, holder_pid,
# holder_start, siblings, enqueued, served, task, label. siblings lists
# pid@start words. Readers ignore unknown fields, and a field an older queue
# did not write is read as empty.
T_PID="" T_START="" T_CHILD_PID="" T_CHILD_START="" T_PGID="" T_CALLER="" T_HOLDER_PID="" T_HOLDER_START="" T_SIBLINGS="" T_ENQUEUED="" T_SERVED="" T_TASK="" T_LABEL=""

ticket_read() {  # <file>
  local line k v
  T_PID="" T_START="" T_CHILD_PID="" T_CHILD_START="" T_PGID="" T_CALLER="" T_HOLDER_PID="" T_HOLDER_START="" T_SIBLINGS="" T_ENQUEUED="" T_SERVED="" T_TASK="" T_LABEL=""
  [ -f "$1" ] || return 1
  while IFS= read -r line; do
    k=${line%%=*}
    v=${line#*=}
    case "$k" in
      pid) T_PID=$v ;;
      start) T_START=$v ;;
      child_pid) T_CHILD_PID=$v ;;
      child_start) T_CHILD_START=$v ;;
      pgid) T_PGID=$v ;;
      caller_pid) T_CALLER=$v ;;
      holder_pid) T_HOLDER_PID=$v ;;
      holder_start) T_HOLDER_START=$v ;;
      siblings) T_SIBLINGS=$v ;;
      enqueued) T_ENQUEUED=$v ;;
      served) T_SERVED=$v ;;
      task) T_TASK=$v ;;
      label) T_LABEL=$v ;;
    esac
  done < "$1"
}

ticket_write() {  # <file> ; writes the T_* fields atomically
  local tmp="$1.tmp.$$"
  (umask 077; printf 'pid=%s\nstart=%s\nchild_pid=%s\nchild_start=%s\npgid=%s\ncaller_pid=%s\nholder_pid=%s\nholder_start=%s\nsiblings=%s\nenqueued=%s\nserved=%s\ntask=%s\nlabel=%s\n' \
    "$T_PID" "$T_START" "$T_CHILD_PID" "$T_CHILD_START" "$T_PGID" "$T_CALLER" "$T_HOLDER_PID" "$T_HOLDER_START" "$T_SIBLINGS" "$T_ENQUEUED" "$T_SERVED" "$T_TASK" "$T_LABEL" > "$tmp") &&
    mv -f "$tmp" "$1"
}

ticket_files() {
  local f
  for f in "$TICKETS"/[0-9]*; do
    case "$f" in *.tmp.*) continue ;; esac
    [ -f "$f" ] && printf '%s\n' "$f"
  done
}

group_alive() {
  local members
  is_uint "$1" && [ "$1" -gt 0 ] 2>/dev/null || return 1
  kill -0 -- "-$1" 2>/dev/null || return 1
  members=$(
    printf '%s\n' "${BASHPID:-$(exec sh -c 'printf "%s" "$PPID"')}"
    exec ps -axo pgid=,pid=,stat=
  ) || return 0
  awk -v g="$1" -v owner="${2:-0}" 'NR == 1 { probe=$1; next } $1 == g && $2 != owner && $2 != probe && $3 !~ /^Z/ { live=1 } END { exit !live }' <<< "$members"
}

workload_alive() {
  owner_alive "$T_CHILD_PID" "$T_CHILD_START" || group_alive "$T_PGID" "${1:-0}"
}

ticket_alive() {
  owner_alive "$T_PID" "$T_START" || workload_alive
}

# group_snapshot: prints the probe's pid, then one "pid ppid pgid stat start"
# line per process, the start time's words joined by "_" so one snapshot
# names a process the same way every time.
group_snapshot() {
  printf '%s\n' "${BASHPID:-$(exec sh -c 'printf "%s" "$PPID"')}"
  TZ=UTC LC_ALL=C exec ps -axo pid=,ppid=,pgid=,stat=,lstart=
}

# group_walk <siblings|stragglers> [<pid to leave out>]: classifies the live
# members of the read ticket's group from one snapshot, printing pid@start
# words. siblings lists the members that do not descend from the wrapper,
# plus its existing children, which a shell that exec'd into the wrapper
# started, such as a process substitution's consumer; stragglers lists the
# header's straggler rule. The probe and its ancestors
# (this reaper's own subshells) are never listed.
group_walk() {
  local members
  members=$(group_snapshot) || return 1
  awk -v mode="$1" -v out="${2:-}" -v g="$T_PGID" -v w="$T_PID" -v c="$T_CALLER" -v sib="$T_SIBLINGS" '
    NR == 1 { probe = $1; next }
    {
      parent[$1] = $2; group[$1] = $3; state[$1] = $4
      s = $5; for (i = 6; i <= NF; i++) s = s "_" $i
      start[$1] = s
    }
    END {
      n = split(sib, list, " ")
      for (i = 1; i <= n; i++) spared[list[i]] = 1
      for (q = probe; (q in parent) && !(q in self); q = parent[q]) self[q] = 1
      for (p in group) {
        if (group[p] != g || p == w || p == out || (p in self) || state[p] ~ /^Z/) continue
        q = p; hops = 0; keep = 0; descends = 0
        while (hops++ < 4096) {
          # The holder and what it runs are never caller stages.
          if (q == out && mode == "siblings") { descends = 1; break }
          if (q == out || (q "@" start[q]) in spared) { keep = 1; break }
          r = parent[q]
          if (r == w) { descends = 1; break }
          if (!(r in group) || group[r] != g) { keep = (r == c && c > 1); break }
          q = r
        }
        if (mode == "siblings" ? (!descends || parent[p] == w) : !keep) print p "@" start[p]
      }
    }' <<< "$members"
}

# signal_listed <signal> <pid@start...>: signals each listed process that is
# still in the read ticket's group with the same start time. TERM is followed
# by CONT so a stopped process acts on it.
signal_listed() {
  local sig=$1 members pids
  shift
  members=$(group_snapshot) || return 0
  pids=$(awk -v want="$*" -v g="$T_PGID" '
    BEGIN { n = split(want, list, " "); for (i = 1; i <= n; i++) listed[list[i]] = 1 }
    NR == 1 { next }
    {
      s = $5; for (i = 6; i <= NF; i++) s = s "_" $i
      if ($3 == g && ($1 "@" s) in listed) print $1
    }' <<< "$members")
  [ -n "$pids" ] || return 0
  # shellcheck disable=SC2086 # One pid per word.
  kill -"$sig" $pids 2>/dev/null
  # shellcheck disable=SC2086 # One pid per word.
  [ "$sig" != TERM ] || kill -CONT $pids 2>/dev/null
}

# ticket_group_reapable <exit|hold|stale>: whether the read ticket's recorded
# group is the wrapper's own, its workload is over, and the caller can prove
# the group was never reused. exit is the wrapper on the way out; hold is the
# holder once the wrapper is gone; stale is another run that finds the wrapper
# gone and the holder alive, and then only wakes the holder.
ticket_group_reapable() {
  local caller_group
  is_uint "$T_PGID" && [ "$T_PGID" -gt 1 ] && [ "$T_PGID" = "$T_PID" ] || return 1
  is_uint "$T_HOLDER_PID" && [ -n "$T_CHILD_PID" ] || return 1
  ! pid_running "$T_CHILD_PID" "$T_CHILD_START" || return 1
  case "$1" in
    exit) [ "$T_PID" = "$$" ] || return 1 ;;
    hold) ! pid_running "$T_PID" "$T_START" || return 1 ;;
    stale)
      ! pid_running "$T_PID" "" || return 1
      [ "$(ps -p "$$" -o pgid= 2>/dev/null | tr -d '[:space:]')" != "$T_PGID" ] || return 1
      [ -n "$T_HOLDER_START" ] && [ "$(pid_start "$T_HOLDER_PID")" = "$T_HOLDER_START" ] || return 1
      [ "$(ps -p "$T_HOLDER_PID" -o pgid= 2>/dev/null | tr -d '[:space:]')" = "$T_PGID" ] || return 1
      ;;
    *) return 1 ;;
  esac
  if is_uint "$T_CALLER" && [ "$T_CALLER" -gt 1 ] && kill -0 "$T_CALLER" 2>/dev/null; then
    caller_group=$(ps -p "$T_CALLER" -o pgid= 2>/dev/null | tr -d '[:space:]')
    [ "$caller_group" != "$T_PGID" ] || return 1
  fi
}

# reap_stragglers [<pid to leave out>]: ends the read ticket's stragglers,
# TERM first, then KILL for any still present after a 2-second grace. The
# left-out pid and its descendants are spared. Returns nonzero when a
# straggler outlasts five KILL rounds.
reap_stragglers() {
  local out=${1:-} list sig=TERM limit=20 i kills=0
  while :; do
    list=$(group_walk stragglers "$out") || return 1
    [ -n "$list" ] || break
    # shellcheck disable=SC2086 # One pid@start per word.
    signal_listed "$sig" $list
    i=0
    while [ "$i" -lt "$limit" ]; do
      sleep 0.1
      list=$(group_walk stragglers "$out") || return 1
      [ -n "$list" ] || break 2
      i=$((i + 1))
    done
    # A straggler that forked after a KILL snapshot leaves a new survivor,
    # so KILL repeats a few rounds before giving up.
    if [ "$sig" = KILL ]; then
      kills=$((kills + 1))
      [ "$kills" -lt 5 ] || return 1
    fi
    sig=KILL limit=10
  done
}

# hold_group: the holder, started in the background when a led group's
# command is served. Its membership keeps the group id reserved. It exits on
# TERM, and if the wrapper dies without its cleanup it reaps the stragglers
# itself once the child is gone. A child that has not recorded itself yet
# shows up as a straggler, so the holder waits while any remain.
hold_group() {
  local nap="" list self tries
  self=${BASHPID:-$(exec sh -c 'printf "%s" "$PPID"')}
  trap '[ -z "$nap" ] || { kill "$nap" 2>/dev/null; kill -CONT "$nap" 2>/dev/null; wait "$nap" 2>/dev/null; }; exit 0' TERM
  # A Ctrl-C to the run's group must not end the holder.
  trap '' INT QUIT
  exec </dev/null >/dev/null 2>&1
  while pid_running "$T_PID" "$T_START"; do
    hold_nap
  done
  while :; do
    ticket_read "$MY_TICKET" || exit 0
    [ -z "$T_CHILD_PID" ] || break
    if list=$(group_walk stragglers); then
      [ -n "$list" ] || exit 0
    fi
    hold_nap
  done
  # Only the holder the ticket names reaps its group.
  [ "$T_HOLDER_PID" = "$self" ] || exit 0
  while pid_running "$T_CHILD_PID" "$T_CHILD_START"; do
    hold_nap
  done
  tries=0
  while ticket_group_reapable hold && ! reap_stragglers; do
    tries=$((tries + 1))
    [ "$tries" -lt 5 ] || break
    hold_nap
  done
  exit 0
}

# hold_nap: a 2-second wait the holder's TERM trap can cut short; it sets
# the caller's nap.
hold_nap() {
  sleep 2 & nap=$!
  wait "$nap"
  nap=""
}

# holder_is_ours: true while the holder is still listed among this shell's
# jobs. A running or stopped job's pid cannot belong to another process; bash
# 3.2 can list a job that something else killed a moment ago until its next
# fork, which leaves only that brief pid-reuse window open.
holder_is_ours() {
  case " $(jobs -p 2>/dev/null | tr '\n' ' ') " in
    *" $HOLDER_PID "*) return 0 ;;
  esac
  return 1
}
# stop_holder: ends the holder and waits only for a holder it signalled; one
# it cannot prove is ours is left to exit on its own once the wrapper is gone.
stop_holder() {
  [ -n "$HOLDER_PID" ] || return 0
  if holder_is_ours; then
    kill "$HOLDER_PID" 2>/dev/null
    kill -CONT "$HOLDER_PID" 2>/dev/null
    wait "$HOLDER_PID" 2>/dev/null
  fi
  HOLDER_PID="" HOLDER_START=""
}

reclaim_dead() {
  local f
  while IFS= read -r f; do
    ticket_read "$f" || continue
    # Only a member reaps, so the group id cannot be reused mid-reap; a
    # stopped holder is woken and the ticket stays live until it is done.
    if ticket_group_reapable stale; then
      kill -CONT "$T_HOLDER_PID" 2>/dev/null
    fi
    ticket_alive || rm -f "$f"
  done < <(ticket_files)
}

# --- the workload record ----------------------------------------------------
# The header owns the row contract.
RECORD="$SPOOL/workloads.tsv"
REC_TASK="-" REC_LABEL="-" REC_HOST="-"
TICKET_ISSUED=0 ADMITTED=0

record_text() {  # <text>: sets REC_TEXT to one field's worth of it, never empty
  REC_TEXT=${1//$'\t'/ }
  REC_TEXT=${REC_TEXT//$'\n'/ }
  REC_TEXT=${REC_TEXT//$'\r'/ }
  [ -n "$REC_TEXT" ] || REC_TEXT=-
}

record_append() {  # <epoch> <event> <host> <load1> <status> <reason>
  # Opening anything but a regular file, such as a FIFO, can block, and the
  # admit row is written with the queue lock held.
  [ -f "$RECORD" ] || [ ! -e "$RECORD" ] || return 0
  (umask 077; printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$1" "$2" "$MY_NUMBER" "$3" "${4:-unknown}" "$5" "$6" "$REC_TASK" "$REC_LABEL" >> "$RECORD") 2>/dev/null || true
}

# --- run --------------------------------------------------------------------
MY_TICKET=""
HOLDER_PID="" HOLDER_START=""
ADMIT_SLEEP_PID=""

cleanup() {
  local load now
  if [ -n "$ADMIT_SLEEP_PID" ]; then
    kill "$ADMIT_SLEEP_PID" 2>/dev/null || true
    ADMIT_SLEEP_PID=""
  fi
  remote_cleanup
  if [ -n "$MY_TICKET" ]; then
    if ticket_read "$MY_TICKET"; then
      # With no recorded child yet, a running holder keeps the group.
      if [ -n "$T_CHILD_PID" ] && ! owner_alive "$T_CHILD_PID" "$T_CHILD_START"; then
        # The holder is spared, so a wrapper killed mid-reap leaves it to finish.
        # A reap that could not finish leaves the holder to retry.
        if ticket_group_reapable exit; then
          ! reap_stragglers "$HOLDER_PID" || stop_holder
        else
          stop_holder
        fi
      fi
      workload_alive "$$" || rm -f "$MY_TICKET"
    fi
    MY_TICKET=""
  fi
  lock_release
  [ -z "$LOCK_CANDIDATE" ] || rm -rf "$LOCK_CANDIDATE"
  # The row is the last act, and only for a status this wrapper chose. A signal
  # before this point ends the wrapper with 128+N and no row; from here the
  # signals are ignored, so the status cannot change after the row is written.
  if [ -n "$FINAL_STATUS" ] && [ "$TICKET_ISSUED" = 1 ]; then
    load=$(load1) || load=""
    now=$(date +%s)
    trap '' INT TERM HUP QUIT PIPE
    if [ "$ADMITTED" = 1 ]; then
      record_append "$now" 'done' "$REC_HOST" "$load" "$FINAL_STATUS" -
    else
      record_append "$now" leave - "$load" "$FINAL_STATUS" "$CHECK_REASON"
    fi
  fi
}

# Sets MY_NUMBER and MY_TICKET. The number is never below an existing
# ticket's, even when the counter file is lost, so a new ticket cannot jump
# the line. The highest ticket is read before dead tickets are reclaimed, so
# the number of a dead ticket still in the spool is not issued again, and a
# lost counter skips one number above that highest ticket.
MY_NUMBER=""
take_ticket() {  # <label>
  local n f last=""
  (umask 077; mkdir -p "$SPOOL" "$TICKETS") 2>/dev/null || die "cannot create $TICKETS"
  chmod 700 "$SPOOL" "$TICKETS" || die "cannot protect $SPOOL"
  { [ -w "$SPOOL" ] && [ -w "$TICKETS" ]; } || die "cannot write to $SPOOL"
  lock_acquire
  while IFS= read -r f; do last=$f; done < <(ticket_files)
  reclaim_dead
  n=""
  [ -f "$SPOOL/next" ] && read -r n < "$SPOOL/next"
  if is_uint "$n"; then
    n=$((10#$n))
    if [ -n "$last" ] && [ $((10#${last##*/})) -ge "$n" ]; then
      n=$((10#${last##*/} + 1))
    fi
  elif [ -n "$last" ]; then
    n=$((10#${last##*/} + 2))
  else
    n=1
  fi
  T_PID=$$
  T_START=$(pid_start "$$")
  T_CHILD_PID=""
  T_CHILD_START=""
  T_HOLDER_PID="" T_HOLDER_START="" T_SIBLINGS=""
  T_PGID=$(ps -p "$$" -o pgid= 2>/dev/null | tr -d '[:space:]')
  T_CALLER=$PPID
  # Record a group only when it is this wrapper's own: it leads the group
  # and its parent stays outside it.
  if [ "$T_PGID" != "$$" ] || [ "$(ps -p "$PPID" -o pgid= 2>/dev/null | tr -d '[:space:]')" = "$$" ]; then
    T_PGID="" T_CALLER=""
  fi
  T_ENQUEUED=$(date +%s)
  T_SERVED=""
  T_TASK=${FM_TASK_ID:-}
  T_LABEL=$1
  while :; do
    f=$(printf '%s/%010d' "$TICKETS" "$n")
    [ -e "$f" ] || break
    n=$((n + 1))
  done
  ticket_write "$f" || die "cannot write ticket $f"
  MY_TICKET=$f
  MY_NUMBER=$n
  (umask 077; printf '%s\n' $((n + 1)) > "$SPOOL/next") || die "cannot write $SPOOL/next"
  TICKET_ISSUED=1
  lock_release
}

# Under the lock: decide whether this ticket may be served now. Sets the
# reason it must wait (empty when admitted) and the position, and for the
# record the class of that reason and the load reading, when one was taken.
WAIT_REASON="" POSITION=0 WANT_REMOTE=0 OFFLOAD_LISTED=0 CHECK_REASON=none CHECK_LOAD=""
admission_check() {
  local f serving=0 head="" pos=0 load=""
  POSITION=0
  WANT_REMOTE=0
  CHECK_LOAD=""
  while IFS= read -r f; do
    ticket_read "$f" || continue
    if [ -n "$T_SERVED" ]; then
      serving=$((serving + 1))
    else
      pos=$((pos + 1))
      [ -n "$head" ] || head=$f
      [ "$f" = "$MY_TICKET" ] && POSITION=$pos
    fi
  done < <(ticket_files)
  if [ "$head" != "$MY_TICKET" ]; then
    WAIT_REASON="waiting behind $((POSITION - 1)) earlier ticket(s)"
    # A check that did not find its own ticket observed no line, so the last
    # reason it did observe stands.
    [ "$POSITION" = 0 ] || CHECK_REASON=line
  elif [ "$serving" -ge "$SLOTS" ]; then
    WAIT_REASON="all $SLOTS slot(s) busy"
    CHECK_REASON=slots
  else
    load=$(load1) || load=""
    CHECK_LOAD=$load
    if [ -z "$REMOTE_HOST" ] && [ "$OFFLOAD_LISTED" = 1 ] && [ -n "$load" ] &&
      awk -v l="$load" -v o="$OFFLOAD_THRESHOLD" -v h="$HARD_LOAD_CEILING" 'BEGIN { exit !(l + 0 > o + 0 || l + 0 >= h + 0) }'; then
      WANT_REMOTE=1
    fi
    # Even the reserved slot waits once load reaches hard_load_ceiling, unless a
    # remote host takes the run.
    if [ -z "$REMOTE_HOST" ] && [ -n "$load" ] && ! awk -v l="$load" -v c="$HARD_LOAD_CEILING" 'BEGIN { exit !(l + 0 < c + 0) }'; then
      WAIT_REASON="load $load is not below hard_load_ceiling $HARD_LOAD_CEILING"
      CHECK_REASON=load
      return
    fi
    # The reserved slot serves the head below hard_load_ceiling while nothing is
    # being served; every further slot still obeys load_ceiling.
    if [ "$serving" -ge 1 ] && [ -z "$REMOTE_HOST" ] && [ -n "$load" ] && ! awk -v l="$load" -v c="$LOAD_CEILING" 'BEGIN { exit !(l + 0 < c + 0) }'; then
      WAIT_REASON="load $load is not below $LOAD_CEILING"
      CHECK_REASON=load
      return
    fi
    if [ -z "$load" ]; then
      echo "fm-test-queue: warning: load probe failed; enforcing slot limit only" >&2
    fi
    WAIT_REASON=""
    CHECK_REASON=none
  fi
}

command_exec() {
  if [ "$CALLER_LC_ALL_SET" = x ]; then
    export LC_ALL="$CALLER_LC_ALL"
  else
    unset LC_ALL
  fi
  exec "$@"
}

cmd_run() {
  local label="" n last="" remote_retry=0 now
  while [ $# -gt 0 ]; do
    case "$1" in
      --label) [ $# -ge 2 ] || usage; label=$2; shift 2 ;;
      --) shift; break ;;
      *) usage ;;
    esac
  done
  [ $# -gt 0 ] || usage
  load_config

  # Already inside a served run: run at once rather than waiting on ourselves.
  if [ -n "${FM_TEST_QUEUE_HELD:-}" ] && ticket_read "$FM_TEST_QUEUE_HELD" &&
    [ -n "$T_SERVED" ] && ticket_alive; then
    command_exec "$@"
  fi

  [ -n "$label" ] || label="$*"
  label=$(printf '%s' "$label" | tr '\n\r' '  ')
  record_text "${FM_TASK_ID:-}"
  REC_TASK=$REC_TEXT
  record_text "$label"
  REC_LABEL=${REC_TEXT:0:200}

  trap cleanup EXIT
  trap 'finish 130' INT
  trap 'finish 143' TERM
  trap 'finish 129' HUP
  trap 'finish 131' QUIT

  if [ -n "$REMOTE_HOSTS" ] && [ "${FM_TEST_QUEUE_REMOTE_DISABLE:-}" != 1 ] && remote_project_listed; then
    OFFLOAD_LISTED=1
  fi

  take_ticket "$label"
  n=$MY_NUMBER

  while :; do
    lock_acquire
    reclaim_dead
    [ -f "$MY_TICKET" ] || { lock_release; die "ticket $n vanished from $TICKETS"; }
    admission_check
    now=$(date +%s)
    if [ "$WANT_REMOTE" = 1 ] && [ "$now" -ge "$remote_retry" ]; then
      lock_release
      if ! remote_prepare; then
        echo "fm-test-queue: no remote prepared; using local admission" >&2
        remote_retry=$(( $(date +%s) + 60 ))
      fi
      continue
    fi
    if [ -z "$WAIT_REASON" ]; then
      ticket_read "$MY_TICKET"
      T_SERVED=$(date +%s)
      ticket_write "$MY_TICKET" || { lock_release; die "cannot update ticket $n"; }
      REC_HOST=local
      [ -z "$REMOTE_HOST" ] || REC_HOST="remote:$REMOTE_HOST"
      ADMITTED=1
      record_append "$T_SERVED" admit "$REC_HOST" "$CHECK_LOAD" - -
      lock_release
      break
    fi
    lock_release
    if [ "position $POSITION: $WAIT_REASON" != "$last" ]; then
      last="position $POSITION: $WAIT_REASON"
      echo "fm-test-queue: ticket $n, $last" >&2
    fi
    sleep "$POLL"
  done

  [ -z "$last" ] || echo "fm-test-queue: ticket $n served" >&2
  if [ -n "$T_PGID" ]; then
    hold_group &
    HOLDER_PID=$!
    HOLDER_START=$(pid_start "$HOLDER_PID")
  fi
  (
    local child_pid siblings
    child_pid=${BASHPID:-$(exec sh -c 'printf "%s" "$PPID"')} || exit 125
    lock_acquire "$child_pid"
    ticket_read "$MY_TICKET" || die "cannot read ticket $n"
    T_CHILD_PID=$child_pid
    T_CHILD_START=$(pid_start "$child_pid")
    # Without a sibling list the holder is left unrecorded, so nothing is
    # reaped rather than a pipeline stage.
    if [ -n "$HOLDER_START" ] && [ -n "$T_PGID" ] && siblings=$(group_walk siblings "$HOLDER_PID"); then
      T_HOLDER_PID=$HOLDER_PID
      T_HOLDER_START=$HOLDER_START
      T_SIBLINGS=$(printf '%s' "$siblings" | tr '\n' ' ')
    fi
    ticket_write "$MY_TICKET" || die "cannot record child for ticket $n"
    lock_release
    export FM_TEST_QUEUE_HELD=$MY_TICKET
    if [ -n "$REMOTE_HOST" ]; then
      remote_exec "$@"
      exit $?
    fi
    command_exec "$@"
  )
  finish $?
}

# --- admit ------------------------------------------------------------------
admit_route_hint() {
  if [ -n "$REMOTE_HOSTS" ]; then
    printf 'route to remote_hosts (%s)' "$REMOTE_HOSTS"
  else
    printf 'route to another host'
  fi
}

admit_cooldown_take() {  # returns 0 when admitted (updating last-admit), 1 with COOLDOWN_REM when cooling down
  local now last="" tmp=""
  COOLDOWN_REM=0
  (umask 077; mkdir -p "$SPOOL") 2>/dev/null || die "cannot create $SPOOL"
  chmod 700 "$SPOOL" || die "cannot protect $SPOOL"
  [ -w "$SPOOL" ] || die "cannot write to $SPOOL"
  lock_acquire
  now=$(date +%s)
  if [ -f "$SPOOL/last-admit" ]; then
    read -r last 2>/dev/null < "$SPOOL/last-admit" || last=""
  fi
  if is_uint "$last" && [ "$last" -le "$now" ] && [ $((now - last)) -lt "$ADMIT_COOLDOWN" ]; then
    COOLDOWN_REM=$((ADMIT_COOLDOWN - (now - last)))
    lock_release
    return 1
  fi
  tmp="$SPOOL/last-admit.tmp.$$"
  if ! (umask 077; printf '%s\n' "$now" > "$tmp" && mv -f "$tmp" "$SPOOL/last-admit"); then
    rm -f "$tmp"
    lock_release
    die "cannot write $SPOOL/last-admit"
  fi
  lock_release
  return 0
}

cmd_admit() {
  local wait_mode=0 timeout="" timeout_set=0 label="heavy-run"
  local hosts_field load reason="" msg="" last_reason="" start_epoch deadline=0 now sleep_for rem
  local needs_cooldown=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --wait) wait_mode=1; shift ;;
      --timeout) [ $# -ge 2 ] || usage; timeout=$2; timeout_set=1; shift 2 ;;
      --label) [ $# -ge 2 ] || usage; label=$2; shift 2 ;;
      *) usage ;;
    esac
  done
  if [ "$timeout_set" = 1 ]; then
    [ "$wait_mode" = 1 ] || usage
    is_uint "$timeout" || usage
  else
    timeout=0
  fi
  [ -n "$label" ] || label="heavy-run"
  label=$(printf '%s' "$label" | tr '\n\r' '  ')
  load_config
  hosts_field=${REMOTE_HOSTS:-none}

  trap cleanup EXIT
  trap 'finish 130' INT
  trap 'finish 143' TERM
  trap 'finish 129' HUP
  trap 'finish 131' QUIT

  start_epoch=$(date +%s)
  [ "$timeout" -gt 0 ] && deadline=$((start_epoch + timeout))

  while :; do
    load=$(load1) || load=""
    if [ -z "$load" ]; then
      echo "fm-test-queue: warning: load probe failed; admitting $label" >&2
      echo "test-queue-admit: verdict=admit reason=probe-unavailable load1=unknown hard_load_ceiling=$HARD_LOAD_CEILING remote_hosts=$hosts_field spool=$SPOOL"
      finish 0
    fi
    needs_cooldown=0
    if [ "$ADMIT_COOLDOWN" -gt 0 ]; then
      if ! awk -v l="$load" -v c="$LOAD_CEILING" 'BEGIN { exit !(l + 0 < c + 0) }' || [ -n "$last_reason" ]; then
        needs_cooldown=1
      fi
    fi
    if ! awk -v l="$load" -v h="$HARD_LOAD_CEILING" 'BEGIN { exit !(l + 0 < h + 0) }'; then
      reason=load
      msg="load $load is at or above hard_load_ceiling $HARD_LOAD_CEILING"
    elif [ "$needs_cooldown" = 1 ]; then
      if admit_cooldown_take; then
        echo "test-queue-admit: verdict=admit reason=ok load1=$load hard_load_ceiling=$HARD_LOAD_CEILING remote_hosts=$hosts_field spool=$SPOOL"
        finish 0
      fi
      reason=cooldown
      if ! awk -v l="$load" -v c="$LOAD_CEILING" 'BEGIN { exit !(l + 0 < c + 0) }'; then
        msg="admit cooldown active (${COOLDOWN_REM}s remaining at load $load >= load_ceiling $LOAD_CEILING)"
      else
        msg="admit cooldown active (${COOLDOWN_REM}s remaining at load $load below load_ceiling $LOAD_CEILING)"
      fi
    else
      echo "test-queue-admit: verdict=admit reason=ok load1=$load hard_load_ceiling=$HARD_LOAD_CEILING remote_hosts=$hosts_field spool=$SPOOL"
      finish 0
    fi

    if [ "$wait_mode" = 0 ]; then
      echo "test-queue-admit: verdict=defer reason=$reason load1=$load hard_load_ceiling=$HARD_LOAD_CEILING remote_hosts=$hosts_field spool=$SPOOL"
      echo "fm-test-queue: deferring $label: $msg; wait or $(admit_route_hint)" >&2
      finish 75
    fi

    now=$(date +%s)
    if [ "$timeout" -gt 0 ] && [ "$now" -ge "$deadline" ]; then
      echo "test-queue-admit: verdict=defer reason=timeout load1=$load hard_load_ceiling=$HARD_LOAD_CEILING remote_hosts=$hosts_field spool=$SPOOL"
      echo "fm-test-queue: timed out waiting to admit $label after ${timeout}s: $msg; $(admit_route_hint) or retry later" >&2
      finish 75
    fi

    if [ "$reason" != "$last_reason" ]; then
      last_reason=$reason
      if [ -n "$REMOTE_HOSTS" ]; then
        echo "fm-test-queue: waiting to admit $label: $msg (configured remote_hosts: $REMOTE_HOSTS)" >&2
      else
        echo "fm-test-queue: waiting to admit $label: $msg" >&2
      fi
    fi

    sleep_for=$POLL
    if [ "$timeout" -gt 0 ]; then
      rem=$((deadline - now))
      if awk -v p="$POLL" -v r="$rem" 'BEGIN { exit !(r + 0 < p + 0) }'; then
        sleep_for=$rem
      fi
    fi
    sleep "$sleep_for" &
    ADMIT_SLEEP_PID=$!
    wait "$ADMIT_SLEEP_PID" 2>/dev/null || true
    ADMIT_SLEEP_PID=""
  done
}

# --- status -----------------------------------------------------------------
cmd_status() {
  local f now serving=0 waiting=0 stale=0 pos=0 load lines_s="" lines_w="" age
  [ $# -eq 0 ] || usage
  load_config
  now=$(date +%s)
  load=$(load1) || load=unknown
  if [ -d "$TICKETS" ]; then
    while IFS= read -r f; do
      ticket_read "$f" || continue
      if ! ticket_alive; then
        stale=$((stale + 1))
        continue
      fi
      if [ -n "$T_SERVED" ]; then
        serving=$((serving + 1))
        age=$(human_age $((now - T_SERVED)))
        lines_s="${lines_s}serving ticket=$((10#${f##*/})) pid=$T_PID age=$age task=${T_TASK:--} label=$T_LABEL"$'\n'
      else
        waiting=$((waiting + 1))
        pos=$((pos + 1))
        age=$(human_age $((now - ${T_ENQUEUED:-$now})))
        lines_w="${lines_w}waiting position=$pos ticket=$((10#${f##*/})) pid=$T_PID age=$age task=${T_TASK:--} label=$T_LABEL"$'\n'
      fi
    done < <(ticket_files)
  fi
  echo "test-queue: slots=$SLOTS load_ceiling=$LOAD_CEILING load1=$load serving=$serving waiting=$waiting stale=$stale spool=$SPOOL hard_load_ceiling=$HARD_LOAD_CEILING"
  printf '%s%s' "$lines_s" "$lines_w"
}

case "${1:-}" in
  -h|--help) sed -n '2,/^set -u/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 0 ;;
  run) shift; cmd_run "$@" ;;
  admit) shift; cmd_admit "$@" ;;
  status) shift; cmd_status "$@" ;;
  *) usage ;;
esac
