#!/bin/bash
# Drive the real fm-on / fm_blip_retry surface against a disposable home.
# Oracle: the author's contract (32 MiB default, discard-and-fail, no retry,
# trap plus dead-PID sweep, old names left alone, INT still stops the caller).
set -u

ROOT={run-worktree}
EVIDENCE=~/.no-mistakes/evidence/01M8JWPXKZ0MF9SJVNRWK09XW6
TRANSCRIPT=$EVIDENCE/blip-retry-live.txt
LIB=$ROOT/bin/fm-blip-retry-lib.sh
ON=$ROOT/bin/fm-on.sh
TIMEOUT_LIB=$ROOT/bin/fm-timeout-lib.sh
CAP32=$((32 * 1024 * 1024))
: > "$TRANSCRIPT"

LAB_BASE=${TMPDIR:-/tmp}
LAB_BASE=${LAB_BASE%/}
LAB=$LAB_BASE/fm-blip-live.$$
rm -rf "$LAB"
mkdir -p "$LAB/bin" "$LAB/home/data" "$LAB/remote"
# Hard stop for a runaway yes: 100 MiB, above the 32 MiB cap and below a disk fill.
ulimit -f 204800
ORIG_PATH=$PATH
export PATH="$LAB/bin:$ORIG_PATH"
FAILS=0
BEFORE=0
CURRENT=
WATCH_RC=0

log() { printf '%s\n' "$*" | tee -a "$TRANSCRIPT"; }

cleanup() {
  local pid
  if [ -n "${WATCHER_PID:-}" ]; then
    kill "$WATCHER_PID" 2>/dev/null || true
    wait "$WATCHER_PID" 2>/dev/null || true
  fi
  # Stop anything this driver backgrounded. Do not touch the default tmux server.
  jobs -p | while read -r pid; do
    kill -KILL -- "-$pid" 2>/dev/null || kill -KILL "$pid" 2>/dev/null || true
  done
  rm -rf "$LAB"
}
trap cleanup EXIT

cat > "$LAB/bin/rm" <<'WRAP'
#!/bin/bash
real=/bin/rm
if [ -n "${FM_BLIP_RM_LOG:-}" ]; then
  for arg in "$@"; do
    case "$arg" in
      -*|--) continue ;;
    esac
    if [ -d "$arg" ] && [ ! -L "$arg" ]; then
      case "$(basename "$arg")" in
        fm-blip-retry.*)
          find "$arg" -type f ! -type l -print | while IFS= read -r f; do
            stat -f '%z%t%N' "$f" >> "$FM_BLIP_RM_LOG" || true
          done
          printf 'RM %s\n' "$arg" >> "$FM_BLIP_RM_LOG"
          ;;
      esac
    fi
  done
fi
exec "$real" "$@"
WRAP
chmod +x "$LAB/bin/rm"

cat > "$LAB/watch.py" <<'PY'
import os, sys, time
tmp, outdir, pidfile, ceiling, deadline, result = sys.argv[1:7]
ceiling = int(ceiling)
deadline = float(deadline)
start = time.time()
peak = 0
tripped = 0
pid = None

def scan(root):
    global peak
    hit = False
    if not os.path.isdir(root):
        return False
    for dirpath, dirnames, filenames in os.walk(root):
        for name in filenames:
            path = os.path.join(dirpath, name)
            if os.path.islink(path):
                continue
            try:
                sz = os.path.getsize(path)
            except OSError:
                continue
            if sz > peak:
                peak = sz
            if sz > ceiling:
                hit = True
    return hit

while time.time() - start < deadline + 5:
    if pid is None and os.path.exists(pidfile):
        try:
            pid = int(open(pidfile).read().strip())
        except Exception:
            pid = None
    over = scan(tmp) or scan(outdir)
    if pid is not None and over:
        tripped = 1
        try:
            os.kill(-pid, 9)
        except OSError:
            try:
                os.kill(pid, 9)
            except OSError:
                pass
        break
    if pid is not None:
        try:
            os.kill(pid, 0)
        except OSError:
            break
        if time.time() - start > deadline:
            tripped = 1
            try:
                os.kill(-pid, 9)
            except OSError:
                try:
                    os.kill(pid, 9)
                except OSError:
                    pass
            break
    time.sleep(0.01)

scan(tmp)
scan(outdir)
with open(result, "w") as fh:
    fh.write("%d %d\n" % (peak, tripped))
PY

log "bash=$(/bin/bash --version | head -1)"
log "rev=$(git -C "$ROOT" rev-parse --short HEAD)"
log "df_before=$(df -k /System/Volumes/Data | awk 'NR==2 {print $4}')"
log "rm_wrapper=$(PATH="$LAB/bin:$ORIG_PATH" command -v rm)"

check() {
  local desc=$1
  shift
  if "$@"; then
    log "  ok: $desc"
    return 0
  fi
  log "  FAIL: $desc"
  FAILS=$((FAILS + 1))
  return 1
}

dir_count() {
  find "$1" -maxdepth 1 -type d -name "$2" 2>/dev/null | wc -l | tr -d '[:space:]'
}

quiet_watch() {
  ! watcher_tripped
}

no_grep() {
  ! grep -q "$1" "$2"
}

