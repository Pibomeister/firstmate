#!/usr/bin/env bash
# Behavior tests for the verified Antigravity CLI crewmate/scout adapter.
#
# The facts pinned here are the ones an agy release could silently change and
# the ones a wrong guess would make dangerous:
#   1. agy publishes no harness-identity marker of its own (a live 1.2.0 TUI
#      carries no AGY_* variable; AGENT=1 there is inherited launcher state),
#      so detection is ancestry alone on the anchored process name `agy`.
#   2. The anchored match must never claim unrelated commands containing the
#      fragment, and a structural agy ancestor now outranks a retained or
#      inherited CLAUDECODE - tests/fm-harness-precedence.test.sh owns the
#      general boundary.
#   3. The launch carries the brief via --prompt-interactive with --model,
#      --effort, and --dangerously-skip-permissions; a requested model a
#      reachable `agy models` omits refuses loudly instead of wedging a pane,
#      while a hung or unreachable listing is cut off and never blocks.
#   4. A fresh worktree would park agy on its folder-trust dialog, so the spawn
#      pre-registers the worktree in agy's own trustedWorkspaces store through
#      bin/fm-agy-trust.sh (scope-refused for anything but a linked worktree
#      of the project) and the post-launch gate is the backstop: it answers a
#      dialog that renders anyway exactly once, never counts a busy turn as
#      ready on an unregistered path until the dialog has been answered (the
#      Herdr native-busy-before-dialog race), and fails the spawn with endpoint
#      cleanup when the brief cannot be confirmed to run in the worktree.
#   5. agy is a crewmate/scout adapter only: a secondmate launch is refused,
#      and nothing is armed as busy wiring because no writer could clear it.
#   6. The busy signature is the pinned `esc to cancel` status row alone; the
#      free-floating `Generating...` word must never read busy on its own.
#   7. Herdr's registry already tracks agy, and exit detection proves the
#      agent at process level before trusting any registration (the shared
#      post-#4115 contract in bin/backends/herdr.sh): a registered status plus
#      a process view naming agy is live and refuses replacement, a registered
#      status over a proven shell-only pane is the explicit stale-agent state,
#      and nothing short of that shared proof flips an agy pane to agent-free.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=tests/treehouse-helpers.sh
. "$ROOT/tests/treehouse-helpers.sh"

# bin/fm-harness.sh checks verified ENV markers before ancestry. A suite run
# from inside another harness inherits those markers, which outrank the fake
# ancestry the detection cases set up. Drop the ambient markers so the asserted
# verdict does not depend on which harness launched the suite.
unset CLAUDECODE PI_CODING_AGENT FM_PI_HARNESS GROK_AGENT CURSOR_AGENT CURSOR_INVOKED_AS \
  ATLASSIAN_AGENT_TYPE ROVODEV_CLI GEMINI_CLI AGENT FM_OMP_HARNESS

# shellcheck source=/dev/null
. "$ROOT/bin/fm-control-lib.sh"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-busy-lib.sh"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-composer-lib.sh"

HARNESS="$ROOT/bin/fm-harness.sh"
SPAWN="$ROOT/bin/fm-spawn.sh"
TRUST="$ROOT/bin/fm-agy-trust.sh"
TMP_ROOT=$(fm_test_tmproot fm-agy-harness)

# The store is agy's own persisted settings JSON, so trust is asserted against
# the parsed trustedWorkspaces array and preservation against parsed values.
agy_trusted_paths() {  # <store>
  node -e 'const fs=require("node:fs");const j=fs.existsSync(process.argv[1])?JSON.parse(fs.readFileSync(process.argv[1],"utf8")):{};for(const p of (j.trustedWorkspaces||[]))console.log(p);' "$1"
}

agy_store_value() {  # <store> <key>
  node -e 'const j=JSON.parse(require("node:fs").readFileSync(process.argv[1],"utf8"));console.log(JSON.stringify(j[process.argv[2]]));' "$1" "$2"
}

assert_agy_trusted() {  # <store> <path> <msg>
  agy_trusted_paths "$1" | grep -Fqx "$2" || fail "$3"
}

assert_agy_not_trusted() {  # <store> <path> <msg>
  agy_trusted_paths "$1" | grep -Fqx "$2" && fail "$3"
  return 0
}

test_agy_ancestry_detects_the_native_command_name() {
  local fakebin out
  fakebin=$(fm_fakebin "$TMP_ROOT/anc-native")
  cat > "$fakebin/ps" <<'SH'
#!/usr/bin/env bash
case "$*" in
  *"comm="*) printf '%s\n' '/usr/local/bin/agy'; exit 0 ;;
  *"args="*) printf '%s\n' 'agy --prompt-interactive hello'; exit 0 ;;
esac
exit 1
SH
  chmod +x "$fakebin/ps"
  out=$(PATH="$fakebin:$PATH" "$HARNESS")
  [ "$out" = agy ] \
    || fail "a natively-named agy command must be detected by ancestry, got '$out'"
  pass "fm-harness.sh: ancestry detects a natively-named agy command"
}

test_agy_ancestry_rejects_unrelated_mentions() {
  local fakebin out
  fakebin=$(fm_fakebin "$TMP_ROOT/anc-negatives")
  cat > "$fakebin/ps" <<'SH'
#!/usr/bin/env bash
case "$*" in
  *"comm="*) printf '%s\n' "${FAKE_PS_COMM:?}"; exit 0 ;;
  *"args="*) printf '%s\n' "${FAKE_PS_ARGS:?}"; exit 0 ;;
esac
exit 1
SH
  chmod +x "$fakebin/ps"

  out=$(FAKE_PS_COMM=magyk FAKE_PS_ARGS='magyk --serve' \
    PATH="$fakebin:$PATH" "$HARNESS")
  [ "$out" != agy ] \
    || fail "an unrelated magyk command must not detect agy, got '$out'"

  out=$(FAKE_PS_COMM=bash FAKE_PS_ARGS='bash -c "echo agy --help"' \
    PATH="$fakebin:$PATH" "$HARNESS")
  [ "$out" != agy ] \
    || fail "a later shell argument naming agy must not detect agy, got '$out'"
  pass "fm-harness.sh: ancestry rejects unrelated agy mentions"
}

test_agy_claims_no_inherited_launcher_marker() {
  local fakebin out
  # AGENT=1 was observed on a live agy TUI as inherited launcher state, so it
  # must never promote to an agy identity the way GEMINI_CLI does for gemini.
  out=$(AGENT=1 "$HARNESS")
  [ "$out" != agy ] \
    || fail "an inherited AGENT=1 must never claim the agy identity, got '$out'"
  # Drive the hazard the other way: agy does not clear an inherited CLAUDECODE,
  # so a structural agy ancestor must still outrank the retained marker rather
  # than being renamed away from it. Pin both halves so neither can rot
  # silently.
  fakebin=$(fm_fakebin "$TMP_ROOT/anc-claude")
  cat > "$fakebin/ps" <<'SH'
#!/usr/bin/env bash
case "$*" in
  *"comm="*) printf '%s\n' agy; exit 0 ;;
  *"args="*) printf '%s\n' 'agy --prompt-interactive hi'; exit 0 ;;
esac
exit 1
SH
  chmod +x "$fakebin/ps"
  out=$(CLAUDECODE=1 PATH="$fakebin:$PATH" "$HARNESS")
  [ "$out" = agy ] \
    || fail "a structural agy ancestor must outrank an inherited CLAUDECODE, got '$out'"
  pass "fm-harness.sh: no inherited launcher marker claims the agy identity"
}

test_agy_control_mechanics_are_the_verified_ones() {
  fm_control_harness_supported agy || fail "agy must be a supported control harness"
  [ "$(fm_control_harness_family agy)" = agy ] || fail "agy must map to its own family"
  fm_control_harness_supports_kind agy scout || fail "agy must run scouts"
  fm_control_harness_supports_kind agy ship || fail "agy must run ships"
  fm_control_harness_supports_kind agy secondmate || fail "agy must run secondmates"
  [ "$(fm_control_interrupt_key agy)" = Escape ] || fail "agy must interrupt on Escape"
  [ "$(fm_control_interrupt_repeat agy)" = 1 ] || fail "agy must interrupt on a single press"
  [ -z "$(fm_control_interrupt_clear_key agy)" ] || fail "agy must need no clear key"
  [ "$(fm_control_interrupt_ack_source agy)" = none ] || fail "agy must have no ack source"
  [ "$(fm_control_exit_command agy)" = /quit ] || fail "agy must exit on /quit"
  pass "fm-control-lib: agy mechanics are Escape once, no clear key, and /quit"
}

test_agy_busy_tail_needs_the_pinned_status_row() {
  printf 'working\nesc to cancel\n' | fm_busy_agy_tail_busy \
    || fail "the esc-to-cancel status row must read busy"
  printf 'working\n  Generating...\n' | fm_busy_agy_tail_busy \
    && fail "the free-floating Generating word alone must not read busy" || true
  printf 'Generating report...\ndone\n? for shortcuts\n>\n' | fm_busy_agy_tail_busy \
    && fail "echoed worker output naming Generating must not read busy" || true
  printf 'idle\n? for shortcuts\n>\n' | fm_busy_agy_tail_busy \
    && fail "an idle footer must not read busy" || true
  printf 'Generating report...\ndone\n? for shortcuts\n>\n' | fm_busy_lines_match agy \
    && fail "the delivery guard must not acknowledge on echoed Generating output" || true
  FM_BUSY_AGY_REGEX='idle' bash -c '. "$0/bin/fm-busy-lib.sh"; printf "idle\n" | fm_busy_agy_tail_busy' "$ROOT" \
    && fail "an environment override must not change the agy busy signature" || true
  pass "fm-busy-lib: only the pinned esc-to-cancel row carries the agy busy verdict"
}

test_agy_busy_signatures_are_harness_scoped() {
  printf 'esc to cancel\n' | fm_busy_lines_match agy \
    || fail "harness=agy must match its own esc token"
  printf 'esc to cancel\n' | fm_busy_lines_match grok \
    && fail "harness=grok must never borrow agy's esc token" || true
  printf 'Ctrl+c:cancel\n' | fm_busy_lines_match agy \
    && fail "harness=agy must never borrow grok's token" || true
  printf 'esc to cancel\n' | fm_busy_lines_match kimi \
    && fail "harness=kimi must never borrow agy's token" || true
  printf 'esc to cancel\n' | fm_busy_lines_match spaceship \
    && fail "an unverified harness must match nothing" || true
  pass "fm-composer-lib: agy delivery signatures never cross harnesses"
}

# agy's composer is a `>` prompt row between two full-width rules, with the
# `? for shortcuts` idle footer below (verified live, agy 1.4.10 on tmux). Only
# that footer under an identified agy owner proves the composer empty, so
# fm-control can type /quit; typed text reads pending, and a busy row, a missing
# footer, or a missing owner keeps the strict unknown.
AGY_RULE=$(printf '%.0s─' $(seq 1 24))
AGY_CAPS_TMUX=$'styled=1\ncursor=1\nidentity=1\nrows=0'
AGY_CAPS_HERDR=$'styled=1\ncursor=0\nidentity=1'

agy_screen() {  # <composer-row> <footer-row>
  printf 'reply landed\n\n%s\n%s\n%s\n%s' "$AGY_RULE" "$1" "$AGY_RULE" "$2"
}

test_agy_composer_reads_its_own_prompt_row_and_idle_footer() {
  local idle_footer busy_footer agy_idle out
  idle_footer='? for shortcuts                                   Gemini 4 Argon · high'
  busy_footer='esc to cancel                                     Gemini 4 Argon · high'
  agy_idle=$(printf 'agy\tidle')
  out=$(fm_composer_classify_screen "$AGY_CAPS_TMUX" "$(agy_screen '>' "$idle_footer")" 3 "$agy_idle")
  [ "$out" = empty ] || fail "an idle agy prompt row must read empty on tmux, got '$out'"
  out=$(fm_composer_classify_screen "$AGY_CAPS_HERDR" "$(agy_screen '> ' "$idle_footer")" '' "$(printf 'agy\tdone')")
  [ "$out" = empty ] || fail "an idle agy prompt row must read empty on herdr, got '$out'"
  out=$(fm_composer_classify_screen "$AGY_CAPS_TMUX" "$(agy_screen '> half a thought' "$idle_footer")" 3 "$agy_idle")
  [ "$out" = pending ] || fail "typed text after the agy prompt must read pending, got '$out'"
  out=$(fm_composer_classify_screen "$AGY_CAPS_TMUX" "$(agy_screen '>' "$busy_footer")" 3 "$(printf 'agy\tworking')")
  [ "$out" = unknown ] || fail "a busy agy footer must keep the strict unknown, got '$out'"
  out=$(fm_composer_classify_screen "$AGY_CAPS_TMUX" "$(agy_screen '>' '')" 3 "$agy_idle")
  [ "$out" = unknown ] || fail "an agy composer without its idle footer must read unknown, got '$out'"
  out=$(fm_composer_classify_screen "$AGY_CAPS_TMUX" "$(agy_screen '>' "$idle_footer")" 3 probe-absent)
  [ "$out" = unknown ] || fail "an agy shape with no live owner must read unknown, got '$out'"
  out=$(fm_composer_classify_screen "$AGY_CAPS_TMUX" "$(agy_screen '' "$idle_footer")" 3 "$agy_idle")
  [ "$out" = unknown ] || fail "an agy composer without its prompt glyph must read unknown, got '$out'"
  pass "fm-composer-lib: the agy composer reads empty, pending, and unknown exactly"
}

test_agy_composer_solarized_blue_glyph_and_auto_mode_placeholder() {
  # Sanitized AGY 1.5.22 Herdr Solarized rows (2026-12-02): Solarized Blue
  # prompt glyph, base01 placeholder/footer, optional rewind hint. No
  # transcript rows from the live captures are reproduced.
  local esc rule blue idle_footer busy_footer rewind empty_row auto_row typed_row screen out agy_idle
  esc=$(printf '\033')
  rule=$(printf '%.0s─' $(seq 1 54))
  blue="${esc}[38;2;38;139;210m"
  agy_idle=$(printf 'agy\tidle')
  idle_footer="${esc}[0m${esc}[38;2;101;123;131m? for shortcuts${esc}[0m           ${esc}[0m${esc}[38;2;203;75;22mauto${esc}[0m${esc}[38;2;101;123;131m · Gemini 4 Neon · xhigh${esc}[0m"
  busy_footer="${esc}[0m${esc}[38;2;101;123;131mesc to cancel${esc}[0m"
  rewind="${esc}[0m${esc}[38;2;101;123;131m  press esc again to rewind${esc}[0m"
  empty_row="${esc}[0m${blue}>${esc}[0m"
  auto_row="${esc}[0m${blue}>${esc}[0m ${esc}[0m${esc}[38;2;101;123;131mAuto mode: edits & safe commands auto-approved (...${esc}[0m"
  typed_row="${esc}[0m${blue}>${esc}[0m fix the login bug"
  screen=$(printf 'transcript\n%s\n%s\n%s\n%s' "$rule" "$empty_row" "$rule" "$idle_footer")
  out=$(fm_composer_classify_screen "$AGY_CAPS_HERDR" "$screen" '' "$agy_idle")
  [ "$out" = empty ] || fail "a Solarized Blue empty agy prompt must read empty, got '$out'"
  out=$(fm_composer_classify_screen $'styled=0\ncursor=0\nidentity=1' "$screen" '' "$agy_idle")
  [ "$out" = empty ] || fail "a Solarized Blue empty agy prompt must read empty unstyled, got '$out'"
  screen=$(printf 'transcript\n%s\n%s\n%s\n%s\n%s' "$rule" "$auto_row" "$rule" "$rewind" "$idle_footer")
  out=$(fm_composer_classify_screen "$AGY_CAPS_HERDR" "$screen" '' "$agy_idle")
  [ "$out" = empty ] || fail "an agy auto-mode placeholder with rewind hint must read empty, got '$out'"
  out=$(fm_composer_classify_screen $'styled=0\ncursor=0\nidentity=1' "$screen" '' "$agy_idle")
  [ "$out" = empty ] || fail "an agy auto-mode placeholder must read empty unstyled, got '$out'"
  screen=$(printf 'transcript\n%s\n%s\n%s\n%s' "$rule" "$typed_row" "$rule" "$idle_footer")
  out=$(fm_composer_classify_screen "$AGY_CAPS_HERDR" "$screen" '' "$agy_idle")
  [ "$out" = pending ] || fail "typed text after a Solarized Blue agy glyph must read pending, got '$out'"
  screen=$(printf 'transcript\n%s\n%s\n%s\n%s' "$rule" "$empty_row" "$rule" "$busy_footer")
  out=$(fm_composer_classify_screen "$AGY_CAPS_HERDR" "$screen" '' "$agy_idle")
  [ "$out" = unknown ] || fail "a busy agy footer must stay unknown, got '$out'"
  pass "fm-composer-lib: the agy Solarized glyph and auto-mode placeholder read empty, typed stays pending"
}

