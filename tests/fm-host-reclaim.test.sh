#!/usr/bin/env bash
# Behavioral coverage for bin/fm-host-reclaim.sh: the read-only report, the
# Treehouse pass against a real Treehouse pool in a temporary root (keep two
# idle copies, skip a claimed copy, prove each removal landed, clean and idle
# before Treehouse's destroy, and never hand it an unproved copy), and the
# Docker pass against a stub that records every call, so a volume, image or
# system prune would show.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

BASE_PATH=${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}
TMP_ROOT=$(fm_test_tmproot fm-host-reclaim)
RECLAIM="$ROOT/bin/fm-host-reclaim.sh"
FAKE=$(fm_fakebin "$TMP_ROOT")
DOCKER_LOG="$TMP_ROOT/docker.calls"
OUT=
RC=0

TREEHOUSE_BIN=$(command -v treehouse 2>/dev/null || true)
JQ_BIN=$(command -v jq 2>/dev/null || true)
GIT_BIN=$(command -v git 2>/dev/null || true)

# The stub prints "docker system df" rows in the real JSON-lines shape, and logs
# every call. FM_DOCKER_STUB_MODE=fail makes every call fail.
cat > "$FAKE/docker" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_DOCKER_STUB_LOG"
[ "${FM_DOCKER_STUB_MODE:-ok}" = fail ] && exit 1
case "$1 ${2:-}" in
  "system df")
    printf '%s\n' '{"Active":"1","Reclaimable":"0B (0%)","Size":"1.744GB","TotalCount":"1","Type":"Images"}'
    printf '%s\n' '{"Active":"0","Reclaimable":"1.24MB (100%)","Size":"1.24MB","TotalCount":"3","Type":"Containers"}'
    printf '%s\n' '{"Active":"0","Reclaimable":"4.04GB (100%)","Size":"4.04GB","TotalCount":"2","Type":"Local Volumes"}'
    printf '%s\n' '{"Active":"0","Reclaimable":"303.8MB","Size":"303.8MB","TotalCount":"9","Type":"Build Cache"}'
    ;;
  "container prune") printf 'Deleted Containers:\nabc\n\nTotal reclaimed space: 1.24MB\n' ;;
  "builder prune") printf 'Total:\t303.8MB\nTotal reclaimed space: 303.8MB\n' ;;
esac
exit 0
SH
chmod +x "$FAKE/docker"

# A treehouse wrapper that logs every destroy and then runs the real one, so a
# test can show which copies ever reached Treehouse's destroy.
WRAP="$TMP_ROOT/treehouse-wrap"
DESTROY_LOG="$TMP_ROOT/treehouse.destroys"
if [ -n "$TREEHOUSE_BIN" ]; then
  mkdir -p "$WRAP"
  cat > "$WRAP/treehouse" <<SH
#!/usr/bin/env bash
[ "\${1:-}" = destroy ] && printf '%s\n' "\$*" >> "$DESTROY_LOG"
exec "$TREEHOUSE_BIN" "\$@"
SH
  chmod +x "$WRAP/treehouse"
fi

# path_with <dir>...: the base path plus the named tool folders, fake first.
path_with() {
  local p=$FAKE d
  for d in "$@"; do
    [ -n "$d" ] && p="$p:$(dirname "$d")"
  done
  printf '%s\n' "$p:$BASE_PATH"
}

run_reclaim() {  # <home> <path> <args...>
  local home=$1 path=$2
  shift 2
  OUT=$(env -u TREEHOUSE_ROOT HOME="$home" PATH="$path" FM_DOCKER_STUB_LOG="$DOCKER_LOG" \
    FM_RECLAIM_NO_MISTAKES_DIR="$home/nm" bash "$RECLAIM" "$@" 2>&1)
  RC=$?
}