no_named() {
  ! find "$1" -name "$2" -print | grep -q .
}

dead_pid() {
  # A pid this kernel will not assign, so the sweep's "still running" check
  # cannot mistake a reused pid for a live creator.
  local cand
  for cand in 4294967294 2147483646 99999999; do
    if ! kill -0 "$cand" 2>/dev/null; then
      printf '%s\n' "$cand"
      return 0
    fi
  done
  return 1
}

scenario_begin() {
  CURRENT=$1
  BEFORE=$FAILS
  log ""
  log "=== $CURRENT ==="
}

scenario_end() {
  if [ "$FAILS" -eq "$BEFORE" ]; then
    log "RESULT $CURRENT pass"
  else
    log "RESULT $CURRENT fail"
  fi
}

summarize_io() {
  local out=$1 err=$2 rmlog=$3 tmp=$4
  log "  rc=$WATCH_RC"
  log "  stdout_bytes=$(wc -c < "$out" | tr -d ' ')"
  log "  stderr_bytes=$(wc -c < "$err" | tr -d ' ')"
  log "  stderr_head=$(head -c 300 "$err" | tr '\n' '|')"
  if [ -f "$LAB/watch.result" ]; then
    log "  watcher=$(cat "$LAB/watch.result")"
  else
    log "  watcher=missing"
  fi
  if [ -f "$rmlog" ]; then
    log "  rm_log:"
    sed 's/^/    /' "$rmlog" | head -40
  else
    log "  rm_log=(none)"
  fi
  log "  leftovers:"
  find "$tmp" -name 'fm-blip-retry*' -print 2>/dev/null | sed 's/^/    /' | head -40
}

# ceiling is the largest legal file size (cap+1). Anything larger is a trip.
run_watched() {
  local tmp=$1 ceiling=$2 deadline=$3
  shift 3
  mkdir -p "$tmp" "$LAB/out"
  : > "$LAB/out/stdout"
  : > "$LAB/out/stderr"
  rm -f "$LAB/watch.pid" "$LAB/watch.result"
  python3 "$LAB/watch.py" "$tmp" "$LAB/out" "$LAB/watch.pid" "$ceiling" "$deadline" "$LAB/watch.result" &
  WATCHER_PID=$!
  set -m
  "$@" >"$LAB/out/stdout" 2>"$LAB/out/stderr" &
  WATCH_CMD=$!
  printf '%s\n' "$WATCH_CMD" > "$LAB/watch.pid"
  set +m
  WATCH_RC=0
  wait "$WATCH_CMD" || WATCH_RC=$?
  local i
  for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
    [ -s "$LAB/watch.result" ] && break
    sleep 0.05
  done
  kill "$WATCHER_PID" 2>/dev/null || true
  wait "$WATCHER_PID" 2>/dev/null || true
  WATCHER_PID=
}

write_registry() {
  printf '%s\n' "- leak-1 - ledger fixture (host: host-1; root: /remote/root; home: $LAB/remote; scope: fixture; projects: sample; added 2026-09-01)" \
    > "$LAB/home/data/secondmates.md"
}

write_ssh() {
  local path=$1 body=$2
  printf '%s\n' '#!/bin/bash' "$body" > "$path"
  chmod +x "$path"
}

stream_peak() {
  # Largest out/err size recorded by the rm wrapper. 0 if none.
  local logf=$1
  [ -f "$logf" ] || { printf '0\n'; return; }
  awk -F '\t' '$2 ~ /\/(out|err)$/ { if ($1+0 > m) m=$1+0 } END { print m+0 }' "$logf"
}

watcher_tripped() {
  [ -f "$LAB/watch.result" ] || return 0
  awk '{exit !($2+0)}' "$LAB/watch.result"
}

# --- scenario 1: real fm-on, default 32 MiB, endless stdout ---
scenario_begin "fm-on endless stdout stops at 32MiB and is discarded"
S1=$LAB/s1
mkdir -p "$S1/tmp"
write_registry
write_ssh "$LAB/bin/ssh-yes-out" 'printf "1\n" >> "$SSH_COUNT"
exec /usr/bin/yes x'
: > "$S1/count"
dead=$(dead_pid) || { log "  FAIL: no unused sentinel pid"; FAILS=$((FAILS + 1)); dead=4294967294; }
mkdir -p "$S1/tmp/fm-blip-retry.OLDNAME"
echo old-format-marker > "$S1/tmp/fm-blip-retry.OLDNAME/marker"
mkdir -p "$S1/tmp/fm-blip-retry.$dead.doomed"
echo doomed > "$S1/tmp/fm-blip-retry.$dead.doomed/marker"
: > "$S1/rm.log"
START=$(date +%s)
run_watched "$S1/tmp" "$((CAP32 + 1))" 20 \
  env -i \
    HOME="${HOME:-/}" \
    PATH="$LAB/bin:$ORIG_PATH" \
    TMPDIR="$S1/tmp" \
    FM_HOME="$LAB/home" \
    FM_SSH_BIN="$LAB/bin/ssh-yes-out" \
    FM_BLIP_READ=1 \
    FM_BLIP_RM_LOG="$S1/rm.log" \
    SSH_COUNT="$S1/count" \
    USER="${USER:-fm}" \
    LOGNAME="${LOGNAME:-fm}" \
    LANG=C \
    /bin/bash --noprofile --norc "$ON" leak-1 fm-remote-file.sh get state/home-summary.json
