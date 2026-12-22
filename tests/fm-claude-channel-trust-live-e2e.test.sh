#!/usr/bin/env bash
# tests/fm-claude-channel-trust-live-e2e.test.sh - token-free live guard for
# the channel-home registration in bin/fm-claude-trust.sh, against the
# installed Claude Code TUI in a private tmux socket.
#
# Claude asks "Adding a new directory" once per --add-dir directory whose
# repository the selected store never trusted, which is what a launch on
# another signed-in account meets. This guard proves both halves on the real
# binary: without the registration the prompt renders, and the two readers the
# provider-failover launch check uses name it; after the registration the same
# launch reaches an empty composer with no prompt. Both halves run for a home
# that is a primary checkout and for one that is a linked worktree, the two
# shapes a firstmate home takes.
#
# It never submits a prompt and sends no key. Claude runs on a disposable
# config dir with a fake key and an unreachable API URL, so no real Claude
# config is read or written. Runs by default where claude, tmux, jq, and node
# are installed; FM_CLAUDE_CHANNEL_TRUST_LIVE=0 or FM_LIVE=0 turns it off, and
# FM_CLAUDE_CHANNEL_TRUST_LIVE=1 makes an absent tool a failure.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

fm_live_gate default-on FM_CLAUDE_CHANNEL_TRUST_LIVE claude tmux jq node

TMP_ROOT=$(fm_test_tmproot fm-claude-channel-trust-live)
REAL_TMUX=$(command -v tmux)
REAL_CLAUDE=$(command -v claude)
CLAUDE_VERSION=$("$REAL_CLAUDE" --version 2>/dev/null | head -n 1)
SOCKET="fm-channel-trust-live-$$"
TRUST="$ROOT/bin/fm-claude-trust.sh"
LAB_CONFIG="$TMP_ROOT/claude-config"
LAB_KEY="sk-ant-fm-channel-trust-live-guard-not-a-real-key"
PROMPT_RE='Adding a new directory'
# The composer verdict reads tmux by name, so it must reach the private socket.
FAKEBIN=$(fm_fakebin "$TMP_ROOT")
cat > "$FAKEBIN/tmux" <<SH
#!/usr/bin/env bash
exec "$REAL_TMUX" -f /dev/null -L "$SOCKET" "\$@"
SH
chmod +x "$FAKEBIN/tmux"

cleanup_live() {
  "$REAL_TMUX" -L "$SOCKET" kill-server >/dev/null 2>&1 || true
  fm_test_cleanup
}
trap cleanup_live EXIT

mkdir -p "$LAB_CONFIG" "$TMP_ROOT/user" "$TMP_ROOT/home/state/operational-inbox"
jq -n --arg k "${LAB_KEY: -20}" '{hasCompletedOnboarding:true, customApiKeyResponses:{approved:[$k], rejected:[]}}' > "$LAB_CONFIG/.claude.json"
git -C "$TMP_ROOT/home" init -q || fail 'fixture: no home checkout'
fm_git_worktree "$TMP_ROOT/proj" "$TMP_ROOT/wt" fm/channel-trust-live >/dev/null 2>&1 || fail 'fixture: no worktree'
fm_git_worktree "$TMP_ROOT/home-repo" "$TMP_ROOT/home-linked" fm/channel-trust-home >/dev/null 2>&1 || fail 'fixture: no linked-worktree home'
mkdir -p "$TMP_ROOT/home-linked/state/operational-inbox"
WT=$(cd "$TMP_ROOT/wt" && pwd -P)
PROJ=$(cd "$TMP_ROOT/proj" && pwd -P)

