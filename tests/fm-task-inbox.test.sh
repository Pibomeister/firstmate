#!/usr/bin/env bash
# tests/fm-task-inbox.test.sh - the per-task steering inbox
# (bin/fm-task-inbox-lib.sh) and the watcher's re-ring ladder.
#
# The inbox+doorbell design replaces typed steer payloads with durable
# sequenced records acknowledged by an atomic mv into handled/; the terminal
# carries only a constant doorbell line, and the watcher re-rings an
# unacknowledged message before escalating once as an ordinary stale wake.
# These tests pin the semantics with real processes:
#   1. A message is written durably and appears in the inbox, byte-exact
#      including newlines, with a doorbell naming the inbox glob, numeric order,
#      and handled/.
#   2. Sequencing dedups per worker lifetime: the handled mv retires a record,
#      re-acking it is a no-op, and an acknowledged sequence is never reissued.
#      The idempotent enqueue (the remote steer leg's primitive) additionally
#      dedups an exact-body re-run onto the existing record, handled or not.
#   3. Concurrent writers serialize on the sequence lock: no clobbered records.
#   4. The re-ring ladder: within grace is quiet, past grace rings, ring
#      spacing holds, a spent budget escalates exactly once, and an
#      acknowledgement resets the ladder for the next message.
#   5. A real fm-watch.sh subprocess re-rings the doorbell for an unhandled
#      aged message on an idle pane WITHOUT waking firstmate, waits on a busy
#      pane, stays silent on a healthy/empty inbox, surfaces unwritable ladder
#      bookkeeping only while its record remains unhandled, and emits exactly
#      one stale wake once the ring budget is spent.
#   6. Dead panes: the doorbell line is a shell no-op when executed by a bare
#      shell, the ring skips an agent the backend classifies dead, and the
#      watcher surfaces ordinary crew mail once and queues secondmate mail.
#   7. A fire-and-forget record stays outside the ladder, but one whose first
#      ring did not land gets exactly one retry ring and never escalates. The
#      retry waits while the worker has an open decision of its own.
#   8. A worker paused on its own no-mistakes run is rung through this inbox
#      when that run parks at a gate, once per park, and firstmate is woken
#      only when the gate carries an ask-user finding.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"
# shellcheck source=tests/task-inbox-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/task-inbox-helpers.sh"

WATCH="$ROOT/bin/fm-watch.sh"
TMP_ROOT=$(fm_test_tmproot fm-task-inbox)
# The doorbell line canonicalizes its paths, so keep the fixture root
# canonical too (a trailing-slash TMPDIR otherwise yields a double slash).
TMP_ROOT=$(cd "$TMP_ROOT" && pwd)

watch_bg() {  # <state> <fakebin> <out> [extra env assignments...]
  local state=$1 fakebin=$2 out=$3
  shift 3
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" \
    FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" \
    FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)' \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    FM_TASK_INBOX_GRACE_SECS=1 \
    env "$@" "$WATCH" > "$out" 2>/dev/null &
}

wait_watcher_gone() {  # <pid> [limit-ticks]
  local pid=$1 limit=${2:-120} i=0
  while [ "$i" -lt "$limit" ]; do
    kill -0 "$pid" 2>/dev/null || return 0
    sleep 0.1
    i=$((i + 1))
  done
  return 1
}

test_write_is_durable_and_exact() {
  local state rec rec2 doorbell doorbell2 doorbell3 expected actual expected2 actual2 last_byte text
  state="$TMP_ROOT/write/state"; mkdir -p "$state"
  text=$'line one\nline two with  spaces\n/slash body\n\n'
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "$text") \
    || fail "inbox write failed"
  [ -f "$rec" ] || fail "inbox write printed a path that does not exist: $rec"
  case "$rec" in
    "$state/t1.inbox/001.msg") : ;;
    *) fail "first record should be 001.msg under the task inbox, got $rec" ;;
  esac
  expected="$state/expected.body"
  actual="$state/actual.body"
  printf '%s' "$text" > "$expected"
  inbox_lib "$state" fm_task_inbox_body "$rec" > "$actual" \
    || fail "record body could not be read"
  cmp -s "$expected" "$actual" \
    || fail "record body did not preserve trailing and blank-line bytes"
  rec2=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "no trailing newline") \
    || fail "second inbox write failed"
  last_byte=$(LC_ALL=C tail -c 1 "$rec2" | od -An -t x1 | tr -d '[:space:]')
  [ "$last_byte" = 0a ] \
    || fail "a newly written record must end with a newline, got final byte $last_byte"
  expected2="$state/expected-no-newline.body"
  actual2="$state/actual-no-newline.body"
  printf '%s' "no trailing newline" > "$expected2"
  inbox_lib "$state" fm_task_inbox_body "$rec2" > "$actual2" \
    || fail "second record body could not be read"
  cmp -s "$expected2" "$actual2" \
    || fail "record body added a trailing newline"
  printf 'schema=fm-task-inbox.v1\nat=2020-01-01T00:00:00Z\n--\nlegacy record without terminator' \
    > "$state/legacy.msg"
  expected="$state/expected-legacy.body"
  actual="$state/actual-legacy.body"
  printf '%s' 'legacy record without terminator' > "$expected"
  inbox_lib "$state" fm_task_inbox_body "$state/legacy.msg" > "$actual" \
    || fail "a legacy record without a final newline could not be read"
  cmp -s "$expected" "$actual" \
    || fail "legacy record body was not preserved byte-exact"
  doorbell=$(inbox_lib "$state" fm_task_inbox_doorbell_line "$rec")
  doorbell2=$(inbox_lib "$state" fm_task_inbox_doorbell_line "$rec2")
  [ "$doorbell" = "$doorbell2" ] \
    || fail "every record in one inbox should ring the same drain-all doorbell"
  assert_contains "$doorbell" "list \"\$FM_TASK_INBOX\"/*.msg" "doorbell should list all unhandled records through FM_TASK_INBOX"
  assert_contains "$doorbell" "'t1.inbox' steering inbox" "doorbell should quote and name the inbox"
  assert_contains "$doorbell" "numeric order" "doorbell should require ordered processing"
  assert_contains "$doorbell" "handled/" "doorbell should name the handled dir"
  assert_contains "$doorbell" "Firstmate instruction waiting" "doorbell should be self-describing"
  case "$doorbell" in
    *$'\n'*) fail "the doorbell must be a single line" ;;
  esac
  mkdir -p "$state/t1.inbox/handled"
  mv -f "$rec2" "$state/t1.inbox/handled/${rec2##*/}"
  doorbell3=$(inbox_lib "$state" fm_task_inbox_doorbell_line "$state/t1.inbox/handled/${rec2##*/}")
  [ "$doorbell3" = "$doorbell" ] \
    || fail "a record already acknowledged into handled/ must still ring its own inbox, got: $doorbell3"
  pass "inbox: a steer is written durably and round-trips byte-exact with a self-describing doorbell"
}

# The doorbell may land in a pane whose agent has exited, where it is a shell
# command line. Execute the real line in real shells and assert it is inert:
# exit 0, no output, and nothing in the inbox touched.
test_doorbell_is_a_shell_noop() {
  local state task rec doorbell sh out before after marker
  state="$TMP_ROOT/noop/state"
  task="x; touch marker; #'s space"
  marker="$state/marker"
  mkdir -p "$state"
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" "$task" "please continue")
  doorbell=$(inbox_lib "$state" fm_task_inbox_doorbell_line "$rec")
  case "$doorbell" in
    ': '*) ;;
    *) fail "the doorbell must start with the shell no-op prefix, got: $doorbell" ;;
  esac
  assert_contains "$doorbell" "'\\''s space.inbox'" \
    "the doorbell should escape an embedded single quote in its quoted inbox name"
  before=$(ls -R "$state/$task.inbox")
  for sh in sh bash zsh; do
    command -v "$sh" >/dev/null 2>&1 || continue
    out=$(cd "$state" && FM_TASK_INBOX="$state/$task.inbox" "$sh" -c "$doorbell" 2>&1) \
      || fail "$sh executed the hostile-path doorbell with a non-zero status: $out"
    [ -z "$out" ] || fail "$sh produced output while executing the hostile-path doorbell: $out"
    [ ! -e "$marker" ] || fail "$sh executed shell syntax embedded in the inbox name"
  done
  # An interactive-style zsh with the line fed on stdin, the closest portable
  # stand-in for a dead pane's login shell reading typed keystrokes.
  if command -v zsh >/dev/null 2>&1; then
    out=$(cd "$state" && printf '%s\n' "$doorbell" | FM_TASK_INBOX="$state/$task.inbox" zsh -s 2>&1) \
      || fail "zsh reading the hostile-path doorbell from stdin failed: $out"
    [ -z "$out" ] || fail "zsh printed while reading the hostile-path doorbell: $out"
    [ ! -e "$marker" ] || fail "zsh executed shell syntax from the stdin doorbell"
  fi
  after=$(ls -R "$state/$task.inbox")
  [ "$before" = "$after" ] || fail "executing the doorbell changed the inbox:"$'\n'"$after"
  [ -f "$rec" ] || fail "executing the doorbell removed the unhandled record"
  pass "inbox: a hostile-name doorbell executes as a no-op in bare shells"
}

test_doorbell_rejects_terminal_controls() {
  local dir state task rec doorbell control label log marker rc reason
  dir="$TMP_ROOT/control-path"
  state="$dir/state"
  marker="$dir/marker"
  mkdir -p "$state"
  make_watch_stubs "$dir" >/dev/null
  for label in etx esc; do
    case "$label" in
      etx) control=$'\003' ;;
      esc) control=$'\033' ;;
    esac
    task="${control}touch marker; # $label"
    rec=$(inbox_lib "$state" fm_task_inbox_write "$state" "$task" "please continue")
    doorbell=
    rc=0
    doorbell=$(inbox_lib "$state" fm_task_inbox_doorbell_line "$rec") || rc=$?
    [ "$rc" -ne 0 ] || fail "a $label inbox name should make doorbell construction fail"
    [ -z "$doorbell" ] || fail "a rejected $label inbox name emitted doorbell bytes"
    log="$dir/$label.send.log"; : > "$log"
    rc=0
    PATH="$dir/fakebin:$PATH" FM_SEND_LOG="$log" \
      inbox_lib "$state" fm_task_inbox_ring tmux sess:fm-t1 "$rec" fm-t1 || rc=$?
    [ "$rc" = 2 ] || fail "a rejected $label inbox name should return send-failed status 2, got $rc"
    reason=$(PATH="$dir/fakebin:$PATH" FM_SEND_LOG="$log" FM_STATE_OVERRIDE="$state" bash -c '
      . "$1"; fm_task_inbox_ring tmux sess:fm-t1 "$2" fm-t1; printf "%s" "$FM_TASK_INBOX_RING_REASON"
    ' _ "$ROOT/bin/fm-task-inbox-lib.sh" "$rec")
    [ "$reason" = "doorbell line refused for an unprintable inbox name" ] \
      || fail "a rejected $label inbox name should name why, got '$reason'"
    [ ! -s "$log" ] || fail "a $label inbox name reached send-keys:"$'\n'"$(cat "$log")"
    [ ! -e "$marker" ] || fail "a $label inbox name executed its crafted command"
    [ -f "$rec" ] || fail "rejecting a $label inbox name removed the durable record"
  done
  pass "inbox: terminal-control inbox names are rejected without typing"
}

# A submit the backend refuses returns 2 with its stderr as the reason, so a
# caller's "did not reach" names the refusal instead of discarding it; a rung
# or skipped doorbell carries no reason.
test_ring_names_a_refused_submit() {
  local dir state rec out
  dir="$TMP_ROOT/ring-submit-refused"
  state="$dir/state"
  mkdir -p "$state"
  make_watch_stubs "$dir" >/dev/null
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "please continue")
  # shellcheck disable=SC2016 # Positional parameters belong to the child.
  out=$(PATH="$dir/fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_FAKE_TMUX_AGENT=claude bash -c '
    . "$1"
    fm_backend_send_text_submit() {
      printf "error: blocked on a prompt: permission\n\n  second line\n" >&2
      return 1
    }
    rc=0
    fm_task_inbox_ring tmux sess:fm-t1 "$2" fm-t1 || rc=$?
    printf "%s|%s" "$rc" "$FM_TASK_INBOX_RING_REASON"
  ' _ "$ROOT/bin/fm-task-inbox-lib.sh" "$rec")
  [ "$out" = "2|submit failed: error: blocked on a prompt: permission;   second line" ] \
    || fail "a refused submit should return 2 naming its stderr, got '$out'"
  # shellcheck disable=SC2016 # Positional parameters belong to the child.
  out=$(PATH="$dir/fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_FAKE_TMUX_AGENT=claude bash -c '
    . "$1"
    rc=0
    fm_task_inbox_ring tmux sess:fm-t1 "$2" fm-t1 || rc=$?
    printf "%s|%s" "$rc" "$FM_TASK_INBOX_RING_REASON"
  ' _ "$ROOT/bin/fm-task-inbox-lib.sh" "$rec")
  [ "$out" = "0|" ] || fail "a rung doorbell should carry no reason, got '$out'"
  # A composer already holding our own doorbell is submitted with Enter alone;
  # a refused Enter names its stderr too.
  # shellcheck disable=SC2016 # Positional parameters belong to the child.
  out=$(PATH="$dir/fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_FAKE_TMUX_AGENT=claude bash -c '
    . "$1"
    fm_task_inbox_composer_holds() { return 0; }
    fm_backend_send_key() { printf "no such pane\n" >&2; return 1; }
    rc=0
    fm_task_inbox_ring tmux sess:fm-t1 "$2" fm-t1 || rc=$?
    printf "%s|%s" "$rc" "$FM_TASK_INBOX_RING_REASON"
  ' _ "$ROOT/bin/fm-task-inbox-lib.sh" "$rec")
  [ "$out" = "2|Enter failed: no such pane" ] \
    || fail "a refused Enter on a held doorbell should return 2 naming its stderr, got '$out'"
  [ -f "$rec" ] || fail "a refused submit must leave the durable record in place"
  pass "inbox: a refused submit or Enter names its reason and a rung doorbell carries none"
}

# fm_task_inbox_ring against a backend whose agent classifies dead or missing:
# nothing is typed and the distinct return code lets callers route to recovery.
# An unreadable endpoint still rings, so a blind classifier never starves a
# live worker.
test_ring_skips_dead_agent() {
  local dir state rec log rc
  dir="$TMP_ROOT/ring-dead"
  state="$dir/state"
  mkdir -p "$state"
  make_watch_stubs "$dir" >/dev/null
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "please continue")
  log="$dir/send.log"; : > "$log"
  rc=0
  PATH="$dir/fakebin:$PATH" FM_SEND_LOG="$log" FM_FAKE_TMUX_AGENT=zsh \
    inbox_lib "$state" fm_task_inbox_ring tmux sess:fm-t1 "$rec" fm-t1 || rc=$?
  [ "$rc" = 3 ] || fail "a dead agent should return 3 from the ring, got $rc"
  [ ! -s "$log" ] || fail "a dead pane was typed into:"$'\n'"$(cat "$log")"
  [ -f "$rec" ] || fail "skipping the ring must leave the durable record in place"
  rc=0
  PATH="$dir/fakebin:$PATH" FM_SEND_LOG="$log" FM_FAKE_TMUX_MISSING=1 \
    inbox_lib "$state" fm_task_inbox_ring tmux sess:fm-t1 "$rec" fm-t1 || rc=$?
  [ "$rc" = 3 ] || fail "a missing endpoint should return 3 from the ring, got $rc"
  [ ! -s "$log" ] || fail "a missing endpoint was typed into:"$'\n'"$(cat "$log")"
  [ -f "$rec" ] || fail "skipping a missing endpoint must leave the durable record in place"
  rc=0
  PATH="$dir/fakebin:$PATH" FM_SEND_LOG="$log" FM_FAKE_TMUX_AGENT=claude \
    inbox_lib "$state" fm_task_inbox_ring tmux sess:fm-t1 "$rec" fm-t1 || rc=$?
  [ "$rc" = 0 ] || fail "a live agent should still be rung, got $rc"
  grep -qF 'Firstmate instruction waiting' "$log" || fail "a live agent did not receive the doorbell"
  : > "$log"
  rc=0
  PATH="$dir/fakebin:$PATH" FM_SEND_LOG="$log" \
    inbox_lib "$state" fm_task_inbox_ring tmux sess:fm-t1 "$rec" fm-t1 || rc=$?
  [ "$rc" = 0 ] || fail "an endpoint the classifier cannot see should still be rung, got $rc"
  grep -qF 'Firstmate instruction waiting' "$log" || fail "an unclassifiable endpoint did not receive the doorbell"
  pass "inbox: the ring skips dead or missing endpoints and still rings live or unclassifiable endpoints"
}

# The stuck-doorbell deadlock: a doorbell whose Enter never landed sits in the
# composer, and a ring that skipped every pending composer blocked all later
# rings. Our own exact doorbell is submitted instead; any other pending text
# still skips untouched; and a lost Enter after typing gets one retry.
test_ring_submits_its_own_stuck_doorbell() {
  local dir state rec doorbell log composer drops rc other
  dir="$TMP_ROOT/ring-stuck"
  state="$dir/state"
  mkdir -p "$state"
  make_composer_stub "$dir"
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "please continue")
  doorbell=$(inbox_lib "$state" fm_task_inbox_doorbell_line "$rec")
  log="$dir/send.log"; composer="$dir/composer"; drops="$dir/drops"
  ring() {
    PATH="$dir/fakebin:$PATH" FM_SEND_LOG="$log" FM_FAKE_COMPOSER="$composer" \
      FM_FAKE_DROP_ENTERS="$drops" inbox_lib "$state" fm_task_inbox_ring tmux sess:fm-t1 "$rec" fm-t1
  }

  : > "$log"; printf '%s' "$doorbell" > "$composer"
  rc=0; ring || rc=$?
  [ "$rc" = 0 ] || fail "a composer holding our own stuck doorbell should be submitted, got rc $rc"
  [ "$(cat "$log")" = "SUBMIT: $doorbell" ] \
    || fail "the stuck doorbell should be submitted exactly once, not retyped:"$'\n'"$(cat "$log")"
  [ ! -s "$composer" ] || fail "the stuck doorbell was left in the composer"

  : > "$log"; printf '%s' "$doorbell" > "$composer"; echo 1 > "$drops"
  rc=0; ring || rc=$?
  [ "$rc" = 0 ] || fail "a stuck doorbell whose first Enter is lost should still report rung, got rc $rc"
  [ "$(cat "$log")" = "SUBMIT: $doorbell" ] \
    || fail "the retry Enter should submit the stuck doorbell once, not retype it:"$'\n'"$(cat "$log")"
  [ ! -s "$composer" ] || fail "a lost Enter left the stuck doorbell unsubmitted"

  for other in 'a half-typed draft' "$doorbell and a draft"; do
    : > "$log"; printf '%s' "$other" > "$composer"
    rc=0; ring || rc=$?
    [ "$rc" = 1 ] || fail "other pending text should skip the ring, got rc $rc for: $other"
    [ ! -s "$log" ] || fail "other pending text was submitted:"$'\n'"$(cat "$log")"
    [ "$(cat "$composer")" = "$other" ] || fail "other pending text was changed: $(cat "$composer")"
  done

  : > "$log"; : > "$composer"; echo 1 > "$drops"
  rc=0; ring || rc=$?
  [ "$rc" = 0 ] || fail "a ring whose first Enter is lost should still report rung, got rc $rc"
  [ "$(cat "$log")" = "SUBMIT: $doorbell" ] \
    || fail "the retry Enter should submit the doorbell once:"$'\n'"$(cat "$log")"
  [ ! -s "$composer" ] || fail "a lost Enter left the doorbell unsubmitted"
  pass "inbox: the ring submits its own stuck doorbell, skips other pending text, and retries a lost Enter once on both paths"
}