END=$(date +%s)
summarize_io "$LAB/out/stdout" "$LAB/out/stderr" "$S1/rm.log" "$S1/tmp"
PEAK=$(stream_peak "$S1/rm.log")
log "  attempts=$(wc -l < "$S1/count" | tr -d ' ') elapsed=$((END - START))s stream_peak=$PEAK"
check "fm-on exits 1 when stdout exceeds the default cap" [ "$WATCH_RC" -eq 1 ]
check "stderr names the 33554432-byte stdout cap" grep -q "stdout exceeded the ${CAP32}-byte cap" "$LAB/out/stderr"
check "the endless x stream is not returned on stdout" [ ! -s "$LAB/out/stdout" ]
check "the cap report itself stays small" [ "$(wc -c < "$LAB/out/stderr" | tr -d ' ')" -lt 500 ]
check "ssh was attempted once" [ "$(wc -l < "$S1/count" | tr -d ' ')" -eq 1 ]
check "helper buffer peaked at cap+1 bytes" [ "$PEAK" -eq "$((CAP32 + 1))" ]
check "watcher did not see a file past cap+1" quiet_watch
check "the call's own buffer folder is gone" [ "$(dir_count "$S1/tmp" 'fm-blip-retry.*.*')" -eq 0 ]
check "old-format folder was not removed" [ -f "$S1/tmp/fm-blip-retry.OLDNAME/marker" ]
check "a dead creator's folder was swept" [ ! -d "$S1/tmp/fm-blip-retry.$dead.doomed" ]
check "the call finished in well under a minute" [ $((END - START)) -lt 20 ]
scenario_end

# --- scenario 2: endless stderr through fm-on at a 4096-byte cap ---
scenario_begin "fm-on endless stderr is cut at the cap and not returned"
S2=$LAB/s2
mkdir -p "$S2/tmp"
write_ssh "$LAB/bin/ssh-yes-err" 'printf "1\n" >> "$SSH_COUNT"
exec /usr/bin/yes x >&2'
: > "$S2/count"
: > "$S2/rm.log"
run_watched "$S2/tmp" 4097 15 \
  env -i \
    HOME="${HOME:-/}" \
    PATH="$LAB/bin:$ORIG_PATH" \
    TMPDIR="$S2/tmp" \
    FM_HOME="$LAB/home" \
    FM_SSH_BIN="$LAB/bin/ssh-yes-err" \
    FM_BLIP_READ=1 \
    FM_BLIP_RETRY_MAX_OUTPUT_BYTES=4096 \
    FM_BLIP_RM_LOG="$S2/rm.log" \
    SSH_COUNT="$S2/count" \
    USER="${USER:-fm}" \
    LOGNAME="${LOGNAME:-fm}" \
    LANG=C \
    /bin/bash --noprofile --norc "$ON" leak-1 fm-remote-file.sh get state/home-summary.json
summarize_io "$LAB/out/stdout" "$LAB/out/stderr" "$S2/rm.log" "$S2/tmp"
PEAK=$(stream_peak "$S2/rm.log")
log "  attempts=$(wc -l < "$S2/count" | tr -d ' ') stream_peak=$PEAK"
check "stderr flood exits 1" [ "$WATCH_RC" -eq 1 ]
check "stderr names the 4096-byte stderr cap" grep -q "stderr exceeded the 4096-byte cap" "$LAB/out/stderr"
check "stdout is empty" [ ! -s "$LAB/out/stdout" ]
check "the x flood is not in the cap report" no_grep '^x$' "$LAB/out/stderr"
check "ssh was attempted once" [ "$(wc -l < "$S2/count" | tr -d ' ')" -eq 1 ]
check "stderr buffer peaked at cap+1" [ "$PEAK" -eq 4097 ]
check "watcher did not see a file past cap+1" quiet_watch
check "buffer folder is gone" [ "$(dir_count "$S2/tmp" 'fm-blip-retry.*')" -eq 0 ]
scenario_end

# --- scenario 3: exact boundary, one extra byte, retry policy ---
scenario_begin "exact cap is returned; one extra byte fails without retry; a short blip still retries"
S3=$LAB/s3
mkdir -p "$S3/tmp" "$S3/bin"
: > "$S3/rm.log"

run_lib() {
  # usage: run_lib <ceiling> <deadline> <bash body>
  local ceiling=$1 deadline=$2 body=$3
  run_watched "$S3/tmp" "$ceiling" "$deadline" \
    env -i \
      HOME="${HOME:-/}" \
      PATH="$LAB/bin:$ORIG_PATH" \
      TMPDIR="$S3/tmp" \
      FM_BLIP_RM_LOG="$S3/rm.log" \
      FM_BLIP_RETRY_MAX_OUTPUT_BYTES="${FM_BLIP_RETRY_MAX_OUTPUT_BYTES:-}" \
      FM_BLIP_RETRY_BASE_SECS="${FM_BLIP_RETRY_BASE_SECS:-}" \
      FM_BLIP_RETRY_CAP_SECS="${FM_BLIP_RETRY_CAP_SECS:-}" \
      FM_BLIP_RETRY_BUDGET_SECS="${FM_BLIP_RETRY_BUDGET_SECS:-}" \
      BLIP_COUNT="${BLIP_COUNT:-}" \
      USER="${USER:-fm}" \
      LANG=C \
      /bin/bash --noprofile --norc -c "$body" _ "$LIB"
}

