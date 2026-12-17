#!/usr/bin/env bash
set -euo pipefail
ROOT={run-worktree}
EV=~/.no-mistakes/evidence/01MA06PTT050J2QKYW72PFVKPB
WORK="$EV/muse-hint-live"
LAB_HELPER="$ROOT/bin/fm-herdr-lab.sh"
ORIGINAL_PATH=$PATH
mkdir -p "$WORK"
SESSION=$("$LAB_HELPER" name muse-hint-live)
TMP_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/fm-muse-hint.XXXXXX")
cleanup() {
  local rc=$?
  trap - EXIT
  PATH="$ORIGINAL_PATH" "$LAB_HELPER" teardown "$SESSION" > "$WORK/teardown.log" 2>&1 || rc=1
  rm -rf "$TMP_ROOT"
  exit "$rc"
}
trap cleanup EXIT
fail() { printf 'not ok - %s\n' "$*" >&2; exit 1; }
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
exec env PATH="$ORIGINAL_PATH" "$LAB_HELPER" run "$SESSION" "${args[@]}"
WRAPPER
chmod +x "$TMP_ROOT/herdr"
export SESSION LAB_HELPER ORIGINAL_PATH
"$LAB_HELPER" provision "$SESSION" > "$WORK/provision.log" 2>&1 || fail "lab provision failed"
mkdir -p "$TMP_ROOT/bin" "$TMP_ROOT/config" "$TMP_ROOT/data"
mv "$TMP_ROOT/herdr" "$TMP_ROOT/bin/herdr"
export PATH="$TMP_ROOT/bin:$ORIGINAL_PATH"
. "$ROOT/bin/backends/herdr.sh"
lab() { env PATH="$ORIGINAL_PATH" "$LAB_HELPER" run "$SESSION" "$@"; }
WS_JSON=$(lab workspace create --cwd "$ROOT" --label fm-muse-hint --no-focus) || fail "workspace create failed"
PANE=$(printf '%s' "$WS_JSON" | jq -er '.result.root_pane.pane_id') || fail "no pane id"
TARGET="$SESSION:$PANE"
lab pane run "$PANE" "env XDG_CONFIG_HOME='$TMP_ROOT/config' XDG_DATA_HOME='$TMP_ROOT/data' MUSE_EXPERIMENTAL_FOREIGN_PERSONAL_CONTEXT_KILL=on muse --provider echo --yolo 'echo hello'" > "$WORK/launch.log" 2>&1 || fail "Muse launch failed"
found=0
body=''
for _ in $(seq 1 90); do
  cap=$(lab pane read "$PANE" --source visible 2>/dev/null || true)
  printf '%s\n' "$cap" > "$WORK/last-pane.txt"
  if _fm_composer_muse_prompt_row "$cap"; then
    body=$(_fm_composer_muse_body "$cap" "$FM_COMPOSER_MUSE_PROMPT_ROW")
    if [ -n "$body" ] && ! _fm_composer_muse_suggestion_matches "$body" && [ "${#body}" -lt 24 ]; then
      body=''
    fi
    if [ -n "$body" ]; then
      printf '%s\n' "$cap" > "$WORK/hint-pane.txt"
      verdict=$(fm_backend_herdr_composer_state "$TARGET")
      if [ "$verdict" = empty ]; then
        found=1
        break
      fi
    fi
  fi
  sleep 1
done
[ "$found" = 1 ] || fail "no real Muse catalogue hint rendered, or the hint did not read empty"
content=$(fm_backend_herdr_composer_content "$TARGET")
[ -z "$content" ] || fail "real hint extracted as operator content: $content"
printf 'scenario=real-catalogue-hint verdict=empty content-bytes=0 hint=%s\n' "$body"
DRAFT='FM_HINT_DRAFT_9527'
fm_backend_herdr_send_literal "$TARGET" "$DRAFT" || fail "could not type over real hint"
for _ in $(seq 1 30); do
  cap=$(lab pane read "$PANE" --source visible 2>/dev/null || true)
  case "$cap" in *"$DRAFT"*) break ;; esac
  sleep 0.2
done
printf '%s\n' "$cap" > "$WORK/hint-typed-pane.txt"
[ "$(fm_backend_herdr_composer_state "$TARGET")" = pending ] || fail "typed draft over hint was not pending"
[ "$(fm_backend_herdr_composer_content "$TARGET")" = "$DRAFT" ] || fail "typed hint draft content mismatch"
printf 'scenario=typed-over-real-hint verdict=pending content=%s\n' "$DRAFT"
printf 'ok - real Muse catalogue hint reads empty and typed text stays pending\n'
