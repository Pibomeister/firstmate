#!/usr/bin/env bash
# fm-delegated.sh - the delegated-agent progress contract (tickets 3a and 9b).
#
# Usage: FM_HOME=<home> fm-delegated.sh <command> [flags]
#   register --task <id> --deliverable <name> --artifact <path>
#            --heartbeat-secs <n> --silence-secs <n> [--supervisor <name>]
#                                 Record one delegated overnight task. The
#                                 deliverable is a single token name; the
#                                 silence window must exceed the heartbeat.
#   dispatch --task <id>         Record a dispatch-only receipt. This is
#                                 never progress on its own.
#   heartbeat --task <id>        Record a progress heartbeat now.
#   deliver --task <id> --path <path> --hash <sha256>
#                                 Attempt to close the deliverable with a
#                                 receipt for the registered artifact path.
#                                 A wrong path, missing artifact, or hash
#                                 mismatch records the attempt and exits 1
#                                 without changing the closed state.
#   view [--task <id>]           The supervisor view: one line per task and
#                                 handoff; --task selects only that task. A
#                                 task with only a dispatch receipt renders
#                                 as state=dispatched-not-progressing.
#   check                        One supervision pass. A task silent past
#                                 its silence window produces exactly one
#                                 escalation naming task, age, and last
#                                 receipt. A handoff filed only outside the
#                                 receiver's read location produces a
#                                 delivery-failure line naming the hidden
#                                 item on every pass until it is mirrored.
#   handoff --task <task> --id <id> --receiver <id> --path <path> --hash <sha256>
#           --alt-dir <abs-dir>
#           --location read|alt
#                                 File one cross-agent handoff carrying the
#                                 artifact receipt (path plus hash) in the
#                                 chosen location. Artifact paths must be
#                                 absolute. The read channel is derived:
#                                 firstmate uses the wake queue, while a
#                                 local task uses its recorded inbox.
#                                 Remote task inbox delivery is refused.
#   mirror --id <id>             Mirror a hidden handoff into the read
#                                 location its receiver actually reads.
#
#   receipt [--receiver <id>] [--before-remove <absolute-path>]
#                                 Persist verified consumption before cleanup.
#                                 Without a filter, collect all acknowledgements.
#                                 Refuse removal of unreceipted artifacts under
#                                 each supplied removal path.
#   retire --task <id>            Remove a task's delegated record once the task
#                                 is torn down, keeping handoff receipts intact.
#
# Records and delivery locations (state defaults to FM_HOME/state):
#   state/delegated/<task>.record       one key=value record per task.
#   state/delegated/handoffs/<id>.record one key=value record per handoff.
#   FM_STATE_OVERRIDE selects a different state root.
#   Firstmate reads the wake queue; other receivers read NNN.msg and handled/.
#   The caller-supplied <alt-dir>/NNN.msg holds a non-read placement until
#   mirrored and may be outside the owner home.
#
# This command never instructs, pushes, restarts, or stops any external
# agent. Escalation and delivery failure are reports to the delegating
# supervisor only.
#
# Test seam, honoured only with FM_TEST_SEAM=1: FM_DELEGATED_NOW fixes the
# clock.
#
# Exit status: 0 on success, 1 on a refused or failed receipt, 2 on usage.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DELEGATED_DIR="$STATE/delegated"
HANDOFF_DIR="$DELEGATED_DIR/handoffs"

# shellcheck source=bin/fm-delegated-lib.sh
. "$SCRIPT_DIR/fm-delegated-lib.sh"
# shellcheck source=bin/fm-task-inbox-lib.sh
. "$SCRIPT_DIR/fm-task-inbox-lib.sh"

usage() {
  awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "$0"
}

die() { printf 'fm-delegated: %s\n' "$*" >&2; exit 1; }
usage_die() { printf 'fm-delegated: %s\n' "$*" >&2; exit 2; }

now_epoch() { fm_del_now; }

valid_secs() {  # <value>
  case "$1" in ''|0*|*[!0-9]*) return 1 ;; esac
  [ "${#1}" -le 10 ]
}

single_line() {  # <value>: no tab or newline
  case "$1" in *"$tab"*|*$'\n'*|*$'\r'*) return 1 ;; esac
  return 0
}
tab=$(printf '\t')

safe_regular_record() { [ -f "$1" ] && [ ! -L "$1" ]; }
safe_create_target() { [ ! -e "$1" ] && [ ! -L "$1" ]; }

task_file() { printf '%s/%s.record' "$DELEGATED_DIR" "$1"; }
handoff_file() { printf '%s/%s.record' "$HANDOFF_DIR" "$1"; }

require_task() {  # <id>: fills T_FILE or dies
  fm_del_valid_id "$1" || die "invalid task id: $1"
  T_FILE=$(task_file "$1")
  safe_regular_record "$T_FILE" || die "no delegated task recorded: $1"
}