BODY_EXACT=$(cat <<'EOS'
. "$1"
fm_blip_retry /bin/bash -c 'head -c 4096 /dev/zero | tr "\0" a; printf note >&2'
EOS
)
FM_BLIP_RETRY_MAX_OUTPUT_BYTES=4096
FM_BLIP_RETRY_BASE_SECS=
FM_BLIP_RETRY_CAP_SECS=
FM_BLIP_RETRY_BUDGET_SECS=
BLIP_COUNT=
: > "$S3/rm.log"
run_lib 4096 10 "$BODY_EXACT"
summarize_io "$LAB/out/stdout" "$LAB/out/stderr" "$S3/rm.log" "$S3/tmp"
check "output exactly at the cap succeeds" [ "$WATCH_RC" -eq 0 ]
check "stdout is exactly 4096 bytes" [ "$(wc -c < "$LAB/out/stdout" | tr -d ' ')" -eq 4096 ]
check "those bytes are the command output" [ "$(tr -cd a < "$LAB/out/stdout" | wc -c | tr -d ' ')" -eq 4096 ]
check "stderr note is kept" grep -qx note "$LAB/out/stderr"
check "exact-cap folder is gone" [ "$(dir_count "$S3/tmp" 'fm-blip-retry.*')" -eq 0 ]

BODY_OVER=$(cat <<'EOS'
. "$1"
fm_blip_retry /bin/bash -c 'head -c 4097 /dev/zero | tr "\0" a; exit 0'
EOS
)
: > "$S3/rm.log"
run_lib 4097 10 "$BODY_OVER"
summarize_io "$LAB/out/stdout" "$LAB/out/stderr" "$S3/rm.log" "$S3/tmp"
PEAK=$(stream_peak "$S3/rm.log")
log "  over_peak=$PEAK"
check "one byte over the cap fails even when the command exits 0" [ "$WATCH_RC" -eq 1 ]
check "the extra byte is not returned" [ ! -s "$LAB/out/stdout" ]
check "the report names the 4096-byte stdout cap" grep -q "stdout exceeded the 4096-byte cap" "$LAB/out/stderr"
check "buffer held cap+1 bytes" [ "$PEAK" -eq 4097 ]
check "over-cap folder is gone" [ "$(dir_count "$S3/tmp" 'fm-blip-retry.*')" -eq 0 ]

cat > "$S3/bin/over-blip" <<'SH'
#!/bin/bash
n=$(cat "$BLIP_COUNT")
printf '%s\n' "$((n + 1))" > "$BLIP_COUNT"
# More than 4096 bytes of text that would otherwise be a transient blip.
python3 -c 'import sys; sys.stdout.write(("connection refused\n"*400)[:5000])'
exit 1
SH
chmod +x "$S3/bin/over-blip"
printf '0\n' > "$S3/over.count"
BLIP_COUNT=$S3/over.count
FM_BLIP_RETRY_BASE_SECS=1
FM_BLIP_RETRY_CAP_SECS=8
FM_BLIP_RETRY_BUDGET_SECS=30
: > "$S3/rm.log"
START=$(date +%s)
run_watched "$S3/tmp" 5000 8 \
  env -i \
    HOME="${HOME:-/}" \
    PATH="$S3/bin:$LAB/bin:$ORIG_PATH" \
    TMPDIR="$S3/tmp" \
    FM_BLIP_RM_LOG="$S3/rm.log" \
    FM_BLIP_RETRY_MAX_OUTPUT_BYTES=4096 \
    FM_BLIP_RETRY_BASE_SECS=1 \
    FM_BLIP_RETRY_CAP_SECS=8 \
    FM_BLIP_RETRY_BUDGET_SECS=30 \
    BLIP_COUNT="$S3/over.count" \
    USER="${USER:-fm}" \
    LANG=C \
    /bin/bash --noprofile --norc -c '. "$1"; fm_blip_retry "$2"' _ "$LIB" "$S3/bin/over-blip"
END=$(date +%s)
summarize_io "$LAB/out/stdout" "$LAB/out/stderr" "$S3/rm.log" "$S3/tmp"
log "  over_blip_attempts=$(cat "$S3/over.count") elapsed=$((END - START))s"
check "an over-cap transient blip fails" [ "$WATCH_RC" -eq 1 ]
check "an over-cap transient blip is not retried" [ "$(cat "$S3/over.count")" -eq 1 ]
check "an over-cap transient blip does not sit through a retry backoff" [ $((END - START)) -lt 3 ]
check "truncated blip text is not returned" [ ! -s "$LAB/out/stdout" ]

cat > "$S3/bin/under-blip" <<'SH'
#!/bin/bash
n=$(cat "$BLIP_COUNT")
n=$((n + 1))
printf '%s\n' "$n" > "$BLIP_COUNT"
if [ "$n" -eq 1 ]; then
  printf 'connection refused\n' >&2
  exit 1
