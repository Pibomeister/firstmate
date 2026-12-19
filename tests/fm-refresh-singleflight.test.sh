#!/usr/bin/env bash
# Public publisher/observer overlap contracts. The slow external boundary records
# producer entries; independent concurrent callers must share one observation.
set -u
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
TMP_ROOT=$(fm_test_tmproot fm-refresh-singleflight)
FAKEBIN=$(fm_fakebin "$TMP_ROOT")
printf '#!/usr/bin/env bash\nexit 1\n' > "$FAKEBIN/quota-axi"
printf '#!/usr/bin/env bash\nexit 1\n' > "$FAKEBIN/no-mistakes"
chmod +x "$FAKEBIN/quota-axi" "$FAKEBIN/no-mistakes"
export PATH="$FAKEBIN:$PATH"
export FM_ROOT_OVERRIDE="$ROOT"

make_flight_home() {
  mkdir -p "$1/state" "$1/data" "$1/config" "$1/projects"
  printf '## In flight\n\n## Queued\n\n## Done\n' > "$1/data/backlog.md"
}

mirror_bin() {
  mkdir -p "$1/bin"
  python3 - "$ROOT/bin" "$1/bin" <<'PY'
import os
import sys
for entry in os.scandir(sys.argv[1]):
    os.symlink(entry.path, os.path.join(sys.argv[2], entry.name))
PY
}

wait_for_entry() {
  local i=0
  while [ ! -s "$1" ] && [ "$i" -lt 200 ]; do sleep 0.05; i=$((i + 1)); done
  [ -s "$1" ] || fail "producer never entered its controlled boundary"
}

test_heartbeat_entrypoint_coalesces() {
  local fixture_home="$TMP_ROOT/heartbeat" producer="$TMP_ROOT/snapshot" first second
  make_flight_home "$fixture_home"
  cat > "$producer" <<'SH'
#!/usr/bin/env bash
printf 'entry\n' >> "$FM_HOME/entries"
sleep 2
printf '{"schema":"fm-fleet-snapshot.v1","tasks":[]}\n'
SH
  chmod +x "$producer"
  FM_HOME="$fixture_home" FM_HEARTBEAT_SNAPSHOT_SCRIPT="$producer" "$ROOT/bin/fm-heartbeat.sh" --write &
  first=$!
  wait_for_entry "$fixture_home/entries"
  FM_HOME="$fixture_home" FM_HEARTBEAT_SNAPSHOT_SCRIPT="$producer" "$ROOT/bin/fm-heartbeat.sh" --write &
  second=$!
  wait "$second" || fail "overlapping heartbeat failed"
  wait "$first" || fail "first heartbeat failed"
  [ "$(wc -l < "$fixture_home/entries" | tr -d ' ')" = 1 ] || fail "overlapping heartbeat collectors stacked"
  jq -e '.schema == "fm-heartbeat.v1"' "$fixture_home/state/heartbeat.json" >/dev/null || fail "heartbeat was not published"
  pass "independent overlapping heartbeat callers collect once"
}

test_summary_entrypoint_coalesces() {
  local fixture_home="$TMP_ROOT/summary" mirror="$TMP_ROOT/summary-code" release="$TMP_ROOT/summary-release"
  local stage first second i=0
  make_flight_home "$fixture_home"
  stage="$fixture_home/state/.home-summary-stage.queued"
  mirror_bin "$mirror"
  rm "$mirror/bin/fm-fleet-snapshot.sh"
  # The first collection holds until released; later ones run straight through.
  cat > "$mirror/bin/fm-fleet-snapshot.sh" <<'SH'
#!/usr/bin/env bash
printf 'entry\n' >> "$FM_HOME/entries"
if [ "$(wc -l < "$FM_HOME/entries" | tr -d ' ')" -eq 1 ]; then
  read -r _ < "$FM_TEST_RELEASE"
fi
exec "$FM_TEST_REAL_SNAPSHOT" "$@"
SH
  chmod +x "$mirror/bin/fm-fleet-snapshot.sh"
  mkfifo "$release"
  export FM_TEST_REAL_SNAPSHOT="$ROOT/bin/fm-fleet-snapshot.sh" FM_TEST_RELEASE="$release"
  FM_HOME="$fixture_home" "$mirror/bin/fm-home-summary-refresh.sh" --best-effort &
  first=$!
  wait_for_entry "$fixture_home/entries"
  # A trigger arriving after collection began may carry a newer status, so it
  # must queue for its own pass rather than be absorbed by the stale one.
  FM_HOME="$fixture_home" FM_HOME_SUMMARY_STAGE_PATH="$stage" \
    "$mirror/bin/fm-home-summary-refresh.sh" --best-effort &
  second=$!
  until grep -q '^lock-wait' "$stage" 2>/dev/null; do
    if [ "$i" -ge 600 ]; then
      printf 'release\n' > "$release" &
      fail "a trigger arriving during collection did not queue behind it"
    fi
    sleep 0.05
    i=$((i + 1))
  done
  # Further triggers join the queued pass, which has not collected yet.
  FM_HOME="$fixture_home" "$mirror/bin/fm-home-summary-refresh.sh" --best-effort \
    || fail "a trigger joining the queued pass failed"
  FM_HOME="$fixture_home" "$mirror/bin/fm-home-summary-refresh.sh" --best-effort \
    || fail "a second trigger joining the queued pass failed"
  printf 'release\n' > "$release"
  wait "$second" || fail "queued summary failed"
  wait "$first" || fail "first summary failed"
  [ "$(wc -l < "$fixture_home/entries" | tr -d ' ')" = 2 ] \
    || fail "overlapping summaries collected $(wc -l < "$fixture_home/entries" | tr -d ' ') times, not one running and one queued pass"
  jq -e '.schema == "fm-secondmate-home-summary.v1"' "$fixture_home/state/home-summary.json" >/dev/null || fail "summary was not published"
  pass "overlapping summary triggers collect once more after the running pass, never per trigger"
}

test_summary_if_idle_try_does_not_take_the_queue_slot() {
  local fixture_home="$TMP_ROOT/summary-idle" mirror="$TMP_ROOT/summary-idle-code"
  local release="$TMP_ROOT/summary-idle-release" gate="$TMP_ROOT/summary-idle-gate"
  local idlebin="$TMP_ROOT/summary-idle-bin" stage first idle queued deadline
  make_flight_home "$fixture_home"
  stage="$fixture_home/state/.home-summary-stage.queued"
  mirror_bin "$mirror"
  rm "$mirror/bin/fm-fleet-snapshot.sh"
  cat > "$mirror/bin/fm-fleet-snapshot.sh" <<'SH'
#!/usr/bin/env bash
printf 'entry\n' >> "$FM_HOME/entries"
if [ "$(wc -l < "$FM_HOME/entries" | tr -d ' ')" -eq 1 ]; then
  read -r _ < "$FM_TEST_RELEASE"
fi
exec "$FM_TEST_REAL_SNAPSHOT" "$@"
SH
  chmod +x "$mirror/bin/fm-fleet-snapshot.sh"
  # The idle try's liveness probe of the running pass holds until released, so
  # the idle try stays between its admission and publication-lock attempts.
  mkdir -p "$idlebin"
  cat > "$idlebin/ps" <<'SH'
#!/usr/bin/env bash
prev=
for arg in "$@"; do
  if [ "$prev" = -p ] && [ "$arg" = "$(cat "$FM_TEST_HOLDER_PID_FILE" 2>/dev/null)" ]; then
    read -r _ < "$FM_TEST_IDLE_GATE"
  fi
  prev=$arg
done
exec /bin/ps "$@"
SH
  chmod +x "$idlebin/ps"
  mkfifo "$release" "$gate"
  export FM_TEST_REAL_SNAPSHOT="$ROOT/bin/fm-fleet-snapshot.sh" FM_TEST_RELEASE="$release"
  # Every process reads process start times through ps, so the holder's recorded
  # start time matches what the idle try's gated probe reads; a /proc record on
  # Linux would otherwise read as a reused pid and send the idle try to reclaim.
  FM_PROC_ROOT_OVERRIDE="$TMP_ROOT/no-proc" FM_HOME="$fixture_home" \
    "$mirror/bin/fm-home-summary-refresh.sh" --best-effort &
  first=$!
  wait_for_entry "$fixture_home/entries"
  PATH="$idlebin:$PATH" FM_PROC_ROOT_OVERRIDE="$TMP_ROOT/no-proc" \
    FM_TEST_HOLDER_PID_FILE="$fixture_home/state/.home-summary-refresh.lock/pid" \
    FM_TEST_IDLE_GATE="$gate" FM_HOME_SUMMARY_IF_IDLE=1 FM_HOME="$fixture_home" \
    "$mirror/bin/fm-home-summary-refresh.sh" --best-effort &
  idle=$!
  sleep 1
  # A trigger arriving while the idle try is still deciding must still queue.
  FM_PROC_ROOT_OVERRIDE="$TMP_ROOT/no-proc" FM_HOME="$fixture_home" FM_HOME_SUMMARY_STAGE_PATH="$stage" \
    "$mirror/bin/fm-home-summary-refresh.sh" --best-effort &
  queued=$!
  deadline=$((SECONDS + 60))
  until grep -q '^lock-wait' "$stage" 2>/dev/null; do
    if [ "$SECONDS" -ge "$deadline" ]; then
      printf 'release\n' > "$gate" &
      printf 'release\n' > "$release" &
      wait "$idle" "$first" "$queued" 2>/dev/null
      fail "an idle try took the waiting slot and absorbed a trigger that needed its own pass"
    fi
    sleep 0.05
  done
  printf 'release\n' > "$gate"
  wait "$idle" || fail "idle summary try failed"
  printf 'release\n' > "$release"
  wait "$queued" || fail "queued summary failed"
  wait "$first" || fail "first summary failed"
  [ "$(wc -l < "$fixture_home/entries" | tr -d ' ')" = 2 ] \
    || fail "summaries collected $(wc -l < "$fixture_home/entries" | tr -d ' ') times, not one running and one queued pass"
  pass "an idle summary try never stands in for a queued pass"
}