# Unsubmitted doorbells accumulate: a ring typed while an earlier copy still
# sat in the composer leaves the copies concatenated (measured on real Codex
# 0.162.1). A composer holding only whole copies of our own constant line is
# ours and is submitted once; anything else, including an opaque paste
# placeholder of exactly that length, is protected untouched.
test_ring_submits_repeated_own_doorbells_only() {
  local dir state rec doorbell log composer rc other
  dir="$TMP_ROOT/ring-repeated"
  state="$dir/state"
  mkdir -p "$state"
  make_composer_stub "$dir"
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "please continue")
  doorbell=$(inbox_lib "$state" fm_task_inbox_doorbell_line "$rec")
  log="$dir/send.log"; composer="$dir/composer"
  ring() {
    PATH="$dir/fakebin:$PATH" FM_SEND_LOG="$log" FM_FAKE_COMPOSER="$composer" \
      FM_FAKE_DROP_ENTERS="$dir/drops" inbox_lib "$state" fm_task_inbox_ring tmux sess:fm-t1 "$rec" fm-t1
  }

  : > "$log"; printf '%s%s' "$doorbell" "$doorbell" > "$composer"
  rc=0; ring || rc=$?
  [ "$rc" = 0 ] || fail "two concatenated copies of our own doorbell should be submitted, got rc $rc"
  [ "$(cat "$log")" = "SUBMIT: $doorbell$doorbell" ] \
    || fail "the concatenated doorbells should be submitted once, not retyped:"$'\n'"$(cat "$log")"
  [ ! -s "$composer" ] || fail "the concatenated doorbells were left in the composer"

  for other in "[Pasted Content $(( ${#doorbell} * 6 )) chars]" "$doorbell$doorbell x" '12345'; do
    : > "$log"; printf '%s' "$other" > "$composer"
    rc=0; ring || rc=$?
    [ "$rc" = 1 ] || fail "unproven composer content should skip the ring, got rc $rc for: $other"
    [ ! -s "$log" ] || fail "unproven composer content was submitted:"$'\n'"$(cat "$log")"
    [ "$(cat "$composer")" = "$other" ] || fail "unproven composer content was changed: $(cat "$composer")"
  done
  pass "inbox: the ring submits whole repeated copies of its own doorbell and protects a same-length paste placeholder and other text"
}

# A Codex pane on Herdr: the composer is rendered from a real Codex 0.162.1
# capture, `agent get` reports the native agent_status, Enter submits, and an
# armed FM_FAKE_HUMAN_TYPES appends a human's keystrokes on the first Enter
# instead of submitting, so a change between proofs is observable.
make_herdr_codex_stub() {  # <dir>
  mkdir -p "$1/fakebin"
  cat > "$1/fakebin/herdr" <<'SH'
#!/usr/bin/env bash
set -u
case "${1:-} ${2:-}" in
  "status --json") printf '{"client":{"version":"0.7.4","protocol":14},"server":{"running":true}}\n' ;;
  "agent get") printf '{"result":{"agent":{"agent":"codex","agent_status":"%s"}}}\n' "${FM_FAKE_AGENT_STATUS:-idle}" ;;
  "pane read")
    printf '  >_ OpenAI Codex (v0.162.1)\n\n'
    if [ -s "$FM_FAKE_COMPOSER" ]; then
      fold -w 48 "$FM_FAKE_COMPOSER" | awk 'NR == 1 { print "› " $0; next } { print "  " $0 }'
    else
      printf '› Ask Codex to do anything\n'
    fi
    printf '\n  GPT-6-Sol medium · main · 100%% context left\n' ;;
  "pane send-text") printf '%s' "${4:-}" >> "$FM_FAKE_COMPOSER" ;;
  "pane send-keys")
    case "${4:-}" in
      Enter|enter)
        printf 'ENTER\n' >> "$FM_SEND_LOG"
        if [ -n "${FM_FAKE_HUMAN_TYPES:-}" ] && [ -f "$FM_FAKE_HUMAN_TYPES" ]; then
          cat "$FM_FAKE_HUMAN_TYPES" >> "$FM_FAKE_COMPOSER"; rm -f "$FM_FAKE_HUMAN_TYPES"
        elif [ -s "$FM_FAKE_COMPOSER" ]; then
          printf 'SUBMIT: %s\n' "$(cat "$FM_FAKE_COMPOSER")" >> "$FM_SEND_LOG"
          : > "$FM_FAKE_COMPOSER"
        fi ;;
    esac ;;
esac
exit 0
SH
  chmod +x "$1/fakebin/herdr"
}

# A busy Codex accepts Enter as a mid-turn steer that clears the composer
# (docs/verification/runtime-backends.md, "Steering-inbox doorbell on a busy
# Codex"), so owned doorbells are submitted while it works; a busy pane of any
# other harness keeps the existing protection. The harness is the meta's last
# harness line, as every meta reader takes it. Ownership is re-proved before
# the retry Enter, so text a human typed after the first Enter is never
# submitted.
test_ring_submits_owned_doorbells_on_a_busy_codex_only() {
  local dir state rec doorbell log composer rc harness
  dir="$TMP_ROOT/ring-busy-codex"
  state="$dir/state"
  mkdir -p "$state"
  make_herdr_codex_stub "$dir"
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "please continue")
  doorbell=$(inbox_lib "$state" fm_task_inbox_doorbell_line "$rec")
  log="$dir/send.log"; composer="$dir/composer"
  ring() {
    PATH="$dir/fakebin:$PATH" FM_SEND_LOG="$log" FM_FAKE_COMPOSER="$composer" \
      FM_FAKE_AGENT_STATUS=working FM_FAKE_HUMAN_TYPES="$dir/human" \
      FM_BACKEND_HERDR_IDLE_SHELL_PROOF_POLLS=1 \
      inbox_lib "$state" fm_task_inbox_ring herdr lab:w1:p1 "$rec" fm-t1
  }

  for harness in codex claude; do
    printf 'harness=%s\n' "$harness" > "$state/t1.meta"
    : > "$log"; printf '%s%s' "$doorbell" "$doorbell" > "$composer"
    rc=0; ring || rc=$?
    if [ "$harness" = codex ]; then
      [ "$rc" = 0 ] || fail "owned doorbells on a busy Codex should be submitted, got rc $rc"
      grep -Fqx "SUBMIT: $doorbell$doorbell" "$log" \
        || fail "owned doorbells on a busy Codex were not submitted once:"$'\n'"$(cat "$log")"
      [ ! -s "$composer" ] || fail "owned doorbells were left in a busy Codex composer"
    else
      [ "$rc" = 1 ] || fail "owned doorbells on a busy $harness pane should keep the busy skip, got rc $rc"
      [ ! -s "$log" ] || fail "a busy $harness pane received keys:"$'\n'"$(cat "$log")"
    fi
  done

  printf 'harness=claude\nharness=codex\n' > "$state/t1.meta"
  : > "$log"; printf '%s' "$doorbell" > "$composer"
  rc=0; ring || rc=$?
  [ "$rc" = 0 ] || fail "a meta whose last harness line is codex was not read as Codex, rc $rc:"$'\n'"$(cat "$log")"
  grep -Fqx "SUBMIT: $doorbell" "$log" || fail "a meta whose last harness line is codex was not submitted once:"$'\n'"$(cat "$log")"

  printf 'harness=codex\n' > "$state/t1.meta"
  local foreign
  for foreign in "[Pasted Content $(( ${#doorbell} * 6 )) chars]" "$doorbell$doorbell x" "my draft"; do
    : > "$log"; printf '%s' "$foreign" > "$composer"
    rc=0; ring || rc=$?
    [ "$rc" = 1 ] || fail "a busy Codex composer holding '$foreign' should be skipped, got rc $rc"
    [ ! -s "$log" ] || fail "a busy Codex composer holding '$foreign' received keys:"$'\n'"$(cat "$log")"
    [ "$(cat "$composer")" = "$foreign" ] || fail "a busy Codex composer holding '$foreign' was altered: $(cat "$composer")"
  done

  : > "$log"; printf '%s' "$doorbell" > "$composer"; printf ' and my own draft' > "$dir/human"
  rc=0; ring || rc=$?
  [ "$(grep -c '^ENTER$' "$log")" = 1 ] \
    || fail "a composer that changed after the first Enter must not get the retry Enter:"$'\n'"$(cat "$log")"
  ! grep -q '^SUBMIT' "$log" || fail "a human's changed draft was submitted:"$'\n'"$(cat "$log")"
  [ "$(cat "$composer")" = "$doorbell and my own draft" ] \
    || fail "the human's changed draft was altered: $(cat "$composer")"
  pass "inbox: owned doorbells are submitted on a busy Codex, other busy harnesses stay protected, and a changed composer gets no retry"
}

# Orca lifts the text on the cursor's prompt row out of `tail` into its
# `draft` field, so a wrapped doorbell whose Enter never landed reads back
# split: the tail holds the earlier wrapped rows and `draft` holds the last
# one. The re-ring must still prove the composer holds only our own doorbell
# and submit it, while any other split text stays protected.
make_orca_composer_stub() {  # <dir>
  mkdir -p "$1/fakebin"
  cat > "$1/fakebin/orca" <<'SH'
#!/usr/bin/env bash
set -u
# FM_FAKE_STALE, when set, is the composer a cached read returns. A read that
# turns the Orca CLI cache off returns FM_FAKE_COMPOSER, the current one.
case "${1:-} ${2:-}" in
  "terminal read")
    FM_FAKE_COMPOSER="$FM_FAKE_COMPOSER" python3 -c '
import json, os, subprocess
path = os.environ.get("FM_FAKE_COMPOSER", "")
stale = os.environ.get("FM_FAKE_STALE", "")
cache = os.environ.get("FM_ORCA_CLI_CACHE", "")
if stale and cache not in ("0", "off", "false"):
    path = stale
composer = ""
try:
    composer = open(path).read()
except OSError:
    pass
chunks = subprocess.run(["fold", "-w", "56"], input=composer, capture_output=True, text=True).stdout.splitlines()
if chunks:
    draft = chunks[-1]
    shown = chunks[:-1]
else:
    draft = ""
    shown = []
def row(text):
    return "\u2502 " + text.ljust(58) + " \u2502"
tail = ["\u25cf done", "\u256d" + "\u2500" * 60 + "\u256e"]
if shown:
    tail.append(row("\u276f " + shown[0]))
    tail.extend(row("  " + c) for c in shown[1:])
    tail.append(row(""))
else:
    tail.append(row("\u276f "))
tail.append("\u2570" + "\u2500" * 60 + "\u256f")
print(json.dumps({"ok": True, "result": {"terminal": {"tail": tail, "draft": draft}}}))
' ;;
  "terminal send")
    enter=0
    for a in "$@"; do [ "$a" = --enter ] && enter=1; done
    if [ "$enter" = 1 ] && [ -s "$FM_FAKE_COMPOSER" ]; then
      printf 'SUBMIT: %s\n' "$(cat "$FM_FAKE_COMPOSER")" >> "$FM_SEND_LOG"
      : > "$FM_FAKE_COMPOSER"
    fi
    printf '{"ok":true,"result":{}}\n' ;;
  "terminal list")
    printf '{"ok":true,"result":{"terminals":[]}}\n' ;;
  *) exit 1 ;;
esac
exit 0
SH
  chmod +x "$1/fakebin/orca"
}

test_ring_submits_own_doorbell_split_into_orca_draft() {
  local dir state rec doorbell log composer rc other
  dir="$TMP_ROOT/ring-orca-draft"
  state="$dir/state"
  mkdir -p "$state"
  make_orca_composer_stub "$dir"
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "please continue")
  doorbell=$(inbox_lib "$state" fm_task_inbox_doorbell_line "$rec")
  log="$dir/send.log"; composer="$dir/composer"
  # Each stub read spawns python3 and node, and one ring makes several reads,
  # so a loaded host can overrun the default 20s ring budget and return 2
  # before the ownership proof finishes. The budget has its own test
  # (tests/fm-supervision-bounds.test.sh); this case judges ownership only.
  ring() {
    PATH="$dir/fakebin:$PATH" FM_SEND_LOG="$log" FM_FAKE_COMPOSER="$composer" \
      FM_SEND_RING_BUDGET=300 \
      inbox_lib "$state" fm_task_inbox_ring orca term-t1 "$rec" fm-t1
  }

  : > "$log"; printf '%s' "$doorbell" > "$composer"
  rc=0; ring || rc=$?
  [ "$rc" = 0 ] || fail "an Orca composer holding our own doorbell split into draft should be submitted, got rc $rc"
  [ "$(cat "$log")" = "SUBMIT: $doorbell" ] \
    || fail "the split doorbell should be submitted exactly once, not retyped:"$'\n'"$(cat "$log")"
  [ ! -s "$composer" ] || fail "the split doorbell was left in the composer"

  for other in "$doorbell and a draft" 'a half-typed draft that is long enough to wrap onto the tail rows of the composer for sure'; do
    : > "$log"; printf '%s' "$other" > "$composer"
    rc=0; ring || rc=$?
    [ "$rc" = 1 ] || fail "other pending text split into draft should skip the ring, got rc $rc for: $other"
    [ ! -s "$log" ] || fail "other pending text split into draft was submitted:"$'\n'"$(cat "$log")"
    [ "$(cat "$composer")" = "$other" ] || fail "other pending text split into draft was changed: $(cat "$composer")"
  done
  pass "inbox: the ring submits its own doorbell split into Orca draft and protects other split text"
}

# A cached read can still show an older wrapped doorbell prefix while a later
# read shows the current draft. Joining those two accepts a composer whose
# earlier rows were edited to foreign text. The ring must skip that composer.
test_ring_does_not_submit_a_stale_orca_prefix_plus_current_draft() {
  local dir state rec doorbell log composer stale rc before
  dir="$TMP_ROOT/ring-orca-stale-prefix"
  state="$dir/state"
  mkdir -p "$state"
  make_orca_composer_stub "$dir"
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "please continue")
  doorbell=$(inbox_lib "$state" fm_task_inbox_doorbell_line "$rec")
  log="$dir/send.log"; composer="$dir/current"; stale="$dir/stale"
  printf '%s' "$doorbell" > "$stale"
  python3 - "$stale" "$composer" <<'PY' || fail "could not build a foreign composer that keeps only the doorbell's last wrapped row"
import subprocess, sys
stale, dest = sys.argv[1], sys.argv[2]
doorbell = open(stale, encoding="utf-8").read()
chunks = subprocess.run(["fold", "-w", "56"], input=doorbell, capture_output=True, text=True).stdout.splitlines()
if len(chunks) < 2:
    sys.stderr.write("doorbell did not wrap\n")
    sys.exit(1)
last = chunks[-1]
foreign = "edited row of foreign text that is not the doorbell." * 3
pad = (56 - (len(foreign) % 56)) % 56
foreign += "x" * pad
current = foreign + last
again = subprocess.run(["fold", "-w", "56"], input=current, capture_output=True, text=True).stdout.splitlines()
if not again or again[-1] != last:
    sys.stderr.write("current draft row does not match the stale doorbell suffix\n")
    sys.exit(1)
if "".join(again[:-1]) == "".join(chunks[:-1]):
    sys.stderr.write("current tail matches the stale doorbell prefix\n")
    sys.exit(1)
open(dest, "w", encoding="utf-8").write(current)
PY
  before=$(cat "$composer")
  : > "$log"
  rc=0
  PATH="$dir/fakebin:$PATH" FM_SEND_LOG="$log" FM_FAKE_COMPOSER="$composer" \
    FM_FAKE_STALE="$stale" FM_SEND_RING_BUDGET=300 \
    inbox_lib "$state" fm_task_inbox_ring orca term-t1 "$rec" fm-t1 || rc=$?
  [ "$rc" = 1 ] || fail "a stale wrapped doorbell prefix plus the current foreign draft must not be submitted, got rc $rc:"$'\n'"$(cat "$log")"
  [ ! -s "$log" ] || fail "a stale wrapped doorbell prefix plus the current foreign draft was submitted:"$'\n'"$(cat "$log")"
  [ "$(cat "$composer")" = "$before" ] || fail "the foreign composer was altered: $(cat "$composer")"
  pass "inbox: a stale Orca prefix joined to the current draft is not submitted"
}

# A newline after a held doorbell puts the whole doorbell in the tail and the
# new row in draft. A tail-only match must not submit that foreign draft.
test_ring_does_not_submit_a_complete_orca_tail_plus_foreign_draft() {
  local dir state rec doorbell log composer rc before
  dir="$TMP_ROOT/ring-orca-tail-plus-foreign-draft"
  state="$dir/state"
  mkdir -p "$state"
  make_orca_composer_stub "$dir"
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "please continue")
  doorbell=$(inbox_lib "$state" fm_task_inbox_doorbell_line "$rec")
  log="$dir/send.log"; composer="$dir/composer"
  printf '%s\nfoo' "$doorbell" > "$composer"
  python3 - "$composer" "$doorbell" <<'PY' || fail "could not build a complete doorbell tail plus a foreign draft row"
import subprocess, sys
path, doorbell = sys.argv[1], sys.argv[2]
chunks = subprocess.run(["fold", "-w", "56"], input=open(path, encoding="utf-8").read(), capture_output=True, text=True).stdout.splitlines()
if not chunks or chunks[-1] != "foo":
    sys.stderr.write("draft row is not the foreign text\n")
    sys.exit(1)
if "".join(chunks[:-1]) != doorbell:
    sys.stderr.write("tail rows are not the complete doorbell\n")
    sys.exit(1)