fi
printf 'ready\n'
SH
chmod +x "$S3/bin/under-blip"
printf '0\n' > "$S3/under.count"
: > "$S3/rm.log"
START=$(date +%s)
run_watched "$S3/tmp" 4096 15 \
  env -i \
    HOME="${HOME:-/}" \
    PATH="$S3/bin:$LAB/bin:$ORIG_PATH" \
    TMPDIR="$S3/tmp" \
    FM_BLIP_RM_LOG="$S3/rm.log" \
    FM_BLIP_RETRY_MAX_OUTPUT_BYTES=4096 \
    FM_BLIP_RETRY_BASE_SECS=1 \
    FM_BLIP_RETRY_CAP_SECS=8 \
    FM_BLIP_RETRY_BUDGET_SECS=30 \
    BLIP_COUNT="$S3/under.count" \
    USER="${USER:-fm}" \
    LANG=C \
    /bin/bash --noprofile --norc -c '. "$1"; fm_blip_retry "$2"' _ "$LIB" "$S3/bin/under-blip"
END=$(date +%s)
summarize_io "$LAB/out/stdout" "$LAB/out/stderr" "$S3/rm.log" "$S3/tmp"
log "  under_blip_attempts=$(cat "$S3/under.count") elapsed=$((END - START))s"
check "a short transient blip recovers" [ "$WATCH_RC" -eq 0 ]
check "a short transient blip is attempted twice" [ "$(cat "$S3/under.count")" -eq 2 ]
check "the recovered stdout is the success text" grep -qx ready "$LAB/out/stdout"
check "the recovered call waited about one second" [ $((END - START)) -ge 1 ]

: > "$S3/rm.log"
run_watched "$S3/tmp" 100 10 \
  env -i \
    HOME="${HOME:-/}" PATH="$LAB/bin:$ORIG_PATH" TMPDIR="$S3/tmp" \
    FM_BLIP_RM_LOG="$S3/rm.log" LANG=C USER="${USER:-fm}" \
    /bin/bash --noprofile --norc -c '. "$1"; fm_blip_retry /bin/bash -c "exit 7"' _ "$LIB"
log "  exit7_rc=$WATCH_RC"
check "a command status under the cap is preserved" [ "$WATCH_RC" -eq 7 ]
check "exit status call leaves no folder" [ "$(dir_count "$S3/tmp" 'fm-blip-retry.*')" -eq 0 ]
scenario_end

# --- scenario 4: INT stops the caller ---
scenario_begin "interrupt removes the folder and stops the calling script"
S4=$LAB/s4
mkdir -p "$S4/tmp"
: > "$S4/out"
: > "$S4/err"
: > "$S4/rm.log"
set -m
env -i \
  HOME="${HOME:-/}" \
  PATH="$LAB/bin:$ORIG_PATH" \
  TMPDIR="$S4/tmp" \
  FM_BLIP_RM_LOG="$S4/rm.log" \
  LANG=C USER="${USER:-fm}" \
  /bin/bash --noprofile --norc -c '. "$1"; fm_blip_retry /bin/sleep 30 || true; echo carried-on' _ "$LIB" \
  >"$S4/out" 2>"$S4/err" &
S4_PID=$!
set +m
i=0
while ! find "$S4/tmp" -maxdepth 1 -type d -name 'fm-blip-retry.*.*' -print | grep -q .; do
  i=$((i + 1))
  if [ "$i" -gt 50 ]; then
    log "  FAIL: interrupt target never created a buffer folder"
    FAILS=$((FAILS + 1))
    break
  fi
  sleep 0.1
done
sleep 0.2
kill -INT -- "-$S4_PID" 2>/dev/null || kill -INT "$S4_PID" 2>/dev/null || true
S4_RC=0
wait "$S4_PID" 2>/dev/null || S4_RC=$?
sleep 0.2
log "  int_rc=$S4_RC"
log "  int_stdout=$(head -c 200 "$S4/out" | tr '\n' '|')"
log "  int_stderr=$(head -c 200 "$S4/err" | tr '\n' '|')"
log "  int_leftovers=$(find "$S4/tmp" -name 'fm-blip-retry*' -print | tr '\n' ' ')"
check "the calling script ends on the interrupt" [ "$S4_RC" -eq 130 ]
check "the calling script does not continue after the interrupt" no_grep carried-on "$S4/out"
check "the interrupt removes the buffer folder" [ "$(dir_count "$S4/tmp" 'fm-blip-retry.*')" -eq 0 ]
scenario_end

