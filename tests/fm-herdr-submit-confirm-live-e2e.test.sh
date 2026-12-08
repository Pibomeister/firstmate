#!/usr/bin/env bash
# Live Herdr submit-confirmation guard (live-harness-optin family).
#
# Herdr's native agent_status can stay idle for a whole landed Claude turn, and
# a busy-queued Enter can keep proven pending text visible. A stub cannot prove
# either signal. This guard launches real Claude Code in an isolated Herdr lab
# and requires fm_backend_herdr_send_text_submit to report empty for a landed
# idle steer. It then requires the same submit path to prove and submit typed
# slash commands behind the command popup Claude renders below the composer
# (the fm-control exit breakage on 2.1.283, and on 2.1.291 the popup's selected
# row carrying a `❯` marker of its own): /context must confirm delivered,
# render its report, and leave the agent alive, and /exit must actually exit
# the agent. Last, in a second pane, it stops Claude just before each send so
# the payload draws late: a 2s stop must still be proven and submitted, and a
# stop longer than the proof wait must get no key at all and leave the whole
# payload in the composer. It fails naming the harness and version rather than
# degrading quietly.
#
# Run explicitly with FM_HERDR_SUBMIT_CONFIRM_LIVE=1 after a Herdr or Claude
# upgrade, and before trusting a refreshed docs/verification/runtime-backends.md
# "Herdr submit confirmation" entry.
# Every Herdr call, including adapter calls, is routed through bin/fm-herdr-lab.sh.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LAB_HELPER=${HERDR_LAB_HELPER:-$ROOT/bin/fm-herdr-lab.sh}

fail() { printf 'not ok - %s\n' "$1" >&2; exit 1; }
pass() { printf 'ok - %s\n' "$1"; }

fm_live_gate opt-in FM_HERDR_SUBMIT_CONFIRM_LIVE herdr jq claude

[ -x "$LAB_HELPER" ] || fail "FM_HERDR_SUBMIT_CONFIRM_LIVE=1 but the Herdr lab helper is not executable at $LAB_HELPER"

# shellcheck source=tests/herdr-test-safety.sh
. "$ROOT/tests/herdr-test-safety.sh"
herdr_forget_inherited_pane

ORIGINAL_PATH=$PATH
SESSION=$("$LAB_HELPER" name herdr-submit-confirm-live)
TMP_ROOT=$(mktemp -d "$(cd "${TMPDIR:-/tmp}" && pwd -P)/fm-herdr-submit-confirm-live.XXXXXX")
FAKEBIN="$TMP_ROOT/fakebin"
mkdir -p "$FAKEBIN"
CHECKED=0

cleanup() {
  local rc=$?
  trap - EXIT
  if ! PATH="$ORIGINAL_PATH" "$LAB_HELPER" teardown "$SESSION"; then
    rc=1
  fi
  rm -rf "$TMP_ROOT"
  exit "$rc"
}
trap cleanup EXIT

