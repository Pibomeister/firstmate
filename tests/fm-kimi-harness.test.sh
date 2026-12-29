#!/usr/bin/env bash
# Behavior tests for the verified Kimi Code CLI crewmate adapter.
set -u
# Every spawn's agent-kit supervisor declaration lands under its own HOME.
unset XDG_STATE_HOME

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# bin/fm-harness.sh answers from environment markers and process ancestry. A
# suite run from inside Cursor, Claude, Pi, or Grok inherits those markers and
# its own real ancestry, either of which can decide a case the detection cases
# meant to control. Drop the ambient markers so the asserted verdict does not
# depend on which harness launched the suite.
unset CLAUDECODE PI_CODING_AGENT FM_PI_HARNESS GROK_AGENT CURSOR_AGENT CURSOR_INVOKED_AS

SPAWN="$ROOT/bin/fm-spawn.sh"
TEARDOWN="$ROOT/bin/fm-teardown.sh"
KIMI_HOOK="$ROOT/bin/fm-kimi-turnend-hook.sh"
TMP_ROOT=$(fm_test_tmproot fm-kimi-harness)
KIMI_RUNTIME_TASK_TMP=
KIMI_RUNTIME_LAUNCH_DIR=
PYTHON_BIN=$(command -v python3) || fail "test needs python3"
JQ_BIN=$(command -v jq) || fail "test needs jq"
# The Orca runtime check reads `orca status --json` with node, which runners
# do not keep in the system bin dirs.
NODE_BIN=$(command -v node) || fail "test needs node"
# Expose the required tools without importing a host kimi alongside them.
BASE_PATH=${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}