load_task() {
  local line key value
  T_TASK='' T_DELIVERABLE='' T_ARTIFACT='' T_HEARTBEAT='' T_SILENCE='' T_SUPERVISOR='' T_REGISTERED='' T_DISPATCHED='' T_LAST_KIND='' T_LAST_AT='' T_LAST_PATH='' T_LAST_HASH='' T_HAS_PROGRESS='' T_CLOSED='' T_CLOSED_AT='' T_ESCALATED='' T_ATTEMPT=''
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in *=*) ;; *) continue ;; esac
    key=${line%%=*}
    value=${line#*=}
    case "$key" in
      task) T_TASK=$value ;;
      deliverable) T_DELIVERABLE=$value ;;
      artifact_path) T_ARTIFACT=$value ;;
      heartbeat_secs) T_HEARTBEAT=$value ;;
      silence_secs) T_SILENCE=$value ;;
      supervisor) T_SUPERVISOR=$value ;;
      registered_at) T_REGISTERED=$value ;;
      dispatched_at) T_DISPATCHED=$value ;;
      last_receipt_kind) T_LAST_KIND=$value ;;
      last_receipt_at) T_LAST_AT=$value ;;
      last_receipt_path) T_LAST_PATH=$value ;;
      last_receipt_hash) T_LAST_HASH=$value ;;
      has_progress) T_HAS_PROGRESS=$value ;;
      closed) T_CLOSED=$value ;;
      closed_at) T_CLOSED_AT=$value ;;
      escalated_at) T_ESCALATED=$value ;;
      last_attempt) T_ATTEMPT=$value ;;
    esac
  done < "$1"
  [ -n "$T_HAS_PROGRESS" ] || T_HAS_PROGRESS=0
  [ -n "$T_CLOSED" ] || T_CLOSED=0
}

save_task() {  # <file>
  local tmp
  [ ! -L "$1" ] && [ ! -d "$1" ] || return 1
  tmp=$(mktemp "${1%/*}/.record.XXXXXX") || return 1
  {
    printf 'task=%s\n' "$T_TASK"
    printf 'deliverable=%s\n' "$T_DELIVERABLE"
    printf 'artifact_path=%s\n' "$T_ARTIFACT"
    printf 'heartbeat_secs=%s\n' "$T_HEARTBEAT"
    printf 'silence_secs=%s\n' "$T_SILENCE"
    printf 'supervisor=%s\n' "$T_SUPERVISOR"
    printf 'registered_at=%s\n' "$T_REGISTERED"
    printf 'dispatched_at=%s\n' "$T_DISPATCHED"
    printf 'last_receipt_kind=%s\n' "$T_LAST_KIND"
    printf 'last_receipt_at=%s\n' "$T_LAST_AT"
    printf 'last_receipt_path=%s\n' "$T_LAST_PATH"
    printf 'last_receipt_hash=%s\n' "$T_LAST_HASH"
    printf 'has_progress=%s\n' "$T_HAS_PROGRESS"
    printf 'closed=%s\n' "$T_CLOSED"
    printf 'closed_at=%s\n' "$T_CLOSED_AT"
    printf 'escalated_at=%s\n' "$T_ESCALATED"
    printf 'last_attempt=%s\n' "$T_ATTEMPT"
  } > "$tmp" || { rm -f "$tmp"; return 1; }
  mv -f -- "$tmp" "$1" || { rm -f "$tmp"; return 1; }
}

last_activity() {  # prints newest of registered/dispatched/last-receipt epochs
  local best=0 v
  for v in "$T_REGISTERED" "$T_DISPATCHED" "$T_LAST_AT"; do
    case "$v" in ''|*[!0-9]*) continue ;; esac
    [ "$v" -gt "$best" ] && best=$v
  done
  printf '%s' "$best"
}

last_receipt_label() {
  if [ -n "$T_LAST_KIND" ] && [ -n "$T_LAST_AT" ]; then
    printf '%s@%s' "$T_LAST_KIND" "$T_LAST_AT"
  else
    printf 'none'
  fi
}

load_handoff() {
  local line key value
  H_FILE=$1
  H_TASK='' H_READ_RECEIPT='' H_MESSAGE='' H_ID='' H_RECEIVER='' H_PATH='' H_HASH='' H_READ_DIR='' H_ALT_DIR='' H_LOCATION='' H_MIRRORED=''
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in *=*) ;; *) continue ;; esac
    key=${line%%=*}
    value=${line#*=}
    case "$key" in
      task) H_TASK=$value ;;
      read_receipt) H_READ_RECEIPT=$value ;;
      message) H_MESSAGE=$value ;;
      id) H_ID=$value ;;
      receiver) H_RECEIVER=$value ;;
      artifact_path) H_PATH=$value ;;
      artifact_hash) H_HASH=$value ;;
      read_dir) H_READ_DIR=$value ;;
      alt_dir) H_ALT_DIR=$value ;;
      location) H_LOCATION=$value ;;
      mirrored) H_MIRRORED=$value ;;
    esac
  done < "$1"
  [ -n "$H_MIRRORED" ] || H_MIRRORED=0
}