cat > "$FAKEBIN/herdr" <<EOF
#!/usr/bin/env bash
set -u
args=("\$@")
n=\${#args[@]}
if [ "\$n" -ge 2 ] && [ "\${args[\$((n-2))]}" = --session ]; then
  [ "\${args[\$((n-1))]}" = "$SESSION" ] || { echo "wrapper refused foreign session" >&2; exit 97; }
  args=("\${args[@]:0:\$((n-2))}")
else
  echo "wrapper requires trailing --session $SESSION" >&2
  exit 98
fi
exec env PATH="$ORIGINAL_PATH" "$LAB_HELPER" run "$SESSION" "\${args[@]}"
EOF
chmod +x "$FAKEBIN/herdr"

"$LAB_HELPER" provision "$SESSION" || fail "could not provision the isolated Herdr lab"
export PATH="$FAKEBIN:$ORIGINAL_PATH"

# shellcheck source=/dev/null
. "$ROOT/bin/backends/herdr.sh"

lab() { env PATH="$ORIGINAL_PATH" "$LAB_HELPER" run "$SESSION" "$@"; }
WS_JSON=$(lab workspace create --cwd "$ROOT" --label fm-submitlive --no-focus) \
  || fail "could not create the isolated submit-confirm workspace"
PANE=$(printf '%s' "$WS_JSON" | jq -er '.result.root_pane.pane_id') \
  || fail "workspace create did not return a pane id"
TARGET="$SESSION:$PANE"
VERSION=$(PATH="$ORIGINAL_PATH" claude --version 2>/dev/null | head -1 || printf 'version-unknown')
HERDR_VER=$(PATH="$ORIGINAL_PATH" herdr --version 2>/dev/null | head -1 || printf 'herdr-unknown')

lab pane run "$PANE" "CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=false CLAUDE_CODE_SEND_FEEDBACK=0 claude --dangerously-skip-permissions --settings '{\"feedbackDrafts\":\"off\"}'" >/dev/null \
  || fail "could not launch Claude Code ($VERSION) in the isolated Herdr pane"

idle=0
trusted=0
i=0
while [ "$i" -lt 60 ]; do
  screen=$(lab pane read "$PANE" --source visible 2>/dev/null || true)
  case "$screen" in
    *'bypass permissions on'*)
      # The composer footer means Claude is past any folder-trust prompt. Herdr
      # can report the agent idle while that prompt is still up, so the wait
      # keys off the rendered composer rather than the native status alone.
      st=$(lab agent get "$PANE" 2>/dev/null | jq -r '.result.agent.agent_status // empty')
      case "$st" in idle|done) idle=1; break ;; esac
      ;;
    *'Yes, I trust this folder'*)
      # A fresh checkout path stops on Claude's folder-trust prompt, which the
      # pre-send proof would read as a non-empty composer. Accept it once and
      # keep waiting for a real idle composer; the accepted dialog stays in the
      # viewport. The prompt preselects "No, exit", so move to "Yes" before
      # confirming; a bare Enter quits Claude.
      if [ "$trusted" = 0 ]; then
        trusted=1
        lab pane send-keys "$PANE" down enter >/dev/null \
          || fail "could not accept Claude's folder-trust prompt"
      fi
      ;;
  esac
  i=$((i + 1))
  sleep 1
done
[ "$idle" = 1 ] || fail "Claude Code ($VERSION) on $HERDR_VER never rendered an idle composer in the lab pane"

TOKEN="FMHERDRPONG$$_$RANDOM"
verdict=$(fm_backend_herdr_send_text_submit "$TARGET" "Reply with exactly $TOKEN and nothing else." 3 0.4 0.4) \
  || fail "send_text_submit failed to run against Claude Code ($VERSION) on $HERDR_VER"
CHECKED=1
[ "$verdict" = empty ] \
  || fail "Claude Code ($VERSION) on $HERDR_VER: a landed idle steer must confirm empty, got '$verdict'"

# Confirm the instruction reached Claude, not merely that the composer cleared.
# The token occurs once in the submitted prompt and once in Claude's reply.
landed=0
i=0
screen=''
while [ "$i" -lt 45 ]; do
  screen=$(lab pane read "$PANE" --source recent --lines 200 2>/dev/null || true)
  occurrences=$(printf '%s\n' "$screen" | grep -F -c "$TOKEN" || true)
  if [ "$occurrences" -ge 2 ]; then
    landed=1
    break
  fi
  i=$((i + 1))
  sleep 1
done
[ "$landed" = 1 ] \
  || fail "Claude Code ($VERSION) on $HERDR_VER: submit reported '$verdict' but the expected reply never rendered"
pass "live Herdr submit confirm: Claude Code ($VERSION) on $HERDR_VER reports empty and renders the requested reply in isolated session $SESSION"

# Away-mode digests start with U+2063, which Claude's composer read-back drops.
# The pre-Enter proof must still accept the rest of the payload.
# shellcheck source=bin/fm-operational-input.sh
. "$ROOT/bin/fm-operational-input.sh"
i=0
while [ "$i" -lt 45 ]; do
  st=$(lab agent get "$PANE" 2>/dev/null | jq -r '.result.agent.agent_status // empty')
  case "$st" in idle|done) break ;; esac
  i=$((i + 1))
  sleep 1
done
OP_TOKEN="FMHERDROPPONG$$_$RANDOM"
op_text=
fm_operational_input_encode away-supervisor "Reply with exactly $OP_TOKEN and nothing else." op_text \
  || fail "could not encode an away-supervisor payload"