HOME_DIR=
trust() { CLAUDE_CONFIG_DIR="$LAB_CONFIG" HOME="$TMP_ROOT/user" FM_HOME="$HOME_DIR" "$TRUST" "$@" >/dev/null 2>&1; }
screen() { "$REAL_TMUX" -L "$SOCKET" capture-pane -p -t "$1" 2>/dev/null; }
lib() { bash -c '. "$1/bin/fm-watchdog-lib.sh"; shift; "$@"' _ "$ROOT" "$@"; }
composer() { PATH="$FAKEBIN:$PATH" bash -c '. "$1/bin/fm-backend.sh"; fm_backend_composer_state tmux "$2"' _ "$ROOT" "$1"; }
# launch <session>: a worker-shaped start in the trusted worktree, granted one
# directory inside the home, exactly as bin/fm-spawn.sh grants its channels.
launch() {
  "$REAL_TMUX" -f /dev/null -L "$SOCKET" new-session -d -s "$1" -x 160 -y 45 -c "$WT" \
    env -u CLAUDE_CODE_OAUTH_TOKEN CLAUDE_CONFIG_DIR="$LAB_CONFIG" ANTHROPIC_API_KEY="$LAB_KEY" ANTHROPIC_BASE_URL=http://127.0.0.1:9 \
    CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 "$REAL_CLAUDE" --add-dir "$HOME_DIR/state/operational-inbox" ||
    fail "claude $CLAUDE_VERSION: could not start in a private tmux socket"
  "$REAL_TMUX" -L "$SOCKET" list-panes -t "$1" -F '#{pane_id}' | head -n 1
}
# settle <pane>: wait for the add-directory prompt or an empty composer, and
# print which one the launch reached.
settle() {
  local pane=$1 i
  for i in $(seq 1 120); do
    if screen "$pane" | grep -Fq "$PROMPT_RE"; then printf 'prompt\n'; return 0; fi
    if [ "$(composer "$pane")" = empty ]; then printf 'composer\n'; return 0; fi
    sleep 1
  done
  printf 'neither\n'
}

HOME_DIR=$(cd "$TMP_ROOT/home" && pwd -P)
trust "$WT" "$PROJ" || fail 'fixture: the worktree could not be trusted in the disposable store'

# check_home <label> <home>: both halves for one home shape.
check_home() {
  local label=$1 T reached SCR dialog verdict
  HOME_DIR=$(cd "$2" && pwd -P)
  # 1. A store that never saw the home stops the launch on the prompt, and the
  #    launch check's readers see a prompt there rather than a ready session.
  T=$(launch "$label-unregistered")
  reached=$(settle "$T")
  [ "$reached" = prompt ] ||
    fail "claude $CLAUDE_VERSION ($label home): a launch granted a directory in an untrusted repository reached '$reached', not the add-directory prompt, so this guard no longer exercises what the registration prevents; last screen: $(screen "$T" | tail -n 6)"
  sleep 2
  SCR=$(screen "$T")
  dialog=$(lib fm_wd_pane_dialog "$SCR" claude) || dialog=
  verdict=$(printf '%s\n' "$SCR" | bash "$ROOT/bin/fm-permission-prompt.sh" classify --harness claude 2>/dev/null) || verdict=
  [ -n "$dialog$verdict" ] ||
    fail "claude $CLAUDE_VERSION ($label home): neither fm_wd_pane_dialog nor fm-permission-prompt.sh names the add-directory prompt, so provider failover would report a session stopped on it as switched"
  pass "claude $CLAUDE_VERSION ($label home): the add-directory prompt renders for an untrusted repository and reads as a waiting prompt (${dialog:-none}, ${verdict:-none})"
  "$REAL_TMUX" -L "$SOCKET" kill-session -t "$label-unregistered" >/dev/null 2>&1 || true

  # 2. With the home registered in that store, the same launch reaches its
  #    composer and never shows the prompt.
  trust --channel-home "$HOME_DIR" || fail "the $label home could not be registered in the disposable store"
  T=$(launch "$label-registered")
  reached=$(settle "$T")
  [ "$reached" = composer ] ||
    fail "claude $CLAUDE_VERSION ($label home): with the home registered the launch reached '$reached', not an empty composer; last screen: $(screen "$T" | tail -n 6)"
  sleep 2
  screen "$T" | grep -Fq "$PROMPT_RE" &&
    fail "claude $CLAUDE_VERSION ($label home): the add-directory prompt rendered after the home was registered"
  pass "claude $CLAUDE_VERSION ($label home): a launch granted a directory in a registered home reaches its composer with no add-directory prompt"
  "$REAL_TMUX" -L "$SOCKET" kill-session -t "$label-registered" >/dev/null 2>&1 || true
}
check_home primary-checkout "$TMP_ROOT/home"
check_home linked-worktree "$TMP_ROOT/home-linked"

printf '# checked the channel-home registration against %s\n' "$CLAUDE_VERSION"