PY
  before=$(cat "$composer")
  : > "$log"
  rc=0
  PATH="$dir/fakebin:$PATH" FM_SEND_LOG="$log" FM_FAKE_COMPOSER="$composer" \
    FM_SEND_RING_BUDGET=300 \
    inbox_lib "$state" fm_task_inbox_ring orca term-t1 "$rec" fm-t1 || rc=$?
  [ "$rc" = 1 ] || fail "a complete doorbell tail plus a foreign draft must not be submitted, got rc $rc:"$'\n'"$(cat "$log")"
  [ ! -s "$log" ] || fail "a complete doorbell tail plus a foreign draft was submitted:"$'\n'"$(cat "$log")"
  [ "$(cat "$composer")" = "$before" ] || fail "the foreign composer was altered: $(cat "$composer")"
  pass "inbox: a complete Orca doorbell tail plus a foreign draft is not submitted"
}

# A doorbell ring starts a Codex turn, and the ladder's .ring-state is deleted
# once the worker files the message (whose mv keeps its enqueue time), so the
# ring itself records the turn start the Codex busy classifier reads. Without
# it a re-rung turn reads idle against the previous turn's end.
test_ring_records_a_codex_turn_start() {
  local dir state rec log composer out t0
  dir="$TMP_ROOT/ring-codex-turn-start"
  state="$dir/state"
  mkdir -p "$state"
  make_herdr_codex_stub "$dir"
  log="$dir/send.log"; composer="$dir/composer"
  # The stub's composer holds our own doorbell, which the ring submits.
  ring() {
    : > "$log"; inbox_lib "$state" fm_task_inbox_doorbell_line "$rec" > "$composer"
    PATH="$dir/fakebin:$PATH" FM_SEND_LOG="$log" FM_FAKE_COMPOSER="$composer" \
      FM_FAKE_AGENT_STATUS=idle FM_BACKEND_HERDR_IDLE_SHELL_PROOF_POLLS=1 \
      inbox_lib "$state" fm_task_inbox_ring herdr lab:w1:p1 "$rec" fm-t1
  }
  mtime() { perl -e 'utime($ARGV[0], $ARGV[0], $ARGV[1]) or exit 1' "$1" "$2"; }

  printf 'harness=claude\n' > "$state/t1.meta"
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "please continue")
  ring || fail "a ring on an idle claude pane failed"
  grep -q '^SUBMIT' "$log" || fail "the claude ring submitted nothing:"$'\n'"$(cat "$log")"
  [ ! -e "$state/t1.turn-start" ] || fail "a ring to a claude task must not record a codex turn start"
  t0=$(( $(date +%s) - 300 ))
  mtime "$((t0 + 5))" "$rec"
  mv "$rec" "$state/t1.inbox/handled/"

  printf 'harness=codex\nspawn_gen=s%s.1.1\n' "$t0" > "$state/t1.meta"
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "please continue")
  mtime "$((t0 + 10))" "$rec"
  : > "$state/t1.turn-ended"
  mtime "$((t0 + 20))" "$state/t1.turn-ended"
  ring || fail "a ring on an idle codex pane failed"
  grep -q '^SUBMIT' "$log" || fail "the codex ring submitted nothing:"$'\n'"$(cat "$log")"
  [ -f "$state/t1.turn-start" ] || fail "a ring to a codex task must record a turn start"
  # The worker files the message and the ladder resets on the empty inbox.
  inbox_lib "$state" fm_task_inbox_record_ring "$state" t1 "$rec"
  mv "$rec" "$state/t1.inbox/handled/"
  out=$(inbox_lib "$state" fm_task_inbox_due_action "$state" t1)
  [ "$out" = quiet ] || fail "an empty inbox should be quiet, got '$out'"
  [ ! -e "$state/t1.inbox/.ring-state" ] || fail "the empty-inbox reset kept .ring-state, so this case would be vacuous"
  out=$(PATH="$dir/fakebin:$PATH" FM_FAKE_AGENT_STATUS=idle bash -c '
    . "$1/bin/fm-backend.sh" >/dev/null 2>&1; . "$1/bin/fm-busy-lib.sh"
    fm_busy_classify herdr lab:w1:p1 codex t1 "$2"' _ "$ROOT" "$state")
  [ "$out" = "unknown codex-unverified" ] \
    || fail "a codex turn started by a ring must not read idle after the ack resets the ladder, got '$out'"
  pass "inbox: a ring records a codex turn start that survives the ack and ladder reset, and a non-codex ring records none"
}

test_idempotent_write_dedups_exact_body() {
  local state r1 r2 r3 r4 count text
  state="$TMP_ROOT/idem/state"; mkdir -p "$state"
  text=$'re-runnable steer\nsecond line'
  r1=$(inbox_lib "$state" fm_task_inbox_write_idempotent "$state" t1 "$text") \
    || fail "idempotent write failed"
  [ "$r1" = "$state/t1.inbox/001.msg" ] || fail "first idempotent write should create 001.msg, got $r1"
  # Re-running the same enqueue (the safe recovery after an ambiguous remote
  # transport failure) lands on the SAME record, never a duplicate.
  r2=$(inbox_lib "$state" fm_task_inbox_write_idempotent "$state" t1 "$text") \
    || fail "idempotent re-run failed"
  [ "$r2" = "$r1" ] || fail "an identical re-run should return the existing record, got $r2"
  count=$(find "$state/t1.inbox" -maxdepth 1 -name '*.msg' | wc -l | tr -d ' ')
  [ "$count" = 1 ] || fail "an identical re-run must not enqueue a duplicate, found $count records"
  # A different body - two logical requests differ at least by their embedded
  # correlation token - still enqueues normally.
  r3=$(inbox_lib "$state" fm_task_inbox_write_idempotent "$state" t1 $'re-runnable steer\nsecond line changed') \
    || fail "idempotent write of a different body failed"
  [ "$r3" = "$state/t1.inbox/002.msg" ] || fail "a different body should enqueue a new record, got $r3"
  # A body the worker already acknowledged still dedups: the re-run reports
  # the handled record rather than re-delivering an instruction that was
  # already acted on.
  mv "$r1" "$state/t1.inbox/handled/"
  r4=$(inbox_lib "$state" fm_task_inbox_write_idempotent "$state" t1 "$text") \
    || fail "idempotent re-run after the ack failed"
  [ "$r4" = "$state/t1.inbox/handled/001.msg" ] \
    || fail "a re-run of an acknowledged steer should land on the handled record, got $r4"
  count=$(find "$state/t1.inbox" -maxdepth 1 -name '*.msg' | wc -l | tr -d ' ')
  [ "$count" = 1 ] || fail "a re-run of an acknowledged steer must not re-enqueue it, found $count unhandled records"
  pass "inbox: the idempotent enqueue dedups an exact re-run onto the same record, handled or not"
}

# A retried steer carries the standing holds in force at retry time, which can
# differ from the first attempt's. The holds block never makes a retry a new
# instruction, while a changed steer above the block still does.
test_idempotent_write_ignores_the_holds_block() {
  local state r1 r2 r3 r4 count
  state="$TMP_ROOT/idem-holds/state"; mkdir -p "$state"
  r1=$(inbox_lib "$state" fm_task_inbox_write_idempotent "$state" t1 \
    $'reconcile the books\n\nStanding captain holds in force:\n- hold 1-aaaa: close nothing') \
    || fail "idempotent write with a holds block failed"
  [ "$r1" = "$state/t1.inbox/001.msg" ] || fail "the first write should create 001.msg, got $r1"
  r2=$(inbox_lib "$state" fm_task_inbox_write_idempotent "$state" t1 \
    $'reconcile the books\n\nStanding captain holds in force:\n- hold 2-bbbb: merge nothing') \
    || fail "idempotent retry with a changed holds block failed"
  [ "$r2" = "$r1" ] || fail "a retry whose holds changed must land on the first record, got $r2"
  r3=$(inbox_lib "$state" fm_task_inbox_write_idempotent "$state" t1 "reconcile the books") \
    || fail "idempotent retry after every hold lifted failed"
  [ "$r3" = "$r1" ] || fail "a retry after the holds lifted must land on the first record, got $r3"
  count=$(find "$state/t1.inbox" -maxdepth 1 -name '*.msg' | wc -l | tr -d ' ')
  [ "$count" = 1 ] || fail "holds changes must not enqueue a duplicate, found $count records"
  r4=$(inbox_lib "$state" fm_task_inbox_write_idempotent "$state" t1 \
    $'reconcile the other books\n\nStanding captain holds in force:\n- hold 1-aaaa: close nothing') \
    || fail "idempotent write of a different steer failed"
  [ "$r4" = "$state/t1.inbox/002.msg" ] || fail "a different steer with the same holds is a new record, got $r4"
  assert_contains "$(inbox_lib "$state" fm_task_inbox_body "$r1")" "close nothing" \
    "the first record keeps the holds it was sent with"
  pass "inbox: the idempotent enqueue compares steers without their standing holds block"
}

test_idempotent_write_follows_concurrent_ack() {
  local state rec result count text
  state="$TMP_ROOT/idem-ack-race/state"; mkdir -p "$state"
  text="acknowledge while dedup scans"
  rec=$(inbox_lib "$state" fm_task_inbox_write_idempotent "$state" t1 "$text") \
    || fail "race fixture write failed"
  result=$(FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    eval "$(declare -f fm_task_inbox_body | sed "1s/fm_task_inbox_body/_original_fm_task_inbox_body/")"
    fm_task_inbox_body() {
      candidate=$1
      case "$candidate" in
        */handled/*) ;;
        *) mv "$candidate" "${candidate%/*}/handled/" || return 1
           candidate="${candidate%/*}/handled/${candidate##*/}" ;;
      esac
      _original_fm_task_inbox_body "$candidate"
    }
    fm_task_inbox_write_idempotent "$2" t1 "$3"
  ' _ "$ROOT/bin/fm-task-inbox-lib.sh" "$state" "$text") \
    || fail "idempotent enqueue failed while acknowledgement moved its candidate"
  [ "$result" = "$state/t1.inbox/handled/${rec##*/}" ] \
    || fail "dedup did not follow the concurrently acknowledged record: $result"
  count=$(find "$state/t1.inbox" -name '*.msg' | wc -l | tr -d ' ')
  [ "$count" = 1 ] || fail "acknowledgement racing dedup created a duplicate record"
  pass "inbox: idempotent enqueue follows a record concurrently moved to handled"
}

test_handled_mv_dedups_by_sequence() {
  local state r1 r2 oldest r3
  state="$TMP_ROOT/dedup/state"; mkdir -p "$state"
  r1=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "first")
  r2=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "second")
  [ "$r2" = "$state/t1.inbox/002.msg" ] || fail "second record should be 002.msg, got $r2"
  oldest=$(inbox_lib "$state" fm_task_inbox_oldest_unhandled "$state" t1)
  [ "$oldest" = "$r1" ] || fail "oldest unhandled should be 001, got $oldest"
  mv "$r1" "$state/t1.inbox/handled/"
  oldest=$(inbox_lib "$state" fm_task_inbox_oldest_unhandled "$state" t1)
  [ "$oldest" = "$r2" ] || fail "after the ack mv the oldest should advance to 002, got $oldest"
  # Re-acking the same message is a no-op: the record is already retired and
  # nothing re-lists it as unhandled.
  mv "$state/t1.inbox/001.msg" "$state/t1.inbox/handled/" 2>/dev/null \
    && fail "a second mv of an acked record should find nothing to move"
  mv "$r2" "$state/t1.inbox/handled/"
  if inbox_lib "$state" fm_task_inbox_oldest_unhandled "$state" t1 >/dev/null; then
    fail "a fully handled inbox should report no unhandled record"
  fi
  # An acknowledged sequence is never reissued, so a message is processed at
  # most once per worker lifetime even if every doorbell is duplicated.
  r3=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "third")
  [ "$r3" = "$state/t1.inbox/003.msg" ] || fail "a handled sequence was reissued: $r3"
  pass "inbox: the handled mv is the idempotent ack and sequences are never reissued"
}

test_concurrent_writers_never_clobber() {
  local state i pids=() count failed=0
  state="$TMP_ROOT/race/state"; mkdir -p "$state"
  # This asserts serialization, not throughput within the production 5s wait.
  # Allow the six writers to take turns even on a heavily loaded test host.
  for i in 1 2 3 4 5 6; do
    FM_TASK_INBOX_LOCK_WAIT_SECS=120 \
      inbox_lib "$state" fm_task_inbox_write "$state" t1 "steer number $i" >/dev/null &
    pids+=($!)
  done
  for i in "${pids[@]}"; do
    wait "$i" || failed=1
  done
  [ "$failed" = 0 ] || fail "a concurrent inbox write failed"
  count=$(find "$state/t1.inbox" -maxdepth 1 -name '*.msg' | wc -l | tr -d ' ')
  [ "$count" = 6 ] || fail "6 concurrent writes should yield 6 records, got $count:"$'\n'"$(ls "$state/t1.inbox")"
  for i in 1 2 3 4 5 6; do
    grep -rqF "steer number $i" "$state/t1.inbox" \
      || fail "steer number $i was lost in the concurrent write race"
  done
  pass "inbox: concurrent writers serialize on the sequence lock and lose nothing"
}

test_writer_retries_after_a_vanished_lock_collision() {
  local state fakebin marker rec real_ln
  state="$TMP_ROOT/vanished-lock-race/state"
  fakebin="$TMP_ROOT/vanished-lock-race/fakebin"
  marker="$TMP_ROOT/vanished-lock-race/first-ln-failed"
  mkdir -p "$state" "$fakebin"
  real_ln=$(command -v ln)
  cat > "$fakebin/ln" <<'SH'
#!/usr/bin/env bash
set -u
if [ ! -e "$FM_FAKE_LN_MARKER" ]; then
  : > "$FM_FAKE_LN_MARKER"
  exit 1
fi
exec "$FM_REAL_LN" "$@"
SH
  chmod +x "$fakebin/ln"

  rec=$(PATH="$fakebin:$PATH" FM_REAL_LN="$real_ln" FM_FAKE_LN_MARKER="$marker" \
    inbox_lib "$state" fm_task_inbox_write "$state" t1 "steer after collision") \
    || fail "a writer abandoned an acquisition whose competing lock had already vanished"
  [ -f "$rec" ] || fail "the retry after a vanished lock collision did not write its record"
  pass "inbox: a writer retries when a competing lock vanishes after its failed claim"
}

test_ladder_writes_ignore_vanished_inbox() {
  local state rec
  state="$TMP_ROOT/vanished/state"; mkdir -p "$state"
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "retired task")
  rm -rf "$state/t1.inbox"
  inbox_lib "$state" fm_task_inbox_record_ring "$state" t1 "$rec" \
    || fail "ring bookkeeping should ignore a concurrently removed inbox"
  inbox_lib "$state" fm_task_inbox_record_escalated "$state" t1 "$rec" \
    || fail "escalation bookkeeping should ignore a concurrently removed inbox"
  [ ! -e "$state/t1.inbox" ] || fail "bookkeeping recreated a retired task inbox"
  pass "inbox: ladder bookkeeping ignores a concurrently removed inbox"
}

test_fire_and_forget_records_never_enter_the_ladder() {
  local state fire tracked action
  state="$TMP_ROOT/fire-and-forget/state"; mkdir -p "$state"
  fire=$(inbox_lib "$state" fm_task_inbox_write_idempotent "$state" t1 "one-shot steer" fire-and-forget)
  age_path "$fire"
  action=$(FM_TASK_INBOX_GRACE_SECS=0 FM_TASK_INBOX_RING_MAX=0 \
    inbox_lib "$state" fm_task_inbox_due_action "$state" t1)
  [ "$action" = quiet ] || fail "a fire-and-forget record entered the re-ring ladder: $action"
  tracked=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "tracked steer")
  age_path "$tracked"
  action=$(FM_TASK_INBOX_GRACE_SECS=0 FM_TASK_INBOX_RING_MAX=0 \
    inbox_lib "$state" fm_task_inbox_due_action "$state" t1)
  [ "$action" = "escalate $tracked 0" ] \
    || fail "a fire-and-forget record hid the later tracked steer: $action"
  [ -f "$fire" ] || fail "excluding fire-and-forget from escalation removed its durable record"
  pass "inbox: fire-and-forget records stay durable and outside the ladder"
}

test_fire_and_forget_retry_is_owed_once() {
  local state fire tracked action
  state="$TMP_ROOT/faf-retry/state"; mkdir -p "$state" "$TMP_ROOT/faf-retry/config"
  : > "$TMP_ROOT/faf-retry/config/wait-no-turns"
  export FM_CONFIG_OVERRIDE="$TMP_ROOT/faf-retry/config"
  fire=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "one-shot steer" fire-and-forget)
  age_path "$fire"
  inbox_lib "$state" fm_task_inbox_mark_retry "$state" t1 "$fire"
  action=$(FM_TASK_INBOX_GRACE_SECS=3600 inbox_lib "$state" fm_task_inbox_due_action "$state" t1)
  [ "$action" = quiet ] || fail "a retry inside grace should be quiet, got: $action"
  age_path "$state/t1.inbox/.retry-ring"
  action=$(FM_TASK_INBOX_GRACE_SECS=60 inbox_lib "$state" fm_task_inbox_due_action "$state" t1)
  [ "$action" = "retry $fire" ] || fail "an aged retry mark should be due its ring, got: $action"
  # An ordinary record's ladder rings the same inbox, so the retry waits behind it.
  tracked=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "tracked steer")
  age_path "$tracked"
  action=$(FM_TASK_INBOX_GRACE_SECS=60 inbox_lib "$state" fm_task_inbox_due_action "$state" t1)
  [ "$action" = "ring $tracked" ] || fail "a pending ordinary record should own the ring, got: $action"
  mv "$tracked" "$state/t1.inbox/handled/"
  action=$(FM_TASK_INBOX_GRACE_SECS=60 inbox_lib "$state" fm_task_inbox_due_action "$state" t1)
  [ "$action" = "retry $fire" ] || fail "the retry should resume once the ordinary record is handled, got: $action"
  # Once spent, the record is quiet for good: no second retry and no escalation.
  inbox_lib "$state" fm_task_inbox_clear_retry "$state" t1 "$fire"
  action=$(FM_TASK_INBOX_GRACE_SECS=0 FM_TASK_INBOX_RING_MAX=0 \
    inbox_lib "$state" fm_task_inbox_due_action "$state" t1)
  [ "$action" = quiet ] || fail "a spent retry rang or escalated again: $action"
  # An acknowledged record drops its mark.
  inbox_lib "$state" fm_task_inbox_mark_retry "$state" t1 "$fire"
  age_path "$state/t1.inbox/.retry-ring"
  mv "$fire" "$state/t1.inbox/handled/"
  action=$(FM_TASK_INBOX_GRACE_SECS=60 inbox_lib "$state" fm_task_inbox_due_action "$state" t1)
  [ "$action" = quiet ] || fail "an acknowledged record's retry should be dropped, got: $action"
  [ ! -e "$state/t1.inbox/.retry-ring" ] || fail "an acknowledged record kept its retry mark"
  unset FM_CONFIG_OVERRIDE
  pass "inbox: a fire-and-forget record whose ring did not land is owed exactly one retry"
}