verdict=$(fm_backend_herdr_send_text_submit "$TARGET" "$op_text" 3 0.4 0.4) \
  || fail "send_text_submit failed to run an operational payload against Claude Code ($VERSION) on $HERDR_VER"
[ "$verdict" = empty ] \
  || fail "Claude Code ($VERSION) on $HERDR_VER: a landed U+2063 operational payload must confirm empty, got '$verdict'"
landed=0
i=0
while [ "$i" -lt 45 ]; do
  screen=$(lab pane read "$PANE" --source recent --lines 200 2>/dev/null || true)
  occurrences=$(printf '%s\n' "$screen" | grep -F -c "$OP_TOKEN" || true)
  if [ "$occurrences" -ge 2 ]; then
    landed=1
    break
  fi
  i=$((i + 1))
  sleep 1
done
[ "$landed" = 1 ] \
  || fail "Claude Code ($VERSION) on $HERDR_VER: operational submit reported '$verdict' but the expected reply never rendered"
pass "live Herdr submit confirm: Claude Code ($VERSION) on $HERDR_VER submits a U+2063 away-supervisor payload whose read-back drops the mark"

# fm-send routes any text with a leading `/` through this same typed submit, so
# a slash command that does not end the session must also be proven behind the
# popup and confirm delivered. /context is a local command that spends no model
# tokens; its report must render, the agent must stay registered afterwards,
# and its composer must be empty again. Claude Code 2.1.291 marks the popup's
# selected row with a `❯` of its own, which the composer read must not take for
# the typed command.
i=0
while [ "$i" -lt 45 ]; do
  st=$(lab agent get "$PANE" 2>/dev/null | jq -r '.result.agent.agent_status // empty')
  case "$st" in idle|done) break ;; esac
  i=$((i + 1))
  sleep 1
done
verdict=$(fm_backend_herdr_send_text_submit "$TARGET" '/context' 3 0.4 1.2) \
  || fail "send_text_submit failed to run the /context submission against Claude Code ($VERSION) on $HERDR_VER"
[ "$verdict" = empty ] \
  || fail "Claude Code ($VERSION) on $HERDR_VER: a typed /context behind its command popup must confirm empty, got '$verdict'"
# Confirm /context ran, not merely that the composer cleared: its report opens
# with a `Context Usage` heading, which the popup's lowercase description does
# not match. The report can run to hundreds of rows, so the read reaches far
# enough back to keep its heading.
rendered=0
i=0
while [ "$i" -lt 45 ]; do
  screen=$(lab pane read "$PANE" --source recent --lines 1000 2>/dev/null || true)
  case "$screen" in
    *'Context Usage'*) rendered=1; break ;;
  esac
  i=$((i + 1))
  sleep 1
done
[ "$rendered" = 1 ] \
  || fail "Claude Code ($VERSION) on $HERDR_VER: /context reported '$verdict' but its Context Usage report never rendered"
lab agent get "$PANE" >/dev/null 2>&1 \
  || fail "Claude Code ($VERSION) on $HERDR_VER: the agent is no longer registered after /context"
[ "$(fm_backend_herdr_composer_state "$TARGET")" = empty ] \
  || fail "Claude Code ($VERSION) on $HERDR_VER: the composer did not read empty after the /context submission"
pass "live Herdr submit confirm: Claude Code ($VERSION) on $HERDR_VER proves and submits a typed /context behind its command popup and renders its report"

# The fm-control exit regression: a typed slash command (/exit) makes Claude
# Code 2.1.283 render its command popup between the composer and the pane
# bottom, which pushed the composer above the old bounded proof read - the
# typed command was judged unsent, cleared, and never submitted. The viewport
# capture must prove the typed /exit and submit it; Claude must actually
# exit. This scenario runs last in its pane because it ends that pane's Claude
# process.
i=0
while [ "$i" -lt 45 ]; do
  st=$(lab agent get "$PANE" 2>/dev/null | jq -r '.result.agent.agent_status // empty')
  case "$st" in idle|done) break ;; esac
  i=$((i + 1))
  sleep 1
done
verdict=$(fm_backend_herdr_send_text_submit "$TARGET" '/exit' 3 0.4 1.2) \
  || fail "send_text_submit failed to run the /exit submission against Claude Code ($VERSION) on $HERDR_VER"