test_agy_tmux_identity_names_the_agy_process() {
  local dir fakebin out
  dir="$TMP_ROOT/agy-identity"; mkdir -p "$dir"
  fakebin=$(fm_fakebin "$dir")
  cat > "$fakebin/tmux" <<'EOF'
#!/bin/sh
case "$*" in
  *pane_tty*) echo /dev/ttys999 ;;
  *pane_current_command*) echo agy ;;
  *capture-pane*) printf 'reply landed\n? for shortcuts   Gemini 4 Argon · high\n' ;;
esac
EOF
  cat > "$fakebin/ps" <<'EOF'
#!/bin/sh
echo "  100   100   200 -zsh"
echo "  200   200   200 /Users/someone/.local/bin/agy"
EOF
  chmod +x "$fakebin/tmux" "$fakebin/ps"
  out=$(PATH="$fakebin:$PATH" bash -c '. "$1/bin/fm-backend.sh"; fm_backend_source tmux; fm_tmux_composer_identity fake:win' _ "$ROOT")
  [ "$out" = "$(printf 'agy\tidle')" ] || fail "the tmux identity probe must name an idle agy pane, got '$out'"
  pass "fm-tmux-lib: the composer identity probe names the agy process"
}

test_agy_classify_reports_unknown_when_the_marker_scrolls_out() {
  local statedir busy idle
  statedir="$TMP_ROOT/classify"; mkdir -p "$statedir"
  busy=$(fm_busy_classify tmux fake:win agy agy-case-1 "$statedir" 'turn running
esc to cancel                                                           Gemini 3.8 Flash · low')
  [ "$busy" = "busy agy-regex" ] || fail "a busy tail must classify busy agy-regex, got '$busy'"
  idle=$(fm_busy_classify tmux fake:win agy agy-case-2 "$statedir" 'reply landed
? for shortcuts                                                         Gemini 3.8 Flash · low')
  [ "$idle" = "unknown agy-regex" ] || fail "a scrolled-out marker must classify unknown, got '$idle'"
  pass "fm-busy-lib: agy classifies busy on its marker and unknown without it"
}

test_agy_tmux_names_the_native_binary_an_agent() {
  local got
  # shellcheck source=/dev/null
  . "$ROOT/bin/fm-backend.sh"
  fm_backend_source tmux || fail "fm_backend_source tmux failed"
  got=$(fm_agent_process_classify_name agy)
  [ "$got" = agent ] || fail "tmux liveness must read the agy binary as an agent, got '$got'"
  got=$(fm_agent_process_classify_name magyk)
  [ "$got" = other ] || fail "tmux liveness must not read magyk as an agent, got '$got'"
  got=$(fm_agent_process_classify_name bash)
  [ "$got" = shell ] || fail "tmux liveness must still read bash as a shell, got '$got'"
  pass "bin/fm-agent-process-lib.sh: agy is an agent, fragments are not"
}

# Canned `pane process-info` bodies for the herdr fixtures. The shared
# exit-detection contract proves a registered agent at process level before
# trusting it (bin/backends/herdr.sh fm_backend_herdr_pane_process_state), so
# every registered-status fixture pairs its `agent get` body with a process
# view. The agy-shaped body names the foreground process exactly `agy`, which
# is the same identity surface the tmux liveness probe and the ancestry
# detector use - no real agy process is needed because the foreground branch
# answers before the descendant walk touches the process table.
agy_herdr_process_info_body() {  # <shell-pid> <foreground-name> -> JSON
  printf '%s\n' "{\"result\":{\"type\":\"pane_process_info\",\"process_info\":{\"pane_id\":\"w9:p1\",\"shell_pid\":$1,\"foreground_processes\":[{\"pid\":$(( $1 + 1 )),\"name\":\"$2\",\"argv\":[\"$2\",\"--prompt-interactive\"],\"argv0\":\"$2\",\"cmdline\":\"$2 --prompt-interactive\"}]}}}"
}

agy_herdr_agent_state() {  # <fixture-dir> -> verdict; logs every CLI call
  local dir=$1
  : > "$dir/calls.log"
  AGY_FIX_RESP="$dir/agent-get.json" AGY_FIX_PROC="$dir/process-info.json" \
    AGY_FIX_LOG="$dir/calls.log" bash -c '
    . "$0/bin/backends/herdr.sh"
    fm_backend_herdr_pane_presence_state() { printf "present"; }
    fm_backend_herdr_cli() {
      printf "%s\n" "$*" >> "$AGY_FIX_LOG"
      case "$*" in
        *"agent get"*) cat "$AGY_FIX_RESP" ;;
        *"pane process-info"*) cat "$AGY_FIX_PROC" ;;
        *) exit 0 ;;
      esac
    }
    fm_backend_herdr_pane_agent_state testsession w9:p1' "$ROOT" 2>&1
}

test_herdr_done_with_live_registry_stays_live() {
  local dir out
  dir="$TMP_ROOT/herdr-done"; mkdir -p "$dir"
  printf '%s\n' '{"result":{"agent":{"agent":"agy","agent_status":"done","pane_id":"w9:p1"}}}' > "$dir/agent-get.json"
  agy_herdr_process_info_body 424242 agy > "$dir/process-info.json"
  out=$(agy_herdr_agent_state "$dir")
  [ "$out" = live ] || fail "a registered done status with an agy process view must stay live, got '$out'"
  grep -q "process-info" "$dir/calls.log" \
    || fail "the shared contract proves a registered agent at process level; the verdict trusted the registration alone"
  out=$(AGY_FIX_RESP="$dir/agent-get.json" AGY_FIX_PROC="$dir/process-info.json" AGY_FIX_LOG="$dir/calls.log" bash -c '
    . "$0/bin/backends/herdr.sh"
    fm_backend_herdr_pane_presence_state() { printf "present"; }
    fm_backend_herdr_cli() {
      case "$*" in
        *"agent get"*) cat "$AGY_FIX_RESP" ;;
        *"pane process-info"*) cat "$AGY_FIX_PROC" ;;
        *) exit 0 ;;
      esac
    }
    fm_backend_herdr_tab_is_husk testsession w9:p1 && printf husk || printf refused' "$ROOT" 2>&1)
  [ "$out" = refused ] || fail "a live pane must refuse husk replacement, got '$out'"
  pass "herdr exit detection: done with a live registry and an agy process view stays live and refuses replacement"
}

test_herdr_registered_status_over_a_shell_only_pane_is_stale_not_live() {
  local dir out shell_pid
  dir="$TMP_ROOT/herdr-stale"; mkdir -p "$dir"
  # The descendant walk reads the REAL process table, so the canned pane shell
  # must be a process this test owns and can prove alive: a short-lived sleep.
  sleep 30 & shell_pid=$!
  printf '%s\n' '{"result":{"agent":{"agent":"agy","agent_status":"done","pane_id":"w9:p1"}}}' > "$dir/agent-get.json"
  agy_herdr_process_info_body "$shell_pid" bash > "$dir/process-info.json"
  out=$(agy_herdr_agent_state "$dir")
  kill "$shell_pid" 2>/dev/null || true
  [ "$out" = stale-agent ] || fail "a registered status over a proven shell-only pane must read stale-agent, got '$out'"
  out=$(AGY_FIX_RESP="$dir/agent-get.json" AGY_FIX_PROC="$dir/process-info.json" AGY_FIX_LOG="$dir/calls.log" bash -c '
    . "$0/bin/backends/herdr.sh"
    fm_backend_herdr_pane_presence_state() { printf "present"; }
    fm_backend_herdr_cli() {
      case "$*" in
        *"agent get"*) cat "$AGY_FIX_RESP" ;;
        *"pane process-info"*) cat "$AGY_FIX_PROC" ;;
        *) exit 0 ;;
      esac
    }
    fm_backend_herdr_tab_is_husk testsession w9:p1 && printf husk || printf refused' "$ROOT" 2>&1)
  [ "$out" = refused ] || fail "a stale registration must still refuse husk replacement, got '$out'"
  pass "herdr exit detection: a registered status over a shell-only pane is stale-agent and still refuses closing"
}

test_herdr_shell_first_with_live_registry_stays_live() {
  local dir out
  dir="$TMP_ROOT/herdr-idle"; mkdir -p "$dir"
  printf '%s\n' '{"result":{"agent":{"agent":"agy","agent_status":"idle","pane_id":"w9:p1"}}}' > "$dir/agent-get.json"
  # The pane shell is present in the process view too (shell_pid), but the
  # foreground names agy: the verified harness identity outranks shell-first
  # ranking, and the shared contract's process proof is satisfied.
  agy_herdr_process_info_body 424242 agy > "$dir/process-info.json"
  out=$(agy_herdr_agent_state "$dir")
  [ "$out" = live ] || fail "a registered idle status with an agy foreground must stay live, got '$out'"
  grep -q "process-info" "$dir/calls.log" \
    || fail "the shared contract proves a registered agent at process level; the verdict trusted the registration alone"
  pass "herdr exit detection: a registered pane with an agy foreground stays live however its shell ranks"
}

test_herdr_lone_unregistered_pane_is_agent_free() {
  local dir out
  dir="$TMP_ROOT/herdr-gone"; mkdir -p "$dir"
  printf '%s\n' '{"error":{"code":"agent_not_found","message":"agent target w9:p1 not found"}}' > "$dir/agent-get.json"
  out=$(agy_herdr_agent_state "$dir")
  [ "$out" = no-agent ] || fail "an unregistered pane must read no-agent, got '$out'"
  out=$(AGY_FIX_RESP="$dir/agent-get.json" AGY_FIX_LOG="$dir/calls.log" bash -c '
    . "$0/bin/backends/herdr.sh"
    fm_backend_herdr_pane_presence_state() { printf "present"; }
    fm_backend_herdr_cli() {
      case "$*" in *"agent get"*) cat "$AGY_FIX_RESP" ;; *) exit 0 ;; esac
    }
    fm_backend_herdr_tab_is_husk testsession w9:p1 && printf husk || printf refused' "$ROOT" 2>&1)
  [ "$out" = husk ] || fail "an agent-free pane must allow husk replacement, got '$out'"
  pass "herdr exit detection: only a positively unregistered pane is agent-free"
}

test_herdr_malformed_and_failed_reads_stay_unknown() {
  local dir out
  dir="$TMP_ROOT/herdr-malformed"; mkdir -p "$dir"
  printf '%s\n' '{not json at all' > "$dir/agent-get.json"
  out=$(agy_herdr_agent_state "$dir")
  [ "$out" = unknown ] || fail "a malformed registry response must read unknown, got '$out'"
  dir="$TMP_ROOT/herdr-failed"; mkdir -p "$dir"
  printf '%s\n' '{"result":{}}' > "$dir/agent-get.json"
  export AGY_FIX_FAIL=1
  out=$(AGY_FIX_RESP="$dir/agent-get.json" AGY_FIX_LOG="$dir/calls.log" bash -c '
    . "$0/bin/backends/herdr.sh"
    fm_backend_herdr_pane_presence_state() { printf "present"; }
    fm_backend_herdr_cli() {
      printf "%s\n" "$*" >> "$AGY_FIX_LOG"
      case "$*" in *"agent get"*) [ "${AGY_FIX_FAIL:-0}" = 1 ] && exit 3; cat "$AGY_FIX_RESP" ;; *) exit 0 ;; esac
    }
    fm_backend_herdr_pane_agent_state testsession w9:p1' "$ROOT" 2>&1)
  unset AGY_FIX_FAIL
  [ "$out" = unknown ] || fail "a failed registry query must read unknown, got '$out'"
  pass "herdr exit detection: malformed and failed reads stay unknown"
}

make_agy_trust_case() {  # <name> -> "<case>|<proj>|<wt>|<home>"
  local name=$1 case_dir proj wt home
  case_dir="$TMP_ROOT/trust-$name"
  proj="$case_dir/project"
  wt="$case_dir/wt"
  home="$case_dir/home"
  mkdir -p "$home"
  fm_git_worktree "$proj" "$wt" "wt-trust-$name"
  printf '%s|%s|%s|%s\n' "$case_dir" "$proj" "$wt" "$home"
}

read_agy_trust_case() {
  IFS='|' read -r CASE_DIR PROJ_DIR WT_DIR HOME_DIR <<EOF
$1
EOF
}

run_agy_trust() {  # <home> <worktree> <project>
  HOME="$1" "$TRUST" "$2" "$3" 2>&1
}

test_agy_trust_registers_the_logical_and_resolved_worktree_paths() {
  local rec store out link
  rec=$(make_agy_trust_case fresh)
  read_agy_trust_case "$rec"
  store="$HOME_DIR/.gemini/antigravity-cli/settings.json"
  mkdir -p "$(dirname "$store")"
  printf '%s\n' '{"model":"Gemini 3.8 Flash (High)","allowNonWorkspaceAccess":true,"trustedWorkspaces":["/home/someone/elsewhere"]}' > "$store"
  link="$CASE_DIR/wt-link"
  ln -s "$WT_DIR" "$link"
  out=$(run_agy_trust "$HOME_DIR" "$link" "$PROJ_DIR") || fail "a fresh linked worktree must be trusted: $out"
  assert_agy_trusted "$store" "$link" "the logical (symlinked) pane path agy compares against was not registered"
  assert_agy_trusted "$store" "$WT_DIR" "the resolved worktree path was not registered alongside the logical one"
  assert_agy_trusted "$store" "/home/someone/elsewhere" "registration dropped an existing trustedWorkspaces entry"
  [ "$(agy_store_value "$store" model)" = '"Gemini 3.8 Flash (High)"' ] \
    || fail "registration did not preserve an unrelated store key"
  [ "$(agy_store_value "$store" allowNonWorkspaceAccess)" = true ] \
    || fail "registration did not preserve an unrelated boolean key"
  out=$(run_agy_trust "$HOME_DIR" "$link" "$PROJ_DIR") || fail "repeat registration must succeed: $out"
  [ "$(agy_trusted_paths "$store" | grep -Fcx "$WT_DIR")" -eq 1 ] \
    || fail "repeat registration duplicated the worktree entry"
  pass "fm-agy-trust.sh: registers the logical and resolved worktree paths and preserves the store"
}

test_agy_trust_creates_a_missing_store() {
  local rec store out
  rec=$(make_agy_trust_case nostore)
  read_agy_trust_case "$rec"
  store="$HOME_DIR/.gemini/antigravity-cli/settings.json"
  out=$(run_agy_trust "$HOME_DIR" "$WT_DIR" "$PROJ_DIR") || fail "a missing store must be created: $out"
  [ -f "$store" ] || fail "no settings store was created at $store"
  assert_agy_trusted "$store" "$WT_DIR" "the worktree was not registered in the created store"
  pass "fm-agy-trust.sh: creates agy's settings store when none exists"
}

test_agy_trust_refuses_out_of_scope_paths() {
  local rec store out rc plain before after
  rec=$(make_agy_trust_case scope)
  read_agy_trust_case "$rec"
  store="$HOME_DIR/.gemini/antigravity-cli/settings.json"
  mkdir -p "$(dirname "$store")"
  printf '%s\n' '{"trustedWorkspaces":[]}' > "$store"
  rc=0; out=$(run_agy_trust "$HOME_DIR" "$PROJ_DIR" "$PROJ_DIR") || rc=$?
  [ "$rc" -ne 0 ] || fail "the primary checkout must be refused"
  assert_contains "$out" "primary checkout" "primary-checkout refusal lacked its reason"
  assert_agy_not_trusted "$store" "$PROJ_DIR" "a refused primary checkout was still registered"
  rc=0; out=$(run_agy_trust "$HOME_DIR" "$HOME_DIR" "$PROJ_DIR") || rc=$?
  [ "$rc" -ne 0 ] || fail "the home directory must be refused"
  assert_agy_not_trusted "$store" "$HOME_DIR" "a refused home directory was still registered"
  plain="$CASE_DIR/plain"; mkdir -p "$plain"
  rc=0; out=$(run_agy_trust "$HOME_DIR" "$plain" "$PROJ_DIR") || rc=$?
  [ "$rc" -ne 0 ] || fail "a plain directory must be refused"
  assert_agy_not_trusted "$store" "$plain" "a refused plain directory was still registered"
  rc=0; out=$(run_agy_trust "$HOME_DIR" "$WT_DIR/.git" "$PROJ_DIR") || rc=$?
  [ "$rc" -ne 0 ] || fail "a path below the worktree root must be refused"
  printf '%s\n' '{not json' > "$store"
  before=$(cat "$store")
  rc=0; out=$(run_agy_trust "$HOME_DIR" "$WT_DIR" "$PROJ_DIR") || rc=$?
  [ "$rc" -ne 0 ] || fail "an unparseable store must be refused"
  after=$(cat "$store")
  [ "$before" = "$after" ] || fail "an unparseable store was rewritten"
  pass "fm-agy-trust.sh: refuses every out-of-scope path and never rewrites a broken store"
}

