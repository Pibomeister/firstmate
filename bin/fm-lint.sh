#!/usr/bin/env bash
# fm-lint.sh - the single owner of firstmate's lint definition.
#
# Runs its file set with ShellCheck's default severity, extended analysis,
# ambient configuration disabled, and one exact ShellCheck version. CI selects
# canonical partitions; no-mistakes invokes the context-selected default, so
# both use this owner without duplicating lint configuration.
# The explicit --fast mode is local-only and disables ShellCheck's extended
# dataflow analysis while preserving ordinary shell lint checks and source
# following. CI, main, and merge-base-less runs attempt --norc
# --external-sources with full dataflow for each canonical root. An ordinary
# local branch (changed-file mode, including the no-mistakes lint step) drops
# --external-sources, keeps dataflow, and excludes SC1091, SC2034, SC2153,
# and SC2329, the codes that need library context. CI checks those codes
# on source-following attempts (see the memory fallback below). Explicit
# paths attempt --external-sources with the selected dataflow mode.
# Tests stop source analysis at imported production modules because CI analyzes
# every production shell separately as a canonical, source-aware root.
# The default (no explicit-path) path also runs bin/fm-lint-workflows.sh so a
# malformed GitHub workflow, including a self-broken ci.yml, fails locally
# before merge instead of only failing to run as CI.
#
# With no explicit paths, the file set and source-following posture depend
# on context:
#   - In CI (GITHUB_ACTIONS=true or CI=true), on the main branch, or when no
#     merge-base against origin/main (or local main) can be found, it lints
#     the full canonical set: bin/*.sh bin/backends/*.sh tests/*.sh, with
#     --external-sources and full dataflow first. CI coverage never depends
#     on a local diff; memory failures may take the narrower retry below.
#   - Otherwise (an ordinary local branch with a real merge-base) it lints
#     only the canonical-set files changed since that merge-base, including
#     uncommitted local edits, via plain local `git diff` (no network, no
#     `gh`). That local pass drops --external-sources and excludes SC1091,
#     SC2034, SC2153, and SC2329. A branch with zero matching changed files
#     skips ShellCheck and prints a "no changed lint targets" note, then
#     still runs the static architecture/hygiene checks and validates
#     workflows.
# Explicit paths always bypass this file-set selection and lint exactly the
# given paths, matching the same config, without the workflow YAML check.
# Explicit core bin/ and bin/backends/ scripts still receive the
# backend-purity, process-kill hygiene, library-layering, and heredoc-compat
# checks. The backend-purity check rejects direct Beads CLI
# invocations in the core bin/ and bin/backends/ scripts so every configured
# backlog backend follows the same tasks-axi lifecycle path. The tmux-socket
# check (fm_lint_run_tmux_socket owns its rule) and process-kill hygiene check
# (banning killall and broad pkill -f) cover bin/ and tests/ the same way,
# explicit paths included. Default and partition runs also reject
# commands.test in .no-mistakes.yaml and syntax-check bin/*.py and bin/*.mjs.
#
# Lint defaults to two concurrency-limited workers over two stable logical
# shards, and each worker runs ONE canonical root per ShellCheck process, so a
# run holds at most JOBS concurrent ShellCheck processes. Diagnostics replay
# in stable shard/root order. FM_LINT_JOBS=1 changes concurrency, not diagnostics
# or exit selection.
# --partition KofN (integers, 1 <= K <= N) splits the entire canonical inventory
# across N CI runners, each with those same concurrency-limited workers.
# Partitions are complete, disjoint, and byte-weight balanced; --list-files
# exposes their actual roots.
# Partition mode starts with full source-aware analysis, never changed-only
# or --fast, and does not accept explicit paths. Each partition also runs
# workflow lint, backend-purity, and tmux-socket checks, keeping either invocation
# independently useful.
#
# With FM_LINT_REQUIRE_BOUNDS=1, which CI sets, every per-root ShellCheck
# process runs under an enforced envelope: a wall deadline
# (FM_LINT_ROOT_SECONDS, default 1200), a terminate-then-kill cleanup grace
# (FM_LINT_ROOT_GRACE, default 5), and a per-process address-space limit
# (FM_LINT_ROOT_MEMORY_KIB, default 12582912 = 12 GiB of virtual address
# space per analysis process). The sizing rationale and RSS reduction threshold
# live beside ROOT_MEMORY_KIB below. This is not a resident-memory ceiling;
# check aggregate runner RSS in CI. The watchdog uses the shared
# bin/fm-timeout-lib.sh group-kill pattern, so a deadline or an interrupt
# removes the owned process group. Bounds mode proves the watchdog can
# actually bound a probe command and that the host accepts the memory limit
# BEFORE any root starts; when either check fails the run refuses with a
# named error, so a required-bounds run never lints uncapped. Without
# FM_LINT_REQUIRE_BOUNDS (a local developer lint, where hosts like macOS
# cannot apply the address-space limit at all) each root still runs in its
# own ShellCheck process with identical diagnostics, just unbounded.
#
# If a source-following root exits with a memory failure, it is retried once
# without --external-sources under the same memory limit and only the time
# left in that root's original deadline; with under a second left, the
# memory failure stands without a retry. A clean retry passes
# with an explicit memory-fallback reason and warning; only the same
# cross-file-dependent codes omitted in local no-source lint are excluded.
# Other findings and failed retries still fail lint. The retry's diagnostics
# replace the failed attempt's output; peak RSS is the maximum of both attempts.
#
# Per-root evidence is incremental: workers append begin/end records (root,
# mode, shard, start, end, duration, final exit status, reason, peak RSS when
# measured, and whether the final attempt followed sources) to a roots log
# as each root completes, so a mid-run kill still leaves the completed record
# and names the root in flight as begun-but-unfinished. With --telemetry the
# log is retained at
# <telemetry-without-.tsv>.roots.tsv (or <telemetry>.roots.tsv if there is no
# .tsv suffix); otherwise it lives only in the
# run's scratch dir. Reason values are ok, findings, memory-fallback,
# timeout, memory, signal:<sig>, limit-unavailable, or error:<rc>.
# Memory requires process-level evidence (a GHC exhaustion status or runtime
# error on stderr), not an echoed source excerpt or an OOM phrase in a
# filename. In partition mode begin/end
# lines also stream to stderr, and an abnormal root end is always reported
# there.
#
# Optional quiet telemetry writes one bounded TSV snapshot of content and source
# graph identity, wall/CPU/RSS, shard load, and competing ShellCheck processes.
# source_followed_directives counts directives only for roots whose final
# attempt followed sources, not roots that passed or failed a no-source retry.
#
# Usage:
#   fm-lint.sh                         lint the context-selected file set (see above)
#   fm-lint.sh --fast [path]...       local lint with extended analysis disabled
#   fm-lint.sh <path>...               lint explicit roots with the same config
#   fm-lint.sh --jobs <1|2> [path]...  override concurrent worker count
#   fm-lint.sh --partition <KofN>      lint one canonical CI partition (see fallback above)
#   fm-lint.sh --telemetry <path> ...  write a quiet metrics snapshot
#   fm-lint.sh --required-version      print the ShellCheck pin
#   fm-lint.sh --list-files            print the file set that would be linted
#   fm-lint.sh --help                  print this usage
set -u

REQUIRED_SHELLCHECK=0.11.0
# Cross-file codes that need --external-sources. No-source checks (local
# changed-file mode and memory fallback) cannot judge them.
LOCAL_NOX_EXCLUDE=SC1091,SC2034,SC2153,SC2329
SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
SELF="$SELF_DIR/fm-lint.sh"
ROOT="$(cd "$SELF_DIR/.." && pwd -P)"
cd "$ROOT" || exit 1

# Apply the Darwin bash here-document gate directly so fm-lint.sh stays safe
# even when invoked without sibling libraries beside it.
if [ -r "$SELF_DIR/fm-bash-compat-lib.sh" ]; then
  # shellcheck source=bin/fm-bash-compat-lib.sh
  . "$SELF_DIR/fm-bash-compat-lib.sh"
fi

# The sibling timeout library supplies the shared group-kill watchdog that
# bounds each root when FM_LINT_REQUIRE_BOUNDS=1 requires it; without the
# library a required-bounds run refuses in preflight rather than lint uncapped.
if [ -r "$SELF_DIR/fm-timeout-lib.sh" ]; then
  # shellcheck source=bin/fm-timeout-lib.sh
  . "$SELF_DIR/fm-timeout-lib.sh"
fi

FM_LINT_WORKER_RUN_PID=
FM_LINT_WORKER_ARGS=()
# shellcheck disable=SC2329 # Registered by the private worker's signal traps.
fm_lint_worker_stop() {
  [ -n "$FM_LINT_WORKER_RUN_PID" ] || return 0
  kill "$FM_LINT_WORKER_RUN_PID" 2>/dev/null || true
  wait "$FM_LINT_WORKER_RUN_PID" 2>/dev/null || true
  FM_LINT_WORKER_RUN_PID=
}

fm_lint_now_ms() {
  if [ -n "${EPOCHREALTIME:-}" ]; then
    local seconds=${EPOCHREALTIME%.*} micros=${EPOCHREALTIME#*.}
    printf '%s\n' "$((seconds * 1000 + 10#${micros:0:3}))"
  else
    printf '%s\n' "$(($(date +%s) * 1000))"
  fi
}

# Names are listed only for signal numbers that agree on Linux and macOS; any
# other number reports itself.
fm_lint_signal_name() {  # <signal-number>
  case "$1" in
    1) printf 'HUP\n' ;; 2) printf 'INT\n' ;; 3) printf 'QUIT\n' ;;
    6) printf 'ABRT\n' ;; 8) printf 'FPE\n' ;; 9) printf 'KILL\n' ;;
    11) printf 'SEGV\n' ;; 13) printf 'PIPE\n' ;; 14) printf 'ALRM\n' ;;
    15) printf 'TERM\n' ;; 24) printf 'XCPU\n' ;; 25) printf 'XFSZ\n' ;;
    *) printf '%s\n' "$1" ;;
  esac
}

# Peak RSS of a finished root process: GNU time writes max_rss_kib=<KiB> while
# BSD time -l writes "maximum resident set size" in bytes.
fm_lint_root_rss() {  # <rss-file>
  local file=$1 kib
  kib=$(awk '
    /^max_rss_kib=/ { value = substr($0, 13) + 0; found = 1 }
    /maximum resident set size/ { value = int($1 / 1024); found = 1 }
    END { if (found) print value }
  ' "$file" 2>/dev/null)
  printf '%s\n' "${kib:-unavailable}"
}

fm_lint_max_root_rss() {  # <rss-kib> <rss-kib>
  local first=$1 second=$2
  case "$first" in ''|unavailable|*[!0-9]*) printf '%s\n' "$second"; return ;; esac
  case "$second" in ''|unavailable|*[!0-9]*) printf '%s\n' "$first"; return ;; esac
  if [ "$first" -gt "$second" ]; then
    printf '%s\n' "$first"
  else
    printf '%s\n' "$second"
  fi
}

# Map a root's exit status onto the reported reason vocabulary without
# pretending every signal or nonzero exit is a memory kill: only process-level
# memory-failure evidence earns the memory reason - GHC's heap-exhaustion
# status 251, or a complete runtime memory-error line on the root's stderr -
# and that evidence is checked before a generic findings or signal reason.
# Diagnostics and their echoed source excerpts are on stdout and never count,
# and each stderr form is matched whole to its line end, so a root path that
# merely contains OOM words inside a file error never counts either.
fm_lint_classify_root() {  # <rc> <root-stderr-file>
  local rc=$1 err=$2
  case "$rc" in
    0) printf 'ok\n'; return 0 ;;
    97) printf 'limit-unavailable\n'; return 0 ;;
    251) printf 'memory\n'; return 0 ;;
  esac
  if [ "${FM_LINT_INTERNAL_BOUNDED:-none}" != none ] && [ "$rc" = 124 ]; then
    printf 'timeout\n'; return 0
  fi
  if grep -qE '^[^[:space:]:]+: (out of memory \(requested [0-9]+ bytes\)|Heap exhausted;)$|: resource exhausted \((Cannot allocate memory|out of memory)\)$' "$err" 2>/dev/null; then
    printf 'memory\n'; return 0
  fi
  if [ "$rc" = 1 ]; then
    printf 'findings\n'; return 0
  fi
  if [ "${FM_LINT_INTERNAL_BOUNDED:-none}" != none ]; then
    case "$rc" in
      137)
        # The perl watchdog exits 124 on its own bound, so a bare 137 is a real
        # SIGKILL of the child; GNU/BSD timeout instead report 137 when their
        # configured kill had to fire at the bound.
        if [ "${FM_LINT_INTERNAL_BOUNDED:-}" = perl ]; then
          printf 'signal:KILL\n'; return 0
        fi
        printf 'timeout\n'; return 0
        ;;
    esac
  fi
  case "$rc" in
    ''|*[!0-9]*) printf 'error\n' ;;
    *)
      if [ "$rc" -gt 128 ]; then
        printf 'signal:%s\n' "$(fm_lint_signal_name "$((rc - 128))")"
      else
        printf 'error:%s\n' "$rc"
      fi
      ;;
  esac
}

# Run one ShellCheck invocation under the given deadline and the per-root
# address-space limit, returning its exit status in FM_LINT_LAST_RC.
fm_lint_exec_root() {  # <path> <stdout-file> <stderr-file> <rss-file> <seconds> <args...>
  local path=$1 root_out=$2 root_err=$3 rss_file=$4 seconds=$5 invocation_rc=0
  shift 5
  if [ "${FM_LINT_INTERNAL_BOUNDED:-none}" != none ]; then
    # The watchdog runs in a process group of its own (the same setpgrp hop the
    # workers use), so the owner's TERM-then-KILL group sweep cannot kill it
    # before it has forwarded the signal to the root's own group. If the worker
    # dies before its trap can signal the watchdog, the watchdog's parent-death
    # check still starts the same terminate-then-kill escalation; the worker
    # names itself as that owner before the launch, so a worker that dies while
    # the watchdog is still starting is detected too.
    ( FM_EXEC_TIMED_OWNER_PID=$$ exec "${FM_LINT_PERL_BIN:-perl}" -e 'setpgrp(0, 0) or die "setpgrp: $!"; exec @ARGV or die "exec: $!"' \
        "${BASH:-bash}" "$SELF" --internal-timed \
        "$seconds" "$FM_LINT_INTERNAL_GRACE" \
        "${BASH:-bash}" "$SELF" --internal-root "$rss_file" "$FM_LINT_INTERNAL_MEMORY_KIB" \
        "$FM_LINT_SHELLCHECK" "$@" -- "$path" ) > "$root_out" 2> "$root_err" &
    FM_LINT_WORKER_RUN_PID=$!
    wait "$FM_LINT_WORKER_RUN_PID" || invocation_rc=$?
    FM_LINT_WORKER_RUN_PID=
  else
    "$FM_LINT_SHELLCHECK" "$@" -- "$path" > "$root_out" 2> "$root_err" &
    FM_LINT_WORKER_RUN_PID=$!
    wait "$FM_LINT_WORKER_RUN_PID" || invocation_rc=$?
    FM_LINT_WORKER_RUN_PID=
  fi
  FM_LINT_LAST_RC=$invocation_rc
}

