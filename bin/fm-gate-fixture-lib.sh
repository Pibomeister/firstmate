#!/usr/bin/env bash
# fm-gate-fixture-lib.sh - the fixture lifecycle a gate shard runner sources so
# each shard starts only with memory to spare and leaves no container behind.
#
# Usage, from a runner script:
#   . <firstmate>/bin/fm-gate-fixture-lib.sh
#   fm_gate_fixture_begin "$label" || exit $?
#   pg_id=$(fm_gate_fixture_run "$label" --name "$label-pg" ... pgvector/pgvector:pg16)
#
# fm_gate_fixture_begin <label>
#   Runs bin/fm-memory-gate.sh with its defaults and returns its status (75)
#   without arming anything when it defers, so a shard never starts on a host
#   short of memory; this is the memory term beside the runner's own load and
#   disk checks. When it admits, it sets the shell's EXIT trap to
#   fm_gate_fixture_cleanup <label> and makes INT, TERM and HUP exit (130,
#   143, 129) so that trap runs. It replaces any EXIT trap the runner set; a
#   runner with its own exit work calls fm_gate_fixture_cleanup from it.
# fm_gate_fixture_run <label> <docker run arguments...>
#   docker run -d --rm --label firstmate-task=<label> <arguments...>, printing
#   the container id. --rm removes a fixture as soon as it stops for any
#   reason, including an engine restart or an out-of-memory kill.
# fm_gate_fixture_cleanup <label>
#   Removes (docker rm -f) every container whose firstmate-task label is
#   exactly <label>, running or stopped. A failure is reported on stderr and
#   returns 1; it never touches a container with another label or none.
#
# A label is one shard's own: never reuse one across concurrent shards, since
# cleanup removes every container that carries it.
# FM_GATE_FIXTURE_DOCKER names the docker command (default docker).

FM_GATE_FIXTURE_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

fm_gate_fixture_label_ok() {
  case "$1" in '' | *[!A-Za-z0-9._-]*) echo "fm-gate-fixture: label must be letters, digits, dot, dash or underscore: '$1'" >&2; return 2 ;; esac
}

fm_gate_fixture_begin() {  # <label>
  local rc=0
  fm_gate_fixture_label_ok "${1:-}" || return 2
  "$FM_GATE_FIXTURE_DIR/fm-memory-gate.sh" || rc=$?
  [ "$rc" -eq 0 ] || return "$rc"
  # shellcheck disable=SC2064  # the label is fixed now, on purpose
  trap "fm_gate_fixture_cleanup '$1'" EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  trap 'exit 129' HUP
}

fm_gate_fixture_run() {  # <label> <docker run arguments...>
  local label=${1:-}
  fm_gate_fixture_label_ok "$label" || return 2
  shift
  "${FM_GATE_FIXTURE_DOCKER:-docker}" run -d --rm --label "firstmate-task=$label" "$@"
}

fm_gate_fixture_cleanup() {  # <label>
  local label=${1:-} ids
  fm_gate_fixture_label_ok "$label" || return 2
  ids=$("${FM_GATE_FIXTURE_DOCKER:-docker}" ps -aq --filter "label=firstmate-task=$label") || {
    echo "fm-gate-fixture: could not list the containers labelled $label; nothing was removed" >&2
    return 1
  }
  [ -n "$ids" ] || return 0
  # shellcheck disable=SC2086  # ids are docker's own word list
  "${FM_GATE_FIXTURE_DOCKER:-docker}" rm -f $ids >/dev/null || {
    echo "fm-gate-fixture: could not remove every container labelled $label" >&2
    return 1
  }
}