# The fake tmux renders an agy-shaped screen that advances through
# launched -> (trust dialog ->) busy as the real spawn drives it, so the launch
# command, the pre-registration, the single Enter that answers a dialog, and
# the readiness gate are exercised through their real code paths. Whether the
# dialog renders is decided the way agy decides it: the pane path is looked up
# in the trustedWorkspaces array of the store the spawn just wrote.
# FM_FAKE_AGY_IGNORE_TRUST=1 models a vendor that stopped honouring the store;
# FM_FAKE_AGY_ASSUME_TRUSTED=1 models a pane that never shows the dialog even
# though firstmate could not register the path (a busy verdict with no proof
# of where the turn runs);
# FM_FAKE_AGY_RACE=1 models Herdr's native busy verdict rendering one capture
# before the dialog paints; FM_FAKE_AGY_ANSWER=stuck models a dialog whose
# answer never turns into a busy turn; FM_FAKE_AGY_NEVER_BUSY=1 models a
# trusted pane that renders its idle row and never turns busy;
# FM_FAKE_AGY_MODELS_LOG records every `agy models` fetch.
make_agy_fakebin() {
  local dir=$1 fakebin
  fakebin=$(fm_fakebin "$dir")
  ln -sf "$BASH" "$fakebin/bash"
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
set -u
printf '%s\n' "$*" >> "$FM_FAKE_TMUX_CALL_LOG"
state=$(cat "$FM_FAKE_AGY_STATE" 2>/dev/null || true)
[ ! -f "$FM_FAKE_AGY_STATE.cwd" ] || FM_FAKE_PANE_PATH=$(cat "$FM_FAKE_AGY_STATE.cwd")
fake_screen() {
  case "$state" in
    dialog)
      printf 'Accessing workspace:\n\n%s\n\nDo you trust the contents of this project?\n\nAntigravity CLI requires permission to read, edit, and execute files here.\n\n> Yes, I trust this folder\n  No, exit\n' "$FM_FAKE_PANE_PATH"
      ;;
    busy)
      printf 'Generating...\n└ Tip: press f to see the full diff.\n\nesc to cancel                                Gemini 3.8 Flash · low\n'
      ;;
    racing)
      printf 'esc to cancel                                Gemini 3.8 Flash · low\n'
      printf 'dialog\n' > "$FM_FAKE_AGY_STATE"
      ;;
    idle)
      printf '>\n? for shortcuts                              Gemini 3.8 Flash · low\n'
      ;;
    *)
      printf 'shell starting\n$ \n'
      ;;
  esac
}
fake_path_trusted() {
  [ "${FM_FAKE_AGY_ASSUME_TRUSTED:-0}" = 1 ] && return 0
  [ "${FM_FAKE_AGY_IGNORE_TRUST:-0}" = 1 ] && return 1
  node -e 'const fs=require("node:fs");let j={};try{j=JSON.parse(fs.readFileSync(process.argv[1],"utf8"));}catch(e){process.exit(1);}process.exit(Array.isArray(j.trustedWorkspaces)&&j.trustedWorkspaces.includes(process.argv[2])?0:1);' \
    "$FM_FAKE_AGY_SETTINGS" "$FM_FAKE_PANE_PATH"
}
case "$*" in
  *"#{pane_current_path}"*) printf '%s\n' "$FM_FAKE_PANE_PATH"; exit 0 ;;
  *"#{pane_current_command}"*)
    if [ "$state" = busy ]; then printf 'agy\n'; else printf 'bash\n'; fi
    exit 0 ;;
  *"#{pane_pid}"*) printf '4242426\n'; exit 0 ;;
  *"#{pane_tty}"*) exit 0 ;;
  *"#{cursor_y}"*) printf '1\n'; exit 0 ;;
  *"#{cursor_x}"*) printf '7\n'; exit 0 ;;
esac
case "${1:-}" in
  display-message) printf 'firstmate\n'; exit 0 ;;
  list-windows)
    [ ! -s "$FM_FAKE_AGY_STATE.window" ] || cat "$FM_FAKE_AGY_STATE.window"
    exit 0 ;;
  new-window)
    name=
    previous=
    for arg in "$@"; do
      [ "$previous" = -n ] && name=$arg
      previous=$arg
    done
    printf '%s\n' "$name" > "$FM_FAKE_AGY_STATE.window"
    exit 0 ;;
  has-session|new-session|kill-window) exit 0 ;;
  send-keys)
    for arg in "$@"; do
      case "$arg" in
        'treehouse get')
          if [ -n "${FM_FAKE_ENDPOINT_POOL:-}" ]; then
            (cd "$FM_FAKE_PROJECT" && TREEHOUSE_ROOT="$FM_FAKE_ENDPOINT_POOL" treehouse get) > "$FM_FAKE_AGY_STATE.cwd" || exit 1
          fi
          ;;
        'cd -- '*)
          if [ "${FM_FAKE_AGY_FAIL:-}" = dirty-cd ]; then
            printf 'keep this local work\n' > "$FM_FAKE_PANE_PATH/preserved.txt"
            exit 1
          fi
          [ "${FM_FAKE_AGY_FAIL:-}" != cd ] || exit 1
          bash -c "$arg && pwd" > "$FM_FAKE_AGY_STATE.cwd" || exit 1
          ;;
      esac
    done
    literal=
    prev=
    for arg in "$@"; do
      if [ "$prev" = -l ]; then literal=$arg; break; fi
      prev=$arg
    done
    if [ -n "$literal" ]; then
      printf '%s\n' "$literal" > "$FM_FAKE_AGY_STATE.relaunch-probe"
      case "$literal" in
        ". '"*"'") staged=${literal#". '"}; staged=${staged%"'"}; [ ! -f "$staged" ] || literal=$(cat "$staged") ;;
      esac
      case "$literal" in
        *--prompt-interactive*)
          printf '%s\n' "$literal" >> "$FM_FAKE_LAUNCH_LOG"
          printf 'launched\n' > "$FM_FAKE_AGY_STATE"
          [ "${FM_FAKE_AGY_FAIL:-}" != literal ] || exit 1
          ;;
      esac
      exit 0
    fi
    case " $* " in
      *' C-u '*|*' Enter '*) rm -f "$FM_FAKE_AGY_STATE.relaunch-probe" ;;
    esac
    case " $* " in
      *' Enter '*)
        case "$state" in
          launched)
            [ "${FM_FAKE_AGY_FAIL:-}" != enter ] || exit 1
            if fake_path_trusted && [ "${FM_FAKE_AGY_NEVER_BUSY:-0}" = 1 ]; then
              printf 'idle\n' > "$FM_FAKE_AGY_STATE"
            elif fake_path_trusted; then
              printf '%s\n' "${FM_FAKE_AGY_LAUNCH_STATE:-busy}" > "$FM_FAKE_AGY_STATE"
            elif [ "${FM_FAKE_AGY_RACE:-0}" = 1 ]; then
              printf 'racing\n' > "$FM_FAKE_AGY_STATE"
            else
              printf 'dialog\n' > "$FM_FAKE_AGY_STATE"
            fi
            ;;
          dialog)
            if [ "${FM_FAKE_AGY_ANSWER:-works}" = works ]; then
              printf '%s\n' "${FM_FAKE_AGY_LAUNCH_STATE:-busy}" > "$FM_FAKE_AGY_STATE"
            fi
            ;;
        esac
        ;;
    esac
    exit 0
    ;;
  capture-pane)
    if [ -f "$FM_FAKE_AGY_STATE.relaunch-probe" ]; then
      cat "$FM_FAKE_AGY_STATE.relaunch-probe"
      exit 0
    fi
    if [ "${FM_FAKE_AGY_FAIL:-}" = signal ] && [ "$state" = busy ]; then
      parent=$PPID
      spawn_pid=
      while [ "$parent" -gt 1 ]; do
        case "$(ps -o args= -p "$parent")" in
          *fm-spawn.sh*) spawn_pid=$parent ;;
        esac
        parent=$(ps -o ppid= -p "$parent" | tr -d ' ')
      done
      [ -z "$spawn_pid" ] || kill -TERM "$spawn_pid"
      exit 1
    fi
    end=
    while [ $# -gt 0 ]; do
      case "$1" in
        -E) end=${2:-}; shift 2 ;;
        *) shift ;;
      esac
    done
    case "$end" in
      ''|*[!0-9]*) ;;
      *) printf '%s\n' '$ '; exit 0 ;;
    esac
    fake_screen; exit 0 ;;
esac
exit 0
SH
  chmod +x "$fakebin/tmux"
  cat > "$fakebin/ps" <<'SH'
#!/usr/bin/env bash
case "$*" in
  '-p 4242426 -o comm=') printf -- '-bash\n' ;;
  '-ww -p 4242426 -o args=') printf -- '-bash\n' ;;
  '-p 4242426 -o pgid=') printf '4242426\n' ;;
  '-p 4242426 -o stat=') printf 'Ss\n' ;;
  '-p 4242426 -o tpgid=') printf '4242426\n' ;;
  '-axo pid=,ppid=,comm=')
    case "$(cat "$FM_FAKE_AGY_STATE" 2>/dev/null)" in
      herdr-dead-progress|herdr-dead-bg) printf '100 1 bash\n' ;;
      *) exec /bin/ps "$@" ;;
    esac
    ;;
  *) exec /bin/ps "$@" ;;
esac
SH
  chmod +x "$fakebin/ps"
  cat > "$fakebin/pgrep" <<'SH'
#!/usr/bin/env bash
case "$*" in '-g 4242426') printf '4242426\n' ;; *) exec /usr/bin/pgrep "$@" ;; esac
SH
  chmod +x "$fakebin/pgrep"
  cat > "$fakebin/bashenv" <<'SH'
kill() {
  if [ "${1:-}" = -INT ] && [ "${2:-}" = 4242426 ]; then
    [ -z "${FM_FAKE_AGY_STATE:-}" ] || rm -f "$FM_FAKE_AGY_STATE.relaunch-probe"
    return 0
  fi
  builtin kill "$@"
}
SH
  cat > "$fakebin/agy" <<'SH'
#!/usr/bin/env bash
set -u
if [ "${1:-}" = models ]; then
  [ -z "${FM_FAKE_AGY_MODELS_LOG:-}" ] || printf 'models\n' >> "$FM_FAKE_AGY_MODELS_LOG"
  if [ "${FM_FAKE_AGY_MODELS_FAIL:-0}" = 1 ]; then exit 3; fi
  if [ "${FM_FAKE_AGY_MODELS_EMPTY:-0}" = 1 ]; then exit 0; fi
  if [ "${FM_FAKE_AGY_MODELS_HANG:-0}" = 1 ]; then
    cat > /dev/null
    sleep 30
    [ -z "${FM_FAKE_AGY_MODELS_FINISHED:-}" ] || printf 'finished\n' > "$FM_FAKE_AGY_MODELS_FINISHED"
    exit 0
  fi
  printf 'gemini-3.8-flash-high\tGemini 3.8 Flash (High)\n'
  printf 'gemini-3.8-flash-medium\tGemini 3.8 Flash (Medium)\n'
  printf 'gemini-3.8-flash-low\tGemini 3.8 Flash (Low)\n'
  exit 0
fi
# agy prints its help on stderr (1.4.10).
if [ "${1:-}" = --help ]; then
  printf '  --effort                        Reasoning effort for the current CLI session (%s)\n' \
    "${FM_FAKE_AGY_HELP_EFFORTS:-low|medium|high}" >&2
  exit 0
fi
echo "fake agy must never execute" >&2
exit 9
SH
  chmod +x "$fakebin/agy"
  fm_fake_exit0 "$fakebin" gh-axi gh
  printf '%s\n' "$fakebin"
}

make_agy_spawn_case() {
  local name=$1 id=$2 case_dir home proj wt fakebin
  case_dir="$TMP_ROOT/$name"
  home="$case_dir/home"
  proj="$case_dir/project"
  wt="$case_dir/pool/1/project"
  fakebin=$(make_agy_fakebin "$case_dir/fake")
  mkdir -p "$home/data/$id" "$home/projects" "$home/state" "$home/config"
  cat > "$home/data/$id/brief.md" <<'EOF'
# Task
## Captain's intent
Exercise Antigravity dispatch.

## Firstmate spec
Verify launch and delivery behavior.
EOF
  printf 'agy\n' > "$home/config/crew-harness"
  mkdir -p "$home/.gemini/antigravity-cli"
  printf '%s\n' '{"model":"Gemini 3.8 Flash (High)","trustedWorkspaces":["/home/someone/elsewhere"]}' \
    > "$home/.gemini/antigravity-cli/settings.json"
  # On macOS agy keeps its sign-in in the login keychain under $HOME, and the
  # spawn refuses a HOME without one; give the fake HOME one.
  mkdir -p "$home/Library/Keychains"
  : > "$home/Library/Keychains/login.keychain-db"
  fm_git_worktree "$proj" "$wt" "wt-$name"
  fm_test_fake_treehouse "$fakebin" "$proj" "$case_dir/pool" "$wt"
  touch "$home/state/.last-watcher-beat"
  : > "$case_dir/launch.log"
  : > "$case_dir/tmux-calls.log"
  : > "$case_dir/agy.state"
  printf '%s\n' "$case_dir|$home|$proj|$wt|$fakebin"
}

read_agy_spawn_record() {
  IFS='|' read -r CASE_DIR HOME_DIR PROJ_DIR WT_DIR FAKEBIN_DIR <<EOF
$1
EOF
}

# The spawn drives the real bin/fm-agy-trust.sh and the fake tmux's trust
# lookup under this base PATH, and both read agy's settings store with node,
# which runners do not keep in the system bin dirs. Carry the directory the
# invoking environment resolves node from, the fm-kimi-harness shape.
NODE_BIN=$(command -v node) || fail "test needs node"
NODE_BIN_DIR=$(dirname "$NODE_BIN")
BASE_PATH=${FM_TEST_BASE_PATH:-$NODE_BIN_DIR:/usr/bin:/bin:/usr/sbin:/sbin}