# Run one selected root, retry memory failures without source following, record
# its lifecycle in the roots log, and append the final diagnostics.
fm_lint_run_root() {  # <index> <path> <output-dir> <shard-index>
  local index=$1 path=$2 output_dir=$3 shard_index=$4
  local root_out="$output_dir/root.$shard_index.$index.out"
  local root_err="$output_dir/root.$shard_index.$index.err"
  local rss_file="$output_dir/root.$shard_index.$index.rss"
  local fallback_out="$output_dir/root.$shard_index.$index.fallback.out"
  local fallback_err="$output_dir/root.$shard_index.$index.fallback.err"
  local fallback_rss="$output_dir/root.$shard_index.$index.fallback.rss"
  local start_ms end_ms duration_ms invocation_rc=0 reason rss_kib initial_rc initial_reason
  local fallback_secs
  local final_follow_sources=${FM_LINT_INTERNAL_FOLLOW_SOURCES:-1}
  local -a fallback_args
  start_ms=$(fm_lint_now_ms)
  if [ -n "${FM_LINT_INTERNAL_ROOTS_LOG:-}" ]; then
    printf 'begin\t%s\t%s\t%s\t%s\t%s\n' \
      "$index" "$path" "$shard_index" "${FM_LINT_INTERNAL_MODE:-}" "$start_ms" \
      >> "$FM_LINT_INTERNAL_ROOTS_LOG"
  fi
  if [ "${FM_LINT_INTERNAL_PROGRESS:-0}" = 1 ]; then
    printf 'fm-lint: begin %s (shard %s, %s mode)\n' \
      "$path" "$shard_index" "${FM_LINT_INTERNAL_MODE:-unknown}" >&2
  fi
  fm_lint_exec_root "$path" "$root_out" "$root_err" "$rss_file" \
    "$FM_LINT_INTERNAL_ROOT_SECS" "${FM_LINT_WORKER_ARGS[@]}"
  invocation_rc=$FM_LINT_LAST_RC
  reason=$(fm_lint_classify_root "$invocation_rc" "$root_err")
  initial_rc=$invocation_rc
  initial_reason=$reason
  # The retry spends what is left of this root's one deadline rather than a
  # fresh one, so both attempts together still fit the budget CI sized its job
  # timeout around.
  fallback_secs=$(( (start_ms + FM_LINT_INTERNAL_ROOT_SECS * 1000 - $(fm_lint_now_ms)) / 1000 ))
  if [ "$reason" = memory ] \
    && [ "${FM_LINT_INTERNAL_FOLLOW_SOURCES:-1}" -eq 1 ] \
    && [ "${FM_LINT_INTERNAL_BOUNDED:-none}" != none ] \
    && [ "$fallback_secs" -lt 1 ]; then
    printf 'fm-lint: %s hit the memory ceiling with --external-sources (reason=%s rc=%s); no time left in its %ss deadline to retry without it\n' \
      "$path" "$initial_reason" "$initial_rc" "$FM_LINT_INTERNAL_ROOT_SECS" >> "$output_dir/shard.$shard_index.out"
    rss_kib=$(fm_lint_root_rss "$rss_file")
    cat "$root_out" "$root_err" >> "$output_dir/shard.$shard_index.out"
  elif [ "$reason" = memory ] \
    && [ "${FM_LINT_INTERNAL_FOLLOW_SOURCES:-1}" -eq 1 ]; then
    fallback_args=()
    for arg in "${FM_LINT_WORKER_ARGS[@]}"; do
      [ "$arg" = --external-sources ] || fallback_args+=("$arg")
    done
    [ -z "$LOCAL_NOX_EXCLUDE" ] || fallback_args+=("--exclude=$LOCAL_NOX_EXCLUDE")
    fm_lint_exec_root "$path" "$fallback_out" "$fallback_err" "$fallback_rss" \
      "$fallback_secs" "${fallback_args[@]}"
    final_follow_sources=0
    invocation_rc=$FM_LINT_LAST_RC
    reason=$(fm_lint_classify_root "$invocation_rc" "$fallback_err")
    rss_kib=$(fm_lint_max_root_rss \
      "$(fm_lint_root_rss "$rss_file")" "$(fm_lint_root_rss "$fallback_rss")")
    printf 'fm-lint: %s hit the memory ceiling with --external-sources (reason=%s rc=%s); retried without it' \
      "$path" "$initial_reason" "$initial_rc" >> "$output_dir/shard.$shard_index.out"
    if [ "$reason" = ok ]; then
      reason=memory-fallback
      invocation_rc=0
      printf '; fallback passed with cross-file codes excluded (%s)\n' "$LOCAL_NOX_EXCLUDE" \
        >> "$output_dir/shard.$shard_index.out"
    else
      printf '; fallback reason=%s rc=%s\n' "$reason" "$invocation_rc" \
        >> "$output_dir/shard.$shard_index.out"
    fi
    cat "$fallback_out" "$fallback_err" >> "$output_dir/shard.$shard_index.out"
  else
    rss_kib=$(fm_lint_root_rss "$rss_file")
    cat "$root_out" "$root_err" >> "$output_dir/shard.$shard_index.out"
  fi
  end_ms=$(fm_lint_now_ms)
  duration_ms=$((end_ms - start_ms))
  if [ -n "${FM_LINT_INTERNAL_ROOTS_LOG:-}" ]; then
    printf 'end\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
      "$index" "$path" "$shard_index" "${FM_LINT_INTERNAL_MODE:-}" \
      "$start_ms" "$end_ms" "$duration_ms" "$invocation_rc" "$reason" "$rss_kib" "$final_follow_sources" \
      >> "$FM_LINT_INTERNAL_ROOTS_LOG"
  fi
  if [ "${FM_LINT_INTERNAL_PROGRESS:-0}" = 1 ] || { [ "$reason" != ok ] && [ "$reason" != findings ] && [ "$reason" != memory-fallback ]; }; then
    printf 'fm-lint: end %s reason=%s rc=%s duration_ms=%s rss_kib=%s\n' \
      "$path" "$reason" "$invocation_rc" "$duration_ms" "$rss_kib" >&2
  fi
  return "$invocation_rc"
}

fm_lint_worker() {  # <manifest> <output-dir> <shard-index>
  local manifest=$1 output_dir=$2 shard_index=$3 tab entry index path output invocation_rc rc=0
  local -a root_entries
  root_entries=()
  tab=$(printf '\t')
  while IFS="$tab" read -r index path || [ -n "${index:-}${path:-}" ]; do
    [ -n "${index:-}" ] || continue
    root_entries+=("$index	$path")
  done < "$manifest"
  output="$output_dir/shard.$shard_index"
  if [ "${#root_entries[@]}" -gt 0 ]; then
    trap 'fm_lint_worker_stop; exit 129' HUP
    trap 'fm_lint_worker_stop; exit 130' INT
    trap 'fm_lint_worker_stop; exit 143' TERM
    FM_LINT_WORKER_ARGS=(--norc)
    if [ "${FM_LINT_INTERNAL_FOLLOW_SOURCES:-1}" -eq 1 ]; then
      FM_LINT_WORKER_ARGS+=(--external-sources)
    fi
    if [ -n "${FM_LINT_INTERNAL_EXCLUDE:-}" ]; then
      FM_LINT_WORKER_ARGS+=(--exclude="$FM_LINT_INTERNAL_EXCLUDE")
    fi
    if [ "${FM_LINT_INTERNAL_FAST:-0}" -eq 1 ]; then
      FM_LINT_WORKER_ARGS+=(--extended-analysis=false)
    fi
    : > "$output.out"
    for entry in "${root_entries[@]}"; do
      index=${entry%%"$tab"*}
      path=${entry#*"$tab"}
      invocation_rc=0
      fm_lint_run_root "$index" "$path" "$output_dir" "$shard_index" || invocation_rc=$?
      if [ "$rc" -eq 0 ] && [ "$invocation_rc" -ne 0 ]; then
        rc=$invocation_rc
      fi
    done
    trap - HUP INT TERM
  else
    : > "$output.out"
  fi
  printf '%s\n' "$rc" > "$output.rc"
  return "$rc"
}

# Private subprocess mode used only by the bounded parent above.
if [ "${1:-}" = "--internal-worker" ]; then
  [ "${FM_LINT_INTERNAL:-}" = 1 ] || {
    printf 'fm-lint.sh: --internal-worker is private to the lint owner.\n' >&2
    exit 2
  }
  [ "$#" -eq 4 ] && [ -n "${FM_LINT_SHELLCHECK:-}" ] || exit 2
  fm_lint_worker "$2" "$3" "$4"
  exit $?
fi

# Private per-root payload mode used only by the bounded runner above: apply
# the per-process address-space limit (a positive KiB count), then exec
# /usr/bin/time for the per-root peak-RSS record when it is available, else the
# tool itself. A limit the host cannot apply exits 97 so the parent reports
# limit-unavailable instead of running uncapped.
if [ "${1:-}" = "--internal-root" ]; then
  [ "${FM_LINT_INTERNAL:-}" = 1 ] || {
    printf 'fm-lint.sh: --internal-root is private to the lint owner.\n' >&2
    exit 2
  }
  [ "$#" -ge 4 ] || exit 2
  internal_rss_file=$2
  internal_memory_kib=$3
  shift 3
  case "$internal_memory_kib" in
    ''|0*|*[!0-9]*)
      printf 'fm-lint.sh: --internal-root memory limit must be a positive KiB count, got %s\n' \
        "$internal_memory_kib" >&2
      exit 2
      ;;
  esac
  ulimit -v "$internal_memory_kib" 2>/dev/null || {
    printf 'fm-lint.sh: per-root memory limit %s KiB is not enforceable on this host\n' \
      "$internal_memory_kib" >&2
    exit 97
  }
  if [ -x /usr/bin/time ]; then
    if [ "$(uname)" = Darwin ]; then
      exec /usr/bin/time -l -o "$internal_rss_file" "$@"
    fi
    exec /usr/bin/time -f 'max_rss_kib=%M' -o "$internal_rss_file" "$@"
  fi
  exec "$@"
fi

# Private bounded-run mode used only by the per-root runner above: the caller
# has already moved this process into its own group, so re-enter through SELF
# keeps the watchdog out of the worker's killable group while resolving the
# shared fm_exec_timed implementation through the same source path.
if [ "${1:-}" = "--internal-timed" ]; then
  [ "${FM_LINT_INTERNAL:-}" = 1 ] || {
    printf 'fm-lint.sh: --internal-timed is private to the lint owner.\n' >&2
    exit 2
  }
  [ "$#" -ge 4 ] || exit 2
  declare -F fm_exec_timed >/dev/null 2>&1 || {
    printf 'fm-lint.sh: fm-timeout-lib.sh is required for bounded runs.\n' >&2
    exit 127
  }
  fm_exec_timed "$2" "$3" "${@:4}"
fi

if [ "${1:-}" = "--required-version" ]; then
  printf '%s\n' "$REQUIRED_SHELLCHECK"
  exit 0
fi

fm_lint_usage() {
  awk '
    NR == 1 { next }
    /^#/ { sub(/^# ?/, ""); print; next }
    { exit }
  ' "$SELF"
}

# Default no-args lint also validates GitHub workflows. Explicit paths stay a
# ShellCheck-only override so callers can target one shell root.
fm_lint_run_workflows() {
  [ "$EXPLICIT_PATHS" -eq 0 ] || return 0
  "$SELF_DIR/fm-lint-workflows.sh"
}

fm_lint_canonical_path() {
  # shellcheck disable=SC2016 # Perl, not the shell, expands $ARGV.
  "$PERL_BIN" -MCwd=realpath -e '
    my $resolved = realpath($ARGV[0]);
    exit 1 unless defined $resolved;
    print $resolved;
  ' "$1" 2>/dev/null
}