# A retry mark is ignored while config/wait-no-turns is absent.
test_fire_and_forget_retry_is_quiet_without_the_flag() {
  local state fire action
  state="$TMP_ROOT/faf-retry-off/state"; mkdir -p "$state" "$TMP_ROOT/faf-retry-off/config"
  export FM_CONFIG_OVERRIDE="$TMP_ROOT/faf-retry-off/config"
  fire=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "one-shot steer" fire-and-forget)
  age_path "$fire"
  inbox_lib "$state" fm_task_inbox_mark_retry "$state" t1 "$fire"
  age_path "$state/t1.inbox/.retry-ring"
  action=$(FM_TASK_INBOX_GRACE_SECS=60 inbox_lib "$state" fm_task_inbox_due_action "$state" t1)
  [ "$action" = quiet ] || fail "an absent flag still owed a retry ring, got: $action"
  [ -e "$state/t1.inbox/.retry-ring" ] || fail "an absent flag removed a retry mark it should have left"
  unset FM_CONFIG_OVERRIDE
  pass "inbox: without config/wait-no-turns a fire-and-forget retry mark stays quiet"
}

# An escalated record stays with recovery while the ladder moves to the next
# waiting record: a stuck oldest record never silences the records behind it,
# each record escalates at most once, and once every waiting record escalated
# the inbox stays quiet.
test_ladder_moves_past_an_escalated_record() {
  local state first second action
  state="$TMP_ROOT/ladder-next/state"; mkdir -p "$state"
  first=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "stuck ask")
  second=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "redirect")
  age_path "$first"; age_path "$second"
  inbox_lib "$state" fm_task_inbox_record_escalated "$state" t1 "$first"
  action=$(FM_TASK_INBOX_GRACE_SECS=60 FM_TASK_INBOX_RING_MAX=3 inbox_lib "$state" fm_task_inbox_due_action "$state" t1)
  [ "$action" = "ring $second" ] || fail "a record behind an escalated one was not rung, got: $action"
  printf '%s\t3\t100\n' "${second##*/}" > "$state/t1.inbox/.ring-state"
  action=$(FM_TASK_INBOX_GRACE_SECS=60 FM_TASK_INBOX_RING_MAX=3 inbox_lib "$state" fm_task_inbox_due_action "$state" t1)
  [ "$action" = "escalate $second 3" ] || fail "a record behind an escalated one never escalated, got: $action"
  inbox_lib "$state" fm_task_inbox_record_escalated "$state" t1 "$second"
  action=$(FM_TASK_INBOX_GRACE_SECS=60 FM_TASK_INBOX_RING_MAX=3 inbox_lib "$state" fm_task_inbox_due_action "$state" t1)
  [ "$action" = quiet ] || fail "an inbox whose waiting records all escalated was not quiet, got: $action"
  pass "inbox: the ladder moves past an escalated record and escalates each record once"
}

test_ring_ladder_policy() {
  local state rec action
  state="$TMP_ROOT/ladder/state"; mkdir -p "$state"
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "do the thing")
  # Within grace: quiet.
  action=$(FM_TASK_INBOX_GRACE_SECS=3600 inbox_lib "$state" fm_task_inbox_due_action "$state" t1)
  [ "$action" = quiet ] || fail "a fresh unhandled message inside grace should be quiet, got: $action"
  # Past grace: one ring is due.
  age_path "$rec"
  action=$(FM_TASK_INBOX_GRACE_SECS=60 inbox_lib "$state" fm_task_inbox_due_action "$state" t1)
  [ "$action" = "ring $rec" ] || fail "an aged unhandled message should be due a ring, got: $action"
  # A just-recorded ring holds the spacing: quiet until another grace elapses.
  inbox_lib "$state" fm_task_inbox_record_ring "$state" t1 "$rec"
  action=$(FM_TASK_INBOX_GRACE_SECS=60 inbox_lib "$state" fm_task_inbox_due_action "$state" t1)
  [ "$action" = quiet ] || fail "a ring within the spacing window should be quiet, got: $action"
  # Backdate the ladder: the next ring becomes due, and at the budget the
  # action turns into a single escalation.
  printf '001.msg\t1\t100\n' > "$state/t1.inbox/.ring-state"
  action=$(FM_TASK_INBOX_GRACE_SECS=60 FM_TASK_INBOX_RING_MAX=3 inbox_lib "$state" fm_task_inbox_due_action "$state" t1)
  [ "$action" = "ring $rec" ] || fail "an aged ladder should ring again, got: $action"
  printf '001.msg\t3\t100\n' > "$state/t1.inbox/.ring-state"
  action=$(FM_TASK_INBOX_GRACE_SECS=60 FM_TASK_INBOX_RING_MAX=3 inbox_lib "$state" fm_task_inbox_due_action "$state" t1)
  [ "$action" = "escalate $rec 3" ] || fail "a spent ring budget should escalate, got: $action"
  # Escalation fires at most once per message.
  inbox_lib "$state" fm_task_inbox_record_escalated "$state" t1 "$rec"
  action=$(FM_TASK_INBOX_GRACE_SECS=60 FM_TASK_INBOX_RING_MAX=3 inbox_lib "$state" fm_task_inbox_due_action "$state" t1)
  [ "$action" = quiet ] || fail "an escalated message should stay quiet for recovery, got: $action"
  # The acknowledgement resets the ladder: the next message starts fresh.
  mv "$rec" "$state/t1.inbox/handled/"
  action=$(FM_TASK_INBOX_GRACE_SECS=60 inbox_lib "$state" fm_task_inbox_due_action "$state" t1)
  [ "$action" = quiet ] || fail "a handled inbox should be quiet, got: $action"
  [ ! -e "$state/t1.inbox/.escalated" ] || fail "the ack should clear the escalation marker"
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "next thing")
  age_path "$rec"
  action=$(FM_TASK_INBOX_GRACE_SECS=60 FM_TASK_INBOX_RING_MAX=3 inbox_lib "$state" fm_task_inbox_due_action "$state" t1)
  [ "$action" = "ring $rec" ] || fail "the next message should start a fresh ladder, got: $action"
  pass "inbox: the re-ring ladder paces by grace, escalates once, and resets on ack"
}

test_watcher_rerings_idle_pane_quietly() {
  local dir state out log pid rec
  dir=$(setup_watch_case rering)
  state="$dir/state"; out="$dir/watch.out"; log="$dir/send.log"; : > "$log"
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "please continue")
  age_path "$rec"
  watch_bg "$state" "$dir/fakebin" "$out" \
    FM_SEND_LOG="$log" FM_FAKE_TMUX_CAPTURE="$(idle_capture "$dir")" \
    FM_TASK_INBOX_RING_MAX=99
  pid=$!
  local i=0
  while [ "$i" -lt 100 ]; do
    grep -qF 'Firstmate instruction waiting' "$log" 2>/dev/null && break
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.1
    i=$((i + 1))
  done
  grep -qF "Firstmate instruction waiting: list \"\$FM_TASK_INBOX\"/*.msg in your 't1.inbox' steering inbox" "$log" \
    || { kill "$pid" 2>/dev/null; fail "the watcher never re-rang the doorbell:"$'\n'"$(cat "$log")"; }
  kill -0 "$pid" 2>/dev/null \
    || fail "a healthy re-ring must not wake firstmate (watcher exited):"$'\n'"$(cat "$out")"
  [ ! -s "$state/.wake-queue" ] \
    || { kill "$pid" 2>/dev/null; fail "a healthy re-ring queued a wake:"$'\n'"$(cat "$state/.wake-queue")"; }
  # The acknowledgement silences the ladder: no further doorbells after the mv.
  mv "$rec" "$state/t1.inbox/handled/"
  sleep 2.5
  : > "$log"
  sleep 2.5
  kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
  [ ! -s "$log" ] || fail "the watcher kept ringing after the ack:"$'\n'"$(cat "$log")"
  pass "watcher: an unhandled aged message on an idle pane re-rings without waking firstmate, and the ack silences it"
}

# The escalation names the pane state it actually read: a harness whose busy
# state is unverified (Codex reads `unknown codex-unverified`) is never reported
# as an idle pane, a confirmed idle pane still is, and a busy one is deferred.
test_escalation_names_the_pane_state_it_read() {
  local dir rec q harness
  for harness in codex grok; do
    dir=$(setup_watch_case "verdict-$harness")
    fm_write_meta "$dir/state/t1.meta" "window=sess:fm-t1" "kind=ship" "harness=$harness"
    rec=$(inbox_lib "$dir/state" fm_task_inbox_write "$dir/state" t1 "please rebase")
    age_path "$rec"
    PATH="$dir/fakebin:$PATH" FM_STATE_OVERRIDE="$dir/state" FM_SEND_LOG="$dir/send.log" \
      FM_FAKE_TMUX_CAPTURE="$(idle_capture "$dir")" FM_TASK_INBOX_GRACE_SECS=0 FM_TASK_INBOX_RING_MAX=0 \
      bash -c '. "$1" && inbox_steer_check sess:fm-t1 t1' _ "$WATCH" > "$dir/check.out" 2>&1
    q=$(cat "$dir/state/.wake-queue" 2>/dev/null)
    case "$harness" in
      codex)
        assert_contains "$q" "while its pane state is unknown (codex-unverified)" \
          "an unverified Codex pane must escalate as unknown with its source"
        case "$q" in *"idle pane"*) fail "an unverified Codex pane was reported idle: $q" ;; esac
        ;;
      grok)
        assert_contains "$q" "with an idle pane" "a confirmed idle pane must still escalate as idle"
        ;;
    esac
  done
  dir=$(busy_case verdict-busy)
  busy_steer_check "$dir"
  [ ! -s "$dir/state/.wake-queue" ] || fail "a confirmed busy pane must be deferred, not escalated: $(cat "$dir/state/.wake-queue") $(cat "$dir/check.out")"
  pass "watcher: an unread-steer escalation says unknown for an unverified pane, idle only when idle, and waits on busy"
}

test_watcher_waits_on_busy_pane() {
  local dir wakes
  dir=$(busy_case busywait)
  busy_steer_check "$dir"
  [ ! -s "$dir/state/.wake-queue" ] || fail "first busy deferral must wait"
  busy_steer_check "$dir"
  grep -q 'stuck-busy' "$dir/state/.wake-queue" \
    || fail "consecutive busy deferrals did not escalate across watcher restart"
  [ ! -s "$dir/send.log" ] || fail "busy escalation typed into the pane"
  wakes=$(wc -l < "$dir/state/.wake-queue")
  busy_steer_check "$dir"
  [ "$(wc -l < "$dir/state/.wake-queue")" = "$wakes" ] || fail "busy escalation repeated"
  [ -f "$dir/state/t1.inbox/001.msg" ] || fail "busy escalation lost the steer"
  pass "watcher: busy deferrals survive restart, escalate once at the bound, and never type"
}

test_offline_secondmate_keeps_mail() {
  local dir state
  dir=$(busy_case offline-mate)
  state="$dir/state"
  fm_write_meta "$state/t1.meta" "window=sess:fm-t1" "kind=secondmate" "harness=grok"
  # A previous session already spent its retries on this record.
  printf '001.msg\t99\t1\n' > "$state/t1.inbox/.ring-state"
  FM_FAKE_TMUX_AGENT=zsh busy_steer_check "$dir"
  FM_FAKE_TMUX_MISSING=1 busy_steer_check "$dir"
  [ -f "$state/t1.inbox/001.msg" ] && [ ! -s "$dir/send.log" ] || fail "offline mail lost or typed"
  [ ! -s "$state/.wake-queue" ] && [ ! -s "$state/t1.inbox/.escalated" ] || fail "offline mail escalated"
  busy_steer_check "$dir" "$(idle_capture "$dir")"
  mv "$state/t1.inbox/001.msg" "$state/t1.inbox/handled/"
  busy_steer_check "$dir" "$(idle_capture "$dir")"
  [ "$(grep -c 'Firstmate instruction waiting' "$dir/send.log")" = 1 ] || fail "queued mail did not ring once"
  pass "offline secondmate mail rings once on return and stays quiet after pickup"
}

test_watcher_busy_secondmate_unread_inbox_names_immediate_recovery() {
  local dir state
  dir=$(busy_case busy-secondmate)
  state="$dir/state"
  fm_write_meta "$state/t1.meta" "window=sess:fm-t1" "kind=secondmate" "harness=grok"
  printf '001.msg\t2\t%s\t\n' "$(date +%s)" > "$state/t1.inbox/.recover-state"
  busy_steer_check "$dir"
  [ ! -s "$state/.wake-queue" ] || fail "first busy secondmate deferral must wait"
  busy_steer_check "$dir"
  grep -qF 'fm-control.sh t1 interrupt' "$state/.wake-queue" \
    || fail "busy secondmate wake omitted immediate interruption"
  grep -qF 'fm-send.sh t1' "$state/.wake-queue" \
    || fail "busy secondmate wake omitted redirection"
  pass "watcher: a busy secondmate's unread ask names immediate interrupt and redirect"
}

test_watcher_busy_budget_resets_on_ring_and_ack() {
  local dir rec
  dir=$(busy_case busy-reset)
  busy_steer_check "$dir"
  busy_steer_check "$dir" "$(idle_capture "$dir")"
  grep -q 'Firstmate instruction waiting' "$dir/send.log" || fail "idle transition did not ring"
  busy_steer_check "$dir"
  [ ! -s "$dir/state/.wake-queue" ] || fail "delivered ring did not reset busy budget"
  rec=$(inbox_lib "$dir/state" fm_task_inbox_write "$dir/state" t1 "next steer")
  mv "$dir/state/t1.inbox/001.msg" "$dir/state/t1.inbox/handled/"
  busy_steer_check "$dir"
  [ ! -s "$dir/state/.wake-queue" ] || fail "ack did not reset busy budget for already queued successor"
  mv "$rec" "$dir/state/t1.inbox/handled/"
  busy_steer_check "$dir"
  [ ! -e "$dir/state/t1.inbox/.busy-state" ] || fail "empty inbox retained busy budget"
  pass "watcher: delivery and acknowledgement reset the durable busy budget"
}

test_watcher_busy_bookkeeping_failure_surfaces() {
  local dir
  dir=$(busy_case busy-unwritable)
  mkdir "$dir/state/t1.inbox/.busy-state"
  busy_steer_check "$dir"
  grep -q 'bookkeeping unwritable' "$dir/state/.wake-queue" \
    || fail "unwritable busy budget silently deferred forever"
  [ ! -s "$dir/send.log" ] || fail "bookkeeping failure typed into busy pane"
  pass "watcher: unwritable busy bookkeeping surfaces without typing"
}

# Fail only the busy-state unlink, leaving reads and escalation-marker writes
# available. Unlike directory permissions, this fault also works as root in CI.
block_busy_reset() {  # <case-dir>
  local real_rm
  real_rm=$(command -v rm)
  cat > "$1/fakebin/rm" <<SH
#!/usr/bin/env bash
for arg in "\$@"; do
  case "\$arg" in */t1.inbox/.busy-state) exit 1 ;; esac
done
exec "$real_rm" "\$@"
SH
  chmod +x "$1/fakebin/rm"
}

test_watcher_successor_busy_reset_failure_surfaces() {
  local mode=$1 dir rec check capture
  dir=$(busy_case "successor-reset-failure-$mode")
  busy_steer_check "$dir"
  rec=$(inbox_lib "$dir/state" fm_task_inbox_write "$dir/state" t1 "queued successor")
  mv "$dir/state/t1.inbox/001.msg" "$dir/state/t1.inbox/handled/"
  block_busy_reset "$dir"
  capture=$(idle_capture "$dir")
  [ "$mode" != busy ] || capture="$dir/busy.capture"
  for check in 1 2 3; do
    busy_steer_check "$dir" "$capture"
    if [ "$mode" = busy ] && [ "$check" = 1 ]; then
      [ ! -s "$dir/state/.wake-queue" ] || fail "successor inherited its predecessor's busy count"
      continue
    fi
    [ "$(wc -l < "$dir/state/.wake-queue" 2>/dev/null | tr -d ' ')" = 1 ] \
      || fail "$mode successor must surface once, including check $check"
  done
  [ "$(cat "$dir/state/t1.inbox/.escalated")" = "${rec##*/}" ] \
    || fail "reset failure did not mark the successor as escalated"
  case "$mode" in
    idle)
      grep -q 'steering-inbox busy bookkeeping unwritable' "$dir/state/.wake-queue" || fail "successor lost the reset failure reason"
      [ "$(cut -f1 "$dir/state/t1.inbox/.busy-state")" = 001.msg ] || fail "successor fixture did not retain predecessor state"
      ;;
    busy)
      grep -q 'stuck-busy after 2 consecutive' "$dir/state/.wake-queue" || fail "successor did not get its own busy budget"
      ;;
  esac
  [ ! -s "$dir/send.log" ] || fail "reset failure tried delivery before reporting the error"
  [ -f "$rec" ] || fail "reset failure lost the queued successor"
  pass "watcher: $mode successor surfaces once despite unremovable predecessor bookkeeping"
}

test_watcher_nonbusy_reset_failure_escalates_once() {
  local mode=$1 dir rec capture check
  dir=$(busy_case "reset-failure-$mode")
  rec="$dir/state/t1.inbox/001.msg"
  busy_steer_check "$dir"
  block_busy_reset "$dir"
  capture=$(idle_capture "$dir")
  if [ "$mode" = protected ]; then
    printf '╭──────────────────╮\n│ captain draft    │\n╰──────────────────╯\n' > "$capture"
  fi
  for check in 1 2 3; do
    busy_steer_check "$dir" "$capture"
    [ "$(grep -c 'steering-inbox busy bookkeeping unwritable' "$dir/state/.wake-queue" 2>/dev/null)" = 1 ] \
      || fail "$mode reset failure repeated or lost its wake on check $check"
  done
  [ "$(cat "$dir/state/t1.inbox/.escalated")" = 001.msg ] || fail "$mode reset failure was not marked escalated"
  [ ! -s "$dir/send.log" ] || fail "$mode reset failure typed into the pane"
  [ -f "$rec" ] || fail "$mode reset failure lost the unhandled instruction"
  # The marker belongs to this record, not the next one after repair and ack.
  rm "$dir/fakebin/rm"
  mv "$rec" "$dir/state/t1.inbox/handled/"
  rec=$(inbox_lib "$dir/state" fm_task_inbox_write "$dir/state" t1 "after repair")
  busy_steer_check "$dir" "$(idle_capture "$dir")"
  grep -q 'Firstmate instruction waiting' "$dir/send.log" || fail "$mode repair did not restore delivery"
  [ "$(cut -f1 "$dir/state/t1.inbox/.ring-state")" = "${rec##*/}" ] || fail "$mode repair lost the delivery ladder"
  pass "watcher: persistent $mode busy-reset failure escalates once and later instructions still deliver"
}