run_agy_spawn() {
  local case_dir=$1 home=$2 proj=$3 wt=$4 fakebin=$5 id=$6 models_timeout
  shift 6
  local spawn_args=("$id" "$proj" --harness agy --mode no-mistakes --yolo off)
  [ "${FM_FAKE_AGY_RELAUNCH:-0}" != 1 ] || spawn_args=("$id" --relaunch --harness agy)
  models_timeout=${FM_AGY_MODELS_TIMEOUT:-5}
  [ "${FM_FAKE_AGY_MODELS_HANG:-0}" != 1 ] || models_timeout=${FM_AGY_MODELS_TIMEOUT:-1}
  HOME="$home" FM_ROOT_OVERRIDE='' FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_PROJECTS_OVERRIDE="$home/projects" FM_CONFIG_OVERRIDE="$home/config" \
    FM_SPAWN_NO_GUARD=1 FM_FAKE_PANE_PATH="$wt" TMUX="fake,1,0" \
    FM_FAKE_LAUNCH_LOG="$case_dir/launch.log" \
    FM_FAKE_TMUX_CALL_LOG="$case_dir/tmux-calls.log" \
    FM_FAKE_AGY_STATE="$case_dir/agy.state" \
    FM_FAKE_AGY_SETTINGS="$home/.gemini/antigravity-cli/settings.json" \
    FM_FAKE_AGY_MODELS_FAIL="${FM_FAKE_AGY_MODELS_FAIL:-0}" \
    FM_FAKE_AGY_MODELS_EMPTY="${FM_FAKE_AGY_MODELS_EMPTY:-0}" \
    FM_FAKE_AGY_HELP_EFFORTS="${FM_FAKE_AGY_HELP_EFFORTS:-}" \
    FM_FAKE_AGY_MODELS_HANG="${FM_FAKE_AGY_MODELS_HANG:-0}" \
    FM_FAKE_AGY_MODELS_FINISHED="${FM_FAKE_AGY_MODELS_FINISHED:-}" \
    FM_FAKE_AGY_IGNORE_TRUST="${FM_FAKE_AGY_IGNORE_TRUST:-0}" \
    FM_FAKE_AGY_ASSUME_TRUSTED="${FM_FAKE_AGY_ASSUME_TRUSTED:-0}" \
    FM_FAKE_AGY_RACE="${FM_FAKE_AGY_RACE:-0}" \
    FM_FAKE_AGY_ANSWER="${FM_FAKE_AGY_ANSWER:-works}" \
    FM_FAKE_AGY_NEVER_BUSY="${FM_FAKE_AGY_NEVER_BUSY:-0}" \
    FM_FAKE_AGY_LAUNCH_STATE="${FM_FAKE_AGY_LAUNCH_STATE:-}" \
    FM_FAKE_AGY_MODELS_LOG="${FM_FAKE_AGY_MODELS_LOG:-}" \
    FM_FAKE_AGY_FAIL="${FM_FAKE_AGY_FAIL:-}" \
    FM_FAKE_HERDR_CALL_LOG="${FM_FAKE_HERDR_CALL_LOG:-}" \
    HERDR_PANE_ID='' HERDR_SESSION='' HERDR_ENV='' HERDR_SOCKET_PATH='' \
    FM_FAKE_ENDPOINT_POOL="${FM_FAKE_ENDPOINT_POOL:-}" FM_FAKE_PROJECT="$proj" \
    FM_AGY_READY_POLLS=4 FM_AGY_POLL_INTERVAL=0 FM_AGY_MODELS_TIMEOUT="$models_timeout" \
    BASH_ENV="$fakebin/bashenv" \
    PATH="$fakebin:$BASE_PATH" \
    "$SPAWN" "${spawn_args[@]}" "$@" 2>&1
}

make_agy_pooled_case() {
  WT_DIR=$("$FAKEBIN_DIR/treehouse" get --lease --no-fetch) || fail "could not allocate fixture pool slot"
  "$FAKEBIN_DIR/treehouse" return "$WT_DIR" --force || fail "could not return fixture slot"
}

test_agy_allocation_uses_the_custody_pool() {
  local id rec out rc second
  id="agy-pool-mismatch-$$"
  rec=$(make_agy_spawn_case pool-mismatch "$id")
  read_agy_spawn_record "$rec"
  make_agy_pooled_case
  rc=0
  out=$(FM_FAKE_TREEHOUSE_USE_ROOT=1 TREEHOUSE_ROOT="$CASE_DIR/pool" FM_FAKE_ENDPOINT_POOL="$CASE_DIR/endpoint-pool" \
    FM_FAKE_AGY_NEVER_BUSY=1 run_agy_spawn "$CASE_DIR" "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" \
    "$FAKEBIN_DIR" "$id") || rc=$?
  [ "$rc" -ne 0 ] || fail "readiness fault did not fail the mixed-pool spawn"
  [ -f "$HOME_DIR/state/$id.meta" ] || fail "mixed-pool spawn left no recoverable task: $out"
  assert_grep "worktree=$WT_DIR" "$HOME_DIR/state/$id.meta" "mixed-pool spawn recorded the wrong checkout"
  assert_absent "$CASE_DIR/endpoint-pool/treehouse-state.json" "endpoint allocated from a different pool"
  second=$("$FAKEBIN_DIR/treehouse" get --lease) || fail "second allocation failed"
  [ "$second" != "$WT_DIR" ] || fail "second dispatch stole the failed task's checkout"
  "$FAKEBIN_DIR/treehouse" return "$second" --force || fail "could not return second checkout"
  printf 'original work\n' > "$WT_DIR/recovery-sentinel"
  printf 'shell\n' > "$CASE_DIR/agy.state"
  rc=0
  out=$(FM_FAKE_AGY_RELAUNCH=1 run_agy_spawn "$CASE_DIR" "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" \
    "$FAKEBIN_DIR" "$id") || rc=$?
  expect_code 0 "$rc" "mixed-pool task could not relaunch: $out"
  assert_grep "worktree=$WT_DIR" "$HOME_DIR/state/$id.meta" "relaunch lost the original checkout"
  [ "$(cat "$WT_DIR/recovery-sentinel")" = 'original work' ] || fail "relaunch discarded work"
  pass "AGY allocation and recovery use the caller's custody pool despite endpoint environment differences"
}

test_agy_unpublished_allocation_is_returned() {
  local id rec out rc next
  id="agy-unpublished-$$"
  rec=$(make_agy_spawn_case unpublished "$id")
  read_agy_spawn_record "$rec"
  rc=0
  out=$(FM_FAKE_AGY_FAIL='cd' run_agy_spawn "$CASE_DIR" "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" \
    "$FAKEBIN_DIR" "$id") || rc=$?
  [ "$rc" -ne 0 ] || fail "failed cwd handoff did not refuse the spawn"
  assert_contains "$out" 'endpoint could not be moved' "failure did not reach the cwd handoff: $out"
  [ ! -s "$CASE_DIR/launch.log" ] || fail "failed cwd handoff launched an agent"
  assert_absent "$HOME_DIR/state/$id.meta" "unpublished allocation left a task record"
  assert_contains "$(cat "$CASE_DIR/tmux-calls.log")" 'kill-window' "unpublished allocation left an endpoint"
  assert_absent "$(dirname "$WT_DIR")/.fm-slot-owner" "unpublished allocation retained its slot claim"
  next=$("$FAKEBIN_DIR/treehouse" get --lease) || fail "could not allocate after aborted spawn"
  [ "$next" = "$WT_DIR" ] || fail "unpublished allocation retained its durable lease"
  "$FAKEBIN_DIR/treehouse" return "$next" --force || fail "could not return cleanup probe"
  pass "AGY returns an unpublished allocation and closes its endpoint after a failed cwd handoff"
}

test_agy_unpublished_work_is_preserved() {
  local id rec mode out rc before branch next real_git
  real_git=$(command -v git) || fail "test needs git"
  for mode in untracked tracked staged unreadable cd; do
    id="agy-preserve-$mode-$$"
    rec=$(make_agy_spawn_case "preserve-$mode" "$id")
    read_agy_spawn_record "$rec"
    if [ "$mode" = tracked ] || [ "$mode" = staged ]; then
      printf 'baseline\n' > "$WT_DIR/preserved.txt"
      git -C "$WT_DIR" add preserved.txt
      git -C "$WT_DIR" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' commit -qm baseline
    fi
    [ "$mode" = cd ] || printf 'keep this local work\n' > "$WT_DIR/preserved.txt"
    [ "$mode" != staged ] || git -C "$WT_DIR" add preserved.txt
    before=$(git -C "$WT_DIR" rev-parse HEAD)
    branch=$(git -C "$WT_DIR" symbolic-ref HEAD)
    if [ "$mode" = unreadable ]; then
      cat > "$FAKEBIN_DIR/git" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = -C ] && [ "\${2:-}" = '$WT_DIR' ]; then
  for arg in "\$@"; do
    [ "\$arg" != status ] || exit 128
  done
fi
exec '$real_git' "\$@"
SH
      chmod +x "$FAKEBIN_DIR/git"
    fi
    rc=0
    if [ "$mode" = cd ]; then
      out=$(FM_FAKE_AGY_FAIL='dirty-cd' run_agy_spawn "$CASE_DIR" "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id") || rc=$?
      assert_contains "$out" 'endpoint could not be moved' "dirty handoff did not reach the expected refusal: $out"
    else
      out=$(run_agy_spawn "$CASE_DIR" "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id") || rc=$?
      if [ "$mode" = unreadable ]; then
        assert_contains "$out" 'could not inspect pooled worktree' "unreadable checkout failed before freshness inspection: $out"
      else
        assert_contains "$out" 'is not clean' "dirty checkout failed before freshness inspection: $out"
      fi
    fi
    [ "$rc" -ne 0 ] || fail "$mode unexpectedly launched"
    [ "$(cat "$WT_DIR/preserved.txt")" = 'keep this local work' ] || fail "$mode discarded work"
    [ "$(git -C "$WT_DIR" rev-parse HEAD)" = "$before" ] || fail "$mode moved HEAD"
    [ "$(git -C "$WT_DIR" symbolic-ref HEAD)" = "$branch" ] || fail "$mode changed branch"
    if [ "$mode" = staged ]; then
      [ "$(git -C "$WT_DIR" show :preserved.txt)" = 'keep this local work' ] || fail "abort discarded staged work"
    fi
    assert_contains "$out" "stays leased to $id" "$mode did not explain retained custody: $out"
    assert_contains "$out" "treehouse return $WT_DIR --if-lease-holder $id --force" "$mode omitted recovery instructions: $out"
    [ ! -s "$CASE_DIR/launch.log" ] || fail "$mode launched an agent"
    assert_absent "$HOME_DIR/state/$id.meta" "$mode published an unlaunched task"
    assert_contains "$(cat "$CASE_DIR/tmux-calls.log")" 'kill-window' "$mode left its endpoint open"
    node -e 'const row=JSON.parse(require("node:fs").readFileSync(process.argv[1],"utf8")).find(row=>row.path===process.argv[2]);process.exit(row&&row.lease_id&&row.lease_holder===process.argv[3]?0:1)' \
      "$CASE_DIR/pool/treehouse-state.json" "$WT_DIR" "$id" || fail "$mode released its reservation"
    assert_grep "task=$id" "$(dirname "$WT_DIR")/.fm-slot-owner" "$mode released its slot claim"
    next=$("$FAKEBIN_DIR/treehouse" get --lease) || fail "$mode could not allocate another checkout"
    [ "$next" != "$WT_DIR" ] || fail "$mode allowed the reserved checkout to be reused"
    "$FAKEBIN_DIR/treehouse" return "$next" --force || fail "$mode could not return the second checkout"
  done
  pass "AGY retains unpublished dirty or unreadable work and its reservation on every abort path"
}

test_agy_post_publication_failures_keep_records() {
  local mode id rec rc out real_tasks
  real_tasks=$(command -v tasks-axi) || fail "test needs tasks-axi"
  for mode in literal enter signal backlog; do
    id="agy-failure-$mode-$$"
    rec=$(make_agy_spawn_case "failure-$mode" "$id")
    read_agy_spawn_record "$rec"
    fm_test_tasks_toml "$HOME_DIR/.tasks.toml"
    printf '# Backlog\n\n## In flight\n\n## Queued\n\n## Done\n' > "$HOME_DIR/data/backlog.md"
    (cd "$HOME_DIR" && "$real_tasks" add "$id" "AGY failure" --kind ship --file "$HOME_DIR/data/backlog.md") >/dev/null || fail "could not seed backlog"
    cat > "$FAKEBIN_DIR/tasks-axi" <<SH
#!/usr/bin/env bash
if [ '$mode' = backlog ] && [ "\${1:-}" = start ]; then exit 1; fi
exec '$real_tasks' "\$@"
SH
    chmod +x "$FAKEBIN_DIR/tasks-axi"
    rc=0
    out=$(FM_FAKE_AGY_FAIL="$mode" run_agy_spawn "$CASE_DIR" "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id") || rc=$?
    [ "$rc" -ne 0 ] || fail "$mode did not fail the AGY spawn: $out"
    [ -f "$HOME_DIR/state/$id.meta" ] || fail "$mode erased the published AGY task: $out"
    assert_grep "worktree=$WT_DIR" "$HOME_DIR/state/$id.meta" "$mode lost the recorded checkout"
    if [ "$mode" != backlog ]; then
      out=$(cd "$HOME_DIR" && "$real_tasks" show "$id" --file "$HOME_DIR/data/backlog.md")
      assert_contains "$out" 'state: in_flight' "$mode left the preserved record's backlog queued"
    fi
  done
  pass "fm-spawn: AGY send, signal, and backlog failures preserve published records"
}

test_agy_live_guard_always_stops_server() {
  local dir mode rc out
  dir="$TMP_ROOT/live-cleanup"
  mkdir -p "$dir/tests" "$dir/bin" "$dir/fakebin" "$dir/home/.gemini" "$dir/tmp"
  cp "$ROOT/tests/fm-agy-spawn-live-e2e.test.sh" "$dir/tests/guard.sh"
  cat > "$dir/tests/lib.sh" <<'SH'
ROOT=$FM_CLEANUP_FIXTURE
fm_live_gate() { :; }
pass() { printf 'ok - %s\n' "$1"; }
SH
  cat > "$dir/bin/fm-spawn.sh" <<'SH'
#!/usr/bin/env bash
lab=${FM_HOME%/home}
printf '%s\n' "$lab" > "$FM_CLEANUP_FIXTURE/lab"
[ "$FM_CLEANUP_MODE" != failure ] || exit 1
mkdir -p "$FM_HOME/state" "$FM_HOME/data/$1" "$HOME/.gemini/antigravity-cli"
printf 'window=firstmate:fm-%s\nworktree=%s/wt\n' "$1" "$FM_CLEANUP_FIXTURE" > "$FM_HOME/state/$1.meta"
printf '{"trustedWorkspaces":["%s/wt"]}\n' "$FM_CLEANUP_FIXTURE" > "$HOME/.gemini/antigravity-cli/settings.json"
[ "$1" != agy-custody ] || {
  printf 'BRIEF_RECEIVED stale-token 80235 %s/wt\n' "$FM_CLEANUP_FIXTURE" > "$FM_HOME/data/$1/report.md"
  exit 1
}
printf 'BRIEF_RECEIVED 80235 %s/wt\n' "$FM_CLEANUP_FIXTURE" > "$FM_HOME/data/$1/report.md"
SH
  cat > "$dir/bin/fm-control.sh" <<'SH'
#!/usr/bin/env bash
id=$1
shift 2
[ "$1" = --note ] || exit 1
token=$(printf '%s\n' "$2" | sed -n 's/^BRIEF_RECEIVED \([^ ]*\) .*/\1/p')
[ -n "$token" ] || exit 1
sum=80235
worktree="$FM_CLEANUP_FIXTURE/wt"
case "$FM_CLEANUP_MODE" in
  stale-report) exit 0 ;;
  wrong-token) token=wrong-token ;;
  wrong-sum) sum=0 ;;
  wrong-worktree) worktree="$FM_CLEANUP_FIXTURE/another-wt" ;;
esac
printf 'BRIEF_RECEIVED %s %s %s\n' "$token" "$sum" "$worktree" > "$FM_HOME/data/$id/report.md"
SH
  cat > "$dir/bin/fm-teardown.sh" <<'SH'
#!/usr/bin/env bash
rm -f "$FM_HOME/state/$1.meta"
SH
  cat > "$dir/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
case "$*" in
  *kill-server*) printf 'closed\n' >> "$FM_CLEANUP_FIXTURE/closed" ;;
  *display-message*) printf '%s/socket,1,0\n' "$FM_CLEANUP_FIXTURE" ;;
esac
SH
  cat > "$dir/fakebin/treehouse" <<'SH'
#!/usr/bin/env bash
[ "${1:-}" != get ] || printf '%s/second\n' "$FM_CLEANUP_FIXTURE"
SH
  printf '#!/usr/bin/env bash\nexit 0\n' > "$dir/bin/fm-captain-hold.sh"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$dir/fakebin/sleep"
  printf '#!/usr/bin/env bash\nprintf "test-version\\n"\n' > "$dir/fakebin/agy"
  chmod +x "$dir/bin/"* "$dir/fakebin/"*
  for mode in success failure stale-report wrong-token wrong-sum wrong-worktree; do
    rm -f "$dir/closed"
    rc=0
    out=$(HOME="$dir/home" TMPDIR="$dir/tmp" FM_CLEANUP_FIXTURE="$dir" FM_CLEANUP_MODE="$mode" \
      FM_AGY_SPAWN_LIVE_KEEP=1 PATH="$dir/fakebin:$PATH" bash "$dir/tests/guard.sh" 2>&1) || rc=$?
    if [ "$mode" = success ]; then
      expect_code 0 "$rc" "live cleanup success fixture failed: $out"
    else
      [ "$rc" -ne 0 ] || fail "live cleanup failure fixture did not fail"
      if [ "$mode" != failure ]; then
        assert_contains "$out" 'relaunched brief report with fresh token, sum, and worktree did not appear' \
          "$mode failed before checking the replacement report: $out"
        assert_not_contains "$out" 'fm-control relaunched the kept agy record and the worker processed its brief' \
          "$mode falsely reported recovery success"
      fi
    fi
    [ -f "$dir/closed" ] || fail "live guard did not stop its isolated server on $mode: $out"
    [ ! -d "$(cat "$dir/lab")" ] || fail "live guard retained its lab on $mode"
  done
  pass "AGY live guard requires a fresh correct recovery report and always stops its isolated server"
}