# make_pool <case-dir> <slots>: a project with an origin and a real Treehouse
# pool of <slots> idle copies under <case-dir>/home. The project ignores *.log.
# Prints the pool folder.
make_pool() {
  local dir=$1 n=$2 i p first=
  mkdir -p "$dir/home/nm"
  fm_git_init_commit "$dir/repo"
  printf '*.log\n' > "$dir/repo/.gitignore"
  git -C "$dir/repo" add .gitignore
  git -C "$dir/repo" -c user.name=t -c user.email=t@t commit -qm ignore
  fm_git_add_origin "$dir/repo" "$dir/origin.git"
  for i in $(seq 1 "$n"); do
    (cd "$dir/repo" && HOME="$dir/home" treehouse get --lease --root "$dir/home" >/dev/null 2>&1) \
      || fail "treehouse could not lease copy $i"
  done
  while IFS= read -r p; do
    [ -n "$first" ] || first=$p
    HOME="$dir/home" treehouse return "$p" --root "$dir/home" >/dev/null 2>&1 \
      || fail "treehouse could not return $p"
  done < <(cd "$dir/repo" && HOME="$dir/home" treehouse status --json --root "$dir/home" 2>/dev/null | jq -r '.[].path')
  [ -n "$first" ] || fail "treehouse made no copies"
  dirname "$(dirname "$first")"
}

needs_treehouse() {  # <test-name>
  if [ -z "$TREEHOUSE_BIN" ] || [ -z "$JQ_BIN" ]; then
    pass "$1 (skipped: treehouse or jq is not installed on this host)"
    return 1
  fi
  return 0
}

test_usage_and_help() {
  run_reclaim "$TMP_ROOT" "$(path_with "$JQ_BIN")" --help
  [ "$RC" -eq 0 ] || fail "--help exited $RC"
  case "$OUT" in *"fm-host-reclaim.sh apply"*) ;; *) fail "--help did not print the usage: $OUT" ;; esac
  run_reclaim "$TMP_ROOT" "$(path_with "$JQ_BIN")" prune
  [ "$RC" -eq 2 ] || fail "an unknown mode exited $RC, not 2"
  run_reclaim "$TMP_ROOT" "$(path_with "$JQ_BIN")" report extra
  [ "$RC" -eq 2 ] || fail "an extra argument exited $RC, not 2"
  [ ! -s "$DOCKER_LOG" ] || fail "a usage error still called docker: $(cat "$DOCKER_LOG")"
  pass "help prints the usage and a usage error exits 2 before any probe"
}

test_report_reads_docker_and_changes_nothing() {
  local dir="$TMP_ROOT/docker-report"
  mkdir -p "$dir/nm"
  : > "$DOCKER_LOG"
  run_reclaim "$dir" "$(path_with "$JQ_BIN")"
  [ "$RC" -eq 0 ] || fail "report exited $RC: $OUT"
  printf '%s\n' "$OUT" | grep -qx 'reclaim area=docker state=ok images=0B containers=1.24MB build_cache=303.8MB volumes=4.04GB' \
    || fail "report did not print Docker's own reclaimable figures: $OUT"
  printf '%s\n' "$OUT" | grep -q '^reclaim area=treehouse state=absent ' || fail "a host with no pools did not read absent: $OUT"
  printf '%s\n' "$OUT" | grep -q '^reclaim area=no_mistakes state=ok bytes=[0-9]' || fail "no-mistakes size missing: $OUT"
  if grep -qv '^system df' "$DOCKER_LOG"; then
    fail "report made a Docker call other than system df: $(cat "$DOCKER_LOG")"
  fi
  pass "report prints Docker's reclaimable figures and makes no change"
}

test_docker_failure_reads_unknown() {
  local dir="$TMP_ROOT/docker-fail"
  mkdir -p "$dir/nm"
  : > "$DOCKER_LOG"
  FM_DOCKER_STUB_MODE=fail run_reclaim "$dir" "$(path_with "$JQ_BIN")"
  [ "$RC" -eq 0 ] || fail "report exited $RC: $OUT"
  printf '%s\n' "$OUT" | grep -q '^reclaim area=docker state=unknown ' || fail "a failed Docker probe did not read unknown: $OUT"
  FM_DOCKER_STUB_MODE=fail run_reclaim "$dir" "$(path_with "$JQ_BIN")" apply
  printf '%s\n' "$OUT" | grep -qx 'kept area=docker what=all reason=docker_unavailable' \
    || fail "apply did not report Docker as unavailable: $OUT"
  if grep -q prune "$DOCKER_LOG"; then
    fail "apply pruned while Docker was unavailable: $(cat "$DOCKER_LOG")"
  fi
  pass "a failed Docker probe reads unknown and apply prunes nothing"
}