[ "$verdict" != send-failed ] \
  || fail "Claude Code ($VERSION) on $HERDR_VER: a typed /exit behind its command popup was judged unsent and cleared instead of submitted"
exited=0
i=0
while [ "$i" -lt 30 ]; do
  if ! lab agent get "$PANE" >/dev/null 2>&1; then exited=1; break; fi
  i=$((i + 1))
  sleep 1
done
[ "$exited" = 1 ] \
  || fail "Claude Code ($VERSION) on $HERDR_VER: the /exit submission reported '$verdict' but the agent never exited"
pass "live Herdr submit confirm: Claude Code ($VERSION) on $HERDR_VER proves and submits a typed /exit behind its command popup"

# A loaded host draws typed input seconds after the pane accepted it. The old
# single proof read then saw an empty composer, pressed Ctrl+U into it, and the
# late press deleted only the last wrapped row, leaving the head as foreign
# text that every later doorbell ring skipped. This pane runs Claude through
# `exec`, so SIGSTOP pauses only Claude and no job-control shell takes the
# terminal back. Claude is stopped just before each send, for that length.
STALL_JSON=$(lab workspace create --cwd "$ROOT" --label fm-submitstall --no-focus) \
  || fail "could not create the isolated stalled-render workspace"
STALL_PANE=$(printf '%s' "$STALL_JSON" | jq -er '.result.root_pane.pane_id') \
  || fail "the stalled-render workspace create did not return a pane id"
STALL_TARGET="$SESSION:$STALL_PANE"
lab pane run "$STALL_PANE" "exec env CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=false CLAUDE_CODE_SEND_FEEDBACK=0 claude --dangerously-skip-permissions --settings '{\"feedbackDrafts\":\"off\"}'" >/dev/null \
  || fail "could not launch Claude Code ($VERSION) in the stalled-render pane"
stall_idle() {
  local i=0 screen st
  while [ "$i" -lt 60 ]; do
    screen=$(lab pane read "$STALL_PANE" --source visible 2>/dev/null || true)
    case "$screen" in
      *'Yes, I trust this folder'*) lab pane send-keys "$STALL_PANE" down enter >/dev/null || return 1 ;;
      *'bypass permissions on'*)
        st=$(lab agent get "$STALL_PANE" 2>/dev/null | jq -r '.result.agent.agent_status // empty')
        case "$st" in idle|done) return 0 ;; esac
        ;;
    esac
    i=$((i + 1))
    sleep 1
  done
  return 1
}
stall_idle || fail "Claude Code ($VERSION) on $HERDR_VER never rendered an idle composer in the stalled-render pane"
# `exec` gives Claude the pane shell's pid, which process-info reports.
CLAUDE_PID=$(lab pane process-info --pane "$STALL_PANE" 2>/dev/null \
  | jq -r '.result.process_info.shell_pid | select(type == "number") | floor')
case "$CLAUDE_PID" in
  '' | *[!0-9]*) fail "Claude Code ($VERSION) on $HERDR_VER: process-info named no shell pid for the stalled-render pane" ;;
esac
case "$(ps -o command= -p "$CLAUDE_PID" 2>/dev/null)" in
  *claude*) ;;
  *) fail "Claude Code ($VERSION) on $HERDR_VER: the stalled-render pane's pid $CLAUDE_PID is not the claude process" ;;
esac
eval "fm_live_unstalled_send_literal() $(declare -f fm_backend_herdr_send_literal | sed 1d)"
STALL_SECS=0
fm_backend_herdr_send_literal() {
  [ "$STALL_SECS" -ne 0 ] || { fm_live_unstalled_send_literal "$@"; return; }
  # Stop Claude before typing, so the pty buffers the payload and Claude cannot
  # draw it before the stop lands; a stop sent after the type races the draw.
  kill -STOP "$CLAUDE_PID" || return 1
  fm_live_unstalled_send_literal "$@" || { kill -CONT "$CLAUDE_PID"; return 1; }
  # A negative length holds the stop until the caller resumes Claude itself.
  [ "$STALL_SECS" -gt 0 ] || return 0
  ( sleep "$STALL_SECS"; kill -CONT "$CLAUDE_PID" ) >/dev/null 2>&1 &
}
stall_reply_rendered() {  # <token>
  local i=0
  while [ "$i" -lt 60 ]; do
    [ "$(lab pane read "$STALL_PANE" --source recent --lines 200 2>/dev/null | grep -F -c "$1" || true)" -lt 2 ] || return 0
    i=$((i + 1))
    sleep 1
  done
  return 1
}