test_agy_launch_carries_the_brief_with_model_effort_and_autonomy() {
  local id rec out rc launch meta
  id="agy-launch-z1-$$"
  rec=$(make_agy_spawn_case launch "$id")
  read_agy_spawn_record "$rec"
  out=$(run_agy_spawn "$CASE_DIR" "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id" \
    --model gemini-3.8-flash-low --effort low)
  rc=$?
  expect_code 0 "$rc" "agy spawn with a listed model should succeed"
  launch=$(cat "$CASE_DIR/launch.log")
  assert_contains "$launch" "$FAKEBIN_DIR/agy" "agy launch did not pin the resolved absolute binary"
  assert_contains "$launch" "--prompt-interactive" "agy launch did not carry the brief via --prompt-interactive"
  assert_contains "$launch" "--model 'gemini-3.8-flash-low'" "agy launch did not carry the requested model"
  assert_contains "$launch" "--effort 'low'" "agy launch did not carry the requested effort"
  assert_contains "$launch" "--dangerously-skip-permissions" "agy launch omitted unattended autonomy"
  assert_contains "$launch" "env -u CLAUDECODE" "agy launch did not clear the inherited launcher marker"
  assert_not_contains "$launch" "__AGYBIN__" "agy launch left its binary placeholder unsubstituted"
  assert_not_contains "$launch" "__MODELFLAG__" "agy launch left its model placeholder unsubstituted"
  assert_not_contains "$launch" "__BRIEF__" "agy launch left its brief placeholder unsubstituted"
  meta="$HOME_DIR/state/$id.meta"
  assert_grep 'harness=agy' "$meta" "agy meta did not record its harness"
  assert_grep 'model=gemini-3.8-flash-low' "$meta" "agy meta did not record its model"
  assert_grep 'effort=low' "$meta" "agy meta did not record its effort"
  pass "fm-spawn: agy launch carries brief, model, effort, and autonomy with cleared markers"
}

test_agy_effort_xhigh_is_recorded_but_omitted() {
  local id rec out rc launch meta
  id="agy-xhigh-z2-$$"
  rec=$(make_agy_spawn_case xhigh "$id")
  read_agy_spawn_record "$rec"
  out=$(run_agy_spawn "$CASE_DIR" "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id" \
    --model gemini-3.8-flash-low --effort xhigh)
  rc=$?
  expect_code 0 "$rc" "agy spawn with an unsupported effort should still succeed"
  launch=$(cat "$CASE_DIR/launch.log")
  assert_not_contains "$launch" "--effort" "agy launch passed a known-bad effort value"
  assert_contains "$out" "agy --effort xhigh is not listed in this build's --help; recording it and omitting it from the launch" \
    "omitting xhigh did not print its notice: $out"
  meta="$HOME_DIR/state/$id.meta"
  assert_grep 'effort=xhigh' "$meta" "agy meta did not retain the unsupported effort axis"
  pass "fm-spawn: agy omits xhigh from the launch but records it in task metadata"
}

# agy 1.4.10 lists low|medium|high|xhigh|max for --effort; a build whose help
# lists xhigh and max gets them, and an older build keeps record-and-omit.
test_agy_effort_xhigh_and_max_pass_when_help_lists_them() {
  local level id rec out rc launch
  for level in xhigh max; do
    id="agy-$level-z21-$$"
    rec=$(make_agy_spawn_case "help-$level" "$id")
    read_agy_spawn_record "$rec"
    out=$(FM_FAKE_AGY_HELP_EFFORTS='low|medium|high|xhigh|max' run_agy_spawn "$CASE_DIR" "$HOME_DIR" \
      "$PROJ_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id" --model gemini-3.8-flash-low --effort "$level")
    rc=$?
    expect_code 0 "$rc" "agy spawn with a listed $level effort should succeed: $out"
    launch=$(cat "$CASE_DIR/launch.log")
    assert_contains "$launch" "--effort '$level'" "agy launch dropped the $level effort its help lists"
    assert_not_contains "$out" "is not listed in this build's --help" \
      "a listed $level effort still printed the omit notice: $out"
  done
  pass "fm-spawn: agy passes xhigh and max through when its help lists them"
}

test_agy_unlisted_model_refuses_before_pane_creation() {
  local id rec out rc
  id="agy-badmodel-z3-$$"
  rec=$(make_agy_spawn_case badmodel "$id")
  read_agy_spawn_record "$rec"
  rc=0
  out=$(run_agy_spawn "$CASE_DIR" "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id" \
    --model gemini-3.8-flash) || rc=$?
  [ "$rc" -ne 0 ] || fail "an unlisted agy model should refuse the spawn"
  assert_contains "$out" "not listed by 'agy models'" "unlisted model refusal lacked its concrete reason"
  [ -s "$CASE_DIR/launch.log" ] && fail "an unlisted model created a launch command" || true
  pass "fm-spawn: an unlisted agy model refuses before pane creation"
}

test_agy_unreachable_listing_launches_unvalidated() {
  local id rec out rc
  id="agy-nolisting-z4-$$"
  rec=$(make_agy_spawn_case nolisting "$id")
  read_agy_spawn_record "$rec"
  rc=0
  out=$(FM_FAKE_AGY_MODELS_FAIL=1 run_agy_spawn "$CASE_DIR" "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" \
    "$FAKEBIN_DIR" "$id" --model gemini-3.8-flash-low) || rc=$?
  expect_code 0 "$rc" "an unreachable model listing must not block the spawn"
  [ -s "$CASE_DIR/launch.log" ] || fail "an unreachable listing produced no launch command"
  assert_contains "$out" "listing is unreachable" "an unreachable listing launched without its notice"
  pass "fm-spawn: an unreachable agy listing establishes nothing and launches"
}

# The sign-in probe still runs with no --model; an unreachable listing then
# names the default-model case instead of a blank --model id.
test_agy_unreachable_listing_without_model_names_the_default() {
  local id rec out rc
  id="agy-nolisting-default-z24-$$"
  rec=$(make_agy_spawn_case nolisting-default "$id")
  read_agy_spawn_record "$rec"
  rc=0
  out=$(FM_FAKE_AGY_MODELS_FAIL=1 run_agy_spawn "$CASE_DIR" "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" \
    "$FAKEBIN_DIR" "$id") || rc=$?
  expect_code 0 "$rc" "an unreachable listing with no --model must not block the spawn"
  assert_contains "$out" "listing is unreachable (exit 3); launching with agy's default model without a sign-in check" \
    "the no-model unreachable listing notice was wrong: $out"
  [ -s "$CASE_DIR/launch.log" ] || fail "an unreachable listing with no --model produced no launch command"
  pass "fm-spawn: an unreachable agy listing with no --model names the default-model sign-in check"
}

# A signed-out agy answers `agy models` with an empty catalog and exit 0 (its
# own log: "Auth mode is unspecified, skipping fetchAvailableModels and
# returning empty response"). That is sign-in evidence, not an unreachable
# listing, so the spawn refuses with the sign-in step instead of launching a
# worker that can never start its brief.
# The sign-in probe runs whether or not a model is requested, because the
# operator's default model needs a signed-in agy just as much.
test_agy_empty_listing_refuses_as_signed_out() {
  local id rec out rc model_args
  for model_args in '--model gemini-3.8-flash-low' ''; do
    id="agy-signedout-z20-${model_args:+m}$$"
    rec=$(make_agy_spawn_case "signedout${model_args:+-model}" "$id")
    read_agy_spawn_record "$rec"
    rc=0
    # shellcheck disable=SC2086 # model_args is either empty or two words
    out=$(FM_FAKE_AGY_MODELS_EMPTY=1 run_agy_spawn "$CASE_DIR" "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" \
      "$FAKEBIN_DIR" "$id" $model_args) || rc=$?
    [ "$rc" -ne 0 ] || fail "an empty agy model catalog was accepted (args: ${model_args:-none})"
    assert_contains "$out" "agy is not signed in" "the empty catalog refusal did not name the sign-in cause: $out"
    assert_not_contains "$out" "is not listed by" "the empty catalog refusal blamed the model id"
    [ -s "$CASE_DIR/launch.log" ] && fail "a signed-out agy still launched (args: ${model_args:-none})" || true
  done
  pass "fm-spawn: an empty agy model catalog refuses as signed out, with or without --model"
}

test_agy_hung_listing_is_cut_off_and_launches() {
  local id rec out rc finished
  id="agy-hanglisting-z8-$$"
  rec=$(make_agy_spawn_case hanglisting "$id")
  read_agy_spawn_record "$rec"
  rc=0
  finished="$CASE_DIR/models-finished"
  out=$(FM_FAKE_AGY_MODELS_HANG=1 FM_FAKE_AGY_MODELS_FINISHED="$finished" \
    run_agy_spawn "$CASE_DIR" "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" \
    "$FAKEBIN_DIR" "$id" --model gemini-3.8-flash-low) || rc=$?
  expect_code 0 "$rc" "a hung model listing must not block the spawn"
  # Spawn setup can be slow; assert the bounded command never completed.
  assert_absent "$finished" "the timed-out model listing ran to completion"
  assert_contains "$out" "did not answer within 1s" "a hung listing launched without its timeout notice"
  [ -s "$CASE_DIR/launch.log" ] || fail "a hung listing produced no launch command"
  assert_contains "$(cat "$CASE_DIR/launch.log")" "--model 'gemini-3.8-flash-low'" \
    "a hung listing dropped the requested model instead of launching it unvalidated"
  pass "fm-spawn: a hung agy listing is cut off by the shared bound and launches unvalidated"
}

test_agy_zero_model_timeout_is_clamped_to_the_default_bound() {
  local id rec out rc finished
  id="agy-zerobound-z14-$$"
  rec=$(make_agy_spawn_case zerobound "$id")
  read_agy_spawn_record "$rec"
  rc=0
  finished="$CASE_DIR/models-finished"
  out=$(FM_FAKE_AGY_MODELS_HANG=1 FM_AGY_MODELS_TIMEOUT=0 \
    FM_FAKE_AGY_MODELS_FINISHED="$finished" \
    run_agy_spawn "$CASE_DIR" "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" \
    "$FAKEBIN_DIR" "$id" --model gemini-3.8-flash-low) || rc=$?
  expect_code 0 "$rc" "a hung listing with a zero bound must not block the spawn"
  # Measure the bounded command's lifecycle, not unrelated spawn setup time.
  assert_absent "$finished" "the timed-out model listing ran to completion"
  assert_contains "$out" "did not answer within 15s" \
    "a zero model bound was not clamped to the documented default"
  [ -s "$CASE_DIR/launch.log" ] || fail "a zero model bound produced no launch command"
  pass "fm-spawn: a zero FM_AGY_MODELS_TIMEOUT is clamped to the default bound"
}

# Bare Enter key presses only: shell setup rides its Enter on the typed text
# (`send-keys -t <target> export X=Y Enter`), while the launch submit and the
# trust-dialog answer are lone key sends (`send-keys -t <target> Enter`).
count_enter_sends() {  # <tmux-call-log>
  grep -c '^send-keys -t [^ ]* Enter$' "$1" || true
}

test_agy_fresh_worktree_is_pre_trusted_and_launches_without_a_dialog() {
  local id rec out rc enters store
  id="agy-trust-z9-$$"
  rec=$(make_agy_spawn_case trust "$id")
  read_agy_spawn_record "$rec"
  store="$HOME_DIR/.gemini/antigravity-cli/settings.json"
  out=$(run_agy_spawn "$CASE_DIR" "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id" \
    --model gemini-3.8-flash-low)
  rc=$?
  expect_code 0 "$rc" "an agy spawn into a fresh worktree should succeed"
  assert_contains "$out" "spawned $id harness=agy" "agy spawn did not report success"
  assert_not_contains "$out" "could not pre-register" "a legitimate worktree failed trust pre-registration"
  assert_agy_trusted "$store" "$WT_DIR" "the spawn did not pre-register the worktree in agy's trust store"
  assert_agy_trusted "$store" "/home/someone/elsewhere" "the spawn dropped an existing trustedWorkspaces entry"
  [ "$(agy_store_value "$store" model)" = '"Gemini 3.8 Flash (High)"' ] \
    || fail "the spawn did not preserve an unrelated agy setting"
  [ "$(cat "$CASE_DIR/agy.state")" = busy ] \
    || fail "the spawn reported success before the pane reached a busy turn (state: $(cat "$CASE_DIR/agy.state"))"
  enters=$(count_enter_sends "$CASE_DIR/tmux-calls.log")
  [ "$enters" -eq 1 ] \
    || fail "a pre-trusted worktree must receive only the launch Enter, got $enters Enter sends"
  assert_not_contains "$(cat "$CASE_DIR/tmux-calls.log")" "kill-window" \
    "a successful agy spawn must never tear down the endpoint it just launched"
  pass "fm-spawn: agy pre-registers the worktree and launches straight into a busy turn"
}

test_agy_dialog_despite_registration_is_answered_once() {
  local id rec out rc enters
  id="agy-vendor-z10-$$"
  rec=$(make_agy_spawn_case vendor-dialog "$id")
  read_agy_spawn_record "$rec"
  out=$(FM_FAKE_AGY_IGNORE_TRUST=1 run_agy_spawn "$CASE_DIR" "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" \
    "$FAKEBIN_DIR" "$id" --model gemini-3.8-flash-low)
  rc=$?
  expect_code 0 "$rc" "an agy spawn whose dialog renders despite registration should succeed"
  [ "$(cat "$CASE_DIR/agy.state")" = busy ] \
    || fail "the spawn reported success before the pane reached a busy turn (state: $(cat "$CASE_DIR/agy.state"))"
  enters=$(count_enter_sends "$CASE_DIR/tmux-calls.log")
  [ "$enters" -eq 2 ] \
    || fail "expected exactly one launch Enter plus one trust-dialog Enter, got $enters Enter sends"
  pass "fm-spawn: agy answers a dialog that renders anyway exactly once, then confirms busy"
}

test_agy_unregistered_path_ignores_busy_until_the_dialog_is_answered() {
  local id rec out rc enters store before after
  id="agy-race-z11-$$"
  rec=$(make_agy_spawn_case race "$id")
  read_agy_spawn_record "$rec"
  store="$HOME_DIR/.gemini/antigravity-cli/settings.json"
  printf '%s\n' '{not json' > "$store"
  before=$(cat "$store")
  out=$(FM_FAKE_AGY_RACE=1 run_agy_spawn "$CASE_DIR" "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" \
    "$FAKEBIN_DIR" "$id" --model gemini-3.8-flash-low)
  rc=$?
  expect_code 0 "$rc" "an agy spawn that meets the dialog after a premature busy verdict should still succeed"
  assert_contains "$out" "could not pre-register agy workspace trust" \
    "a broken store did not surface the registration warning"
  after=$(cat "$store")
  [ "$before" = "$after" ] || fail "the spawn rewrote an unparseable agy store"
  [ "$(cat "$CASE_DIR/agy.state")" = busy ] \
    || fail "the spawn reported success before the answered dialog turned busy (state: $(cat "$CASE_DIR/agy.state"))"
  enters=$(count_enter_sends "$CASE_DIR/tmux-calls.log")
  [ "$enters" -eq 2 ] \
    || fail "a busy verdict before the dialog must not count as ready on an unregistered path; expected the dialog Enter, got $enters Enter sends"
  pass "fm-spawn: on an unregistered path a premature busy verdict waits for the dialog to be answered"
}