test_snapshot_entrypoint_shares_only_overlapping_results() {
  local fixture_home="$TMP_ROOT/observer" mirror="$TMP_ROOT/observer-code" first second i id
  # Keep all 217 rows fresh across the two passes even on a loaded host.
  # Expiry and detached refresh have their own bounded-window test.
  local -x FM_SNAPSHOT_REUSE_SECS=600 FM_SNAPSHOT_REUSE_MAX_SECS=600
  make_flight_home "$fixture_home"
  mirror_bin "$mirror"
  rm "$mirror/bin/fm-crew-state.sh"
  cat > "$mirror/bin/fm-crew-state.sh" <<'SH'
#!/usr/bin/env bash
printf 'entry\n' >> "$FM_HOME/entries"
[ "$1" != task ] || sleep 2
printf 'state: paused · source: status-log · fixture pause\n'
SH
  chmod +x "$mirror/bin/fm-crew-state.sh"
  printf 'kind=scout\nproject=fixture\n' > "$fixture_home/state/task.meta"
  printf 'paused: fixture pause\n' > "$fixture_home/state/task.status"
  # Historical/parked metadata remains in the accurate inventory. Overlap must
  # not multiply its current-state probes, even beyond one concurrency window.
  i=1
  while [ "$i" -le 216 ]; do
    printf -v id 'z-history-%03d' "$i"
    printf 'kind=scout\nproject=fixture\n' > "$fixture_home/state/$id.meta"
    printf 'paused: historical fixture pause\n' > "$fixture_home/state/$id.status"
    i=$((i + 1))
  done
  FM_HOME="$fixture_home" "$mirror/bin/fm-fleet-snapshot.sh" --json > "$fixture_home/first.json" &
  first=$!
  wait_for_entry "$fixture_home/entries"
  FM_HOME="$fixture_home" "$mirror/bin/fm-fleet-snapshot.sh" --json > "$fixture_home/second.json" &
  second=$!
  wait "$second" || fail "overlapping snapshot failed"
  wait "$first" || fail "first snapshot failed"
  [ "$(wc -l < "$fixture_home/entries" | tr -d ' ')" = 217 ] || fail "overlapping snapshots multiplied historical task observations"
  cmp "$fixture_home/first.json" "$fixture_home/second.json" || fail "overlapping readers did not receive the same complete observation"
  printf 'needs-decision [key=later]: a later observation\n' >> "$fixture_home/state/task.status"
  FM_HOME="$fixture_home" "$mirror/bin/fm-fleet-snapshot.sh" --json > "$fixture_home/later.json" || fail "later snapshot failed"
  # Only the task whose status changed is observed again; the 216 unchanged
  # tasks reuse their recent observation.
  [ "$(wc -l < "$fixture_home/entries" | tr -d ' ')" = 218 ] || fail "a later snapshot did not observe exactly the changed task again"
  jq -e '.tasks[0].hints.open_decisions | any(.key == "later")' "$fixture_home/later.json" >/dev/null || fail "later status change was hidden"
  [ "$(jq -r '.tasks[] | select(.id == "z-history-001") | .current_state.observed_at' "$fixture_home/later.json")" \
    = "$(jq -r '.tasks[] | select(.id == "z-history-001") | .current_state.observed_at' "$fixture_home/first.json")" ] \
    || fail "a reused observation did not keep the time it was read"
  FM_HOME="$fixture_home" FM_SNAPSHOT_REUSE_SECS=0 "$mirror/bin/fm-fleet-snapshot.sh" --json > "$fixture_home/off.json" || fail "reuse-off snapshot failed"
  [ "$(wc -l < "$fixture_home/entries" | tr -d ' ')" = 435 ] || fail "FM_SNAPSHOT_REUSE_SECS=0 did not observe every task again"
  pass "snapshot overlap shares one observation, later callers observe only changed tasks, and reuse can be turned off"
}

# The heartbeat ledger (--json) and the home-summary refresh
# (--secondmate-home-summary) both follow every status signal; the second mode
# must reuse the first mode's task observations rather than probe again, and an
# observation that hit its bound, an unknown state, or an endpoint probe that hit
# its bound is never kept for reuse.
test_snapshot_modes_reuse_task_observations() {
  local fixture_home="$TMP_ROOT/mode-reuse" mirror="$TMP_ROOT/mode-reuse-code"
  make_flight_home "$fixture_home"
  mirror_bin "$mirror"
  rm "$mirror/bin/fm-crew-state.sh"
  cat > "$mirror/bin/fm-crew-state.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$1" >> "$FM_HOME/entries"
[ "$1" != slow ] || sleep 5
if [ "$1" = unread ]; then
  printf 'state: unknown · source: run-step · run inventory unavailable\n'
  exit 0
fi
printf 'state: paused · source: status-log · fixture pause\n'
SH
  chmod +x "$mirror/bin/fm-crew-state.sh"
  mkdir -p "$fixture_home/fakebin"
  # The pane list and every endpoint probe outlast their bound.
  printf '#!/usr/bin/env bash\nsleep 5\nexit 1\n' > "$fixture_home/fakebin/tmux"
  chmod +x "$fixture_home/fakebin/tmux"
  for id in alpha beta slow unread probe; do
    printf 'kind=scout\nproject=fixture\n' > "$fixture_home/state/$id.meta"
    printf 'paused: fixture pause\n' > "$fixture_home/state/$id.status"
  done
  printf 'kind=scout\nproject=fixture\nbackend=tmux\nwindow=fm:fm-probe\n' > "$fixture_home/state/probe.meta"
  PATH="$fixture_home/fakebin:$PATH" FM_HOME="$fixture_home" FM_SNAPSHOT_CREW_STATE_TIMEOUT=1 FM_SNAPSHOT_ENDPOINT_TIMEOUT=1 \
    "$mirror/bin/fm-fleet-snapshot.sh" --json > "$fixture_home/fleet.json" || fail "fleet-mode snapshot failed"
  jq -e '(.tasks[] | select(.id == "slow") | .current_state.state) == "unknown"' "$fixture_home/fleet.json" >/dev/null \
    || fail "the bounded read did not report unknown"
  jq -e '(.tasks[] | select(.id == "probe") | .endpoint.exists) == null' "$fixture_home/fleet.json" >/dev/null \
    || fail "the bounded endpoint probe did not report unknown"
  : > "$fixture_home/entries"
  printf '#!/usr/bin/env bash\nexit 1\n' > "$fixture_home/fakebin/tmux"
  PATH="$fixture_home/fakebin:$PATH" FM_HOME="$fixture_home" FM_SNAPSHOT_CREW_STATE_TIMEOUT=1 FM_SNAPSHOT_ENDPOINT_TIMEOUT=1 \
    "$mirror/bin/fm-fleet-snapshot.sh" --secondmate-home-summary > "$fixture_home/summary.json" \
    || fail "summary-mode snapshot failed"
  jq -e '.schema == "fm-secondmate-home-summary.v1"' "$fixture_home/summary.json" >/dev/null || fail "summary mode returned another document"
  [ "$(sort "$fixture_home/entries" | tr '\n' ' ')" = "probe slow unread " ] \
    || fail "the summary pass re-observed unchanged tasks or reused an incomplete read: $(tr '\n' ' ' < "$fixture_home/entries")"
  jq -e '(.endpoints[] | select(.id == "probe") | .endpoint.exists) == false' "$fixture_home/summary.json" >/dev/null \
    || fail "an endpoint probe that hit its bound was served again instead of probed"
  pass "a second output mode reuses the first mode's task observations, except an incomplete or unknown read"
}