# --- scenario 5: TERM/timeout, KILL, selective sweep ---
scenario_begin "a caller timeout or hard kill leaves a folder the next call sweeps, and old names stay"
S5=$LAB/s5
mkdir -p "$S5/tmp"
write_ssh "$LAB/bin/ssh-hang" 'printf "hang\n" >> "$SSH_COUNT"
exec /bin/sleep 60'
: > "$S5/count"
: > "$S5/rm.log"
# shellcheck disable=SC1090
. "$TIMEOUT_LIB"
log "  timeout_mechanism=$(fm_timeout_mechanism)"
set +u
export TMPDIR=$S5/tmp FM_BLIP_RM_LOG=$S5/rm.log
export PATH="$LAB/bin:$ORIG_PATH"
T0=$(date +%s)
set +e
env -i \
  HOME="${HOME:-/}" \
  PATH="$LAB/bin:$ORIG_PATH" \
  TMPDIR="$S5/tmp" \
  FM_HOME="$LAB/home" \
  FM_SSH_BIN="$LAB/bin/ssh-hang" \
  FM_BLIP_READ=1 \
  FM_BLIP_RM_LOG="$S5/rm.log" \
  SSH_COUNT="$S5/count" \
  USER="${USER:-fm}" \
  LOGNAME="${LOGNAME:-fm}" \
  LANG=C \
  /bin/bash --noprofile --norc -c '. "$1"; fm_run_timed 1 "$2" leak-1 fm-remote-file.sh get state/home-summary.json' \
  _ "$TIMEOUT_LIB" "$ON" >"$S5/tout" 2>"$S5/terr"