test_agy_unregistered_path_without_a_dialog_fails_the_spawn() {
  local id rec out rc store
  id="agy-nodialog-z12-$$"
  rec=$(make_agy_spawn_case nodialog "$id")
  read_agy_spawn_record "$rec"
  store="$HOME_DIR/.gemini/antigravity-cli/settings.json"
  printf '%s\n' '{not json' > "$store"
  rc=0
  out=$(FM_FAKE_AGY_ASSUME_TRUSTED=1 run_agy_spawn "$CASE_DIR" "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" \
    "$FAKEBIN_DIR" "$id" --model gemini-3.8-flash-low) || rc=$?
  [ "$rc" -ne 0 ] || fail "a busy verdict on an unregistered path with no dialog must not pass the gate"
  assert_contains "$out" "never showed its folder-trust dialog on an unregistered worktree" \
    "the failure did not name the unconfirmed workspace"
  assert_not_contains "$out" "spawned $id" "an unconfirmed workspace still reported a successful spawn"
  [ "$(count_enter_sends "$CASE_DIR/tmux-calls.log")" -eq 1 ] \
    || fail "the gate must not send Enter into a pane that shows no dialog"
  assert_contains "$(cat "$CASE_DIR/tmux-calls.log")" "kill-window" \
    "a failed agy readiness gate left its launched endpoint running"
  assert_grep 'failed: agy never showed its folder-trust dialog' <(sed -E 's/ \[at=[0-9]+\]//' "$HOME_DIR/state/$id.status") \
    "a failed agy readiness gate did not record the failure in the task status"
  pass "fm-spawn: a busy verdict on an unregistered path without a dialog fails and closes the endpoint"
}

test_agy_pre_trusted_path_that_never_turns_busy_fails_the_spawn() {
  local id rec out rc
  id="agy-idle-z13-$$"
  rec=$(make_agy_spawn_case idle "$id")
  read_agy_spawn_record "$rec"
  rc=0
  out=$(FM_FAKE_AGY_IGNORE_TRUST=1 FM_FAKE_AGY_ANSWER=stuck run_agy_spawn "$CASE_DIR" "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" \
    "$FAKEBIN_DIR" "$id" --model gemini-3.8-flash-low) || rc=$?
  [ "$rc" -ne 0 ] || fail "a dialog that never turns into a busy turn must fail the spawn"
  assert_contains "$out" "did not start processing its brief after the folder-trust dialog was answered" \
    "a stuck trust dialog failed without its concrete reason"
  [ "$(count_enter_sends "$CASE_DIR/tmux-calls.log")" -eq 2 ] \
    || fail "the gate must answer the dialog exactly once and never hammer Enter"
  assert_contains "$(cat "$CASE_DIR/tmux-calls.log")" "kill-window" \
    "a failed agy readiness gate left its launched endpoint running"
  pass "fm-spawn: an agy dialog that never turns busy fails the spawn and closes the endpoint"
}

# A readiness timeout cannot prove the brief never ran, because the brief rides
# the launch command, so a proven close must still leave a task record that
# names the closed endpoint and the worktree for fm-control relaunch, and that
# fm-teardown can resolve. The kill must target only the task's own window.
test_agy_readiness_failure_keeps_a_recoverable_record() {
  local id rec out rc meta calls second launch_before
  id="agy-custody-z14-$$"
  rec=$(make_agy_spawn_case custody "$id")
  read_agy_spawn_record "$rec"
  make_agy_pooled_case
  rc=0
  out=$(FM_FAKE_AGY_ASSUME_TRUSTED=1 FM_FAKE_AGY_ANSWER=stuck FM_FAKE_AGY_NEVER_BUSY=1 run_agy_spawn \
    "$CASE_DIR" "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id" --model gemini-3.8-flash-low) || rc=$?
  [ "$rc" -ne 0 ] || fail "a pre-trusted agy pane that never turns busy must fail the spawn"
  assert_contains "$out" "did not start processing its brief in the pre-trusted worktree" \
    "the failure did not name the pre-trusted readiness timeout"
  calls=$(cat "$CASE_DIR/tmux-calls.log")
  assert_contains "$calls" "kill-window -t =firstmate:=fm-$id" \
    "a failed agy readiness gate did not close exactly its own window"
  [ "$(grep -c '^kill-window' "$CASE_DIR/tmux-calls.log")" -eq 1 ] \
    || fail "a failed agy readiness gate closed more than its own window"
  meta="$HOME_DIR/state/$id.meta"
  [ -f "$meta" ] || fail "a failed agy readiness gate rolled back its task record, leaving nothing to relaunch or tear down"$'\n'"$out"
  assert_grep 'harness=agy' "$meta" "the kept agy record lost its harness"
  assert_grep "worktree=$WT_DIR" "$meta" "the kept agy record lost its worktree"
  assert_grep "window=firstmate:fm-$id" "$meta" "the kept agy record lost its endpoint"
  assert_grep "endpoint_task_id=$id" "$meta" "the kept agy record lost its endpoint binding"
  assert_contains "$out" "bin/fm-control.sh $id relaunch" "the failure did not name the recovery command"
  assert_grep 'failed: agy did not start processing its brief' <(sed -E 's/ \[at=[0-9]+\]//' "$HOME_DIR/state/$id.status") \
    "a failed agy readiness gate did not record the failure in the task status"
  second=$("$FAKEBIN_DIR/treehouse" get --lease --no-fetch) || fail "second dispatch could not allocate"
  [ "$second" != "$WT_DIR" ] || fail "second dispatch stole the failed AGY task's slot"
  "$FAKEBIN_DIR/treehouse" return "$second" --force || fail "could not release second slot"
  printf 'original work\n' > "$WT_DIR/recovery-sentinel"
  printf 'shell\n' > "$CASE_DIR/agy.state"
  rc=0
  out=$(FM_FAKE_AGY_RELAUNCH=1 run_agy_spawn "$CASE_DIR" "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id") || rc=$?
  expect_code 0 "$rc" "the kept AGY task could not relaunch: $out"
  assert_grep "worktree=$WT_DIR" "$meta" "relaunch changed the original worktree"
  [ "$(cat "$WT_DIR/recovery-sentinel")" = 'original work' ] || fail "relaunch discarded original work"
  launch_before=$(cat "$CASE_DIR/launch.log")
  printf 'shell\n' > "$CASE_DIR/agy.state"
  printf 'task=another-task\nhome=%s\n' "$HOME_DIR" > "$(dirname "$WT_DIR")/.fm-slot-owner"
  rc=0
  out=$(FM_FAKE_AGY_RELAUNCH=1 run_agy_spawn "$CASE_DIR" "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id") || rc=$?
  [ "$rc" -ne 0 ] || fail "relaunch accepted a reassigned slot"
  assert_contains "$out" 'ownership=other' "relaunch did not refuse at slot ownership: $out"
  [ "$(cat "$CASE_DIR/launch.log")" = "$launch_before" ] || fail "relaunch launched into a reassigned slot"
  printf 'task=%s\nhome=%s\n' "$id" "$HOME_DIR" > "$(dirname "$WT_DIR")/.fm-slot-owner"
  rm "$WT_DIR/recovery-sentinel"
  rc=0
  out=$(HOME="$HOME_DIR" FM_ROOT_OVERRIDE='' FM_HOME="$HOME_DIR" \
    FM_STATE_OVERRIDE="$HOME_DIR/state" FM_DATA_OVERRIDE="$HOME_DIR/data" \
    FM_PROJECTS_OVERRIDE="$HOME_DIR/projects" FM_CONFIG_OVERRIDE="$HOME_DIR/config" \
    FM_FAKE_TMUX_CALL_LOG="$CASE_DIR/tmux-calls.log" FM_FAKE_AGY_STATE="$CASE_DIR/agy.state" \
    FM_FAKE_PANE_PATH="$WT_DIR" TMUX="fake,1,0" PATH="$FAKEBIN_DIR:$BASE_PATH" \
    "$ROOT/bin/fm-teardown.sh" "$id" 2>&1) || rc=$?
  expect_code 0 "$rc" "fm-teardown could not resolve the kept agy record"$'\n'"$out"
  [ ! -e "$meta" ] || fail "fm-teardown left the kept agy record behind"
  second=$("$FAKEBIN_DIR/treehouse" get --lease --no-fetch) || fail "could not allocate after teardown"
  [ "$second" = "$WT_DIR" ] || fail "teardown did not release durable slot custody"
  "$FAKEBIN_DIR/treehouse" return "$second" --force || fail "could not return teardown probe"
  pass "fm-spawn: an agy readiness failure closes only its window and keeps a record fm-teardown resolves"
}

# agy readiness is proven per backend; every other spawn-capable backend is
# refused before any worktree, endpoint, task record, or model fetch exists.
test_agy_missing_treehouse_capability_refuses_before_launch() {
  local id rec out rc capability expected
  while IFS='|' read -r capability expected; do
    id="agy-capability-$$"
    rec=$(make_agy_spawn_case "capability-${capability//:/-}" "$id")
    read_agy_spawn_record "$rec"
    printf '%s\n' "$capability" > "$FAKEBIN_DIR/treehouse.missing"
    rc=0
    out=$(run_agy_spawn "$CASE_DIR" "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id") || rc=$?
    expect_code 1 "$rc" "AGY accepted missing Treehouse $expected: $out"
    assert_contains "$out" "AGY custody requires 'treehouse $expected'" "missing capability was not identified: $out"
    [ ! -s "$CASE_DIR/tmux-calls.log" ] || fail "capability refusal touched an endpoint"
    [ ! -s "$CASE_DIR/launch.log" ] || fail "capability refusal launched a worker"
    assert_absent "$HOME_DIR/state/$id.meta" "capability refusal published a task"
    assert_absent "$CASE_DIR/pool/treehouse-state.json" "capability refusal allocated a slot"
  done <<'EOF'
get:lease|get --lease
get:lease-holder|get --lease-holder
lease|lease --lease-holder
status:json|status --json
return:if-lease-holder|return --if-lease-holder
EOF
  pass "AGY refuses missing Treehouse custody capabilities before endpoint creation"
}

test_agy_unverified_backend_refuses_before_anything_launches() {
  local id rec out rc backend
  for backend in orca zellij cmux paseo; do
    id="agy-backend-$backend-z15-$$"
    rec=$(make_agy_spawn_case "backend-$backend" "$id")
    read_agy_spawn_record "$rec"
    cat > "$FAKEBIN_DIR/orca" <<'EOF'
#!/bin/sh
printf '%s\n' '{"ok":true,"result":{"runtime":{"reachable":true,"state":"ready"}}}'
EOF
    chmod +x "$FAKEBIN_DIR/orca"
    rc=0
    out=$(FM_FAKE_AGY_MODELS_LOG="$CASE_DIR/models.log" run_agy_spawn "$CASE_DIR" "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" \
      "$FAKEBIN_DIR" "$id" --model gemini-3.8-flash-low --backend "$backend") || rc=$?
    [ "$rc" -ne 0 ] || fail "an agy spawn on unverified backend=$backend was accepted"
    assert_contains "$out" "agy launch readiness is live-verified on the tmux and herdr backends only; backend=$backend" \
      "wrong refusal for agy on backend=$backend: $out"
    [ -s "$CASE_DIR/launch.log" ] && fail "agy launched on unverified backend=$backend" || true
    [ -s "$CASE_DIR/tmux-calls.log" ] && fail "a refused agy spawn on backend=$backend touched a terminal" || true
    [ -s "$CASE_DIR/models.log" ] && fail "a refused agy spawn on backend=$backend fetched the model listing" || true
    assert_absent "$HOME_DIR/state/$id.meta" "a refused agy spawn on backend=$backend left a task record"
  done
  pass "fm-spawn: agy is refused on orca, zellij, cmux, and paseo before anything launches"
}

# A configured (not explicit) backend that cannot prove agy readiness falls
# back to a verified one, herdr before tmux, and says so; the record names the
# backend the task really runs on.
write_agy_fake_orca() {  # <fakebin>
  cat > "$1/orca" <<'EOF'
#!/bin/sh
printf '%s\n' '{"ok":true,"result":{"runtime":{"reachable":true,"state":"ready"}}}'
EOF
  chmod +x "$1/orca"
}

test_agy_configured_orca_falls_back_to_tmux_without_herdr() {
  local id rec out rc meta
  id="agy-fallback-tmux-z16-$$"
  rec=$(make_agy_spawn_case fallback-tmux "$id")
  read_agy_spawn_record "$rec"
  write_agy_fake_orca "$FAKEBIN_DIR"
  printf 'orca\n' > "$HOME_DIR/config/backend"
  rc=0
  out=$(run_agy_spawn "$CASE_DIR" "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id" \
    --model gemini-3.8-flash-low) || rc=$?
  expect_code 0 "$rc" "agy on a configured orca backend should fall back, got: $out"
  assert_contains "$out" "notice: agy launch readiness is not verified on the configured backend=orca; this agy task runs on backend=tmux" \
    "the agy fallback did not announce the backend it chose: $out"
  [ -s "$CASE_DIR/launch.log" ] || fail "the agy fallback never launched agy in tmux"
  meta="$HOME_DIR/state/$id.meta"
  # A tmux record carries no backend line (fm_backend_of_meta defaults it).
  grep -Eq '^backend=' "$meta" && ! grep -qx 'backend=tmux' "$meta" \
    && fail "the agy fallback recorded a backend other than tmux: $(grep '^backend=' "$meta")" || true
  assert_grep "window=firstmate:fm-$id" "$meta" "the agy fallback record has no tmux window: $(cat "$meta")"
  pass "fm-spawn: agy on a configured orca backend falls back to tmux when herdr is unavailable"
}

test_agy_configured_orca_prefers_herdr_when_available() {
  local id rec out rc
  id="agy-fallback-herdr-z17-$$"
  rec=$(make_agy_spawn_case fallback-herdr "$id")
  read_agy_spawn_record "$rec"
  write_agy_fake_orca "$FAKEBIN_DIR"
  # A herdr client that passes the version check; every later herdr call
  # fails, so the spawn stops after choosing herdr and never reaches tmux.
  cat > "$FAKEBIN_DIR/herdr" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$FM_FAKE_HERDR_CALL_LOG"
case "$*" in
  "status --json") printf '%s\n' '{"client":{"protocol":99,"version":"9.9.9"}}'; exit 0 ;;
esac
exit 1
EOF
  chmod +x "$FAKEBIN_DIR/herdr"
  printf 'orca\n' > "$HOME_DIR/config/backend"
  : > "$CASE_DIR/herdr-calls.log"
  rc=0
  out=$(FM_FAKE_HERDR_CALL_LOG="$CASE_DIR/herdr-calls.log" run_agy_spawn "$CASE_DIR" "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" \
    "$FAKEBIN_DIR" "$id" --model gemini-3.8-flash-low) || rc=$?
  assert_contains "$out" "this agy task runs on backend=herdr" \
    "the agy fallback did not prefer an available herdr: $out"
  [ -s "$CASE_DIR/launch.log" ] && fail "the agy fallback launched in tmux although herdr was chosen" || true
  pass "fm-spawn: agy on a configured orca backend prefers herdr over tmux"
}

test_agy_macos_home_without_login_keychain_refuses() {
  local id rec out rc
  id="agy-nokeychain-z19-$$"
  rec=$(make_agy_spawn_case nokeychain "$id")
  read_agy_spawn_record "$rec"
  rm -f "$HOME_DIR/Library/Keychains/login.keychain-db"
  printf '#!/bin/sh\necho Darwin\n' > "$FAKEBIN_DIR/uname"
  chmod +x "$FAKEBIN_DIR/uname"
  rc=0
  out=$(run_agy_spawn "$CASE_DIR" "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id" \
    --model gemini-3.8-flash-low) || rc=$?
  [ "$rc" -ne 0 ] || fail "agy under a macOS HOME with no login keychain was accepted"
  assert_contains "$out" "has no macOS login keychain" "the keychain refusal lacked its concrete cause: $out"
  assert_contains "$out" "Library/Keychains/login.keychain-db or Library/Keychains/login.keychain" \
    "the keychain refusal did not name both current and legacy files: $out"
  [ -s "$CASE_DIR/launch.log" ] && fail "the keychain refusal still launched agy" || true
  assert_absent "$HOME_DIR/state/$id.meta" "the keychain refusal left a task record"
  pass "fm-spawn: agy refuses a macOS HOME with no login keychain before anything launches"
}

# Older or migrated macOS accounts may have only the pre-.keychain-db login
# file. A Darwin HOME that holds that legacy name is valid, same as the
# current login.keychain-db stand-in the relaunch suite uses.
test_agy_macos_home_with_legacy_login_keychain_is_accepted() {
  local id rec out rc
  id="agy-legacykeychain-z27-$$"
  rec=$(make_agy_spawn_case legacykeychain "$id")
  read_agy_spawn_record "$rec"
  rm -f "$HOME_DIR/Library/Keychains/login.keychain-db"
  : > "$HOME_DIR/Library/Keychains/login.keychain"
  printf '#!/bin/sh\necho Darwin\n' > "$FAKEBIN_DIR/uname"
  chmod +x "$FAKEBIN_DIR/uname"
  rc=0
  out=$(run_agy_spawn "$CASE_DIR" "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id" \
    --model gemini-3.8-flash-low) || rc=$?
  expect_code 0 "$rc" "agy under a macOS HOME with only the legacy login.keychain should spawn: $out"
  assert_not_contains "$out" "has no macOS login keychain" \
    "the legacy login.keychain HOME was refused: $out"
  [ -s "$CASE_DIR/launch.log" ] || fail "the legacy login.keychain HOME produced no launch command"
  pass "fm-spawn: agy accepts a macOS HOME that has only the legacy login.keychain"
}