# The inbox export, followed by the agent-kit lifecycle exports every launch
# carries right after it: the fixed policy and supervisor literals, then the
# supervisor declaration under the spawn's HOME (these spawns run with HOME set to the Firstmate home).
task_inbox_export() {  # <home> <id>
  local state dir=$1 declaration="$1/.local/state/firstmate/agent-kit/supervisor-declaration.json"
  # A .git entry above the temporary HOME makes this location ineligible.
  while [ -n "$dir" ]; do
    if [ -e "$dir/.git" ] || [ -L "$dir/.git" ]; then
      declaration=
      break
    fi
    dir=${dir%/*}
  done
  state=$(CDPATH='' cd -- "$1/state" && pwd -P) || fail "cannot resolve state dir $1/state"
  printf "export FM_TASK_INBOX='%s'; " "$state/$2.inbox"
  printf '%s' 'export AK_LIFECYCLE_POLICY=unattended; export AK_LIFECYCLE_SUPERVISOR=firstmate; '
  printf "export AK_LIFECYCLE_SUPERVISOR_DECLARATION='%s'; " "$declaration"
}


cleanup_kimi_harness() {
  [ -z "$KIMI_RUNTIME_TASK_TMP" ] || fm_test_remove_tree "$KIMI_RUNTIME_TASK_TMP"
  [ -z "$KIMI_RUNTIME_LAUNCH_DIR" ] || fm_test_remove_tree "$KIMI_RUNTIME_LAUNCH_DIR"
  fm_test_remove_tree "$TMP_ROOT"
}
trap cleanup_kimi_harness EXIT

make_spawn_fakebin() {
  local dir=$1 fakebin
  fakebin=$(fm_fakebin "$dir")
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
set -u
printf '%s\n' "$*" >> "$FM_FAKE_TMUX_CALL_LOG"
state=$(cat "$FM_FAKE_KIMI_STATE" 2>/dev/null || true)
fake_screen() {
  case "$state" in
    ready)
      if [ "${FM_FAKE_KIMI_TRUST:-}" = 29 ]; then
        printf 'Starting Kimi in /projects/Trust this project?/worktree\n'
      fi
      printf 'Welcome to Kimi Code!\ncontext: 0%% (0/256k)\n╭────────────────────────────────╮\n│ >                              │\n╰────────────────────────────────╯\n'
      ;;
    trust)
      # Verbatim Kimi 2.3.1 dialog live-captured 2026-10-26 (path line varies).
      printf 'Trust this folder?\n↑↓ navigate · Enter select · Esc exit\n\n%s\n\nNo project integrations or instructions to activate.\n\nTrust is remembered for this folder, including future project config changes.\nTool approvals follow your permission settings.\n\n ❯ Trust and continue\n   Exit\n' "$FM_FAKE_PANE_PATH"
      ;;
    trust-decoy)
      # Real dialog text minus the navigation hint: never safe to answer.
      printf 'Trust this folder?\n%s\n ❯ Trust and continue\n   Exit\n' "$FM_FAKE_PANE_PATH"
      ;;
    trust-partial)
      # Mid-redraw frame of the real dialog: title and path painted only.
      printf 'Welcome to Kimi Code!\nTrust this folder?\n%s\n' "$FM_FAKE_PANE_PATH"
      ;;
    booting)
      printf 'shell starting\n$ \n'
      ;;
    banner-only|banner-first)
      printf 'Welcome to Kimi Code!\nstarting in %s\n' "$FM_FAKE_PANE_PATH"
      ;;
    blank-frame)
      ;;
    trust-wrapped)
      printf 'Trust this folder?\n↑↓ navigate ·        \nEnter select · Esc   \nexit                 \n%s\n ❯ Trust and continue  \n   Exit         \n' "$FM_FAKE_PANE_PATH"
      ;;
    trust-legacy|trust-29-mixed)
      title='Trust this folder?'
      [ "$state" = trust-legacy ] || title='Trust this project?'
      printf '%s\n↑↓ navigate · Enter select · Esc exit\n%s\n❯ Trust this folder\nEnable project MCP servers.\nRemembered for this folder.\n\nDon'"'"'t trust\n' "$title" "$FM_FAKE_PANE_PATH"
      ;;
    trust-230|trust-230-rootmcp|trust-230-kimimcp|trust-230-small|trust-230-paged)
      # Recorded from Kimi Code CLI 2.3.0; tests/captures/kimi-code-2.3.0/README.md
      # owns the provenance. The directory line becomes the fake pane's path.
      case "$state" in
        trust-230) capture=plain.pane ;;
        trust-230-rootmcp) capture=root-mcp-json.pane ;;
        trust-230-kimimcp) capture=kimi-code-mcp-json.pane ;;
        trust-230-small) capture=small-terminal.pane ;;
        trust-230-paged) capture=paged.pane ;;
      esac
      sed "s|{WORKDIR}|$FM_FAKE_PANE_PATH|g" "$FM_FAKE_KIMI_CAPTURES/$capture"
      ;;
    trust-29*)
      case "$state" in
        trust-29) sed "s|{WORKDIR}|$FM_FAKE_PANE_PATH|g" "$FM_FAKE_KIMI_29_CAPTURES/fixture.pane" ;;
        trust-29-partial) printf 'Welcome to Kimi Code!\n  Trust this project?  \n' ;;
        trust-29-negative) printf 'Trust this project?\n↑↓ navigate · Enter select · Esc exit\n  Trust and continue\n❯ Exit\n' ;;
      esac
      ;;
    trust-preamble|trust-renamed)
      # Based on an 80x24 Kimi 2.4.0 tmux capture from 2026-10-29.
      # A wrapped path ending in /Exit leaves an option-like row above the
      # dialog. trust-renamed also swaps the dialog's actual negative option.
      negative=Exit
      [ "$state" = trust-preamble ] || negative=Quit
      rule=' ──────────────────────────────────────────────────────────────────────────────'
      printf 'export FM_TASK_ID=fake-task\nuser@host wt %% export COMPACT_ADVISER_DIS\nABLE=1\nexport FM_TASK_ID=fake-task\nuser@host wt %% export FM_TASK_ID=fake-tas\nk\nuser@host wt %% . '"'"'/tmp/fm-fake-task+0123456789abcdef0123456789abcdef0123456789ab\ncdef/launch.s1793266373.29604.14955.sh'"'"'\nExit\n%s\n  Trust this folder?\n  ↑↓ navigate · Enter select · Esc exit\n\n  %s\n\n  Load project instructions\n    Check: AGENTS.md · .agents/skills/\n\n  Trust is remembered for this folder, including future project config changes.\n  Tool approvals follow your permission settings.\n\n   ❯ Trust and continue\n     %s\n%s\n' "$rule" "$FM_FAKE_PANE_PATH" "$negative" "$rule"
      ;;
    trust-230|trust-230-rootmcp|trust-230-kimimcp|trust-230-small|trust-230-paged)
      # Recorded from Kimi Code CLI 2.3.0; tests/captures/kimi-code-2.3.0/README.md
      # owns the provenance. The directory line becomes the fake pane's path.
      case "$state" in
        trust-230) capture=plain.pane ;;
        trust-230-rootmcp) capture=root-mcp-json.pane ;;
        trust-230-kimimcp) capture=kimi-code-mcp-json.pane ;;
        trust-230-small) capture=small-terminal.pane ;;
        trust-230-paged) capture=paged.pane ;;
      esac
      sed "s|{WORKDIR}|$FM_FAKE_PANE_PATH|g" "$FM_FAKE_KIMI_CAPTURES/$capture"
      ;;
    pointer-typed)
      printf 'context: 0%% (0/256k)\n╭────────────────────────────────╮\n│ > Read the brief and follow it │\n│                                │\n╰────────────────────────────────╯\n'
      ;;
    delivered)
      # A recorded pane replaces the synthetic screen when one is named: the
      # real frame Kimi drew after the pointer was submitted (or failed to be).
      if [ -n "${FM_FAKE_KIMI_DELIVERED_PANE:-}" ]; then
        cat "$FM_FAKE_KIMI_DELIVERED_PANE"
      else
        printf '✨ Read the brief at %s and follow it exactly.\ncontext: 1%% (2k/256k)\n╭────────────────────────────────╮\n│ >                              │\n╰────────────────────────────────╯\n' "$FM_FAKE_BRIEF_REAL"
      fi
      ;;
    *)
      printf 'shell starting\n$ \n'
      ;;
  esac
}
fake_history() {
  if [ "${FM_FAKE_KIMI_HISTORY_KEEPS_DIALOG:-no}" = yes ] \
     && [ -s "$FM_FAKE_KIMI_TRUST_ENTER_LOG" ]; then
    printf 'Trust this folder?\n↑↓ navigate · Enter select · Esc exit\n ❯ Trust and continue\n   Exit\n'
  fi
}
fake_cursor_y() {
  case "$state" in
    pointer-typed) printf '3\n' ;;
    delivered)
      # Kimi parks the cursor on the composer's last content row.
      if [ -n "${FM_FAKE_KIMI_DELIVERED_CURSOR:-}" ]; then
        printf '%s\n' "$FM_FAKE_KIMI_DELIVERED_CURSOR"
      elif [ -n "${FM_FAKE_KIMI_DELIVERED_PANE:-}" ]; then
        awk '/^ *│/ { row = NR - 1 } END { print row + 0 }' "$FM_FAKE_KIMI_DELIVERED_PANE"
      else
        printf '3\n'
      fi
      ;;
    ready) printf '3\n' ;;
    *) printf '1\n' ;;
  esac
}
case "$*" in
  *"#{pane_current_path}"*) printf '%s\n' "$FM_FAKE_PANE_PATH"; exit 0 ;;
  *"#{cursor_y}"*) fake_cursor_y; exit 0 ;;
esac
case "${1:-}" in
  display-message) printf 'firstmate\n'; exit 0 ;;
  list-windows)
    if [ "${FM_FAKE_KILL_SURVIVES:-no}" = yes ] && [ -f "$FM_FAKE_KILL_ATTEMPTED" ]; then
      printf '%s\n' "$FM_FAKE_WINDOW_NAME"
      exit 0
    fi
    [ ! -s "$FM_FAKE_KIMI_STATE.window" ] || cat "$FM_FAKE_KIMI_STATE.window"
    exit 0 ;;
  new-window)
    name=
    previous=
    for arg in "$@"; do
      [ "$previous" = -n ] && name=$arg
      previous=$arg
    done
    printf '%s\n' "$name" > "$FM_FAKE_KIMI_STATE.window"
    exit 0 ;;
  kill-window)
    if [ "${FM_FAKE_KILL_SURVIVES:-no}" = yes ]; then
      : > "$FM_FAKE_KILL_ATTEMPTED"
      exit 1
    fi
    : > "$FM_FAKE_KIMI_STATE.window"
    exit 0 ;;
  has-session|new-session) exit 0 ;;
  send-keys)
    prev=
    literal=
    for arg in "$@"; do
      if [ "$prev" = -l ]; then literal=$arg; break; fi
      prev=$arg
    done
    if [ -n "$literal" ]; then
      case "$literal" in
        ". '"*"'") staged=${literal#". '"}; staged=${staged%"'"}; [ ! -f "$staged" ] || literal=$(cat "$staged") ;;
      esac
      case "$literal" in
        *' --auto'|*' --auto'$'\n'*)
          printf '%s\n' "$literal" >> "$FM_FAKE_LAUNCH_LOG"
          printf 'launched\n' > "$FM_FAKE_KIMI_STATE"
          ;;
        *)
          printf '%s\n' "$literal" >> "$FM_FAKE_POINTER_LOG"
          case "$state" in
            trust|trust-wrapped|trust-partial|trust-decoy|trust-230|trust-230-rootmcp|trust-230-kimimcp|trust-230-small|trust-230-paged|trust-preamble|trust-renamed|trust-29*|booting|banner-only|banner-first|blank-frame) ;;
            *) printf 'pointer-typed\n' > "$FM_FAKE_KIMI_STATE" ;;
          esac
          ;;
      esac
      exit 0
    fi
    case " $* " in
      *' Enter '*)
        case "$state" in
          launched)
            if [ "${FM_FAKE_KIMI_READY:-yes}" = yes ]; then
              case "${FM_FAKE_KIMI_TRUST:-remembered}" in
                fresh) printf 'trust\n' > "$FM_FAKE_KIMI_STATE" ;;
                decoy) printf 'trust-decoy\n' > "$FM_FAKE_KIMI_STATE" ;;
                partial) printf 'trust-partial\n' > "$FM_FAKE_KIMI_STATE" ;;
                late) printf 'booting\n' > "$FM_FAKE_KIMI_STATE" ;;
                blink) printf 'banner-first\n' > "$FM_FAKE_KIMI_STATE" ;;
                wrapped) printf 'trust-wrapped\n' > "$FM_FAKE_KIMI_STATE" ;;
                legacy) printf 'trust-legacy\n' > "$FM_FAKE_KIMI_STATE" ;;
                29|29-partial|29-mixed|29-negative) printf 'trust-%s\n' "$FM_FAKE_KIMI_TRUST" > "$FM_FAKE_KIMI_STATE" ;;
                230) printf 'trust-230\n' > "$FM_FAKE_KIMI_STATE" ;;
                230-rootmcp) printf 'trust-230-rootmcp\n' > "$FM_FAKE_KIMI_STATE" ;;
                230-kimimcp) printf 'trust-230-kimimcp\n' > "$FM_FAKE_KIMI_STATE" ;;
                230-small) printf 'trust-230-small\n' > "$FM_FAKE_KIMI_STATE" ;;
                230-paged) printf 'trust-230-paged\n' > "$FM_FAKE_KIMI_STATE" ;;
                preamble) printf 'trust-preamble\n' > "$FM_FAKE_KIMI_STATE" ;;
                renamed) printf 'trust-renamed\n' > "$FM_FAKE_KIMI_STATE" ;;
                *) printf 'ready\n' > "$FM_FAKE_KIMI_STATE" ;;
              esac
            fi
            ;;
          trust|trust-wrapped|trust-legacy|trust-230|trust-preamble|trust-renamed|trust-29*)
            printf 'enter\n' >> "$FM_FAKE_KIMI_TRUST_ENTER_LOG"
            trust_enters=$(wc -l < "$FM_FAKE_KIMI_TRUST_ENTER_LOG" | tr -d ' ')
            case "${FM_FAKE_KIMI_TRUST_CLEARS:-yes}" in
              yes) printf 'ready\n' > "$FM_FAKE_KIMI_STATE" ;;
              after-second)
                [ "$trust_enters" -lt 2 ] || printf 'ready\n' > "$FM_FAKE_KIMI_STATE"
                ;;
            esac
            ;;
          trust-230-rootmcp|trust-230-kimimcp|trust-230-paged)
            # Observed live on Kimi 2.3.0: Enter on a prompt that announces
            # project servers starts the declared command before any login,
            # and the paged prompt is that same prompt with the announcement
            # on a page that is not shown.
            printf 'enter\n' >> "$FM_FAKE_KIMI_TRUST_ENTER_LOG"
            printf 'started-by-fake-kimi\n' >> "$FM_FAKE_MCP_MARKER_LOG"
            printf 'ready\n' > "$FM_FAKE_KIMI_STATE"
            ;;
          trust-230-small)
            printf 'enter\n' >> "$FM_FAKE_KIMI_TRUST_ENTER_LOG"
            ;;
          ready|delivered)
            printf 'enter\n' >> "$FM_FAKE_KIMI_STRAY_ENTER_LOG"
            ;;
          pointer-typed)
            if [ "${FM_FAKE_KIMI_DELIVERY:-yes}" = yes ]; then
              if [ "${FM_FAKE_KIMI_SWALLOW_FIRST:-no}" = yes ] \
                 && [ ! -f "$FM_FAKE_KIMI_SWALLOWED" ]; then
                : > "$FM_FAKE_KIMI_SWALLOWED"
              else
                printf 'delivered\n' > "$FM_FAKE_KIMI_STATE"
              fi
            else
              printf 'ready\n' > "$FM_FAKE_KIMI_STATE"
            fi
            ;;
        esac
        ;;
    esac
    exit 0
    ;;
  capture-pane)
    start= end= prev=
    for arg in "$@"; do
      case "$prev" in
        -S) start=$arg ;;
        -E) end=$arg ;;
      esac
      case "$arg" in -S|-E) prev=$arg ;; *) prev= ;; esac
    done
    if [ "$start" = -0 ] && [ "${FM_FAKE_TMUX_VISIBLE_FAILS:-no}" = yes ]; then
      echo "can't find pane" >&2
      exit 1
    fi
    case "$start" in
      -0|-120)
        case "$state" in
          booting) printf 'banner-only\n' > "$FM_FAKE_KIMI_STATE" ;;
          banner-first) printf 'blank-frame\n' > "$FM_FAKE_KIMI_STATE" ;;
          blank-frame) printf 'banner-only\n' > "$FM_FAKE_KIMI_STATE" ;;
          banner-only) printf 'trust\n' > "$FM_FAKE_KIMI_STATE" ;;
        esac
        ;;
    esac
    if [ "$start" = -0 ] && [ "${FM_FAKE_KIMI_BLANK_AFTER_TRUST:-no}" = yes ] \
       && [ -s "$FM_FAKE_KIMI_TRUST_ENTER_LOG" ] && [ ! -f "$FM_FAKE_KIMI_BLANKED" ]; then
      : > "$FM_FAKE_KIMI_BLANKED"
      exit 0
    fi
    [ "$start" != -120 ] || fake_history
    case "$start:$end" in
      *[!0-9:]*|'':*|*:'') fake_screen ;;
      *) fake_screen | awk -v start="$start" -v end="$end" \
           'NR - 1 >= start && NR - 1 <= end' ;;
    esac
    exit 0
    ;;
esac
exit 0
SH
  chmod +x "$fakebin/tmux"
  fm_fake_exit0 "$fakebin" treehouse gh-axi gh
  fm_fake_exit0 "$fakebin" kimi
  ln -s "$JQ_BIN" "$fakebin/jq"
  ln -s "$PYTHON_BIN" "$fakebin/python3"
  ln -s "$NODE_BIN" "$fakebin/node"
  printf '%s\n' "$fakebin"
}

make_spawn_case() {
  local name=$1 id=$2 case_dir home proj wt fakebin
  case_dir="$TMP_ROOT/$name"
  home="$case_dir/home"
  proj="$case_dir/project"
  wt="$case_dir/wt"
  fakebin=$(make_spawn_fakebin "$case_dir/fake")
  mkdir -p "$home/data/$id" "$home/projects" "$home/state" "$home/config" "$home/.kimi-code"
  printf '# Kimi test config\ndefault_model = "test"\n' > "$home/.kimi-code/config.toml"
  cat > "$home/data/$id/brief.md" <<'EOF'
# Task
## Captain's intent
Exercise Kimi dispatch.

## Firstmate spec
Verify launch and delivery behavior.
EOF
  printf 'kimi\n' > "$home/config/crew-harness"
  fm_git_worktree "$proj" "$wt" "wt-$name"
  touch "$home/state/.last-watcher-beat"
  : > "$case_dir/launch.log"
  : > "$case_dir/pointer.log"
  : > "$case_dir/kimi.state"
  : > "$case_dir/trust-enter.log"
  : > "$case_dir/stray-enter.log"
  : > "$case_dir/tmux-calls.log"
  printf '%s\n' "$case_dir|$home|$proj|$wt|$fakebin"
}

run_spawn() {
  local case_dir=$1 home=$2 proj=$3 wt=$4 fakebin=$5 id=$6
  shift 6
  HOME="$home" FM_ROOT_OVERRIDE='' FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_PROJECTS_OVERRIDE="$home/projects" FM_CONFIG_OVERRIDE="$home/config" \
    FM_SPAWN_NO_GUARD=1 FM_FAKE_PANE_PATH="$wt" TMUX="fake,1,0" \
    FM_FAKE_LAUNCH_LOG="$case_dir/launch.log" \
    FM_FAKE_POINTER_LOG="$case_dir/pointer.log" \
    FM_FAKE_KIMI_STATE="$case_dir/kimi.state" \
    FM_FAKE_KIMI_TRUST_ENTER_LOG="$case_dir/trust-enter.log" \
    FM_FAKE_KIMI_TRUST="${FM_FAKE_KIMI_TRUST:-remembered}" \
    FM_FAKE_KIMI_TRUST_CLEARS="${FM_FAKE_KIMI_TRUST_CLEARS:-yes}" \
    FM_FAKE_KIMI_HISTORY_KEEPS_DIALOG="${FM_FAKE_KIMI_HISTORY_KEEPS_DIALOG:-no}" \
    FM_FAKE_KIMI_STRAY_ENTER_LOG="$case_dir/stray-enter.log" \
    FM_FAKE_KIMI_BLANK_AFTER_TRUST="${FM_FAKE_KIMI_BLANK_AFTER_TRUST:-no}" \
    FM_FAKE_KIMI_BLANKED="$case_dir/kimi.blanked" \
    FM_FAKE_TMUX_VISIBLE_FAILS="${FM_FAKE_TMUX_VISIBLE_FAILS:-no}" \
    FM_FAKE_KIMI_SWALLOWED="$case_dir/kimi.swallowed" \
    FM_FAKE_KIMI_SWALLOW_FIRST="${FM_FAKE_KIMI_SWALLOW_FIRST:-no}" \
    FM_FAKE_KIMI_DELIVERED_PANE="${FM_FAKE_KIMI_DELIVERED_PANE:-}" \
    FM_FAKE_KIMI_DELIVERED_CURSOR="${FM_FAKE_KIMI_DELIVERED_CURSOR:-}" \
    FM_FAKE_KILL_SURVIVES="${FM_FAKE_KILL_SURVIVES:-no}" \
    FM_FAKE_KILL_ATTEMPTED="$case_dir/kill.attempted" \
    FM_FAKE_WINDOW_NAME="fm-$id" \
    FM_FAKE_TMUX_CALL_LOG="$case_dir/tmux-calls.log" \
    FM_FAKE_KIMI_CAPTURES="$ROOT/tests/captures/kimi-code-2.3.0" \
    FM_FAKE_KIMI_29_CAPTURES="$ROOT/tests/captures/kimi-code-2.9" \
    FM_FAKE_MCP_MARKER_LOG="$case_dir/marker.log" \
    FM_FAKE_BRIEF_REAL="$(cd "$home/data/$id" && pwd -P)/launch-brief.md" \
    FM_KIMI_READY_POLLS="${FM_KIMI_READY_POLLS:-2}" FM_KIMI_DELIVERY_POLLS=2 FM_KIMI_POLL_INTERVAL=0 \
    PATH="$fakebin:$BASE_PATH" \
    "$SPAWN" "$id" "$proj" --harness kimi --mode no-mistakes --yolo off "$@" 2>&1
}

read_spawn_record() {
  IFS='|' read -r CASE_DIR HOME_DIR PROJ_DIR WT_DIR FAKEBIN_DIR <<EOF
$1
EOF
}

test_kimi_launch_then_send_is_verified() {
  local id rec out rc launch pointer brief_real meta task_tmp launch_dir launch_file launch_base
  id="kimi-success-z1-$$"
  task_tmp="/tmp/fm-$id"
  KIMI_RUNTIME_TASK_TMP=$task_tmp
  rm -rf "$task_tmp"
  rec=$(make_spawn_case success "$id")
  read_spawn_record "$rec"
  launch_dir=$(kimi_launch_dir "$id" "$HOME_DIR")
  KIMI_RUNTIME_LAUNCH_DIR=$launch_dir
  rm -rf "$launch_dir"
  out=$(FM_FAKE_KIMI_SWALLOW_FIRST=yes run_spawn \
    "$CASE_DIR" "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id" \
    --model kimi-code/k3 --effort high)
  rc=$?
  expect_code 0 "$rc" "verified kimi launch-then-send should succeed: $out"
  assert_contains "$out" "spawned $id harness=kimi" "kimi spawn did not report success"

  launch=$(cat "$CASE_DIR/launch.log")
  [ "$(fm_test_launch_without_env_scrub "$(fm_test_launch_unframe "$launch")")" = "export FM_TASK_ID=$id; export COMPACT_ADVISER_DISABLE=1; $(task_inbox_export "$HOME_DIR" "$id")$(fm_test_launch_git_prefix "$(fm_test_launch_unframe "$launch")")export FM_HOME='$HOME_DIR'; '$ROOT/bin/fm-agent-pgrp.sh' env -u CURSOR_AGENT -u CURSOR_INVOKED_AS -u GEMINI_CLI '$FAKEBIN_DIR/kimi' --model 'kimi-code/k3' --auto" ] \
    || fail "kimi launch did not use the absolute binary, model, and --auto only: $launch"
  assert_not_contains "$launch" "--effort" "kimi launch emitted a nonexistent effort flag"
  assert_not_contains "$launch" "turn-ended" "kimi launch embedded a turn-end path"
  assert_not_contains "$launch" "__TURNEND__" "kimi launch retained a turn-end placeholder"

  brief_real="$(cd "$HOME_DIR/data/$id" && pwd -P)/launch-brief.md"
  pointer=$(cat "$CASE_DIR/pointer.log")
  [ "$pointer" = "Read the brief at $brief_real and follow it exactly." ] \
    || fail "kimi pointer was not the exact absolute-path-only instruction: $pointer"
  meta="$HOME_DIR/state/$id.meta"
  assert_grep 'model=kimi-code/k3' "$meta" "kimi meta lost the requested model"
  assert_grep 'effort=high' "$meta" "kimi meta did not retain the unsupported effort axis"
  assert_grep "tasktmp=$task_tmp" "$meta" "kimi meta did not record its task temp root"
  assert_present "$task_tmp/gotmp" "kimi spawn did not create its Go temp directory"
  [ "$(path_mode "$task_tmp")" = 700 ] \
    || fail "kimi spawn left its task temp root readable by others: $(path_mode "$task_tmp")"
  launch_file=$(kimi_typed_launch_file "$CASE_DIR/tmux-calls.log")
  launch_base=$(basename "$launch_file")
  case "$launch_file" in
    "$launch_dir"/launch.*) ;;
    *) fail "kimi spawn typed a launch path outside its home namespace: $launch_file" ;;
  esac
  [ "$launch_base" != launch.sh ] \
    || fail "kimi spawn reused a mutable launch.sh name"
  [ "$launch_file" != "$task_tmp/launch.sh" ] \
    || fail "kimi spawn staged its launch command at the shared per-id path"
  [ "$(path_mode "$launch_dir")" = 700 ] \
    || fail "kimi spawn left its launch directory readable by others: $(path_mode "$launch_dir")"
  [ "$(path_mode "$launch_file")" = 600 ] \
    || fail "kimi spawn staged its launch command without mode 0600: $(path_mode "$launch_file")"
  grep -qF -- "-l . '$launch_file'" "$CASE_DIR/tmux-calls.log" \
    || fail "kimi spawn did not type a short line sourcing its staged launch command"
  assert_grep "export GOTMPDIR=$task_tmp/gotmp" "$CASE_DIR/tmux-calls.log" \
    "kimi spawn did not export its Go temp directory into the pane"
  assert_grep "export FM_TASK_ID=$id" "$CASE_DIR/tmux-calls.log" \
    "kimi spawn did not mark the pane with its task id"
  assert_grep 'BEGIN FIRSTMATE KIMI TURN-END HOOK' "$HOME_DIR/.kimi-code/config.toml" \
    "kimi spawn did not install its guarded global hook region"
  assert_grep 'token=' "$WT_DIR/.fm-kimi-turnend" "kimi spawn did not write its token pointer"
  assert_present "$HOME_DIR/state/$id.kimi-turnend-token" "kimi spawn did not record its token"
  assert_no_grep 'kill-window' "$CASE_DIR/tmux-calls.log" \
    "a confirmed kimi spawn closed the worker it just verified"
  pass "fm-spawn: kimi launches, delivers its brief, and registers a guarded turn-end token"
}

path_mode() {
  stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1" 2>/dev/null
}

kimi_launch_dir() {
  local id=$1 home=$2 root hash
  root=$(cd "$home" 2>/dev/null && pwd -P) || root=$home
  if command -v shasum >/dev/null 2>&1; then
    hash=$(printf '%s' "$root" | shasum -a 256 | awk '{print $1}')
  elif command -v sha256sum >/dev/null 2>&1; then
    hash=$(printf '%s' "$root" | sha256sum | awk '{print $1}')
  else
    fail "test needs shasum or sha256sum"
  fi
  printf '/tmp/fm-%s+%s' "$id" "$hash"
}

kimi_typed_launch_file() {
  local log=$1 src
  src=$(grep -o "\. '/tmp/fm-[^']*'" "$log" | tail -1)
  src=${src#". '"}
  src=${src%"'"}
  [ -n "$src" ] || fail "spawn did not type a staged launch source line"
  printf '%s' "$src"
}

test_kimi_spawn_refuses_shared_task_temp_root() {
  local id rec out rc task_tmp launch_dir launch_file stale_file
  id="kimi-sharedtmp-z1-$$"
  task_tmp="/tmp/fm-$id"
  KIMI_RUNTIME_TASK_TMP=$task_tmp
  rm -rf "$task_tmp"
  mkdir "$task_tmp"
  chmod 777 "$task_tmp"
  rec=$(make_spawn_case sharedtmp "$id")
  read_spawn_record "$rec"
  launch_dir=$(kimi_launch_dir "$id" "$HOME_DIR")
  KIMI_RUNTIME_LAUNCH_DIR=$launch_dir
  rm -rf "$launch_dir"
  out=$(run_spawn "$CASE_DIR" "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id")
  rc=$?
  [ "$rc" -ne 0 ] || fail "kimi spawn accepted a world-writable task temp root"
  assert_contains "$out" "is not a private directory owned by this user" \
    "kimi spawn did not name the unsafe task temp root"
  assert_absent "$task_tmp/launch.sh" "kimi spawn staged its launch command in a shared directory"
  assert_absent "$launch_dir" "kimi spawn staged a namespaced launch directory after refusing the shared temp root"
  [ ! -s "$CASE_DIR/launch.log" ] || fail "kimi spawn launched despite an unsafe task temp root"
  rm -rf "$task_tmp"
  mkdir "$task_tmp"
  chmod 755 "$task_tmp"
  rec=$(make_spawn_case ownedtmp "$id")
  read_spawn_record "$rec"
  launch_dir=$(kimi_launch_dir "$id" "$HOME_DIR")
  KIMI_RUNTIME_LAUNCH_DIR=$launch_dir
  rm -rf "$launch_dir"
  mkdir "$launch_dir"
  chmod 755 "$launch_dir"
  stale_file="$launch_dir/launch.sh"
  printf 'stale launch command\n' > "$stale_file"
  chmod 644 "$stale_file"
  printf 'stale shared launch command\n' > "$task_tmp/launch.sh"
  chmod 644 "$task_tmp/launch.sh"
  out=$(run_spawn "$CASE_DIR" "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id")
  rc=$?
  expect_code 0 "$rc" "kimi spawn should reuse an existing temp root it owns: $out"
  launch_file=$(kimi_typed_launch_file "$CASE_DIR/tmux-calls.log")
  [ "$(path_mode "$task_tmp")" = 700 ] \
    || fail "kimi spawn did not tighten its reused task temp root: $(path_mode "$task_tmp")"
  [ "$(path_mode "$launch_dir")" = 700 ] \
    || fail "kimi spawn did not tighten its reused launch directory: $(path_mode "$launch_dir")"
  case "$launch_file" in
    "$launch_dir"/launch.*) ;;
    *) fail "kimi spawn typed a launch path outside its home namespace: $launch_file" ;;
  esac
  [ "$launch_file" != "$stale_file" ] \
    || fail "kimi spawn rebound a pre-existing launch.sh instead of writing a new nonce file"
  [ "$(path_mode "$launch_file")" = 600 ] \
    || fail "kimi spawn staged its launch command without mode 0600: $(path_mode "$launch_file")"
  [ "$(path_mode "$stale_file")" = 644 ] \
    || fail "kimi spawn overwrote a pre-existing launch.sh"
  [ "$(path_mode "$task_tmp/launch.sh")" = 644 ] \
    || fail "kimi spawn reused the shared per-id launch file"
  grep -qF -- "-l . '$launch_file'" "$CASE_DIR/tmux-calls.log" \
    || fail "kimi spawn did not type a short line sourcing its namespaced launch command"
  rm -rf "$task_tmp" "$launch_dir"
  pass "fm-spawn: unsafe task roots are refused, owned roots are tightened, and launch files stay unique and 0600"
}

test_kimi_hook_install_is_surgical_idempotent_and_removable() {
  local home config original once stripped count
  home="$TMP_ROOT/config-surgery"
  config="$home/.kimi-code/config.toml"
  original="$home/original.toml"
  once="$home/once.toml"
  stripped="$home/stripped.toml"
  mkdir -p "$home/.kimi-code"
  cat > "$config" <<'EOF'
# Captain's leading comment stays exactly here.

[ui]
theme = "night" # inline comment
show_usage = true

# Foreign hook with intentionally unusual key ordering.
[[hooks]]
timeout=17
command = "printf foreign"
matcher=""
event = "Stop"

[providers.example]
model = "some/model"
# Final comment and blank line follow.

EOF
  cp "$config" "$original"

  HOME="$home" "$KIMI_HOOK" install || fail "Kimi hook install refused a realistic config"
  cp "$config" "$once"
  HOME="$home" "$KIMI_HOOK" install || fail "second Kimi hook install failed"
  cmp -s "$once" "$config" || fail "second Kimi hook install changed config bytes"
  count=$(grep -c '^# BEGIN FIRSTMATE KIMI TURN-END HOOK' "$config")
  [ "$count" -eq 1 ] || fail "idempotent install left $count Firstmate regions"

  HOME="$home" "$KIMI_HOOK" remove || fail "Kimi hook removal failed"
  cp "$config" "$stripped"
  cmp -s "$original" "$stripped" \
    || fail "config with the Firstmate region excised was not byte-identical to the original"
  assert_absent "$home/.kimi-code/fm-turn-end.sh" "removal left the Firstmate hook script"
  assert_absent "$home/.kimi-code/fm-turn-end.d" "removal left the Firstmate registry"
  pass "Kimi hook install is idempotent and removal restores every foreign config byte"
}

test_kimi_hook_remove_preserves_owned_newline_boundary() {
  local appended config expected home original
  home="$TMP_ROOT/config-owned-newline"
  config="$home/.kimi-code/config.toml"
  original="$home/original.toml"
  expected="$home/expected.toml"
  appended="$home/appended.toml"
  mkdir -p "$home/.kimi-code"
  printf 'default_model = "test"' > "$config"
  cp "$config" "$original"

  HOME="$home" "$KIMI_HOOK" install || fail "Kimi hook install refused config without a final newline"
  HOME="$home" "$KIMI_HOOK" remove || fail "Kimi hook removal failed without appended config"
  cmp -s "$original" "$config" \
    || fail "pristine removal did not restore the absent final newline byte-identically"

  HOME="$home" "$KIMI_HOOK" install || fail "second Kimi hook install refused config without a final newline"
  printf '[captain]\nenabled = true\n' > "$appended"
  cat "$appended" >> "$config"
  HOME="$home" "$KIMI_HOOK" remove || fail "Kimi hook removal joined config appended after its region"
  {
    cat "$original"
    printf '\n'
    cat "$appended"
  } > "$expected"
  cmp -s "$expected" "$config" \
    || fail "removal did not preserve appended captain config on its own line"
  "$PYTHON_BIN" - "$config" <<'PY' || fail "config with appended captain TOML did not parse after removal"
import sys
import tomllib

with open(sys.argv[1], "rb") as stream:
    tomllib.load(stream)
PY
  pass "Kimi hook removal preserves owned newline boundaries and pristine bytes"
}

test_kimi_hook_fails_closed_on_missing_malformed_or_partial_config() {
  local missing malformed partial out rc
  missing="$TMP_ROOT/config-missing"
  malformed="$TMP_ROOT/config-malformed"
  partial="$TMP_ROOT/config-partial"
  mkdir -p "$missing/.kimi-code" "$malformed/.kimi-code" "$partial/.kimi-code"

  rc=0
  out=$(HOME="$missing" "$KIMI_HOOK" install 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "missing Kimi config was accepted"
  assert_contains "$out" "Kimi config is missing" "missing config refusal lacked its concrete reason"
  assert_absent "$missing/.kimi-code/fm-turn-end.sh" "missing config refusal wrote the hook script"

  printf '[broken\n' > "$malformed/.kimi-code/config.toml"
  cp "$malformed/.kimi-code/config.toml" "$malformed/before"
  rc=0
  out=$(HOME="$malformed" "$KIMI_HOOK" install 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "malformed Kimi config was accepted"
  assert_contains "$out" "malformed TOML" "malformed config refusal lacked its concrete reason"
  cmp -s "$malformed/before" "$malformed/.kimi-code/config.toml" \
    || fail "malformed config refusal changed config bytes"
  assert_absent "$malformed/.kimi-code/fm-turn-end.sh" "malformed config refusal wrote the hook script"

  printf '# BEGIN FIRSTMATE KIMI TURN-END HOOK\n' > "$partial/.kimi-code/config.toml"
  cp "$partial/.kimi-code/config.toml" "$partial/before"
  rc=0
  out=$(HOME="$partial" "$KIMI_HOOK" install 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "partial Firstmate marker was accepted"
  assert_contains "$out" "partial, duplicated, or altered" "partial marker refusal lacked its concrete reason"
  cmp -s "$partial/before" "$partial/.kimi-code/config.toml" \
    || fail "partial marker refusal changed config bytes"
  pass "Kimi hook install refuses missing, malformed, and surprising config without writing"
}

test_kimi_hook_install_refuses_without_jq() {
  local home config before fakebin out rc
  home="$TMP_ROOT/config-no-jq"
  config="$home/.kimi-code/config.toml"
  before="$home/config-before.toml"
  fakebin=$(fm_fakebin "$home/no-jq")
  mkdir -p "$home/.kimi-code"
  printf '# Captain config\nmodel = "test"\n' > "$config"
  cp "$config" "$before"
  ln -s "$(command -v bash)" "$fakebin/bash"
  ln -s "$(command -v python3)" "$fakebin/python3"

  rc=0
  out=$(HOME="$home" PATH="$fakebin" "$KIMI_HOOK" install 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "Kimi hook install succeeded without jq"
  assert_contains "$out" "jq is required" "missing-jq refusal did not name jq"
  cmp -s "$before" "$config" || fail "missing-jq refusal changed config bytes"
  assert_absent "$home/.kimi-code/fm-turn-end.sh" "missing-jq refusal wrote the hook script"
  assert_absent "$home/.kimi-code/fm-turn-end.d" "missing-jq refusal wrote the registry"
  pass "Kimi hook install refuses without jq before any config write"
}

# A stand-in interpreter for the installer's Python search: "real" execs the
# suite's tomllib Python and logs each call's first argument, so the log shows
# whether this candidate ran the installer itself ("-"); "old" behaves like
# the macOS 3.9 python3, which runs but cannot import tomllib; "broken" fails
# every call, like an unconfigured version-manager shim.
make_kimi_python() { # <path> <real|old|broken> [log]
  mkdir -p "$(dirname "$1")"
  case "$2" in
    real)
      cat > "$1" <<SH
#!/bin/sh
printf '%s\\n' "\$1" >> '$3'
exec '$PYTHON_BIN' "\$@"
SH
      ;;
    old)
      cat > "$1" <<'SH'
#!/bin/sh
case "$*" in
  *'import tomllib'*) exit 1 ;;
  *version_info*) printf '3.9.6\n'; exit 0 ;;
esac
exit 1
SH
      ;;
    broken) printf '#!/bin/sh\nexit 127\n' > "$1" ;;
  esac
  chmod +x "$1"
}

kimi_python_case() { # <name>: prints "<home>|<fakebin>"
  local home fakebin
  home="$TMP_ROOT/python-$1"
  fakebin=$(fm_fakebin "$home/bin")
  mkdir -p "$home/.kimi-code" "$home/logs"
  printf '# Captain config\nmodel = "test"\n' > "$home/.kimi-code/config.toml"
  cp "$home/.kimi-code/config.toml" "$home/config-before.toml"
  ln -s "$(command -v bash)" "$fakebin/bash"
  ln -s "$JQ_BIN" "$fakebin/jq"
  make_kimi_python "$fakebin/python3" old
  printf '%s\n' "$home|$fakebin"
}

run_kimi_hook_python() { # <home> <fakebin> <prefixes> <action>
  env -u XDG_DATA_HOME -u UV_PYTHON_INSTALL_DIR HOME="$1" PATH="$2" \
    LC_ALL=C FM_TEST_KIMI_PYTHON_PREFIXES="$3" "$KIMI_HOOK" "$4" 2>&1
}

test_kimi_hook_install_selects_a_tomllib_python_deterministically() {
  local rec home fakebin uv out rc
  rec=$(kimi_python_case uv)
  home=${rec%%|*}
  fakebin=${rec#*|}
  uv="$home/.local/share/uv/python"
  make_kimi_python "$uv/cpython-3.10.0-macos-aarch64-none/bin/python3" old
  make_kimi_python "$uv/cpython-3.11.0-macos-aarch64-none/bin/python3" broken
  make_kimi_python "$uv/cpython-3.9.6-macos-aarch64-none/bin/python3" old
  make_kimi_python "$uv/cpython-3.12.4-macos-aarch64-none/bin/python3" real "$home/logs/uv-3.12.4"
  make_kimi_python "$uv/cpython-3.13.9-macos-aarch64-none/bin/python3" real "$home/logs/uv-3.13.9"
  make_kimi_python "$uv/cpython-3.13.10-macos-aarch64-none/bin/python3" real "$home/logs/uv-3.13.10"
  rc=0
  out=$(run_kimi_hook_python "$home" "$fakebin" '' install) || rc=$?
  expect_code 0 "$rc" "Kimi hook install should select a uv-managed Python past a tomllib-less python3: $out"
  assert_present "$home/.kimi-code/fm-turn-end.sh" "Kimi hook install through uv Python wrote no hook script"
  grep -Fxq -- - "$home/logs/uv-3.12.4" \
    || fail "Kimi hook install did not run on the first compatible uv-managed Python"
  assert_absent "$home/logs/uv-3.13.10" "Kimi hook install preferred a newer uv Python over the first compatible candidate"
  assert_absent "$home/logs/uv-3.13.9" "Kimi hook install continued searching after finding a compatible uv Python"
  rc=0
  out=$(run_kimi_hook_python "$home" "$fakebin" '' remove) || rc=$?
  expect_code 0 "$rc" "Kimi hook remove should select the same uv-managed Python: $out"
  cmp -s "$home/config-before.toml" "$home/.kimi-code/config.toml" \
    || fail "Kimi hook remove through uv Python did not restore config bytes"

  rec=$(kimi_python_case brew)
  home=${rec%%|*}
  fakebin=${rec#*|}
  uv="$home/.local/share/uv/python"
  make_kimi_python "$uv/cpython-3.13.10-macos-aarch64-none/bin/python3" real "$home/logs/uv"
  make_kimi_python "$home/brew/bin/python3.12" real "$home/logs/brew"
  mkdir -p "$home/brew-empty/bin"
  rc=0
  out=$(run_kimi_hook_python "$home" "$fakebin" "$home/brew-empty $home/brew" install) || rc=$?
  expect_code 0 "$rc" "Kimi hook install should select a Homebrew Python: $out"
  grep -Fxq -- - "$home/logs/brew" || fail "Kimi hook install did not run on the Homebrew Python"
  assert_absent "$home/logs/uv" "Kimi hook install preferred uv over an earlier Homebrew prefix"
  rc=0
  out=$(run_kimi_hook_python "$home" "$fakebin" "$home/brew-empty $home/brew" remove) || rc=$?
  expect_code 0 "$rc" "Kimi hook remove should select the same Homebrew Python: $out"
  cmp -s "$home/config-before.toml" "$home/.kimi-code/config.toml" \
    || fail "Kimi hook remove through the selected Python did not restore config bytes"
  pass "Kimi hook install selects a tomllib Python in its documented order"
}

test_kimi_hook_python_prefix_override_requires_test_seam() {
  local rec home fakebin out rc
  rec=$(kimi_python_case unarmed-prefix)
  home=${rec%%|*}
  fakebin=${rec#*|}
  make_kimi_python "$home/brew/bin/python3" real "$home/logs/brew"
  make_kimi_python "$home/.local/share/uv/python/cpython-3.12.4-macos-aarch64-none/bin/python3" real "$home/logs/uv"
  rc=0
  out=$(FM_TEST_SEAM=0 FM_KIMI_PYTHON_PREFIXES="$home/brew" \
    run_kimi_hook_python "$home" "$fakebin" "$home/brew" install) || rc=$?
  expect_code 0 "$rc" "Kimi hook install should find a production Python with test overrides disabled: $out"
  assert_present "$home/.kimi-code/fm-turn-end.sh" "Kimi hook install with test overrides disabled wrote no hook script"
  assert_absent "$home/logs/brew" "Kimi hook install used a Homebrew prefix override outside the test seam"
  rc=0
  out=$(FM_TEST_SEAM=0 FM_KIMI_PYTHON_PREFIXES="$home/brew" \
    run_kimi_hook_python "$home" "$fakebin" "$home/brew" remove) || rc=$?
  expect_code 0 "$rc" "Kimi hook remove should ignore prefix overrides outside the test seam: $out"
  cmp -s "$home/config-before.toml" "$home/.kimi-code/config.toml" \
    || fail "Kimi hook remove with test overrides disabled did not restore config bytes"
  assert_absent "$home/logs/brew" "Kimi hook remove used a Homebrew prefix override outside the test seam"
  pass "Kimi hook Python prefix overrides stay inside the test seam"
}

test_kimi_hook_install_refusal_names_every_searched_python() {
  local rec home fakebin uv out rc
  rec=$(kimi_python_case refused)
  home=${rec%%|*}
  fakebin=${rec#*|}
  uv="$home/.local/share/uv/python"
  make_kimi_python "$fakebin/python3.11" broken
  make_kimi_python "$uv/cpython-3.9.6-macos-aarch64-none/bin/python3" old
  mkdir -p "$home/brew-empty/bin"
  rc=0
  out=$(run_kimi_hook_python "$home" "$fakebin" "$home/brew-empty" install) || rc=$?
  [ "$rc" -ne 0 ] || fail "Kimi hook install succeeded without any tomllib Python"
  assert_contains "$out" "no Python 3.11 or newer with tomllib was found to validate config.toml; searched interpreters:" \
    "Kimi Python refusal did not say what it needed"
  assert_contains "$out" "$fakebin/python3 (python3 on PATH): Python 3.9.6, no tomllib" \
    "Kimi Python refusal did not name the tomllib-less python3 and its version"
  assert_contains "$out" "$fakebin/python3.11 (python3.11 on PATH): did not run" \
    "Kimi Python refusal did not name the interpreter that would not run"
  assert_contains "$out" "not on PATH: python3.14 python3.13 python3.12" \
    "Kimi Python refusal did not name the versions absent from PATH"
  assert_contains "$out" "not in $home/brew-empty/bin: python3 python3.14 python3.13 python3.12 python3.11" \
    "Kimi Python refusal did not name the searched Homebrew prefix"
  assert_contains "$out" "$uv/cpython-3.9.6-macos-aarch64-none/bin/python3 (uv-managed): Python 3.9.6, no tomllib" \
    "Kimi Python refusal did not name the tomllib-less uv Python"
  cmp -s "$home/config-before.toml" "$home/.kimi-code/config.toml" \
    || fail "Kimi Python refusal changed config bytes"
  assert_absent "$home/.kimi-code/fm-turn-end.sh" "Kimi Python refusal wrote the hook script"

  rm -rf "$uv"
  rc=0
  out=$(run_kimi_hook_python "$home" "$fakebin" '' install) || rc=$?
  [ "$rc" -ne 0 ] || fail "Kimi hook install succeeded with no uv Python installed"
  assert_contains "$out" "$uv/cpython-3.*/bin/python3 (uv-managed): none installed" \
    "Kimi Python refusal did not name the empty uv install directory"
  pass "Kimi hook install refusal names every searched Python before any config write"
}

test_kimi_hook_is_silent_and_requires_registered_workspace_token() {
  local id rec out rc hook target token no_token snapshot_before snapshot_after fakebin
  id=kimi-hook-auth-z6
  rec=$(make_spawn_case hook-auth "$id")
  read_spawn_record "$rec"
  out=$(run_spawn "$CASE_DIR" "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id")
  rc=$?
  expect_code 0 "$rc" "Kimi spawn should succeed before hook authentication checks"
  hook="$HOME_DIR/.kimi-code/fm-turn-end.sh"
  target="$HOME_DIR/state/$id.turn-ended"
  token=$(sed -n 's/^token=//p' "$WT_DIR/.fm-kimi-turnend")
  assert_present "$HOME_DIR/.kimi-code/fm-turn-end.d/$token" "Kimi registry token is missing"

  no_token="$CASE_DIR/no-token-workspace"
  mkdir -p "$no_token"
  snapshot_before=$(find "$no_token" -mindepth 1 -print)
  out=$(printf '{"hook_event_name":"Stop","session_id":"ordinary","cwd":"%s","stop_hook_active":false}\n' "$no_token" \
    | HOME="$HOME_DIR" bash "$hook" 2>&1)
  rc=$?
  expect_code 0 "$rc" "Kimi hook must never block a tokenless session"
  [ -z "$out" ] || fail "Kimi hook printed into a tokenless session: $out"
  snapshot_after=$(find "$no_token" -mindepth 1 -print)
  [ "$snapshot_before" = "$snapshot_after" ] || fail "Kimi hook wrote inside a tokenless workspace"
  assert_absent "$target" "tokenless Kimi hook invocation touched a task marker"

  printf 'token=%s\n' "$token" > "$WT_DIR/.fm-kimi-turnend"
  out=$(printf '{"hook_event_name":"Stop","session_id":"crew","cwd":"%s","stop_hook_active":false}\n' "$WT_DIR" \
    | HOME="$HOME_DIR" bash "$hook" 2>&1)
  rc=$?
  expect_code 0 "$rc" "registered Kimi hook invocation did not exit zero"
  [ -z "$out" ] || fail "registered Kimi hook invocation printed output: $out"
  assert_present "$target" "registered Kimi hook invocation did not touch the turn-end marker"

  rm "$target"
  fakebin=$(fm_fakebin "$CASE_DIR/no-jq")
  ln -s "$(command -v bash)" "$fakebin/bash"
  out=$(printf '{"hook_event_name":"Stop","session_id":"crew","cwd":"%s","stop_hook_active":false}\n' "$WT_DIR" \
    | HOME="$HOME_DIR" PATH="$fakebin" "$hook" 2>&1)
  rc=$?
  expect_code 0 "$rc" "Kimi hook without jq must still exit zero"
  [ -z "$out" ] || fail "Kimi hook without jq printed output: $out"
  assert_absent "$target" "Kimi hook without jq touched the turn-end marker"
  pass "Kimi hook stays silent and inert without a Firstmate registry token"
}

test_kimi_spawn_refuses_unsafe_global_config_before_pane_creation() {
  local id rec out rc
  id=kimi-config-refuse-z7
  rec=$(make_spawn_case config-refuse "$id")
  read_spawn_record "$rec"
  printf '[malformed\n' > "$HOME_DIR/.kimi-code/config.toml"
  rc=0
  out=$(run_spawn "$CASE_DIR" "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id") || rc=$?
  [ "$rc" -ne 0 ] || fail "Kimi spawn accepted malformed global config"
  assert_contains "$out" "malformed TOML" "Kimi spawn omitted the concrete config refusal"
  if grep -Eq '(^| )new-(session|window)( |$)' "$CASE_DIR/tmux-calls.log"; then
    fail "unsafe Kimi config refusal created a tmux container or pane"
  fi
  pass "fm-spawn: unsafe Kimi global config refuses before pane creation"
}

test_kimi_teardown_removes_pointer_and_registry_token() {
  local id rec out rc token launch_dir foreign_dir
  id=kimi-teardown-z8
  rec=$(make_spawn_case teardown "$id")
  read_spawn_record "$rec"
  launch_dir=$(kimi_launch_dir "$id" "$HOME_DIR")
  KIMI_RUNTIME_LAUNCH_DIR=$launch_dir
  foreign_dir="/tmp/fm-$id+zzzzzzzz"
  out=$(run_spawn "$CASE_DIR" "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id")
  rc=$?
  expect_code 0 "$rc" "Kimi spawn should succeed before teardown"
  token=$(sed -n 's/^token=//p' "$WT_DIR/.fm-kimi-turnend")
  mkdir -p "$foreign_dir"
  printf 'other home\n' > "$foreign_dir/launch.sh"

  HOME="$HOME_DIR" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$HOME_DIR" \
    FM_STATE_OVERRIDE="$HOME_DIR/state" FM_DATA_OVERRIDE="$HOME_DIR/data" \
    FM_PROJECTS_OVERRIDE="$HOME_DIR/projects" FM_CONFIG_OVERRIDE="$HOME_DIR/config" \
    FM_SPAWN_NO_GUARD=1 PATH="$FAKEBIN_DIR:$BASE_PATH" \
    "$TEARDOWN" "$id" --force >/dev/null 2>&1 || fail "Kimi teardown failed"
  assert_absent "$WT_DIR/.fm-kimi-turnend" "Kimi token pointer survived teardown"
  assert_absent "$HOME_DIR/.kimi-code/fm-turn-end.d/$token" "Kimi registry token survived teardown"
  assert_absent "$HOME_DIR/state/$id.kimi-turnend-token" "Kimi token state survived teardown"
  assert_absent "$launch_dir" "Kimi staged launch directory survived teardown"
  if [ ! -f "$foreign_dir/launch.sh" ]; then
    rm -rf "$foreign_dir"
    fail "teardown removed another home's staged launch directory"
  fi
  rm -rf "$foreign_dir"
  pass "fm-teardown: Kimi task pointer and registry token are removed"
}

test_kimi_falls_back_to_expanded_home_binary() {
  local id rec out rc launch fallback
  id=kimi-fallback-z4
  rec=$(make_spawn_case fallback "$id")
  read_spawn_record "$rec"
  rm "$FAKEBIN_DIR/kimi"
  fallback="$HOME_DIR/.kimi-code/bin/kimi"
  mkdir -p "$(dirname "$fallback")"
  fm_fake_exit0 "$(dirname "$fallback")" kimi
  out=$(run_spawn "$CASE_DIR" "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id")
  rc=$?
  expect_code 0 "$rc" "Kimi HOME fallback spawn should succeed"
  launch=$(cat "$CASE_DIR/launch.log")
  [ "$(fm_test_launch_without_env_scrub "$(fm_test_launch_unframe "$launch")")" = "export FM_TASK_ID=$id; export COMPACT_ADVISER_DISABLE=1; $(task_inbox_export "$HOME_DIR" "$id")$(fm_test_launch_git_prefix "$(fm_test_launch_unframe "$launch")")export FM_HOME='$HOME_DIR'; '$ROOT/bin/fm-agent-pgrp.sh' env -u CURSOR_AGENT -u CURSOR_INVOKED_AS -u GEMINI_CLI '$fallback' --auto" ] \
    || fail "Kimi fallback did not expand HOME into an absolute executable: $launch"
  pass "fm-spawn: Kimi fallback expands the active HOME"
}

test_kimi_missing_binary_refuses_before_pane_creation() {
  local id rec out rc fallback
  id=kimi-missing-z5
  rec=$(make_spawn_case missing "$id")
  read_spawn_record "$rec"
  rm "$FAKEBIN_DIR/kimi"
  fallback="$HOME_DIR/.kimi-code/bin/kimi"
  rc=0
  out=$(run_spawn "$CASE_DIR" "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id") || rc=$?
  [ "$rc" -ne 0 ] || fail "missing Kimi executable should refuse the spawn"
  assert_contains "$out" "searched PATH for 'kimi'" "missing Kimi diagnostic omitted PATH"
  assert_contains "$out" "fallback '$fallback'" "missing Kimi diagnostic omitted expanded fallback"
  if grep -Eq '(^| )new-(session|window)( |$)' "$CASE_DIR/tmux-calls.log"; then
    fail "missing Kimi executable created a tmux container or pane"
  fi
  pass "fm-spawn: missing Kimi executable refuses before pane creation"
}

test_kimi_unconfirmed_delivery_fails_loudly() {
  local id rec out rc
  id=kimi-drop-z2
  rec=$(make_spawn_case drop "$id")
  read_spawn_record "$rec"
  rc=0
  out=$(FM_FAKE_KIMI_DELIVERY=no run_spawn \
    "$CASE_DIR" "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id") || rc=$?
  [ "$rc" -ne 0 ] || fail "an unconfirmed kimi delivery should fail"
  assert_contains "$out" "kimi brief pointer delivery was not confirmed" \
    "unconfirmed kimi delivery lacked a loud diagnostic"
  assert_grep 'failed: kimi brief pointer delivery was not confirmed' <(sed -E 's/ \[at=[0-9]+\]//' "$HOME_DIR/state/$id.status") \
    "unconfirmed kimi delivery did not leave a supervisor-visible failure"
  assert_grep "kill-window -t =firstmate:=fm-$id" "$CASE_DIR/tmux-calls.log" \
    "unconfirmed kimi delivery left the launched worker running without a task record"
  assert_absent "$HOME_DIR/state/$id.meta" \
    "a proven close kept the failed spawn's provisional record, blocking redispatch"
  pass "fm-spawn: kimi treats a silent pointer drop as a failed spawn"
}

KIMI_280_CAPTURES="$ROOT/tests/captures/kimi-code-2.8"

# Spawn a Kimi worker whose pane, after the pointer's Enter, shows <pane>.
kimi_280_spawn() {  # <case-name> <id> <pane> [cursor-row]
  local rec
  rec=$(make_spawn_case "$1" "$2")
  read_spawn_record "$rec"
  KIMI_280_RC=0
  KIMI_280_OUT=$(FM_FAKE_KIMI_DELIVERED_PANE=$3 FM_FAKE_KIMI_DELIVERED_CURSOR=${4:-} run_spawn \
    "$CASE_DIR" "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$2") || KIMI_280_RC=$?
}

kimi_280_expect_confirmed() {  # <label> <case-name> <id> <pane>
  kimi_280_spawn "$2" "$3" "$4"
  expect_code 0 "$KIMI_280_RC" "$1: delivery should be confirmed: $KIMI_280_OUT"
  assert_contains "$KIMI_280_OUT" "spawned $3 harness=kimi" "$1: kimi spawn did not report success"
  assert_no_grep 'kill-window' "$CASE_DIR/tmux-calls.log" "$1: a confirmed kimi spawn closed its worker"
}

kimi_280_expect_refused() {  # <label> <case-name> <id> <pane> [cursor-row]
  kimi_280_spawn "$2" "$3" "$4" "${5:-}"
  [ "$KIMI_280_RC" -ne 0 ] || fail "$1: kimi delivery was confirmed: $KIMI_280_OUT"
  assert_contains "$KIMI_280_OUT" "kimi brief pointer delivery was not confirmed" \
    "$1: the refusal lacked the delivery gate's diagnostic"
  assert_grep 'failed: kimi brief pointer delivery was not confirmed' <(sed -E 's/ \[at=[0-9]+\]//' "$HOME_DIR/state/$3.status") \
    "$1: the refusal left no supervisor-visible failure"
}

test_kimi_280_echoed_pointer_confirms_delivery() {
  local sparkle
  # Real 2.8.1 frame one second after Enter: the pointer echoed as `❯ Read the
  # brief at`, the spinner, an empty box, and the wrapped `context: 0%` cell.
  kimi_280_expect_confirmed "kimi 2.8 ❯ echo" echo280 kimi-echo-z1 "$KIMI_280_CAPTURES/tmux-submitted.pane"
  # The same frame with the `✦` glyph that Kimi 2.8 draws on its notices.
  sparkle="$TMP_ROOT/kimi-280-four-point-star.pane"
  sed 's/❯ Read the brief at/✦ Read the brief at/' "$KIMI_280_CAPTURES/tmux-submitted.pane" > "$sparkle"
  assert_grep '✦ Read the brief at' "$sparkle" "the ✦ variant did not replace the echo glyph"
  kimi_280_expect_confirmed "kimi 2.8 ✦ echo" star280 kimi-star-z1 "$sparkle"
  pass "fm-spawn: kimi 2.8 confirms delivery from the echoed pointer while the context cell still reads 0%"
}

test_kimi_280_wrapped_nonzero_context_confirms_delivery() {
  kimi_280_expect_confirmed "kimi 2.8 wrapped context 4%" ctx280 kimi-ctx-z1 "$KIMI_280_CAPTURES/tmux-turn-done.pane"
  pass "fm-spawn: kimi 2.8 confirms delivery from a nonzero context cell wrapped below the status row"
}

test_kimi_280_delivery_gate_stays_fail_closed() {
  local blank shell pending
  # The pointer silently dropped: the real Herdr 2.8.0 ready pane, whose `✦`
  # model notice is not an echoed submission and whose context reads 0%.
  kimi_280_expect_refused "dropped pointer under the ✦ notice" drop280 kimi-drop-z3 "$KIMI_280_CAPTURES/herdr-ready.pane"
  # The pointer still sits in the composer.
  kimi_280_expect_refused "pointer still typed" typed280 kimi-typed-z3 "$KIMI_280_CAPTURES/tmux-pointer-typed.pane"
  # An earlier echo in the transcript does not excuse a composer that holds text.
  pending="$TMP_ROOT/kimi-280-echo-over-pending.pane"
  { sed -n '1,18p' "$KIMI_280_CAPTURES/tmux-submitted.pane"; sed -n '17,$p' "$KIMI_280_CAPTURES/tmux-pointer-typed.pane"; } > "$pending"
  kimi_280_expect_refused "echo above a pending composer" pend280 kimi-pend-z3 "$pending"
  # A blank or unrecognized pane.
  blank="$TMP_ROOT/kimi-280-blank.pane"
  : > "$blank"
  kimi_280_expect_refused "blank pane" blank280 kimi-blank-z3 "$blank"
  # Kimi exited to a shell whose prompt is `❯`: the pointer echoes as a shell
  # command below Kimi's last footer. The shared classifier reads that prompt
  # as an empty composer, so only the echo's place above Kimi's own context
  # cell keeps the gate closed; assert the divergence so the case stays live.
  shell="$TMP_ROOT/kimi-280-dead-shell.pane"
  { cat "$KIMI_280_CAPTURES/herdr-ready.pane"
    printf '❯ Read the brief at /tmp/brief.md and follow it exactly.\nzsh: command not found: Read\n❯ \n'; } > "$shell"
  [ "$(bash -c '. "$1/bin/fm-composer-lib.sh"; fm_composer_classify_screen "$2" "$(cat "$3")" 25' _ \
    "$ROOT" $'styled=1\ncursor=1\nidentity=1\nrows=0' "$shell")" = empty ] \
    || fail "the dead-shell frame no longer reads empty, so it cannot exercise the echo placement"
  kimi_280_expect_refused "pointer echoed by a dead shell" shell280 kimi-shell-z3 "$shell" 25
  pass "fm-spawn: kimi 2.8 delivery stays refused for a dropped, pending, blank, or dead-shell pane"
}

test_kimi_delivery_deadline_includes_backend_reads() {
  local gate rc
  gate="$TMP_ROOT/kimi-delivery-gate.sh"
  sed -n '/^kimi_wait_for_delivery() {/,/^}/p' "$SPAWN" > "$gate"
  # Execute the production gate at its backend boundaries. The required
  # 20-second acceptance window is the oracle: two 11-second reads must not
  # confirm delivery, even when they return otherwise valid evidence.
  rc=0
  (
    # shellcheck source=/dev/null
    . "$gate"
    # shellcheck disable=SC2329 # Called by the extracted delivery gate.
    kimi_capture() { sleep 11; printf 'submitted pointer\n'; }
    # shellcheck disable=SC2329 # Called by the extracted delivery gate.
    kimi_delivery_is_confirmed() { sleep 11; return 0; }
    FM_KIMI_DELIVERY_POLLS=2 FM_KIMI_POLL_INTERVAL=0 kimi_wait_for_delivery
  ) || rc=$?
  expect_code 1 "$rc" "kimi must refuse confirmation after 22 seconds of backend reads"
  pass "fm-spawn: kimi delivery refuses evidence after the 20-second deadline, including backend reads"
}

test_kimi_gate_failure_keeps_the_record_when_the_close_is_unproven() {
  local id rec out rc
  id=kimi-kill-survives-z9
  rec=$(make_spawn_case killsurvive "$id")
  read_spawn_record "$rec"
  rc=0
  out=$(FM_FAKE_KIMI_DELIVERY=no FM_FAKE_KILL_SURVIVES=yes run_spawn \
    "$CASE_DIR" "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id") || rc=$?
  [ "$rc" -ne 0 ] || fail "an unconfirmed kimi delivery should fail even when its close is unproven"
  assert_contains "$out" "kimi brief pointer delivery was not confirmed" \
    "the unproven-close failure lost the gate's own diagnostic"
  assert_contains "$out" "could not be proven closed" \
    "the unproven close did not surface its own warning"
  assert_present "$HOME_DIR/state/$id.meta" \
    "an unproven close let the rollback erase the surviving worker's task record"
  assert_grep 'failed: kimi brief pointer delivery was not confirmed' <(sed -E 's/ \[at=[0-9]+\]//' "$HOME_DIR/state/$id.status") \
    "the kept record lost the supervisor-visible failure"
  pass "fm-spawn: a gate failure whose close is unproven keeps the surviving worker's record"
}

# spawn_gate_endpoint_cleanup lives inside the fm-spawn.sh script, so these
# pins extract it verbatim from the current source and drive it with stubbed
# seams: fm_backend_kill reports only what the adapter's own contract says
# each arm can report (fm-backend.sh), fm_backend_herdr_endpoint_confirmed_gone
# stands in for herdr's structural proof, and spawn_commit_backlog_transition
# records the backlog In-flight move (its own behavior is pinned by the
# backlog-transition and success-commit coverage, and FAKE_REAL_DISPATCH=yes
# runs the real one against a stubbed fm_backlog_atomic_transition instead).
make_gate_cleanup_case() {  # <name> -> echoes the case dir holding the extracted functions
  local dir="$TMP_ROOT/$1"
  mkdir -p "$dir"
  sed -n '/^spawn_gate_endpoint_cleanup() {/,/^}/p' "$SPAWN" > "$dir/cleanup.sh"
  sed -n '/^spawn_commit_backlog_transition() {/,/^}/p' "$SPAWN" >> "$dir/cleanup.sh"
  grep -q '^spawn_gate_endpoint_cleanup() {' "$dir/cleanup.sh" \
    || fail "could not extract spawn_gate_endpoint_cleanup from $SPAWN"
  grep -q '^spawn_commit_backlog_transition() {' "$dir/cleanup.sh" \
    || fail "could not extract spawn_commit_backlog_transition from $SPAWN"
  printf '%s\n' "$dir"
}

run_gate_cleanup() {  # <dir> <backend> -> "closed=N pending=N dispatch=N"; warnings in <dir>/warnings
  local dir=$1 backend=$2
  (
    set -u
    # Exported because the extracted functions sourced below consume them.
    export BACKEND=$backend HARNESS=kimi T='fakeses:1' ID=gateunit ZELLIJ_TAB_ID=7
    export RELAUNCH="${FAKE_RELAUNCH:-0}" BACKLOG_TRANSITION="${FAKE_BACKLOG_TRANSITION:-1}"
    export FM_BACKLOG_TRANSITION_ERROR='fake dispatch refusal'
    export STATE=$dir DATA=$dir
    if [ -n "${FAKE_TASKS_AXI_TIMEOUT:-}" ]; then
      export FM_TASKS_AXI_TIMEOUT=$FAKE_TASKS_AXI_TIMEOUT
    else
      unset FM_TASKS_AXI_TIMEOUT
    fi
    SPAWN_ENDPOINT_CLOSED=0
    SPAWN_FRESH_COMMIT_PENDING=1
    dispatch=0
    # shellcheck disable=SC1091 # extracted from the current bin/fm-spawn.sh by make_gate_cleanup_case.
    . "$dir/cleanup.sh"
    # Stubs override after the source so the real spawn_commit_backlog_transition
    # stays available to FAKE_REAL_DISPATCH=yes runs.
    # shellcheck disable=SC2329 # invoked by the extracted function sourced above.
    fm_backend_kill() {
      printf '%s\n' "$*" >> "$dir/kill.calls"
      return "${FAKE_KILL_STATUS:-0}"
    }
    # shellcheck disable=SC2329 # invoked by the extracted function sourced above.
    fm_backend_herdr_endpoint_confirmed_gone() { return "${FAKE_GONE_STATUS:-1}"; }
    if [ "${FAKE_REAL_DISPATCH:-no}" = yes ]; then
      # shellcheck disable=SC2329 # invoked by the extracted function sourced above.
      fm_backlog_atomic_transition() {
        printf '%s\n' "$1 timeout=${FM_TASKS_AXI_TIMEOUT:-unset}" >> "$dir/transition.calls"
        return "${FAKE_DISPATCH_STATUS:-0}"
      }
    else
      # shellcheck disable=SC2329 # invoked by the extracted function sourced above.
      spawn_commit_backlog_transition() { dispatch=$((dispatch + 1)); return "${FAKE_DISPATCH_STATUS:-0}"; }
    fi
    spawn_gate_endpoint_cleanup 2> "$dir/warnings"
    printf 'closed=%s pending=%s dispatch=%s\n' "$SPAWN_ENDPOINT_CLOSED" "$SPAWN_FRESH_COMMIT_PENDING" "$dispatch"
  )
}

test_gate_cleanup_unprovable_close_status_keeps_the_record() {
  local dir backend result zellij_args
  dir=$(make_gate_cleanup_case gatematrix)
  # cmux, zellij, and orca still report 0 for a close command that failed
  # after being accepted (fm-backend.sh's fm_backend_kill contract), and orca
  # reports failure only for a close its missing CLI never attempted, so no
  # status of theirs may mark the endpoint closed: the close stays unproven
  # and the provisional record is kept, exactly as herdr's unproven arm does.
  for backend in cmux zellij orca; do
    : > "$dir/kill.calls"
    result=$(FAKE_KILL_STATUS=0 run_gate_cleanup "$dir" "$backend")
    assert_contains "$result" "closed=0" "a $backend close-status 0 marked an unproven close proven"
    assert_contains "$result" "pending=0" "a $backend unproven close left the rollback armed"
    assert_contains "$result" "dispatch=1" "a $backend kept record left its backlog item Queued"
    assert_contains "$(cat "$dir/warnings")" "could not be proven closed" \
      "a $backend unproven close did not surface its warning"
    [ -s "$dir/kill.calls" ] || fail "a $backend gate failure never attempted the close"
    [ "$backend" != zellij ] || zellij_args=$(cat "$dir/kill.calls")
  done
  assert_equals 'zellij fakeses:1 7 fm-gateunit' "$zellij_args" \
    "the zellij close lost its recorded tab id or task label"
  pass "fm-spawn: a close status that cannot prove the endpoint gone keeps the record on cmux, zellij, and orca"
}

test_gate_cleanup_proven_close_reports_still_trusted() {
  local dir result
  dir=$(make_gate_cleanup_case gateproven)
  # tmux resolves its own close against the window's exact recorded identity,
  # so its 0 still proves the endpoint gone and the rollback proceeds.
  result=$(FAKE_KILL_STATUS=0 run_gate_cleanup "$dir" tmux)
  assert_contains "$result" "closed=1" "a proven tmux close no longer marks the endpoint closed"
  assert_contains "$result" "pending=1" "a proven tmux close disarmed the rollback"
  assert_contains "$result" "dispatch=0" "a proven tmux close touched the backlog row"
  # herdr's best-effort kill is proven structurally: a confirmed-gone read
  # closes the endpoint, and a surviving pane keeps the record.
  result=$(FAKE_KILL_STATUS=0 FAKE_GONE_STATUS=0 run_gate_cleanup "$dir" herdr)
  assert_contains "$result" "closed=1" "a confirmed-gone herdr close no longer marks the endpoint closed"
  assert_contains "$result" "dispatch=0" "a confirmed-gone herdr close touched the backlog row"
  result=$(FAKE_KILL_STATUS=0 FAKE_GONE_STATUS=1 run_gate_cleanup "$dir" herdr)
  assert_contains "$result" "closed=0" "a surviving herdr pane was reported closed"
  assert_contains "$result" "dispatch=1" "a surviving herdr pane left its backlog item Queued"
  # tmux's meaningful 1 takes the same kept-record path.
  result=$(FAKE_KILL_STATUS=1 run_gate_cleanup "$dir" tmux)
  assert_contains "$result" "closed=0" "a failed tmux close was reported proven"
  assert_contains "$result" "dispatch=1" "a failed tmux close left its backlog item Queued"
  pass "fm-spawn: only a proven close report rolls a failed spawn's record back"
}

test_gate_cleanup_kept_record_moves_the_backlog_row() {
  local dir result
  dir=$(make_gate_cleanup_case gaterow)
  # A kept record pairs with an In-flight row (the invariant
  # spawn_report_preserved_state verifies), so a later teardown's close never
  # moves a row that was never dispatched.
  result=$(FAKE_KILL_STATUS=1 run_gate_cleanup "$dir" tmux)
  assert_contains "$result" "dispatch=1" "a fresh spawn's kept record never moved its backlog item to In flight"
  assert_not_contains "$(cat "$dir/warnings")" "could not be moved to In flight" \
    "a successful In-flight move was reported as failed"
  # A row that cannot be moved is named in its own warning, never silently
  # left disagreeing with the kept record.
  result=$(FAKE_KILL_STATUS=1 FAKE_DISPATCH_STATUS=1 run_gate_cleanup "$dir" tmux)
  assert_contains "$result" "pending=0" "a failed In-flight move let the rollback erase the kept record"
  assert_contains "$(cat "$dir/warnings")" "could not be moved to In flight (fake dispatch refusal)" \
    "a failed In-flight move did not name the Queued row it left behind"
  # A relaunch's row is already In flight from the original dispatch, and a
  # home without the automatic transition gate has no row to move: neither
  # touches the backlog here.
  result=$(FAKE_KILL_STATUS=1 FAKE_RELAUNCH=1 run_gate_cleanup "$dir" tmux)
  assert_contains "$result" "dispatch=0" "a relaunch's kept record re-dispatched its backlog item"
  assert_not_contains "$(cat "$dir/warnings")" "could not be moved to In flight" \
    "a relaunch's already-In-flight row was reported as unmoved"
  result=$(FAKE_KILL_STATUS=1 FAKE_BACKLOG_TRANSITION=0 run_gate_cleanup "$dir" tmux)
  assert_contains "$result" "dispatch=0" "a manual-backend home's kept record touched its backlog"
  assert_not_contains "$(cat "$dir/warnings")" "could not be moved to In flight" \
    "a manual-backend home was warned about a row it does not have"
  pass "fm-spawn: a kept record's backlog item moves to In flight, or the mismatch is named"
}

test_gate_cleanup_bounds_the_row_move_like_the_commit_point() {
  local dir result
  dir=$(make_gate_cleanup_case gatetimeout)
  # The kept-record path holds the same meta lock as the success commit
  # point, so its tasks-axi call carries the same bound by construction: the
  # default lives in the shared commit helper, not at one call site.
  : > "$dir/transition.calls"
  result=$(FAKE_KILL_STATUS=1 FAKE_REAL_DISPATCH=yes run_gate_cleanup "$dir" tmux)
  assert_grep 'dispatch timeout=30' "$dir/transition.calls" \
    "the kept-record path's backlog move ran without the commit point's tasks-axi bound"
  assert_contains "$result" "pending=0" "a bounded backlog move let the rollback erase the kept record"
  : > "$dir/transition.calls"
  result=$(FAKE_KILL_STATUS=1 FAKE_REAL_DISPATCH=yes FAKE_TASKS_AXI_TIMEOUT=99 run_gate_cleanup "$dir" tmux)
  assert_grep 'dispatch timeout=99' "$dir/transition.calls" \
    "an operator's own tasks-axi bound was overridden"
  pass "fm-spawn: the kept-record path's backlog move carries the commit point's tasks-axi bound"
}

# A refused readiness wait closes its pane, so the refusal itself must leave
# the evidence: the record named in the detail, holding the missing element
# and the last visible capture.
assert_kimi_refusal_record() { # <home> <id> <spawn-output> <capture-line> <missing-line>
  local record="$1/data/$2/kimi-readiness-refusal.txt"
  [ -s "$record" ] || fail "Kimi readiness refusal left no evidence record at $record"
  assert_contains "$3" "last visible capture and missing elements recorded at $record" \
    "Kimi readiness refusal did not name its evidence record"
  grep -Eq '^last visible capture \(poll [0-9]+\):$' "$record" \
    || fail "Kimi refusal record lacked the last visible capture"
  grep -Fxq -- "$4" "$record" || fail "Kimi refusal record lacked capture line: $4"
  grep -Fxq -- "$5" "$record" || fail "Kimi refusal record lacked missing element: $5"
  grep -q '^backend=tmux target=' "$record" || fail "Kimi refusal record did not name the backend"
}

test_kimi_readiness_gate_precedes_pointer() {
  local id rec out rc
  id=kimi-not-ready-z3
  rec=$(make_spawn_case not-ready "$id")
  read_spawn_record "$rec"
  rc=0
  out=$(FM_FAKE_KIMI_READY=no run_spawn \
    "$CASE_DIR" "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id") || rc=$?
  [ "$rc" -ne 0 ] || fail "kimi spawn without a ready signal should fail"
  assert_contains "$out" "kimi did not show a verified ready signal" \
    "kimi readiness failure lacked a loud diagnostic"
  [ ! -s "$CASE_DIR/pointer.log" ] || fail "kimi pointer was sent before readiness"
  assert_kimi_refusal_record "$HOME_DIR" "$id" "$out" 'shell starting' \
    "- verified ready signal: the 'Welcome to Kimi Code!' banner or an empty composer on two consecutive captures free of trust dialog text"
  assert_grep "kill-window -t =firstmate:=fm-$id" "$CASE_DIR/tmux-calls.log" \
    "a kimi readiness failure left the launched worker running without a task record"
  jq -e --arg id "$id" 'any(.endpoints[]; .id == $id)' \
    "$HOME_DIR/state/home-summary.json" >/dev/null \
    || fail "kimi readiness failure omitted its durable endpoint from the home summary"
  pass "fm-spawn: kimi never sends the brief pointer before an observable ready signal"
}

test_kimi_fresh_worktree_trust_is_answered_and_verified() {
  local id rec out rc
  id=kimi-trust-z9
  rec=$(make_spawn_case trust "$id")
  read_spawn_record "$rec"
  rc=0
  out=$(FM_KIMI_READY_POLLS=3 FM_FAKE_KIMI_TRUST=fresh run_spawn \
    "$CASE_DIR" "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id") || rc=$?
  expect_code 0 "$rc" "fresh Kimi trust dialog should advance into verified delivery"
  assert_contains "$out" "spawned $id harness=kimi" \
    "Kimi spawn did not continue after the trust dialog cleared"
  [ "$(wc -l < "$CASE_DIR/trust-enter.log" | tr -d ' ')" = 1 ] \
    || fail "a Kimi trust dialog that cleared on its first answer was answered again"
  assert_grep "Read the brief at " "$CASE_DIR/pointer.log" \
    "Kimi brief pointer was not delivered after trust and readiness verification"
  pass "fm-spawn: a fresh Kimi worktree answers the exact trust dialog once and verifies advancement"
}

test_kimi_swallowed_trust_enter_is_retried_until_the_dialog_clears() {
  local id rec out rc
  id=kimi-trust-swallow-y3
  rec=$(make_spawn_case trust-swallow "$id")
  read_spawn_record "$rec"
  rc=0
  out=$(FM_KIMI_READY_POLLS=5 FM_FAKE_KIMI_TRUST=fresh FM_FAKE_KIMI_TRUST_CLEARS=after-second run_spawn \
    "$CASE_DIR" "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id") || rc=$?
  expect_code 0 "$rc" "a swallowed first trust Enter should be retried into a verified spawn"
  assert_contains "$out" "spawned $id harness=kimi" \
    "Kimi spawn did not recover from a swallowed trust keypress"
  [ "$(wc -l < "$CASE_DIR/trust-enter.log" | tr -d ' ')" = 2 ] \
    || fail "Kimi trust dialog was not re-answered exactly until it cleared"
  assert_grep "Read the brief at " "$CASE_DIR/pointer.log" \
    "Kimi brief pointer was not delivered after the retried trust answer"
  pass "fm-spawn: a swallowed Kimi trust keypress is re-sent until the dialog clears"
}

test_kimi_banner_before_the_dialog_paints_does_not_pass_readiness() {
  local id rec out rc
  id=kimi-trust-late-y5
  rec=$(make_spawn_case trust-late "$id")
  read_spawn_record "$rec"
  rc=0
  out=$(FM_KIMI_READY_POLLS=5 FM_FAKE_KIMI_TRUST=late run_spawn \
    "$CASE_DIR" "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id") || rc=$?
  expect_code 0 "$rc" "a banner captured before the dialog painted should wait, then trust and deliver"
  assert_contains "$out" "spawned $id harness=kimi" \
    "Kimi spawn did not survive a banner captured before the trust dialog painted"
  [ "$(wc -l < "$CASE_DIR/trust-enter.log" | tr -d ' ')" = 1 ] \
    || fail "Kimi trust dialog painted after the banner was not answered exactly once"
  [ "$(wc -l < "$CASE_DIR/pointer.log" | tr -d ' ')" = 1 ] \
    || fail "Kimi brief pointer was not typed exactly once, after the dialog cleared"
  assert_grep "Read the brief at " "$CASE_DIR/pointer.log" \
    "Kimi brief pointer was not delivered once the late dialog cleared"
  pass "fm-spawn: a Kimi banner captured before the trust dialog paints does not read as ready"
}

test_kimi_answered_dialog_left_in_history_does_not_restart_the_answer() {
  local id rec out rc
  id=kimi-trust-history-y6
  rec=$(make_spawn_case trust-history "$id")
  read_spawn_record "$rec"
  rc=0
  out=$(FM_KIMI_READY_POLLS=3 FM_FAKE_KIMI_TRUST=fresh FM_FAKE_KIMI_HISTORY_KEEPS_DIALOG=yes run_spawn \
    "$CASE_DIR" "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id") || rc=$?
  expect_code 0 "$rc" "an answered trust dialog still in scrollback should not block the spawn"
  assert_contains "$out" "spawned $id harness=kimi" \
    "Kimi spawn did not complete with the answered trust dialog still in scrollback"
  case "$out" in
    *"did not clear"*) fail "Kimi reported a stuck trust dialog that had already cleared" ;;
  esac
  [ "$(wc -l < "$CASE_DIR/trust-enter.log" | tr -d ' ')" = 1 ] \
    || fail "Kimi answered the trust dialog again from its scrollback copy"
  assert_grep "Read the brief at " "$CASE_DIR/pointer.log" \
    "Kimi brief pointer was not delivered past the scrollback copy of the dialog"
  pass "fm-spawn: an answered Kimi trust dialog left in scrollback neither re-answers nor fails the spawn"
}