# A stop shorter than the proof wait: the late draw is proven and submitted.
STALL_SECS=2
STALL_TOKEN="FMHERDRSTALL$$_$RANDOM"
verdict=$(fm_backend_herdr_send_text_submit "$STALL_TARGET" "Reply with exactly $STALL_TOKEN and nothing else." 3 0.4 0.3) \
  || fail "send_text_submit failed to run the stalled submission against Claude Code ($VERSION) on $HERDR_VER"
STALL_SECS=0
[ "$verdict" != send-failed ] \
  || fail "Claude Code ($VERSION) on $HERDR_VER: a payload drawn 2s late was judged unsent instead of proven"
stall_reply_rendered "$STALL_TOKEN" \
  || fail "Claude Code ($VERSION) on $HERDR_VER: a payload drawn 2s late reported '$verdict' but its reply never rendered"
pass "live Herdr submit confirm: Claude Code ($VERSION) on $HERDR_VER proves and submits a payload drawn 2s late"

# A stop that outlasts the proof wait: nothing is pressed, and once Claude runs
# again its composer holds the whole payload rather than a head. The proof wait
# counts only its pauses, so on a loaded host its reads stretch it far past its
# nominal length (42s for a 1s wait at load 230). A timed stop therefore races
# the wait, so this case shortens the wait to 1s and holds Claude stopped until
# the composer has been checked, then resumes it for the late draw.
stall_idle || fail "Claude Code ($VERSION) on $HERDR_VER did not return to an idle composer after the 2s stall"
STALL_SECS=-1
LONG_TOKEN="FMHERDRLONGSTALL$$_$RANDOM"
long_text="Reply with exactly $LONG_TOKEN and nothing else. $(printf 'This padding sentence makes the payload wrap over several composer rows. %.0s' 1 2 3)"
verdict=$(FM_BACKEND_HERDR_PROOF_WAIT=1 fm_backend_herdr_send_text_submit "$STALL_TARGET" "$long_text" 3 0.4 0.3) \
  || { kill -CONT "$CLAUDE_PID"; fail "send_text_submit failed to run the long-stalled submission against Claude Code ($VERSION) on $HERDR_VER"; }
STALL_SECS=0
content=$(fm_backend_herdr_composer_content "$STALL_TARGET" || true)
! fm_backend_herdr_composer_payload_shown "$long_text" "$content" \
  || { kill -CONT "$CLAUDE_PID"; fail "Claude Code ($VERSION) on $HERDR_VER: the payload was drawn while Claude was stopped, so the long-stall case proved nothing"; }
kill -CONT "$CLAUDE_PID" \
  || fail "could not resume Claude Code ($VERSION) in the stalled-render pane"
[ "$verdict" = unknown ] \
  || fail "Claude Code ($VERSION) on $HERDR_VER: a payload not yet drawn when the proof wait ended must report unknown, got '$verdict'"
i=0
while [ "$i" -lt 60 ]; do
  content=$(fm_backend_herdr_composer_content "$STALL_TARGET" || true)
  ! fm_backend_herdr_composer_payload_shown "$long_text" "$content" || break
  i=$((i + 1))
  sleep 1
done
fm_backend_herdr_composer_payload_shown "$long_text" "$content" \
  || fail "Claude Code ($VERSION) on $HERDR_VER: after the stop the composer did not hold the whole payload: $content"
fm_backend_herdr_send_key "$STALL_TARGET" Enter \
  || fail "could not submit the held payload in the stalled-render pane"
stall_reply_rendered "$LONG_TOKEN" \
  || fail "Claude Code ($VERSION) on $HERDR_VER: the held payload was submitted but its reply never rendered"
pass "live Herdr submit confirm: Claude Code ($VERSION) on $HERDR_VER presses nothing into a payload drawn after the proof wait and keeps it whole"

[ "$CHECKED" -gt 0 ] || fail "FM_HERDR_SUBMIT_CONFIRM_LIVE=1 checked no harness"