save_handoff() {  # <file>
  local tmp
  [ ! -L "$1" ] && [ ! -d "$1" ] || return 1
  tmp=$(mktemp "${1%/*}/.record.XXXXXX") || return 1
  {
    printf 'task=%s\n' "$H_TASK"
    printf 'read_receipt=%s\n' "$H_READ_RECEIPT"
    printf 'message=%s\n' "$H_MESSAGE"
    printf 'id=%s\n' "$H_ID"
    printf 'receiver=%s\n' "$H_RECEIVER"
    printf 'artifact_path=%s\n' "$H_PATH"
    printf 'artifact_hash=%s\n' "$H_HASH"
    printf 'read_dir=%s\n' "$H_READ_DIR"
    printf 'alt_dir=%s\n' "$H_ALT_DIR"
    printf 'location=%s\n' "$H_LOCATION"
    printf 'mirrored=%s\n' "$H_MIRRORED"
  } > "$tmp" || { rm -f "$tmp"; return 1; }
  mv -f -- "$tmp" "$1" || { rm -f "$tmp"; return 1; }
}

handoff_body() {
  printf 'handoff=%s task=%s receiver=%s artifact=%s hash=%s' "$H_ID" "$H_TASK" "$H_RECEIVER" "$H_PATH" "$H_HASH"
}

receiver_uses_remote_transport() {
  [ -n "$(fm_del_record_get "$STATE/$1.meta" remote_host)" ]
}

wake_ledger_has_key() {  # <ledger-file> <key>
  safe_regular_record "$1" || return 1
  perl -e '
    my $want = shift @ARGV;
    while (<STDIN>) {
      chomp;
      my @f = split /\t/, $_, -1;
      next unless defined $f[1] && ($f[1] eq "ack" || $f[1] eq "consumed");
      my $arr = defined $f[5] ? $f[5] : "";
      while ($arr =~ /"((?:\\.|[^"\\])*)"/g) {
        my $s = $1;
        $s =~ s/\\(["\\\/bfnrt])/$1 eq "n" ? "\n" : $1 eq "r" ? "\r" : $1 eq "t" ? "\t" : $1 eq "b" ? "\b" : $1 eq "f" ? "\f" : $1/ge;
        exit 0 if $s eq $want;
      }
    }
    exit 1;
  ' -- "$2" < "$1"
}

handoff_state() {
  local pending="$H_READ_DIR/${H_MESSAGE##*/}" handled="$H_READ_DIR/handled/${H_MESSAGE##*/}" body
  H_STATE=delivery-failure
  if [ -n "$H_PATH" ] && fm_del_valid_hash "$H_HASH" && [ "$H_READ_RECEIPT" = "$H_PATH@$H_HASH" ]; then
    H_STATE='read'
    return
  fi
  fm_del_verify_artifact "$H_PATH" "$H_HASH" >/dev/null || return 0
  [ -n "$H_MESSAGE" ] && [ "$H_MIRRORED" = 1 ] || return 0
  if [ "$H_RECEIVER" = firstmate ]; then
    if safe_regular_record "$FM_WAKE_QUEUE" && FM_DELEGATED_BODY="$(handoff_body)" awk -F '\t' -v key="$H_MESSAGE" \
      'BEGIN { body=ENVIRON["FM_DELEGATED_BODY"] } $4 == key && $5 == body { found=1 } END { exit !found }' < "$FM_WAKE_QUEUE"; then
      H_STATE=mirrored
      return
    fi
    wake_ledger_has_key "$STATE/wake-ledger.tsv" "$H_MESSAGE" || return 0
  else
    receiver_uses_remote_transport "$H_RECEIVER" && return 0
    if safe_regular_record "$STATE/$H_RECEIVER.meta" && body=$(fm_task_inbox_body "$pending" 2>/dev/null) && [ "$body" = "$(handoff_body)" ]; then
      H_STATE=mirrored
      return
    fi
    body=$(fm_task_inbox_body "$handled" 2>/dev/null) && [ "$body" = "$(handoff_body)" ] || return 0
  fi
  H_READ_RECEIPT="$H_PATH@$H_HASH"
  save_handoff "$H_FILE" || die "cannot record read receipt: $H_ID"
  H_STATE='read'
}

wake_once() {
  local key=$1 text=$2 status=0 delivered=0
  fm_wake_queue_lock_acquire || return 1
  if safe_regular_record "$FM_WAKE_QUEUE" && awk -F '\t' -v key="$key" \
    '$4 == key { found=1 } END { exit !found }' < "$FM_WAKE_QUEUE"; then
    delivered=1
  elif wake_ledger_has_key "$STATE/wake-ledger.tsv" "$key"; then
    delivered=1
  fi
  [ "$delivered" = 1 ] || fm_wake_append_locked check "$key" "$text" || status=1
  fm_lock_release "$FM_WAKE_QUEUE_LOCK" || status=1
  return "$status"
}

wake_pending_once() {
  local key=$1 text=$2 status=0 pending=0
  fm_wake_queue_lock_acquire || return 1
  if safe_regular_record "$FM_WAKE_QUEUE" && awk -F '\t' -v key="$key" \
    '$4 == key { found=1 } END { exit !found }' < "$FM_WAKE_QUEUE"; then
    pending=1
  fi
  [ "$pending" = 1 ] || fm_wake_append_locked check "$key" "$text" || status=1
  fm_lock_release "$FM_WAKE_QUEUE_LOCK" || status=1
  return "$status"
}