# An endpoint probe that ends with status 0 but prints nothing - how a probe
# killed at its bound can come back on some hosts - is incomplete too: the
# pass reports the endpoint as unknown and keeps no observation, so the next
# pass probes again.
test_snapshot_empty_endpoint_probe_is_not_reused() {
  local fixture_home="$TMP_ROOT/empty-probe" mirror="$TMP_ROOT/empty-probe-code" entry
  make_flight_home "$fixture_home"
  mirror_bin "$mirror"
  rm "$mirror/bin/fm-crew-state.sh" "$mirror/bin/backends"
  cat > "$mirror/bin/fm-crew-state.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$1" >> "$FM_HOME/entries"
printf 'state: paused · source: status-log · fixture pause\n'
SH
  chmod +x "$mirror/bin/fm-crew-state.sh"
  mkdir -p "$mirror/bin/backends"
  for entry in "$ROOT"/bin/backends/*; do ln -s "$entry" "$mirror/bin/backends/${entry##*/}"; done
  rm "$mirror/bin/backends/tmux.sh"
  cat > "$mirror/bin/backends/tmux.sh" <<SH
. "$ROOT/bin/backends/tmux.sh"
if [ -e "\$FM_HOME/empty-probe" ]; then
  fm_backend_tmux_target_exists() { exit 0; }
fi
SH
  mkdir -p "$fixture_home/fakebin"
  printf '#!/usr/bin/env bash\nexit 1\n' > "$fixture_home/fakebin/tmux"
  chmod +x "$fixture_home/fakebin/tmux"
  printf 'kind=scout\nproject=fixture\nbackend=tmux\nwindow=fm:fm-probe\n' > "$fixture_home/state/probe.meta"
  printf 'paused: fixture pause\n' > "$fixture_home/state/probe.status"
  : > "$fixture_home/empty-probe"
  PATH="$fixture_home/fakebin:$PATH" FM_HOME="$fixture_home" \
    "$mirror/bin/fm-fleet-snapshot.sh" --json > "$fixture_home/first.json" || fail "empty-probe snapshot failed"
  jq -e '(.tasks[] | select(.id == "probe") | .endpoint.exists) == null' "$fixture_home/first.json" >/dev/null \
    || fail "an endpoint probe that printed nothing did not report unknown"
  [ ! -e "$fixture_home/state/.fleet-observation-cache/probe.obs" ] \
    || fail "an endpoint probe that printed nothing was kept for reuse"
  rm "$fixture_home/empty-probe"
  : > "$fixture_home/entries"
  PATH="$fixture_home/fakebin:$PATH" FM_HOME="$fixture_home" \
    "$mirror/bin/fm-fleet-snapshot.sh" --json > "$fixture_home/second.json" || fail "follow-up snapshot failed"
  [ "$(cat "$fixture_home/entries")" = probe ] || fail "the pass after an empty probe reused its observation"
  jq -e '(.tasks[] | select(.id == "probe") | .endpoint.exists) == false' "$fixture_home/second.json" >/dev/null \
    || fail "the pass after an empty probe did not probe the endpoint again"
  pass "an endpoint probe that exits cleanly with no answer is reported unknown and never reused"
}

test_snapshot_refresh_respects_newer_observations() {
  local fixture_home="$TMP_ROOT/refresh-race" mirror="$TMP_ROOT/refresh-race-code" id i=0
  local cache="$fixture_home/state/.fleet-observation-cache"
  make_flight_home "$fixture_home"
  mirror_bin "$mirror"
  rm "$mirror/bin/fm-crew-state.sh"
  cat > "$mirror/bin/fm-crew-state.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$1" >> "$FM_HOME/entries"
if [ "${SLOW_REFRESH:-}" = 1 ]; then
  echo started > "$FM_HOME/$1.started"
  while [ ! -e "$FM_HOME/release" ]; do sleep 0.05; done
  if [ "$1" = failed ]; then
    printf 'state: unknown · source: backend · gone\n'
    exit 0
  fi
fi
printf 'state: paused · source: status-log · fixture pause\n'
SH
  chmod +x "$mirror/bin/fm-crew-state.sh"
  for id in failed succeeded; do
    printf 'kind=scout\nproject=fixture\n' > "$fixture_home/state/$id.meta"
  done
  FM_HOME="$fixture_home" "$mirror/bin/fm-fleet-snapshot.sh" --json >/dev/null || fail "initial snapshot failed"
  sleep 2
  SLOW_REFRESH=1 FM_HOME="$fixture_home" FM_SNAPSHOT_LOCAL_READ_CONCURRENCY=2 FM_SNAPSHOT_REUSE_SECS=1 \
    "$mirror/bin/fm-fleet-snapshot.sh" --json >/dev/null || fail "stale snapshot failed"
  for id in failed succeeded; do
    wait_for_entry "$fixture_home/$id.started"
    printf 'paused: newer evidence\n' > "$fixture_home/state/$id.status"
  done
  FM_HOME="$fixture_home" "$mirror/bin/fm-fleet-snapshot.sh" --json >/dev/null || fail "newer snapshot failed"
  : > "$fixture_home/release"
  while { [ -e "$cache/.revalidate.lock" ] || [ -L "$cache/.revalidate.lock" ]; } && [ "$i" -lt 200 ]; do sleep 0.05; i=$((i + 1)); done
  [ ! -e "$cache/.revalidate.lock" ] && [ ! -L "$cache/.revalidate.lock" ] || fail "refresh did not finish"
  : > "$fixture_home/entries"
  FM_HOME="$fixture_home" "$mirror/bin/fm-fleet-snapshot.sh" --json >/dev/null || fail "follow-up snapshot failed"
  [ ! -s "$fixture_home/entries" ] || fail "an older refresh displaced newer observations for $(cat "$fixture_home/entries")"
  FM_HOME="$fixture_home" FM_SNAPSHOT_REUSE_SECS=0 "$mirror/bin/fm-fleet-snapshot.sh" --json >/dev/null || fail "live bypass failed"
  : > "$fixture_home/entries"
  FM_HOME="$fixture_home" "$mirror/bin/fm-fleet-snapshot.sh" --json >/dev/null || fail "post-bypass snapshot failed"
  [ "$(sort "$fixture_home/entries" | tr '\n' ' ')" = "failed succeeded " ] || fail "a bypass left earlier evidence reusable"
  pass "neither successful nor failed refreshes displace newer observations"
}