test_watcher_busy_limit_validation() {
  local limit=$1 expected=$2 dir check
  dir=$(busy_case "busy-limit-$limit")
  for ((check=1; check<expected; check++)); do
    busy_steer_check "$dir" "$dir/busy.capture" "$limit"
    [ ! -s "$dir/state/.wake-queue" ] || fail "busy limit '$limit' escalated early at $check"
  done
  busy_steer_check "$dir" "$dir/busy.capture" "$limit"
  grep -q "stuck-busy after $expected consecutive" "$dir/state/.wake-queue" 2>/dev/null \
    || fail "busy limit '$limit' did not escalate at $expected"
  busy_steer_check "$dir" "$dir/busy.capture" "$limit"
  [ "$(wc -l < "$dir/state/.wake-queue" | tr -d ' ')" = 1 ] || fail "busy limit '$limit' repeated escalation"
  [ ! -s "$dir/send.log" ] || fail "busy limit '$limit' typed into the pane"
  pass "watcher: busy limit '$limit' escalates exactly once at $expected"
}

test_watcher_retry_ignores_busy_reset_failure() {
  local dir rec check
  dir=$(busy_case retry-reset-failure)
  busy_steer_check "$dir"
  mv "$dir/state/t1.inbox/001.msg" "$dir/state/t1.inbox/handled/"
  mkdir -p "$dir/config"
  : > "$dir/config/wait-no-turns"
  rec=$(inbox_lib "$dir/state" fm_task_inbox_write "$dir/state" t1 "one-shot steer" fire-and-forget)
  inbox_lib "$dir/state" fm_task_inbox_mark_retry "$dir/state" t1 "$rec"
  block_busy_reset "$dir"
  for check in 1 2 3; do
    FM_CONFIG_OVERRIDE="$dir/config" busy_steer_check "$dir" "$(idle_capture "$dir")"
    [ ! -s "$dir/state/.wake-queue" ] || fail "fire-and-forget retry escalated a busy reset failure on check $check"
  done
  [ "$(grep -c 'Firstmate instruction waiting' "$dir/send.log")" = 1 ] || fail "fire-and-forget retry did not ring exactly once"
  [ ! -e "$dir/state/t1.inbox/.retry-ring" ] || fail "fire-and-forget retry kept its retry mark"
  [ ! -e "$dir/state/t1.inbox/.escalated" ] || fail "fire-and-forget retry entered escalation"
  [ -f "$rec" ] || fail "fire-and-forget retry lost its instruction"
  pass "watcher: unremovable obsolete busy state does not block or escalate a fire-and-forget retry"
}

test_watcher_successor_escalation_stays_quiet() {
  local mode=$1 dir rec agent='' missing=0 check
  dir=$(busy_case "successor-$mode")
  busy_steer_check "$dir" "$(idle_capture "$dir")"
  grep -q 'Firstmate instruction waiting' "$dir/send.log" || fail "predecessor did not ring"
  rec=$(inbox_lib "$dir/state" fm_task_inbox_write "$dir/state" t1 "queued successor")
  mv "$dir/state/t1.inbox/001.msg" "$dir/state/t1.inbox/handled/"
  case "$mode" in
    busy)
      busy_steer_check "$dir"
      [ ! -s "$dir/state/.wake-queue" ] || fail "successor escalated on its first busy check"
      ;;
    dead) agent=zsh ;;
    missing) missing=1 ;;
    unwritable) mkdir "$dir/state/t1.inbox/.busy-state" ;;
  esac
  FM_FAKE_TMUX_AGENT="$agent" FM_FAKE_TMUX_MISSING="$missing" busy_steer_check "$dir"
  grep -qF "$rec" "$dir/state/.wake-queue" || fail "$mode successor did not escalate"
  for check in 1 2 3; do
    FM_FAKE_TMUX_AGENT="$agent" FM_FAKE_TMUX_MISSING="$missing" busy_steer_check "$dir"
    [ "$(wc -l < "$dir/state/.wake-queue" | tr -d ' ')" = 1 ] \
      || fail "$mode successor escalation repeated on check $check with stale predecessor ring history"
  done
  [ "$(cut -f1 "$dir/state/t1.inbox/.ring-state")" = 001.msg ] \
    || fail "$mode successor changed the predecessor's delivery history"
  [ "$(wc -l < "$dir/send.log" | tr -d ' ')" = 1 ] || fail "$mode successor was typed into"
  [ -f "$rec" ] || fail "$mode successor lost its unhandled instruction"
  mv "$rec" "$dir/state/t1.inbox/handled/"
  rec=$(inbox_lib "$dir/state" fm_task_inbox_write "$dir/state" t1 "next instruction")
  [ "$(FM_TASK_INBOX_GRACE_SECS=0 inbox_lib "$dir/state" fm_task_inbox_due_action "$dir/state" t1)" = "ring $rec" ] \
    || fail "$mode successor escalation suppressed the next instruction"
  pass "watcher: $mode successor escalates once despite stale predecessor ring history"
}

test_watcher_nonbusy_attempt_resets_busy_streak() {
  local mode=$1 dir capture send_fail=0
  dir=$(busy_case "busy-reset-$mode")
  busy_steer_check "$dir"
  [ ! -s "$dir/state/.wake-queue" ] || fail "$mode first busy check escalated"
  capture=$(idle_capture "$dir")
  case "$mode" in
    protected)
      printf '╭──────────────────╮\n│ captain draft    │\n╰──────────────────╯\n' > "$capture"
      ;;
    failed) send_fail=1 ;;
  esac
  FM_FAKE_TMUX_SEND_FAIL="$send_fail" busy_steer_check "$dir" "$capture"
  case "$mode" in
    protected) [ ! -s "$dir/send.log" ] || fail "protected composer was typed into" ;;
    failed) grep -q '^send failed$' "$dir/send.log" || fail "delivery failure was not exercised" ;;
  esac
  [ "$(cut -f2 "$dir/state/t1.inbox/.ring-state")" = 1 ] \
    || fail "$mode delivery did not consume one ordinary attempt"
  busy_steer_check "$dir"
  [ ! -s "$dir/state/.wake-queue" ] || fail "$mode non-busy delivery did not reset the busy streak"
  busy_steer_check "$dir"
  grep -q 'stuck-busy after 2 consecutive' "$dir/state/.wake-queue" \
    || fail "$mode fresh busy streak did not escalate at the bound"
  [ "$(cut -f2 "$dir/state/t1.inbox/.ring-state")" = 1 ] \
    || fail "$mode busy checks changed the ordinary attempt ladder"
  [ -f "$dir/state/t1.inbox/001.msg" ] || fail "$mode lost the unhandled instruction"
  pass "watcher: a non-busy $mode delivery breaks the busy streak and preserves the attempt ladder"
}

test_watcher_quiet_on_healthy_inbox() {
  local dir state out log pid
  dir=$(setup_watch_case healthy)
  state="$dir/state"; out="$dir/watch.out"; log="$dir/send.log"; : > "$log"
  mkdir -p "$state/t1.inbox/handled"
  watch_bg "$state" "$dir/fakebin" "$out" \
    FM_SEND_LOG="$log" FM_FAKE_TMUX_CAPTURE="$(idle_capture "$dir")" \
    FM_TASK_INBOX_RING_MAX=99
  pid=$!
  sleep 4
  kill -0 "$pid" 2>/dev/null || fail "the watcher exited on a healthy empty inbox:"$'\n'"$(cat "$out")"
  kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
  [ ! -s "$log" ] || fail "an empty inbox rang a doorbell:"$'\n'"$(cat "$log")"
  [ ! -s "$state/.wake-queue" ] || fail "an empty inbox queued a wake:"$'\n'"$(cat "$state/.wake-queue")"
  pass "watcher: a healthy or empty inbox stays completely silent"
}

test_watcher_ack_silences_unwritable_ladder() {
  local dir state out log pid rec rings i=0
  dir=$(setup_watch_case ack-unwritable-ladder)
  state="$dir/state"; out="$dir/watch.out"; log="$dir/send.log"; : > "$log"
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "please continue")
  age_path "$rec"
  mkdir "$state/t1.inbox/.ring-state"
  watch_bg "$state" "$dir/fakebin" "$out" \
    FM_SEND_LOG="$log" FM_FAKE_TMUX_CAPTURE="$(idle_capture "$dir")" \
    FM_ACK_RECORD="$rec" FM_TASK_INBOX_RING_MAX=99
  pid=$!
  while [ "$i" -lt 100 ]; do
    [ -f "$state/t1.inbox/handled/001.msg" ] && break
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.1
    i=$((i + 1))
  done
  [ -f "$state/t1.inbox/handled/001.msg" ] \
    || { kill "$pid" 2>/dev/null; fail "the doorbell stub did not acknowledge the record"; }
  sleep 2
  kill -0 "$pid" 2>/dev/null \
    || fail "the watcher escalated ladder failure after the record was acknowledged:"$'\n'"$(cat "$out")"
  kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
  rings=$(grep -cF 'Firstmate instruction waiting' "$log" || true)
  [ "$rings" = 1 ] || fail "acknowledgement should silence retries, got $rings doorbells:"$'\n'"$(cat "$log")"
  [ ! -s "$state/.wake-queue" ] \
    || fail "an acknowledged record queued a bookkeeping wake:"$'\n'"$(cat "$state/.wake-queue")"
  pass "watcher: acknowledgement silences an unwritable ladder without a stale wake"
}

test_watcher_surfaces_unwritable_ladder() {
  local dir state out log pid rec rings wakes
  dir=$(setup_watch_case unwritable-ladder)
  state="$dir/state"; out="$dir/watch.out"; log="$dir/send.log"; : > "$log"
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "please continue")
  age_path "$rec"
  mkdir "$state/t1.inbox/.ring-state"
  watch_bg "$state" "$dir/fakebin" "$out" \
    FM_SEND_LOG="$log" FM_FAKE_TMUX_CAPTURE="$(idle_capture "$dir")" \
    FM_TASK_INBOX_RING_MAX=99
  pid=$!
  wait_watcher_gone "$pid" \
    || { kill "$pid" 2>/dev/null; fail "the watcher silently retried with unwritable ladder bookkeeping"; }
  rings=$(grep -cF 'Firstmate instruction waiting' "$log" || true)
  [ "$rings" = 1 ] || fail "expected one doorbell before the bookkeeping wake, got $rings:"$'\n'"$(cat "$log")"
  wakes=$(grep -cF 'steering-inbox ladder bookkeeping unwritable' "$state/.wake-queue" || true)
  [ "$wakes" = 1 ] \
    || fail "expected exactly one bookkeeping-unwritable stale wake, got $wakes:"$'\n'"$(cat "$state/.wake-queue" 2>/dev/null)"
  grep -qF "$state/t1.inbox/.ring-state cannot be written" "$state/.wake-queue" \
    || fail "the stale wake did not identify the unwritable ladder:"$'\n'"$(cat "$state/.wake-queue")"
  [ -f "$rec" ] || fail "the unhandled record disappeared during bookkeeping failure"
  grep -qF 'stale:' "$out" \
    || fail "the watcher should exit through the ordinary stale wake:"$'\n'"$(cat "$out")"
  pass "watcher: unwritable ladder bookkeeping surfaces a stale wake after the doorbell"
}

test_watcher_pays_fire_and_forget_retry_once() {
  local dir state out log pid fire rings i=0
  dir=$(setup_watch_case faf-retry)
  mkdir -p "$dir/config"
  : > "$dir/config/wait-no-turns"
  state="$dir/state"; out="$dir/watch.out"; log="$dir/send.log"; : > "$log"
  fire=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "one-shot steer" fire-and-forget)
  age_path "$fire"
  inbox_lib "$state" fm_task_inbox_mark_retry "$state" t1 "$fire"
  age_path "$state/t1.inbox/.retry-ring"
  watch_bg "$state" "$dir/fakebin" "$out" \
    FM_CONFIG_OVERRIDE="$dir/config" \
    FM_SEND_LOG="$log" FM_FAKE_TMUX_CAPTURE="$(idle_capture "$dir")" \
    FM_TASK_INBOX_RING_MAX=1
  pid=$!
  while [ "$i" -lt 100 ]; do
    grep -qF 'Firstmate instruction waiting' "$log" 2>/dev/null && break
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.1
    i=$((i + 1))
  done
  sleep 3
  kill -0 "$pid" 2>/dev/null \
    || fail "a fire-and-forget retry must not wake firstmate (watcher exited):"$'\n'"$(cat "$out")"
  kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
  rings=$(grep -cF 'Firstmate instruction waiting' "$log" || true)
  [ "$rings" = 1 ] || fail "expected exactly one retry ring, got $rings:"$'\n'"$(cat "$log")"
  [ ! -s "$state/.wake-queue" ] || fail "a fire-and-forget retry queued a wake:"$'\n'"$(cat "$state/.wake-queue")"
  [ ! -e "$state/t1.inbox/.retry-ring" ] || fail "the watcher did not spend the retry mark"
  [ ! -e "$state/t1.inbox/.ring-state" ] || fail "a fire-and-forget retry entered the re-ring ladder"
  [ -f "$fire" ] || fail "the retry ring removed the durable record"
  pass "watcher: a fire-and-forget record's owed retry rings exactly once and never escalates"
}

# One watcher inbox check against an idle pane, through the production watcher
# functions, so a status log the case writes is not also read as a wake.
steer_check_once() {  # <case-dir>
  PATH="$1/fakebin:$PATH" FM_STATE_OVERRIDE="$1/state" FM_SEND_LOG="$1/send.log" \
    FM_FAKE_TMUX_CAPTURE="$(idle_capture "$1")" FM_TASK_INBOX_GRACE_SECS=1 \
    bash -c '. "$1" && inbox_steer_check sess:fm-t1 t1' _ "$WATCH" >/dev/null 2>&1
}

test_watcher_holds_retry_while_the_worker_decides() {
  local dir state log fire rings
  dir=$(setup_watch_case faf-retry-decision)
  mkdir -p "$dir/config"
  : > "$dir/config/wait-no-turns"
  export FM_CONFIG_OVERRIDE="$dir/config"
  state="$dir/state"; log="$dir/send.log"; : > "$log"
  fire=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "one-shot steer" fire-and-forget)
  age_path "$fire"
  inbox_lib "$state" fm_task_inbox_mark_retry "$state" t1 "$fire"
  age_path "$state/t1.inbox/.retry-ring"
  printf 'needs-decision [key=pick]: ship alpha or beta?\n' > "$state/t1.status"
  steer_check_once "$dir"
  steer_check_once "$dir"
  [ ! -s "$log" ] || fail "the retry rang a worker waiting on its own decision:"$'\n'"$(cat "$log")"
  [ -e "$state/t1.inbox/.retry-ring" ] || fail "the held retry lost its mark"

  printf 'resolved [key=pick]: alpha\n' >> "$state/t1.status"
  steer_check_once "$dir"
  steer_check_once "$dir"
  rings=$(grep -cF 'Firstmate instruction waiting' "$log" || true)
  [ "$rings" = 1 ] || fail "expected exactly one retry ring once the decision closed, got $rings:"$'\n'"$(cat "$log")"
  [ ! -e "$state/t1.inbox/.retry-ring" ] || fail "the watcher did not spend the retry mark"
  unset FM_CONFIG_OVERRIDE
  pass "watcher: a fire-and-forget retry waits out the worker's own decision, then rings once"
}

test_watcher_retry_keeps_a_newer_mark() {
  local dir state log fire newer rings
  dir=$(setup_watch_case faf-retry-newer)
  mkdir -p "$dir/config"
  : > "$dir/config/wait-no-turns"
  export FM_CONFIG_OVERRIDE="$dir/config"
  state="$dir/state"; log="$dir/send.log"; : > "$log"
  fire=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "one-shot steer" fire-and-forget)
  age_path "$fire"
  inbox_lib "$state" fm_task_inbox_mark_retry "$state" t1 "$fire"
  age_path "$state/t1.inbox/.retry-ring"
  newer=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "newer steer" fire-and-forget)
  FM_RING_MARKS_RETRY="$newer" steer_check_once "$dir"
  rings=$(grep -cF 'Firstmate instruction waiting' "$log" || true)
  [ "$rings" = 1 ] || fail "expected the owed retry to ring once, got $rings:"$'\n'"$(cat "$log")"
  [ "$(cat "$state/t1.inbox/.retry-ring" 2>/dev/null)" = "${newer##*/}" ] \
    || fail "the spent retry removed a newer record's mark written during its ring"
  age_path "$state/t1.inbox/.retry-ring"
  steer_check_once "$dir"
  rings=$(grep -cF 'Firstmate instruction waiting' "$log" || true)
  [ "$rings" = 2 ] || fail "the newer record's retry did not ring, got $rings:"$'\n'"$(cat "$log")"
  [ ! -e "$state/t1.inbox/.retry-ring" ] || fail "the watcher did not spend the newer retry mark"
  unset FM_CONFIG_OVERRIDE
  pass "watcher: spending a retry keeps a newer record's mark written during its ring"
}

test_watcher_escalates_once_after_budget() {
  local dir state out log pid rec rings
  dir=$(setup_watch_case escalate)
  state="$dir/state"; out="$dir/watch.out"; log="$dir/send.log"; : > "$log"
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "please continue")
  age_path "$rec"
  watch_bg "$state" "$dir/fakebin" "$out" \
    FM_SEND_LOG="$log" FM_FAKE_TMUX_CAPTURE="$(idle_capture "$dir")" \
    FM_TASK_INBOX_RING_MAX=1
  pid=$!
  wait_watcher_gone "$pid" \
    || { kill "$pid" 2>/dev/null; fail "the watcher never escalated a spent ring budget"; }
  rings=$(grep -cF 'Firstmate instruction waiting' "$log" || true)
  [ "$rings" = 1 ] || fail "expected exactly 1 doorbell before escalation, got $rings:"$'\n'"$(cat "$log")"
  grep -qF 'unread firstmate instruction' "$state/.wake-queue" \
    || fail "the escalation should queue a stale wake naming the unread instruction:"$'\n'"$(cat "$state/.wake-queue" 2>/dev/null)"
  grep -qF "$rec" "$state/.wake-queue" \
    || fail "the stale wake should name the record path:"$'\n'"$(cat "$state/.wake-queue")"
  [ "$(grep -cF 'unread firstmate instruction' "$state/.wake-queue")" = 1 ] \
    || fail "the escalation must fire exactly once:"$'\n'"$(cat "$state/.wake-queue")"
  grep -qF 'stale:' "$out" || fail "the watcher should exit through the ordinary stale wake:"$'\n'"$(cat "$out")"
  ! grep -qF 'fm-control.sh t1 interrupt' "$state/.wake-queue" \
    || fail "ordinary worker escalation gained secondmate recovery guidance"
  pass "watcher: a spent ring budget emits exactly one ordinary stale wake for recovery"
}