test_apply_prunes_only_stopped_containers_and_build_cache() {
  local dir="$TMP_ROOT/docker-apply"
  mkdir -p "$dir/nm"
  : > "$DOCKER_LOG"
  run_reclaim "$dir" "$(path_with "$JQ_BIN")" apply
  [ "$RC" -eq 0 ] || fail "apply exited $RC: $OUT"
  printf '%s\n' "$OUT" | grep -qx 'removed area=docker what=containers reclaimed=1.24MB' || fail "no container prune line: $OUT"
  printf '%s\n' "$OUT" | grep -qx 'removed area=docker what=build_cache reclaimed=303.8MB' || fail "no build cache line: $OUT"
  grep -qx 'container prune -f' "$DOCKER_LOG" || fail "stopped containers were not pruned: $(cat "$DOCKER_LOG")"
  grep -qx 'builder prune -f' "$DOCKER_LOG" || fail "build cache was not pruned: $(cat "$DOCKER_LOG")"
  # Every call must be one of the four the plan allows, so any volume, image or
  # system prune, or an --all flag, fails here.
  if grep -vxE 'info|system df --format \{\{json \.\}\}|container prune -f|builder prune -f' "$DOCKER_LOG"; then
    fail "apply touched more than stopped containers and build cache: $(cat "$DOCKER_LOG")"
  fi
  pass "apply prunes stopped containers and build cache and never volumes or images"
}

test_report_counts_idle_copies_and_removes_none() {
  needs_treehouse "report counts idle copies and removes none" || return 0
  local dir="$TMP_ROOT/th-report" pool i
  pool=$(make_pool "$dir" 4)
  run_reclaim "$dir/home" "$(path_with "$TREEHOUSE_BIN" "$JQ_BIN" "$GIT_BIN")"
  [ "$RC" -eq 0 ] || fail "report exited $RC: $OUT"
  printf '%s\n' "$OUT" | grep -qx "reclaim area=treehouse_pool pool=$pool state=ok slots=4 idle=4 over_keep=2" \
    || fail "the pool line did not count four idle copies, two over the keep: $OUT"
  printf '%s\n' "$OUT" | grep -q '^reclaim area=treehouse state=ok pools=1 slots=4 idle=4 over_keep=2 bytes=[0-9]' \
    || fail "the treehouse total is wrong: $OUT"
  for i in 1 2 3 4; do
    [ -d "$pool/$i" ] || fail "report removed copy $i"
  done
  pass "report counts idle copies and removes none"
}