# An Orca that is configured but not running is no reason to refuse agy: the
# fallback decides first, and the Orca runtime check runs only if Orca stays.
test_agy_configured_t3code_falls_back_without_its_runtime_check() {
  local id rec out rc
  id="agy-fallback-t3code-z25-$$"
  rec=$(make_agy_spawn_case fallback-t3code "$id")
  read_agy_spawn_record "$rec"
  # Log every node argv. T3's runtime check calls bin/fm-t3-mcp.mjs; agy
  # trust parsing also uses node, so the pin is the helper name, not "node ran".
  cat > "$FAKEBIN_DIR/node" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >> "$CASE_DIR/node-calls.log"
exec $(printf '%q' "$NODE_BIN") "\$@"
EOF
  chmod +x "$FAKEBIN_DIR/node"
  printf 't3code\n' > "$HOME_DIR/config/backend"
  rc=0
  out=$(run_agy_spawn "$CASE_DIR" "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id" \
    --model gemini-3.8-flash-low) || rc=$?
  expect_code 0 "$rc" "agy on configured t3code should fall back: $out"
  assert_contains "$out" "this agy task runs on backend=tmux" \
    "agy on configured t3code did not announce its fallback: $out"
  if [ -s "$CASE_DIR/node-calls.log" ] && grep -Fqe 'fm-t3-mcp.mjs' "$CASE_DIR/node-calls.log"; then
    fail "agy fallback still ran the t3code runtime check: $(cat "$CASE_DIR/node-calls.log")"
  fi
  pass "fm-spawn: agy on configured t3code falls back without running t3code's runtime check"
}

test_agy_configured_rex_falls_back_without_its_server_check() {
  local id rec out rc
  id="agy-fallback-rex-z26-$$"
  rec=$(make_agy_spawn_case fallback-rex "$id")
  read_agy_spawn_record "$rec"
  cat > "$FAKEBIN_DIR/rex" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >> "$CASE_DIR/rex-calls.log"
exit 1
EOF
  chmod +x "$FAKEBIN_DIR/rex"
  printf 'rex\n' > "$HOME_DIR/config/backend"
  rc=0
  out=$(run_agy_spawn "$CASE_DIR" "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id" \
    --model gemini-3.8-flash-low) || rc=$?
  expect_code 0 "$rc" "agy on configured rex should fall back: $out"
  assert_contains "$out" "this agy task runs on backend=tmux" \
    "agy on configured rex did not announce its fallback: $out"
  [ -s "$CASE_DIR/rex-calls.log" ] && fail "agy fallback still ran a rex CLI check: $(cat "$CASE_DIR/rex-calls.log")"
  pass "fm-spawn: agy on configured rex falls back without running rex's server check"
}

test_agy_configured_orca_that_is_down_still_falls_back() {
  local id rec out rc
  id="agy-orca-down-z23-$$"
  rec=$(make_agy_spawn_case orca-down "$id")
  read_agy_spawn_record "$rec"
  cat > "$FAKEBIN_DIR/orca" <<'EOF'
#!/bin/sh
printf '%s\n' '{"ok":true,"result":{"runtime":{"reachable":false,"state":"stopped"}}}'
EOF
  chmod +x "$FAKEBIN_DIR/orca"
  printf 'orca\n' > "$HOME_DIR/config/backend"
  rc=0
  out=$(run_agy_spawn "$CASE_DIR" "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id" \
    --model gemini-3.8-flash-low) || rc=$?
  expect_code 0 "$rc" "agy on a configured but stopped orca should fall back: $out"
  assert_contains "$out" "this agy task runs on backend=tmux" "agy on a stopped orca did not announce its fallback: $out"
  pass "fm-spawn: agy on a configured but stopped orca still falls back to tmux"
}

# FM_BACKEND is an explicit choice like --backend, so it is refused, never
# silently replaced by the fallback.
test_agy_env_backend_refuses_instead_of_falling_back() {
  local id rec out rc
  id="agy-env-backend-z22-$$"
  rec=$(make_agy_spawn_case env-backend "$id")
  read_agy_spawn_record "$rec"
  write_agy_fake_orca "$FAKEBIN_DIR"
  rc=0
  out=$(FM_BACKEND=orca FM_FAKE_AGY_MODELS_LOG="$CASE_DIR/models.log" run_agy_spawn "$CASE_DIR" "$HOME_DIR" \
    "$PROJ_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id" --model gemini-3.8-flash-low) || rc=$?
  [ "$rc" -ne 0 ] || fail "an agy spawn with FM_BACKEND=orca fell back instead of refusing: $out"
  assert_contains "$out" "agy launch readiness is live-verified on the tmux and herdr backends only; backend=orca" \
    "wrong refusal for agy with FM_BACKEND=orca: $out"
  [ -s "$CASE_DIR/launch.log" ] && fail "agy launched with FM_BACKEND=orca" || true
  assert_absent "$HOME_DIR/state/$id.meta" "a refused FM_BACKEND=orca agy spawn left a task record"
  pass "fm-spawn: agy refuses an FM_BACKEND choice it cannot verify instead of falling back"
}

test_agy_fallback_refuses_when_no_verified_backend_is_available() {
  local id rec out rc dir tool
  id="agy-fallback-none-z18-$$"
  rec=$(make_agy_spawn_case fallback-none "$id")
  read_agy_spawn_record "$rec"
  write_agy_fake_orca "$FAKEBIN_DIR"
  rm -f "$FAKEBIN_DIR/tmux"
  # A runner's own tmux (apt puts it in /usr/bin) must not count as available:
  # mirror BASE_PATH into one directory without it.
  local base_dirs
  IFS=: read -r -a base_dirs <<< "$BASE_PATH"
  local BASE_PATH="$CASE_DIR/base-without-tmux"
  mkdir -p "$BASE_PATH"
  for dir in "${base_dirs[@]}"; do
    for tool in "$dir"/*; do
      [ -x "$tool" ] && [ "${tool##*/}" != tmux ] && [ ! -e "$BASE_PATH/${tool##*/}" ] || continue
      ln -s "$tool" "$BASE_PATH/${tool##*/}"
    done
  done
  printf 'orca\n' > "$HOME_DIR/config/backend"
  rc=0
  out=$(run_agy_spawn "$CASE_DIR" "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id" \
    --model gemini-3.8-flash-low) || rc=$?
  [ "$rc" -ne 0 ] || fail "agy with no verified backend available was accepted"
  assert_contains "$out" "no verified agy backend (herdr, tmux) is available" \
    "the agy fallback refusal lacked its concrete reason: $out"
  assert_absent "$HOME_DIR/state/$id.meta" "a refused agy fallback left a task record"
  pass "fm-spawn: agy refuses when neither herdr nor tmux is available"
}

test_agy_missing_binary_refuses_before_pane_creation() {
  local id rec out rc
  id="agy-missing-z5-$$"
  rec=$(make_agy_spawn_case missing "$id")
  read_agy_spawn_record "$rec"
  rm "$FAKEBIN_DIR/agy"
  rc=0
  out=$(run_agy_spawn "$CASE_DIR" "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id") || rc=$?
  [ "$rc" -ne 0 ] || fail "a missing agy executable should refuse the spawn"
  assert_contains "$out" "agy executable not found on PATH" "missing agy diagnostic lacked its concrete reason"
  [ -s "$CASE_DIR/launch.log" ] && fail "a missing agy executable created a launch command" || true
  pass "fm-spawn: a missing agy executable refuses before pane creation"
}

test_agy_secondmate_launch_pre_trusts_home_and_records_meta() {
  local id rec sm_home out rc store meta
  id="agy-secondmate-z6-$$"
  rec=$(make_agy_spawn_case secondmate-launch "$id")
  read_agy_spawn_record "$rec"
  sm_home="$CASE_DIR/sm-home"
  mkdir -p "$sm_home/bin" "$sm_home/data" "$sm_home/state" "$sm_home/config" "$sm_home/projects"
  : > "$sm_home/AGENTS.md"
  printf '%s\n' "$id" > "$sm_home/.fm-secondmate-home"
  printf '# Charter\n\nSecondmate charter for %s.\n' "$id" > "$sm_home/data/charter.md"
  printf 'projects/\nstate/\ndata/\nconfig/\n.no-mistakes/\n' > "$sm_home/.gitignore"
  git -C "$sm_home" init -q -b main
  rc=0
  out=$(HOME="$HOME_DIR" FM_ROOT_OVERRIDE='' FM_HOME="$HOME_DIR" \
    FM_STATE_OVERRIDE="$HOME_DIR/state" FM_DATA_OVERRIDE="$HOME_DIR/data" \
    FM_PROJECTS_OVERRIDE="$HOME_DIR/projects" FM_CONFIG_OVERRIDE="$HOME_DIR/config" \
    FM_SPAWN_NO_GUARD=1 FM_FAKE_PANE_PATH="$sm_home" TMUX="fake,1,0" \
    FM_FAKE_LAUNCH_LOG="$CASE_DIR/launch.log" \
    FM_FAKE_TMUX_CALL_LOG="$CASE_DIR/tmux-calls.log" \
    FM_FAKE_AGY_STATE="$CASE_DIR/agy.state" \
    FM_FAKE_AGY_SETTINGS="$HOME_DIR/.gemini/antigravity-cli/settings.json" \
    FM_AGY_READY_POLLS=4 FM_AGY_POLL_INTERVAL=0 FM_AGY_MODELS_TIMEOUT=1 \
    PATH="$FAKEBIN_DIR:$BASE_PATH" \
    "$SPAWN" "$id" "$sm_home" --secondmate agy 2>&1) || rc=$?
  expect_code 0 "$rc" "agy secondmate spawn should succeed ($out)"
  store="$HOME_DIR/.gemini/antigravity-cli/settings.json"
  assert_agy_trusted "$store" "$sm_home" "agy secondmate home was not pre-trusted"
  meta="$HOME_DIR/state/$id.meta"
  [ -f "$meta" ] || fail "agy secondmate spawn wrote no state/$id.meta"
  grep -Fq 'kind=secondmate' "$meta" || fail "agy secondmate meta missing kind=secondmate"
  grep -Fq 'harness=agy' "$meta" || fail "agy secondmate meta missing harness=agy"
  pass "fm-spawn: agy secondmate pre-trusts the secondmate home and records kind=secondmate"
}

test_agy_spawn_arms_no_busy_wiring() {
  local id rec out rc statedir
  id="agy-nowiring-z7-$$"
  rec=$(make_agy_spawn_case nowiring "$id")
  read_agy_spawn_record "$rec"
  out=$(run_agy_spawn "$CASE_DIR" "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id" \
    --model gemini-3.8-flash-low)
  rc=$?
  expect_code 0 "$rc" "agy spawn should succeed"
  statedir="$HOME_DIR/state"
  [ -e "$statedir/$id.busy-gen" ] && fail "agy spawn armed a busy generation nothing could clear" || true
  for sidecar in "$statedir/$id.agy-"*; do
    [ -e "$sidecar" ] || continue
    fail "agy spawn left an adapter sidecar behind: $sidecar"
  done
  pass "fm-spawn: agy arms no busy wiring and writes no sidecar"
}

write_agy_fake_herdr() {  # <fakebin> <home>
  local fakebin=$1 home=$2 jq_bin
  jq_bin=$(command -v jq) || fail "test needs jq"
  [ -e "$fakebin/jq" ] || ln -s "$jq_bin" "$fakebin/jq"
  printf 'off\n' > "$home/config/herdr-presentation-spaces"
  cat > "$fakebin/herdr" <<'SH'
#!/usr/bin/env bash
set -u
[ -z "${FM_FAKE_HERDR_CALL_LOG:-}" ] || printf '%s\n' "$*" >> "$FM_FAKE_HERDR_CALL_LOG"
state=$(cat "$FM_FAKE_AGY_STATE" 2>/dev/null || true)
[ ! -f "$FM_FAKE_AGY_STATE.cwd" ] || FM_FAKE_PANE_PATH=$(cat "$FM_FAKE_AGY_STATE.cwd")
fake_screen() {
  case "$state" in
    herdr-bg-task)
      # AGY 1.5.14 live viewport: the task panel sits below the composer.
      cat <<'PANE'
● Running (sleep 180) (ctrl+o to expand)

──────────────────────────────────────────────────────────────────────────────
> Auto mode: edits & safe commands auto-approved (shift+tab to cycle)
──────────────────────────────────────────────────────────────────────────────
  ● [02:44:22] sleep 180 running
──────────────────────────────────────────────────────────────────────────────
? for shortcuts              auto · Gemini 3.8 Flash · low · 1 task(s) · /tasks
PANE
      ;;
    bare-ruled-idle)
      printf '──────────────────────────────────────────────────────────────────────────────\n> \n──────────────────────────────────────────────────────────────────────────────\n? for shortcuts                           auto · Gemini 4 Neon · high\n'
      ;;
    *)
      printf 'shell starting\n$ \n'
      ;;
  esac
}
case "${1:-} ${2:-}" in
  "status --json")
    printf '%s\n' '{"client":{"protocol":19,"version":"0.8.0"},"server":{"running":true}}'
    exit 0 ;;
  "session list")
    printf '{"sessions":[{"name":"%s","running":true,"socket_path":"%s.sock"}]}\n' "${HERDR_SESSION:-default}" "$FM_FAKE_AGY_STATE"
    exit 0 ;;
  "terminal title")
    printf '%s\n' '{"result":{"reason":"no_foreground_client"}}'
    exit 0 ;;
  "workspace list")
    printf '%s\n' '{"result":{"workspaces":[]}}'
    exit 0 ;;
  "workspace create")
    printf '%s\n' '{"result":{"workspace":{"workspace_id":"w3C","label":"firstmate"},"root_pane":{"pane_id":"w3C:p1"}}}'
    exit 0 ;;
  "tab list")
    printf '%s\n' '{"result":{"tabs":[]}}'
    exit 0 ;;
  "tab create")
    printf '%s\n' '{"result":{"tab":{"tab_id":"w3C:t2"},"root_pane":{"pane_id":"w3C:p2"}}}'
    exit 0 ;;
  "tab close")
    exit 0 ;;
  "pane list")
    printf '%s\n' '{"result":{"panes":[{"pane_id":"w3C:p2","tab_id":"w3C:t2","workspace_id":"w3C"}]}}'
    exit 0 ;;
  "pane get")
    if [ -f "$FM_FAKE_AGY_STATE.closed" ]; then
      printf '%s\n' '{"error":{"code":"pane_not_found","message":"pane w3C:p2 not found"}}'
    else
      printf '{"result":{"pane":{"pane_id":"w3C:p2","tab_id":"w3C:t2","workspace_id":"w3C","foreground_cwd":"%s"}}}\n' "$FM_FAKE_PANE_PATH"
    fi
    exit 0 ;;
  "pane process-info")
    if [ "$state" = herdr-dead-progress ] || [ "$state" = herdr-dead-bg ]; then
      printf '%s\n' '{"result":{"type":"pane_process_info","process_info":{"pane_id":"w3C:p2","shell_pid":100,"foreground_processes":[]}}}'
      exit 0
    fi
    printf '%s\n' '{"result":{"type":"pane_process_info","process_info":{"pane_id":"w3C:p2","shell_pid":100,"foreground_processes":[{"pid":101,"name":"agy","argv":["agy","--prompt-interactive"],"argv0":"agy","cmdline":"agy --prompt-interactive"}]}}}'
    exit 0 ;;
  "pane run")
    cmd_text=${4:-}
    case "$cmd_text" in
      'cd -- '*)
        bash -c "$cmd_text && pwd" > "$FM_FAKE_AGY_STATE.cwd" || exit 1
        ;;
    esac
    exit 0 ;;
  "pane send-text")
    literal=${4:-}
    case "$literal" in
      ". '"*"'") staged=${literal#". '"}; staged=${staged%"'"}; [ ! -f "$staged" ] || literal=$(cat "$staged") ;;
    esac
    case "$literal" in
      *--prompt-interactive*)
        printf '%s\n' "$literal" >> "$FM_FAKE_LAUNCH_LOG"
        printf 'launched\n' > "$FM_FAKE_AGY_STATE"
        ;;
    esac
    exit 0 ;;
  "pane send-keys")
    case " $* " in
      *' enter '*|*' Enter '*)
        case "$state" in
          launched)
            printf '%s\n' "$FM_FAKE_AGY_LAUNCH_STATE" > "$FM_FAKE_AGY_STATE"
            ;;
        esac
        ;;
    esac
    exit 0 ;;
  "pane read")
    case "$state" in
      herdr-dead-progress|herdr-dead-bg|herdr-stale-hidden)
        if [ "$state" = herdr-stale-hidden ] && [[ " $* " == *' --source visible '* ]]; then
          printf 'agy: launch failed\n$ \n'
        else
          [ "$state" = herdr-dead-bg ] || printf 'Thought for 2.4s\n'
          printf '──────────────────────────────────────────────────────────────────────────────\n> \n──────────────────────────────────────────────────────────────────────────────\n? for shortcuts              auto · Gemini 4 Neon · high'
          [ "$state" = herdr-dead-progress ] || printf ' · 1 task(s) · /tasks'
          printf '\n'
        fi
        exit 0
        ;;
    esac
    fake_screen
    exit 0 ;;
  "agent get")
    printf '%s\n' '{"result":{"agent":{"agent":"agy","agent_status":"idle","pane_id":"w3C:p2"}}}'
    exit 0 ;;
  "pane close")
    : > "$FM_FAKE_AGY_STATE.closed"
    exit 0 ;;