# Backend adapters belong behind tasks-axi. Keep direct Beads CLI invocations
# out of firstmate's core scripts so every configured backend follows the same
# lifecycle path.
fm_lint_run_backend_purity() {
  local findings path canonical
  local -a purity_roots
  purity_roots=()
  if [ "$EXPLICIT_PATHS" -eq 0 ]; then
    purity_roots=(bin/*.sh bin/backends/*.sh)
  else
    for path in "${ROOTS[@]}"; do
      [ -f "$path" ] || continue
      canonical=$(fm_lint_canonical_path "$path") || continue
      case "$canonical" in
        "$ROOT"/bin/*.sh|"$ROOT"/bin/backends/*.sh)
          purity_roots+=("$canonical")
          ;;
      esac
    done
  fi
  [ "${#purity_roots[@]}" -gt 0 ] || return 0
  findings=$(LC_ALL=C awk '
    function hex_value(character) {
      return index("0123456789abcdef", tolower(character)) - 1
    }
    function ansi_number(digits, base,    i, value) {
      value=0
      for (i=1; i <= length(digits); i++) value=value * base + hex_value(substr(digits, i, 1))
      return value
    }
    # Non-printable and non-ASCII bytes can never spell the bd command, so a
    # placeholder keeps them from colliding into it.
    function ansi_character(value) {
      if (value < 32 || value > 126) return "?"
      return sprintf("%c", value)
    }
    function invokes_bd(segment) {
      sub(/^[[:space:]]+/, "", segment)
      while (1) {
        previous=segment
        sub(/^(if|then|elif|else|while|until|do)[[:space:]]+/, "", segment)
        sub(/^![[:space:]]+/, "", segment)
        sub(/^(command|exec)[[:space:]]+/, "", segment)
        sub(/^[[:alpha:]_][[:alnum:]_]*=[^[:space:]]+[[:space:]]+/, "", segment)
        if (segment ~ /^env[[:space:]]+/) {
          sub(/^env[[:space:]]+/, "", segment)
          while (1) {
            if (segment ~ /^--[[:space:]]+/) {
              sub(/^--[[:space:]]+/, "", segment)
              break
            }
            if (segment ~ /^(-u|--unset|-C|--chdir|-S|--split-string|--argv0)[[:space:]]+[^[:space:]]+[[:space:]]+/) {
              sub(/^(-u|--unset|-C|--chdir|-S|--split-string|--argv0)[[:space:]]+[^[:space:]]+[[:space:]]+/, "", segment)
              continue
            }
            if (segment ~ /^--(unset|chdir|split-string|argv0)=[^[:space:]]+[[:space:]]+/) {
              sub(/^--(unset|chdir|split-string|argv0)=[^[:space:]]+[[:space:]]+/, "", segment)
              continue
            }
            if (segment ~ /^(-i|--ignore-environment|-0|--null|-v|--debug)[[:space:]]+/) {
              sub(/^(-i|--ignore-environment|-0|--null|-v|--debug)[[:space:]]+/, "", segment)
              continue
            }
            if (segment ~ /^[[:alpha:]_][[:alnum:]_]*=[^[:space:]]+[[:space:]]+/) {
              sub(/^[[:alpha:]_][[:alnum:]_]*=[^[:space:]]+[[:space:]]+/, "", segment)
              continue
            }
            break
          }
        }
        if (segment == previous) break
      }
      command_word=""
      quote=""
      ansi=0
      for (position=1; position <= length(segment); position++) {
        character=substr(segment, position, 1)
        if (quote == "") {
          if (character ~ /[[:space:]]/) break
          if (character == "$" && position < length(segment)) {
            next_character=substr(segment, position + 1, 1)
            if (next_character == "\"" || next_character == sprintf("%c", 39)) {
              position++
              quote=next_character
              ansi=(next_character == sprintf("%c", 39)) ? 1 : 0
              continue
            }
          }
          if (character == "\"" || character == sprintf("%c", 39)) {
            quote=character
            ansi=0
            continue
          }
          if (character == "\\") {
            position++
            if (position > length(segment)) return 0
            character=substr(segment, position, 1)
          }
          command_word=command_word character
          continue
        }
        if (character == quote) {
          quote=""
          ansi=0
          continue
        }
        if (character == "\\" && (quote == "\"" || ansi)) {
          position++
          if (position > length(segment)) return 0
          escape=substr(segment, position, 1)
          if (ansi) {
            # ANSI-C quoting decodes escapes, so an encoded spelling of the
            # command still runs bd and must be decoded here to be caught.
            value=-1
            if (escape == "x" || escape == "u" || escape == "U") {
              max_digits=2
              if (escape == "u") max_digits=4
              if (escape == "U") max_digits=8
              digits=""
              while (length(digits) < max_digits && position < length(segment)) {
                digit=substr(segment, position + 1, 1)
                if (digit !~ /[0-9A-Fa-f]/) break
                digits=digits digit
                position++
              }
              if (digits == "") {
                # An escape prefix with no digits yields the prefix character.
                command_word=command_word escape
                continue
              }
              value=ansi_number(digits, 16)
            } else if (escape ~ /[0-7]/) {
              digits=escape
              while (length(digits) < 3 && position < length(segment)) {
                digit=substr(segment, position + 1, 1)
                if (digit !~ /[0-7]/) break
                digits=digits digit
                position++
              }
              value=ansi_number(digits, 8)
            }
            if (value >= 0) {
              if (value == 0) {
                # NUL truncates the bash word.
                quote=""
                break
              }
              command_word=command_word ansi_character(value)
              continue
            }
            if (escape == "c") {
              # Control characters can never spell the bd command.
              if (position < length(segment)) position++
              command_word=command_word "?"
              continue
            }
            if (escape ~ /^[abeEfnrtv]$/) {
              command_word=command_word "?"
              continue
            }
            # Remaining ANSI-C escapes keep their character, and bash drops
            # the backslash before any other character.
            command_word=command_word escape
            continue
          }
          character=escape
        }
        command_word=command_word character
      }
      if (quote != "") return 0
      return command_word ~ /(^|\/)bd$/
    }
    function split_commands(line, segments,   position, character, quote, current, count) {
      delete segments
      count=0
      current=""
      quote=""
      for (position=1; position <= length(line); position++) {
        character=substr(line, position, 1)
        if (quote != "") {
          current=current character
          if (character == quote) {
            quote=""
          } else if (quote == "\"" && character == "\\") {
            position++
            if (position <= length(line)) current=current substr(line, position, 1)
          }
          continue
        }
        if (character == "\\") {
          current=current character
          position++
          if (position <= length(line)) current=current substr(line, position, 1)
          continue
        }
        if (character == "\"" || character == sprintf("%c", 39)) {
          quote=character
          current=current character
          continue
        }
        if (character ~ /[();|&{}]/) {
          segments[++count]=current
          current=""
          continue
        }
        current=current character
      }
      if (quote != "") return split(line, segments, /[();|&{}]+/)
      segments[++count]=current
      return count
    }
    /^[[:space:]]*#/ { next }
    {
      count=split_commands($0, segments)
      for (i=1; i<=count; i++) {
        if (invokes_bd(segments[i])) {
          print FILENAME ":" FNR ": direct Beads CLI invocation bypasses tasks-axi"
          break
        }
      }
    }
  ' "${purity_roots[@]}")
  [ -z "$findings" ] || {
    printf '%s\n' "$findings" >&2
    return 1
  }
}

# A tmux command that names no socket reaches the server of the caller's own
# pane - in a firstmate pane, the fleet's (bin/fm-lab-home.sh's header owns
# why). Reject a literal tmux kill-server (or a prefix of it) without -S or a
# non-default -L anywhere in bin/ and tests/, and kill-session/new-session
# likewise in tests/; production bin/ creates and kills sessions on the
# operator's own server by design. A literal tmux is the command word tmux, a
# path ending in /tmux, or a variable whose name contains tmux, in command
# position, including after env, wrappers such as timeout or sudo, and inside
# trap, eval, -c and $( strings. A tests/ line may opt out with a trailing
# `# fm-lint: tmux-socket-ok <reason>`. Calls through a wrapper function or
# PATH shim are not seen, so a shimmed test's create and kill calls still name
# the socket; command text assembled at run time is not seen either.
fm_lint_run_tmux_socket() {
  local findings path canonical
  local -a tmux_roots
  tmux_roots=()
  if [ "$EXPLICIT_PATHS" -eq 0 ]; then
    tmux_roots=(bin/*.sh bin/backends/*.sh tests/*.sh)
  else
    for path in "${ROOTS[@]}"; do
      [ -f "$path" ] || continue
      canonical=$(fm_lint_canonical_path "$path") || continue
      case "$canonical" in
        "$ROOT"/bin/*.sh|"$ROOT"/bin/backends/*.sh|"$ROOT"/tests/*.sh)
          tmux_roots+=("$canonical")
          ;;
      esac
    done
  fi
  [ "${#tmux_roots[@]}" -gt 0 ] || return 0
  findings=$(LC_ALL=C awk -v root="$ROOT/" '
    # Walk prefix to its end, leaving the open quote (if any) in q and its
    # position in q_open.
    function quote_state(text,    i, c) {
      q=""; q_open=0
      for (i=1; i <= length(text); i++) {
        c=substr(text, i, 1)
        if (q == "\047") { if (c == "\047") q=""; continue }
        if (c == "\\") { i++; continue }
        if (q == "\"") { if (c == "\"") q=""; continue }
        if (c == "\047" || c == "\"") { q=c; q_open=i }
      }
    }
    # Inside a quoted string only a trap, eval or -c command string, or an
    # unclosed $( or backtick inside double quotes, is code.
    function command_position(prefix,    inner, ticks) {
      quote_state(prefix)
      if (q == "") return unquoted_command_position(prefix)
      inner=substr(prefix, q_open + 1)
      if (q == "\"") {
        ticks=inner
        if (gsub(/`/, "", ticks) % 2 == 1) { sub(/^.*`/, "", inner); return unquoted_command_position(inner) }
        if (inner ~ /\$\(/) {
          sub(/^.*\$\(/, "", inner)
          if (inner !~ /\)/) return unquoted_command_position(inner)
          inner=substr(prefix, q_open + 1)
        }
      }
      return substr(prefix, 1, q_open - 1) ~ /(^|[[:space:]])(trap|eval|-[A-Za-z]*c)[[:space:]]*$/ \
        && unquoted_command_position(inner)
    }
    # Strip trailing assignments, env options and array expansions, and
    # command wrappers, then ask whether a command starts here.
    function unquoted_command_position(prefix,    changed) {
      do {
        changed=0
        sub(/[[:space:]]+$/, "", prefix)
        if (sub(/(^|[[:space:]])[A-Za-z_][A-Za-z0-9_]*=[^[:space:]]*$/, "", prefix)) changed=1
        else if (sub(/(^|[[:space:]])-u[[:space:]]+[A-Za-z_][A-Za-z0-9_]*$/, "", prefix)) changed=1
        else if (sub(/(^|[[:space:]])"?\$\{[A-Za-z_][A-Za-z0-9_]*\[[@*]\]\}"?$/, "", prefix)) changed=1
        else if (sub(/(^|[[:space:]])(env|exec|command|builtin|eval|nohup|sudo|time|nice|xargs|timeout|-[A-Za-z]+|--[A-Za-z-]*(=[^[:space:]]*)?|[0-9.]+[smhd]?)$/, "", prefix)) changed=1
      } while (changed)
      return prefix == "" || prefix ~ /([;&|({!`]|\$\()$/ || prefix ~ /(^|[[:space:]])(then|do|else|if|elif|while|until|trap)$/
    }
    function literal_tmux(word) {
      gsub(/[\\"\047{}]/, "", word)
      gsub(/\[[@*]\]/, "", word)
      return word == "tmux" || word ~ /\/tmux$/ || tolower(word) ~ /^\$[a-z0-9_]*tmux[a-z0-9_]*$/
    }
    # A comment starts at an unquoted # that opens a word.
    function strip_comment(text,    i, c, quote) {
      quote=""
      for (i=1; i <= length(text); i++) {
        c=substr(text, i, 1)
        if (quote == "\047") { if (c == "\047") quote=""; continue }
        if (c == "\\") { i++; continue }
        if (quote == "\"") { if (c == "\"") quote=""; continue }
        if (c == "\047" || c == "\"") quote=c
        else if (c == "#" && (i == 1 || substr(text, i - 1, 1) ~ /[[:space:]]/)) return substr(text, 1, i - 1)
      }
      return text
    }
    # Walk tmux global options ([-2CDhlNquUvV] flags, then one of -c -f -L -S
    # -T taking the rest of the word or the next one) to the command word;
    # addressed=1 when -S or a non-default -L names the server. Once a word is
    # neither (an expansion, a substituted value), the command is unknown and
    # unknown_tmux_kill judges the rest.
    function tmux_command_word(args, unknown,    n, w, i, opt, letter, value, q) {
      n=split(args, w, /[[:space:]]+/)
      addressed=0
      for (i=1; i <= n; i++) {
        if (w[i] == "") continue
        if (w[i] == "--") { opt=w[i + 1]; gsub(/["\047)]/, "", opt); return opt }
        # A command word may be quoted or close the quoted string it sits in.
        if (w[i] ~ /^["\047]*[a-z][a-z-]*["\047)]*$/) { gsub(/["\047)]/, "", w[i]); return w[i] }
        opt=w[i]; gsub(/["\047]/, "", opt)
        if (opt ~ /^-[2CDhlNquUvV]*$/) continue
        if (opt !~ /^-[2CDhlNquUvV]*[cfLST]/) return unknown_tmux_kill(w, i, n, unknown, 0)
        letter=opt; sub(/^-[2CDhlNquUvV]*/, "", letter); value=substr(letter, 2); letter=substr(letter, 1, 1)
        if (value ~ /\$\(/ || (value == "" && w[i + 1] ~ /\$\(/)) {
          if (letter == "S" || letter == "L") addressed=1
          return value == "" ? unknown_tmux_kill(w, i + 1, n, unknown, 1) : unknown_tmux_kill(w, i, n, unknown, 1)
        }
        if (value == "") {
          i++; value=w[i]
          # A quoted value split on its spaces runs to the word closing it.
          q=substr(value, 1, 1)
          if ((q == "\"" || q == "\047") && gsub(q, q, value) % 2 == 1)
            while (i < n && index(w[i + 1], q) == 0) i++
          if ((q == "\"" || q == "\047") && gsub(q, q, value) % 2 == 1 && i < n) i++
          gsub(/["\047]/, "", value)
        }
        if (letter == "S") addressed=1
        else if (letter == "L" && value != "default") addressed=1
      }
      return ""
    }
    # Unknown command: the first kill word (unknown is its pattern) is
    # unaddressed unless -S or a non-default -L came before it as a global
    # option - outside any substitution, before the command word, and not an
    # option value. Words past the ) closing an enclosing substitution are not
    # this call. invalue says the first word is an option value.
    function unknown_tmux_kill(w, i, n, unknown, invalue,    depth, before, word, value, options, q, quote) {
      depth=0; options=1; quote=""
      for (; i <= n; i++) {
        word=w[i]; before=depth
        depth+=gsub(/\(/, "(", word) - gsub(/\)/, ")", word)
        if (depth < 0) sub(/\).*$/, "", word)
        # A quoted option value split on its spaces runs to the word closing it.
        if (quote != "") { if (index(word, quote)) quote=""; if (depth < 0) break; continue }
        if (invalue) {
          q=substr(word, 1, 1)
          if ((q == "\"" || q == "\047") && gsub(q, q, word) % 2 == 1) quote=q
        }
        gsub(/["\047()]/, "", word)
        if (word ~ ("^(" unknown ")$")) return addressed ? "" : "unknown-kill"
        if (invalue) invalue=0
        else if (options && before == 0) {
          if (word ~ /^[a-z][a-z-]*$/) options=0
          else if (word ~ /^-[2CDhlNquUvV]*S/) addressed=1
          else if (word ~ /^-[2CDhlNquUvV]*L/) {
            value=word; sub(/^-[2CDhlNquUvV]*L/, "", value)
            if (value == "") { value=w[i + 1]; gsub(/["\047()]/, "", value) }
            if (value != "" && value != "default") addressed=1
          }
          if (word ~ /^-[2CDhlNquUvV]*[cfLST]$/) invalue=1
        }
        if (depth < 0) break
      }
      return ""
    }
    function report_unaddressed_tmux(text, line_no, file,    rest, offset, word_start, word_len, word, cut, args, pattern, unknown, lead, command) {
      pattern = (file ~ /^bin\//) ? "^kill-ser[a-z]*$" : "^(kill-ser[a-z]*|kill-ses[a-z]*|new|new-s[a-z]*)$"
      unknown = (file ~ /^bin\//) ? "kill-ser[a-z]*" : "kill-ser[a-z]*|kill-ses[a-z]*|new-s[a-z]*"
      rest=text; offset=0
      while (match(rest, /[^[:space:];|&()`]+/)) {
        word_start=RSTART; word_len=RLENGTH
        word=substr(rest, word_start, word_len)
        # A word opening a string it does not close starts that string.
        cut=offset + word_start - 1
        lead=substr(word, 1, 1)
        if ((lead == "\047" || lead == "\"") && gsub(lead, lead, word) % 2 == 1) cut++
        if (literal_tmux(word) && command_position(substr(text, 1, cut))) {
          args=substr(rest, word_start + word_len)
          sub(/[;|&`].*$/, "", args)
          # A tmux() stub definition or a tmux) case arm is not an invocation.
          if (args !~ /^[[:space:]]*[()]/) {
            # After an unknown word a bare `new` is too often a plain argument.
            command=tmux_command_word(args, unknown)
            if (command == "unknown-kill" || (command ~ pattern && !addressed)) {
              print file ":" line_no ": tmux command without -S or -L can reach the operator'\''s tmux server"
              return
            }
          }
        }
        offset += word_start + word_len - 1
        rest=substr(rest, word_start + word_len)
      }
    }
    FNR == 1 { pending=""; first_line=0; file=FILENAME; if (index(file, root) == 1) file=substr(file, length(root) + 1) }
    {
      line=$0
      if (pending == "") {
        if (line ~ /^[[:space:]]*#/) next
        first_line=FNR
      }
      if (line ~ /\\$/) { pending = pending substr(line, 1, length(line) - 1) " "; next }
      line = pending line
      pending=""
      if (tolower(line) !~ /tmux/) next
      code=strip_comment(line)
      # A test line may opt out in its trailing comment, naming why, for a
      # deliberate unaddressed call.
      if (file ~ /^tests\// && substr(line, length(code) + 1) ~ /^#[[:space:]]*fm-lint:[[:space:]]*tmux-socket-ok[[:space:]]+[^[:space:]]/) next
      report_unaddressed_tmux(code, first_line, file)
    }
  ' "${tmux_roots[@]}") || {
    printf 'fm-lint.sh: the tmux socket check could not run\n' >&2
    return 1
  }
  [ -z "$findings" ] || {
    printf '%s\n' "$findings" >&2
    return 1
  }
}

# Reject broad pattern-based process kills (`killall` and `pkill -f`) in
# command position across bin/, bin/backends/, and tests/. Command-position
# matching ignores quoted regexes, test data, and comments. `pkill -P <pid>`
# remains allowed because it targets only children of a specific PID. A tests/
# line may opt out with `# fm-lint: pkill-ok <reason>`; bin/ may not opt out.
# Three legacy test files retain exact shrink-only budgets so no new `pkill -f`
# can enter the tree.
fm_lint_run_process_kill_hygiene() {
  local findings path canonical
  local -a kill_roots
  kill_roots=()
  if [ "$EXPLICIT_PATHS" -eq 0 ]; then
    for path in bin/*.sh bin/backends/*.sh tests/*.sh; do
      [ -f "$path" ] || continue
      kill_roots+=("$path")
    done
  else
    for path in "${ROOTS[@]}"; do
      [ -f "$path" ] || continue
      canonical=$(fm_lint_canonical_path "$path") || continue
      case "$canonical" in
        "$ROOT"/bin/*.sh|"$ROOT"/bin/backends/*.sh|"$ROOT"/tests/*.sh)
          kill_roots+=("$canonical")
          ;;
      esac
    done
  fi
  [ "${#kill_roots[@]}" -gt 0 ] || return 0
  findings=$(LC_ALL=C awk -v root="$ROOT/" '
    BEGIN {
      legacy_budget["tests/fm-goal-digest.test.sh"] = 1
      legacy_budget["tests/fm-relay-guard.test.sh"] = 7
      legacy_budget["tests/fm-wake-queue.test.sh"] = 1
    }
    function quote_state(text,    i, c) {
      q=""; q_open=0
      for (i=1; i <= length(text); i++) {
        c=substr(text, i, 1)
        if (q == "\047") { if (c == "\047") q=""; continue }
        if (c == "\\") { i++; continue }
        if (q == "\"") { if (c == "\"") q=""; continue }
        if (c == "\047" || c == "\"") { q=c; q_open=i }
      }
    }
    function unquoted_command_position(prefix,    changed) {
      do {
        changed=0
        sub(/[[:space:]]+$/, "", prefix)
        if (sub(/(^|[[:space:]])[A-Za-z_][A-Za-z0-9_]*=[^[:space:]]*$/, "", prefix)) changed=1
        else if (sub(/(^|[[:space:]])-u[[:space:]]+[A-Za-z_][A-Za-z0-9_]*$/, "", prefix)) changed=1
        else if (sub(/(^|[[:space:]])"?\$\{[A-Za-z_][A-Za-z0-9_]*\[[@*]\]\}"?$/, "", prefix)) changed=1
        else if (sub(/(^|[[:space:]])(env|exec|command|builtin|eval|nohup|sudo|time|nice|xargs|timeout|-[A-Za-z]+|--[A-Za-z-]*(=[^[:space:]]*)?|[0-9.]+[smhd]?)$/, "", prefix)) changed=1
      } while (changed)
      return prefix == "" || prefix ~ /([;&|({!`]|\$\()$/ || prefix ~ /(^|[[:space:]])(then|do|else|if|elif|while|until|trap)$/
    }
    function command_position(prefix,    inner, ticks) {
      quote_state(prefix)
      if (q == "") return unquoted_command_position(prefix)
      inner=substr(prefix, q_open + 1)
      if (q == "\"") {
        ticks=inner
        if (gsub(/`/, "", ticks) % 2 == 1) { sub(/^.*`/, "", inner); return unquoted_command_position(inner) }
        if (inner ~ /\$\(/) {
          sub(/^.*\$\(/, "", inner)
          if (inner !~ /\)/) return unquoted_command_position(inner)
          inner=substr(prefix, q_open + 1)
        }
      }
      return substr(prefix, 1, q_open - 1) ~ /(^|[[:space:]])(trap|eval|-[A-Za-z]*c)[[:space:]]*$/ \
        && unquoted_command_position(inner)
    }
    function strip_comment(text,    i, c, quote) {
      quote=""
      for (i=1; i <= length(text); i++) {
        c=substr(text, i, 1)
        if (quote == "\047") { if (c == "\047") quote=""; continue }
        if (c == "\\") { i++; continue }
        if (quote == "\"") { if (c == "\"") quote=""; continue }
        if (c == "\047" || c == "\"") quote=c
        else if (c == "#" && (i == 1 || substr(text, i - 1, 1) ~ /[[:space:]]/)) return substr(text, 1, i - 1)
      }
      return text
    }
    function detect_heredoc_start(code,    i, c, quote, arith, rest, st, delim, after) {
      quote=""; arith=0
      for (i=1; i <= length(code); i++) {
        c=substr(code, i, 1)
        if (quote == "\047") { if (c == "\047") quote=""; continue }
        if (c == "\\") { i++; continue }
        if (quote == "\"") {
          if (substr(code, i, 3) == "$((") { arith++; i += 2; continue }
          if (arith > 0 && substr(code, i, 2) == "))") { arith--; i++; continue }
          if (c == "\"") quote=""
          continue
        }
        if (c == "\047" || c == "\"") { quote=c; continue }
        if (substr(code, i, 3) == "$((") { arith++; i += 2; continue }
        if (substr(code, i, 2) == "((") { arith++; i++; continue }
        if (arith > 0 && substr(code, i, 2) == "))") { arith--; i++; continue }
        if (arith > 0) continue
        if (substr(code, i, 3) == "<<<") { i += 2; continue }
        if (substr(code, i, 2) == "<<") {
          rest=substr(code, i + 2)
          st=0
          if (substr(rest, 1, 1) == "-") { st=1; rest=substr(rest, 2) }
          sub(/^[[:space:]]+/, "", rest)
          delim=""; after=""
          if (match(rest, /^\047[A-Za-z_][A-Za-z0-9_.-]*\047/)) { delim=substr(rest, 2, RLENGTH - 2); after=substr(rest, RLENGTH + 1, 1) }
          else if (match(rest, /^"[A-Za-z_][A-Za-z0-9_.-]*"/)) { delim=substr(rest, 2, RLENGTH - 2); after=substr(rest, RLENGTH + 1, 1) }
          else if (match(rest, /^\\[A-Za-z_][A-Za-z0-9_.-]*/)) { delim=substr(rest, 2, RLENGTH - 1); after=substr(rest, RLENGTH + 1, 1) }
          else if (match(rest, /^[A-Za-z_][A-Za-z0-9_.-]*/)) { delim=substr(rest, 1, RLENGTH); after=substr(rest, RLENGTH + 1, 1) }
          if (delim != "" && (after == "" || after ~ /[[:space:];|&><#]/)) {
            hd_delim=delim
            hd_strip_tabs=st
            return 1
          }
        }
      }
      return 0
    }
    function pkill_uses_f(args,    n, w, i, tok) {
      n=split(args, w, /[[:space:]]+/)
      for (i=1; i <= n; i++) {
        tok=w[i]
        if (tok == "") continue
        gsub(/["\047]/, "", tok)
        if (tok == "--") return 0
        if (tok ~ /^--full(=|$)/) return 1
        if (tok ~ /^--(signal|parent|pgroup|group|session|terminal|euid|uid|pidfile|ns|nslist|older|newer)$/) { i++; continue }
        if (tok ~ /^--/) continue
        if (tok !~ /^-/) continue
        # Short options that consume the next token as their argument.
        if (tok ~ /^-(P|g|G|s|t|u|U|F|c|signal)$/) { i++; continue }
        if (tok ~ /^-[A-Za-z0-9]*f[A-Za-z0-9]*$/ && tok !~ /^-(F|g|G|s|t|u|U|P)/) return 1
      }
      return 0
    }
    function check_line(text, line_no, file, pkill_ok,    rest, offset, ws, wl, word, clean, cut, lead, args) {
      rest=text; offset=0
      while (match(rest, /[^[:space:];|&()`]+/)) {
        ws=RSTART; wl=RLENGTH
        word=substr(rest, ws, wl)
        cut=offset + ws - 1
        lead=substr(word, 1, 1)
        if ((lead == "\047" || lead == "\"") && gsub(lead, lead, word) % 2 == 1) cut++
        clean=word
        gsub(/[\\"\047{}]/, "", clean)
        if ((clean == "killall" || clean ~ /\/killall$/ || clean == "pkill" || clean ~ /\/pkill$/) \
            && command_position(substr(text, 1, cut))) {
          args=substr(rest, ws + wl)
          sub(/[;|&`].*$/, "", args)
          if (args !~ /^[[:space:]]*[()]/) {
            if (clean == "killall" || clean ~ /\/killall$/) {
              print file ":" line_no ": killall is forbidden; target an explicit verified PID or process group instead"
            } else if (!pkill_ok && pkill_uses_f(args)) {
              seen_pkill[file]++
              if (seen_pkill[file] > (legacy_budget[file] + 0)) {
                print file ":" line_no ": pkill -f is forbidden; target an explicit verified PID or process group instead"
              }
            }
          }
        }
        offset += ws + wl - 1
        rest=substr(rest, ws + wl)
      }
    }
    FNR == 1 {
      pending=""; first_line=0; hd_delim=""; hd_strip_tabs=0
      file=FILENAME; if (index(file, root) == 1) file=substr(file, length(root) + 1)
    }
    {
      line=$0
      if (hd_delim != "") {
        check_hd=line
        if (hd_strip_tabs) sub(/^\t+/, "", check_hd)
        if (check_hd == hd_delim) { hd_delim=""; hd_strip_tabs=0 }
        next
      }
      if (pending == "") {
        if (line ~ /^[[:space:]]*#/) next
        first_line=FNR
      }
      if (line ~ /\\$/) { pending = pending substr(line, 1, length(line) - 1) " "; next }
      line = pending line
      pending=""
      has_hd = (index(line, "<<") > 0)
      has_kill = (tolower(line) ~ /(pkill|killall)/)
      if (!has_hd && !has_kill) next
      code=strip_comment(line)
      if (has_hd) detect_heredoc_start(code)
      if (!has_kill || tolower(code) !~ /(pkill|killall)/) next
      pkill_ok = (file ~ /^tests\// && substr(line, length(code) + 1) ~ /^#[[:space:]]*fm-lint:[[:space:]]*pkill-ok[[:space:]]+[^[:space:]]/)
      check_line(code, first_line, file, pkill_ok)
    }
  ' "${kill_roots[@]}") || {
    printf 'fm-lint.sh: the process-kill hygiene check could not run\n' >&2
    return 1
  }
  [ -z "$findings" ] || {
    printf '%s\n' "$findings" >&2
    return 1
  }
}

# Enforce .agents/skills/firstmate-coding-guidelines/SKILL.md: never configure
# commands.test in .no-mistakes.yaml. Top-level test: (instructions/evidence)
# remains valid; only a test key nested under commands: is rejected.
fm_lint_run_no_mistakes_config() {
  local findings cfg="$ROOT/.no-mistakes.yaml"
  [ "$EXPLICIT_PATHS" -eq 0 ] || return 0
  [ -f "$cfg" ] || return 0
  findings=$(LC_ALL=C awk '
    function strip_yaml_comment(s,    i, c, q) {
      q=""
      for (i=1; i <= length(s); i++) {
        c=substr(s, i, 1)
        if (q == "\047") { if (c == "\047") q=""; continue }
        if (q == "\"") { if (c == "\\") { i++; continue }; if (c == "\"") q=""; continue }
        if (c == "\047" || c == "\"") { q=c; continue }
        if (c == "#" && (i == 1 || substr(s, i - 1, 1) ~ /[[:space:]]/)) return substr(s, 1, i - 1)
      }
      return s
    }
    BEGIN { in_commands=0; in_flow=0; block_indent=-1 }
    {
      raw=$0
      sub(/\r$/, "", raw)
      if (raw ~ /^[[:space:]]*(#.*)?$/) next
      match(raw, /^[ ]*/)
      indent=RLENGTH
      trimmed=substr(raw, indent + 1)
      if (in_flow) {
        clean=strip_yaml_comment(trimmed)
        if (clean ~ /(^|[{,])[[:space:]]*["\047]?test["\047]?[[:space:]]*:/) {
          print ".no-mistakes.yaml:" FNR ": commands.test is forbidden; keep deterministic test walks out of .no-mistakes.yaml"
        }
        if (index(clean, "}") > 0) in_flow=0
        next
      }
      if (indent == 0) {
        in_commands=0
        block_indent=-1
        if (trimmed ~ /^["\047]?commands["\047]?[[:space:]]*:/) {
          rest=strip_yaml_comment(trimmed)
          sub(/^["\047]?commands["\047]?[[:space:]]*:[[:space:]]*/, "", rest)
          if (rest ~ /^\{/) {
            if (rest ~ /[{,][[:space:]]*["\047]?test["\047]?[[:space:]]*:/) {
              print ".no-mistakes.yaml:" FNR ": commands.test is forbidden; keep deterministic test walks out of .no-mistakes.yaml"
            }
            if (index(rest, "}") == 0) in_flow=1
          } else {
            in_commands=1
          }
        }
        next
      }
      if (!in_commands) next
      if (block_indent >= 0) {
        if (indent > block_indent) next
        block_indent=-1
      }
      clean=strip_yaml_comment(trimmed)
      if (clean ~ /^["\047]?test["\047]?[[:space:]]*:/) {
        print ".no-mistakes.yaml:" FNR ": commands.test is forbidden; keep deterministic test walks out of .no-mistakes.yaml"
      }
      if (clean ~ /:[[:space:]]*[|>][0-9+-]*[[:space:]]*$/) {
        block_indent=indent
      }
    }
  ' "$cfg") || {
    printf 'fm-lint.sh: the .no-mistakes.yaml config check could not run\n' >&2
    return 1
  }
  [ -z "$findings" ] || {
    printf '%s\n' "$findings" >&2
    return 1
  }
}

# Enforce bin/*-lib.sh layering boundaries:
#   1. Libraries must not run top-level mkdir on source (keep sourcing
#      side-effect-free for read-only callers).
#   2. New libraries must not source non-library bin/*.sh scripts (an exact
#      narrow allowlist holds pre-existing legacy edges only).
fm_lint_run_lib_layering() {
  local findings path canonical
  local -a lib_roots
  lib_roots=()
  if [ "$EXPLICIT_PATHS" -eq 0 ]; then
    for path in bin/*-lib.sh; do
      [ -f "$path" ] || continue
      lib_roots+=("$path")
    done
  else
    for path in "${ROOTS[@]}"; do
      [ -f "$path" ] || continue
      canonical=$(fm_lint_canonical_path "$path") || continue
      case "$canonical" in
        "$ROOT"/bin/*-lib.sh)
          lib_roots+=("$canonical")
          ;;
      esac
    done
  fi
  [ "${#lib_roots[@]}" -gt 0 ] || return 0
  findings=$(LC_ALL=C awk -v root="$ROOT/" '
    BEGIN {
      # Legacy CLI callers (bin/fm-watch-arm.sh, tests/fm-watch-arm.test.sh)
      # rely on fm-wake-lib.sh creating $STATE when FM_WAKE_LIB_LAZY_STATE!=1.
      # Cap fm-wake-lib.sh at its 1 legacy top-level mkdir; all other libs get 0.
      legacy_top_mkdir["fm-wake-lib.sh"] = 1
      allow_edge["fm-marker-lib.sh:fm-operational-input.sh"] = 1
      allow_edge["fm-merge-authority-lib.sh:fm-afk-contract.sh"] = 1
      allow_edge["fm-pending-reply-lib.sh:fm-backend.sh"] = 1
      allow_edge["fm-push-transition-lib.sh:fm-backend.sh"] = 1
      allow_edge["fm-secondmate-liveness-lib.sh:fm-backend.sh"] = 1
      allow_edge["fm-secondmate-restart-lib.sh:fm-backend.sh"] = 1
      allow_edge["fm-task-inbox-lib.sh:fm-backend.sh"] = 1
      allow_edge["fm-session-lock-lib.sh:backends/orca.sh"] = 1
    }
    function strip_comment(text,    i, c, quote) {
      quote=""
      for (i=1; i <= length(text); i++) {
        c=substr(text, i, 1)
        if (quote == "\047") { if (c == "\047") quote=""; continue }
        if (c == "\\") { i++; continue }
        if (quote == "\"") { if (c == "\"") quote=""; continue }
        if (c == "\047" || c == "\"") quote=c
        else if (c == "#" && (i == 1 || substr(text, i - 1, 1) ~ /[[:space:]]/)) return substr(text, 1, i - 1)
      }
      return text
    }
    function detect_heredoc_start(code,    i, c, quote, arith, rest, st, delim, after) {
      quote=""; arith=0
      for (i=1; i <= length(code); i++) {
        c=substr(code, i, 1)
        if (quote == "\047") { if (c == "\047") quote=""; continue }
        if (c == "\\") { i++; continue }
        if (quote == "\"") {
          if (substr(code, i, 3) == "$((") { arith++; i += 2; continue }
          if (arith > 0 && substr(code, i, 2) == "))") { arith--; i++; continue }
          if (c == "\"") quote=""
          continue
        }
        if (c == "\047" || c == "\"") { quote=c; continue }
        if (substr(code, i, 3) == "$((") { arith++; i += 2; continue }
        if (substr(code, i, 2) == "((") { arith++; i++; continue }
        if (arith > 0 && substr(code, i, 2) == "))") { arith--; i++; continue }
        if (arith > 0) continue
        if (substr(code, i, 3) == "<<<") { i += 2; continue }
        if (substr(code, i, 2) == "<<") {
          rest=substr(code, i + 2)
          st=0
          if (substr(rest, 1, 1) == "-") { st=1; rest=substr(rest, 2) }
          sub(/^[[:space:]]+/, "", rest)
          delim=""; after=""
          if (match(rest, /^\047[A-Za-z_][A-Za-z0-9_.-]*\047/)) { delim=substr(rest, 2, RLENGTH - 2); after=substr(rest, RLENGTH + 1, 1) }
          else if (match(rest, /^"[A-Za-z_][A-Za-z0-9_.-]*"/)) { delim=substr(rest, 2, RLENGTH - 2); after=substr(rest, RLENGTH + 1, 1) }
          else if (match(rest, /^\\[A-Za-z_][A-Za-z0-9_.-]*/)) { delim=substr(rest, 2, RLENGTH - 1); after=substr(rest, RLENGTH + 1, 1) }
          else if (match(rest, /^[A-Za-z_][A-Za-z0-9_.-]*/)) { delim=substr(rest, 1, RLENGTH); after=substr(rest, RLENGTH + 1, 1) }
          if (delim != "" && (after == "" || after ~ /[[:space:];|&><#]/)) { hd_delim=delim; hd_strip_tabs=st; return 1 }
        }
      }
      return 0
    }
    # Split a shell line into command segments while preserving $(...) and ${...}
    # inside words (including nested quotes inside $(...)), and also emit inner
    # command-substitution bodies so top-level `x="$(mkdir -p ...)"` is seen.
    function split_segments(line, segs,    i, c, quote, cur, count, sub_depth, brace_depth, inner_start, inner_text, inner_segs, inner_n, k) {
      delete segs
      count=0; cur=""; quote=""; sub_depth=0; brace_depth=0; inner_start=0
      for (i=1; i <= length(line); i++) {
        c=substr(line, i, 1)
        if (sub_depth > 0) {
          cur=cur c
          if (c == "\\") { i++; if (i <= length(line)) cur=cur substr(line, i, 1); continue }
          if (substr(line, i, 2) == "$(") { sub_depth++; cur=cur "("; i++; continue }
          if (c == "(") { sub_depth++; continue }
          if (c == ")") {
            sub_depth--
            if (sub_depth == 0 && inner_start > 0) {
              inner_text=substr(line, inner_start, i - inner_start)
              inner_n=split_segments(inner_text, inner_segs)
              for (k=1; k <= inner_n; k++) if (inner_segs[k] != "") segs[++count]=inner_segs[k]
              inner_start=0
            }
          }
          continue
        }
        if (brace_depth > 0) {
          cur=cur c
          if (c == "\\") { i++; if (i <= length(line)) cur=cur substr(line, i, 1); continue }
          if (substr(line, i, 2) == "${") { brace_depth++; cur=cur "{"; i++; continue }
          if (c == "}") brace_depth--
          continue
        }
        if (quote != "") {
          cur=cur c
          if (quote == "\"" && substr(line, i, 2) == "$(") {
            sub_depth=1; cur=cur "("; i++; inner_start=i + 1; continue
          }
          if (quote == "\"" && substr(line, i, 2) == "${") {
            brace_depth=1; cur=cur "{"; i++; continue
          }
          if (c == quote) quote=""
          else if (quote == "\"" && c == "\\") {
            i++; if (i <= length(line)) cur=cur substr(line, i, 1)
          }
          continue
        }
        if (c == "\\") { cur=cur c; i++; if (i <= length(line)) cur=cur substr(line, i, 1); continue }
        if (substr(line, i, 2) == "$(") { sub_depth=1; cur=cur "$("; i++; inner_start=i + 1; continue }
        if (substr(line, i, 2) == "${") { brace_depth=1; cur=cur "${"; i++; continue }
        if (c == "\"" || c == "\047") { quote=c; cur=cur c; continue }
        if (c ~ /[();|&{}]/) { segs[++count]=cur; cur=""; continue }
        cur=cur c
      }
      segs[++count]=cur
      return count
    }
    function trim_cmd_prefix(seg,    prev) {
      sub(/^[[:space:]]+/, "", seg)
      while (1) {
        prev=seg
        sub(/^(if|then|elif|else|while|until|do)[[:space:]]+/, "", seg)
        sub(/^![[:space:]]+/, "", seg)
        if (seg ~ /^(command|builtin|exec)[[:space:]]+/) {
          sub(/^(command|builtin|exec)[[:space:]]+/, "", seg)
          while (1) {
            if (seg ~ /^--[[:space:]]+/) { sub(/^--[[:space:]]+/, "", seg); break }
            if (seg ~ /^-a[[:space:]]+[^[:space:]]+[[:space:]]+/) { sub(/^-a[[:space:]]+[^[:space:]]+[[:space:]]+/, "", seg); continue }
            if (seg ~ /^-[pvVcl]+[[:space:]]+/) { sub(/^-[pvVcl]+[[:space:]]+/, "", seg); continue }
            break
          }
          continue
        }
        if (seg ~ /^env[[:space:]]+/) {
          sub(/^env[[:space:]]+/, "", seg)
          while (1) {
            if (seg ~ /^--[[:space:]]+/) { sub(/^--[[:space:]]+/, "", seg); break }
            if (seg ~ /^(-u|--unset|-C|--chdir|-S|--split-string|--argv0)[[:space:]]+[^[:space:]]+[[:space:]]+/) {
              sub(/^(-u|--unset|-C|--chdir|-S|--split-string|--argv0)[[:space:]]+[^[:space:]]+[[:space:]]+/, "", seg); continue
            }
            if (seg ~ /^--(unset|chdir|split-string|argv0)=[^[:space:]]+[[:space:]]+/) {
              sub(/^--(unset|chdir|split-string|argv0)=[^[:space:]]+[[:space:]]+/, "", seg); continue
            }
            if (seg ~ /^(-i|--ignore-environment|-0|--null|-v|--debug)[[:space:]]+/) {
              sub(/^(-i|--ignore-environment|-0|--null|-v|--debug)[[:space:]]+/, "", seg); continue
            }
            if (seg ~ /^[A-Za-z_][A-Za-z0-9_]*=[^[:space:]]*[[:space:]]+/) {
              sub(/^[A-Za-z_][A-Za-z0-9_]*=[^[:space:]]*[[:space:]]+/, "", seg); continue
            }
            break
          }
          continue
        }
        sub(/^[A-Za-z_][A-Za-z0-9_]*=[^[:space:]]*[[:space:]]+/, "", seg)
        if (seg == prev) break
      }
      return seg
    }
    function first_token(seg,    i, c, q, tok) {
      tok=""; q=""
      for (i=1; i <= length(seg); i++) {
        c=substr(seg, i, 1)
        if (q == "") {
          if (c ~ /[[:space:]]/) break
          if (c == "\"" || c == "\047") { q=c; continue }
          if (c == "\\") { i++; if (i <= length(seg)) tok=tok substr(seg, i, 1); continue }
          tok=tok c
        } else {
          if (c == q) { q=""; continue }
          if (q == "\"" && c == "\\") { i++; if (i <= length(seg)) tok=tok substr(seg, i, 1); continue }
          tok=tok c
        }
      }
      return tok
    }
    function read_shell_arg(rest,    i, c, q, arg, sub_d, br_d) {
      sub(/^[[:space:]]+/, "", rest)
      arg=""; q=""; sub_d=0; br_d=0
      for (i=1; i <= length(rest); i++) {
        c=substr(rest, i, 1)
        if (sub_d > 0) {
          arg=arg c
          if (c == "\\") { i++; if (i <= length(rest)) arg=arg substr(rest, i, 1); continue }
          if (c == "(") sub_d++
          else if (c == ")") sub_d--
          continue
        }
        if (br_d > 0) {
          arg=arg c
          if (c == "\\") { i++; if (i <= length(rest)) arg=arg substr(rest, i, 1); continue }
          if (c == "{") br_d++
          else if (c == "}") br_d--
          continue
        }
        if (q == "") {
          if (c ~ /[[:space:]]/) break
          if (substr(rest, i, 2) == "$(") { sub_d=1; arg=arg "$("; i++; continue }
          if (substr(rest, i, 2) == "${") { br_d=1; arg=arg "${"; i++; continue }
          if (c == "\"" || c == "\047") { q=c; continue }
          if (c == "\\") { i++; if (i <= length(rest)) arg=arg substr(rest, i, 1); continue }
          arg=arg c
        } else {
          if (q == "\"" && substr(rest, i, 2) == "$(") { sub_d=1; arg=arg "$("; i++; continue }
          if (q == "\"" && substr(rest, i, 2) == "${") { br_d=1; arg=arg "${"; i++; continue }
          if (c == q) { q=""; continue }
          if (q == "\"" && c == "\\") { i++; if (i <= length(rest)) arg=arg substr(rest, i, 1); continue }
          arg=arg c
        }
      }
      _next_rest = substr(rest, i)
      return arg
    }
    function extract_target_key(rest,    arg, key) {
      arg=read_shell_arg(rest)
      if (arg == "--") arg=read_shell_arg(_next_rest)
      if (arg !~ /\.sh$/) return ""
      if (arg ~ /-lib\.sh$/) return ""
      if (match(arg, /backends\/[A-Za-z0-9._-]+\.sh$/)) {
        return substr(arg, RSTART, RLENGTH)
      }
      key=arg
      sub(/^.*\//, "", key)
      return key
    }
    function check_segments(code_chunk, allow_mkdir_check, line_no,    n, segs, i, seg, cmd, rest, target_key) {
      n=split_segments(code_chunk, segs)
      for (i=1; i <= n; i++) {
        seg=trim_cmd_prefix(segs[i])
        if (seg == "") continue
        cmd=first_token(seg)
        if (allow_mkdir_check && (cmd == "mkdir" || cmd ~ /\/mkdir$/)) {
          seen_top_mkdir[base]++
          if (seen_top_mkdir[base] > (legacy_top_mkdir[base] + 0)) {
            print file ":" line_no ": bin/*-lib.sh must not run top-level mkdir on source; create directories lazily in write functions"
          }
        }
        if (cmd == "." || cmd == "source") {
          rest=seg
          sub(/^(\.|source)/, "", rest)
          if (rest ~ /^[[:space:]]+/) {
            target_key=extract_target_key(rest)
            if (target_key != "" && !((base ":" target_key) in allow_edge)) {
              print file ":" line_no ": bin/*-lib.sh must not source non-library script " target_key
            }
          }
        }
      }
    }
    FNR == 1 {
      pending=""; first_line=0; in_func=0; func_indent=0; hd_delim=""; hd_strip_tabs=0
      file=FILENAME; if (index(file, root) == 1) file=substr(file, length(root) + 1)
      base=file; sub(/^.*\//, "", base)
    }
    {
      line=$0
      if (hd_delim != "") {
        check_hd=line
        if (hd_strip_tabs) sub(/^\t+/, "", check_hd)
        if (check_hd == hd_delim) { hd_delim=""; hd_strip_tabs=0 }
        next
      }
      if (pending == "") {
        if (line ~ /^[[:space:]]*#/) next
        first_line=FNR
      }
      if (line ~ /\\$/) { pending = pending substr(line, 1, length(line) - 1) " "; next }
      line = pending line
      pending=""
      has_hd = (index(line, "<<") > 0)
      if (!in_func && (line ~ /^[[:space:]]*[A-Za-z_][A-Za-z0-9_]*[[:space:]]*\(\)[[:space:]]*\{/ || line ~ /^[[:space:]]*function[[:space:]]+[A-Za-z_][A-Za-z0-9_]*([[:space:]]*\(\))?[[:space:]]*\{/)) {
        match(line, /^[[:space:]]*/)
        func_indent=RLENGTH
        code=strip_comment(line)
        if (has_hd) detect_heredoc_start(code)
        # Split off anything after a single-line function closing brace so
        # `foo() { :; }; mkdir -p "$STATE"` checks the trailing top-level code.
        if (match(code, /\}[[:space:]]*([;&|]|$)/)) {
          body_part=substr(code, 1, RSTART)
          tail_part=substr(code, RSTART + 1)
          check_segments(body_part, 0, first_line)
          if (tail_part !~ /^[[:space:]]*$/) check_segments(tail_part, 1, first_line)
        } else {
          in_func=1
          check_segments(code, 0, first_line)
        }
        next
      }
      if (in_func && line ~ /^[[:space:]]*\}([[:space:]]*(#.*)?|[[:space:]]*[;&|].*)$/) {
        match(line, /^[[:space:]]*/)
        if (RLENGTH == func_indent) {
          in_func=0
          code=strip_comment(line)
          if (has_hd) detect_heredoc_start(code)
          tail_part=code
          sub(/^[[:space:]]*\}/, "", tail_part)
          if (tail_part !~ /^[[:space:]]*$/) check_segments(tail_part, 1, first_line)
          next
        }
      }
      has_src = (line ~ /(^|[[:space:];&|{(])(\.|source)[[:space:]]/)
      has_mkdir = (!in_func && index(line, "mkdir") > 0)
      if (!has_hd && !has_src && !has_mkdir) next
      code=strip_comment(line)
      if (has_hd) detect_heredoc_start(code)
      if (!has_src && !has_mkdir) next
      check_segments(code, !in_func, first_line)
    }
  ' "${lib_roots[@]}") || {
    printf 'fm-lint.sh: the library layering check could not run\n' >&2
    return 1
  }
  [ -z "$findings" ] || {
    printf '%s\n' "$findings" >&2
    return 1
  }
}

# Enforce the Darwin bash 5.1-5.3.15 here-document/here-string gate
# (bin/fm-bash-compat-lib.sh) for new bin/*.sh scripts using << or <<<, and
# ensure bin/fm-bash-compat-lib.sh itself never contains a here-document or
# here-string. Legacy scripts without transitive compat sourcing hold an exact
# allowlist so the debt cannot grow.
fm_lint_run_heredoc_compat() {
  local findings path canonical targets_list=""
  local -a all_bin_scripts target_scripts
  all_bin_scripts=()
  target_scripts=()
  for path in bin/*.sh; do
    [ -f "$path" ] || continue
    all_bin_scripts+=("$path")
  done
  [ "${#all_bin_scripts[@]}" -gt 0 ] || return 0
  if [ "$EXPLICIT_PATHS" -eq 0 ]; then
    target_scripts=("${all_bin_scripts[@]}")
  else
    for path in "${ROOTS[@]}"; do
      [ -f "$path" ] || continue
      canonical=$(fm_lint_canonical_path "$path") || continue
      case "$canonical" in
        "$ROOT"/bin/*.sh)
          target_scripts+=("${canonical#"$ROOT"/}")
          ;;
      esac
    done
    [ "${#target_scripts[@]}" -gt 0 ] || return 0
  fi
  for path in "${target_scripts[@]}"; do
    targets_list="${targets_list}${path}"$'\n'
  done
  findings=$(FM_LINT_HEREDOC_TARGETS="$targets_list" LC_ALL=C awk -v root="$ROOT/" '
    BEGIN {
      n_t = split(ENVIRON["FM_LINT_HEREDOC_TARGETS"], t_arr, "\n")
      for (i = 1; i <= n_t; i++) if (t_arr[i] != "") want[t_arr[i]] = 1
      legacy["fm-afk-preallow.sh"] = 1
      legacy["fm-agent-kit-pin.sh"] = 1
      legacy["fm-backend.sh"] = 1
      legacy["fm-board.sh"] = 1
      legacy["fm-ci-select.sh"] = 1
      legacy["fm-goal-digest.sh"] = 1
      legacy["fm-hc-ci-cleanup.sh"] = 1
      legacy["fm-herdr-ci-cleanup.sh"] = 1
      legacy["fm-host-cleanup.sh"] = 1
      legacy["fm-live-lab.sh"] = 1
      legacy["fm-memory-guard.sh"] = 1
      legacy["fm-merge-gate-preconditions.sh"] = 1
      legacy["fm-merge-gate.sh"] = 1
      legacy["fm-orca-cli-cache.sh"] = 1
      legacy["fm-pr-resync.sh"] = 1
      legacy["fm-ready-pr-discovery.sh"] = 1
      legacy["fm-reset-audit.sh"] = 1
      legacy["fm-t3code-codex-env.sh"] = 1
      legacy["fm-test-isolation-proof.sh"] = 1
      legacy["fm-test-queue-remote.sh"] = 1
      legacy["fm-test-queue.sh"] = 1
      legacy["fm-test-tap-verify.sh"] = 1
      legacy["fm-unblock.sh"] = 1
    }
    function strip_comment(text,    i, c, quote) {
      quote=""
      for (i=1; i <= length(text); i++) {
        c=substr(text, i, 1)
        if (quote == "\047") { if (c == "\047") quote=""; continue }
        if (c == "\\") { i++; continue }
        if (quote == "\"") { if (c == "\"") quote=""; continue }
        if (c == "\047" || c == "\"") quote=c
        else if (c == "#" && (i == 1 || substr(text, i - 1, 1) ~ /[[:space:]]/)) return substr(text, 1, i - 1)
      }
      return text
    }
    function add_edge(src, dst) {
      if (dst == "" || dst == src) return
      if (!((src SUBSEP dst) in edge_seen)) {
        edge_seen[src, dst] = 1
        edge_count[src]++
        edges[src, edge_count[src]] = dst
      }
    }
    FNR == 1 {
      hd_delim=""; hd_strip_tabs=0
      file=FILENAME; if (index(file, root) == 1) file=substr(file, length(root) + 1)
      base=file; sub(/^.*\//, "", base)
      seen_files[++file_total] = file
      file_base[file] = base
    }
    {
      line=$0
      if (hd_delim != "") {
        check_hd=line
        if (hd_strip_tabs) sub(/^\t+/, "", check_hd)
        if (check_hd == hd_delim) { hd_delim=""; hd_strip_tabs=0 }
        next
      }
      if (line ~ /^[[:space:]]*#[[:space:]]*shellcheck[[:space:]]+source=/) {
        target=line
        sub(/^[[:space:]]*#[[:space:]]*shellcheck[[:space:]]+source=/, "", target)
        sub(/[[:space:]].*$/, "", target)
        if (target != "/dev/null" && target ~ /\.sh$/) {
          sub(/^.*\//, "", target)
          add_edge(base, target)
        }
        next
      }
      if (line ~ /^[[:space:]]*#/) next
      has_hd = (index(line, "<<") > 0)
      has_src = (index(line, ".sh") > 0 && line ~ /(^|[;&|{(]|[[:space:]](then|do|else|elif))[[:space:]]*(source|\.)[[:space:]]/)
      if (!has_hd && !has_src) next
      code=strip_comment(line)
      # Record source / . dependencies naming another fm-*.sh in bin/.
      if (has_src && code ~ /(^|[;&|{(]|[[:space:]](then|do|else|elif))[[:space:]]*(source|\.)[[:space:]]+.*fm-[A-Za-z0-9._-]+\.sh/) {
        rest=code
        while (match(rest, /fm-[A-Za-z0-9._-]+\.sh/)) {
          add_edge(base, substr(rest, RSTART, RLENGTH))
          rest=substr(rest, RSTART + RLENGTH)
        }
      }
      if (!has_hd || index(code, "<<") == 0) next
      # Scan outside quotes and arithmetic $((...))/((...)) for << or <<<.
      q=""; arith=0
      for (i=1; i <= length(code); i++) {
        c=substr(code, i, 1)
        if (q == "\047") { if (c == "\047") q=""; continue }
        if (c == "\\") { i++; continue }
        if (q == "\"") {
          if (substr(code, i, 3) == "$((") { arith++; i += 2; continue }
          if (arith > 0 && substr(code, i, 2) == "))") { arith--; i++; continue }
          if (c == "\"") q=""
          continue
        }
        if (c == "\047" || c == "\"") { q=c; continue }
        if (substr(code, i, 3) == "$((") { arith++; i += 2; continue }
        if (substr(code, i, 2) == "((") { arith++; i++; continue }
        if (arith > 0 && substr(code, i, 2) == "))") { arith--; i++; continue }
        if (arith > 0) continue
        if (substr(code, i, 3) == "<<<") {
          if (!(file in first_hd_line)) first_hd_line[file] = FNR
          i += 2
          continue
        }
        if (substr(code, i, 2) == "<<") {
          rest=substr(code, i + 2)
          st=0
          if (substr(rest, 1, 1) == "-") { st=1; rest=substr(rest, 2) }
          sub(/^[[:space:]]+/, "", rest)
          delim=""; after=""
          if (match(rest, /^\047[A-Za-z_][A-Za-z0-9_.-]*\047/)) { delim=substr(rest, 2, RLENGTH - 2); after=substr(rest, RLENGTH + 1, 1) }
          else if (match(rest, /^"[A-Za-z_][A-Za-z0-9_.-]*"/)) { delim=substr(rest, 2, RLENGTH - 2); after=substr(rest, RLENGTH + 1, 1) }
          else if (match(rest, /^\\[A-Za-z_][A-Za-z0-9_.-]*/)) { delim=substr(rest, 2, RLENGTH - 1); after=substr(rest, RLENGTH + 1, 1) }
          else if (match(rest, /^[A-Za-z_][A-Za-z0-9_.-]*/)) { delim=substr(rest, 1, RLENGTH); after=substr(rest, RLENGTH + 1, 1) }
          if (delim != "" && (after == "" || after ~ /[[:space:];|&><#]/)) {
            if (!(file in first_hd_line)) first_hd_line[file] = FNR
            hd_delim=delim; hd_strip_tabs=st
            break
          }
        }
      }
    }
    END {
      reaches["fm-bash-compat-lib.sh"] = 1
      changed = 1
      while (changed) {
        changed = 0
        for (i = 1; i <= file_total; i++) {
          b = file_base[seen_files[i]]
          if (b in reaches) continue
          for (j = 1; j <= edge_count[b]; j++) {
            if (edges[b, j] in reaches) {
              reaches[b] = 1
              changed = 1
              break
            }
          }
        }
      }
      for (i = 1; i <= file_total; i++) {
        f = seen_files[i]
        if (!(f in want)) continue
        if (!(f in first_hd_line)) continue
        b = file_base[f]
        if (b == "fm-bash-compat-lib.sh") {
          print f ":" first_hd_line[f] ": fm-bash-compat-lib.sh must not contain a here-document or here-string"
          continue
        }
        if (b ~ /-lib\.sh$/) continue
        if (b in reaches) continue
        if (b in legacy) continue
        print f ":" first_hd_line[f] ": script uses here-document/here-string without sourcing bin/fm-bash-compat-lib.sh"
      }
    }
  ' "${all_bin_scripts[@]}") || {
    printf 'fm-lint.sh: the heredoc-compat check could not run\n' >&2
    return 1
  }
  [ -z "$findings" ] || {
    printf '%s\n' "$findings" >&2
    return 1
  }
}

# Syntax-check auxiliary Python (bin/*.py, bin/backends/*.py) and Node ESM
# (bin/*.mjs) scripts in default and partition modes. Python compiles in memory
# with -B so bin/ never acquires __pycache__ artifacts or temp-file leaks.
fm_lint_run_auxiliary_syntax() {
  local path rc=0
  local -a py_files mjs_files
  [ "$EXPLICIT_PATHS" -eq 0 ] || return 0
  py_files=()
  mjs_files=()
  for path in bin/*.py bin/backends/*.py; do
    [ -f "$path" ] || continue
    py_files+=("$path")
  done
  for path in bin/*.mjs; do
    [ -f "$path" ] || continue
    mjs_files+=("$path")
  done
  if [ "${#py_files[@]}" -gt 0 ]; then
    if command -v python3 >/dev/null 2>&1; then
      if ! python3 -B -c '
from pathlib import Path
import sys
failed = False
for path in sys.argv[1:]:
    try:
        compile(Path(path).read_bytes(), path, "exec")
    except (SyntaxError, ValueError, OSError) as exc:
        sys.stderr.write(f"{path}: {exc}\n")
        failed = True
sys.exit(1 if failed else 0)
' "${py_files[@]}"; then
        rc=1
      fi
    elif [ "${GITHUB_ACTIONS:-}" = true ] || [ "${CI:-}" = true ]; then
      printf 'fm-lint.sh: python3 is required in CI to syntax-check bin/*.py\n' >&2
      rc=1
    fi
  fi
  if [ "${#mjs_files[@]}" -gt 0 ]; then
    if command -v node >/dev/null 2>&1; then
      for path in "${mjs_files[@]}"; do
        if ! node --check "$path"; then
          rc=1
        fi
      done
    elif [ "${GITHUB_ACTIONS:-}" = true ] || [ "${CI:-}" = true ]; then
      printf 'fm-lint.sh: node is required in CI to syntax-check bin/*.mjs\n' >&2
      rc=1
    fi
  fi
  return "$rc"
}

fm_lint_run_static_checks() {
  local rc=0
  fm_lint_run_backend_purity || rc=$?
  fm_lint_run_tmux_socket || rc=$?
  fm_lint_run_process_kill_hygiene || rc=$?
  fm_lint_run_no_mistakes_config || rc=$?
  fm_lint_run_lib_layering || rc=$?
  fm_lint_run_heredoc_compat || rc=$?
  fm_lint_run_auxiliary_syntax || rc=$?
  return "$rc"
}

JOBS=${FM_LINT_JOBS:-2}
TELEMETRY=${FM_LINT_TELEMETRY:-}
FAST=0
ANALYSIS_MODE=full
PARTITION=
PARTITION_REQUESTED=0
LIST_FILES=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --jobs)
      [ "$#" -ge 2 ] || { printf 'fm-lint.sh: --jobs requires 1 or 2.\n' >&2; exit 2; }
      JOBS=$2
      shift 2
      ;;
    --jobs=*)
      JOBS=${1#*=}
      shift
      ;;
    --telemetry)
      [ "$#" -ge 2 ] || { printf 'fm-lint.sh: --telemetry requires a path.\n' >&2; exit 2; }
      TELEMETRY=$2
      shift 2
      ;;
    --telemetry=*)
      TELEMETRY=${1#*=}
      shift
      ;;
    --partition)
      [ "$#" -ge 2 ] || { printf 'fm-lint.sh: --partition requires KofN with 1 <= K <= N.\n' >&2; exit 2; }
      PARTITION=$2
      PARTITION_REQUESTED=1
      shift 2
      ;;
    --partition=*)
      PARTITION=${1#*=}
      PARTITION_REQUESTED=1
      shift
      ;;
    --fast)
      FAST=1
      ANALYSIS_MODE=fast
      shift
      ;;
    --list-files)
      LIST_FILES=1
      shift
      ;;
    --help|-h)
      fm_lint_usage
      exit 0
      ;;
    --)
      shift
      break
      ;;
    *) break ;;
  esac
done

case "$JOBS" in
  1|2) ;;
  *) printf 'fm-lint.sh: jobs must be 1 or 2, got %s.\n' "$JOBS" >&2; exit 2 ;;
esac

# Digit strings beyond the shell's integer range fail the comparison and refuse.
fm_lint_partition_is_valid() {
  local k=${1%%of*} n=${1#*of}
  case "$1" in [1-9]*of[1-9]*) : ;; *) return 1 ;; esac
  case "$k$n" in *[!0-9]*) return 1 ;; esac
  [ "$k" -le "$n" ] 2>/dev/null
}

case "$PARTITION" in
  '')
    if [ "$PARTITION_REQUESTED" -eq 1 ]; then
      printf 'fm-lint.sh: --partition requires KofN with 1 <= K <= N.\n' >&2
      exit 2
    fi
    ;;
  *)
    if ! fm_lint_partition_is_valid "$PARTITION"; then
      printf 'fm-lint.sh: --partition must be KofN with 1 <= K <= N, got %s.\n' "$PARTITION" >&2
      exit 2
    fi
    if [ "$FAST" -eq 1 ] || [ "$#" -gt 0 ]; then
      printf 'fm-lint.sh: --partition requires full canonical lint; omit --fast and explicit paths.\n' >&2
      exit 2
    fi
    ;;
esac

if [ "$FAST" -eq 1 ] && { [ "${GITHUB_ACTIONS:-}" = true ] || [ "${CI:-}" = true ]; }; then
  printf 'fm-lint.sh: --fast is local-only; CI uses full ShellCheck analysis.\n' >&2
  exit 2
fi

# fm_lint_changed_base_ref prints the ref to diff the working branch against:
# the local origin/main tracking ref when present, else local main. Returns
# nonzero when neither is resolvable, which the caller treats as "no
# merge-base found" and falls back to a full lint.
fm_lint_changed_base_ref() {
  if git rev-parse --verify -q origin/main >/dev/null 2>&1; then
    printf 'origin/main\n'
    return 0
  fi
  if git rev-parse --verify -q main >/dev/null 2>&1; then
    printf 'main\n'
    return 0
  fi
  return 1
}

# fm_lint_is_canonical_root tests membership in the canonical set (a direct
# *.sh child of bin/, bin/backends/, or tests/) without the shell case
# statement's non-pathname wildcard matching a path separator by accident.
fm_lint_is_canonical_root() {
  local path=$1 dir base
  case "$path" in
    */*) dir=${path%/*}; base=${path##*/} ;;
    *) dir=; base=$path ;;
  esac
  case "$base" in
    *.sh) : ;;
    *) return 1 ;;
  esac
  case "$dir" in
    bin|bin/backends|tests) return 0 ;;
    *) return 1 ;;
  esac
}

CHANGED_MODE=0
EXPLICIT_PATHS=0
FOLLOW_SOURCES=1
EXCLUDE_CODES=
if [ "$#" -gt 0 ]; then
  EXPLICIT_PATHS=1
  ROOTS=("$@")
else
  full_lint=1
  if [ -z "$PARTITION" ] && [ "${GITHUB_ACTIONS:-}" != true ] && [ "${CI:-}" != true ] \
    && command -v git >/dev/null 2>&1 \
    && git rev-parse --is-inside-work-tree >/dev/null 2>&1 \
    && [ "$(git rev-parse --abbrev-ref HEAD 2>/dev/null)" != main ]; then
    base_ref=$(fm_lint_changed_base_ref) || base_ref=
    merge_base=
    [ -z "$base_ref" ] || merge_base=$(git merge-base "$base_ref" HEAD 2>/dev/null) || merge_base=
    [ -z "$merge_base" ] || full_lint=0
  fi

  if [ "$full_lint" -eq 1 ]; then
    ROOTS=(bin/*.sh bin/backends/*.sh tests/*.sh)
  else
    CHANGED_MODE=1
    ROOTS=()
    while IFS= read -r -d '' changed_path; do
      fm_lint_is_canonical_root "$changed_path" || continue
      [ -f "$changed_path" ] || continue
      ROOTS+=("$changed_path")
    done < <(git diff --name-only --diff-filter=ACMR -z "$merge_base" -- 2>/dev/null | LC_ALL=C sort -z)
  fi
fi
if [ "$CHANGED_MODE" -eq 1 ] && [ "$FAST" -eq 0 ]; then
  FOLLOW_SOURCES=0
  EXCLUDE_CODES=$LOCAL_NOX_EXCLUDE
  ANALYSIS_MODE=local
fi
# Stable largest-first packing is shared by cross-runner partition selection
# and the two local workers. Weights are a scheduling proxy, never a skip rule.
TAB=$(printf '\t')
fm_lint_root_weights() {
  local index=1 path weight
  for path in "${ROOTS[@]}"; do
    case "$path" in
      *"$TAB"*|*$'\n'*)
        printf 'fm-lint.sh: paths containing tabs or newlines are not supported: %s\n' "$path" >&2
        return 2
        ;;
    esac
    weight=1
    if [ -f "$path" ]; then
      weight=$(wc -c < "$path" 2>/dev/null | tr -d '[:space:]')
    fi
    case "$weight" in ''|*[!0-9]*) weight=1 ;; esac
    printf '%s\t%s\t%s\n' "$weight" "$index" "$path"
    index=$((index + 1))
  done
}

if [ -n "$PARTITION" ]; then
  PARTITION_ROOTS=()
  partition_weights=$(fm_lint_root_weights) || exit $?
  while IFS="$TAB" read -r index path; do
    PARTITION_ROOTS+=("$path")
  done < <(printf '%s\n' "$partition_weights" | LC_ALL=C sort -t "$TAB" -k1,1nr -k2,2n | awk -F '\t' -v want="${PARTITION%%of*}" -v parts="${PARTITION#*of}" '
    # Least-loaded bin, ties to the lowest; the scan stops at the first empty bin.
    {
      shard=1
      for (i=2; i<=parts && load[shard]>0; i++) if (load[i] < load[shard]) shard=i
      load[shard]+=$1
      if (shard == want) print $2 "\t" $3
    }
  ' | LC_ALL=C sort -t "$TAB" -k1,1n)
  ROOTS=(${PARTITION_ROOTS[@]+"${PARTITION_ROOTS[@]}"})
fi
ROOT_COUNT=${#ROOTS[@]}

if [ "$LIST_FILES" -eq 1 ]; then
  [ "$#" -eq 0 ] || {
    printf 'fm-lint.sh: --list-files does not accept explicit paths.\n' >&2
    exit 2
  }
  [ "$ROOT_COUNT" -eq 0 ] || printf '%s\n' "${ROOTS[@]}"
  exit 0
fi

if ! command -v shellcheck >/dev/null 2>&1; then
  printf 'fm-lint.sh: ShellCheck not found; install ShellCheck %s with bin/fm-install-shellcheck.sh <destination-directory> and put that directory on PATH.\n' \
    "$REQUIRED_SHELLCHECK" >&2
  exit 1
fi
unset SHELLCHECK_OPTS
SHELLCHECK_BIN=$(command -v shellcheck)
if ! PERL_BIN=$(command -v perl); then
  printf 'fm-lint.sh: perl is required for bounded worker cleanup.\n' >&2
  exit 127
fi
resolved=$("$SHELLCHECK_BIN" --version | awk '/^version:/ {print $2; exit}')
printf 'fm-lint.sh: ShellCheck %s (pinned %s)\n' "$resolved" "$REQUIRED_SHELLCHECK" >&2
if [ "$resolved" != "$REQUIRED_SHELLCHECK" ]; then
  printf 'fm-lint.sh: ShellCheck %s required for CI parity, found %s. Install %s with bin/fm-install-shellcheck.sh <destination-directory>.\n' \
    "$REQUIRED_SHELLCHECK" "$resolved" "$REQUIRED_SHELLCHECK" >&2
  exit 1
fi
if [ "$FAST" -eq 1 ]; then
  printf 'fm-lint.sh: fast local mode; ShellCheck extended analysis disabled\n' >&2
elif [ "$FOLLOW_SOURCES" -eq 0 ]; then
  printf 'fm-lint.sh: local changed-file mode; ShellCheck source following disabled\n' >&2
else
  printf 'fm-lint.sh: full ShellCheck extended analysis enabled\n' >&2
fi

if [ "$ROOT_COUNT" -eq 0 ]; then
  if [ -n "$PARTITION" ]; then
    printf 'fm-lint.sh: partition %s has no lint targets\n' "$PARTITION"
  else
    printf 'fm-lint.sh: no changed lint targets\n'
  fi
  overall_rc=0
  fm_lint_run_static_checks || overall_rc=$?
  fm_lint_run_workflows || overall_rc=$?
  exit "$overall_rc"
fi

if [ -n "$TELEMETRY" ]; then
  telemetry_parent=$(dirname "$TELEMETRY")
  [ -d "$telemetry_parent" ] || {
    printf 'fm-lint.sh: telemetry directory does not exist: %s\n' "$telemetry_parent" >&2
    exit 2
  }
fi

# Per-root bounded-execution envelope. Under FM_LINT_REQUIRE_BOUNDS=1 the
# watchdog is probed and the host's acceptance of ulimit -v is checked before
# any root starts; failed checks refuse with a named error. A required-bounds run
# never lints uncapped. Without it each root still runs alone in its own
# ShellCheck process, unbounded, for local developer lint.
ROOT_SECONDS=${FM_LINT_ROOT_SECONDS:-1200}
ROOT_GRACE=${FM_LINT_ROOT_GRACE:-5}
# 12 GiB of virtual address space per analysis process. ulimit -v caps
# address space, not resident memory; ShellCheck's GHC runtime reserves about
# a third of that space, leaving ~8 GiB usable heap per root. Measured x86_64
# demand for the heaviest roots is near 5.5-6 GiB: the 8 GiB address-space
# cap's ~5.33 GiB wall caught bin/fm-spawn.sh, bin/fm-teardown.sh,
# tests/fm-pending-reply.test.sh, and
# tests/fm-launch-prompt-signals-live-e2e.test.sh. CI runs one root per
# lint job, so worst-case resident demand is ~8 GiB plus runner overhead,
# inside the 16 GiB runner. Local lint defaults to two workers; two such
# caps allow ~16 GiB resident plus host overhead, so use FM_LINT_JOBS=1 on
# smaller local machines. A root that exceeds its cap fails by name.
# Never disable, narrow, or redirect source-following to fit a root under
# the cap. The roots sidecar records each root's peak RSS; roots peaking
# above about 3 GiB resident are reduction candidates,
# bin/fm-pending-reply-lib.sh first (its separate dedup fix is PR 5753).
ROOT_MEMORY_KIB=${FM_LINT_ROOT_MEMORY_KIB:-12582912}
for bound_pair in \
  "FM_LINT_ROOT_SECONDS=$ROOT_SECONDS" \
  "FM_LINT_ROOT_GRACE=$ROOT_GRACE" \
  "FM_LINT_ROOT_MEMORY_KIB=$ROOT_MEMORY_KIB"; do
  case "${bound_pair#*=}" in
    ''|0*|*[!0-9]*)
      printf 'fm-lint.sh: %s must be a positive integer, got %s.\n' \
        "${bound_pair%%=*}" "${bound_pair#*=}" >&2
      exit 2
      ;;
  esac
done

BOUND_MECH=none
if [ "${FM_LINT_REQUIRE_BOUNDS:-0}" = 1 ]; then
  bounds_problems=()
  if declare -F fm_exec_timed >/dev/null 2>&1; then
    # perl is mandatory above, so fm_exec_timed always takes its perl watchdog.
    BOUND_MECH=perl
  else
    bounds_problems+=('bin/fm-timeout-lib.sh is missing beside fm-lint.sh, so no watchdog is available')
  fi
  if [ "$BOUND_MECH" != none ]; then
    # Exercise the real bound end to end before any root starts: a clean probe
    # must exit 0 and an over-deadline probe must come back as a timeout, so a
    # watchdog that cannot actually bound a command (a perl without
    # Time::HiRes, say) refuses the run here instead of failing every root at
    # run time.
    probe_rc=0
    ( fm_exec_timed 30 1 true ) >/dev/null 2>&1 || probe_rc=$?
    if [ "$probe_rc" -ne 0 ]; then
      bounds_problems+=("the timeout watchdog could not run a probe command (rc=$probe_rc)")
    else
      probe_rc=0
      ( fm_exec_timed 2 1 sleep 30 ) >/dev/null 2>&1 || probe_rc=$?
      case "$probe_rc" in
        124|137) : ;;
        *) bounds_problems+=("the timeout watchdog did not bound an over-deadline probe (rc=$probe_rc)") ;;
      esac
    fi
  fi
  ( ulimit -v "$ROOT_MEMORY_KIB" ) 2>/dev/null \
    || bounds_problems+=("per-root memory limit FM_LINT_ROOT_MEMORY_KIB=$ROOT_MEMORY_KIB KiB is not enforceable on this host (ulimit -v)")
  if [ "${#bounds_problems[@]}" -gt 0 ]; then
    for problem in "${bounds_problems[@]}"; do
      printf 'fm-lint.sh: bounds required but %s.\n' "$problem" >&2
    done
    printf 'fm-lint.sh: refusing to lint uncapped under FM_LINT_REQUIRE_BOUNDS=1.\n' >&2
    exit 2
  fi
fi

PROGRESS=0
if [ -n "$PARTITION" ]; then
  PROGRESS=1
fi

TMP_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/fm-lint.XXXXXX") || exit 1
ACTIVE_PIDS=()
# shellcheck disable=SC2329 # Registered by the EXIT and signal traps below.
fm_lint_cleanup() {
  local pid
  for pid in "${ACTIVE_PIDS[@]:-}"; do
    [ -n "$pid" ] || continue
    kill -TERM -- "-$pid" 2>/dev/null || true
    kill -TERM "$pid" 2>/dev/null || true
  done
  for pid in "${ACTIVE_PIDS[@]:-}"; do
    [ -n "$pid" ] || continue
    kill -KILL -- "-$pid" 2>/dev/null || true
    kill -KILL "$pid" 2>/dev/null || true
  done
  for pid in "${ACTIVE_PIDS[@]:-}"; do
    [ -n "$pid" ] && wait "$pid" 2>/dev/null || true
  done
  rm -rf "$TMP_ROOT"
}
trap fm_lint_cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

WEIGHTS="$TMP_ROOT/weights"
OUTPUT_DIR="$TMP_ROOT/output"
mkdir -p "$OUTPUT_DIR"

# The roots log is the retained per-root lifecycle sidecar; beside --telemetry
# it survives as ${TELEMETRY%.tsv}.roots.tsv even when a run is killed
# mid-flight.
if [ -n "$TELEMETRY" ]; then
  ROOTS_LOG=${TELEMETRY%.tsv}.roots.tsv
else
  ROOTS_LOG=$TMP_ROOT/roots.tsv
fi
: > "$ROOTS_LOG"
if [ "$BOUND_MECH" != none ]; then
  bounds_applied=1
  root_deadline_meta=$ROOT_SECONDS
  root_grace_meta=$ROOT_GRACE
  root_memory_meta=$ROOT_MEMORY_KIB
else
  bounds_applied=0
  root_deadline_meta=unbounded
  root_grace_meta=unbounded
  root_memory_meta=unbounded
fi
{
  printf 'format\t%s\n' 'fm-lint-roots-v1'
  printf 'meta\t%s\t%s\n' 'shellcheck_version' "$resolved"
  printf 'meta\t%s\t%s\n' 'platform' "$(uname -s) $(uname -m)"
  printf 'meta\t%s\t%s\n' 'image_os' "${ImageOS:-unknown}"
  printf 'meta\t%s\t%s\n' 'image_version' "${ImageVersion:-unknown}"
  printf 'meta\t%s\t%s\n' 'mode' "$ANALYSIS_MODE"
  printf 'meta\t%s\t%s\n' 'partition' "${PARTITION:-all}"
  printf 'meta\t%s\t%s\n' 'jobs' "$JOBS"
  printf 'meta\t%s\t%s\n' 'bounds_enforced' "$bounds_applied"
  printf 'meta\t%s\t%s\n' 'root_deadline_seconds' "$root_deadline_meta"
  printf 'meta\t%s\t%s\n' 'root_kill_grace_seconds' "$root_grace_meta"
  printf 'meta\t%s\t%s\n' 'root_memory_limit_kib' "$root_memory_meta"
  printf 'meta\t%s\t%s\n' 'timing_mechanism' "$BOUND_MECH"
} >> "$ROOTS_LOG"

SHARD_COUNT=2
worker=0
while [ "$worker" -lt "$SHARD_COUNT" ]; do
  : > "$TMP_ROOT/manifest.$worker"
  worker=$((worker + 1))
done

fm_lint_root_weights > "$WEIGHTS" || exit $?

# Largest-first deterministic greedy assignment balances the two worker
# queues without affecting replay order. Direct bytes are a stable portable
# proxy after the expensive dynamic adapter source fan-out is cut.
WORKER_LOADS=(0 0)
LC_ALL=C sort -t "$TAB" -k1,1nr -k2,2n "$WEIGHTS" > "$WEIGHTS.sorted"
while IFS="$TAB" read -r weight index path; do
  worker=0
  if [ "${WORKER_LOADS[1]}" -lt "${WORKER_LOADS[0]}" ]; then
    worker=1
  fi
  printf '%s\t%s\n' "$index" "$path" >> "$TMP_ROOT/manifest.$worker"
  WORKER_LOADS[worker]=$((WORKER_LOADS[worker] + weight))
done < "$WEIGHTS.sorted"
worker=0
while [ "$worker" -lt "$SHARD_COUNT" ]; do
  LC_ALL=C sort -t "$TAB" -k1,1n "$TMP_ROOT/manifest.$worker" > "$TMP_ROOT/manifest.$worker.sorted"
  mv "$TMP_ROOT/manifest.$worker.sorted" "$TMP_ROOT/manifest.$worker"
  worker=$((worker + 1))
done

fm_lint_shellcheck_count() {
  if command -v pgrep >/dev/null 2>&1; then
    pgrep -x shellcheck 2>/dev/null | wc -l | tr -d '[:space:]'
  else
    printf 'unavailable'
  fi
}

fm_lint_load_average() {
  if [ -r /proc/loadavg ]; then
    awk '{print $1 "/" $2 "/" $3}' /proc/loadavg
  elif command -v sysctl >/dev/null 2>&1; then
    sysctl -n vm.loadavg 2>/dev/null | awk '{gsub(/[{}]/, ""); print $1 "/" $2 "/" $3}' || printf 'unavailable'
  else
    printf 'unavailable'
  fi
}

fm_lint_aggregate_cpu() {
  ps -A -o %cpu= 2>/dev/null | awk '{sum += $1} END {printf "%.2f", sum + 0}'
}

TELEMETRY_START_EPOCH=0
TELEMETRY_SHELLCHECK_START=unavailable
TELEMETRY_LOAD_START=unavailable
TELEMETRY_CPU_START=unavailable
if [ -n "$TELEMETRY" ]; then
  TELEMETRY_START_EPOCH=$(date +%s)
  TELEMETRY_SHELLCHECK_START=$(fm_lint_shellcheck_count)
  TELEMETRY_LOAD_START=$(fm_lint_load_average)
  TELEMETRY_CPU_START=$(fm_lint_aggregate_cpu)
fi

fm_lint_run_worker() {  # <worker-index>
  local worker_index=$1 manifest timing
  local -a worker_env
  manifest="$TMP_ROOT/manifest.$worker_index"
  timing="$TMP_ROOT/timing.$worker_index"
  worker_env=(
    FM_LINT_INTERNAL=1
    FM_LINT_INTERNAL_FAST="$FAST"
    FM_LINT_INTERNAL_FOLLOW_SOURCES="$FOLLOW_SOURCES"
    FM_LINT_INTERNAL_EXCLUDE="$EXCLUDE_CODES"
    FM_LINT_INTERNAL_BOUNDED="$BOUND_MECH"
    FM_LINT_INTERNAL_MEMORY_KIB="$ROOT_MEMORY_KIB"
    FM_LINT_INTERNAL_ROOT_SECS="$ROOT_SECONDS"
    FM_LINT_INTERNAL_GRACE="$ROOT_GRACE"
    FM_LINT_INTERNAL_ROOTS_LOG="$ROOTS_LOG"
    FM_LINT_INTERNAL_MODE="$ANALYSIS_MODE"
    FM_LINT_INTERNAL_PROGRESS="$PROGRESS"
    FM_LINT_SHELLCHECK="$SHELLCHECK_BIN"
    FM_LINT_PERL_BIN="$PERL_BIN"
  )
  if [ -n "$TELEMETRY" ] && [ -x /usr/bin/time ]; then
    if [ "$(uname)" = Darwin ]; then
      exec "$PERL_BIN" -e 'setpgrp(0, 0) or die "setpgrp: $!"; exec @ARGV or die "exec: $!"' \
        /usr/bin/time -lp -o "$timing" \
        env "${worker_env[@]}" \
        "${BASH:-bash}" "$SELF" --internal-worker "$manifest" "$OUTPUT_DIR" "$worker_index"
    else
      exec "$PERL_BIN" -e 'setpgrp(0, 0) or die "setpgrp: $!"; exec @ARGV or die "exec: $!"' \
        /usr/bin/time -f 'wall_seconds=%e\nuser_seconds=%U\nsystem_seconds=%S\nmax_rss_kib=%M' -o "$timing" \
        env "${worker_env[@]}" \
        "${BASH:-bash}" "$SELF" --internal-worker "$manifest" "$OUTPUT_DIR" "$worker_index"
    fi
  else
    [ -z "$TELEMETRY" ] || printf 'timing_unavailable=1\n' > "$timing"
    exec "$PERL_BIN" -e 'setpgrp(0, 0) or die "setpgrp: $!"; exec @ARGV or die "exec: $!"' \
      env "${worker_env[@]}" \
      "${BASH:-bash}" "$SELF" --internal-worker "$manifest" "$OUTPUT_DIR" "$worker_index"
  fi
}

fm_lint_start_worker() {
  fm_lint_run_worker "$1" &
  ACTIVE_PIDS+=("$!")
}

fm_lint_wait_workers() {
  local pid
  while [ "${#ACTIVE_PIDS[@]}" -gt 0 ]; do
    pid=${ACTIVE_PIDS[0]}
    wait "$pid" 2>/dev/null || true
    ACTIVE_PIDS=("${ACTIVE_PIDS[@]:1}")
  done
}

if [ "$JOBS" -eq 1 ]; then
  worker=0
  while [ "$worker" -lt "$SHARD_COUNT" ]; do
    fm_lint_start_worker "$worker"
    fm_lint_wait_workers
    worker=$((worker + 1))
  done
else
  worker=0
  while [ "$worker" -lt "$SHARD_COUNT" ]; do
    fm_lint_start_worker "$worker"
    worker=$((worker + 1))
  done
  fm_lint_wait_workers
fi

# Replay both stable shards in deterministic order and select the first nonzero
# shard status. ShellCheck processes every root in a shard after earlier findings.
overall_rc=0
worker=0
while [ "$worker" -lt "$SHARD_COUNT" ]; do
  output="$OUTPUT_DIR/shard.$worker"
  [ ! -f "$output.out" ] || cat "$output.out"
  if [ -f "$output.rc" ]; then
    rc=$(cat "$output.rc" 2>/dev/null || printf '2')
    case "$rc" in ''|*[!0-9]*) rc=2 ;; esac
  else
    printf 'fm-lint.sh: worker produced no result for shard %s.\n' "$worker" >&2
    rc=2
  fi
  if [ "$overall_rc" -eq 0 ] && [ "$rc" -ne 0 ]; then
    overall_rc=$rc
  fi
  worker=$((worker + 1))
done

# Close the roots log with completion counts so a mid-run kill leaves
# begun-but-unfinished roots attributable by name. result_exit is appended
# after the purity and workflow checks so it records the run's final status.
if [ -s "$ROOTS_LOG" ]; then
  read -r roots_completed roots_unfinished roots_begun <<EOF
$(awk -F '\t' '
  $1 == "begin" { begun[$2 FS $3] = 1; total++ }
  $1 == "end" { ended[$2 FS $3] = 1; done_count++ }
  END { unfinished = 0; for (key in begun) if (!(key in ended)) unfinished++
        printf "%d %d %d\n", done_count + 0, unfinished, total + 0 }
' "$ROOTS_LOG")
EOF
  {
    printf 'meta\t%s\t%s\n' 'roots_begun' "$roots_begun"
    printf 'meta\t%s\t%s\n' 'roots_completed' "$roots_completed"
    printf 'meta\t%s\t%s\n' 'roots_unfinished' "$roots_unfinished"
  } >> "$ROOTS_LOG"
fi

static_rc=0
fm_lint_run_static_checks || static_rc=$?
if [ "$overall_rc" -eq 0 ] && [ "$static_rc" -ne 0 ]; then
  overall_rc=$static_rc
fi

if [ "$overall_rc" -eq 0 ]; then
  fm_lint_run_workflows || overall_rc=$?
else
  fm_lint_run_workflows || true
fi

if [ -n "$TELEMETRY" ]; then
  TELEMETRY_END_EPOCH=$(date +%s)
  TELEMETRY_SHELLCHECK_END=$(fm_lint_shellcheck_count)
  TELEMETRY_LOAD_END=$(fm_lint_load_average)
  TELEMETRY_CPU_END=$(fm_lint_aggregate_cpu)

  direct_lines=$(awk 'END {print NR + 0}' "${ROOTS[@]}" 2>/dev/null || printf 'unavailable')
  direct_bytes=0
  : > "$TMP_ROOT/content-cksums"
  : > "$TMP_ROOT/source-targets"
  source_directives=0
  source_boundaries=0
  source_followed=0
  awk -F '\t' '$1 == "end" && $12 == 0 { print $2 }' "$ROOTS_LOG" > "$TMP_ROOT/no-source-indices"
  root_index=0
  for path in "${ROOTS[@]}"; do
    root_index=$((root_index + 1))
    if [ -f "$path" ]; then
      bytes=$(wc -c < "$path" 2>/dev/null | tr -d '[:space:]')
      case "$bytes" in ''|*[!0-9]*) bytes=0 ;; esac
      direct_bytes=$((direct_bytes + bytes))
      cksum "$path" >> "$TMP_ROOT/content-cksums" 2>/dev/null || true
      awk '
        /^[[:space:]]*# shellcheck source=/ {
          target=$0
          sub(/^[[:space:]]*# shellcheck source=/, "", target)
          sub(/[[:space:]].*$/, "", target)
          print target
        }
      ' "$path" > "$TMP_ROOT/root-source-targets"
      cat "$TMP_ROOT/root-source-targets" >> "$TMP_ROOT/source-targets"
      if [ "$FOLLOW_SOURCES" -eq 1 ] \
        && ! grep -qx "$root_index" "$TMP_ROOT/no-source-indices"; then
        followed_here=$(grep -cv '^/dev/null$' "$TMP_ROOT/root-source-targets" || true)
        source_followed=$((source_followed + followed_here))
      fi
    fi
  done
  source_directives=$(wc -l < "$TMP_ROOT/source-targets" | tr -d '[:space:]')
  source_boundaries=$(grep -c '^/dev/null$' "$TMP_ROOT/source-targets" 2>/dev/null || true)
  case "$source_boundaries" in ''|*[!0-9]*) source_boundaries=0 ;; esac
  source_targets=$(LC_ALL=C sort -u "$TMP_ROOT/source-targets" | wc -l | tr -d '[:space:]')
  content_cksum=$(cksum "$TMP_ROOT/content-cksums" | awk '{print $1 "-" $2}')
  git_head=$(git rev-parse HEAD 2>/dev/null || printf 'unavailable')

  if [ -x /usr/bin/time ]; then
    if [ "$(uname)" = Darwin ]; then
      timing_summary=$(awk '
        /^real / {wall += $2; if ($2 > max_wall) max_wall=$2}
        /^user / {user += $2}
        /^sys / {sys_cpu += $2}
        /maximum resident set size/ {
          rss=$1 / 1024
          rss_sum += rss
          if (rss > max_rss) max_rss=rss
        }
        END {printf "%.2f %.2f %.2f %.0f %.0f %.2f", user, sys_cpu, wall, max_rss, rss_sum, max_wall}
      ' "$TMP_ROOT"/timing.*)
    else
      timing_summary=$(awk -F= '
        $1 == "wall_seconds" {wall += $2; if ($2 > max_wall) max_wall=$2}
        $1 == "user_seconds" {user += $2}
        $1 == "system_seconds" {sys_cpu += $2}
        $1 == "max_rss_kib" {rss_sum += $2; if ($2 > max_rss) max_rss=$2}
        END {printf "%.2f %.2f %.2f %.0f %.0f %.2f", user, sys_cpu, wall, max_rss, rss_sum, max_wall}
      ' "$TMP_ROOT"/timing.*)
    fi
    read -r timing_user timing_system timing_worker_wall max_worker_rss worker_rss_sum max_worker_wall <<EOF
$timing_summary
EOF
  else
    timing_user=unavailable
    timing_system=unavailable
    timing_worker_wall=unavailable
    max_worker_rss=unavailable
    worker_rss_sum=unavailable
    max_worker_wall=unavailable
  fi

  telemetry_tmp="$TMP_ROOT/telemetry.tsv"
  {
    printf 'format\tfm-lint-telemetry-v1\n'
    printf 'git_head\t%s\n' "$git_head"
    printf 'content_cksum\t%s\n' "$content_cksum"
    printf 'shellcheck_version\t%s\n' "$resolved"
    printf 'analysis_mode\t%s\n' "$ANALYSIS_MODE"
    printf 'partition\t%s\n' "${PARTITION:-all}"
    printf 'jobs\t%s\n' "$JOBS"
    printf 'root_bounds_enforced\t%s\n' "$bounds_applied"
    printf 'root_deadline_seconds\t%s\n' "$root_deadline_meta"
    printf 'root_kill_grace_seconds\t%s\n' "$root_grace_meta"
    printf 'root_memory_limit_kib\t%s\n' "$root_memory_meta"
    printf 'root_timing_mechanism\t%s\n' "$BOUND_MECH"
    printf 'root_count\t%s\n' "$ROOT_COUNT"
    printf 'direct_lines\t%s\n' "$direct_lines"
    printf 'direct_bytes\t%s\n' "$direct_bytes"
    printf 'source_directives\t%s\n' "$source_directives"
    printf 'source_boundary_directives\t%s\n' "$source_boundaries"
    printf 'source_followed_directives\t%s\n' "$source_followed"
    printf 'source_target_count\t%s\n' "$source_targets"
    printf 'shard_1_weight_bytes\t%s\n' "${WORKER_LOADS[0]}"
    printf 'shard_2_weight_bytes\t%s\n' "${WORKER_LOADS[1]:-0}"
    printf 'wall_seconds\t%s\n' "$((TELEMETRY_END_EPOCH - TELEMETRY_START_EPOCH))"
    printf 'worker_wall_sum_seconds\t%s\n' "$timing_worker_wall"
    printf 'max_worker_wall_seconds\t%s\n' "$max_worker_wall"
    printf 'user_seconds\t%s\n' "$timing_user"
    printf 'system_seconds\t%s\n' "$timing_system"
    printf 'max_worker_rss_kib\t%s\n' "$max_worker_rss"
    printf 'worker_rss_sum_kib\t%s\n' "$worker_rss_sum"
    printf 'shellcheck_processes_start\t%s\n' "$TELEMETRY_SHELLCHECK_START"
    printf 'shellcheck_processes_end\t%s\n' "$TELEMETRY_SHELLCHECK_END"
    printf 'load_average_start\t%s\n' "$TELEMETRY_LOAD_START"
    printf 'load_average_end\t%s\n' "$TELEMETRY_LOAD_END"
    printf 'aggregate_cpu_percent_start\t%s\n' "$TELEMETRY_CPU_START"
    printf 'aggregate_cpu_percent_end\t%s\n' "$TELEMETRY_CPU_END"
    printf 'result_exit\t%s\n' "$overall_rc"
  } > "$telemetry_tmp"
  if ! mv -f "$telemetry_tmp" "$TELEMETRY"; then
    printf 'fm-lint.sh: could not write telemetry to %s.\n' "$TELEMETRY" >&2
    [ "$overall_rc" -ne 0 ] || overall_rc=2
  fi
fi

if [ -s "$ROOTS_LOG" ]; then
  printf 'meta\t%s\t%s\n' 'result_exit' "$overall_rc" >> "$ROOTS_LOG"
fi

exit "$overall_rc"