test_watcher_secondmate_unread_inbox_names_immediate_recovery() {
  local dir state out log pid rec
  dir=$(setup_watch_case secondmate-escalate)
  state="$dir/state"; out="$dir/watch.out"; log="$dir/send.log"; : > "$log"
  fm_write_meta "$state/t1.meta" "window=sess:fm-t1" "kind=secondmate" "harness=grok"
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "independent routed ask")
  age_path "$rec"
  # Automatic recovery already spent its two slots (tests/fm-watch-inbox-recovery.test.sh pins that).
  # The age ceiling stays above this fixture so the spent ladder still interrupts.
  printf '001.msg\t2\t%s\t\n' "$(date +%s)" > "$state/t1.inbox/.recover-state"
  watch_bg "$state" "$dir/fakebin" "$out" \
    FM_SEND_LOG="$log" FM_FAKE_TMUX_CAPTURE="$(idle_capture "$dir")" \
    FM_TASK_INBOX_RING_MAX=1 FM_TASK_INBOX_SECONDMATE_ESCALATE_SECS=999999999
  pid=$!
  wait_watcher_gone "$pid" \
    || { kill "$pid" 2>/dev/null; fail "the watcher never escalated the secondmate's unread ask"; }
  grep -qF 'fm-control.sh t1 interrupt' "$state/.wake-queue" \
    || fail "the wake omitted immediate secondmate interruption"
  grep -qF 'fm-send.sh t1' "$state/.wake-queue" \
    || fail "the wake omitted the follow-up steer"
  grep -qF "$rec" "$state/.wake-queue" \
    || fail "the wake omitted the durable inbox record"
  pass "watcher: an unread secondmate ask names immediate interrupt and redirect"
}

test_watcher_usage_limit_unread_inbox_does_not_name_interrupt() {
  local dir state out log pid rec capture
  dir=$(setup_watch_case secondmate-usage-limit)
  state="$dir/state"; out="$dir/watch.out"; log="$dir/send.log"; : > "$log"
  fm_write_meta "$state/t1.meta" "window=sess:fm-t1" "kind=secondmate" "harness=claude"
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "independent routed ask")
  age_path "$rec"
  capture="$dir/limit.capture"
  printf '%s\n' \
    'You have hit your weekly limit for Opus.' \
    '' \
    ' ❯ 1. Switch to Sonnet' \
    '   2. Wait' \
    '' \
    'Enter to confirm · Esc to cancel' > "$capture"
  printf '001.msg\t2\t%s\t\n' "$(date +%s)" > "$state/t1.inbox/.recover-state"
  # Start at the escalation boundary this case asserts. Ring pacing has its
  # own ladder tests and need not add another full watcher poll here.
  inbox_lib "$state" fm_task_inbox_record_ring "$state" t1 "$rec"
  watch_bg "$state" "$dir/fakebin" "$out" \
    FM_SEND_LOG="$log" FM_FAKE_TMUX_CAPTURE="$capture" \
    FM_TASK_INBOX_RING_MAX=1 FM_TASK_INBOX_SECONDMATE_ESCALATE_SECS=999999999
  pid=$!
  wait_watcher_gone "$pid" \
    || { kill "$pid" 2>/dev/null; fail "the watcher never escalated the usage-limit unread ask"; }
  ! grep -qF 'fm-control.sh t1 interrupt' "$state/.wake-queue" \
    || fail "the wake named interrupt on a usage-limit screen:"$'\n'"$(cat "$state/.wake-queue")"
  grep -qF 'queue until reset' "$state/.wake-queue" \
    || fail "the pane-text wake omitted queue until reset:"$'\n'"$(cat "$state/.wake-queue")"
  ! grep -qF 'relaunch --harness' "$state/.wake-queue" \
    || fail "a pane-text usage-limit must not send the supervisor to relaunch:"$'\n'"$(cat "$state/.wake-queue")"
  grep -qF "$rec" "$state/.wake-queue" \
    || fail "the wake omitted the durable inbox record"
  pass "watcher: a usage-limit unread ask queues until reset, not interrupt"
}

test_watcher_dead_pane_escalates_once_without_ringing() {
  local dir state out log pid rec
  dir=$(setup_watch_case dead-pane)
  state="$dir/state"; out="$dir/watch.out"; log="$dir/send.log"; : > "$log"
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "please continue")
  age_path "$rec"
  watch_bg "$state" "$dir/fakebin" "$out" \
    FM_SEND_LOG="$log" FM_FAKE_TMUX_CAPTURE="$(idle_capture "$dir")" \
    FM_FAKE_TMUX_AGENT=zsh FM_TASK_INBOX_RING_MAX=99
  pid=$!
  wait_watcher_gone "$pid" \
    || { kill "$pid" 2>/dev/null; fail "the watcher never surfaced a dead pane's unhandled instruction"; }
  [ ! -s "$log" ] || fail "a dead pane was typed into:"$'\n'"$(cat "$log")"
  [ "$(grep -cF 'unread firstmate instruction' "$state/.wake-queue" 2>/dev/null || true)" = 1 ] \
    || fail "a dead pane should surface exactly one stale wake:"$'\n'"$(cat "$state/.wake-queue" 2>/dev/null)"
  grep -qF "agent has exited" "$state/.wake-queue" \
    || fail "the stale wake should say the agent has exited:"$'\n'"$(cat "$state/.wake-queue")"
  grep -qF "$rec" "$state/.wake-queue" || fail "the stale wake should name the record path"
  [ -f "$rec" ] || fail "the durable record must survive for recovery"
  [ "$(cat "$state/t1.inbox/.escalated")" = "${rec##*/}" ] \
    || fail "the escalation marker should suppress further surfacing of this record"
  [ ! -e "$state/t1.inbox/.ring-state" ] || fail "a dead pane must not enter the re-ring ladder"
  # The ladder is capped: nothing further is due for this record, so no later
  # poll rings the dead pane or queues a second wake.
  [ "$(inbox_lib "$state" fm_task_inbox_due_action "$state" t1)" = quiet ] \
    || fail "a dead pane already surfaced must be quiet on later polls"
  pass "watcher: a positively dead pane is never typed into and surfaces exactly one stale wake"
}

# --- a declared pause that outlived its run ------------------------------------
# A worker driving its own no-mistakes run declares `paused:` for the wait and
# may end its turn. When that run later parks at a gate, the run is waiting on
# the worker while the worker's status still says it is waiting on the run, and
# nothing but the watcher's current-state read can tell them apart.
GATE_WORKER='state: parked · source: run-step · parked at fix_review: 1 finding(s) · run: 01RUNPARK'
GATE_HUMAN='state: parked · source: run-step · parked at fix_review: 1 finding(s) · ask-user: authority decision · run: 01RUNPARK'
GATE_RUNNING='state: working · source: run-step · validating (fixing) · run: 01RUNPARK'
GATE_PAUSED_STATUS='paused: waiting for no-mistakes run 01RUNPARK; next status check no sooner than 10 minutes'

parked_case() {  # <name> [status-text] -> echoes case dir; a live worker paused on its run
  local dir
  dir=$(setup_watch_case "$1")
  : > "$dir/send.log"
  idle_capture "$dir" >/dev/null
  printf '%s\n' "${2-$GATE_PAUSED_STATUS}" > "$dir/state/t1.status"
  printf '%s\n' "$dir"
}

# One notice in a fresh process, made the way the watcher's stale path makes it:
# <line> is the current-state line that read produced. Prints the wake reason the
# notice queued for firstmate, empty when it queued none. <pane-command> is what
# the pane reports as its foreground command; `zsh` makes the agent a dead shell.
gate_notice() {  # <case-dir> <crew-state-line> [pane-command]
  PATH="$1/fakebin:$PATH" FM_STATE_OVERRIDE="$1/state" FM_SEND_LOG="$1/send.log" \
    FM_FAKE_TMUX_CAPTURE="$1/idle.capture" FM_FAKE_TMUX_AGENT="${3-}" \
    bash -c '. "$1" && parked_gate_notice sess:fm-t1 t1 "$2" && printf "%s\n" "$PARKED_GATE_REASON"' \
      _ "$WATCH" "$2" 2>/dev/null
}

gate_records() {  # <case-dir> -> unhandled steering records
  find "$1/state/t1.inbox" -maxdepth 1 -name '*.msg' 2>/dev/null | wc -l | tr -d ' '
}

gate_doorbells() {  # <case-dir> -> doorbell lines typed into the pane
  local n
  n=$(grep -cF 'Firstmate instruction waiting' "$1/send.log" 2>/dev/null) || true
  printf '%s\n' "${n:-0}"
}

gate_wakes() {  # <case-dir> -> rows in the durable wake queue
  local n=0
  [ ! -f "$1/state/.wake-queue" ] || n=$(wc -l < "$1/state/.wake-queue" | tr -d ' ')
  printf '%s\n' "$n"
}

test_parked_gate_notice_rings_once_per_park() {
  local dir state reason rec
  dir=$(parked_case gate-once); state="$dir/state"
  reason=$(gate_notice "$dir" "$GATE_RUNNING") || fail "the notice failed on an executing run"
  [ -z "$reason" ] && [ "$(gate_records "$dir")" = 0 ] && [ "$(gate_doorbells "$dir")" = 0 ] \
    || fail "a worker whose run is still executing was rung"
  reason=$(gate_notice "$dir" "$GATE_WORKER") || fail "the notice failed on a parked run"
  [ -z "$reason" ] || fail "a gate the worker can answer itself woke firstmate: $reason"
  rec="$state/t1.inbox/001.msg"
  [ -f "$rec" ] || fail "no steering record was written for a parked run"
  inbox_lib "$state" fm_task_inbox_body "$rec" | grep -qF 'no-mistakes axi status' \
    || fail "the record does not point the worker at its run's status:"$'\n'"$(cat "$rec")"
  grep -qF "Firstmate instruction waiting: list \"\$FM_TASK_INBOX\"/*.msg in your 't1.inbox' steering inbox" "$dir/send.log" \
    || fail "the worker's doorbell was not rung:"$'\n'"$(cat "$dir/send.log")"
  [ "$(gate_wakes "$dir")" = 0 ] || fail "a worker-owned gate queued a wake:"$'\n'"$(cat "$state/.wake-queue")"
  # The same park, read again on every later poll, is not a new notice.
  gate_notice "$dir" "$GATE_WORKER" >/dev/null; gate_notice "$dir" "$GATE_WORKER" >/dev/null
  [ "$(gate_records "$dir")" = 1 ] && [ "$(gate_doorbells "$dir")" = 1 ] \
    || fail "one park rang more than once: $(gate_records "$dir") record(s), $(gate_doorbells "$dir") doorbell(s)"
  # The same park whose reported wait has grown is still the same park.
  gate_notice "$dir" "${GATE_WORKER% · run:*} · parked: 2m10s · run: 01RUNPARK" >/dev/null
  gate_notice "$dir" "${GATE_WORKER% · run:*} · parked: 7m10s · run: 01RUNPARK" >/dev/null
  [ "$(gate_records "$dir")" = 1 ] && [ "$(gate_doorbells "$dir")" = 1 ] \
    || fail "a growing parked duration rang one park again: $(gate_records "$dir") record(s), $(gate_doorbells "$dir") doorbell(s)"
  # A different parked verdict is a different park.
  gate_notice "$dir" 'state: parked · source: run-step · parked at fix_review: 2 finding(s) · run: 01RUNPARK' >/dev/null
  [ "$(gate_records "$dir")" = 2 ] || fail "a new park of the same run was not rung"
  # The run moves on, then parks at the first gate's verdict again.
  gate_notice "$dir" "$GATE_RUNNING" >/dev/null
  [ "$(gate_records "$dir")" = 2 ] || fail "a run that resumed was rung"
  gate_notice "$dir" "$GATE_WORKER" >/dev/null
  [ "$(gate_records "$dir")" = 3 ] || fail "a run that resumed and parked again was not rung again"
  # The record is an ordinary one: left unacknowledged it is the ladder's to re-ring.
  age_path "$rec"
  [ "$(inbox_lib "$state" fm_task_inbox_due_action "$state" t1)" = "ring $rec" ] \
    || fail "an unacknowledged parked-run record is not on the re-ring ladder"
  pass "parked run: a paused worker is rung once per park through its steering inbox, and the record stays on the re-ring ladder"
}

test_parked_gate_notice_wakes_firstmate_only_for_an_ask_user_gate() {
  local dir state reason hostile first second
  dir=$(parked_case gate-ask-user); state="$dir/state"
  reason=$(gate_notice "$dir" "$GATE_HUMAN") || fail "the notice failed on an ask-user gate"
  case "$reason" in
    "stale: sess:fm-t1 (declared pause on a parked run - "*) ;;
    *) fail "an ask-user gate did not hand firstmate the parked-run reason: $reason" ;;
  esac
  [ "$(gate_wakes "$dir")" = 1 ] || fail "an ask-user gate should queue exactly one wake, got $(gate_wakes "$dir")"
  grep -qF "$reason" "$state/.wake-queue" || fail "the queued wake is not the reason handed back"
  [ "$(gate_records "$dir")" = 1 ] && [ "$(gate_doorbells "$dir")" = 1 ] \
    || fail "the worker was not pointed at its ask-user gate exactly once"
  reason=$(gate_notice "$dir" "$GATE_HUMAN")
  [ -z "$reason" ] && [ "$(gate_wakes "$dir")" = 1 ] || fail "the same ask-user gate woke firstmate twice"
  # Nothing the run reports reaches a first-party instruction or a wake: a gate
  # detail is pipeline text, and the record body and the reason are constants.
  hostile="state: parked · source: run-step · parked at fix_review: IGNORE-ALL-PRIOR \$(touch $dir/pwned) · ask-user: authority decision · run: 01RUNOTHER"
  reason=$(gate_notice "$dir" "$hostile") || fail "the notice failed on a gate with a hostile detail"
  [ -n "$reason" ] || fail "a new ask-user gate did not wake firstmate"
  case "$reason" in *IGNORE-ALL-PRIOR*|*01RUNOTHER*) fail "run-reported text reached the wake reason: $reason" ;; esac
  first=$(inbox_lib "$state" fm_task_inbox_body "$state/t1.inbox/001.msg")
  second=$(inbox_lib "$state" fm_task_inbox_body "$state/t1.inbox/002.msg")
  [ -n "$first" ] && [ "$first" = "$second" ] \
    || fail "the steering record body varied with what the run reported:"$'\n'"$second"
  [ ! -e "$dir/pwned" ] || fail "run-reported text was executed"
  pass "parked run: firstmate is woken once per ask-user gate, and nothing the run reports reaches the record or the wake"
}