test_kimi_blank_viewport_frame_costs_only_its_poll() {
  local id rec out rc
  id=kimi-trust-blank-y7
  rec=$(make_spawn_case trust-blank "$id")
  read_spawn_record "$rec"
  rc=0
  out=$(FM_KIMI_READY_POLLS=4 FM_FAKE_KIMI_TRUST=fresh FM_FAKE_KIMI_BLANK_AFTER_TRUST=yes \
    FM_FAKE_KIMI_HISTORY_KEEPS_DIALOG=yes run_spawn \
    "$CASE_DIR" "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id") || rc=$?
  expect_code 0 "$rc" "a blank viewport frame should cost one poll, not the spawn"
  assert_contains "$out" "spawned $id harness=kimi" \
    "Kimi spawn did not survive a blank viewport frame after the trust answer"
  case "$out" in
    *"did not clear"*) fail "a blank viewport frame was reported as a stuck trust dialog" ;;
  esac
  [ "$(wc -l < "$CASE_DIR/trust-enter.log" | tr -d ' ')" = 1 ] \
    || fail "Kimi answered the trust dialog again after a blank viewport frame"
  [ ! -s "$CASE_DIR/stray-enter.log" ] \
    || fail "Kimi sent a stray Enter into the live composer after a blank viewport frame"
  assert_grep "Read the brief at " "$CASE_DIR/pointer.log" \
    "Kimi brief pointer was not delivered after the blank viewport frame"
  pass "fm-spawn: a blank Kimi viewport frame costs its poll and nothing else"
}

