#!/bin/bash
set -u
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
export FM_HOME="$ROOT/.validation/lab2" ORCA_USER_DATA_PATH="$ROOT/.validation/orca-profile" FM_ORCA_CLI_CACHE=0
STATE="$FM_HOME/state"
unset ORCA_TERMINAL_HANDLE TERM_PROGRAM FM_SUPERVISOR_TARGET FM_SUPERVISOR_BACKEND FM_HANDOFF_NONCE TMUX TMUX_PANE ZELLIJ HERDR_ENV
EVIDENCE=~/.no-mistakes/evidence/01M8XKYE458MR5YXQFX73VAAFY
exec > "$EVIDENCE/daemon-live-probe.txt" 2>&1
limit=$((SECONDS + 120))
while [ ! -e "$FM_HOME/probe.claim-ready" ] && [ "$SECONDS" -lt "$limit" ]; do sleep 0.1; done
[ -e "$FM_HOME/probe.claim-ready" ] || exit 2
failed=0
printf 'real_tool_shell=%s parent=%s thread=%s session=%s\n' "$$" "$PPID" "${CODEX_THREAD_ID:-}" "${CODEX_SESSION_ID:-}"
. "$ROOT/bin/fm-session-lock-lib.sh"
. "$ROOT/bin/fm-handoff-lib.sh"
pid=$$
for hop in 1 2 3 4 5 6 7 8 9 10; do
  comm=$(fm_ps_comm "$pid")
  class=$(fm_codex_process_class "$pid" || true)
  printf 'ancestor pid=%s comm=%s codex_class=%s\n' "$pid" "$comm" "$class"
  [ "$class" != daemon ] || break
  pid=$(fm_ps_ppid "$pid")
done
printf 'harness_ancestry='; fm_harness_ancestry_pids; printf '\n'
target=$(discover_supervisor_target); trc=$?
backend=$(discover_supervisor_backend); brc=$?
printf 'without_nonce target_exit=%s target=%s backend_exit=%s backend=%s\n' "$trc" "$target" "$brc" "$backend"
[ "$trc:$target:$brc:$backend" = '3::3:' ] || failed=1
nonce=$(jq -r .nonce "$STATE/.handoff-pending")
sha=$(shasum -a 256 "$FM_HOME/handoff.md" | awk '{print $1}')
before=$(cat "$STATE/.lock")
cp "$STATE/.lock-session" "$EVIDENCE/daemon-before-refusals-session.txt"
cp "$STATE/.lease-live-fixture" "$EVIDENCE/daemon-before-refusals-lease.txt"
bad_rc=0
bash "$ROOT/bin/fm-handoff-ack.sh" "$nonce" bad-hash || bad_rc=$?
printf 'wrong_hash_exit=%s lock_before=%s lock_after=%s\n' "$bad_rc" "$before" "$(cat "$STATE/.lock")"
[ "$bad_rc" -eq 1 ] && [ "$before" = "$(cat "$STATE/.lock")" ] || failed=1
cmp "$STATE/.lock-session" "$EVIDENCE/daemon-before-refusals-session.txt" || failed=1
cmp "$STATE/.lease-live-fixture" "$EVIDENCE/daemon-before-refusals-lease.txt" || failed=1
bad_rc=0
ORCA_TERMINAL_HANDLE=term_wrong_boundary bash "$ROOT/bin/fm-handoff-ack.sh" "$nonce" "$sha" || bad_rc=$?
printf 'wrong_handle_exit=%s lock_before=%s lock_after=%s\n' "$bad_rc" "$before" "$(cat "$STATE/.lock")"
[ "$bad_rc" -eq 1 ] && [ "$before" = "$(cat "$STATE/.lock")" ] || failed=1
cmp "$STATE/.lock-session" "$EVIDENCE/daemon-before-refusals-session.txt" || failed=1
cmp "$STATE/.lease-live-fixture" "$EVIDENCE/daemon-before-refusals-lease.txt" || failed=1
python3 "$ROOT/.validation/metadata-outage.py" "$ROOT" > "$EVIDENCE/daemon-late-outage.txt" 2>&1 &
watcher=$!
while [ ! -e "$FM_HOME/outage-watch.ready" ]; do sleep 0.05; done
bad_rc=0
env -u ORCA_CLI_COMMAND -u ORCA_CLI_HANDOFF PATH=/opt/homebrew/opt/node@24/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin \
  bash "$ROOT/bin/fm-handoff-ack.sh" "$nonce" "$sha" || bad_rc=$?
touch "$FM_HOME/late-ack.done"
wait "$watcher"
printf 'late_publication_outage_exit=%s lock_before=%s lock_after=%s\n' "$bad_rc" "$before" "$(cat "$STATE/.lock")"
[ "$bad_rc" -eq 1 ] && [ "$before" = "$(cat "$STATE/.lock")" ] || failed=1
cmp "$STATE/.lock-session" "$EVIDENCE/daemon-before-refusals-session.txt" || failed=1
cmp "$STATE/.lease-live-fixture" "$EVIDENCE/daemon-before-refusals-lease.txt" || failed=1
[ -e "$FM_HOME/outage.injected" ] || failed=2
printf 'probe_finished exit=%s\n' "$failed"
printf '%s\n' "$failed" > "$FM_HOME/probe.exit"
exit "$failed"