test_apply_keeps_two_idle_copies_and_skips_claims_and_refusals() {
  needs_treehouse "apply keeps two idle copies and skips claims and refusals" || return 0
  local dir="$TMP_ROOT/th-apply" pool
  pool=$(make_pool "$dir" 6)
  # Copy 3 is claimed by a Firstmate task, copy 4 holds only an ignored file,
  # copy 5 has a clean commit no remote has, and copy 6 is dirty: only copy 4
  # is safe to remove.
  printf 'task=t1\n' > "$pool/3/.fm-slot-owner"
  printf 'log\n' > "$pool/4/repo/build.log"
  "$GIT_BIN" -C "$pool/5/repo" -c user.email=t@t -c user.name=t commit -q --allow-empty -m unlanded
  printf 'u\n' > "$pool/6/repo/u.txt"
  : > "$DESTROY_LOG"
  run_reclaim "$dir/home" "$WRAP:$(path_with "$TREEHOUSE_BIN" "$JQ_BIN" "$GIT_BIN")" apply
  [ "$RC" -eq 0 ] || fail "apply exited $RC: $OUT"
  printf '%s\n' "$OUT" | grep -qx "removed area=treehouse path=$pool/4/repo forced_by=treehouse" \
    || fail "copy 4, with only an ignored file, was not removed as forced by Treehouse: $OUT"
  printf '%s\n' "$OUT" | grep -qx "kept area=treehouse path=$pool/5/repo reason=not_landed" \
    || fail "the copy whose HEAD is not on the origin was not kept as not landed: $OUT"
  if grep -q "$pool/5/repo" "$DESTROY_LOG"; then
    fail "the unlanded copy reached treehouse destroy: $(cat "$DESTROY_LOG")"
  fi
  [ ! -e "$pool/4/repo" ] || fail "copy 4 is still on disk"
  [ -d "$pool/1/repo" ] && [ -d "$pool/2/repo" ] || fail "a kept idle copy was removed"
  [ -f "$pool/3/.fm-slot-owner" ] && [ -d "$pool/3/repo" ] || fail "the claimed copy was touched"
  "$GIT_BIN" -C "$pool/5/repo" log -1 --format=%s | grep -qx unlanded || fail "the unlanded commit was lost"
  [ -f "$pool/6/repo/u.txt" ] || fail "the dirty copy's file was lost"
  if printf '%s\n' "$OUT" | grep -qE "path=$pool/(1|2|3|6)/"; then
    fail "apply acted on a kept, claimed or dirty copy: $OUT"
  fi
  printf '%s\n' "$OUT" | grep -qx "reclaim area=treehouse_pool pool=$pool state=ok slots=5 idle=3 over_keep=1" \
    || fail "the report after apply is wrong: $OUT"
  pass "apply keeps two idle copies and skips claims and refusals"
}

test_apply_keeps_a_copy_whose_remote_cannot_be_read() {
  needs_treehouse "apply keeps a copy whose remote cannot be read" || return 0
  local dir="$TMP_ROOT/th-unreadable" pool
  pool=$(make_pool "$dir" 3)
  mv "$dir/origin.git" "$dir/origin.gone"
  : > "$DESTROY_LOG"
  run_reclaim "$dir/home" "$WRAP:$(path_with "$TREEHOUSE_BIN" "$JQ_BIN" "$GIT_BIN")" apply
  [ "$RC" -eq 0 ] || fail "apply exited $RC: $OUT"
  printf '%s\n' "$OUT" | grep -qx "kept area=treehouse path=$pool/3/repo reason=remote_unreadable" \
    || fail "the copy with an unreadable remote was not kept: $OUT"
  [ -d "$pool/3/repo" ] || fail "the copy with an unreadable remote was removed"
  [ ! -s "$DESTROY_LOG" ] || fail "a copy reached treehouse destroy without a readable remote: $(cat "$DESTROY_LOG")"
  pass "apply keeps a copy whose remote cannot be read"
}

test_missing_treehouse_reads_unknown() {
  [ -n "$JQ_BIN" ] || { pass "a missing treehouse reads unknown (skipped: jq is not installed)"; return 0; }
  local dir="$TMP_ROOT/th-missing"
  mkdir -p "$dir/.treehouse/pool-1/1/repo" "$dir/nm"
  printf '{}\n' > "$dir/.treehouse/pool-1/treehouse-state.json"
  run_reclaim "$dir" "$(path_with "$JQ_BIN")" apply
  [ "$RC" -eq 0 ] || fail "apply exited $RC: $OUT"
  printf '%s\n' "$OUT" | grep -q '^reclaim area=treehouse state=unknown .*reason=tool_missing$' \
    || fail "a host with pools and no treehouse did not read unknown: $OUT"
  [ -d "$dir/.treehouse/pool-1/1/repo" ] || fail "a copy was removed without treehouse"
  pass "a missing treehouse reads unknown and removes nothing"
}

fm_test_run \
  test_usage_and_help \
  test_report_reads_docker_and_changes_nothing \
  test_docker_failure_reads_unknown \
  test_apply_prunes_only_stopped_containers_and_build_cache \
  test_report_counts_idle_copies_and_removes_none \
  test_apply_keeps_two_idle_copies_and_skips_claims_and_refusals \
  test_apply_keeps_a_copy_whose_remote_cannot_be_read \
  test_missing_treehouse_reads_unknown