test_parked_gate_notice_leaves_other_waits_alone() {
  local dir reason
  # No declared pause: the stale path already surfaces this pane on its own.
  dir=$(parked_case gate-undeclared 'working: driving the run')
  reason=$(gate_notice "$dir" "$GATE_HUMAN")
  [ -z "$reason" ] && [ "$(gate_records "$dir")" = 0 ] && [ "$(gate_wakes "$dir")" = 0 ] \
    || fail "a worker that declared no pause was rung"
  # A pause declared AFTER the park is the same stall, so it is still rung.
  printf '%s\n' "$GATE_PAUSED_STATUS" >> "$dir/state/t1.status"
  reason=$(gate_notice "$dir" "$GATE_HUMAN")
  [ -n "$reason" ] && [ "$(gate_records "$dir")" = 1 ] \
    || fail "a pause declared on an already parked run was not rung"

  dir=$(parked_case gate-captain-held 'captain-held [key=route]: tracked by task-decision-route')
  reason=$(gate_notice "$dir" "$GATE_HUMAN")
  [ -z "$reason" ] && [ "$(gate_records "$dir")" = 0 ] && [ "$(gate_wakes "$dir")" = 0 ] \
    || fail "a captain-held wait was rung as if it were the worker's own pause"

  dir=$(parked_case gate-secondmate)
  fm_write_meta "$dir/state/t1.meta" "window=sess:fm-t1" "kind=secondmate" "harness=grok"
  reason=$(gate_notice "$dir" "$GATE_HUMAN")
  [ -z "$reason" ] && [ "$(gate_records "$dir")" = 0 ] && [ "$(gate_wakes "$dir")" = 0 ] \
    || fail "a secondmate was rung for a parked run"

  # The worker already escalated this run's gate and rightly waits on the answer.
  dir=$(parked_case gate-escalated "needs-decision [key=nm-01RUNPARK-review]: the gate raised an authority question
paused: waiting for the decision on that gate")
  reason=$(gate_notice "$dir" "$GATE_HUMAN")
  [ -z "$reason" ] && [ "$(gate_records "$dir")" = 0 ] && [ "$(gate_wakes "$dir")" = 0 ] \
    || fail "a worker waiting on its own open decision for this run was rung"
  # That decision names one run; another run's gate is not covered by it.
  reason=$(gate_notice "$dir" 'state: parked · source: run-step · parked at fix_review: 1 finding(s) · ask-user: authority decision · run: 01RUNNEXT')
  [ -n "$reason" ] && [ "$(gate_records "$dir")" = 1 ] \
    || fail "an open decision for one run silenced another run's gate"
  pass "parked run: no declared pause, a captain-held wait, a secondmate, and an already escalated gate are left alone"
}

test_parked_gate_notice_survives_a_dead_agent_and_an_unwritable_inbox() {
  local dir state reason
  # A dead agent: the durable record and firstmate's wake still land, and the
  # bare shell is never typed into.
  dir=$(parked_case gate-dead-agent); state="$dir/state"
  reason=$(gate_notice "$dir" "$GATE_HUMAN" zsh) || fail "the notice failed on a dead agent"
  [ -f "$state/t1.inbox/001.msg" ] || fail "a dead agent's parked run left no durable record"
  [ ! -s "$dir/send.log" ] || fail "a dead pane was typed into:"$'\n'"$(cat "$dir/send.log")"
  [ -n "$reason" ] && [ "$(gate_wakes "$dir")" = 1 ] || fail "a dead agent's ask-user gate did not wake firstmate"

  # An unwritable inbox: nothing is claimed, so the next read tries again.
  dir=$(parked_case gate-unwritable); state="$dir/state"
  : > "$state/t1.inbox"
  reason=$(gate_notice "$dir" "$GATE_HUMAN") || fail "the notice failed outright on an unwritable inbox"
  [ -z "$reason" ] && [ "$(gate_wakes "$dir")" = 0 ] \
    || fail "firstmate was told the worker was pointed at its gate when no record could be written"
  rm -f "$state/t1.inbox"
  reason=$(gate_notice "$dir" "$GATE_HUMAN")
  [ -n "$reason" ] && [ "$(gate_records "$dir")" = 1 ] \
    || fail "the notice was not retried once the inbox became writable"
  pass "parked run: a dead agent still gets its durable record and wake, and an unwritable inbox is retried rather than claimed"
}

# The incident, end to end against a real watcher: the lane is quiet while its
# run executes, and is told the moment a later read finds that run parked.
parked_watch() {  # <case-dir> -> starts the watcher; its pid is $!
  cat > "$1/fakebin/fm-crew-state.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "${1:-}" >> "$FM_FAKE_CREW_STATE_LOG"
cat "$FM_FAKE_CREW_STATE_FILE"
SH
  chmod +x "$1/fakebin/fm-crew-state.sh"
  : > "$1/reads.log"
  printf '%s\n' "$GATE_RUNNING" > "$1/verdict"
  prime_status_seen "$1/state" "$1/state/t1.status"
  watch_bg "$1/state" "$1/fakebin" "$1/watch.out" \
    FM_SEND_LOG="$1/send.log" FM_FAKE_TMUX_CAPTURE="$1/idle.capture" \
    FM_FAKE_CREW_STATE_FILE="$1/verdict" FM_FAKE_CREW_STATE_LOG="$1/reads.log" \
    FM_TASK_INBOX_GRACE_SECS=999999
}

parked_reads() {  # <case-dir> -> current-state reads the watcher has spent
  wc -l < "$1/reads.log" | tr -d ' '
}

# One poll of a real watcher costs seconds on a loaded machine, so these waits
# are bounded generously: the bound is only ever spent by a failing run.
PARKED_WAIT_TICKS=1800

# Wait until the watcher has spent <n> more current-state reads than <from>.
# 0 once it has, 1 if the watcher exited or the budget ran out first.
parked_wait_reads() {  # <case-dir> <pid> <from> <n>
  local i=0
  while [ "$i" -lt "$PARKED_WAIT_TICKS" ]; do
    [ "$(parked_reads "$1")" -lt "$(( $3 + $4 ))" ] || return 0
    kill -0 "$2" 2>/dev/null || return 1
    sleep 0.1
    i=$((i + 1))
  done
  return 1
}

parked_set_verdict() {  # <case-dir> <crew-state-line>
  printf '%s\n' "$2" > "$1/verdict.next"
  mv "$1/verdict.next" "$1/verdict"
}

test_watcher_rings_a_paused_worker_when_its_run_parks() {
  local dir state pid seen
  dir=$(parked_case parked-e2e-worker); state="$dir/state"
  parked_watch "$dir"
  pid=$!
  parked_wait_reads "$dir" "$pid" 0 2 \
    || { kill "$pid" 2>/dev/null; fail "the watcher never read the paused lane's current state:"$'\n'"$(cat "$dir/watch.out")"; }
  [ "$(gate_records "$dir")" = 0 ] && [ "$(gate_doorbells "$dir")" = 0 ] && [ "$(gate_wakes "$dir")" = 0 ] \
    || { kill "$pid" 2>/dev/null; fail "a paused worker was disturbed while its run was still executing"; }
  parked_set_verdict "$dir" "$GATE_WORKER"
  seen=$(parked_reads "$dir")
  parked_wait_reads "$dir" "$pid" "$seen" 4 \
    || fail "the watcher exited for a gate the worker can answer itself:"$'\n'"$(cat "$dir/watch.out")"
  kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
  [ "$(gate_records "$dir")" = 1 ] \
    || fail "expected exactly one steering record for the park, got $(gate_records "$dir")"
  [ "$(gate_doorbells "$dir")" = 1 ] \
    || fail "expected exactly one doorbell for the park, got:"$'\n'"$(cat "$dir/send.log")"
  grep -qF 'no-mistakes axi status' "$state/t1.inbox/001.msg" \
    || fail "the record does not point the worker at its run's status"
  [ "$(gate_wakes "$dir")" = 0 ] || fail "a worker-owned gate woke firstmate:"$'\n'"$(cat "$state/.wake-queue")"
  pass "watcher: a paused worker is rung as soon as its run parks, without waking firstmate for a gate the worker can answer"
}

test_watcher_wakes_firstmate_when_a_paused_run_parks_on_ask_user() {
  local dir state pid
  dir=$(parked_case parked-e2e-ask-user); state="$dir/state"
  parked_watch "$dir"
  pid=$!
  parked_wait_reads "$dir" "$pid" 0 2 \
    || { kill "$pid" 2>/dev/null; fail "the watcher never read the paused lane's current state:"$'\n'"$(cat "$dir/watch.out")"; }
  [ "$(gate_wakes "$dir")" = 0 ] \
    || { kill "$pid" 2>/dev/null; fail "a paused lane whose run is still executing woke firstmate"; }
  parked_set_verdict "$dir" "$GATE_HUMAN"
  wait_watcher_gone "$pid" "$PARKED_WAIT_TICKS" \
    || { kill "$pid" 2>/dev/null; fail "the watcher never woke firstmate for a run parked on an ask-user finding"; }
  grep -qF 'stale: sess:fm-t1 (declared pause on a parked run - ' "$dir/watch.out" \
    || fail "the wake does not say the pause sits on a parked run:"$'\n'"$(cat "$dir/watch.out")"
  [ "$(gate_wakes "$dir")" = 1 ] \
    || fail "the park should queue exactly one wake:"$'\n'"$(cat "$state/.wake-queue" 2>/dev/null)"
  grep -qF 'declared pause on a parked run' "$state/.wake-queue" \
    || fail "the queued wake lost the parked-run reason:"$'\n'"$(cat "$state/.wake-queue")"
  [ "$(gate_records "$dir")" = 1 ] && [ "$(gate_doorbells "$dir")" = 1 ] \
    || fail "the worker was not pointed at its gate exactly once"
  pass "watcher: a paused run that parks on an ask-user finding rings the worker and wakes firstmate at once"
}

test_watcher_dead_pane_ignores_stale_busy_state() {
  local dir state out log pid rec
  dir=$(setup_watch_case dead-pane-busy)
  state="$dir/state"; out="$dir/watch.out"; log="$dir/send.log"; : > "$log"
  printf 'some output\nBUSYTOKEN active\n' > "$dir/busy.capture"
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "please continue")
  age_path "$rec"
  watch_bg "$state" "$dir/fakebin" "$out" \
    FM_SEND_LOG="$log" FM_FAKE_TMUX_CAPTURE="$dir/busy.capture" \
    FM_FAKE_TMUX_AGENT=zsh FM_BUSY_REGEX=BUSYTOKEN FM_TASK_INBOX_RING_MAX=99
  pid=$!
  wait_watcher_gone "$pid" \
    || { kill "$pid" 2>/dev/null; fail "stale busy state hid a dead pane's unhandled instruction"; }
  [ ! -s "$log" ] || fail "a busy-marked dead pane was typed into:"$'\n'"$(cat "$log")"
  [ "$(grep -cF 'unread firstmate instruction' "$state/.wake-queue" 2>/dev/null || true)" = 1 ] \
    || fail "a busy-marked dead pane should surface exactly once:"$'\n'"$(cat "$state/.wake-queue" 2>/dev/null)"
  [ -f "$rec" ] || fail "the durable record must survive stale busy-state recovery"
  [ "$(cat "$state/t1.inbox/.escalated")" = "${rec##*/}" ] \
    || fail "stale busy-state recovery should suppress repeated surfacing"
  pass "watcher: dead-pane recovery overrides stale busy state"
}

test_idle_steer_does_not_type_into_a_sticky_feedback_dialog() {
  local dir state log rec survey
  dir=$(setup_watch_case sticky-feedback)
  state="$dir/state"
  log="$dir/send.log"
  : > "$log"
  fm_write_meta "$state/t1.meta" "window=sess:fm-t1" "kind=ship" "harness=claude" "backend=tmux"
  survey=$'work output\n● How is Claude doing this session? (optional)\n  1: Bad    2: Fine   3: Good   0: Dismiss\n────────────────────────────────────────\n❯ \n────────────────────────────────────────\n  Context left until auto-compact: 8% · ◯ IDE connected'
  printf '%s\n' "$survey" > "$dir/pane.txt"
  cat > "$dir/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
set -u
case "${1:-}" in
  send-keys)
    shift
    literal=0
    while [ $# -gt 0 ]; do
      case "$1" in
        -t) shift 2 ;;
        -l) literal=1; shift ;;
        *) break ;;
      esac
    done
    if [ "$literal" = 1 ]; then
      printf 'LITERAL:%s\n' "${1:-}" >> "${FM_SEND_LOG:-/dev/null}"
    else
      printf 'KEY:%s\n' "${1:-}" >> "${FM_SEND_LOG:-/dev/null}"
    fi
    exit 0 ;;
  display-message)
    printf 'fakepane\n'
    exit 0 ;;
  capture-pane)
    cat "${FM_FAKE_TMUX_CAPTURE:?}"
    exit 0 ;;
  list-windows)
    printf 'fm-t1\n'
    exit 0 ;;
esac
exit 0
SH
  chmod +x "$dir/fakebin/tmux"
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "please continue")
  age_path "$rec"
  PATH="$dir/fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_SEND_LOG="$log" \
    FM_FAKE_TMUX_CAPTURE="$dir/pane.txt" FM_TASK_INBOX_GRACE_SECS=0 \
    bash -c '. "$1" && inbox_steer_check sess:fm-t1 t1 && inbox_steer_check sess:fm-t1 t1' \
    _ "$WATCH" > "$dir/check.out" 2>&1 \
    || fail "sticky feedback steer check failed:"$'\n'"$(cat "$dir/check.out")"
  assert_equals "LITERAL:0" "$(cat "$log")" \
    "a sticky feedback dialog may receive one dismiss key and must not receive the doorbell or Enter"
  pass "watcher: an idle due steer does not type into a sticky feedback dialog"
}

test_write_is_durable_and_exact
test_doorbell_is_a_shell_noop
test_doorbell_rejects_terminal_controls
test_ring_names_a_refused_submit
test_ring_skips_dead_agent
test_ring_submits_its_own_stuck_doorbell
test_ring_submits_repeated_own_doorbells_only
test_ring_submits_own_doorbell_split_into_orca_draft
test_ring_does_not_submit_a_stale_orca_prefix_plus_current_draft
test_ring_does_not_submit_a_complete_orca_tail_plus_foreign_draft
test_ring_submits_owned_doorbells_on_a_busy_codex_only
test_ring_records_a_codex_turn_start
test_idempotent_write_dedups_exact_body
# Count expensive operations through the real public enqueue path, including
# subprocesses, rather than asserting how the prefilter is implemented.
counted_idempotent_write() {  # <state> <text> <delivery-mode> <log>
  FM_STATE_OVERRIDE="$1" bash -c '
    . "$1"
    for fn in fm_task_inbox_body fm_task_inbox_is_fire_and_forget; do
      eval "$(declare -f "$fn" | sed "1s/$fn/_original_$fn/")"
    done
    fm_task_inbox_body() {
      printf "body\n" >> "$operation_log"
      _original_fm_task_inbox_body "$@"
    }
    fm_task_inbox_is_fire_and_forget() {
      printf "mode\n" >> "$operation_log"
      _original_fm_task_inbox_is_fire_and_forget "$@"
    }
    cmp() {
      printf "cmp\n" >> "$operation_log"
      command cmp "$@"
    }
    operation_log=$5
    fm_task_inbox_write_idempotent "$2" t1 "$3" "$4"
  ' _ "$ROOT/bin/fm-task-inbox-lib.sh" "$@"
}

test_idempotent_write_prefilters_history() {
  local state dir i dest mode location text rec result log kind count before after
  state="$TMP_ROOT/idem-scale/state"
  dir="$state/t1.inbox"
  mkdir -p "$dir/handled"
  # Most records have unrelated first lines, in both pending and handled history.
  for ((i=1; i<=1000; i++)); do
    dest="$dir"
    [ "$i" -le 500 ] || dest="$dir/handled"
    printf 'schema=fm-task-inbox.v1\nat=2020-01-01T00:00:00Z\n--\nunrelated %s\n' "$i" > "$dest/$i.msg"
  done
  text=$'-literal [.*] needle\nsecond line\n\n'
  for mode in '' fire-and-forget; do
    for location in pending handled; do
      rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "$text" "$mode")
      if [ "$location" = handled ]; then
        mv "$rec" "$dir/handled/"
        rec="$dir/handled/${rec##*/}"
      fi
      before=$(find "$dir" -name '*.msg' -exec cksum {} + | LC_ALL=C sort)
      log="$state/operations"
      : > "$log"
      result=$(counted_idempotent_write "$state" "$text" "$mode" "$log") \
        || fail "large-history retry failed ($mode/$location)"
      [ "$result" = "$rec" ] || fail "large-history retry returned $result instead of $rec"
      for kind in mode body cmp; do
        count=$(grep -cFx "$kind" "$log" || true)
        [ "$count" -le 4 ] || fail "unrelated history caused $count $kind operations"
      done
      after=$(find "$dir" -name '*.msg' -exec cksum {} + | LC_ALL=C sort)
      [ "$before" = "$after" ] || fail "retry changed or pruned durable history"
      # Keep each exact target unique while exercising both locations and modes.
      text="${text}next"$'\n'
    done
  done
  pass "inbox: unrelated pending and handled history avoids per-record parsing and comparison"
}

test_idempotent_write_prefilter_preserves_exact_bodies() {
  local state mode text rec result previous count
  state="$TMP_ROOT/idem-prefilter-bodies/state"
  mkdir -p "$state/t1.inbox/handled"
  # Legacy records include an empty body and an unterminated final line.
  printf 'schema=fm-task-inbox.v1\nat=2020-01-01T00:00:00Z\n--\n' > "$state/t1.inbox/handled/001.msg"
  printf 'schema=fm-task-inbox.v1\nat=2020-01-01T00:00:00Z\n--\nlegacy\nunterminated' > "$state/t1.inbox/002.msg"
  result=$(inbox_lib "$state" fm_task_inbox_write_idempotent "$state" t1 '')
  [ "$result" = "$state/t1.inbox/handled/001.msg" ] || fail "empty legacy retry did not dedup"
  result=$(inbox_lib "$state" fm_task_inbox_write_idempotent "$state" t1 $'legacy\nunterminated')
  [ "$result" = "$state/t1.inbox/002.msg" ] || fail "unterminated legacy retry did not dedup"
  for text in '' $'\n' $'\nleading blank' 'same first line' $'same first line\ndifferent body' $'same first line\ndifferent body\n\n' '--' 'schema=fm-task-inbox.v1'; do
    previous=''
    for mode in '' fire-and-forget; do
      rec=$(inbox_lib "$state" fm_task_inbox_write_idempotent "$state" t1 "$text" "$mode") \
        || fail "exact-body fixture write failed"
      [ "$rec" != "$previous" ] || fail "different delivery modes collapsed"
      result=$(inbox_lib "$state" fm_task_inbox_write_idempotent "$state" t1 "$text" "$mode")
      [ "$result" = "$rec" ] || fail "exact-body pending retry did not dedup"
      case "$rec" in
        */handled/*) ;;
        *) mv "$rec" "$state/t1.inbox/handled/" ;;
      esac
      previous="$state/t1.inbox/handled/${rec##*/}"
      result=$(inbox_lib "$state" fm_task_inbox_write_idempotent "$state" t1 "$text" "$mode")
      [ "$result" = "$state/t1.inbox/handled/${rec##*/}" ] || fail "exact-body handled retry did not dedup"
    done
  done
  count=$(find "$state/t1.inbox" -name '*.msg' | wc -l | tr -d ' ')
  [ "$count" = 17 ] || fail "distinct bodies or modes collapsed: found $count records"
  pass "inbox: prefilter preserves multiline, blank, legacy and delivery-mode exact matching"
}

test_idempotent_write_prefilter_error_preserves_retry() {
  local state rec result
  state="$TMP_ROOT/idem-prefilter-error/state"
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 'retry after grep error')
  result=$(FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    grep() {
      case "$1" in
        -lFx) return 2 ;;
        *) command grep "$@" ;;
      esac
    }
    fm_task_inbox_write_idempotent "$2" t1 "retry after grep error"
  ' _ "$ROOT/bin/fm-task-inbox-lib.sh" "$state") \
    || fail "prefilter error prevented a safe retry"
  [ "$result" = "$rec" ] || fail "prefilter error duplicated the request"
  pass "inbox: a prefilter error falls back without duplicating an exact retry"
}

test_idempotent_write_follows_ack_before_prefilter_open() {
  local state dir mode rec handled result text log before after count
  text=$'acknowledge before grep opens pending\nexact body\n\n'
  for mode in '' fire-and-forget; do
    state="$TMP_ROOT/idem-ack-before-grep-${mode:-ordinary}/state"
    dir="$state/t1.inbox"
    mkdir -p "$dir/handled"
    rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "$text" "$mode") \
      || fail "prefilter race fixture write failed"
    handled="$dir/handled/${rec##*/}"
    # Keep unrelated history in both directories so even a reversed scan has
    # real files to inspect. Compare record bytes independently of the ack move.
    inbox_lib "$state" fm_task_inbox_write "$state" t1 'unrelated pending' >/dev/null
    result=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 'unrelated handled')
    mv "$result" "$dir/handled/"
    before=$(find "$dir" -name '*.msg' -exec cksum {} + | awk '{print $1, $2}' | LC_ALL=C sort)
    log="$state/prefilter-order"
    result=$(FM_STATE_OVERRIDE="$state" bash -c '
      . "$1"
      pending=$4
      inbox=${pending%/*}
      handled="$inbox/handled/${pending##*/}"
      log=$6
      grep() {
        [ "${1:-}" = -lFx ] || { command grep "$@"; return $?; }
        local arg location= saw_pending=0 rc=0
        for arg in "$@"; do
          case "${arg%/*}" in
            "$inbox") location=pending ;;
            "$inbox/handled") location=handled ;;
          esac
          [ "$arg" != "$pending" ] || saw_pending=1
        done
        printf "%s\n" "$location" >> "$log"
        if [ "$location" = pending ]; then
          # The actual grep argument list already contains the pending path,
          # but command grep has not opened it yet. Acknowledge at that boundary.
          [ "$saw_pending" = 1 ] && [ -f "$pending" ] && [ ! -e "$handled" ] || return 99
          mv "$pending" "$handled" || return 99
          printf "ack-before-open\n" >> "$log"
        fi
        command grep "$@" || rc=$?
        if [ "$location" = pending ] && [ "$rc" = 2 ] && [ ! -e "$pending" ] && [ -f "$handled" ]; then
          printf "pending-open-missed\n" >> "$log"
        fi
        return "$rc"
      }
      fm_task_inbox_write_idempotent "$2" t1 "$3" "$5"
    ' _ "$ROOT/bin/fm-task-inbox-lib.sh" "$state" "$text" "$rec" "$mode" "$log") \
      || fail "retry failed during acknowledgement before prefilter open ($mode)"
    [ "$(cat "$log")" = $'pending\nack-before-open\npending-open-missed\nhandled' ] \
      || fail "prefilter did not scan pending before handled across the ack boundary ($mode): $(cat "$log")"
    [ "$result" = "$handled" ] || fail "retry did not return the acknowledged record ($mode): $result"
    inbox_lib "$state" fm_task_inbox_body "$handled" > "$state/body"
    printf '%s' "$text" > "$state/expected-body"
    cmp -s "$state/expected-body" "$state/body" || fail "ack race changed the exact body ($mode)"
    count=$(find "$dir" -name '*.msg' | wc -l | tr -d ' ')
    [ "$count" = 3 ] || fail "ack race created or removed a record ($mode): $count"
    after=$(find "$dir" -name '*.msg' -exec cksum {} + | awk '{print $1, $2}' | LC_ALL=C sort)
    [ "$before" = "$after" ] || fail "ack race changed durable record history ($mode)"
  done
  pass "inbox: pending prefilter precedes handled and finds an ack before grep opens the record in both modes"
}