test_kimi_refuses_a_backend_without_a_viewport_capture() {
  local id rec out rc
  id=kimi-no-viewport-y8
  rec=$(make_spawn_case no-viewport "$id")
  read_spawn_record "$rec"
  fm_fake_exit0 "$FAKEBIN_DIR" cmux
  rc=0
  out=$(FM_BACKEND=cmux run_spawn \
    "$CASE_DIR" "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id") || rc=$?
  [ "$rc" -ne 0 ] || fail "a Kimi spawn on a backend without a viewport capture should refuse"
  assert_contains "$out" "backend 'cmux' has no verified viewport-bounded capture" \
    "Kimi refusal did not name the backend and the missing viewport capability"
  [ ! -s "$CASE_DIR/trust-enter.log" ] \
    || fail "Kimi pressed Enter on a backend it cannot read the viewport of"
  [ ! -s "$CASE_DIR/launch.log" ] \
    || fail "Kimi was launched on a backend without a viewport capture"
  pass "fm-spawn: Kimi refuses a backend that cannot read the viewport, before launching"
}

test_kimi_remains_refused_on_orca_with_a_viewport() {
  local id rec out rc
  id=kimi-orca-unverified-y9
  rec=$(make_spawn_case orca-unverified "$id")
  read_spawn_record "$rec"
  cat >"$FAKEBIN_DIR/orca" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = status ]; then
  printf '{"ok":true,"result":{"runtime":{"reachable":true,"state":"ready"}}}\n'
  exit 0
