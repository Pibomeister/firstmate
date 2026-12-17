#!/usr/bin/env bash
set -euo pipefail

ROOT={run-worktree}
EV=~/.no-mistakes/evidence/01MA06PTT050J2QKYW72PFVKPB
WORK="$EV/muse-live-r2"
LAB_HELPER="$ROOT/bin/fm-herdr-lab.sh"
ORIGINAL_PATH=$PATH
mkdir -p "$WORK"
SESSION=$("$LAB_HELPER" name muse-live-r2)
TMP_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/fm-muse-live-r2.XXXXXX")
CHECKED=0

cleanup() {
  local rc=$?
  trap - EXIT
  if ! PATH="$ORIGINAL_PATH" "$LAB_HELPER" teardown "$SESSION" > "$WORK/teardown.log" 2>&1; then
    rc=1
  fi
  rm -rf "$TMP_ROOT"
  if [ "$CHECKED" = 1 ] && [ "$rc" -eq 0 ]; then
    printf 'ok - live Muse placeholder, submit, refusal recovery, draft protection, and shell exit\n'
  fi
  exit "$rc"
}
trap cleanup EXIT

fail() {
  printf 'not ok - %s\n' "$*" >&2
  exit 1
}

cat > "$TMP_ROOT/herdr" <<'WRAPPER'
#!/usr/bin/env bash
set -u
args=("$@")
n=${#args[@]}
if [ "$n" -ge 2 ] && [ "${args[$((n-2))]}" = --session ]; then
  [ "${args[$((n-1))]}" = "$SESSION" ] || exit 97
  args=("${args[@]:0:$((n-2))}")
else
  exit 98
fi
{
  printf '%q ' "${args[@]}"
  printf '\n'
} >> "$COMMAND_LOG"
exec env PATH="$ORIGINAL_PATH" "$LAB_HELPER" run "$SESSION" "${args[@]}"
WRAPPER
chmod +x "$TMP_ROOT/herdr"

export SESSION LAB_HELPER ORIGINAL_PATH
export COMMAND_LOG="$WORK/herdr-commands.log"
: > "$COMMAND_LOG"
printf '%s\n' "$SESSION" > "$WORK/session.txt"
"$LAB_HELPER" provision "$SESSION" > "$WORK/provision.log" 2>&1 || fail "could not provision Herdr lab"
mkdir -p "$TMP_ROOT/bin" "$TMP_ROOT/config" "$TMP_ROOT/data"
mv "$TMP_ROOT/herdr" "$TMP_ROOT/bin/herdr"
export PATH="$TMP_ROOT/bin:$ORIGINAL_PATH"

# All adapter CLI traffic goes through the guarded lab wrapper above.
. "$ROOT/bin/backends/herdr.sh"
. "$ROOT/bin/fm-busy-lib.sh"
lab() { env PATH="$ORIGINAL_PATH" "$LAB_HELPER" run "$SESSION" "$@"; }

WS_JSON=$(lab workspace create --cwd "$ROOT" --label fm-muse-live-r2 --no-focus) || fail "workspace create failed"
printf '%s\n' "$WS_JSON" > "$WORK/workspace.json"
PANE=$(printf '%s' "$WS_JSON" | jq -er '.result.root_pane.pane_id') || fail "workspace returned no pane"
TARGET="$SESSION:$PANE"
printf '%s\n' "$TARGET" > "$WORK/target.txt"
lab pane run "$PANE" "env XDG_CONFIG_HOME='$TMP_ROOT/config' XDG_DATA_HOME='$TMP_ROOT/data' MUSE_EXPERIMENTAL_FOREIGN_PERSONAL_CONTEXT_KILL=on muse --provider echo --yolo 'Firstmate Muse live validation'" > "$WORK/launch.log" 2>&1 || fail "Muse launch failed"

idle=0
for _ in $(seq 1 90); do
  lab pane read "$PANE" --source visible > "$WORK/idle-pane.txt" 2>/dev/null || true
  if grep -q 'Voice input' "$WORK/idle-pane.txt" && grep -q 'YOLO' "$WORK/idle-pane.txt"; then
    idle=1
    break
  fi
  sleep 1
done
[ "$idle" = 1 ] || fail "Muse did not render its idle composer"
idle_verdict=$(fm_backend_herdr_composer_state "$TARGET")
[ "$idle_verdict" = empty ] || fail "idle Muse placeholder classified as $idle_verdict"
idle_content=$(fm_backend_herdr_composer_content "$TARGET")
[ -z "$idle_content" ] || fail "idle Muse placeholder extracted as draft: $idle_content"
printf 'scenario=idle-placeholder verdict=%s content-bytes=%s\n' "$idle_verdict" "${#idle_content}"

DRAFT='FM_OPERATOR_DRAFT_9527'
fm_backend_herdr_send_literal "$TARGET" "$DRAFT" || fail "could not type operator draft"
for _ in $(seq 1 30); do
  lab pane read "$PANE" --source visible > "$WORK/typed-pane.txt" 2>/dev/null || true
  grep -q "$DRAFT" "$WORK/typed-pane.txt" && break
  sleep 0.2
done
grep -q "$DRAFT" "$WORK/typed-pane.txt" || fail "typed draft did not render"
typed_verdict=$(fm_backend_herdr_composer_state "$TARGET")
[ "$typed_verdict" = pending ] || fail "real operator draft classified as $typed_verdict"
typed_content=$(fm_backend_herdr_composer_content "$TARGET")
[ "$typed_content" = "$DRAFT" ] || fail "operator draft content changed: $typed_content"
printf 'scenario=typed-draft verdict=%s content=%s\n' "$typed_verdict" "$typed_content"
fm_backend_herdr_send_key "$TARGET" C-u >/dev/null || fail "could not clear operator draft"
for _ in $(seq 1 30); do
  [ "$(fm_backend_herdr_composer_state "$TARGET")" = empty ] && break
  sleep 0.2
done
[ "$(fm_backend_herdr_composer_state "$TARGET")" = empty ] || fail "operator draft did not clear"

NORMAL_TOKEN='FM_MUSE_ROUNDTRIP_9527'
normal_verdict=$(fm_backend_herdr_send_text_submit "$TARGET" "$NORMAL_TOKEN" 3 0.2 0.2) || fail "ordinary submit command failed"
[ "$normal_verdict" = empty ] || fail "ordinary Muse submit returned $normal_verdict"
lab pane read "$PANE" --source recent --lines 200 > "$WORK/normal-submit-pane.txt" 2>/dev/null || true
SESSION_LOG=$(fm_busy_muse_matching_logs "$TMP_ROOT/data/muse/sessions" "$ROOT" 2>/dev/null | head -1)
[ -n "$SESSION_LOG" ] && [ -f "$SESSION_LOG" ] || fail "could not locate the isolated Muse session log"
grep -q "$NORMAL_TOKEN" "$SESSION_LOG" || fail "ordinary submit was not persisted in Muse's session log"
printf 'scenario=ordinary-submit verdict=%s persisted-token=%s\n' "$normal_verdict" "$NORMAL_TOKEN"
cp "$SESSION_LOG" "$WORK/muse-session-before-refusal.jsonl"
chmod a-w "$SESSION_LOG"

fm_backend_herdr_send_literal "$TARGET" 'echo after freeze' || fail "could not type refusal reproduction"
fm_backend_herdr_send_key "$TARGET" Enter >/dev/null || fail "could not submit refusal reproduction"
refused=0
for _ in $(seq 1 50); do
  lab pane read "$PANE" --source visible > "$WORK/refusal-frozen-pane.txt" 2>/dev/null || true
  if grep -q 'Message not sent' "$WORK/refusal-frozen-pane.txt" && grep -q 'ack withheld' "$WORK/refusal-frozen-pane.txt"; then
    refused=1
    break
  fi
  sleep 0.2
done
[ "$refused" = 1 ] || fail "Muse did not reproduce the admission durability refusal"
grep -q 'echo after freeze' "$WORK/refusal-frozen-pane.txt" || fail "refusal did not retain the submitted draft"
frozen_verdict=$(fm_backend_herdr_composer_state "$TARGET")
[ "$frozen_verdict" = pending ] || fail "frozen draft classified as $frozen_verdict"
printf 'scenario=real-refusal warning=ack-withheld retained-draft=%s\n' "$frozen_verdict"

recovery_start=$(wc -l < "$COMMAND_LOG")
rc=0
fm_backend_herdr_muse_admission_recover "$TARGET" 'echo after freeze' || rc=$?
recovery_end=$(wc -l < "$COMMAND_LOG")
[ "$rc" -eq 0 ] || fail "direct admission recovery returned $rc"
lab pane read "$PANE" --source visible > "$WORK/refusal-recovered-pane.txt" 2>/dev/null || true
recovered_verdict=$(fm_backend_herdr_composer_state "$TARGET")
[ "$recovered_verdict" = empty ] || fail "recovery left composer $recovered_verdict"
awk -v s="$recovery_start" -v e="$recovery_end" 'NR>s && NR<=e' "$COMMAND_LOG" > "$WORK/direct-recovery-commands.log"
grep -q 'ctrl+u' "$WORK/direct-recovery-commands.log" || fail "recovery did not clear the owned draft"
if grep -Eq 'pane send-keys .*enter' "$WORK/direct-recovery-commands.log"; then
  fail "recovery pressed Enter"
fi
printf 'scenario=owned-recovery rc=%s resulting-composer=%s\n' "$rc" "$recovered_verdict"

adapter_start=$(wc -l < "$COMMAND_LOG")
adapter_verdict=$(fm_backend_herdr_send_text_submit "$TARGET" 'echo adapter freeze' 3 0.1 0.1) || fail "adapter refused-submit command failed"
adapter_end=$(wc -l < "$COMMAND_LOG")
[ "$adapter_verdict" = send-failed ] || fail "adapter refusal returned $adapter_verdict"
awk -v s="$adapter_start" -v e="$adapter_end" 'NR>s && NR<=e' "$COMMAND_LOG" > "$WORK/adapter-refusal-commands.log"
adapter_enters=$(grep -Ec 'pane send-keys .*enter' "$WORK/adapter-refusal-commands.log" || true)
adapter_clears=$(grep -Ec 'pane send-keys .*ctrl\+u' "$WORK/adapter-refusal-commands.log" || true)
[ "$adapter_enters" -eq 1 ] || fail "adapter sent $adapter_enters Enters after refusal"
[ "$adapter_clears" -eq 1 ] || fail "adapter sent $adapter_clears clears after refusal"
lab pane read "$PANE" --source visible > "$WORK/adapter-refusal-recovered-pane.txt" 2>/dev/null || true
[ "$(fm_backend_herdr_composer_state "$TARGET")" = empty ] || fail "adapter refusal left a stuck draft"
printf 'scenario=adapter-refusal verdict=%s enters=%s ctrl-u=%s\n' "$adapter_verdict" "$adapter_enters" "$adapter_clears"

FOREIGN='FM_FOREIGN_OPERATOR_DRAFT_9527'
fm_backend_herdr_send_literal "$TARGET" "$FOREIGN" || fail "could not type foreign draft"
foreign_start=$(wc -l < "$COMMAND_LOG")
rc=0
fm_backend_herdr_muse_admission_recover "$TARGET" 'echo adapter freeze' || rc=$?
foreign_end=$(wc -l < "$COMMAND_LOG")
[ "$rc" -eq 2 ] || fail "foreign draft recovery returned $rc instead of protection"
awk -v s="$foreign_start" -v e="$foreign_end" 'NR>s && NR<=e' "$COMMAND_LOG" > "$WORK/foreign-draft-commands.log"
if grep -Eq 'pane send-keys|pane send-text' "$WORK/foreign-draft-commands.log"; then
  fail "foreign draft received recovery input"
fi
lab pane read "$PANE" --source visible > "$WORK/foreign-draft-preserved-pane.txt" 2>/dev/null || true
[ "$(fm_backend_herdr_composer_content "$TARGET")" = "$FOREIGN" ] || fail "foreign draft was not preserved"
printf 'scenario=foreign-draft rc=%s preserved=%s\n' "$rc" "$FOREIGN"
fm_backend_herdr_send_key "$TARGET" C-u >/dev/null || fail "could not clear foreign draft after check"
for _ in $(seq 1 30); do
  [ "$(fm_backend_herdr_composer_state "$TARGET")" = empty ] && break
  sleep 0.2
done
[ "$(fm_backend_herdr_composer_state "$TARGET")" = empty ] || fail "foreign draft cleanup failed"

exit_start=$(wc -l < "$COMMAND_LOG")
exit_verdict=$(fm_backend_herdr_send_text_submit "$TARGET" '/exit' 2 0.1 0.1) || fail "Muse /exit command failed"
exit_end=$(wc -l < "$COMMAND_LOG")
awk -v s="$exit_start" -v e="$exit_end" 'NR>s && NR<=e' "$COMMAND_LOG" > "$WORK/exit-commands.log"
[ "$exit_verdict" = unknown ] || fail "Muse /exit with stale warning returned $exit_verdict"
lab pane read "$PANE" --source visible > "$WORK/exit-shell-pane.txt" 2>/dev/null || true
shell_state=$(fm_backend_herdr_pane_process_state "$SESSION" "$PANE")
[ "$shell_state" = shell ] || fail "Muse /exit did not return to the launching shell: $shell_state"
exit_enters=$(grep -Ec 'pane send-keys .*enter' "$WORK/exit-commands.log" || true)
[ "$exit_enters" -eq 1 ] || fail "Muse /exit received $exit_enters Enters"
printf 'scenario=exit-with-stale-warning verdict=%s process=%s enters=%s\n' "$exit_verdict" "$shell_state" "$exit_enters"

CHECKED=1