receiver_inbox_write() {
  local receiver=$1 text=$2 marker=${3:-} lock status=0 f body
  lock=$(fm_meta_lock_path "$STATE/$receiver.meta") || return 1
  fm_lock_try_acquire "$lock" || return 75
  if ! safe_regular_record "$STATE/$receiver.meta"; then
    fm_lock_release "$lock"
    return 75
  fi
  if receiver_uses_remote_transport "$receiver"; then
    printf 'fm-delegated: receiver %s requires remote transport; local delivery refused\n' "$receiver" >&2
    fm_lock_release "$lock"
    return 75
  fi
  if [ -n "$marker" ]; then
    for f in "$STATE/$receiver.inbox/"*.msg "$STATE/$receiver.inbox/handled/"*.msg; do
      if ! body=$(fm_task_inbox_body "$f" 2>/dev/null); then
        f="$STATE/$receiver.inbox/handled/${f##*/}"
        body=$(fm_task_inbox_body "$f" 2>/dev/null) || continue
      fi
      if [ "${body%%$'\n'*}" = "$marker" ]; then
        text=${body#*$'\n'}
        break
      fi
    done
    text="$marker"$'\n'"$text"
  fi
  fm_task_inbox_write_idempotent "$STATE" "$receiver" "$text" || status=1
  fm_lock_release "$lock" || status=1
  return "$status"
}

alt_dir_conflicts_with_state() {  # <alt-dir>
  perl -MCwd=abs_path -MFile::Basename=dirname,basename -e '
    my ($alt, $state) = @ARGV;
    my $state_real = abs_path($state);
    exit 0 unless defined $state_real;
    $state_real =~ s{/+$}{} unless $state_real eq "/";
    my $cur = $alt;
    $cur =~ s{/+$}{} unless $cur eq "/";
    exit 0 if -l $cur;
    my @tail;
    while (1) {
      exit 0 if -l $cur && !-e $cur;
      if (-e $cur) {
        my $real = abs_path($cur);
        exit 0 unless defined $real;
        $real =~ s{/+$}{} unless $real eq "/";
        for my $p (@tail) {
          if ($p eq "..") { $real = dirname($real); $real =~ s{/+$}{} unless $real eq "/"; }
          elsif ($p ne "" && $p ne ".") { $real = ($real eq "/" ? "" : $real) . "/" . $p; }
        }
        exit 0 if $real eq $state_real || index($real, ($state_real eq "/" ? "" : $state_real) . "/") == 0;
        exit 1;
      }
      my $parent = dirname($cur);
      exit 0 if $parent eq $cur;
      unshift @tail, basename($cur);
      $cur = $parent;
    }
  ' -- "$1" "$STATE"
}

write_placement() {  # <read|alt> [alt-dir]
  local mode=$1 dir=${2:-} lock status=0
  if [ "$mode" = read ]; then
    if [ "$H_RECEIVER" = firstmate ]; then
      H_MESSAGE="delegated-handoff:$H_ID:$H_HASH"
      fm_wake_append check "$H_MESSAGE" "$(handoff_body)" || return 1
    else
      H_MESSAGE=$(receiver_inbox_write "$H_RECEIVER" "$(handoff_body)") || return 1
    fi
  else
    while [ "$dir" != / ] && [ "${dir%/}" != "$dir" ]; do dir=${dir%/}; done
    [ -n "$dir" ] && [ ! -L "$dir" ] && [ ! -L "$dir/handled" ] || return 1
    mkdir -p "$dir/handled" || return 1
    [ ! -L "$dir" ] && [ ! -L "$dir/handled" ] || return 1
    lock="$dir/.seq.lock"
    [ ! -L "$lock" ] || return 1
    fm_task_inbox_lock_acquire "$lock" || return 1
    H_MESSAGE=$(_fm_task_inbox_write_record_locked "$dir" "$(handoff_body)") || status=1
    fm_lock_release "$lock" || status=1
    return "$status"
  fi
}

artifact_under() {
  perl -MCwd=abs_path -MFile::Basename=dirname,basename -e '
    my ($path, $root) = @ARGV;
    my $parent = abs_path(dirname($root));
    my @roots;
    push @roots, abs_path($root) unless -l $root;
    push @roots, $parent . "/" . basename($root) if defined $parent;
    @roots = grep { defined } @roots;
    for (@roots) { s{/+$}{} unless $_ eq "/"; }
    my @parts = split m{/+}, $path;
    my $cursor = "/";
    my $links = 0;
    while (@parts) {
      my $part = shift @parts;
      next if $part eq "" || $part eq ".";
      if ($part eq "..") { $cursor = dirname($cursor); next; }
      $cursor = ($cursor eq "/" ? "" : $cursor) . "/" . $part;
      for my $candidate (@roots) {
        exit 0 if $cursor eq $candidate || index($cursor, ($candidate eq "/" ? "" : $candidate) . "/") == 0;
      }
      if (-l $cursor) {
        exit 2 if ++$links > 40;
        my $target = readlink($cursor);
        exit 2 unless defined $target;
        $cursor = $target =~ m{^/} ? "/" : dirname($cursor);
        unshift @parts, split m{/+}, $target;
      }
    }
    exit 1;
  ' -- "$1" "$2"
}

cmd_receipt() {
  local f receiver='' root status
  local -a removal_roots=()
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --receiver)
        [ "$#" -ge 2 ] || usage_die 'receipt needs --receiver <id>'
        fm_del_valid_id "$2" || usage_die 'invalid receiver'
        receiver=$2; shift 2 ;;
      --before-remove)
        [ "$#" -ge 2 ] || usage_die 'receipt needs --before-remove <absolute-path>'
        case "$2" in /*) ;; *) usage_die 'removal path must be absolute' ;; esac
        removal_roots+=("$2"); shift 2 ;;
      *) usage_die "unknown flag: $1" ;;
    esac
  done
  for f in "$HANDOFF_DIR"/*.record; do
    safe_regular_record "$f" || continue
    load_handoff "$f"
    [ -z "$receiver" ] || [ "$H_RECEIVER" = "$receiver" ] || continue
    handoff_state
    [ "$H_STATE" != read ] || continue
    for root in ${removal_roots[@]+"${removal_roots[@]}"}; do
      status=0
      artifact_under "$H_PATH" "$root" || status=$?
      case "$status" in
        0) die "cleanup deferred: handoff $H_ID awaits a read receipt for $H_PATH" ;;
        1) ;;
        *) die "cannot check artifact retention for $H_PATH" ;;
      esac
    done
  done
}

monitor_files() {
  local kind=$1 directory=$2
  printf '%s\n' "$directory/"*.record | awk -v kind="$kind" '
    {
      file=$0; closed=""; receipt=""; path=""; hash="";
      while ((getline line < file) > 0) {
        sep=index(line, "="); if (!sep) continue;
        key=substr(line, 1, sep-1); value=substr(line, sep+1);
        if (key == "closed") closed=value;
        else if (key == "read_receipt") receipt=value;
        else if (key == "artifact_path") path=value;
        else if (key == "artifact_hash") hash=value;
      }
      close(file);
      if (kind == "task" ? closed != "1" : receipt != path "@" hash) print file;
    }
  '
}

closed_receipt() {
  printf 'closed task=%s deliverable=%s artifact=%s hash=%s\n' "$T_TASK" "$T_DELIVERABLE" "$T_LAST_PATH" "$T_LAST_HASH"
}

notify_supervisor() {
  local text=$1 key="delegated:$T_SUPERVISOR:$2"
  if safe_regular_record "$STATE/$T_SUPERVISOR.meta"; then
    receiver_inbox_write "$T_SUPERVISOR" "$text" "delegated-notification=$key" >/dev/null || return $?
  fi
  case "$2" in
    silence:*) wake_once "$key" "$text" ;;
    *) wake_pending_once "$key" "$text" ;;
  esac
}

cmd_register() {
  local task='' deliverable='' artifact='' heartbeat='' silence='' supervisor='firstmate'
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --task) [ "$#" -ge 2 ] || usage_die '--task needs a value'; task=$2; shift 2 ;;
      --deliverable) [ "$#" -ge 2 ] || usage_die '--deliverable needs a value'; deliverable=$2; shift 2 ;;
      --artifact) [ "$#" -ge 2 ] || usage_die '--artifact needs a value'; artifact=$2; shift 2 ;;
      --heartbeat-secs) [ "$#" -ge 2 ] || usage_die '--heartbeat-secs needs a value'; heartbeat=$2; shift 2 ;;
      --silence-secs) [ "$#" -ge 2 ] || usage_die '--silence-secs needs a value'; silence=$2; shift 2 ;;
      --supervisor) [ "$#" -ge 2 ] || usage_die '--supervisor needs a value'; supervisor=$2; shift 2 ;;
      *) usage_die "unknown flag: $1" ;;
    esac
  done
  [ -n "$task" ] || usage_die 'register needs --task <id>'
  [ -n "$deliverable" ] || usage_die 'register needs --deliverable <name>'
  [ -n "$artifact" ] || usage_die 'register needs --artifact <path>'
  fm_del_valid_id "$task" || usage_die "invalid task id: $task"
  fm_del_valid_id "$deliverable" || usage_die "invalid deliverable name (one token of A-Za-z0-9._-): $deliverable"
  case "$artifact" in /*) ;; *) usage_die 'artifact path must be absolute' ;; esac
  single_line "$artifact" || usage_die 'artifact path must be one line'
  valid_secs "$heartbeat" || usage_die '--heartbeat-secs must be a positive integer'
  valid_secs "$silence" || usage_die '--silence-secs must be a positive integer'
  [ "$silence" -gt "$heartbeat" ] || usage_die '--silence-secs must exceed --heartbeat-secs'
  fm_del_valid_id "$supervisor" || usage_die "invalid supervisor name: $supervisor"
  [ ! -L "$DELEGATED_DIR" ] || die "unsafe delegated state directory: $DELEGATED_DIR"
  mkdir -p "$DELEGATED_DIR" || die "cannot create $DELEGATED_DIR"
  T_FILE=$(task_file "$task")
  safe_create_target "$T_FILE" || die "delegated task already recorded: $task"
  T_TASK=$task T_DELIVERABLE=$deliverable T_ARTIFACT=$artifact
  T_HEARTBEAT=$heartbeat T_SILENCE=$silence T_SUPERVISOR=$supervisor
  T_REGISTERED=$(now_epoch) T_DISPATCHED='' T_LAST_KIND='' T_LAST_AT=''
  T_LAST_PATH='' T_LAST_HASH='' T_HAS_PROGRESS=0 T_CLOSED=0 T_CLOSED_AT=''
  T_ESCALATED='' T_ATTEMPT=''
  save_task "$T_FILE" || die "cannot record task: $task"
  printf 'registered task=%s deliverable=%s heartbeat_secs=%s silence_secs=%s\n' \
    "$task" "$deliverable" "$heartbeat" "$silence"
}

cmd_dispatch() {
  local task=''
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --task) [ "$#" -ge 2 ] || usage_die '--task needs a value'; task=$2; shift 2 ;;
      *) usage_die "unknown flag: $1" ;;
    esac
  done
  [ -n "$task" ] || usage_die 'dispatch needs --task <id>'
  require_task "$task"
  load_task "$T_FILE"
  if [ "$T_CLOSED" = 1 ]; then closed_receipt; return 0; fi
  T_DISPATCHED=$(now_epoch) T_LAST_KIND=dispatch T_LAST_AT=$T_DISPATCHED
  save_task "$T_FILE" || die "cannot record dispatch: $task"
  printf 'dispatched task=%s state=%s\n' "$task" "$(fm_del_task_state "$T_CLOSED" "$T_HAS_PROGRESS" "$T_LAST_KIND" "$T_DISPATCHED")"
}

cmd_heartbeat() {
  local task=''
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --task) [ "$#" -ge 2 ] || usage_die '--task needs a value'; task=$2; shift 2 ;;
      *) usage_die "unknown flag: $1" ;;
    esac
  done
  [ -n "$task" ] || usage_die 'heartbeat needs --task <id>'
  require_task "$task"
  load_task "$T_FILE"
  if [ "$T_CLOSED" = 1 ]; then closed_receipt; return 0; fi
  T_LAST_KIND=heartbeat T_LAST_AT=$(now_epoch) T_HAS_PROGRESS=1
  save_task "$T_FILE" || die "cannot record heartbeat: $task"
  printf 'heartbeat task=%s state=progressing\n' "$task"
}

cmd_deliver() {
  local task='' path='' hash='' verdict lower
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --task) [ "$#" -ge 2 ] || usage_die '--task needs a value'; task=$2; shift 2 ;;
      --path) [ "$#" -ge 2 ] || usage_die '--path needs a value'; path=$2; shift 2 ;;
      --hash) [ "$#" -ge 2 ] || usage_die '--hash needs a value'; hash=$2; shift 2 ;;
      *) usage_die "unknown flag: $1" ;;
    esac
  done
  [ -n "$task" ] || usage_die 'deliver needs --task <id>'
  [ -n "$path" ] || usage_die 'deliver needs --path <path>'
  [ -n "$hash" ] || usage_die 'deliver needs --hash <sha256>'
  require_task "$task"
  load_task "$T_FILE"
  lower=$(printf '%s' "$hash" | tr '[:upper:]' '[:lower:]')
  if [ "$path" = "$T_ARTIFACT" ]; then
    verdict=$(fm_del_verify_artifact "$path" "$lower") || true
  else
    verdict=wrong-artifact
  fi
  T_ATTEMPT="deliverable:$verdict@$(now_epoch)"
  if [ "$verdict" = ok ]; then
    if [ "$T_CLOSED" = 1 ]; then closed_receipt; return 0; fi
    T_LAST_KIND=deliverable T_LAST_AT=$(now_epoch) T_LAST_PATH=$path T_LAST_HASH=$lower
    T_HAS_PROGRESS=1 T_CLOSED=1 T_CLOSED_AT=$T_LAST_AT
    save_task "$T_FILE" || die "cannot close task: $task"
    printf 'closed task=%s deliverable=%s artifact=%s hash=%s\n' "$task" "$T_DELIVERABLE" "$path" "$lower"
    return 0
  fi
  save_task "$T_FILE" || die "cannot record deliver attempt: $task"
  printf 'fm-delegated: deliverable not closed task=%s reason=%s artifact=%s\n' "$task" "$verdict" "$path" >&2
  exit 1
}

print_task_view() {  # <file>
  load_task "$1"
  printf 'task=%s state=%s deliverable=%s last_receipt=%s artifact=%s\n' \
    "$T_TASK" "$(fm_del_task_state "$T_CLOSED" "$T_HAS_PROGRESS" "$T_LAST_KIND" "$T_DISPATCHED")" \
    "$T_DELIVERABLE" "$(last_receipt_label)" "$T_ARTIFACT"
}

print_handoff_view() {  # <file>
  load_handoff "$1"
  handoff_state
  printf 'handoff=%s state=%s receiver=%s artifact=%s hash=%s\n' \
    "$H_ID" "$H_STATE" "$H_RECEIVER" "$H_PATH" "$H_HASH"
}

cmd_view() {
  local task='' f
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --task) [ "$#" -ge 2 ] || usage_die '--task needs a value'; task=$2; shift 2 ;;
      *) usage_die "unknown flag: $1" ;;
    esac
  done
  if [ -n "$task" ]; then
    require_task "$task"
    print_task_view "$T_FILE"
    return 0
  fi
  for f in "$DELEGATED_DIR"/*.record; do
    safe_regular_record "$f" || continue
    print_task_view "$f"
  done
  for f in "$HANDOFF_DIR"/*.record; do
    safe_regular_record "$f" || continue
    print_handoff_view "$f"
  done
}

cmd_check() {
  [ "$#" -eq 0 ] || usage_die 'check takes no flags'
  local f now age hidden=' ' text status tf
  now=$(now_epoch)
  while IFS= read -r f; do
    safe_regular_record "$f" || continue
    load_handoff "$f"
    handoff_state
    [ "$H_STATE" = delivery-failure ] || continue
    hidden="$hidden$H_TASK "
    T_SUPERVISOR=firstmate
    if fm_del_valid_id "$H_TASK"; then
      tf=$(task_file "$H_TASK")
      if safe_regular_record "$tf"; then load_task "$tf"; fi
    fi
    [ -n "$T_SUPERVISOR" ] || T_SUPERVISOR=firstmate
    text="delivery-failure handoff=$H_ID task=$H_TASK receiver=$H_RECEIVER artifact=$H_PATH hash=$H_HASH filed=$H_LOCATION read_dir=$H_READ_DIR"
    status=0
    notify_supervisor "$text" "handoff:$H_ID" || status=$?
    case "$status" in 0|75) ;; *) die "cannot report handoff: $H_ID" ;; esac
    printf '%s\n' "$text"
  done < <(monitor_files handoff "$HANDOFF_DIR")
  while IFS= read -r f; do
    safe_regular_record "$f" || continue
    load_task "$f"
    case "$hidden" in *" $T_TASK "*) continue ;; esac
    [ -n "$T_ESCALATED" ] && continue
    if age=$(fm_del_silence_age "$now" "$(last_activity)" "$T_SILENCE"); then
      text="escalation task=$T_TASK age=$age last_receipt=$(last_receipt_label) deliverable=$T_DELIVERABLE supervisor=$T_SUPERVISOR"
      status=0
      notify_supervisor "$text" "silence:$T_TASK" || status=$?
      case "$status" in
        75) printf 'delivery-deferred task=%s supervisor=%s\n' "$T_TASK" "$T_SUPERVISOR"; continue ;;
        0) ;;
        *) die "cannot report escalation: $T_TASK" ;;
      esac
      T_ESCALATED=$now
      save_task "$f" || die "cannot record escalation: $T_TASK"
      printf '%s\n' "$text"
    fi
  done < <(monitor_files task "$DELEGATED_DIR")
}

cmd_handoff() {
  local task='' id='' receiver='' path='' hash='' alt_dir='' location='' lower verdict
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --task) [ "$#" -ge 2 ] || usage_die '--task needs a value'; task=$2; shift 2 ;;
      --id) [ "$#" -ge 2 ] || usage_die '--id needs a value'; id=$2; shift 2 ;;
      --receiver) [ "$#" -ge 2 ] || usage_die '--receiver needs a value'; receiver=$2; shift 2 ;;
      --path) [ "$#" -ge 2 ] || usage_die '--path needs a value'; path=$2; shift 2 ;;
      --hash) [ "$#" -ge 2 ] || usage_die '--hash needs a value'; hash=$2; shift 2 ;;
      --alt-dir) [ "$#" -ge 2 ] || usage_die '--alt-dir needs a value'; alt_dir=$2; shift 2 ;;
      --location) [ "$#" -ge 2 ] || usage_die '--location needs a value'; location=$2; shift 2 ;;
      *) usage_die "unknown flag: $1" ;;
    esac
  done
  [ -n "$task" ] || usage_die 'handoff needs --task <id>'
  [ -n "$id" ] || usage_die 'handoff needs --id <id>'
  [ -n "$receiver" ] || usage_die 'handoff needs --receiver <id>'
  [ -n "$path" ] || usage_die 'handoff needs --path <path>'
  [ -n "$alt_dir" ] || usage_die 'handoff needs --alt-dir <abs-dir>'
  fm_del_valid_id "$task" || usage_die "invalid task id: $task"
  fm_del_valid_id "$id" || usage_die "invalid handoff id: $id"
  fm_del_valid_id "$receiver" || usage_die "invalid receiver id: $receiver"
  case "$path" in /*) ;; *) usage_die 'artifact path must be absolute' ;; esac
  single_line "$path" || usage_die 'artifact path must be one line'
  case "$alt_dir" in /*) ;; *) usage_die '--alt-dir must be an absolute path' ;; esac
  single_line "$alt_dir" || usage_die 'alt-dir must be one line'
  case "$location" in read|alt) ;; *) usage_die '--location must be read or alt' ;; esac
  if alt_dir_conflicts_with_state "$alt_dir"; then
    die "--alt-dir must stay outside state: $alt_dir"
  fi
  require_task "$task"
  local read_dir="$STATE/$receiver.inbox"
  if [ "$receiver" = firstmate ]; then
    read_dir=$STATE
  else
    safe_regular_record "$STATE/$receiver.meta" || die "receiver has no task inbox consumer: $receiver"
  fi
  lower=$(printf '%s' "$hash" | tr '[:upper:]' '[:lower:]')
  verdict=$(fm_del_verify_artifact "$path" "$lower") || true
  [ "$verdict" = ok ] || die "handoff artifact receipt does not verify: $verdict artifact=$path"
  if [ -L "$HANDOFF_DIR" ] || { [ -e "$HANDOFF_DIR" ] && [ ! -d "$HANDOFF_DIR" ]; }; then
    die "unsafe handoff directory: $HANDOFF_DIR"
  fi
  mkdir -p "$HANDOFF_DIR" || die "cannot create $HANDOFF_DIR"
  H_FILE=$(handoff_file "$id")
  safe_create_target "$H_FILE" || die "handoff already recorded: $id"
  H_TASK=$task H_ID=$id H_RECEIVER=$receiver H_PATH=$path H_HASH=$lower
  H_READ_DIR=$read_dir H_ALT_DIR=$alt_dir H_LOCATION=$location H_MIRRORED=0 H_READ_RECEIPT=''
  if [ "$location" = read ]; then
    write_placement read || die "cannot file handoff: $id"
    H_MIRRORED=1
  else
    write_placement alt "$alt_dir" || die "cannot file handoff: $id"
  fi
  save_handoff "$H_FILE" || die "cannot record handoff: $id"
  if [ "$location" = read ]; then
    printf 'handoff=%s state=mirrored receiver=%s\n' "$id" "$receiver"
  else
    printf 'handoff=%s state=delivery-failure receiver=%s hidden=%s\n' "$id" "$receiver" "$id"
  fi
}

require_handoff() {  # <id>: fills H_FILE or dies
  fm_del_valid_id "$1" || die "invalid handoff id: $1"
  H_FILE=$(handoff_file "$1")
  safe_regular_record "$H_FILE" || die "no handoff recorded: $1"
}

cmd_mirror() {
  local id=''
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --id) [ "$#" -ge 2 ] || usage_die '--id needs a value'; id=$2; shift 2 ;;
      *) usage_die "unknown flag: $1" ;;
    esac
  done
  [ -n "$id" ] || usage_die 'mirror needs --id <id>'
  require_handoff "$id"
  load_handoff "$H_FILE"
  handoff_state
  if [ "$H_STATE" = read ]; then
    printf 'handoff=%s state=read receiver=%s\n' "$id" "$H_RECEIVER"
    return 0
  fi
  fm_del_verify_artifact "$H_PATH" "$H_HASH" >/dev/null || die "handoff artifact no longer verifies: $id"
  if [ "$H_STATE" = delivery-failure ]; then
    write_placement read || die "cannot mirror handoff: $id"
  fi
  H_MIRRORED=1 H_LOCATION=read
  save_handoff "$H_FILE" || die "cannot record mirror: $id"
  printf 'handoff=%s state=mirrored receiver=%s\n' "$id" "$H_RECEIVER"
}

cmd_retire() {
  local task=''
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --task) [ "$#" -ge 2 ] || usage_die '--task needs a value'; task=$2; shift 2 ;;
      *) usage_die "unknown flag: $1" ;;
    esac
  done
  [ -n "$task" ] || usage_die 'retire needs --task <id>'
  fm_del_valid_id "$task" || usage_die "invalid task id: $task"
  T_FILE=$(task_file "$task")
  if [ ! -e "$T_FILE" ] && [ ! -L "$T_FILE" ]; then
    return 0
  fi
  safe_regular_record "$T_FILE" || die "unsafe delegated task record: $task"
  rm -f -- "$T_FILE" || die "cannot retire delegated task: $task"
  printf 'retired task=%s\n' "$task"
}

case "${1:-}" in
  -h|--help|'') usage; exit 0 ;;
esac
[ ! -L "$STATE" ] || die 'unsafe state directory'
if [ -L "$DELEGATED_DIR" ] || { [ -e "$DELEGATED_DIR" ] && [ ! -d "$DELEGATED_DIR" ]; }; then
  die 'unsafe delegated state directory'
fi
if [ -L "$HANDOFF_DIR" ] || { [ -e "$HANDOFF_DIR" ] && [ ! -d "$HANDOFF_DIR" ]; }; then
  die 'unsafe handoff directory'
fi
mkdir -p "$DELEGATED_DIR" || die 'cannot create delegated state'
DELEGATED_LOCK="$DELEGATED_DIR/.transaction.lock"
[ ! -L "$DELEGATED_LOCK" ] || die 'unsafe delegated lock'
fm_lock_acquire_wait_max "$DELEGATED_LOCK" 60 || die 'delegated state is busy'
trap 'fm_lock_release "$DELEGATED_LOCK"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

case "${1:-}" in
  register) shift; cmd_register "$@" ;;
  dispatch) shift; cmd_dispatch "$@" ;;
  heartbeat) shift; cmd_heartbeat "$@" ;;
  deliver) shift; cmd_deliver "$@" ;;
  view) shift; cmd_view "$@" ;;
  check) shift; cmd_check "$@" ;;
  handoff) shift; cmd_handoff "$@" ;;
  mirror) shift; cmd_mirror "$@" ;;
  receipt) shift; cmd_receipt "$@" ;;
  retire) shift; cmd_retire "$@" ;;
  *) usage >&2; exit 2 ;;
esac