# Past the fresh window and inside the hard bound, an unchanged task's
# observation is served at once (labelled stale) while one detached refresh
# replaces it; past the hard bound it is observed again inline.
test_snapshot_stale_observation_is_served_while_revalidating() {
  local fixture_home="$TMP_ROOT/stale-reuse" mirror="$TMP_ROOT/stale-reuse-code" i=0
  make_flight_home "$fixture_home"
  mirror_bin "$mirror"
  rm "$mirror/bin/fm-crew-state.sh"
  cat > "$mirror/bin/fm-crew-state.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$1" >> "$FM_HOME/entries"
if [ -f "$FM_HOME/answer" ]; then cat "$FM_HOME/answer"; exit 0; fi
printf 'state: paused · source: status-log · fixture pause\n'
SH
  chmod +x "$mirror/bin/fm-crew-state.sh"
  printf 'kind=scout\nproject=fixture\n' > "$fixture_home/state/task.meta"
  printf 'paused: fixture pause\n' > "$fixture_home/state/task.status"
  "$ROOT/bin/fm-busy-event.sh" arm "$fixture_home/state" task >/dev/null || fail "could not arm busy state"
  "$ROOT/bin/fm-busy-event.sh" apply "$fixture_home/state" task idle --current-gen --source claude-hook --event stop \
    || fail "could not publish idle state"
  FM_HOME="$fixture_home" FM_SNAPSHOT_REUSE_SECS=1 FM_SNAPSHOT_REUSE_MAX_SECS=60 \
    "$mirror/bin/fm-fleet-snapshot.sh" --json > "$fixture_home/first.json" || fail "first snapshot failed"
  sleep 3
  printf 'state: working · source: backend · resumed during refresh\n' > "$fixture_home/answer"
  FM_HOME="$fixture_home" FM_SNAPSHOT_REUSE_SECS=1 FM_SNAPSHOT_REUSE_MAX_SECS=60 \
    "$mirror/bin/fm-fleet-snapshot.sh" --json > "$fixture_home/stale.json" || fail "stale-window snapshot failed"
  jq -e '.tasks[0].current_state.freshness == "stale"' "$fixture_home/stale.json" >/dev/null \
    || fail "an observation past the fresh window was not served as stale"
  [ "$(jq -r '.tasks[0].current_state.observed_at' "$fixture_home/stale.json")" = "$(jq -r '.tasks[0].current_state.observed_at' "$fixture_home/first.json")" ] \
    || fail "a stale observation did not keep its original observation time"
  while [ "$(wc -l < "$fixture_home/entries" | tr -d ' ')" -lt 2 ] && [ "$i" -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
  [ "$(wc -l < "$fixture_home/entries" | tr -d ' ')" = 2 ] || fail "serving a stale observation did not start exactly one refresh"
  i=0
  while { [ -e "$fixture_home/state/.fleet-observation-cache/.revalidate.lock" ] || [ -L "$fixture_home/state/.fleet-observation-cache/.revalidate.lock" ]; } && [ "$i" -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
  [ "$(ls -A "$fixture_home/state/.fleet-observation-cache")" = task.obs ] || fail "the detached refresh left its lock behind"
  FM_HOME="$fixture_home" FM_SNAPSHOT_REUSE_SECS=30 FM_SNAPSHOT_REUSE_MAX_SECS=60 \
    "$mirror/bin/fm-fleet-snapshot.sh" --json > "$fixture_home/after.json" || fail "post-refresh snapshot failed"
  jq -e --slurpfile refresh "$fixture_home/stale.json" '
    .tasks[0] | .current_state.freshness == "fresh"
      and .current_state.state == "working"
      and .current_state.observed_at == $refresh[0].generated
      and .endpoint.observed_at == $refresh[0].generated
  ' "$fixture_home/after.json" >/dev/null || fail "the refreshed answer and observation time were not reused"
  [ "$(wc -l < "$fixture_home/entries" | tr -d ' ')" = 2 ] || fail "the pass after the refresh observed the task again"
  "$ROOT/bin/fm-busy-event.sh" apply "$fixture_home/state" task busy --current-gen --source claude-hook --event user-prompt-submit \
    || fail "could not publish busy state"
  FM_HOME="$fixture_home" FM_SNAPSHOT_REUSE_SECS=600 "$mirror/bin/fm-fleet-snapshot.sh" --json >/dev/null || fail "busy snapshot failed"
  [ "$(wc -l < "$fixture_home/entries" | tr -d ' ')" = 3 ] || fail "a busy-state change without a status line reused the old reading"
  sleep 2
  FM_HOME="$fixture_home" FM_SNAPSHOT_REUSE_SECS=1 FM_SNAPSHOT_REUSE_MAX_SECS=1 \
    "$mirror/bin/fm-fleet-snapshot.sh" --json > "$fixture_home/expired.json" || fail "expired snapshot failed"
  jq -e '.tasks[0].current_state.freshness == "fresh"' "$fixture_home/expired.json" >/dev/null \
    || fail "an observation past the hard bound was served instead of observed again"
  # The window closes without a new status line: the refresh reads unknown,
  # which is not kept, and the older working observation is dropped with it.
  printf 'state: unknown · source: backend · backend target gone\n' > "$fixture_home/answer"
  sleep 2
  FM_HOME="$fixture_home" FM_SNAPSHOT_REUSE_SECS=1 FM_SNAPSHOT_REUSE_MAX_SECS=60 \
    "$mirror/bin/fm-fleet-snapshot.sh" --json > /dev/null || fail "contradicted stale snapshot failed"
  i=0
  while [ -e "$fixture_home/state/.fleet-observation-cache/task.obs" ] && [ "$i" -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
  [ ! -e "$fixture_home/state/.fleet-observation-cache/task.obs" ] || fail "a refresh that read unknown kept the older observation"
  FM_HOME="$fixture_home" FM_SNAPSHOT_REUSE_SECS=1 FM_SNAPSHOT_REUSE_MAX_SECS=60 \
    "$mirror/bin/fm-fleet-snapshot.sh" --json > "$fixture_home/gone.json" || fail "post-contradiction snapshot failed"
  jq -e '.tasks[0].current_state.state == "unknown"' "$fixture_home/gone.json" >/dev/null \
    || fail "an older observation a refresh contradicted was still served"
  rm -f "$fixture_home/answer"
  : > "$fixture_home/state/.fleet-observation-cache/.obs.killed"
  touch -t 202001010000 "$fixture_home/state/.fleet-observation-cache/.obs.killed"
  printf 'kind=scout\nproject=fixture\n' > "$fixture_home/state/next.meta"
  rm "$fixture_home/state/task.meta" "$fixture_home/state/task.status"
  FM_HOME="$fixture_home" "$mirror/bin/fm-fleet-snapshot.sh" --json > /dev/null || fail "snapshot after a finished task failed"
  [ "$(ls -A "$fixture_home/state/.fleet-observation-cache")" = next.obs ] \
    || fail "the observation cache kept files of a finished task or a killed writer"
  pass "a stale observation is served once while one refresh replaces it, never past the hard bound, and finished tasks leave no cache files"
}

# Local reads fan out to the host's CPU count (never below 2, and past the old
# fixed 16), and host load average never narrows them; an explicit
# FM_SNAPSHOT_LOCAL_READ_CONCURRENCY still wins. The detached refresh of stale
# observations keeps the same limit, however many tasks go stale together.
test_snapshot_read_fanout_follows_host_load() {
  local fixture_home="$TMP_ROOT/fanout" mirror="$TMP_ROOT/fanout-code" id peak
  make_flight_home "$fixture_home"
  mirror_bin "$mirror"
  rm "$mirror/bin/fm-crew-state.sh"
  cat > "$mirror/bin/fm-crew-state.sh" <<'SH'
#!/usr/bin/env bash
mkdir -p "$FM_HOME/running"
: > "$FM_HOME/running/$1"
ls "$FM_HOME/running" | wc -l | tr -d ' ' >> "$FM_HOME/widths"
if [ -n "${FM_TEST_BARRIER:-}" ]; then
  i=0
  while [ "$(ls "$FM_HOME/running" | wc -l)" -lt "$FM_TEST_BARRIER" ] && [ "$i" -lt 80 ]; do sleep 0.1; i=$((i + 1)); done
  ls "$FM_HOME/running" | wc -l | tr -d ' ' >> "$FM_HOME/widths"
else
  sleep 0.6
fi
printf '%s\n' "$1" >> "$FM_HOME/entries"
rm -f "$FM_HOME/running/$1"
printf 'state: paused · source: status-log · fixture pause\n'
SH
  chmod +x "$mirror/bin/fm-crew-state.sh"
  for id in t1 t2 t3 t4 t5 t6 t7 t8; do
    printf 'kind=scout\nproject=fixture\n' > "$fixture_home/state/$id.meta"
  done
  printf '0.5\n' > "$fixture_home/calm"
  printf '100\n' > "$fixture_home/busy"
  fanout_peak() {  # <load-file> <cpus> [explicit]
    rm -f "$fixture_home/widths"
    env FM_HOME="$fixture_home" FM_SNAPSHOT_REUSE_SECS=0 FM_LOAD_CPUS="$2" FM_LOAD_FILE="$1" \
      ${3:+"FM_SNAPSHOT_LOCAL_READ_CONCURRENCY=$3"} \
      "$mirror/bin/fm-fleet-snapshot.sh" --json > /dev/null || fail "fan-out snapshot failed"
    sort -n "$fixture_home/widths" | tail -1
  }
  peak=$(fanout_peak "$fixture_home/calm" 4)
  [ "$peak" -ge 3 ] && [ "$peak" -le 4 ] || fail "a calm 4-CPU host read $peak tasks at once, not up to 4"
  peak=$(fanout_peak "$fixture_home/busy" 4)
  [ "$peak" -ge 3 ] && [ "$peak" -le 4 ] || fail "a loaded 4-CPU host read $peak tasks at once; load must not narrow the fan-out"
  peak=$(fanout_peak "$fixture_home/calm" 1)
  [ "$peak" = 2 ] || fail "a 1-CPU host read $peak tasks at once, not the floor of 2"
  peak=$(fanout_peak "$fixture_home/busy" 4 1)
  [ "$peak" = 1 ] || fail "an explicit FM_SNAPSHOT_LOCAL_READ_CONCURRENCY=1 read $peak tasks at once"
  for id in t9 t10 t11 t12 t13 t14 t15 t16 t17 t18 t19 t20; do
    printf 'kind=scout\nproject=fixture\n' > "$fixture_home/state/$id.meta"
  done
  # Every task waits until 20 run at once; a cap of 16 would leave them at 16.
  peak=$(FM_TEST_BARRIER=20 FM_SNAPSHOT_CREW_STATE_TIMEOUT=60 fanout_peak "$fixture_home/calm" 20)
  [ "$peak" = 20 ] || fail "a 20-CPU host read $peak tasks at once, not 20"

  # All 20 observations go stale together; serving them starts one refresh,
  # which still reads no more than 2 at a time, and a pass during that refresh
  # starts no second one.
  : > "$fixture_home/entries"
  env FM_HOME="$fixture_home" FM_SNAPSHOT_REUSE_SECS=1 FM_SNAPSHOT_REUSE_MAX_SECS=600 FM_LOAD_CPUS=4 \
    FM_SNAPSHOT_LOCAL_READ_CONCURRENCY=2 "$mirror/bin/fm-fleet-snapshot.sh" --json > /dev/null || fail "first reuse snapshot failed"
  sleep 2
  rm -f "$fixture_home/widths"
  : > "$fixture_home/entries"
  for pass_n in 1 2; do
    env FM_HOME="$fixture_home" FM_SNAPSHOT_REUSE_SECS=1 FM_SNAPSHOT_REUSE_MAX_SECS=600 FM_LOAD_CPUS=4 \
      FM_SNAPSHOT_LOCAL_READ_CONCURRENCY=2 "$mirror/bin/fm-fleet-snapshot.sh" --json > "$fixture_home/stale-$pass_n.json" \
      || fail "stale-serving snapshot $pass_n failed"
  done
  i=0
  while [ "$(wc -l < "$fixture_home/entries" | tr -d ' ')" -lt 20 ] && [ "$i" -lt 300 ]; do sleep 0.1; i=$((i + 1)); done
  sleep 1
  [ "$(wc -l < "$fixture_home/entries" | tr -d ' ')" = 20 ] \
    || fail "the stale observations were read $(wc -l < "$fixture_home/entries" | tr -d ' ') times, not once each by one refresh"
  peak=$(sort -n "$fixture_home/widths" | tail -1)
  [ "$peak" -le 2 ] || fail "refreshing 20 stale observations read $peak tasks at once past the limit of 2"
  pass "snapshot read fan-out follows the host's CPU count, never its load, with an explicit override that also bounds the stale refresh"
}

# A Codex worker's verdict (fm_busy_codex_native_turn_state) turns on recorded
# turn starts that never touch its status log, busy record, or turn-ended
# marker: a typed steer touches only the turn-start marker, and a doorbell adds a
# steer record. Each must invalidate a stored reading, and so must a change of
# the status classifier vocabulary, since a "paused" reading taken under one
# declared-wait verb is wrong for a reader configured with another.
test_snapshot_reuse_follows_turn_starts_and_classifier_vocabulary() {
  local fixture_home="$TMP_ROOT/turn-start-reuse" mirror="$TMP_ROOT/turn-start-reuse-code"
  make_flight_home "$fixture_home"
  mirror_bin "$mirror"
  rm "$mirror/bin/fm-crew-state.sh"
  cat > "$mirror/bin/fm-crew-state.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$1" >> "$FM_HOME/entries"
printf 'state: paused · source: status-log · fixture pause\n'
SH
  chmod +x "$mirror/bin/fm-crew-state.sh"
  printf 'kind=scout\nproject=fixture\n' > "$fixture_home/state/codex.meta"
  printf 'paused: fixture pause\n' > "$fixture_home/state/codex.status"
  : > "$fixture_home/state/codex.turn-ended"
  touch -t 202001010000 "$fixture_home/state/codex.turn-ended"
  turn_start_pass() {
    FM_HOME="$fixture_home" FM_SNAPSHOT_REUSE_SECS=600 FM_SNAPSHOT_REUSE_MAX_SECS=600 \
      "$mirror/bin/fm-fleet-snapshot.sh" --json > /dev/null || fail "turn-start snapshot failed"
    wc -l < "$fixture_home/entries" | tr -d ' '
  }
  : > "$fixture_home/entries"
  [ "$(turn_start_pass)" = 1 ] || fail "the first pass did not read the task"
  [ "$(turn_start_pass)" = 1 ] || fail "an unchanged task was read again"
  # A typed steer: only the turn-start marker appears.
  : > "$fixture_home/state/codex.turn-start"
  touch -t 202001010100 "$fixture_home/state/codex.turn-start"
  [ "$(turn_start_pass)" = 2 ] || fail "a new turn-start marker served the cached paused reading"
  [ "$(turn_start_pass)" = 2 ] || fail "an unchanged turn-start marker was read again"
  # A later typed steer touches the same marker again.
  touch -t 202001010200 "$fixture_home/state/codex.turn-start"
  [ "$(turn_start_pass)" = 3 ] || fail "a touched turn-start marker served the cached paused reading"
  # A doorbell steer record and its ladder state.
  mkdir -p "$fixture_home/state/codex.inbox/handled"
  printf 'steer\n' > "$fixture_home/state/codex.inbox/0001.msg"
  [ "$(turn_start_pass)" = 4 ] || fail "a pending steer record served the cached paused reading"
  : > "$fixture_home/state/codex.inbox/.ring-state"
  [ "$(turn_start_pass)" = 5 ] || fail "doorbell ladder state served the cached paused reading"
  mv "$fixture_home/state/codex.inbox/0001.msg" "$fixture_home/state/codex.inbox/handled/0001.msg"
  [ "$(turn_start_pass)" = 6 ] || fail "a handled steer record served the cached paused reading"
  [ "$(turn_start_pass)" = 6 ] || fail "unchanged steer records were read again"
  # Another declared-wait verb, then the default again: each misses.
  FM_CLASSIFY_PAUSED_VERB=holding FM_HOME="$fixture_home" FM_SNAPSHOT_REUSE_SECS=600 FM_SNAPSHOT_REUSE_MAX_SECS=600 \
    "$mirror/bin/fm-fleet-snapshot.sh" --json > /dev/null || fail "custom-verb snapshot failed"
  [ "$(wc -l < "$fixture_home/entries" | tr -d ' ')" = 7 ] || fail "a reading taken under the default paused verb was served under another"
  [ "$(turn_start_pass)" = 8 ] || fail "a reading taken under a custom paused verb was served under the default"
  # The default spelled out is the same vocabulary as the default left unset.
  FM_CLASSIFY_PAUSED_VERB=paused FM_HOME="$fixture_home" FM_SNAPSHOT_REUSE_SECS=600 FM_SNAPSHOT_REUSE_MAX_SECS=600 \
    "$mirror/bin/fm-fleet-snapshot.sh" --json > /dev/null || fail "explicit-default snapshot failed"
  [ "$(wc -l < "$fixture_home/entries" | tr -d ' ')" = 8 ] || fail "the explicit default paused verb missed the unset default's reading"
  pass "recorded turn starts and the classifier vocabulary each invalidate a stored reading"
}

test_snapshot_modes_and_failures_remain_independent() {
  local fixture_home="$TMP_ROOT/modes" mirror="$TMP_ROOT/mode-code" first second first_rc=0 second_rc=0
  make_flight_home "$fixture_home"
  mirror_bin "$mirror"
  rm "$mirror/bin/fm-crew-state.sh" "$mirror/bin/fm-contributions.sh"
  cat > "$mirror/bin/fm-crew-state.sh" <<'SH'
#!/usr/bin/env bash
mkdir "$FM_HOME/active" || { printf 'overlap\n' >> "$FM_HOME/overlap"; exit 1; }
printf 'entry\n' >> "$FM_HOME/entries"
sleep 1
rmdir "$FM_HOME/active"
printf 'state: paused · source: status-log · fixture pause\n'
SH
  cat > "$mirror/bin/fm-contributions.sh" <<'SH'
#!/usr/bin/env bash
[ "${FM_TEST_FLIGHT_FAIL:-0}" != 1 ] || exit 9
exec "$FM_TEST_REAL_CONTRIBUTIONS" "$@"
SH
  chmod +x "$mirror/bin/fm-crew-state.sh" "$mirror/bin/fm-contributions.sh"
  export FM_TEST_REAL_CONTRIBUTIONS="$ROOT/bin/fm-contributions.sh"
  printf 'kind=scout\nproject=fixture\n' > "$fixture_home/state/task.meta"
  printf 'paused: fixture pause\n' > "$fixture_home/state/task.status"
  FM_HOME="$fixture_home" "$mirror/bin/fm-fleet-snapshot.sh" --json > "$fixture_home/fleet.json" &
  first=$!
  wait_for_entry "$fixture_home/entries"
  FM_HOME="$fixture_home" "$mirror/bin/fm-fleet-snapshot.sh" --secondmate-home-summary > "$fixture_home/summary.json" &
  second=$!
  wait "$first" || fail "fleet-mode snapshot failed"
  wait "$second" || fail "summary-mode snapshot failed"
  [ ! -e "$fixture_home/overlap" ] || fail "different output modes collected concurrently for one home"
  jq -e '.schema == "fm-fleet-snapshot.v1"' "$fixture_home/fleet.json" >/dev/null || fail "fleet mode received another mode's result"
  jq -e '.schema == "fm-secondmate-home-summary.v1"' "$fixture_home/summary.json" >/dev/null || fail "summary mode received another mode's result"
  : > "$fixture_home/entries"
  # Live reads, so the failing pair overlaps inside one collection.
  FM_HOME="$fixture_home" FM_TEST_FLIGHT_FAIL=1 FM_SNAPSHOT_REUSE_SECS=0 "$mirror/bin/fm-fleet-snapshot.sh" --json > "$fixture_home/failed-one" 2>/dev/null &
  first=$!
  wait_for_entry "$fixture_home/entries"
  FM_HOME="$fixture_home" FM_TEST_FLIGHT_FAIL=1 FM_SNAPSHOT_REUSE_SECS=0 "$mirror/bin/fm-fleet-snapshot.sh" --json > "$fixture_home/failed-two" 2>/dev/null &
  second=$!
  wait "$first" || first_rc=$?
  wait "$second" || second_rc=$?
  [ "$first_rc" = 1 ] && [ "$second_rc" = 1 ] || fail "coalescing hid the producer's failure: $first_rc/$second_rc"
  [ ! -s "$fixture_home/failed-one" ] && [ ! -s "$fixture_home/failed-two" ] || fail "failed readers received a previous successful snapshot"
  FM_HOME="$fixture_home" "$mirror/bin/fm-fleet-snapshot.sh" --json > "$fixture_home/recovered.json" || fail "a failed producer stranded the observation lock"
  jq -e '.schema == "fm-fleet-snapshot.v1"' "$fixture_home/recovered.json" >/dev/null || fail "failure recovery returned an invalid result"
  pass "output modes serialize without mixing documents, and failed observations stay failed until a fresh successful pass"
}

test_snapshot_change_during_collection_requires_a_fresh_pass() {
  local fixture_home="$TMP_ROOT/changed" mirror="$TMP_ROOT/changed-code" first second
  make_flight_home "$fixture_home"
  mirror_bin "$mirror"
  rm "$mirror/bin/fm-crew-state.sh"
  cat > "$mirror/bin/fm-crew-state.sh" <<'SH'
#!/usr/bin/env bash
printf 'entry\n' >> "$FM_HOME/entries"
sleep 1
printf 'state: paused · source: status-log · fixture pause\n'
SH
  chmod +x "$mirror/bin/fm-crew-state.sh"
  printf 'kind=scout\nproject=fixture\n' > "$fixture_home/state/task.meta"
  printf 'paused: fixture pause\n' > "$fixture_home/state/task.status"
  FM_HOME="$fixture_home" "$mirror/bin/fm-fleet-snapshot.sh" --json > "$fixture_home/first.json" &
  first=$!
  wait_for_entry "$fixture_home/entries"
  printf 'needs-decision [key=changed]: changed during collection\n' >> "$fixture_home/state/task.status"
  FM_HOME="$fixture_home" "$mirror/bin/fm-fleet-snapshot.sh" --json > "$fixture_home/second.json" &
  second=$!
  wait "$first" || fail "first snapshot before the change failed"
  wait "$second" || fail "snapshot requested after the change failed"
  [ "$(wc -l < "$fixture_home/entries" | tr -d ' ')" = 2 ] || fail "a changed-input caller shared the obsolete observation"
  jq -e '.tasks[0].hints.open_decisions | any(.key == "changed")' "$fixture_home/second.json" >/dev/null || fail "coalescing hid a decision that predated the second request"
  pass "a status change before an overlapping request forces its own fresh serialized observation"
}

# A typed steer that lands while a pass is collecting touches only the Codex
# turn-start marker, and a doorbell adds only a steer record; a reader that
# arrives after either, or under another captain pattern, must not be served
# the pass that predates it.
# shellcheck disable=SC2016  # each change command expands when overlapping_pass evals it
test_snapshot_turn_start_during_collection_requires_a_fresh_pass() {
  local fixture_home="$TMP_ROOT/turn-start-flight" mirror="$TMP_ROOT/turn-start-flight-code" first second
  make_flight_home "$fixture_home"
  mirror_bin "$mirror"
  rm "$mirror/bin/fm-crew-state.sh"
  cat > "$mirror/bin/fm-crew-state.sh" <<'SH'
#!/usr/bin/env bash
printf 'entry\n' >> "$FM_HOME/entries"
sleep 1
printf 'state: paused · source: status-log · fixture pause\n'
SH
  chmod +x "$mirror/bin/fm-crew-state.sh"
  printf 'kind=scout\nproject=fixture\n' > "$fixture_home/state/codex.meta"
  printf 'paused: fixture pause\n' > "$fixture_home/state/codex.status"
  overlapping_pass() {  # <change-command> [env assignment]
    : > "$fixture_home/entries"
    FM_HOME="$fixture_home" FM_SNAPSHOT_REUSE_SECS=0 "$mirror/bin/fm-fleet-snapshot.sh" --json > /dev/null &
    first=$!
    wait_for_entry "$fixture_home/entries"
    eval "$1"
    env ${2:+"$2"} FM_HOME="$fixture_home" FM_SNAPSHOT_REUSE_SECS=0 "$mirror/bin/fm-fleet-snapshot.sh" --json > /dev/null &
    second=$!
    wait "$first" || fail "the pass before the change failed"
    wait "$second" || fail "the pass after the change failed"
    wc -l < "$fixture_home/entries" | tr -d ' '
  }
  [ "$(overlapping_pass ':')" = 1 ] || fail "an unchanged overlapping reader did not share the running pass"
  [ "$(overlapping_pass ': > "$fixture_home/state/codex.turn-start"')" = 2 ] \
    || fail "a reader after a typed steer shared the pass that predates it"
  [ "$(overlapping_pass 'mkdir -p "$fixture_home/state/codex.inbox"; printf "steer\n" > "$fixture_home/state/codex.inbox/0001.msg"')" = 2 ] \
    || fail "a reader after a doorbell steer shared the pass that predates it"
  [ "$(overlapping_pass ':' 'FM_CAPTAIN_RE=^skipper')" = 2 ] \
    || fail "a reader under another captain pattern shared the pass taken under the default"
  pass "a steer or captain-pattern change before an overlapping request forces its own fresh observation"
}

test_snapshot_preserves_stage_descriptor_and_recovers_dead_owner() {
  local fixture_home="$TMP_ROOT/stages"
  make_flight_home "$fixture_home"
  FM_HOME="$fixture_home" bash -c '. "$1/bin/fm-wake-lib.sh"; fm_lock_try_acquire "$STATE/.fleet-observation.lock"' _ "$ROOT" \
    || fail "could not leave a dead fixture lock owner"
  (
    exec 7> "$fixture_home/stages"
    FM_HOME="$fixture_home" FM_SNAPSHOT_STAGE_FD=7 "$ROOT/bin/fm-fleet-snapshot.sh" --json > "$fixture_home/snapshot.json"
  ) || fail "snapshot did not recover the dead owner"
  jq -e '.schema == "fm-fleet-snapshot.v1"' "$fixture_home/snapshot.json" >/dev/null || fail "stage reporting corrupted snapshot stdout"
  grep -F 'task-observation' "$fixture_home/stages" >/dev/null || fail "snapshot replaced the caller's stage descriptor"
  (
    exec 6> "$fixture_home/stages-six"
    FM_HOME="$fixture_home" FM_SNAPSHOT_STAGE_FD=6 "$ROOT/bin/fm-fleet-snapshot.sh" --json > "$fixture_home/snapshot-six.json"
  ) || fail "snapshot failed with stage descriptor six"
  jq -e '.schema == "fm-fleet-snapshot.v1"' "$fixture_home/snapshot-six.json" >/dev/null || fail "stage descriptor six corrupted stdout"
  grep -F 'task-observation' "$fixture_home/stages-six" >/dev/null || fail "snapshot replaced stage descriptor six"
  [ ! -e "$fixture_home/state/.fleet-observation.lock" ] || fail "completed snapshot retained its observation lock"
  pass "snapshot recovers a dead lock owner and preserves the caller's stage descriptor"
}

test_contribution_inventory_does_not_wait_for_worker_probes() {
  local fixture_home="$TMP_ROOT/contribution" mirror="$TMP_ROOT/contribution-code" first rc=0
  make_flight_home "$fixture_home"
  mirror_bin "$mirror"
  rm "$mirror/bin/fm-crew-state.sh"
  cat > "$mirror/bin/fm-crew-state.sh" <<'SH'
#!/usr/bin/env bash
printf 'entry\n' >> "$FM_HOME/entries"
while [ ! -e "$FM_HOME/release" ]; do sleep 0.05; done
printf 'state: paused · source: status-log · fixture pause\n'
SH
  chmod +x "$mirror/bin/fm-crew-state.sh"
  printf 'kind=scout\nproject=fixture\n' > "$fixture_home/state/task.meta"
  FM_HOME="$fixture_home" "$mirror/bin/fm-fleet-snapshot.sh" --json > "$fixture_home/fleet.json" &
  first=$!
  wait_for_entry "$fixture_home/entries"
  # shellcheck source=bin/fm-timeout-lib.sh
  . "$ROOT/bin/fm-timeout-lib.sh"
  FM_HOME="$fixture_home" fm_run_timed 2 "$mirror/bin/fm-fleet-snapshot.sh" --contribution-input > "$fixture_home/contribution.json" || rc=$?
  : > "$fixture_home/release"
  wait "$first" || fail "fleet snapshot failed after releasing its probe"
  [ "$rc" = 0 ] || fail "cheap contribution inventory waited behind worker observation: $rc"
  jq -e '.tasks[0].id == "task" and (.tasks[0] | has("current_state") | not)' "$fixture_home/contribution.json" >/dev/null || fail "contribution inventory changed its worker-free contract"
  pass "contribution-only inventory stays bounded independently of a slow worker observation"
}

test_snapshot_detached_probe_cannot_hold_output_capture_open() {
  local fixture_home="$TMP_ROOT/detached" mirror="$TMP_ROOT/detached-code" rc=0 pid command
  make_flight_home "$fixture_home"
  mirror_bin "$mirror"
  rm "$mirror/bin/fm-crew-state.sh"
  cat > "$mirror/bin/fm-crew-state.sh" <<'SH'
#!/usr/bin/env bash
perl -MPOSIX=setsid -e '
  my $pid=fork(); defined($pid) or die "fork";
  exit 0 if $pid;
  setsid();
  open STDIN, "<", "/dev/null";
  open STDOUT, ">", "/dev/null";
  open STDERR, ">", "/dev/null";
  open my $out, ">", $ARGV[0] or exit 1;
  print $out "$$\n"; close $out;
  sleep 15;
' "$FM_HOME/escaped.pid"
printf 'state: paused · source: status-log · fixture pause\n'
SH
  chmod +x "$mirror/bin/fm-crew-state.sh"
  printf 'kind=scout\nproject=fixture\n' > "$fixture_home/state/task.meta"
  # The external reader closes standard streams before detaching. It must not
  # inherit an extra copy of the caller's capture pipe from the publisher.
  # shellcheck source=bin/fm-timeout-lib.sh
  . "$ROOT/bin/fm-timeout-lib.sh"
  # shellcheck disable=SC2016 # The bounded child's positional argument is intentional.
  FM_HOME="$fixture_home" fm_run_timed 4 bash -c 'out=$("$1/bin/fm-fleet-snapshot.sh" --json); printf "%s\n" "$out"' \
    _ "$mirror" > "$fixture_home/out" 2> "$fixture_home/err" || rc=$?
  if [ -s "$fixture_home/escaped.pid" ]; then
    IFS= read -r pid < "$fixture_home/escaped.pid"
    command=$(COLUMNS=10000 LC_ALL=C ps -p "$pid" -o args= 2>/dev/null || true)
    case "$command" in *"$fixture_home/escaped.pid"*) kill -TERM "$pid" 2>/dev/null || true ;; esac
  fi
  [ "$rc" = 0 ] || fail "a detached probe held a completed snapshot's capture pipe open: $rc"
  jq -e '.schema == "fm-fleet-snapshot.v1"' "$fixture_home/out" >/dev/null || fail "detached-probe capture lost the complete snapshot"
  pass "a detached probe cannot retain the completed snapshot's output capture"
}

test_snapshot_relay_failure_is_not_success() {
  local fixture_home="$TMP_ROOT/relay-failure" rc=0
  make_flight_home "$fixture_home"
  : > "$fixture_home/readonly-stdout"
  FM_HOME="$fixture_home" "$ROOT/bin/fm-fleet-snapshot.sh" --json 1< "$fixture_home/readonly-stdout" 2>/dev/null || rc=$?
  [ "$rc" != 0 ] || fail "the publisher reported success after its output relay failed"
  FM_HOME="$fixture_home" "$ROOT/bin/fm-fleet-snapshot.sh" --json > "$fixture_home/recovered.json" || fail "relay failure stranded the publication lock"
  jq -e '.schema == "fm-fleet-snapshot.v1"' "$fixture_home/recovered.json" >/dev/null || fail "relay failure prevented a fresh complete result"
  pass "relay failure remains a failed publication and a fresh pass can recover"
}

test_snapshot_publication_failure_keeps_the_observation() {
  local fixture_home="$TMP_ROOT/publication-failure" mirror="$TMP_ROOT/publication-failure-code" rc=0
  if [ "$(id -u)" = 0 ]; then
    pass "publication failure is not testable as root, which can write a mode 555 directory"
    return 0
  fi
  make_flight_home "$fixture_home"
  mirror_bin "$mirror"
  rm "$mirror/bin/fm-crew-state.sh"
  cat > "$mirror/bin/fm-crew-state.sh" <<'SH'
#!/usr/bin/env bash
chmod 555 "$FM_HOME/state"
printf 'state: paused · source: status-log · fixture pause\n'
SH
  chmod +x "$mirror/bin/fm-crew-state.sh"
  printf 'kind=scout\nproject=fixture\n' > "$fixture_home/state/task.meta"
  printf 'paused: fixture pause\n' > "$fixture_home/state/task.status"
  FM_HOME="$fixture_home" "$mirror/bin/fm-fleet-snapshot.sh" --json > "$fixture_home/out.json" 2>/dev/null || rc=$?
  chmod 755 "$fixture_home/state"
  [ ! -e "$fixture_home/state/.fleet-observation-json" ] || fail "an unwritable state directory still received a shared result"
  [ "$rc" = 0 ] || fail "a failed shared publication failed the observation: $rc"
  jq -e '.schema == "fm-fleet-snapshot.v1" and (.tasks | length) == 1' "$fixture_home/out.json" >/dev/null || fail "a failed shared publication lost the complete observation"
  pass "a shared publication that cannot be written keeps the complete observation and its exit status"
}

test_snapshot_dead_lock_in_unwritable_state_collects_without_the_lock() {
  local fixture_home="$TMP_ROOT/dead-lock-readonly" mode lock pid i rc
  if [ "$(id -u)" = 0 ]; then
    pass "unwritable state is not testable as root, which can write a mode 555 directory"
    return 0
  fi
  for mode in json contribution-input; do
    rm -rf "$fixture_home"
    make_flight_home "$fixture_home"
    lock=.fleet-observation.lock
    [ "$mode" = json ] || lock=.fleet-contribution-input.lock
    FM_HOME="$fixture_home" bash -c '. "$1/bin/fm-wake-lib.sh"; fm_lock_try_acquire "$STATE/$2"' _ "$ROOT" "$lock" \
      || fail "could not leave a dead fixture lock owner"
    [ -L "$fixture_home/state/$lock" ] || fail "the dead fixture lock was not left behind"
    chmod 555 "$fixture_home/state"
    FM_HOME="$fixture_home" "$ROOT/bin/fm-fleet-snapshot.sh" "--$mode" > "$fixture_home/out.json" 2>/dev/null &
    pid=$!
    i=0
    while kill -0 "$pid" 2>/dev/null && [ "$i" -lt 900 ]; do sleep 0.1; i=$((i + 1)); done
    if kill -0 "$pid" 2>/dev/null; then
      kill -KILL "$pid" 2>/dev/null
      wait "$pid" 2>/dev/null
      chmod 755 "$fixture_home/state"
      fail "a $mode snapshot behind a dead lock in unwritable state never finished"
    fi
    rc=0
    wait "$pid" || rc=$?
    chmod 755 "$fixture_home/state"
    [ "$rc" = 0 ] || fail "a $mode snapshot behind a dead lock in unwritable state failed: $rc"
    if [ "$mode" = json ]; then
      jq -e '.schema == "fm-fleet-snapshot.v1"' "$fixture_home/out.json" >/dev/null || fail "a json snapshot behind a dead lock gave no complete result"
    else
      jq -e 'has("backlog") and has("tasks")' "$fixture_home/out.json" >/dev/null || fail "a contribution snapshot behind a dead lock gave no complete result"
    fi
  done
  pass "a dead holder's lock in unwritable state still yields complete unshared snapshots"
}

test_snapshot_signal_stopped_holder_is_not_shared() {
  local fixture_home="$TMP_ROOT/signalled" mirror="$TMP_ROOT/signalled-code" first second first_rc=0
  make_flight_home "$fixture_home"
  mirror_bin "$mirror"
  rm "$mirror/bin/fm-crew-state.sh"
  cat > "$mirror/bin/fm-crew-state.sh" <<'SH'
#!/usr/bin/env bash
printf 'entry\n' >> "$FM_HOME/entries"
if mkdir "$FM_HOME/first" 2>/dev/null; then sleep 5; fi
printf 'state: paused · source: status-log · fixture pause\n'
SH
  chmod +x "$mirror/bin/fm-crew-state.sh"
  printf 'kind=scout\nproject=fixture\n' > "$fixture_home/state/task.meta"
  printf 'paused: fixture pause\n' > "$fixture_home/state/task.status"
  FM_HOME="$fixture_home" "$mirror/bin/fm-fleet-snapshot.sh" --json > "$fixture_home/first.json" 2>/dev/null &
  first=$!
  wait_for_entry "$fixture_home/entries"
  FM_HOME="$fixture_home" "$mirror/bin/fm-fleet-snapshot.sh" --json > "$fixture_home/second.json" &
  second=$!
  sleep 0.5
  kill -TERM "$first"
  wait "$first" || first_rc=$?
  [ "$first_rc" = 143 ] || fail "the stopped holder did not report its signal: $first_rc"
  wait "$second" || fail "a waiter replayed another caller's signal-stopped pass"
  [ "$(wc -l < "$fixture_home/entries" | tr -d ' ')" -ge 2 ] || fail "the waiter did not run its own collection"
  jq -e '.schema == "fm-fleet-snapshot.v1" and (.tasks | length) == 1' "$fixture_home/second.json" >/dev/null || fail "the waiter did not receive a complete observation"
  pass "a signal-stopped holder is not shared, so a queued waiter collects for itself"
}

test_snapshot_unwritable_state_collects_without_the_lock() {
  local fixture_home="$TMP_ROOT/readonly-state" pid i=0 rc=0
  if [ "$(id -u)" = 0 ]; then
    pass "unwritable state is not testable as root, which can write a mode 555 directory"
    return 0
  fi
  make_flight_home "$fixture_home"
  chmod 555 "$fixture_home/state"
  FM_HOME="$fixture_home" "$ROOT/bin/fm-fleet-snapshot.sh" --json > "$fixture_home/out.json" 2>/dev/null &
  pid=$!
  while kill -0 "$pid" 2>/dev/null && [ "$i" -lt 900 ]; do sleep 0.1; i=$((i + 1)); done
  if kill -0 "$pid" 2>/dev/null; then
    kill -KILL "$pid" 2>/dev/null
    wait "$pid" 2>/dev/null
    chmod 755 "$fixture_home/state"
    fail "a snapshot whose state directory cannot hold the lock never finished"
  fi
  wait "$pid" || rc=$?
  chmod 755 "$fixture_home/state"
  [ "$rc" = 0 ] || fail "a snapshot whose state directory cannot hold the lock failed: $rc"
  jq -e '.schema == "fm-fleet-snapshot.v1"' "$fixture_home/out.json" >/dev/null || fail "a snapshot whose state directory cannot hold the lock gave no complete result"
  pass "a state directory that cannot hold the lock still yields a complete unshared snapshot"
}

test_summary_queued_behind_slow_heartbeat_skips_without_backoff() {
  local fixture_home="$TMP_ROOT/cross-mode" mirror="$TMP_ROOT/cross-mode-code"
  local release="$TMP_ROOT/cross-mode-release" heartbeat started elapsed
  make_flight_home "$fixture_home"
  mirror_bin "$mirror"
  rm "$mirror/bin/fm-crew-state.sh"
  # The heartbeat's collection holds the shared collector lock until released.
  cat > "$mirror/bin/fm-crew-state.sh" <<'SH'
#!/usr/bin/env bash
printf 'entry\n' >> "$FM_HOME/entries"
if [ "$(wc -l < "$FM_HOME/entries" | tr -d ' ')" -eq 1 ]; then
  read -r _ < "$FM_TEST_RELEASE"
fi
printf 'state: paused · source: status-log · fixture pause\n'
SH
  chmod +x "$mirror/bin/fm-crew-state.sh"
  printf 'kind=scout\nproject=fixture\n' > "$fixture_home/state/task.meta"
  printf 'paused: fixture pause\n' > "$fixture_home/state/task.status"
  mkfifo "$release"
  export FM_TEST_RELEASE="$release"
  FM_HOME="$fixture_home" "$mirror/bin/fm-heartbeat.sh" --write &
  heartbeat=$!
  wait_for_entry "$fixture_home/entries"
  started=$SECONDS
  if ! FM_HOME="$fixture_home" FM_HOME_SUMMARY_TIMEOUT=6 "$mirror/bin/fm-home-summary-refresh.sh" --best-effort; then
    printf 'release\n' > "$release" &
    fail "a summary refresh queued behind the heartbeat failed"
  fi
  elapsed=$((SECONDS - started))
  [ -e "$fixture_home/state/.home-summary-refresh.backoff" ] && { printf 'release\n' > "$release" & fail "a summary refresh that only waited for the heartbeat entered backoff"; }
  [ -s "$fixture_home/state/.home-summary-refresh.log" ] && { printf 'release\n' > "$release" & fail "a summary refresh that only waited for the heartbeat logged a failure: $(cat "$fixture_home/state/.home-summary-refresh.log")"; }
  [ "$elapsed" -lt 6 ] || { printf 'release\n' > "$release" & fail "the queued summary refresh spent its whole deadline waiting (${elapsed}s)"; }
  printf 'release\n' > "$release"
  wait "$heartbeat" || fail "the slow heartbeat failed"
  jq -e '.snapshot.ok == true' "$fixture_home/state/heartbeat.json" >/dev/null || fail "the heartbeat did not publish its collection"
  FM_HOME="$fixture_home" FM_HOME_SUMMARY_TIMEOUT=30 "$mirror/bin/fm-home-summary-refresh.sh" --best-effort \
    || fail "the next summary trigger failed"
  jq -e '.schema == "fm-secondmate-home-summary.v1"' "$fixture_home/state/home-summary.json" >/dev/null \
    || fail "the next summary trigger did not publish once the collector lock was free"
  pass "a summary refresh queued behind a slow heartbeat skips its cycle without failing or backing off"
}

if [ "$#" -gt 0 ]; then
  for test in "$@"; do "$test"; done
else
  test_heartbeat_entrypoint_coalesces
  test_summary_entrypoint_coalesces
  test_summary_if_idle_try_does_not_take_the_queue_slot
  test_summary_queued_behind_slow_heartbeat_skips_without_backoff
  test_snapshot_entrypoint_shares_only_overlapping_results
  test_snapshot_modes_reuse_task_observations
  test_snapshot_empty_endpoint_probe_is_not_reused
  test_snapshot_refresh_respects_newer_observations
  test_snapshot_stale_observation_is_served_while_revalidating
  test_snapshot_read_fanout_follows_host_load
  test_snapshot_reuse_follows_turn_starts_and_classifier_vocabulary
  test_snapshot_modes_and_failures_remain_independent
  test_snapshot_change_during_collection_requires_a_fresh_pass
  test_snapshot_turn_start_during_collection_requires_a_fresh_pass
  test_snapshot_preserves_stage_descriptor_and_recovers_dead_owner
  test_contribution_inventory_does_not_wait_for_worker_probes
  test_snapshot_detached_probe_cannot_hold_output_capture_open
  test_snapshot_relay_failure_is_not_success
  test_snapshot_publication_failure_keeps_the_observation
  test_snapshot_signal_stopped_holder_is_not_shared
  test_snapshot_unwritable_state_collects_without_the_lock
  test_snapshot_dead_lock_in_unwritable_state_collects_without_the_lock
fi