esac
exit 0
SH
  chmod +x "$fakebin/herdr"
}

run_agy_herdr_wait_gate() {  # <preregistered:0|1> <initial-state> [after-enter-state]
  local prereg=$1 init_state=$2 after_enter=${3:-$2} gate_code state
  gate_code=$(awk '
    /^AGY_TRUST_DIALOG=/ { flag = 1 }
    flag { print }
    /^agy_wait_for_working\(\)/ { seen_wait = 1 }
    flag && seen_wait && /^}$/ { exit }
  ' "$SPAWN")
  (
    export BACKEND=herdr T=default:w3C:p2 W=fm-agy-gate ID=agy-gate-unit STATE=/nonexistent
    export AGY_TRUST_PREREGISTERED="$prereg" FM_AGY_READY_POLLS=4 FM_AGY_POLL_INTERVAL=0
    state=$init_state
    eval "$gate_code"
    fm_busy_classify() { printf 'unknown herdr-native\n'; }
    fm_backend_agent_state() {
      case "$state" in
        herdr-dead-*) printf 'dead\n' ;;
        herdr-unknown-*) printf 'unreadable\n' ;;
        *) printf 'alive\n' ;;
      esac
    }
    spawn_send_key() {
      state=$after_enter
      return 0
    }
    fm_backend_capture() {
      printf 'Thought for 2.4s\n──────────────────────────────────────────────────────────────────────────────\n> \n──────────────────────────────────────────────────────────────────────────────\n? for shortcuts              auto · Gemini 4 Neon · high · 1 task(s) · /tasks\n'
    }
    fm_backend_visible_capture() {
      case "$state" in
        dialog)
          printf 'Accessing workspace:\n\n/tmp/wt\n\nDo you trust the contents of this project?\n\n> Yes, I trust this folder\n  No, exit\n'
          ;;
        herdr-bg-task)
          printf 'Thought for 2.4s\nRan (bin/fm-session-start.sh; ...)\nExplored 1 file (AGENTS.md)\n\n──────────────────────────────────────────────────────────────────────────────\n> \n──────────────────────────────────────────────────────────────────────────────\n? for shortcuts              auto · Gemini 4 Neon · high · 1 task(s) · /tasks\n'
          ;;
        herdr-task-panel|herdr-task-panel-bare|herdr-task-panel-pending|herdr-task-panel-stale|herdr-dead-task-panel|herdr-unknown-task-panel)
          # Oracle: live AGY 1.5.14 on a 120x40 Herdr lab viewport.
          # Keeping the four-row assumption rejects a healthy background task;
          # dropping footer, empty-composer, trust, or liveness guards accepts
          # the corresponding negative case below.
          printf '%s\n' '● Running (sleep 180) (ctrl+o to expand)' "$AGY_RULE"
          case "$state" in
            herdr-task-panel-bare) printf '>\n' ;;
            herdr-task-panel-pending) printf '> Thought for 2.4s\n' ;;
            *) printf '> Auto mode: edits & safe commands auto-approved (shift+tab to cycle)\n' ;;
          esac
          printf '%s\n' "$AGY_RULE" '  ● [02:44:22] sleep 180 running' "$AGY_RULE" \
            '? for shortcuts              auto · Gemini 3.8 Flash · low · 1 task(s) · /tasks'
          [ "$state" != herdr-task-panel-stale ] || printf 'agy: launch failed\n$ \n'
          ;;
        herdr-bg-task-only)
          printf '──────────────────────────────────────────────────────────────────────────────\n> \n──────────────────────────────────────────────────────────────────────────────\n? for shortcuts             auto · Gemini 4 Argon · high · 1 task(s) · /tasks\n'
          ;;
        herdr-turn-done)
          printf 'Thought for 2.4s\nRan (bin/fm-session-start.sh; ...)\nExplored 1 file (AGENTS.md)\n\n──────────────────────────────────────────────────────────────────────────────\n> \n──────────────────────────────────────────────────────────────────────────────\n? for shortcuts                           auto · Gemini 4 Neon · high\n'
          ;;
        herdr-wrote-edited)
          printf 'Wrote 12 lines (bin/fm-spawn.sh)\nEdited 1 file (bin/fm-spawn.sh)\n\n──────────────────────────────────────────────────────────────────────────────\n> \n──────────────────────────────────────────────────────────────────────────────\n? for shortcuts                           auto · Gemini 4 Neon · high\n'
          ;;
        herdr-stale-progress|herdr-dead-progress|herdr-unknown-progress)
          printf 'Thought for 2.4s\n──────────────────────────────────────────────────────────────────────────────\n> \n──────────────────────────────────────────────────────────────────────────────\n? for shortcuts                           auto · Gemini 4 Neon · high\n'
          [ "$state" != herdr-stale-progress ] || printf 'agy: launch failed\n$ \n'
          ;;
        herdr-stale-bg|herdr-dead-bg|herdr-unknown-bg)
          printf '──────────────────────────────────────────────────────────────────────────────\n> \n──────────────────────────────────────────────────────────────────────────────\n? for shortcuts              auto · Gemini 4 Neon · high · 1 task(s) · /tasks\n'
          [ "$state" != herdr-stale-bg ] || printf 'agy: launch failed\n$ \n'
          ;;
        herdr-stale-hidden)
          printf 'agy: launch failed\n$ \n'
          ;;
        herdr-unruled-progress)
          printf 'Thought for 2.4s\n> \n? for shortcuts                           auto · Gemini 4 Neon · high\n'
          ;;
        herdr-unruled-bg)
          printf '> \n? for shortcuts              auto · Gemini 4 Neon · high · 1 task(s) · /tasks\n'
          ;;
        bare-ruled-idle)
          printf '──────────────────────────────────────────────────────────────────────────────\n> \n──────────────────────────────────────────────────────────────────────────────\n? for shortcuts                           auto · Gemini 4 Neon · high\n'
          ;;
        idle)
          printf '>\n? for shortcuts                              Gemini 3.8 Flash · low\n'
          ;;
        unsubmitted-prompt)
          printf '──────────────────────────────────────────────────────────────────────────────\n> Thought for 2.4s\n──────────────────────────────────────────────────────────────────────────────\n? for shortcuts                           auto · Gemini 4 Neon · high\n'
          ;;
        errored-before-brief)
          printf 'Got an error: request failed before turn start\n\n──────────────────────────────────────────────────────────────────────────────\n> \n──────────────────────────────────────────────────────────────────────────────\n? for shortcuts                           auto · Gemini 4 Neon · high\n'
          ;;
      esac
    }
    agy_wait_for_working
  )
}

test_agy_herdr_ready_accepts_confirmed_brief_progress_and_background_tasks() {
  local mode id rec out rc
  for mode in herdr-task-panel herdr-task-panel-bare herdr-bg-task herdr-bg-task-only herdr-turn-done herdr-wrote-edited; do
    run_agy_herdr_wait_gate 1 "$mode" \
      || fail "agy readiness gate on herdr rejected confirmed brief progress ($mode)"
  done
  run_agy_herdr_wait_gate 0 dialog herdr-bg-task \
    || fail "agy readiness gate on herdr rejected confirmed brief progress after answering the trust dialog"

  id="agy-herdr-ready-$$"
  rec=$(make_agy_spawn_case herdr-ready "$id")
  read_agy_spawn_record "$rec"
  write_agy_fake_herdr "$FAKEBIN_DIR" "$HOME_DIR"
  : > "$CASE_DIR/herdr-calls.log"
  rc=0
  out=$(FM_FAKE_AGY_LAUNCH_STATE=herdr-bg-task FM_FAKE_HERDR_CALL_LOG="$CASE_DIR/herdr-calls.log" \
    run_agy_spawn "$CASE_DIR" "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id" \
    --model gemini-3.8-flash-low --backend herdr) || rc=$?
  expect_code 0 "$rc" "agy on herdr with confirmed brief progress and backgrounded task should succeed: $out"
  assert_contains "$out" "spawned $id harness=agy" "agy on herdr did not report spawn success: $out"
  assert_not_contains "$(cat "$CASE_DIR/herdr-calls.log")" "pane close" \
    "agy on herdr closed a live healthy pane after brief processing started"
  assert_absent "$CASE_DIR/agy.state.closed" "agy on herdr marked the pane closed"
  pass "fm-spawn: agy on herdr recognizes confirmed brief-processing progress and background tasks"
}

test_agy_herdr_ready_refuses_unstarted_unsubmitted_errored_and_untrusted_prompts() {
  local mode id rec out rc
  for mode in herdr-task-panel-pending bare-ruled-idle idle unsubmitted-prompt errored-before-brief dialog; do
    if run_agy_herdr_wait_gate 1 "$mode" "$mode"; then
      fail "agy readiness gate on herdr falsely accepted $mode"
    fi
  done
  if run_agy_herdr_wait_gate 0 herdr-task-panel; then
    fail "agy readiness gate on herdr accepted brief progress on an unregistered worktree that never showed the trust dialog"
  fi

  id="agy-herdr-refuse-$$"
  rec=$(make_agy_spawn_case herdr-refuse "$id")
  read_agy_spawn_record "$rec"
  write_agy_fake_herdr "$FAKEBIN_DIR" "$HOME_DIR"
  : > "$CASE_DIR/herdr-calls.log"
  rc=0
  out=$(FM_FAKE_AGY_LAUNCH_STATE=bare-ruled-idle FM_FAKE_HERDR_CALL_LOG="$CASE_DIR/herdr-calls.log" \
    run_agy_spawn "$CASE_DIR" "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id" \
    --model gemini-3.8-flash-low --backend herdr) || rc=$?
  [ "$rc" -ne 0 ] || fail "agy on herdr with a bare unstarted prompt should be refused"
  assert_contains "$out" "did not start processing its brief in the pre-trusted worktree" \
    "agy on herdr with a bare unstarted prompt failed without the readiness timeout reason: $out"
  assert_contains "$(cat "$CASE_DIR/herdr-calls.log")" "pane close" \
    "a failed agy readiness gate on herdr did not close its pane"
  pass "fm-spawn: agy on herdr still refuses bare unstarted, unsubmitted, errored, and untrusted prompts"
}

test_agy_herdr_ready_refuses_stale_and_unsupported_frames() {
  local mode id rec out rc
  for mode in herdr-task-panel-stale herdr-dead-task-panel herdr-unknown-task-panel \
    herdr-stale-progress herdr-stale-bg herdr-stale-hidden \
    herdr-dead-progress herdr-dead-bg herdr-unknown-progress herdr-unknown-bg \
    herdr-unruled-progress herdr-unruled-bg; do
    if run_agy_herdr_wait_gate 1 "$mode"; then
      fail "agy readiness accepted stale or unsupported evidence ($mode)"
    fi
  done
  for mode in herdr-stale-hidden herdr-dead-progress herdr-dead-bg; do
    id="agy-$mode-$$"
    rec=$(make_agy_spawn_case "$mode" "$id")
    read_agy_spawn_record "$rec"
    write_agy_fake_herdr "$FAKEBIN_DIR" "$HOME_DIR"
    rc=0
    out=$(FM_FAKE_AGY_LAUNCH_STATE="$mode" run_agy_spawn "$CASE_DIR" "$HOME_DIR" \
      "$PROJ_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id" --model gemini-3.8-flash-low --backend herdr) || rc=$?
    [ "$rc" -ne 0 ] || fail "agy spawn accepted a failed replacement ($mode): $out"
    assert_contains "$out" "did not start processing its brief" "spawn failed before readiness ($mode): $out"
    [ -f "$CASE_DIR/agy.state.closed" ] || fail "failed readiness left its endpoint open ($mode)"
  done
  pass "fm-spawn: agy rejects stale scrollback, returned shells, and unsupported composers"
}

test_agy_unpublished_allocation_is_returned
test_agy_unpublished_work_is_preserved
test_agy_allocation_uses_the_custody_pool
test_agy_ancestry_detects_the_native_command_name
test_agy_ancestry_rejects_unrelated_mentions
test_agy_claims_no_inherited_launcher_marker
test_agy_control_mechanics_are_the_verified_ones
test_agy_busy_tail_needs_the_pinned_status_row
test_agy_busy_signatures_are_harness_scoped
test_agy_composer_reads_its_own_prompt_row_and_idle_footer
test_agy_composer_solarized_blue_glyph_and_auto_mode_placeholder
test_agy_tmux_identity_names_the_agy_process
test_agy_classify_reports_unknown_when_the_marker_scrolls_out
test_agy_tmux_names_the_native_binary_an_agent
test_herdr_done_with_live_registry_stays_live
test_herdr_registered_status_over_a_shell_only_pane_is_stale_not_live
test_herdr_shell_first_with_live_registry_stays_live
test_herdr_lone_unregistered_pane_is_agent_free
test_herdr_malformed_and_failed_reads_stay_unknown
test_agy_launch_carries_the_brief_with_model_effort_and_autonomy
test_agy_effort_xhigh_is_recorded_but_omitted
test_agy_effort_xhigh_and_max_pass_when_help_lists_them
test_agy_unlisted_model_refuses_before_pane_creation
test_agy_unreachable_listing_launches_unvalidated
test_agy_unreachable_listing_without_model_names_the_default
test_agy_empty_listing_refuses_as_signed_out
test_agy_hung_listing_is_cut_off_and_launches
test_agy_zero_model_timeout_is_clamped_to_the_default_bound
test_agy_trust_registers_the_logical_and_resolved_worktree_paths
test_agy_trust_creates_a_missing_store
test_agy_trust_refuses_out_of_scope_paths
test_agy_fresh_worktree_is_pre_trusted_and_launches_without_a_dialog
test_agy_dialog_despite_registration_is_answered_once
test_agy_unregistered_path_ignores_busy_until_the_dialog_is_answered
test_agy_unregistered_path_without_a_dialog_fails_the_spawn
test_agy_pre_trusted_path_that_never_turns_busy_fails_the_spawn
test_agy_readiness_failure_keeps_a_recoverable_record
test_agy_post_publication_failures_keep_records
test_agy_live_guard_always_stops_server
test_agy_missing_treehouse_capability_refuses_before_launch
test_agy_unverified_backend_refuses_before_anything_launches
test_agy_configured_orca_falls_back_to_tmux_without_herdr
test_agy_configured_orca_prefers_herdr_when_available
test_agy_fallback_refuses_when_no_verified_backend_is_available
test_agy_env_backend_refuses_instead_of_falling_back
test_agy_configured_orca_that_is_down_still_falls_back
test_agy_configured_t3code_falls_back_without_its_runtime_check
test_agy_configured_rex_falls_back_without_its_server_check
test_agy_macos_home_without_login_keychain_refuses
test_agy_macos_home_with_legacy_login_keychain_is_accepted
test_agy_missing_binary_refuses_before_pane_creation
test_agy_secondmate_launch_pre_trusts_home_and_records_meta
test_agy_spawn_arms_no_busy_wiring
test_agy_herdr_ready_accepts_confirmed_brief_progress_and_background_tasks
test_agy_herdr_ready_refuses_unstarted_unsubmitted_errored_and_untrusted_prompts
test_agy_herdr_ready_refuses_stale_and_unsupported_frames