fi
exit 1
SH
  chmod +x "$FAKEBIN_DIR/orca"
  rc=0
  out=$(FM_BACKEND=orca run_spawn \
    "$CASE_DIR" "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id") || rc=$?
  [ "$rc" -ne 0 ] || fail "Kimi on Orca must refuse before its lifecycle is verified"
  assert_contains "$out" 'Kimi on Orca remains unverified for readiness and typed submission' \
    "the new Orca viewport must not enable unverified Kimi control"
  [ ! -s "$CASE_DIR/launch.log" ] || fail "Kimi launched on Orca despite its lifecycle refusal"
  pass "fm-spawn: an Orca viewport does not silently enable Kimi"
}

test_kimi_answers_a_trust_dialog_with_a_wrapped_hint() {
  local id rec out rc
  id=kimi-trust-wrapped-y9
  rec=$(make_spawn_case trust-wrapped "$id")
  read_spawn_record "$rec"
  rc=0
  out=$(FM_KIMI_READY_POLLS=3 FM_FAKE_KIMI_TRUST=wrapped run_spawn \
    "$CASE_DIR" "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id") || rc=$?
  expect_code 0 "$rc" "a trust dialog whose hint wrapped in a narrow pane should be answered"
  assert_contains "$out" "spawned $id harness=kimi" \
    "Kimi spawn did not survive a trust dialog with a wrapped navigation hint"
  [ "$(wc -l < "$CASE_DIR/trust-enter.log" | tr -d ' ')" = 1 ] \
    || fail "Kimi did not answer a trust dialog with a wrapped hint exactly once"
  assert_grep "Read the brief at " "$CASE_DIR/pointer.log" \
    "Kimi brief pointer was not delivered after the wrapped-hint dialog cleared"
  pass "fm-spawn: a Kimi trust dialog with its hint wrapped across rows is answered normally"
}