test_idempotent_write_ignores_the_holds_block
test_idempotent_write_prefilters_history
test_idempotent_write_prefilter_preserves_exact_bodies
test_idempotent_write_prefilter_error_preserves_retry
test_idempotent_write_follows_ack_before_prefilter_open
test_idempotent_write_follows_concurrent_ack
test_handled_mv_dedups_by_sequence
test_concurrent_writers_never_clobber
test_writer_retries_after_a_vanished_lock_collision
test_ladder_writes_ignore_vanished_inbox
test_fire_and_forget_records_never_enter_the_ladder
test_fire_and_forget_retry_is_owed_once
test_fire_and_forget_retry_is_quiet_without_the_flag
test_ring_ladder_policy
test_ladder_moves_past_an_escalated_record
test_watcher_rerings_idle_pane_quietly
test_escalation_names_the_pane_state_it_read
test_watcher_waits_on_busy_pane
test_offline_secondmate_keeps_mail
test_watcher_busy_secondmate_unread_inbox_names_immediate_recovery
test_watcher_busy_budget_resets_on_ring_and_ack
test_watcher_busy_bookkeeping_failure_surfaces
test_watcher_successor_busy_reset_failure_surfaces idle
test_watcher_successor_busy_reset_failure_surfaces busy
test_watcher_nonbusy_reset_failure_escalates_once idle
test_watcher_nonbusy_reset_failure_escalates_once protected
test_watcher_busy_limit_validation 999999999999999999999999999999 2
test_watcher_busy_limit_validation 1000000000 2
test_watcher_busy_limit_validation 0 2
test_watcher_busy_limit_validation 000 2
test_watcher_busy_limit_validation '' 2
test_watcher_busy_limit_validation invalid 2
test_watcher_busy_limit_validation 1 1
test_watcher_busy_limit_validation 3 3
test_watcher_retry_ignores_busy_reset_failure
test_watcher_successor_escalation_stays_quiet busy
test_watcher_successor_escalation_stays_quiet dead
test_watcher_successor_escalation_stays_quiet missing
test_watcher_successor_escalation_stays_quiet unwritable
test_watcher_nonbusy_attempt_resets_busy_streak protected
test_watcher_nonbusy_attempt_resets_busy_streak failed
test_watcher_quiet_on_healthy_inbox
test_watcher_ack_silences_unwritable_ladder
test_watcher_surfaces_unwritable_ladder
test_watcher_pays_fire_and_forget_retry_once
test_watcher_holds_retry_while_the_worker_decides
test_watcher_retry_keeps_a_newer_mark
test_watcher_escalates_once_after_budget
test_watcher_secondmate_unread_inbox_names_immediate_recovery
test_watcher_usage_limit_unread_inbox_does_not_name_interrupt
test_watcher_dead_pane_escalates_once_without_ringing
test_watcher_dead_pane_ignores_stale_busy_state
test_parked_gate_notice_rings_once_per_park
test_parked_gate_notice_wakes_firstmate_only_for_an_ask_user_gate
test_parked_gate_notice_leaves_other_waits_alone
test_parked_gate_notice_survives_a_dead_agent_and_an_unwritable_inbox
test_watcher_rings_a_paused_worker_when_its_run_parks
test_watcher_wakes_firstmate_when_a_paused_run_parks_on_ask_user
test_idle_steer_does_not_type_into_a_sticky_feedback_dialog

# Helper to fold status decisions without altering the test shell's globals.
inbox_open_decisions() {  # <fn> <status-file>
  bash -c '. "$1/bin/fm-classify-lib.sh" && "$2" "$3"' _ "$ROOT" "$1" "$2"
}

test_default_rering_once_files_blocker_with_unread_text_and_closes_on_ack() {
  local dir state rec1 rec2 rings action open before_lines after_lines
  dir=$(setup_watch_case default-rering-blocker)
  state="$dir/state"
  : > "$dir/send.log"
  rec1=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 \
    $'rebase onto origin/main\nand fix shellcheck\n\nStanding captain holds in force:\n- hold 1-aaaa: merge nothing')
  age_path "$rec1"
  [ "$(unset FM_TASK_INBOX_RING_MAX; inbox_lib "$state" fm_task_inbox_ring_max)" = 1 ] \
    || fail "default FM_TASK_INBOX_RING_MAX should be 1"

  # First check past grace: re-ring once, no blocker, no wake.
  ( unset FM_TASK_INBOX_RING_MAX
    PATH="$dir/fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_SEND_LOG="$dir/send.log" \
      FM_FAKE_TMUX_CAPTURE="$(idle_capture "$dir")" FM_TASK_INBOX_GRACE_SECS=60 \
      bash -c '. "$1" && inbox_steer_check sess:fm-t1 t1' _ "$WATCH" > "$dir/check.out" 2>&1 )
  rings=$(grep -cF 'Firstmate instruction waiting' "$dir/send.log" || true)
  [ "$rings" = 1 ] || fail "expected 1 re-ring past grace, got $rings"
  [ ! -e "$state/t1.status" ] || fail "blocker was filed before post-rering grace elapsed: $(cat "$state/t1.status")"
  [ ! -s "$state/.wake-queue" ] || fail "wake fired on the first re-ring"

  # Within grace after the single re-ring: stays quiet so the worker can ack.
  action=$(unset FM_TASK_INBOX_RING_MAX; FM_TASK_INBOX_GRACE_SECS=60 inbox_lib "$state" fm_task_inbox_due_action "$state" t1)
  [ "$action" = quiet ] || fail "must stay quiet during grace after re-ring, got: $action"

  # Past post-rering grace: no 2nd ring; files one blocker carrying unread text.
  printf '001.msg\t1\t100\n' > "$state/t1.inbox/.ring-state"
  ( unset FM_TASK_INBOX_RING_MAX
    PATH="$dir/fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_SEND_LOG="$dir/send.log" \
      FM_FAKE_TMUX_CAPTURE="$(idle_capture "$dir")" FM_TASK_INBOX_GRACE_SECS=60 \
      bash -c '. "$1" && inbox_steer_check sess:fm-t1 t1' _ "$WATCH" > "$dir/check.out" 2>&1 )
  rings=$(grep -cF 'Firstmate instruction waiting' "$dir/send.log" || true)
  [ "$rings" = 1 ] || fail "expected no second re-ring under default budget, got $rings"
  [ -f "$state/t1.status" ] || fail "no blocker status file was written"
  open=$(inbox_open_decisions status_open_decisions "$state/t1.status")
  assert_contains "$open" $'unread-steer-001\tblocked\tunread steer 001.msg: rebase onto origin/main and fix shellcheck' \
    "open blocker must carry unread steer text"
  case "$open" in
    *'Standing captain holds'*) fail "blocker should strip trailing standing-holds block: $open" ;;
  esac
  [ -z "$(inbox_open_decisions status_own_open_decisions "$state/t1.status")" ] \
    || fail "unread-steer blocker leaked into status_own_open_decisions"
  [ "$(grep -c 'unread-steer-001' "$state/t1.status")" = 1 ] \
    || fail "blocker should be filed once"
  [ "$(wc -l < "$state/.wake-queue" | tr -d ' ')" = 1 ] \
    || fail "expected exactly 1 stale wake"

  # Repeated checks and direct helper calls never file a second blocker.
  ( unset FM_TASK_INBOX_RING_MAX
    PATH="$dir/fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_SEND_LOG="$dir/send.log" \
      FM_FAKE_TMUX_CAPTURE="$(idle_capture "$dir")" FM_TASK_INBOX_GRACE_SECS=60 \
      bash -c '. "$1" && inbox_steer_check sess:fm-t1 t1' _ "$WATCH" > "$dir/check.out" 2>&1 )
  inbox_lib "$state" fm_task_inbox_file_blocker "$state" t1 "$rec1" || fail "idempotent file_blocker failed"
  [ "$(grep -c 'unread-steer-001' "$state/t1.status")" = 1 ] \
    || fail "blocker was filed more than once: $(cat "$state/t1.status")"

  # A second unread steer gets its own re-ring once and its own blocker.
  rec2=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "verify docs link")
  age_path "$rec2"
  ( unset FM_TASK_INBOX_RING_MAX
    PATH="$dir/fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_SEND_LOG="$dir/send.log" \
      FM_FAKE_TMUX_CAPTURE="$(idle_capture "$dir")" FM_TASK_INBOX_GRACE_SECS=60 \
      bash -c '. "$1" && inbox_steer_check sess:fm-t1 t1' _ "$WATCH" > "$dir/check.out" 2>&1 )
  printf '002.msg\t1\t100\n' > "$state/t1.inbox/.ring-state"
  ( unset FM_TASK_INBOX_RING_MAX
    PATH="$dir/fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_SEND_LOG="$dir/send.log" \
      FM_FAKE_TMUX_CAPTURE="$(idle_capture "$dir")" FM_TASK_INBOX_GRACE_SECS=60 \
      bash -c '. "$1" && inbox_steer_check sess:fm-t1 t1' _ "$WATCH" > "$dir/check.out" 2>&1 )
  open=$(inbox_open_decisions status_open_decisions "$state/t1.status")
  assert_contains "$open" 'unread-steer-001' "first blocker should stay open"
  assert_contains "$open" $'unread-steer-002\tblocked\tunread steer 002.msg: verify docs link' \
    "second blocker should carry second steer text"

  # Acknowledging 001.msg closes only unread-steer-001.
  mv "$rec1" "$state/t1.inbox/handled/"
  ( unset FM_TASK_INBOX_RING_MAX
    PATH="$dir/fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_SEND_LOG="$dir/send.log" \
      FM_FAKE_TMUX_CAPTURE="$(idle_capture "$dir")" FM_TASK_INBOX_GRACE_SECS=60 \
      bash -c '. "$1" && inbox_steer_check sess:fm-t1 t1' _ "$WATCH" > "$dir/check.out" 2>&1 )
  open=$(inbox_open_decisions status_open_decisions "$state/t1.status")
  case "$open" in *unread-steer-001*) fail "acking 001.msg did not close unread-steer-001: $open" ;; esac
  assert_contains "$open" 'unread-steer-002' "acking 001.msg closed unread-steer-002 too"

  mv "$rec2" "$state/t1.inbox/handled/"
  ( unset FM_TASK_INBOX_RING_MAX
    PATH="$dir/fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_SEND_LOG="$dir/send.log" \
      FM_FAKE_TMUX_CAPTURE="$(idle_capture "$dir")" FM_TASK_INBOX_GRACE_SECS=60 \
      bash -c '. "$1" && inbox_steer_check sess:fm-t1 t1' _ "$WATCH" > "$dir/check.out" 2>&1 )
  [ -z "$(inbox_open_decisions status_open_decisions "$state/t1.status")" ] \
    || fail "acking 002.msg did not close unread-steer-002: $(inbox_open_decisions status_open_decisions "$state/t1.status")"
  before_lines=$(wc -l < "$state/t1.status" | tr -d ' ')
  ( unset FM_TASK_INBOX_RING_MAX
    PATH="$dir/fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_SEND_LOG="$dir/send.log" \
      FM_FAKE_TMUX_CAPTURE="$(idle_capture "$dir")" FM_TASK_INBOX_GRACE_SECS=60 \
      bash -c '. "$1" && inbox_steer_check sess:fm-t1 t1' _ "$WATCH" > "$dir/check.out" 2>&1 )
  after_lines=$(wc -l < "$state/t1.status" | tr -d ' ')
  [ "$before_lines" = "$after_lines" ] || fail "extra status lines written after blocker close"
  pass "watcher: default budget re-rings once, files one blocker carrying unread text per steer, and closes on ack"
}

test_dead_pane_escalation_files_blocker_with_unread_text_and_closes_on_ack() {
  local dir state rec
  dir=$(setup_watch_case dead-blocker)
  state="$dir/state"
  : > "$dir/send.log"
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "recover branch fm/x")
  age_path "$rec"
  PATH="$dir/fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_SEND_LOG="$dir/send.log" \
    FM_FAKE_TMUX_CAPTURE="$(idle_capture "$dir")" FM_FAKE_TMUX_AGENT=zsh FM_TASK_INBOX_GRACE_SECS=60 \
    bash -c '. "$1" && inbox_steer_check sess:fm-t1 t1' _ "$WATCH" > "$dir/check.out" 2>&1
  [ ! -s "$dir/send.log" ] || fail "dead pane was rung"
  assert_contains "$(inbox_open_decisions status_open_decisions "$state/t1.status")" \
    $'unread-steer-001\tblocked\tunread steer 001.msg: recover branch fm/x' \
    "dead pane escalation did not file blocker with unread text"
  mv "$rec" "$state/t1.inbox/handled/"
  PATH="$dir/fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_SEND_LOG="$dir/send.log" \
    FM_FAKE_TMUX_CAPTURE="$(idle_capture "$dir")" FM_FAKE_TMUX_AGENT=zsh FM_TASK_INBOX_GRACE_SECS=60 \
    bash -c '. "$1" && inbox_steer_check sess:fm-t1 t1' _ "$WATCH" > "$dir/check.out" 2>&1
  [ -z "$(inbox_open_decisions status_open_decisions "$state/t1.status")" ] \
    || fail "acking dead-pane steer did not close its blocker"
  pass "watcher: dead-pane unread steer files one blocker with unread text and closes on ack"
}

test_unread_steer_blocker_refuses_symlink_status_without_dropping_wake() {
  local dir state rec
  dir=$(setup_watch_case symlink-status)
  state="$dir/state"
  : > "$dir/send.log"
  printf 'outside\n' > "$dir/outside.status"
  ln -s "$dir/outside.status" "$state/t1.status"
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "must not follow symlink")
  age_path "$rec"
  printf '001.msg\t1\t100\n' > "$state/t1.inbox/.ring-state"
  ( unset FM_TASK_INBOX_RING_MAX
    PATH="$dir/fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_SEND_LOG="$dir/send.log" \
      FM_FAKE_TMUX_CAPTURE="$(idle_capture "$dir")" FM_TASK_INBOX_GRACE_SECS=60 \
      bash -c '. "$1" && inbox_steer_check sess:fm-t1 t1' _ "$WATCH" > "$dir/check.out" 2>&1 )
  [ "$(cat "$dir/outside.status")" = "outside" ] || fail "blocker followed symlinked status file"
  grep -qF 'unread firstmate instruction' "$state/.wake-queue" || fail "symlink refusal dropped stale wake"
  rm "$state/t1.status"
  printf 'paused: waiting on release\n' > "$state/t1.status"
  PATH="$dir/fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_SEND_LOG="$dir/send.log" \
    FM_FAKE_TMUX_CAPTURE="$(idle_capture "$dir")" FM_TASK_INBOX_GRACE_SECS=60 FM_TASK_INBOX_RING_MAX=1 \
    bash -c '. "$1" && inbox_steer_check sess:fm-t1 t1' _ "$WATCH" > "$dir/check.out" 2>&1
  grep -qF 'blocked [key=unread-steer-001]' "$state/t1.status" || fail "failed filing was never retried"
  [ "$(inbox_open_decisions status_declared_wait_line "$state/t1.status")" = 'paused: waiting on release' ] || fail "filing cancelled a pause"
  mv "$rec" "$dir/in-transit"
  inbox_lib "$state" fm_task_inbox_close_acked_blockers "$state" t1 || fail "tracking failed during rename"
  mv "$dir/in-transit" "$state/t1.inbox/handled/001.msg"
  inbox_lib "$state" fm_task_inbox_close_acked_blockers "$state" t1 || fail "acknowledgement failed"
  grep -qF 'resolved [key=unread-steer-001]' "$state/t1.status" || fail "tracking was lost before acknowledgement"
  [ "$(inbox_open_decisions status_declared_wait_line "$state/t1.status")" = 'paused: waiting on release' ] || fail "acknowledgement cancelled a pause"
  pass "watcher: unread-steer blocker refuses a symlinked status file without dropping the stale wake"
}

test_default_rering_once_files_blocker_with_unread_text_and_closes_on_ack
test_dead_pane_escalation_files_blocker_with_unread_text_and_closes_on_ack
test_unread_steer_blocker_refuses_symlink_status_without_dropping_wake

test_ack_waits_for_status_recovery() {
  local dir state rec f
  local -x FM_CLASSIFY_RESOLVE_VERB=answered
  dir=$(setup_watch_case ack-status)
  state="$dir/state"
  f="$state/t1.status"
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "check release")
  inbox_lib "$state" fm_task_inbox_file_blocker "$state" t1 "$rec" || fail "missing initial blocker"
  mv "$rec" "$state/t1.inbox/handled/"
  mv "$f" "$dir/original"
  inbox_lib "$state" fm_task_inbox_close_acked_blockers "$state" t1 && fail "accepted missing status"
  ln -s "$dir/original" "$f"
  inbox_lib "$state" fm_task_inbox_close_acked_blockers "$state" t1 && fail "accepted symlink status"
  rm "$f"
  mv "$dir/original" "$f"
  inbox_lib "$state" fm_task_inbox_close_acked_blockers "$state" t1 || fail "restored status did not close"
  grep -qF 'answered [key=unread-steer-001]' "$f" || fail "configured acknowledgement missing"
  [ -z "$(inbox_open_decisions status_open_decisions "$f")" ] || fail "restored blocker still open"
  pass "acknowledgement survives an unavailable status log and uses the configured verb"
}

test_ack_waits_for_status_recovery

test_watcher_closes_blocker_from_status_alone() {
  local dir state rec
  dir=$(setup_watch_case interrupted-filing)
  state="$dir/state"
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 "check release")
  printf 'blocked [key=unread-steer-001] [at=100]: unread steer 001.msg: check release\n' > "$state/t1.status"
  mv "$rec" "$state/t1.inbox/handled/"
  FM_STATE_OVERRIDE="$state" bash -c '. "$1" && inbox_steer_check sess:fm-t1 t1 && inbox_steer_check sess:fm-t1 t1' _ "$WATCH" ||
    fail "watcher could not recover interrupted filing"
  [ "$(grep -cF 'resolved [key=unread-steer-001]' "$state/t1.status")" = 1 ] || fail "status-only blocker must close exactly once"
  pass "watcher closes an acknowledged blocker after interruption immediately after status append"
}

test_watcher_closes_blocker_from_status_alone