T_RC=$?
T1=$(date +%s)
log "  timeout_rc=$T_RC elapsed=$((T1 - T0))s"
log "  timeout_stderr=$(head -c 300 "$S5/terr" | tr '\n' '|')"
log "  timeout_leftovers=$(find "$S5/tmp" -name 'fm-blip-retry*' -print | tr '\n' ' ')"
log "  hang_attempts=$(wc -l < "$S5/count" | tr -d ' ')"
check "the one-second caller timeout returns 124" [ "$T_RC" -eq 124 ]
check "the timeout returns in a few seconds" [ $((T1 - T0)) -lt 8 ]
TIMEOUT_LEFT=$(find "$S5/tmp" -maxdepth 1 -type d -name 'fm-blip-retry.*.*' -print | head -1)
log "  timeout_folder=${TIMEOUT_LEFT:-none}"
if [ -n "$TIMEOUT_LEFT" ]; then
  TIMEOUT_PID=${TIMEOUT_LEFT##*/fm-blip-retry.}
  TIMEOUT_PID=${TIMEOUT_PID%%.*}
  if kill -0 "$TIMEOUT_PID" 2>/dev/null; then
    log "  FAIL: timed-out creator $TIMEOUT_PID is still running"
    FAILS=$((FAILS + 1))
  else
    log "  timed-out creator $TIMEOUT_PID is dead"
  fi
else
  log "  trap removed the folder before the follow-up sweep"
fi
mkdir -p "$S5/tmp/fm-blip-retry.OLDNAME"
echo old-timeout-marker > "$S5/tmp/fm-blip-retry.OLDNAME/marker"
env -i HOME="${HOME:-/}" PATH="$LAB/bin:$ORIG_PATH" TMPDIR="$S5/tmp" \
  FM_BLIP_RM_LOG="$S5/rm.log" LANG=C USER="${USER:-fm}" \
  /bin/bash --noprofile --norc -c 'echo $$ > "$2"; . "$1"; fm_blip_retry /usr/bin/true' \
  _ "$LIB" "$S5/self.pid" >"$S5/next.out" 2>"$S5/next.err"
NEXT_TIMEOUT_RC=$?
log "  timeout_followup_rc=$NEXT_TIMEOUT_RC self=$(cat "$S5/self.pid" 2>/dev/null) leftovers=$(find "$S5/tmp" -name 'fm-blip-retry*' -print | tr '\n' ' ')"
check "the next call succeeds after a timeout" [ "$NEXT_TIMEOUT_RC" -eq 0 ]
if [ -n "${TIMEOUT_LEFT:-}" ] && [ "$(cat "$S5/self.pid" 2>/dev/null)" = "${TIMEOUT_PID:-}" ]; then
  log "  note: follow-up reused the dead creator pid, so the sweep correctly kept that folder"
else
  check "the next call removes the timed-out buffer folder" [ "$(dir_count "$S5/tmp" 'fm-blip-retry.*.*')" -eq 0 ]
fi
check "the timeout sweep leaves an old-format folder" [ "$(cat "$S5/tmp/fm-blip-retry.OLDNAME/marker")" = old-timeout-marker ]

# Hard kill leaves the folder; the next call sweeps only a dead creator.
S5K=$LAB/s5k
mkdir -p "$S5K/tmp"
: > "$S5K/out"
: > "$S5K/err"
set -m
env -i HOME="${HOME:-/}" PATH="$LAB/bin:$ORIG_PATH" TMPDIR="$S5K/tmp" LANG=C USER="${USER:-fm}" \
  /bin/bash --noprofile --norc -c '. "$1"; fm_blip_retry /bin/sleep 60' _ "$LIB" \
  >"$S5K/out" 2>"$S5K/err" &
S5_PID=$!
set +m
i=0
while ! find "$S5K/tmp" -maxdepth 1 -type d -name "fm-blip-retry.$S5_PID.*" -print | grep -q .; do
  i=$((i + 1))
  if [ "$i" -gt 50 ]; then
    log "  FAIL: killed call never created a buffer folder"
    FAILS=$((FAILS + 1))
    break
  fi
  sleep 0.1
done
kill -KILL -- "-$S5_PID" 2>/dev/null || kill -KILL "$S5_PID" 2>/dev/null || true
wait "$S5_PID" 2>/dev/null || true
sleep 0.2
KILLED=$(find "$S5K/tmp" -maxdepth 1 -type d -name "fm-blip-retry.$S5_PID.*" -print | head -1)
log "  killed_folder=${KILLED:-missing}"
check "a hard kill leaves the buffer folder" [ -d "${KILLED:-/nonexistent-blip-folder}" ]
# Plant the folders the next call must not touch, plus a dead one with real bytes.
dead=$(dead_pid) || { log "  FAIL: no unused sentinel pid"; FAILS=$((FAILS + 1)); dead=4294967294; }
mkdir -p "$S5K/tmp/fm-blip-retry.OLDNAME"
echo old-format-marker > "$S5K/tmp/fm-blip-retry.OLDNAME/marker"
mkdir -p "$S5K/tmp/fm-blip-retry.nope.extra"
echo not-a-pid > "$S5K/tmp/fm-blip-retry.nope.extra/marker"
mkdir -p "$S5K/tmp/canary-dir"
echo canary-content > "$S5K/tmp/canary-dir/file"
ln -s "$S5K/tmp/canary-dir" "$S5K/tmp/fm-blip-retry.$dead.dlink"
mkdir -p "$S5K/tmp/fm-blip-retry.$$.keep"
echo live-shell > "$S5K/tmp/fm-blip-retry.$$.keep/marker"
mkdir -p "$S5K/tmp/fm-blip-retry.$dead.bytes"
head -c 8388608 /dev/zero > "$S5K/tmp/fm-blip-retry.$dead.bytes/blob"
BEFORE_BYTES=$(du -sk "$S5K/tmp" | awk '{print $1}')
log "  before_sweep_kb=$BEFORE_BYTES"
: > "$S5K/rm.log"
env -i HOME="${HOME:-/}" PATH="$LAB/bin:$ORIG_PATH" TMPDIR="$S5K/tmp" \
  FM_BLIP_RM_LOG="$S5K/rm.log" LANG=C USER="${USER:-fm}" \
  /bin/bash --noprofile --norc -c '. "$1"; fm_blip_retry /usr/bin/true' _ "$LIB" >"$S5K/next.out" 2>"$S5K/next.err"
NEXT_RC=$?
AFTER_BYTES=$(du -sk "$S5K/tmp" | awk '{print $1}')
log "  next_rc=$NEXT_RC after_sweep_kb=$AFTER_BYTES"
log "  after_leftovers=$(find "$S5K/tmp" -name 'fm-blip-retry*' -print | tr '\n' ' ')"
check "the follow-up call succeeds" [ "$NEXT_RC" -eq 0 ]
check "the killed call folder is gone after the next call" [ ! -d "$KILLED" ]
check "the dead creator's byte blob is gone" [ ! -d "$S5K/tmp/fm-blip-retry.$dead.bytes" ]
check "the sweep reclaimed the dead blob's space" [ "$AFTER_BYTES" -lt "$BEFORE_BYTES" ]
check "old-format name is untouched" [ "$(cat "$S5K/tmp/fm-blip-retry.OLDNAME/marker")" = old-format-marker ]
check "a non-numeric name is untouched" [ "$(cat "$S5K/tmp/fm-blip-retry.nope.extra/marker")" = not-a-pid ]
check "a live shell folder is kept" [ "$(cat "$S5K/tmp/fm-blip-retry.$$.keep/marker")" = live-shell ]
check "a symlink is not removed" [ -L "$S5K/tmp/fm-blip-retry.$dead.dlink" ]
check "the symlink target is intact" [ "$(cat "$S5K/tmp/canary-dir/file")" = canary-content ]

# Direct TERM, with no following KILL, runs the trap and removes the folder.
S5T=$LAB/s5t
mkdir -p "$S5T/tmp"
set -m
env -i HOME="${HOME:-/}" PATH="$LAB/bin:$ORIG_PATH" TMPDIR="$S5T/tmp" LANG=C USER="${USER:-fm}" \
  /bin/bash --noprofile --norc -c '. "$1"; fm_blip_retry /bin/sleep 60' _ "$LIB" \
  >"$S5T/out" 2>"$S5T/err" &
S5T_PID=$!
set +m
i=0
while ! find "$S5T/tmp" -maxdepth 1 -type d -name "fm-blip-retry.$S5T_PID.*" -print | grep -q .; do
  i=$((i + 1))
  [ "$i" -le 50 ] || break
  sleep 0.1
done
kill -TERM -- "-$S5T_PID" 2>/dev/null || kill -TERM "$S5T_PID" 2>/dev/null || true
TERM_RC=0
wait "$S5T_PID" 2>/dev/null || TERM_RC=$?
sleep 0.2
log "  term_rc=$TERM_RC leftovers=$(find "$S5T/tmp" -name 'fm-blip-retry*' -print | tr '\n' ' ')"
check "TERM ends the call with status 143" [ "$TERM_RC" -eq 143 ]
check "TERM with no following KILL removes the buffer folder" [ "$(dir_count "$S5T/tmp" 'fm-blip-retry.*')" -eq 0 ]

# HUP removes the folder and reports 129.
S5H=$LAB/s5h
mkdir -p "$S5H/tmp"
set -m
env -i HOME="${HOME:-/}" PATH="$LAB/bin:$ORIG_PATH" TMPDIR="$S5H/tmp" LANG=C USER="${USER:-fm}" \
  /bin/bash --noprofile --norc -c '. "$1"; fm_blip_retry /bin/sleep 60' _ "$LIB" \
  >"$S5H/out" 2>"$S5H/err" &
S5H_PID=$!
set +m
i=0
while ! find "$S5H/tmp" -maxdepth 1 -type d -name "fm-blip-retry.$S5H_PID.*" -print | grep -q .; do
  i=$((i + 1))
  [ "$i" -le 50 ] || break
  sleep 0.1
done
kill -HUP -- "-$S5H_PID" 2>/dev/null || kill -HUP "$S5H_PID" 2>/dev/null || true
H_RC=0
wait "$S5H_PID" 2>/dev/null || H_RC=$?
sleep 0.2
log "  hup_rc=$H_RC leftovers=$(find "$S5H/tmp" -name 'fm-blip-retry*' -print | tr '\n' ' ')"
check "HUP ends the call with status 129" [ "$H_RC" -eq 129 ]
check "HUP removes the buffer folder" [ "$(dir_count "$S5H/tmp" 'fm-blip-retry.*')" -eq 0 ]
scenario_end

# --- scenario 6: caller trap survives, including real fm-on stdin cleanup ---
scenario_begin "caller trap and fm-on stdin cleanup survive the retry subshell"
S6=$LAB/s6
mkdir -p "$S6/tmp"
: > "$S6/rm.log"
env -i HOME="${HOME:-/}" PATH="$LAB/bin:$ORIG_PATH" TMPDIR="$S6/tmp" \
  FM_BLIP_RM_LOG="$S6/rm.log" LANG=C USER="${USER:-fm}" \
  /bin/bash --noprofile --norc -c '
    trap "echo CALLER_TRAP_RAN" EXIT
    FM_BLIP_RETRY_DIR=sentinel
    . "$1"
    fm_blip_retry /usr/bin/true
    echo "DIR=${FM_BLIP_RETRY_DIR}"
    trap -p EXIT
  ' _ "$LIB" >"$S6/out" 2>"$S6/err"
S6_RC=$?
log "  lib_rc=$S6_RC"
log "  lib_stdout=$(tr '\n' '|' < "$S6/out")"
check "library call succeeds" [ "$S6_RC" -eq 0 ]
check "the helper directory variable does not leak" grep -q 'DIR=sentinel' "$S6/out"
check "the caller EXIT trap is still the caller trap" grep -q 'CALLER_TRAP_RAN' "$S6/out"
check "the caller EXIT trap ran" grep -q '^CALLER_TRAP_RAN$' "$S6/out"
check "library call left no buffer folder" [ "$(dir_count "$S6/tmp" 'fm-blip-retry.*')" -eq 0 ]

write_ssh "$LAB/bin/ssh-stdin" 'cat > "$SSH_SAW"
printf "remote-ok\n"'
: > "$S6/saw"
: > "$S6/on.out"
: > "$S6/on.err"
printf 'hello-stdin' | env -i \
  HOME="${HOME:-/}" \
  PATH="$LAB/bin:$ORIG_PATH" \
  TMPDIR="$S6/tmp" \
  FM_HOME="$LAB/home" \
  FM_SSH_BIN="$LAB/bin/ssh-stdin" \
  FM_BLIP_READ=1 \
  SSH_SAW="$S6/saw" \
  USER="${USER:-fm}" \
  LOGNAME="${LOGNAME:-fm}" \
  LANG=C \
  /bin/bash --noprofile --norc "$ON" --stdin leak-1 fm-remote-file.sh get state/home-summary.json \
  >"$S6/on.out" 2>"$S6/on.err"
ON_RC=$?
log "  on_rc=$ON_RC"
log "  on_stdout=$(head -c 200 "$S6/on.out" | tr '\n' '|')"
log "  on_stderr=$(head -c 300 "$S6/on.err" | tr '\n' '|')"
log "  ssh_saw=$(cat "$S6/saw" 2>/dev/null | head -c 80)"
log "  stdin_leftovers=$(find "$S6/tmp" -name 'fm-on-stdin*' -o -name 'fm-blip-retry*' -print | tr '\n' ' ')"
check "fm-on read with stdin succeeds" [ "$ON_RC" -eq 0 ]
check "fm-on returns the remote stdout" grep -qx 'remote-ok' "$S6/on.out"
check "the remote command saw the stdin payload" [ "$(cat "$S6/saw")" = hello-stdin ]
check "fm-on removed its stdin spool" no_named "$S6/tmp" 'fm-on-stdin*'
check "fm-on left no retry buffer" no_named "$S6/tmp" 'fm-blip-retry*'
scenario_end

log ""
log "df_after=$(df -k /System/Volumes/Data | awk 'NR==2 {print $4}')"
log "driver_fails=$FAILS"
if [ "$FAILS" -eq 0 ]; then
  log "DRIVER pass"
  exit 0
fi
log "DRIVER fail"
exit 1