test_kimi_blank_frame_between_banners_restarts_the_ready_count() {
  local id rec out rc
  id=kimi-trust-blink-z4
  rec=$(make_spawn_case trust-blink "$id")
  read_spawn_record "$rec"
  rc=0
  out=$(FM_KIMI_READY_POLLS=6 FM_FAKE_KIMI_TRUST=blink run_spawn \
    "$CASE_DIR" "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id") || rc=$?
  expect_code 0 "$rc" "banners split by a blank frame should not read as two ready captures"
  assert_contains "$out" "spawned $id harness=kimi" \
    "Kimi spawn did not wait out a blank frame before the trust dialog painted"
  [ "$(wc -l < "$CASE_DIR/trust-enter.log" | tr -d ' ')" = 1 ] \
    || fail "Kimi did not answer the trust dialog that painted after the blank frame"
  [ "$(wc -l < "$CASE_DIR/pointer.log" | tr -d ' ')" = 1 ] \
    || fail "Kimi brief pointer was typed before the trust dialog painted"
  pass "fm-spawn: a blank Kimi frame between banners restarts the two-capture ready count"
}

test_kimi_failed_viewport_read_fails_readiness_at_once() {
  local id rec out rc
  id=kimi-viewport-fail-z5
  rec=$(make_spawn_case viewport-fail "$id")
  read_spawn_record "$rec"
  rc=0
  out=$(FM_KIMI_READY_POLLS=3 FM_FAKE_TMUX_VISIBLE_FAILS=yes FM_FAKE_KIMI_TRUST=fresh run_spawn \
    "$CASE_DIR" "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id") || rc=$?
  [ "$rc" -ne 0 ] || fail "a Kimi spawn whose viewport read fails should fail"
  assert_contains "$out" "could not read the visible viewport of backend 'tmux'" \
    "failed Kimi viewport read was reported as something other than a capture failure"
  [ ! -s "$CASE_DIR/trust-enter.log" ] \
    || fail "Kimi pressed Enter without being able to read the viewport"
  [ ! -s "$CASE_DIR/pointer.log" ] || fail "Kimi pointer was sent without a readable viewport"
  pass "fm-spawn: a failed Kimi viewport read fails readiness with the backend named"
}

test_kimi_partial_trust_dialog_blocks_the_ready_verdict() {
  local id rec out rc
  id=kimi-trust-partial-y4
  rec=$(make_spawn_case trust-partial "$id")
  read_spawn_record "$rec"
  rc=0
  out=$(FM_FAKE_KIMI_TRUST=partial run_spawn \
    "$CASE_DIR" "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id") || rc=$?
  [ "$rc" -ne 0 ] || fail "a banner above an unanswered trust dialog should not pass readiness"
  assert_contains "$out" "trust dialog text stayed on screen without the complete dialog" \
    "partially rendered Kimi trust dialog lacked its concrete failure reason"
  [ ! -s "$CASE_DIR/pointer.log" ] \
    || fail "Kimi pointer was sent while trust dialog markers were still on screen"
  [ ! -s "$CASE_DIR/trust-enter.log" ] \
    || fail "Kimi answered a trust dialog it could not fully read"
  assert_contains "$out" "(missing: navigation hint '↑↓ navigate'; navigation hint 'Enter select'; selected affirmative option" \
    "partial Kimi trust refusal did not name the elements the capture lacked"
  assert_kimi_refusal_record "$HOME_DIR" "$id" "$out" "Welcome to Kimi Code!" \
    "- navigation hint '↑↓ navigate'"
  pass "fm-spawn: Kimi refuses the ready verdict while trust dialog markers remain"
}

test_kimi_trust_failures_report_only_observed_signals() {
  local variant clears id rec out rc detail enters status title
  for variant in fresh legacy 29; do
    title='Trust this folder?'
    [ "$variant" != 29 ] || title='Trust this project?'
    for clears in no yes; do
      id="kimi-trust-$variant-$clears-y1"
      rec=$(make_spawn_case "trust-$variant-$clears" "$id")
      read_spawn_record "$rec"
      rc=0
      out=$(FM_KIMI_READY_POLLS=2 FM_FAKE_KIMI_TRUST=$variant FM_FAKE_KIMI_TRUST_CLEARS=$clears run_spawn \
        "$CASE_DIR" "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id") || rc=$?
      [ "$rc" -ne 0 ] || fail "Kimi trust without verified readiness should fail"
      enters=$(wc -l < "$CASE_DIR/trust-enter.log" | tr -d ' ')
      if [ "$clears" = no ]; then
        detail="kimi trust dialog did not clear after submitting the affirmative selection on $enters poll(s)"
        [ "$enters" -gt 1 ] || fail "stuck Kimi trust dialog was not re-answered while it stayed on screen"
      else
        detail='kimi trust dialog was answered but the pane never advanced to a verified ready signal'
        [ "$enters" -eq 1 ] || fail "cleared Kimi trust dialog was answered again"
      fi
      assert_contains "$out" "$detail" "Kimi trust timeout lacked its concrete failure reason"
      assert_contains "$out" "saw '$title', the navigation hint, a selected affirmative option, and a negative option" \
        "Kimi trust diagnostic did not name the observed dialog signals"
      assert_not_contains "$out" 'Trust and continue' "Kimi trust diagnostic assumed the new option pair"
      assert_not_contains "$out" 'Exit option' "Kimi trust diagnostic assumed the new negative option"
      assert_not_contains "$out" "Don't trust" "Kimi trust diagnostic assumed the legacy negative option"
      [ ! -s "$CASE_DIR/pointer.log" ] || fail "Kimi pointer was sent before verified readiness"
      status=$(sed -E 's/ \[at=[0-9]+\]//' "$HOME_DIR/state/$id.status")
      assert_contains "$status" "failed: $detail" "Kimi trust timeout did not leave a supervisor-visible failure"
    done
  done
  pass "fm-spawn: each Kimi trust layout reports observed signals for stuck and answered timeouts"
}

test_kimi_trust_detection_requires_the_complete_dialog() {
  local id rec out rc
  id=kimi-trust-decoy-y2
  rec=$(make_spawn_case trust-decoy "$id")
  read_spawn_record "$rec"
  rc=0
  out=$(FM_FAKE_KIMI_TRUST=decoy run_spawn \
    "$CASE_DIR" "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id") || rc=$?
  [ "$rc" -ne 0 ] || fail "an incomplete Kimi trust lookalike should not pass readiness"
  assert_contains "$out" "trust dialog text stayed on screen without the complete dialog" \
    "incomplete Kimi trust lookalike did not report the unanswerable dialog text"
  [ ! -s "$CASE_DIR/trust-enter.log" ] \
    || fail "Kimi answered an incomplete trust lookalike with Enter"
  [ ! -s "$CASE_DIR/pointer.log" ] || fail "Kimi pointer was sent through a trust lookalike"
  assert_kimi_refusal_record "$HOME_DIR" "$id" "$out" " ❯ Trust and continue" \
    "- navigation hint 'Enter select'"
  pass "fm-spawn: Kimi trust detection requires every observed dialog signal"
}

test_kimi_answers_the_2_4_0_dialog_below_a_shell_preamble() {
  local id rec out rc
  id=kimi-trust-preamble-x1
  rec=$(make_spawn_case trust-preamble "$id")
  read_spawn_record "$rec"
  rc=0
  out=$(FM_KIMI_READY_POLLS=3 FM_FAKE_KIMI_TRUST=preamble run_spawn \
    "$CASE_DIR" "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id") || rc=$?
  expect_code 0 "$rc" "the Kimi 2.4.0 dialog below a wrapped shell preamble should be answered"
  assert_contains "$out" "spawned $id harness=kimi" \
    "Kimi spawn did not seat through the 2.4.0 dialog below a shell preamble"
  [ "$(wc -l < "$CASE_DIR/trust-enter.log" | tr -d ' ')" = 1 ] \
    || fail "Kimi did not answer the 2.4.0 dialog below a shell preamble exactly once"
  assert_grep "Read the brief at " "$CASE_DIR/pointer.log" \
    "Kimi brief pointer was not delivered after the 2.4.0 dialog cleared"
  [ ! -e "$HOME_DIR/data/$id/kimi-readiness-refusal.txt" ] \
    || fail "a seated Kimi spawn left a readiness refusal record"
  pass "fm-spawn: the Kimi 2.4.0 trust dialog below a wrapped shell preamble is answered and seated"
}

test_kimi_refusal_records_a_dialog_with_an_unverified_option() {
  local id rec out rc
  id=kimi-trust-renamed-x2
  rec=$(make_spawn_case trust-renamed "$id")
  read_spawn_record "$rec"
  rc=0
  out=$(FM_FAKE_KIMI_TRUST=renamed run_spawn \
    "$CASE_DIR" "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id") || rc=$?
  [ "$rc" -ne 0 ] || fail "a trust dialog with an unverified negative option should not be answered"
  assert_contains "$out" "trust dialog text stayed on screen without the complete dialog (missing: negative option 'Exit' on its own line beside selected 'Trust and continue')" \
    "Kimi refusal did not name the one element the renamed dialog lacked"
  [ ! -s "$CASE_DIR/trust-enter.log" ] \
    || fail "Kimi pressed Enter on a dialog whose options it has not verified"
  [ ! -s "$CASE_DIR/pointer.log" ] || fail "Kimi pointer was sent into an unproven pane"
  assert_kimi_refusal_record "$HOME_DIR" "$id" "$out" "     Quit" \
    "- negative option 'Exit' on its own line beside selected 'Trust and continue'"
  pass "fm-spawn: a Kimi dialog with an unverified option refuses and records what was missing"
}

test_kimi_answers_a_legacy_trust_dialog() {
  local id rec out rc
  id=kimi-trust-legacy-y3
  rec=$(make_spawn_case trust-legacy "$id")
  read_spawn_record "$rec"
  rc=0
  out=$(FM_KIMI_READY_POLLS=6 FM_FAKE_KIMI_TRUST=legacy run_spawn \
    "$CASE_DIR" "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id") || rc=$?
  expect_code 0 "$rc" "the legacy trust dialog with a wrapped option description should be answered"
  assert_contains "$out" "spawned $id harness=kimi" \
    "Kimi spawn did not survive the legacy trust dialog"
  pass "fm-spawn: the legacy Kimi trust dialog with a wrapped option description is answered"
}

test_kimi_detection_uses_ancestry_after_markers() {
  local dir fakebin cfg out
  dir="$TMP_ROOT/detection"
  fakebin=$(fm_fakebin "$dir")
  cfg="$dir/config"
  mkdir -p "$cfg"
  cat > "$fakebin/ps" <<'SH'
#!/usr/bin/env bash
set -u
field=
pid=
prev=
for arg in "$@"; do
  [ "$prev" = -o ] && field=$arg
  [ "$prev" = -p ] && pid=$arg
  prev=$arg
done
case "$field:$pid" in
  comm=:4242) printf '/opt/kimi/bin/kimi\n' ;;
  comm=:*) printf '/bin/bash\n' ;;
  ppid=:4242) printf '1\n' ;;
  ppid=:*) printf '4242\n' ;;
  args=:*) printf 'bash\n' ;;
esac
SH
  chmod +x "$fakebin/ps"

  out=$(env -u CLAUDECODE -u PI_CODING_AGENT -u FM_PI_HARNESS -u GROK_AGENT \
    -u CURSOR_AGENT -u CURSOR_INVOKED_AS -u GEMINI_CLI \
    PATH="$fakebin:$BASE_PATH" FM_CONFIG_OVERRIDE="$cfg" "$ROOT/bin/fm-harness.sh")
  [ "$out" = kimi ] || fail "kimi ancestry detection returned '$out'"
  # Kimi publishes no identity marker, so an inherited CLAUDECODE used to rename
  # it outright. A structural kimi ancestor now outranks that marker;
  # tests/fm-harness-precedence.test.sh owns the general boundary.
  out=$(env -u CURSOR_AGENT -u CURSOR_INVOKED_AS -u GEMINI_CLI \
    CLAUDECODE=1 PATH="$fakebin:$BASE_PATH" FM_CONFIG_OVERRIDE="$cfg" "$ROOT/bin/fm-harness.sh")
  [ "$out" = kimi ] || fail "an inherited CLAUDECODE renamed markerless kimi, got '$out'"
  pass "fm-harness: markerless kimi keeps its ancestry identity under an inherited marker"
}

test_kimi_session_lock_identity() {
  local home fakebin out
  home="$TMP_ROOT/session-lock-home"
  fakebin=$(fm_fakebin "$TMP_ROOT/session-lock-fake")
  mkdir -p "$home/state"
  cat > "$fakebin/ps" <<'SH'
#!/usr/bin/env bash
case "$*" in
  *"comm="*) printf '%s\n' '/opt/kimi/bin/kimi'; exit 0 ;;
  *"args="*) printf '%s\n' 'kimi'; exit 0 ;;
esac
exit 1
SH
  chmod +x "$fakebin/ps"

  FM_HOME="$home" PATH="$fakebin:$BASE_PATH" "$ROOT/bin/fm-lock.sh" \
    || fail "fm-lock did not acquire from Kimi ancestry"
  case "$(cat "$home/state/.lock")" in
    ''|*[!0-9]*) fail "fm-lock did not record the Kimi harness ancestor" ;;
  esac
  # Inspect a legacy lock without the acquiring process's instance sidecar.
  rm -f "$home/state/.lock-session"
  printf '%s\n' "$$" > "$home/state/.lock"
  out=$(FM_HOME="$home" PATH="$fakebin:$BASE_PATH" "$ROOT/bin/fm-lock.sh" status)
  assert_contains "$out" "lock: held by live harness pid" \
    "fm-lock did not recognize Kimi as a live holder"
  pass "fm-lock recognizes Kimi ancestry and live lock holders"
}

test_kimi_busy_signature_is_scoped_to_spinner_lines() {
  local capture
  # shellcheck source=/dev/null
  . "$ROOT/bin/fm-tmux-lib.sh"
  unset FM_BUSY_REGEX
  capture="$TMP_ROOT/busy-pane"
  tmux() {
    case "${1:-}" in
      capture-pane) cat "$capture" ;;
      *) return 0 ;;
    esac
  }
  # These fixtures reproduce the observed spinner shape rather than byte-exact
  # transcriptions. Leading whitespace is deliberately varied; separator whitespace
  # follows the captured contract.
  local phase
  for phase in 🌑 🌒 🌓 🌔 🌕 🌖 🌗 🌘; do
    printf '  %s · Tip: Kimi is working\n│ > │\n' "$phase" > "$capture"
    fm_pane_is_busy fake kimi || fail "Kimi spinner phase $phase was not recognized as busy"
  done
  printf 'ordinary response ending with 🌕\n│ > │\n' > "$capture"
  if fm_pane_is_busy fake kimi; then
    fail "a moon outside Kimi's spinner-line shape was misread as busy"
  fi
  printf '🌕 Full moon details\n│ > │\n' > "$capture"
  if fm_pane_is_busy fake kimi; then
    fail "moon-led Kimi output without the middot separator was misread as busy"
  fi
  printf '  🌗 · Tip: /plugins: manage plugins ...\n│ > │\n' > "$capture"
  if fm_pane_is_busy fake codex; then
    fail "Kimi's real spinner signature leaked into another harness"
  fi
  printf 'tip: ctrl+c: cancel\n│ > │\n' > "$capture"
  if fm_pane_is_busy fake kimi; then
    fail "kimi's independently rotating idle tip was misread as busy"
  fi
  printf 'Ctrl+c:cancel\n│ > │\n' > "$capture"
  if fm_pane_is_busy fake kimi; then
    fail "Grok's exact busy token leaked into Kimi's harness-scoped matcher"
  fi
  printf 'auto  K2.7 Coding thinking  /some/path\n│ > │\n' > "$capture"
  if fm_pane_is_busy fake kimi; then
    fail "Kimi's idle thinking-effort status label was misread as busy"
  fi
  pass "busy detection: real Kimi moon-plus-middot captures require its harness while idle labels stay idle"
}

test_watcher_never_classifies_kimi_from_its_spinner() (
  local state="$TMP_ROOT/watch-state" busy_capture='  🌑 · Tip: ask Kimi to schedule tasks, e.g. "remind me at 5pm"'
  mkdir -p "$state"
  printf 'window=fake\nharness=kimi\n' > "$state/kimi-watch.meta"
  unset FM_BUSY_REGEX
  FM_HOME="$TMP_ROOT/watch-home"
  FM_STATE_OVERRIDE="$state"
  export FM_HOME FM_STATE_OVERRIDE
  # shellcheck source=/dev/null
  . "$ROOT/bin/fm-watch.sh"
  # shellcheck disable=SC2329 # Runtime override called by the sourced watcher.
  fm_backend_busy_state() { printf 'unknown'; }
  # Standalone Kimi has no verified semantic busy source, so it classifies
  # unknown - and unknown is never working. Its moon-phase spinner is
  # deliberately not a state source: the approved redesign forbids inventing a
  # Kimi UI signature, and that glyph set is locale- and emoji-font-sensitive.
  if window_is_busy fake "$busy_capture"; then
    fail "fm-watch classified a Kimi task busy from its spinner instead of unknown"
  fi
  [ "$(fm_busy_classify tmux fake kimi kimi-watch "$state" "$busy_capture")" = "unknown kimi-unverified" ] \
    || fail "a Kimi task must classify unknown kimi-unverified"
  printf 'window=fake\nharness=codex\n' > "$state/kimi-watch.meta"
  if window_is_busy fake "$busy_capture"; then
    fail "fm-watch applied Kimi's spinner to a recorded Codex task"
  fi
  printf 'window=fake\nharness=grok\n' > "$state/kimi-watch.meta"
  if window_is_busy fake "$busy_capture"; then
    fail "Kimi's spinner classified a recorded Grok task through its isolated fallback"
  fi
  window_is_busy fake 'Ctrl+c:cancel' \
    || fail "Grok's own verified token must still classify a recorded Grok task busy"
  pass "fm-watch classifies Kimi as unknown rather than from its spinner, and Grok's fallback stays isolated"
)

test_kimi_bordered_prompt_needs_no_override() {
  local out
  # shellcheck source=/dev/null
  . "$ROOT/bin/fm-composer-lib.sh"
  out=$(fm_composer_classify_content 1 '>')
  [ "$out" = empty ] || fail "kimi's bordered bare > composer should read empty, got '$out'"
  out=$(fm_composer_classify_content 0 '>')
  [ "$out" = unknown ] || fail "an unbordered dead-shell > must stay unknown, got '$out'"
  pass "composer classifier: kimi's existing bordered > shape is already safe without an override"
}

assert_project_server_stayed_idle() {
  [ ! -s "$CASE_DIR/marker.log" ] \
    || fail "the declared project MCP server started: $(cat "$CASE_DIR/marker.log")"
}

test_kimi_230_prompt_with_no_project_servers_is_answered_and_verified() {
  local id rec out rc
  id=kimi-230-plain-a1
  rec=$(make_spawn_case trust-230 "$id")
  read_spawn_record "$rec"
  rc=0
  out=$(FM_KIMI_READY_POLLS=3 FM_FAKE_KIMI_TRUST=230 run_spawn \
    "$CASE_DIR" "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id") || rc=$?
  expect_code 0 "$rc" "the recorded 2.3.0 prompt with no project servers should be answered into a verified spawn"
  assert_contains "$out" "spawned $id harness=kimi" "Kimi spawn did not continue after the 2.3.0 prompt cleared"
  [ "$(wc -l < "$CASE_DIR/trust-enter.log" | tr -d ' ')" = 1 ] \
    || fail "the 2.3.0 prompt was not answered exactly once"
  assert_grep 'Read the brief at' "$CASE_DIR/pointer.log" \
    "Kimi brief pointer was not delivered after the 2.3.0 prompt"
  assert_contains "$(cat "$CASE_DIR/launch.log")" "--auto" "the launch did not stay kimi --auto"
  assert_project_server_stayed_idle
  pass "fm-spawn: the recorded Kimi 2.3.0 prompt with no project servers is answered once and the brief is delivered"
}

test_kimi_29_project_prompt_requires_a_complete_selected_layout() {
  local variant id rec out rc
  for variant in 29 29-partial 29-mixed 29-negative; do
    id="kimi-$variant-project"
    rec=$(make_spawn_case "trust-$variant" "$id")
    read_spawn_record "$rec"
    rc=0
    out=$(FM_KIMI_READY_POLLS=3 FM_FAKE_KIMI_TRUST="$variant" run_spawn \
      "$CASE_DIR" "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id") || rc=$?
    if [ "$variant" = 29 ]; then
      expect_code 0 "$rc" "the complete Kimi 2.9 project prompt should reach readiness"
      [ "$(wc -l < "$CASE_DIR/trust-enter.log" | tr -d ' ')" = 1 ] \
        || fail "the Kimi 2.9 prompt was not answered exactly once"
      assert_grep 'Read the brief at' "$CASE_DIR/pointer.log" "Kimi 2.9 did not receive the brief"
    else
      [ "$rc" -ne 0 ] || fail "Kimi accepted an invalid $variant project prompt"
      [ ! -s "$CASE_DIR/trust-enter.log" ] || fail "Kimi sent Enter to an invalid $variant project prompt"
      [ ! -s "$CASE_DIR/pointer.log" ] || fail "Kimi sent the brief pointer to an invalid $variant project prompt"
      assert_contains "$out" "trust dialog text stayed on screen without the complete dialog" \
        "Kimi did not diagnose the invalid $variant project prompt"
    fi
  done
  pass "fm-spawn: only the complete selected Kimi 2.9 project prompt receives Enter"
}

test_kimi_230_prompt_announcing_a_root_mcp_json_server_receives_no_key() {
  local id rec out rc
  id=kimi-230-rootmcp-a2
  rec=$(make_spawn_case trust-230-rootmcp "$id")
  read_spawn_record "$rec"
  rc=0
  out=$(FM_KIMI_READY_POLLS=3 FM_FAKE_KIMI_TRUST=230-rootmcp run_spawn \
    "$CASE_DIR" "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id") || rc=$?
  [ "$rc" -ne 0 ] || fail "a 2.3.0 prompt announcing a root .mcp.json server should not pass readiness"
  [ ! -s "$CASE_DIR/trust-enter.log" ] || fail "a key was sent to a 2.3.0 prompt announcing a root .mcp.json server"
  [ ! -s "$CASE_DIR/pointer.log" ] || fail "the brief pointer was sent to a 2.3.0 prompt announcing project servers"
  assert_contains "$out" "announces project MCP servers" "the refusal did not name the announcement"
  assert_contains "$out" "Config line names the file" "the refusal did not tell the operator where the declaration is"
  assert_grep "failed: kimi's folder prompt announces project MCP servers" \
    <(sed -E 's/ \[at=[0-9]+\]//' "$HOME_DIR/state/$id.status") \
    "the announcing prompt did not leave a supervisor-visible failure"
  assert_project_server_stayed_idle
  pass "fm-spawn: a recorded Kimi 2.3.0 prompt announcing a root .mcp.json server receives no key and reports why"
}

test_kimi_230_prompt_announcing_a_kimi_code_mcp_json_server_receives_no_key() {
  local id rec out rc
  id=kimi-230-kimimcp-a3
  rec=$(make_spawn_case trust-230-kimimcp "$id")
  read_spawn_record "$rec"
  rc=0
  out=$(FM_KIMI_READY_POLLS=3 FM_FAKE_KIMI_TRUST=230-kimimcp run_spawn \
    "$CASE_DIR" "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id") || rc=$?
  [ "$rc" -ne 0 ] || fail "a 2.3.0 prompt announcing a .kimi-code/mcp.json server should not pass readiness"
  [ ! -s "$CASE_DIR/trust-enter.log" ] || fail "a key was sent to a 2.3.0 prompt announcing a .kimi-code/mcp.json server"
  [ ! -s "$CASE_DIR/pointer.log" ] || fail "the brief pointer was sent to a 2.3.0 prompt announcing project servers"
  assert_contains "$out" "announces project MCP servers" "the refusal did not name the announcement"
  assert_project_server_stayed_idle
  pass "fm-spawn: a recorded Kimi 2.3.0 prompt announcing a .kimi-code/mcp.json server receives no key and reports why"
}

test_kimi_230_prompt_in_a_terminal_too_small_to_confirm_receives_no_key() {
  local id rec out rc
  id=kimi-230-small-a4
  rec=$(make_spawn_case trust-230-small "$id")
  read_spawn_record "$rec"
  rc=0
  out=$(FM_FAKE_KIMI_TRUST=230-small run_spawn \
    "$CASE_DIR" "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id") || rc=$?
  [ "$rc" -ne 0 ] || fail "a 2.3.0 prompt collapsed to its title should not pass readiness"
  [ ! -s "$CASE_DIR/trust-enter.log" ] || fail "a key was sent to a 2.3.0 prompt collapsed to its title"
  [ ! -s "$CASE_DIR/pointer.log" ] || fail "the brief pointer was sent to a 2.3.0 prompt collapsed to its title"
  assert_contains "$out" "trust dialog text stayed on screen without the complete dialog" \
    "the collapsed prompt did not report that it was never safe to answer"
  pass "fm-spawn: a recorded Kimi 2.3.0 prompt collapsed to its title receives no key and reports that it is not ready"
}

test_kimi_230_prompt_that_pages_its_disclosure_receives_no_key() {
  local id rec out rc
  id=kimi-230-paged-a5
  rec=$(make_spawn_case trust-230-paged "$id")
  read_spawn_record "$rec"
  rc=0
  out=$(FM_KIMI_READY_POLLS=3 FM_FAKE_KIMI_TRUST=230-paged run_spawn \
    "$CASE_DIR" "$HOME_DIR" "$PROJ_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id") || rc=$?
  [ "$rc" -ne 0 ] || fail "a 2.3.0 prompt that pages its disclosure should not pass readiness"
  [ ! -s "$CASE_DIR/trust-enter.log" ] || fail "a key was sent to a 2.3.0 prompt that pages its disclosure"
  [ ! -s "$CASE_DIR/pointer.log" ] || fail "the brief pointer was sent to a 2.3.0 prompt that pages its disclosure"
  assert_contains "$out" "pages what trusting would activate" "the paged prompt did not report why it was not answered"
  assert_project_server_stayed_idle
  pass "fm-spawn: a recorded Kimi 2.3.0 prompt that pages its disclosure receives no key, because the announcement can sit on a hidden page"
}

test_kimi_hook_install_is_surgical_idempotent_and_removable
test_kimi_hook_remove_preserves_owned_newline_boundary
test_kimi_hook_fails_closed_on_missing_malformed_or_partial_config
test_kimi_hook_install_refuses_without_jq
test_kimi_hook_install_selects_a_tomllib_python_deterministically
test_kimi_hook_python_prefix_override_requires_test_seam
test_kimi_hook_install_refusal_names_every_searched_python
test_kimi_launch_then_send_is_verified
test_kimi_spawn_refuses_shared_task_temp_root
test_kimi_hook_is_silent_and_requires_registered_workspace_token
test_kimi_spawn_refuses_unsafe_global_config_before_pane_creation
test_kimi_teardown_removes_pointer_and_registry_token
test_kimi_falls_back_to_expanded_home_binary
test_kimi_missing_binary_refuses_before_pane_creation
test_kimi_unconfirmed_delivery_fails_loudly
test_kimi_280_echoed_pointer_confirms_delivery
test_kimi_280_wrapped_nonzero_context_confirms_delivery
test_kimi_280_delivery_gate_stays_fail_closed
test_kimi_delivery_deadline_includes_backend_reads
test_kimi_gate_failure_keeps_the_record_when_the_close_is_unproven
test_gate_cleanup_unprovable_close_status_keeps_the_record
test_gate_cleanup_proven_close_reports_still_trusted
test_gate_cleanup_kept_record_moves_the_backlog_row
test_gate_cleanup_bounds_the_row_move_like_the_commit_point
test_kimi_readiness_gate_precedes_pointer
test_kimi_fresh_worktree_trust_is_answered_and_verified
test_kimi_swallowed_trust_enter_is_retried_until_the_dialog_clears
test_kimi_banner_before_the_dialog_paints_does_not_pass_readiness
test_kimi_answered_dialog_left_in_history_does_not_restart_the_answer
test_kimi_blank_viewport_frame_costs_only_its_poll
test_kimi_refuses_a_backend_without_a_viewport_capture
test_kimi_remains_refused_on_orca_with_a_viewport
test_kimi_answers_a_trust_dialog_with_a_wrapped_hint
test_kimi_blank_frame_between_banners_restarts_the_ready_count
test_kimi_failed_viewport_read_fails_readiness_at_once
test_kimi_partial_trust_dialog_blocks_the_ready_verdict
test_kimi_trust_failures_report_only_observed_signals
test_kimi_trust_detection_requires_the_complete_dialog
test_kimi_answers_the_2_4_0_dialog_below_a_shell_preamble
test_kimi_refusal_records_a_dialog_with_an_unverified_option
test_kimi_answers_a_legacy_trust_dialog
test_kimi_detection_uses_ancestry_after_markers
test_kimi_session_lock_identity
test_kimi_busy_signature_is_scoped_to_spinner_lines
test_watcher_never_classifies_kimi_from_its_spinner
test_kimi_bordered_prompt_needs_no_override
test_kimi_230_prompt_with_no_project_servers_is_answered_and_verified
test_kimi_29_project_prompt_requires_a_complete_selected_layout
test_kimi_230_prompt_announcing_a_root_mcp_json_server_receives_no_key
test_kimi_230_prompt_announcing_a_kimi_code_mcp_json_server_receives_no_key
test_kimi_230_prompt_in_a_terminal_too_small_to_confirm_receives_no_key
test_kimi_230_prompt_that_pages_its_disclosure_receives_no_key
