#!/usr/bin/env bash
# Behavior tests for bin/fm-quota-alloc.sh recommend: fixture snapshots only,
# public command lines, no state writes, absent config stays silent.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }

TMP_ROOT=$(fm_test_tmproot fm-quota-alloc)
TOOL="$ROOT/bin/fm-quota-alloc.sh"
NOW=1893456000

write_alloc() {  # <home> <captain-harness> <captain-model> [extra-json-file-or-object]
  local home=$1 ch=$2 cm=$3 extra=${4:-} extrafile
  mkdir -p "$home/config" "$home/state"
  extrafile=$(mktemp "$TMP_ROOT/extra.XXXXXX")
  if [ -n "$extra" ] && [ -f "$extra" ]; then
    cat -- "$extra" > "$extrafile"
  elif [ -n "$extra" ]; then
    printf '%s\n' "$extra" > "$extrafile"
  else
    printf '{}\n' > "$extrafile"
  fi
  jq -n --arg ch "$ch" --arg cm "$cm" --slurpfile extra "$extrafile" '{
      switchAwayPercent: 8,
      switchBackPercent: 25,
      minDwellSeconds: 7200,
      resetStaySeconds: 14400,
      setupSinceEpoch: 0,
      seats: {
        captain: {kind: "personal", harness: $ch, model: $cm},
        worker: {kind: "personal", harness: "codex", model: "gpt-5.5"},
        helper: {kind: "personal", harness: "droid", model: "glm-5.3-flash"}
      }
    } + $extra[0]' > "$home/config/quota-alloc.json"
}

write_dispatch() {  # <home>
  cp "$ROOT/docs/examples/crew-dispatch.quota-alloc.json" "$1/config/crew-dispatch.json"
}

provider() {  # <name> <pct> [stale] [scope] [runway] [resets]
  jq -cn --arg p "$1" --argjson pct "$2" --arg stale "${3:-}" \
    --arg scope "${4:-all_models}" --arg runway "${5:-through_reset}" \
    --arg resets "${6:-}" '{
      provider: $p,
      state: (if $stale == "stale" then {status: "fresh", stale: true}
              else {status: "fresh", stale: false} end),
      windows: (if $resets == "" then [] else [{
        id: "five_hour", kind: "five_hour", percentRemaining: $pct, resetsAt: $resets
      }] end),
      quotaSemantics: {status: "known", effectiveAvailability: [{
        scope: $scope, status: "known",
        effectivePercentRemaining: $pct,
        selection: {spendPriority: ($pct / 100)},
        runway: ({status: $runway} +
          (if $resets == "" then {} else {resetsAt: $resets} end)),
        resetsAt: (if $resets == "" then null else $resets end)
      } | with_entries(select(.value != null))]}
    }'
}

write_snap() {  # <file> <row-json>...
  local file=$1
  shift
  mkdir -p "$(dirname "$file")"
  printf '%s\n' "$@" | jq -s '{
    generatedAt: "2030-01-01T00:00:00Z",
    schemaVersion: 5,
    providers: .,
    attention: []
  }' > "$file"
}

run_rec() {  # <home> [args...]
  local home=$1
  shift
  env -i PATH="/usr/bin:/bin:$PATH" HOME="$home" TZ=UTC \
    FM_HOME="$home" FM_TEST_SEAM=1 FM_NOW="$NOW" \
    "$TOOL" recommend "$@" 2>&1
}

patched_copy() {  # <anchor> <replacement> -> prints path of patched command
  local anchor=$1 replacement=$2 dir copy
  dir=$(mktemp -d "$TMP_ROOT/patchbin.XXXXXX")
  copy="$dir/fm-quota-alloc.sh"
  cp "$TOOL" "$copy"
  cp "$ROOT/bin/fm-clock-lib.sh" "$ROOT/bin/fm-timeout-lib.sh" \
    "$ROOT/bin/fm-quota-axi-lib.sh" "$ROOT/bin/fm-bash-compat-lib.sh" "$dir/"
  chmod +x "$copy"
  grep -qF -- "$anchor" "$copy" || fail "revert-proof anchor missing: $anchor"
  python3 -c '
import sys
anchor, replacement, path = sys.argv[1], sys.argv[2], sys.argv[3]
text = open(path).read()
if anchor not in text:
    sys.exit(2)
open(path, "w").write(text.replace(anchor, replacement))
' "$anchor" "$replacement" "$copy" || fail "revert-proof patch did not apply: $anchor"
  grep -qF -- "$replacement" "$copy" || fail "revert-proof patch left no replacement: $replacement"
  printf '%s\n' "$copy"
}

test_absent_config_prints_nothing() {
  local home out rc=0
  home="$TMP_ROOT/absent/home"
  mkdir -p "$home/config" "$home/state"
  write_snap "$TMP_ROOT/absent/snap.json" "$(provider agy 95)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/absent/snap.json") || rc=$?
  expect_code 0 "$rc" "absent config must exit 0: $out"
  [ -z "$out" ] || fail "absent config must print nothing: $out"
  pass "absent config/quota-alloc.json prints nothing and exits 0"
}

test_gemini_fresh_stay_when_already_there() {
  local home out rc=0
  home="$TMP_ROOT/gemini-stay/home"
  write_alloc "$home" agy gemini-4-neon-high
  write_dispatch "$home"
  write_snap "$TMP_ROOT/gemini-stay/snap.json" \
    "$(provider agy 95 "" model:gemini through_reset 2030-01-01T12:00:00Z)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/gemini-stay/snap.json") || rc=$?
  expect_code 0 "$rc" "gemini-fresh stay: $out"
  assert_contains "$out" "seat=captain scenario=gemini-fresh action=stay from=agy:gemini-4-neon-high to=agy:gemini-4-neon-high" \
    "already on AGY gemini stays"
  assert_contains "$out" "why=already-on-scenario stale=false" "stay reason is already-on-scenario"
  assert_absent "$home/state/quota-alloc.active" "recommend must not write an active overlay"
  pass "fresh Gemini 5h high stays on gemini-fresh when already there"
}

test_gemini_fresh_switch_from_claude_captain() {
  local home out rc=0
  home="$TMP_ROOT/gemini-switch/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  write_snap "$TMP_ROOT/gemini-switch/snap.json" \
    "$(provider agy 95 "" model:gemini through_reset 2030-01-01T12:00:00Z)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/gemini-switch/snap.json") || rc=$?
  expect_code 0 "$rc" "gemini-fresh switch: $out"
  assert_contains "$out" "seat=captain scenario=gemini-fresh action=switch from=claude:opus to=agy:gemini-4-neon-high" \
    "Claude captain switches to AGY gemini"
  assert_contains "$out" "seat=worker scenario=gemini-fresh action=switch from=codex:gpt-5.5 to=codex:gpt-6.2-sol" \
    "workers switch to gpt-6.2-sol"
  pass "fresh Gemini 5h high switches from a Claude-captain setup"
}

test_claude_out_on_fresh_zero() {
  local home out rc=0
  home="$TMP_ROOT/claude-out/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  write_snap "$TMP_ROOT/claude-out/snap.json" \
    "$(provider claude 0 "" all_models exhausted_now)" \
    "$(provider agy 3 "" model:gemini projected_exhaustion)" \
    "$(provider codex 49)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/claude-out/snap.json") || rc=$?
  expect_code 0 "$rc" "claude-out: $out"
  assert_contains "$out" "scenario=claude-out" "Claude weekly 0 classifies claude-out"
  assert_contains "$out" "seat=captain scenario=claude-out action=stay from=claude:opus to=claude:opus why=no-headroom-target" \
    "Gemini at 3 percent does not send the captain to AGY"
  assert_not_contains "$out" "action=switch" "3 percent Gemini never authorizes a claude-out switch"
  pass "Claude weekly 0 on fresh data leads to claude-out"
}

test_stale_cursor_stays() {
  local home out rc=0
  home="$TMP_ROOT/stale/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  write_snap "$TMP_ROOT/stale/snap.json" \
    "$(provider agy 95 "" model:gemini through_reset 2030-01-01T12:00:00Z)" \
    "$(provider cursor 90 stale)" \
    "$(provider claude 40)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/stale/snap.json") || rc=$?
  expect_code 0 "$rc" "stale cursor: $out"
  assert_contains "$out" "action=stay" "stale data stays"
  assert_contains "$out" "why=stale" "stale reason is named"
  assert_not_contains "$out" "action=switch" "stale data never switches"
  pass "stale Cursor row leads to stay why=stale"
}

test_keychain_prompt_stays() {
  local home out rc=0
  home="$TMP_ROOT/keychain/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  jq -n --argjson agy "$(provider agy 95 "" model:gemini)" '{
    generatedAt: "2030-01-01T00:00:00Z",
    schemaVersion: 5,
    providers: [$agy],
    attention: [{
      provider: "codex", scope: "all", kind: "auth_required",
      detail: "keychain_prompt_required · reason keychain_access_required",
      remedy: "quota-axi --allow-keychain-prompt"
    }]
  }' > "$TMP_ROOT/keychain/snap.json"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/keychain/snap.json") || rc=$?
  expect_code 0 "$rc" "keychain: $out"
  assert_contains "$out" "action=stay" "auth required stays"
  assert_contains "$out" "why=keychain_prompt_required" "keychain detail is named"
  assert_not_contains "$out" "action=switch" "keychain never switches"
  pass "keychain_prompt_required leads to stay"
}

test_untagged_codex_is_not_client() {
  local home out rc=0
  home="$TMP_ROOT/untagged/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  jq -n --argjson agy "$(provider agy 95 "" model:gemini)" --argjson codex "$(provider codex 80)" '{
    generatedAt: "2030-01-01T00:00:00Z",
    schemaVersion: 6,
    providers: [
      ($agy + {accountKey: "default"}),
      ($codex + {accountKey: "codex-home"})
    ],
    attention: []
  }' > "$TMP_ROOT/untagged/snap.json"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/untagged/snap.json") || rc=$?
  expect_code 0 "$rc" "untagged codex: $out"
  assert_contains "$out" "to=codex:gpt-6.2-sol" "untagged Codex may be recommended"
  assert_not_contains "$out" "why=client-seat" "untagged Codex is not inferred client"
  pass "client-untagged Codex is never inferred client"
}

test_client_tagged_seat_not_for_other_work() {
  local home out rc=0 extra
  home="$TMP_ROOT/client/home"
  extra=$(jq -n '{seats: {
    captain: {kind: "personal", harness: "claude", model: "opus"},
    worker: {kind: "client", harness: "codex", model: "gpt-5.5", projects: ["acme"]},
    helper: {kind: "personal", harness: "droid", model: "glm-5.3-flash"},
    "codex-home": {kind: "client", harness: "codex", projects: ["acme"]}
  }}')
  write_alloc "$home" claude opus "$extra"
  write_dispatch "$home"
  write_snap "$TMP_ROOT/client/snap.json" \
    "$(provider agy 95 "" model:gemini)" \
    "$(provider codex 80)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/client/snap.json" --project other) || rc=$?
  expect_code 0 "$rc" "client other work: $out"
  assert_contains "$out" "seat=worker" "worker line is printed"
  assert_contains "$out" "why=client-seat" "other work does not take the client seat"
  assert_not_contains "$out" "seat=worker scenario=gemini-fresh action=switch" \
    "client-tagged worker is not switched onto other work"
  pass "client-tagged seat is not recommended for other work"
}

test_hysteresis_no_flip_flop() {
  local home out_on out_off rc=0
  home="$TMP_ROOT/hyst-on/home"
  write_alloc "$home" agy gemini-4-neon-high
  write_dispatch "$home"
  write_snap "$TMP_ROOT/hyst/snap.json" \
    "$(provider agy 15 "" model:gemini)" \
    "$(provider claude 40)"
  out_on=$(run_rec "$home" --snapshot "$TMP_ROOT/hyst/snap.json") || rc=$?
  expect_code 0 "$rc" "hysteresis on gemini: $out_on"
  assert_contains "$out_on" "seat=captain scenario=gemini-fresh action=stay" \
    "15 percent keeps gemini-fresh once there"
  home="$TMP_ROOT/hyst-off/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  out_off=$(run_rec "$home" --snapshot "$TMP_ROOT/hyst/snap.json") || rc=$?
  expect_code 0 "$rc" "hysteresis off gemini: $out_off"
  assert_contains "$out_off" "action=stay" "15 percent does not enter gemini-fresh"
  assert_not_contains "$out_off" "action=switch" "hysteresis band never switches"
  pass "hysteresis does not flip between switch-away and switch-back"
}

test_dwell_not_elapsed_stays() {
  local home out rc=0 extra
  home="$TMP_ROOT/dwell/home"
  extra=$(jq -n --argjson now "$NOW" '{setupSinceEpoch: ($now - 60)}')
  write_alloc "$home" claude opus "$extra"
  write_dispatch "$home"
  write_snap "$TMP_ROOT/dwell/snap.json" \
    "$(provider agy 95 "" model:gemini)" \
    "$(provider claude 40)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/dwell/snap.json") || rc=$?
  expect_code 0 "$rc" "dwell: $out"
  assert_contains "$out" "action=stay" "dwell not elapsed stays"
  assert_contains "$out" "why=dwell" "dwell reason is named"
  assert_not_contains "$out" "action=switch" "dwell never switches"
  pass "dwell not elapsed leads to stay"
}

test_reset_soon_prefers_stay() {
  local home out rc=0
  home="$TMP_ROOT/reset/home"
  write_alloc "$home" agy gemini-4-neon-high
  write_dispatch "$home"
  write_snap "$TMP_ROOT/reset/snap.json" \
    "$(provider agy 5 "" model:gemini projected_exhaustion 2030-01-01T00:30:00Z)" \
    "$(provider claude 0 "" all_models exhausted_now)" \
    "$(provider codex 49)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/reset/snap.json") || rc=$?
  expect_code 0 "$rc" "reset soon: $out"
  assert_contains "$out" "action=stay" "soon reset stays"
  assert_contains "$out" "why=reset-soon" "reset-soon is named"
  assert_not_contains "$out" "action=switch" "soon reset never switches away"
  pass "a window resetting soon is preferred over switching away"
}

test_omitted_setup_since_epoch_prints_lines() {
  local home out rc=0
  home="$TMP_ROOT/omit-dwell/home"
  write_alloc "$home" claude opus
  jq 'del(.setupSinceEpoch)' "$home/config/quota-alloc.json" > "$home/config/quota-alloc.json.tmp"
  mv "$home/config/quota-alloc.json.tmp" "$home/config/quota-alloc.json"
  write_dispatch "$home"
  write_snap "$TMP_ROOT/omit-dwell/snap.json" \
    "$(provider agy 95 "" model:gemini through_reset 2030-01-01T12:00:00Z)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/omit-dwell/snap.json") || rc=$?
  expect_code 0 "$rc" "omitted setupSinceEpoch: $out"
  [ -n "$out" ] || fail "omitted setupSinceEpoch must print lines"
  assert_contains "$out" "seat=captain scenario=gemini-fresh action=stay from=claude:opus to=claude:opus why=dwell-unknown" \
    "omitted setupSinceEpoch stays because dwell is unknown"
  assert_contains "$out" "seat=worker scenario=gemini-fresh action=stay from=codex:gpt-5.5 to=codex:gpt-5.5 why=dwell-unknown" \
    "omitted setupSinceEpoch keeps the worker too"
  assert_not_contains "$out" "action=switch" "omitted setupSinceEpoch never switches"
  pass "omitted setupSinceEpoch stays with why=dwell-unknown and still prints lines"
}

test_client_non_codex_seats_stay() {
  local home out_none out_other rc=0 extra
  home="$TMP_ROOT/client-any/home"
  extra=$(jq -n '{seats: {
    captain: {kind: "client", harness: "claude", model: "opus", projects: ["acme"]},
    worker: {kind: "client", harness: "droid", model: "glm-5.3-flash", projects: ["acme"]},
    helper: {kind: "personal", harness: "droid", model: "glm-5.3-flash"}
  }}')
  write_alloc "$home" claude opus "$extra"
  write_dispatch "$home"
  write_snap "$TMP_ROOT/client-any/snap.json" \
    "$(provider agy 95 "" model:gemini)" \
    "$(provider claude 40)" \
    "$(provider codex 80)" \
    "$(provider droid 60)"
  out_none=$(run_rec "$home" --snapshot "$TMP_ROOT/client-any/snap.json") || rc=$?
  expect_code 0 "$rc" "client seats no project: $out_none"
  assert_contains "$out_none" "seat=captain scenario=gemini-fresh action=stay from=claude:opus to=claude:opus why=client-seat" \
    "client Claude captain stays without --project"
  assert_contains "$out_none" "seat=worker scenario=gemini-fresh action=stay from=droid:glm-5.3-flash to=droid:glm-5.3-flash why=client-seat" \
    "client Droid worker stays without --project"
  assert_not_contains "$out_none" "seat=captain scenario=gemini-fresh action=switch" \
    "client Claude captain does not switch without --project"
  assert_not_contains "$out_none" "seat=worker scenario=gemini-fresh action=switch" \
    "client Droid worker does not switch without --project"
  rc=0
  out_other=$(run_rec "$home" --snapshot "$TMP_ROOT/client-any/snap.json" --project other) || rc=$?
  expect_code 0 "$rc" "client seats other project: $out_other"
  assert_contains "$out_other" "seat=captain scenario=gemini-fresh action=stay from=claude:opus to=claude:opus why=client-seat" \
    "client Claude captain stays for another project"
  assert_contains "$out_other" "seat=worker scenario=gemini-fresh action=stay from=droid:glm-5.3-flash to=droid:glm-5.3-flash why=client-seat" \
    "client Droid worker stays for another project"
  pass "non-codex client captain and worker stay without a matching project"
}

test_claude_out_switches_captain_only_from_claude() {
  local home out rc=0
  home="$TMP_ROOT/claude-out-headroom/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  write_snap "$TMP_ROOT/claude-out-headroom/snap.json" \
    "$(provider claude 0 "" all_models exhausted_now 2030-01-04T00:00:00Z)" \
    "$(provider agy 20 "" model:gemini through_reset 2030-01-04T00:00:00Z)" \
    "$(provider codex 49)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/claude-out-headroom/snap.json") || rc=$?
  expect_code 0 "$rc" "claude-out with Gemini above away: $out"
  assert_contains "$out" "seat=captain scenario=claude-out action=switch from=claude:opus to=agy:gemini-4-neon-high" \
    "Claude captain switches to AGY when Gemini remaining is above switch-away"
  assert_contains "$out" "seat=worker scenario=claude-out action=stay from=codex:gpt-5.5 to=codex:gpt-5.5 why=not-on-claude" \
    "claude-out does not switch a worker that is not on Claude"
  assert_not_contains "$out" "seat=worker scenario=claude-out action=switch" \
    "non-Claude worker is not told to switch on claude-out"
  pass "claude-out only recommends a switch for a seat currently on Claude"
}

test_missing_codex_row_worker_stays() {
  local home out rc=0
  home="$TMP_ROOT/missing-codex/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  write_snap "$TMP_ROOT/missing-codex/snap.json" \
    "$(provider agy 95 "" model:gemini)" \
    "$(provider claude 40)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/missing-codex/snap.json") || rc=$?
  expect_code 0 "$rc" "missing codex: $out"
  assert_contains "$out" "seat=worker scenario=gemini-fresh action=stay from=codex:gpt-5.5 to=codex:gpt-5.5 why=missing-provider" \
    "worker stays when the Codex row is missing"
  assert_not_contains "$out" "seat=worker scenario=gemini-fresh action=switch" \
    "missing Codex never switches the worker"
  pass "no Codex row means worker stays"
}

test_unknown_current_never_switches() {
  local home out rc=0 extra
  home="$TMP_ROOT/unknown-current/home"
  extra=$(jq -n '{seats: {
    captain: {kind: "personal"},
    worker: {kind: "personal", harness: "codex", model: "gpt-5.5"},
    helper: {kind: "personal", harness: "droid", model: "glm-5.3-flash"}
  }}')
  write_alloc "$home" claude opus "$extra"
  write_dispatch "$home"
  write_snap "$TMP_ROOT/unknown-current/snap.json" \
    "$(provider agy 95 "" model:gemini)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/unknown-current/snap.json") || rc=$?
  expect_code 0 "$rc" "unknown current: $out"
  assert_contains "$out" "seat=captain scenario=gemini-fresh action=stay from=- to=- why=unknown-current" \
    "missing current harness stays"
  assert_not_contains "$out" "seat=captain scenario=gemini-fresh action=switch" \
    "from=- never switches"
  pass "unknown current setup never switches"
}

test_projects_string_fails_validation() {
  local home out rc=0
  home="$TMP_ROOT/projects-string/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  jq '.seats.worker.projects = "acme-corp"' "$home/config/quota-alloc.json" \
    > "$home/config/quota-alloc.json.tmp"
  mv "$home/config/quota-alloc.json.tmp" "$home/config/quota-alloc.json"
  write_snap "$TMP_ROOT/projects-string/snap.json" "$(provider agy 95 "" model:gemini)" "$(provider codex 80)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/projects-string/snap.json" --project acme) || rc=$?
  expect_code 2 "$rc" "string projects must exit 2: $out"
  pass "projects string fails validation"
}

test_unparsable_reset_does_not_switch() {
  local home out rc=0
  home="$TMP_ROOT/bad-reset/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  write_snap "$TMP_ROOT/bad-reset/snap.json" \
    "$(provider agy 95 "" model:gemini through_reset not-a-timestamp)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/bad-reset/snap.json") || rc=$?
  expect_code 0 "$rc" "unparsable reset: $out"
  assert_contains "$out" "why=unparsable-reset" "unparsable reset is named"
  assert_not_contains "$out" "action=switch" "unparsable reset never switches"
  pass "unparsable reset does not authorize a switch"
}

test_fractional_and_offset_reset_stay() {
  local home out_frac out_off rc=0
  home="$TMP_ROOT/frac-reset/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  write_snap "$TMP_ROOT/frac-reset/snap.json" \
    "$(provider agy 95 "" model:gemini through_reset 2030-01-01T00:30:00.5Z)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  out_frac=$(run_rec "$home" --snapshot "$TMP_ROOT/frac-reset/snap.json") || rc=$?
  expect_code 0 "$rc" "fractional reset: $out_frac"
  assert_contains "$out_frac" "why=reset-soon" "fractional resetsAt is parsed"
  assert_not_contains "$out_frac" "action=switch" "soon fractional reset stays"
  rc=0
  write_snap "$TMP_ROOT/offset-reset/snap.json" \
    "$(provider agy 95 "" model:gemini through_reset 2030-01-01T00:30:00+00:00)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  out_off=$(run_rec "$home" --snapshot "$TMP_ROOT/offset-reset/snap.json") || rc=$?
  expect_code 0 "$rc" "offset reset: $out_off"
  assert_contains "$out_off" "why=reset-soon" "offset resetsAt is parsed"
  assert_not_contains "$out_off" "action=switch" "soon offset reset stays"
  pass "fractional seconds and offset timestamps are parsed for reset-soon"
}

test_fm_now_leading_zeros_rejected() {
  local home out rc=0
  home="$TMP_ROOT/now-zeros/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  write_snap "$TMP_ROOT/now-zeros/snap.json" \
    "$(provider agy 95 "" model:gemini)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  out=$(env -i PATH="/usr/bin:/bin:$PATH" HOME="$home" TZ=UTC \
    FM_HOME="$home" FM_TEST_SEAM=1 FM_NOW=01893456000 \
    "$TOOL" recommend --snapshot "$TMP_ROOT/now-zeros/snap.json" 2>&1) || rc=$?
  expect_code 2 "$rc" "leading-zero FM_NOW must exit 2: $out"
  printf '%s\n' "$out" | grep -Fq 'FM_NOW must be a canonical non-negative integer' \
    || fail "leading-zero FM_NOW must name the canonical integer rule: $out"
  assert_not_contains "$out" "action=switch" "rejected FM_NOW never switches"
  pass "FM_NOW with leading zeros is rejected"
}

test_live_read_is_refresh_free() {
  local home fakebin out rc=0
  home="$TMP_ROOT/live/home"
  fakebin="$TMP_ROOT/live/fakebin"
  write_alloc "$home" agy gemini-4-neon-high
  write_dispatch "$home"
  mkdir -p "$fakebin"
  write_snap "$TMP_ROOT/live/snap.json" "$(provider agy 95 "" model:gemini)"
  cat > "$fakebin/quota-axi" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> '$TMP_ROOT/live/argv'
cat '$TMP_ROOT/live/snap.json'
SH
  chmod +x "$fakebin/quota-axi"
  out=$(env -i PATH="$fakebin:/usr/bin:/bin" HOME="$home" TZ=UTC \
    FM_HOME="$home" FM_TEST_SEAM=1 FM_NOW="$NOW" \
    "$TOOL" recommend) || rc=$?
  expect_code 0 "$rc" "live read: $out"
  grep -F 'json --no-credential-refresh' "$TMP_ROOT/live/argv" >/dev/null \
    || fail "live recommend reads quota-axi --json --no-credential-refresh: $(cat "$TMP_ROOT/live/argv" 2>/dev/null)"
  assert_no_grep "allow-keychain-prompt" "$TMP_ROOT/live/argv" \
    "live recommend never passes --allow-keychain-prompt"
  pass "production reads are refresh-free"
}

write_reviewer_successor() {  # <home>
  printf 'seat=google:agy:gemini-4-neon-high\n' > "$1/config/merge-review"
  printf 'codex:gpt-5.5\n' > "$1/config/supervisor-failover-candidates"
}

agy_all_models_and_claude_gpt() {  # all_models remaining, claude_gpt remaining
  jq -cn --argjson all "$1" --argjson gpt "$2" '{
    provider: "agy",
    state: {status: "fresh", stale: false},
    windows: [],
    quotaSemantics: {status: "known", effectiveAvailability: [
      {scope: "all_models", status: "known",
       effectivePercentRemaining: $all,
       selection: {spendPriority: ($all / 100)},
       runway: {status: "through_reset"}},
      {scope: "model:claude_gpt", status: "known",
       effectivePercentRemaining: $gpt,
       selection: {spendPriority: ($gpt / 100)},
       runway: {status: "exhausted_now"}}
    ]}
  }'
}

seats_of() {  # <output>
  printf '%s\n' "$1" | sed -n 's/^seat=\([^ ]*\).*/\1/p'
}

test_agy_all_models_without_gemini_scope_does_not_switch() {
  local home out rc=0
  home="$TMP_ROOT/agy-all-models/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  write_snap "$TMP_ROOT/agy-all-models/snap.json" \
    "$(agy_all_models_and_claude_gpt 95 0)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/agy-all-models/snap.json") || rc=$?
  expect_code 0 "$rc" "AGY all_models only: $out"
  assert_not_contains "$out" "scenario=gemini-fresh" "all_models is not a Gemini-scoped row"
  assert_not_contains "$out" "action=switch" "missing Gemini-scoped row never switches"
  pass "AGY all_models=95 with model:claude_gpt=0 prints no switch"
}

test_client_matching_project_stays_on_harness_change() {
  local home out rc=0 extra
  home="$TMP_ROOT/client-harness/home"
  extra=$(jq -n '{seats: {
    captain: {kind: "client", harness: "claude", model: "opus", projects: ["acme"]},
    worker: {kind: "personal", harness: "codex", model: "gpt-5.5"},
    helper: {kind: "personal", harness: "droid", model: "glm-5.3-flash"}
  }}')
  write_alloc "$home" claude opus "$extra"
  write_dispatch "$home"
  write_snap "$TMP_ROOT/client-harness/snap.json" \
    "$(provider agy 95 "" model:gemini)" \
    "$(provider claude 40)" \
    "$(provider codex 80)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/client-harness/snap.json" --project acme) || rc=$?
  expect_code 0 "$rc" "client matching project: $out"
  assert_contains "$out" "seat=captain scenario=gemini-fresh action=stay from=claude:opus to=claude:opus why=client-seat-harness" \
    "client Claude captain stays even with a matching project"
  assert_not_contains "$out" "seat=captain scenario=gemini-fresh action=switch" \
    "client captain never takes a harness-changing switch"
  pass "client captain on Claude with --project acme stays"
}

test_unparsable_reset_unknown_or_non_string() {
  local home out_unk out_num rc=0
  home="$TMP_ROOT/reset-unknown/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  write_snap "$TMP_ROOT/reset-unknown/snap.json" \
    "$(provider agy 95 "" model:gemini through_reset unknown)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  out_unk=$(run_rec "$home" --snapshot "$TMP_ROOT/reset-unknown/snap.json") || rc=$?
  expect_code 0 "$rc" "resetsAt unknown: $out_unk"
  assert_contains "$out_unk" "why=unparsable-reset" "string unknown is unparsable"
  assert_not_contains "$out_unk" "action=switch" "string unknown never switches"
  rc=0
  write_snap "$TMP_ROOT/reset-number/snap.json" \
    "$(provider agy 95 "" model:gemini through_reset 2030-01-01T12:00:00Z)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  jq '.providers[] |= (if .provider == "agy" then
        .windows[0].resetsAt = 12345 |
        .quotaSemantics.effectiveAvailability[0].resetsAt = 12345
      else . end)' \
    "$TMP_ROOT/reset-number/snap.json" > "$TMP_ROOT/reset-number/snap.json.tmp"
  mv "$TMP_ROOT/reset-number/snap.json.tmp" "$TMP_ROOT/reset-number/snap.json"
  out_num=$(run_rec "$home" --snapshot "$TMP_ROOT/reset-number/snap.json") || rc=$?
  expect_code 0 "$rc" "resetsAt number: $out_num"
  assert_contains "$out_num" "why=unparsable-reset" "non-string resetsAt is unparsable"
  assert_not_contains "$out_num" "action=switch" "non-string resetsAt never switches"
  pass "resetsAt unknown or non-string stays"
}

test_missing_json_state_stays() {
  local home out rc=0
  home="$TMP_ROOT/missing-state/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  write_snap "$TMP_ROOT/missing-state/snap.json" \
    "$(provider agy 95 "" model:gemini)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  jq '.providers[] |= (if .provider == "agy" then del(.state) else . end)' \
    "$TMP_ROOT/missing-state/snap.json" > "$TMP_ROOT/missing-state/snap.json.tmp"
  mv "$TMP_ROOT/missing-state/snap.json.tmp" "$TMP_ROOT/missing-state/snap.json"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/missing-state/snap.json") || rc=$?
  expect_code 0 "$rc" "missing state: $out"
  assert_contains "$out" "action=stay" "missing JSON state stays"
  assert_not_contains "$out" "action=switch" "missing JSON state never switches"
  pass "missing JSON provider .state stays"
}

test_quota_semantics_partial_stays() {
  local home out rc=0
  home="$TMP_ROOT/partial/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  write_snap "$TMP_ROOT/partial/snap.json" \
    "$(provider agy 95 "" model:gemini)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  jq '.providers[] |= (if .provider == "agy" then .quotaSemantics.status = "partial" else . end)' \
    "$TMP_ROOT/partial/snap.json" > "$TMP_ROOT/partial/snap.json.tmp"
  mv "$TMP_ROOT/partial/snap.json.tmp" "$TMP_ROOT/partial/snap.json"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/partial/snap.json") || rc=$?
  expect_code 0 "$rc" "partial semantics: $out"
  assert_contains "$out" "action=stay" "partial quotaSemantics stays"
  assert_not_contains "$out" "action=switch" "partial quotaSemantics never switches"
  pass "quotaSemantics.status partial stays"
}

test_live_read_closes_stdin() {
  local home fakebin out rc=0
  home="$TMP_ROOT/live-stdin/home"
  fakebin="$TMP_ROOT/live-stdin/fakebin"
  write_alloc "$home" agy gemini-4-neon-high
  write_dispatch "$home"
  mkdir -p "$fakebin"
  write_snap "$TMP_ROOT/live-stdin/snap.json" "$(provider agy 95 "" model:gemini)"
  cat > "$fakebin/quota-axi" <<SH
#!/usr/bin/env bash
cat > '$TMP_ROOT/live-stdin/stdin'
cat '$TMP_ROOT/live-stdin/snap.json'
SH
  chmod +x "$fakebin/quota-axi"
  out=$(printf 'payload\n' | env -i PATH="$fakebin:/usr/bin:/bin" HOME="$home" TZ=UTC \
    FM_HOME="$home" FM_TEST_SEAM=1 FM_NOW="$NOW" \
    "$TOOL" recommend) || rc=$?
  expect_code 0 "$rc" "live stdin: $out"
  [ -f "$TMP_ROOT/live-stdin/stdin" ] || fail "live quota-axi did not capture stdin"
  [ ! -s "$TMP_ROOT/live-stdin/stdin" ] || fail "live quota-axi stdin must be empty, got: $(cat "$TMP_ROOT/live-stdin/stdin")"
  pass "live quota-axi read closes stdin"
}

test_unknown_scenario_is_named() {
  local home out rc=0
  home="$TMP_ROOT/unknown-scenario/home"
  write_alloc "$home" agy gemini-4-neon-high
  write_dispatch "$home"
  write_snap "$TMP_ROOT/unknown-scenario/snap.json" \
    "$(agy_all_models_and_claude_gpt 95 0)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/unknown-scenario/snap.json") || rc=$?
  expect_code 0 "$rc" "unknown scenario: $out"
  assert_contains "$out" "seat=captain scenario=unknown action=stay from=agy:gemini-4-neon-high to=agy:gemini-4-neon-high why=unknown-scenario" \
    "unknown scenario is named even when already on the current setup"
  assert_not_contains "$out" "why=already-on-scenario" "unknown is not already-on-scenario"
  assert_not_contains "$out" "action=switch" "unknown scenario never switches"
  pass "unknown scenario prints why=unknown-scenario"
}

test_malformed_snapshot_prints_the_normal_seat_set() {
  local home out_ok out_bad rc=0 seats_ok seats_bad
  home="$TMP_ROOT/malformed-seats/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  write_reviewer_successor "$home"
  write_snap "$TMP_ROOT/malformed-seats/ok.json" \
    "$(provider agy 95 "" model:gemini)" \
    "$(provider claude 40)" \
    "$(provider codex 49)"
  out_ok=$(run_rec "$home" --snapshot "$TMP_ROOT/malformed-seats/ok.json") || rc=$?
  expect_code 0 "$rc" "well-formed with extras: $out_ok"
  assert_contains "$out_ok" "seat=helper" "normal path prints helper"
  assert_contains "$out_ok" "seat=reviewer" "normal path prints reviewer"
  assert_contains "$out_ok" "seat=captain-successor" "normal path prints successor"
  rc=0
  printf '{"nope":true}\n' > "$TMP_ROOT/malformed-seats/bad.json"
  out_bad=$(run_rec "$home" --snapshot "$TMP_ROOT/malformed-seats/bad.json") || rc=$?
  expect_code 0 "$rc" "malformed snapshot: $out_bad"
  assert_contains "$out_bad" "seat=helper scenario=unknown action=stay" "malformed path prints helper"
  assert_contains "$out_bad" "seat=reviewer" "malformed path prints reviewer"
  assert_contains "$out_bad" "seat=captain-successor" "malformed path prints successor"
  assert_contains "$out_bad" "why=malformed" "malformed snapshot is named"
  seats_ok=$(seats_of "$out_ok")
  seats_bad=$(seats_of "$out_bad")
  [ "$seats_ok" = "$seats_bad" ] || fail "malformed seat set '$seats_bad' != normal '$seats_ok'"
  pass "malformed snapshot prints the same seat set as the normal path"
}

test_client_seat_without_harness_blocks() {
  local home out rc=0 extra
  home="$TMP_ROOT/client-no-harness/home"
  extra=$(jq -n '{seats: {
    captain: {kind: "personal", harness: "claude", model: "opus"},
    worker: {kind: "personal", harness: "codex", model: "gpt-5.5"},
    helper: {kind: "personal", harness: "droid", model: "glm-5.3-flash"},
    "codex-home": {kind: "client", projects: ["acme"]}
  }}')
  write_alloc "$home" claude opus "$extra"
  write_dispatch "$home"
  write_snap "$TMP_ROOT/client-no-harness/snap.json" \
    "$(provider agy 95 "" model:gemini)" \
    "$(provider claude 40)" \
    "$(provider codex 80)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/client-no-harness/snap.json") || rc=$?
  expect_code 0 "$rc" "client seat without harness: $out"
  assert_contains "$out" "warn seat=codex-home why=client-seat-no-harness" \
    "unresolved client harness is flagged"
  assert_contains "$out" "seat=worker scenario=gemini-fresh action=stay from=codex:gpt-5.5 to=codex:gpt-5.5 why=client-seat" \
    "unresolved client seat blocks a switch onto a harness it might own"
  assert_not_contains "$out" "action=switch" "unresolved client harness never switches"
  pass "client seat without a resolvable harness blocks every target"
}

test_revert_proof_gemini_fresh_anchor() {
  local copy out
  copy=$(patched_copy 'then "gemini-fresh"' 'then "not-gemini"')
  home="$TMP_ROOT/rp-gemini/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  write_snap "$TMP_ROOT/rp-gemini/snap.json" "$(provider agy 95 "" model:gemini)" "$(provider claude 40)"
  out=$(env -i PATH="/usr/bin:/bin:$PATH" HOME="$home" TZ=UTC \
    FM_HOME="$home" FM_TEST_SEAM=1 FM_NOW="$NOW" \
    bash "$copy" recommend --snapshot "$TMP_ROOT/rp-gemini/snap.json")
  printf '%s\n' "$out" | grep -q 'scenario=gemini-fresh' \
    && fail "patched copy still printed gemini-fresh: $out"
  pass "revert-proof: gemini-fresh classification fails after a patched copy"
}

test_revert_proof_stale_anchor() {
  local copy out
  copy=$(patched_copy '.state.stale == true' '.state.stale == "never"')
  home="$TMP_ROOT/rp-stale/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  write_snap "$TMP_ROOT/rp-stale/snap.json" \
    "$(provider agy 95 "" model:gemini)" "$(provider cursor 90 stale)"
  out=$(env -i PATH="/usr/bin:/bin:$PATH" HOME="$home" TZ=UTC \
    FM_HOME="$home" FM_TEST_SEAM=1 FM_NOW="$NOW" \
    bash "$copy" recommend --snapshot "$TMP_ROOT/rp-stale/snap.json")
  printf '%s\n' "$out" | grep -Fq 'why=stale stale=' \
    && fail "patched copy still printed why=stale: $out"
  pass "revert-proof: stale stay fails after a patched copy"
}

test_revert_proof_absent_config_anchor() {
  local copy out rc=0
  # Literal source anchors. The dollars are not shell expansions.
  # shellcheck disable=SC2016
  copy=$(patched_copy '[ -e "$ALLOC_CONF" ] || exit 0' '[ -e "$ALLOC_CONF" ] || { printf leaked; exit 0; }')
  home="$TMP_ROOT/rp-absent/home"
  mkdir -p "$home/config" "$home/state"
  write_snap "$TMP_ROOT/rp-absent/snap.json" "$(provider agy 95)"
  out=$(env -i PATH="/usr/bin:/bin:$PATH" HOME="$home" TZ=UTC \
    FM_HOME="$home" FM_TEST_SEAM=1 FM_NOW="$NOW" \
    bash "$copy" recommend --snapshot "$TMP_ROOT/rp-absent/snap.json") || rc=$?
  [ -n "$out" ] || fail "patched absent-config copy still printed nothing"
  pass "revert-proof: absent-config silence fails after a patched copy"
}

test_revert_proof_dwell_anchor() {
  local copy out extra home
  copy=$(patched_copy '"dwell"' '"dwell-off"')
  home="$TMP_ROOT/rp-dwell/home"
  extra=$(jq -n --argjson now "$NOW" '{setupSinceEpoch: ($now - 60)}')
  write_alloc "$home" claude opus "$extra"
  write_dispatch "$home"
  write_snap "$TMP_ROOT/rp-dwell/snap.json" "$(provider agy 95 "" model:gemini)"
  out=$(env -i PATH="/usr/bin:/bin:$PATH" HOME="$home" TZ=UTC \
    FM_HOME="$home" FM_TEST_SEAM=1 FM_NOW="$NOW" \
    bash "$copy" recommend --snapshot "$TMP_ROOT/rp-dwell/snap.json")
  printf '%s\n' "$out" | grep -Fq 'why=dwell stale=' \
    && fail "patched copy still printed why=dwell: $out"
  pass "revert-proof: dwell stay fails after a patched copy"
}

test_revert_proof_reset_soon_anchor() {
  local copy out home
  copy=$(patched_copy '"reset-soon"' '"reset-off"')
  home="$TMP_ROOT/rp-reset/home"
  write_alloc "$home" agy gemini-4-neon-high
  write_dispatch "$home"
  write_snap "$TMP_ROOT/rp-reset/snap.json" \
    "$(provider agy 5 "" model:gemini projected_exhaustion 2030-01-01T00:30:00Z)" \
    "$(provider claude 0 "" all_models exhausted_now)" \
    "$(provider codex 49)"
  out=$(env -i PATH="/usr/bin:/bin:$PATH" HOME="$home" TZ=UTC \
    FM_HOME="$home" FM_TEST_SEAM=1 FM_NOW="$NOW" \
    bash "$copy" recommend --snapshot "$TMP_ROOT/rp-reset/snap.json")
  printf '%s\n' "$out" | grep -Fq 'why=reset-soon stale=' \
    && fail "patched copy still printed why=reset-soon: $out"
  pass "revert-proof: reset-soon stay fails after a patched copy"
}

test_revert_proof_hysteresis_anchor() {
  local copy out home
  # Literal source anchors. The dollars are not shell expansions.
  # shellcheck disable=SC2016
  copy=$(patched_copy '$gp >= (cfg_num("switchBackPercent") // 0)' '$gp >= 0')
  home="$TMP_ROOT/rp-hyst/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  write_snap "$TMP_ROOT/rp-hyst/snap.json" \
    "$(provider agy 15 "" model:gemini)" "$(provider claude 40)"
  out=$(env -i PATH="/usr/bin:/bin:$PATH" HOME="$home" TZ=UTC \
    FM_HOME="$home" FM_TEST_SEAM=1 FM_NOW="$NOW" \
    bash "$copy" recommend --snapshot "$TMP_ROOT/rp-hyst/snap.json")
  printf '%s\n' "$out" | grep -Fq 'action=switch' \
    || fail "patched hysteresis copy should switch at 15 percent: $out"
  pass "revert-proof: hysteresis stay fails after a patched copy"
}

test_revert_proof_client_anchor() {
  local copy out home extra
  copy=$(patched_copy '"client-seat"' '"client-off"')
  home="$TMP_ROOT/rp-client/home"
  extra=$(jq -n '{seats: {
    captain: {kind: "personal", harness: "claude", model: "opus"},
    worker: {kind: "client", harness: "codex", model: "gpt-5.5", projects: ["acme"]},
    helper: {kind: "personal", harness: "droid", model: "glm-5.3-flash"}
  }}')
  write_alloc "$home" claude opus "$extra"
  write_dispatch "$home"
  write_snap "$TMP_ROOT/rp-client/snap.json" "$(provider agy 95 "" model:gemini)" "$(provider codex 80)"
  out=$(env -i PATH="/usr/bin:/bin:$PATH" HOME="$home" TZ=UTC \
    FM_HOME="$home" FM_TEST_SEAM=1 FM_NOW="$NOW" \
    bash "$copy" recommend --snapshot "$TMP_ROOT/rp-client/snap.json" --project other)
  printf '%s\n' "$out" | grep -Fq 'why=client-seat stale=' \
    && fail "patched copy still printed why=client-seat: $out"
  pass "revert-proof: client-seat stay fails after a patched copy"
}

test_revert_proof_seat_client_any_harness() {
  local copy out home extra
  # Literal source anchors. The dollars are not shell expansions.
  # shellcheck disable=SC2016
  copy=$(patched_copy 'seat_client_blocks($seat) or target_client_blocks($target)' 'target_client_blocks($target)')
  home="$TMP_ROOT/rp-client-any/home"
  extra=$(jq -n '{seats: {
    captain: {kind: "client", harness: "claude", model: "opus", projects: ["acme"]},
    worker: {kind: "personal", harness: "codex", model: "gpt-5.5"},
    helper: {kind: "personal", harness: "droid", model: "glm-5.3-flash"}
  }}')
  write_alloc "$home" claude opus "$extra"
  write_dispatch "$home"
  write_snap "$TMP_ROOT/rp-client-any/snap.json" \
    "$(provider agy 95 "" model:gemini)" "$(provider claude 40)" "$(provider codex 80)"
  out=$(env -i PATH="/usr/bin:/bin:$PATH" HOME="$home" TZ=UTC \
    FM_HOME="$home" FM_TEST_SEAM=1 FM_NOW="$NOW" \
    bash "$copy" recommend --snapshot "$TMP_ROOT/rp-client-any/snap.json")
  printf '%s\n' "$out" | grep -Fq 'why=client-seat stale=' \
    && fail "patched copy still printed why=client-seat: $out"
  pass "revert-proof: non-codex client-seat stay fails after a patched copy"
}

test_revert_proof_omitted_dwell() {
  local copy out home
  copy=$(patched_copy '"dwell-unknown"' '"dwell-off"')
  home="$TMP_ROOT/rp-omit-dwell/home"
  write_alloc "$home" claude opus
  jq 'del(.setupSinceEpoch)' "$home/config/quota-alloc.json" > "$home/config/quota-alloc.json.tmp"
  mv "$home/config/quota-alloc.json.tmp" "$home/config/quota-alloc.json"
  write_dispatch "$home"
  write_snap "$TMP_ROOT/rp-omit-dwell/snap.json" \
    "$(provider agy 95 "" model:gemini)" "$(provider claude 40)" "$(provider codex 49)"
  out=$(env -i PATH="/usr/bin:/bin:$PATH" HOME="$home" TZ=UTC \
    FM_HOME="$home" FM_TEST_SEAM=1 FM_NOW="$NOW" \
    bash "$copy" recommend --snapshot "$TMP_ROOT/rp-omit-dwell/snap.json")
  printf '%s\n' "$out" | grep -Fq 'why=dwell-unknown' \
    && fail "patched copy still printed why=dwell-unknown: $out"
  pass "revert-proof: omitted setupSinceEpoch dwell-unknown fails after a patched copy"
}

test_revert_proof_no_headroom_target() {
  local copy out home
  copy=$(patched_copy '"no-headroom-target"' '"no-headroom-off"')
  home="$TMP_ROOT/rp-no-headroom/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  write_snap "$TMP_ROOT/rp-no-headroom/snap.json" \
    "$(provider claude 0 "" all_models exhausted_now)" \
    "$(provider agy 3 "" model:gemini projected_exhaustion)" \
    "$(provider codex 49)"
  out=$(env -i PATH="/usr/bin:/bin:$PATH" HOME="$home" TZ=UTC \
    FM_HOME="$home" FM_TEST_SEAM=1 FM_NOW="$NOW" \
    bash "$copy" recommend --snapshot "$TMP_ROOT/rp-no-headroom/snap.json")
  printf '%s\n' "$out" | grep -Fq 'why=no-headroom-target' \
    && fail "patched copy still printed why=no-headroom-target: $out"
  pass "revert-proof: no-headroom-target stay fails after a patched copy"
}

test_revert_proof_missing_provider() {
  local copy out home
  copy=$(patched_copy '"missing-provider"' '"missing-off"')
  home="$TMP_ROOT/rp-missing/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  write_snap "$TMP_ROOT/rp-missing/snap.json" \
    "$(provider agy 95 "" model:gemini)" "$(provider claude 40)"
  out=$(env -i PATH="/usr/bin:/bin:$PATH" HOME="$home" TZ=UTC \
    FM_HOME="$home" FM_TEST_SEAM=1 FM_NOW="$NOW" \
    bash "$copy" recommend --snapshot "$TMP_ROOT/rp-missing/snap.json")
  printf '%s\n' "$out" | grep -Fq 'why=missing-provider' \
    && fail "patched copy still printed why=missing-provider: $out"
  pass "revert-proof: missing-provider stay fails after a patched copy"
}

test_revert_proof_unknown_current() {
  local copy out home extra
  copy=$(patched_copy '"unknown-current"' '"unknown-off"')
  home="$TMP_ROOT/rp-unknown-current/home"
  extra=$(jq -n '{seats: {
    captain: {kind: "personal"},
    worker: {kind: "personal", harness: "codex", model: "gpt-5.5"},
    helper: {kind: "personal", harness: "droid", model: "glm-5.3-flash"}
  }}')
  write_alloc "$home" claude opus "$extra"
  write_dispatch "$home"
  write_snap "$TMP_ROOT/rp-unknown-current/snap.json" \
    "$(provider agy 95 "" model:gemini)" "$(provider claude 40)" "$(provider codex 49)"
  out=$(env -i PATH="/usr/bin:/bin:$PATH" HOME="$home" TZ=UTC \
    FM_HOME="$home" FM_TEST_SEAM=1 FM_NOW="$NOW" \
    bash "$copy" recommend --snapshot "$TMP_ROOT/rp-unknown-current/snap.json")
  printf '%s\n' "$out" | grep -Fq 'why=unknown-current' \
    && fail "patched copy still printed why=unknown-current: $out"
  pass "revert-proof: unknown-current stay fails after a patched copy"
}

test_revert_proof_not_on_claude() {
  local copy out home
  copy=$(patched_copy '"not-on-claude"' '"not-on-off"')
  home="$TMP_ROOT/rp-not-claude/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  write_snap "$TMP_ROOT/rp-not-claude/snap.json" \
    "$(provider claude 0 "" all_models exhausted_now)" \
    "$(provider agy 20 "" model:gemini through_reset 2030-01-04T00:00:00Z)" \
    "$(provider codex 49)"
  out=$(env -i PATH="/usr/bin:/bin:$PATH" HOME="$home" TZ=UTC \
    FM_HOME="$home" FM_TEST_SEAM=1 FM_NOW="$NOW" \
    bash "$copy" recommend --snapshot "$TMP_ROOT/rp-not-claude/snap.json")
  printf '%s\n' "$out" | grep -Fq 'why=not-on-claude' \
    && fail "patched copy still printed why=not-on-claude: $out"
  pass "revert-proof: not-on-claude stay fails after a patched copy"
}

test_revert_proof_projects_string() {
  local copy out rc=0 home
  copy=$(patched_copy \
    '((.projects | type) == "array" and all(.projects[]; type == "string"))' \
    'true')
  home="$TMP_ROOT/rp-projects/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  jq '.seats.worker.projects = "acme-corp"' "$home/config/quota-alloc.json" \
    > "$home/config/quota-alloc.json.tmp"
  mv "$home/config/quota-alloc.json.tmp" "$home/config/quota-alloc.json"
  write_snap "$TMP_ROOT/rp-projects/snap.json" "$(provider agy 95 "" model:gemini)" "$(provider codex 80)"
  out=$(env -i PATH="/usr/bin:/bin:$PATH" HOME="$home" TZ=UTC \
    FM_HOME="$home" FM_TEST_SEAM=1 FM_NOW="$NOW" \
    bash "$copy" recommend --snapshot "$TMP_ROOT/rp-projects/snap.json" --project acme) || rc=$?
  [ "$rc" -eq 2 ] && fail "patched copy still rejected string projects: $out"
  pass "revert-proof: projects string validation fails after a patched copy"
}

test_revert_proof_unparsable_reset() {
  local copy out home
  copy=$(patched_copy '"unparsable-reset"' '"unparsable-off"')
  home="$TMP_ROOT/rp-unparsable/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  write_snap "$TMP_ROOT/rp-unparsable/snap.json" \
    "$(provider agy 95 "" model:gemini through_reset not-a-timestamp)" \
    "$(provider claude 40)" "$(provider codex 49)"
  out=$(env -i PATH="/usr/bin:/bin:$PATH" HOME="$home" TZ=UTC \
    FM_HOME="$home" FM_TEST_SEAM=1 FM_NOW="$NOW" \
    bash "$copy" recommend --snapshot "$TMP_ROOT/rp-unparsable/snap.json")
  printf '%s\n' "$out" | grep -Fq 'why=unparsable-reset' \
    && fail "patched copy still printed why=unparsable-reset: $out"
  pass "revert-proof: unparsable-reset stay fails after a patched copy"
}

test_revert_proof_fm_now_leading_zeros() {
  local copy out rc=0 home
  copy=$(patched_copy '0|[1-9][0-9]*) ;;' '*) ;;')
  home="$TMP_ROOT/rp-now/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  write_snap "$TMP_ROOT/rp-now/snap.json" \
    "$(provider agy 95 "" model:gemini)" "$(provider claude 40)" "$(provider codex 49)"
  out=$(env -i PATH="/usr/bin:/bin:$PATH" HOME="$home" TZ=UTC \
    FM_HOME="$home" FM_TEST_SEAM=1 FM_NOW=01893456000 \
    bash "$copy" recommend --snapshot "$TMP_ROOT/rp-now/snap.json") || rc=$?
  [ "$rc" -eq 2 ] && printf '%s\n' "$out" | grep -Fq 'FM_NOW must be a canonical non-negative integer' \
    && fail "patched copy still rejected leading-zero FM_NOW: $out"
  pass "revert-proof: leading-zero FM_NOW rejection fails after a patched copy"
}

test_revert_proof_agy_all_models_fallback() {
  local copy out home
  # Literal source anchors. The dollars are not shell expansions.
  # shellcheck disable=SC2016
  copy=$(patched_copy 'quota_applicable($p; "gemini-4-neon-high")' 'quota_applicable($p; "default")')
  home="$TMP_ROOT/rp-all-models/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  write_snap "$TMP_ROOT/rp-all-models/snap.json" \
    "$(agy_all_models_and_claude_gpt 95 0)" "$(provider claude 40)" "$(provider codex 49)"
  out=$(env -i PATH="/usr/bin:/bin:$PATH" HOME="$home" TZ=UTC \
    FM_HOME="$home" FM_TEST_SEAM=1 FM_NOW="$NOW" \
    bash "$copy" recommend --snapshot "$TMP_ROOT/rp-all-models/snap.json")
  printf '%s\n' "$out" | grep -Fq 'action=switch' \
    || fail "patched all_models fallback should switch: $out"
  pass "revert-proof: AGY all_models stay fails after a patched copy"
}

test_revert_proof_client_seat_harness() {
  local copy out home extra
  copy=$(patched_copy '"client-seat-harness"' '"client-off"')
  home="$TMP_ROOT/rp-client-harness/home"
  extra=$(jq -n '{seats: {
    captain: {kind: "client", harness: "claude", model: "opus", projects: ["acme"]},
    worker: {kind: "personal", harness: "codex", model: "gpt-5.5"},
    helper: {kind: "personal", harness: "droid", model: "glm-5.3-flash"}
  }}')
  write_alloc "$home" claude opus "$extra"
  write_dispatch "$home"
  write_snap "$TMP_ROOT/rp-client-harness/snap.json" \
    "$(provider agy 95 "" model:gemini)" "$(provider claude 40)" "$(provider codex 80)"
  out=$(env -i PATH="/usr/bin:/bin:$PATH" HOME="$home" TZ=UTC \
    FM_HOME="$home" FM_TEST_SEAM=1 FM_NOW="$NOW" \
    bash "$copy" recommend --snapshot "$TMP_ROOT/rp-client-harness/snap.json" --project acme)
  printf '%s\n' "$out" | grep -Fq 'why=client-seat-harness' \
    && fail "patched copy still printed why=client-seat-harness: $out"
  pass "revert-proof: client-seat-harness stay fails after a patched copy"
}

test_revert_proof_reset_unknown() {
  local copy out home
  # Literal source anchors. The dollars are not shell expansions.
  # shellcheck disable=SC2016
  copy=$(patched_copy \
    'elif $raw == "" or $raw == "unknown" then true' \
    'elif $raw == "" or $raw == "unknown" then false')
  home="$TMP_ROOT/rp-reset-unknown/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  write_snap "$TMP_ROOT/rp-reset-unknown/snap.json" \
    "$(provider agy 95 "" model:gemini through_reset unknown)" \
    "$(provider claude 40)" "$(provider codex 49)"
  out=$(env -i PATH="/usr/bin:/bin:$PATH" HOME="$home" TZ=UTC \
    FM_HOME="$home" FM_TEST_SEAM=1 FM_NOW="$NOW" \
    bash "$copy" recommend --snapshot "$TMP_ROOT/rp-reset-unknown/snap.json")
  printf '%s\n' "$out" | grep -Fq 'why=unparsable-reset' \
    && fail "patched copy still treated unknown resetsAt as unparsable: $out"
  pass "revert-proof: unknown resetsAt stay fails after a patched copy"
}

test_revert_proof_reset_non_string() {
  local copy out home
  # Literal source anchors. The dollars are not shell expansions.
  # shellcheck disable=SC2016
  copy=$(patched_copy \
    'elif ($raw | type) != "string" then true' \
    'elif ($raw | type) != "string" then false')
  home="$TMP_ROOT/rp-reset-number/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  write_snap "$TMP_ROOT/rp-reset-number/snap.json" \
    "$(provider agy 95 "" model:gemini through_reset 2030-01-01T12:00:00Z)" \
    "$(provider claude 40)" "$(provider codex 49)"
  jq '.providers[] |= (if .provider == "agy" then
        .windows[0].resetsAt = 12345 |
        .quotaSemantics.effectiveAvailability[0].resetsAt = 12345
      else . end)' \
    "$TMP_ROOT/rp-reset-number/snap.json" > "$TMP_ROOT/rp-reset-number/snap.json.tmp"
  mv "$TMP_ROOT/rp-reset-number/snap.json.tmp" "$TMP_ROOT/rp-reset-number/snap.json"
  out=$(env -i PATH="/usr/bin:/bin:$PATH" HOME="$home" TZ=UTC \
    FM_HOME="$home" FM_TEST_SEAM=1 FM_NOW="$NOW" \
    bash "$copy" recommend --snapshot "$TMP_ROOT/rp-reset-number/snap.json")
  printf '%s\n' "$out" | grep -Fq 'why=unparsable-reset' \
    && fail "patched copy still treated non-string resetsAt as unparsable: $out"
  pass "revert-proof: non-string resetsAt stay fails after a patched copy"
}

test_revert_proof_missing_json_state() {
  local copy out home
  copy=$(patched_copy \
    '      (has("state") | not) or
      (.state | type) != "object" or' \
    '      false or
      false or')
  home="$TMP_ROOT/rp-missing-state/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  write_snap "$TMP_ROOT/rp-missing-state/snap.json" \
    "$(provider agy 95 "" model:gemini)" "$(provider claude 40)" "$(provider codex 49)"
  jq '.providers[] |= (if .provider == "agy" then del(.state) else . end)' \
    "$TMP_ROOT/rp-missing-state/snap.json" > "$TMP_ROOT/rp-missing-state/snap.json.tmp"
  mv "$TMP_ROOT/rp-missing-state/snap.json.tmp" "$TMP_ROOT/rp-missing-state/snap.json"
  out=$(env -i PATH="/usr/bin:/bin:$PATH" HOME="$home" TZ=UTC \
    FM_HOME="$home" FM_TEST_SEAM=1 FM_NOW="$NOW" \
    bash "$copy" recommend --snapshot "$TMP_ROOT/rp-missing-state/snap.json")
  printf '%s\n' "$out" | grep -Fq 'action=switch' \
    || fail "patched missing-state copy should switch: $out"
  pass "revert-proof: missing JSON state stay fails after a patched copy"
}

test_revert_proof_quota_semantics_partial() {
  local copy out home
  copy=$(patched_copy '((.quotaSemantics.status // "") == "partial")' 'false')
  home="$TMP_ROOT/rp-partial/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  write_snap "$TMP_ROOT/rp-partial/snap.json" \
    "$(provider agy 95 "" model:gemini)" "$(provider claude 40)" "$(provider codex 49)"
  jq '.providers[] |= (if .provider == "agy" then .quotaSemantics.status = "partial" else . end)' \
    "$TMP_ROOT/rp-partial/snap.json" > "$TMP_ROOT/rp-partial/snap.json.tmp"
  mv "$TMP_ROOT/rp-partial/snap.json.tmp" "$TMP_ROOT/rp-partial/snap.json"
  out=$(env -i PATH="/usr/bin:/bin:$PATH" HOME="$home" TZ=UTC \
    FM_HOME="$home" FM_TEST_SEAM=1 FM_NOW="$NOW" \
    bash "$copy" recommend --snapshot "$TMP_ROOT/rp-partial/snap.json")
  printf '%s\n' "$out" | grep -Fq 'action=switch' \
    || fail "patched partial-semantics copy should switch: $out"
  pass "revert-proof: partial quotaSemantics stay fails after a patched copy"
}

test_revert_proof_live_stdin() {
  local copy home fakebin out rc=0 stdin
  copy=$(patched_copy '2>/dev/null </dev/null' '2>/dev/null')
  home="$TMP_ROOT/rp-live-stdin/home"
  fakebin="$TMP_ROOT/rp-live-stdin/fakebin"
  write_alloc "$home" agy gemini-4-neon-high
  write_dispatch "$home"
  mkdir -p "$fakebin"
  write_snap "$TMP_ROOT/rp-live-stdin/snap.json" "$(provider agy 95 "" model:gemini)"
  cat > "$fakebin/quota-axi" <<SH
#!/usr/bin/env bash
cat > '$TMP_ROOT/rp-live-stdin/stdin'
cat '$TMP_ROOT/rp-live-stdin/snap.json'
SH
  chmod +x "$fakebin/quota-axi"
  out=$(printf 'payload\n' | env -i PATH="$fakebin:/usr/bin:/bin" HOME="$home" TZ=UTC \
    FM_HOME="$home" FM_TEST_SEAM=1 FM_NOW="$NOW" \
    bash "$copy" recommend) || rc=$?
  expect_code 0 "$rc" "patched live stdin: $out"
  stdin=$(cat "$TMP_ROOT/rp-live-stdin/stdin" 2>/dev/null || true)
  printf '%s\n' "$stdin" | grep -Fq payload \
    || fail "patched live read must see payload on stdin, got: $stdin"
  pass "revert-proof: live stdin close fails after a patched copy"
}

test_revert_proof_unknown_scenario() {
  local copy out home
  # Literal source anchors. The dollars are not shell expansions.
  # shellcheck disable=SC2016
  copy=$(patched_copy \
    'elif $sc == "unknown" then line($seat; $sc; $from; $from; "stay"; "unknown-scenario"; "false")' \
    'elif false then line($seat; $sc; $from; $from; "stay"; "unknown-scenario"; "false")')
  home="$TMP_ROOT/rp-unknown-scenario/home"
  write_alloc "$home" agy gemini-4-neon-high
  write_dispatch "$home"
  write_snap "$TMP_ROOT/rp-unknown-scenario/snap.json" \
    "$(agy_all_models_and_claude_gpt 95 0)" "$(provider claude 40)" "$(provider codex 49)"
  out=$(env -i PATH="/usr/bin:/bin:$PATH" HOME="$home" TZ=UTC \
    FM_HOME="$home" FM_TEST_SEAM=1 FM_NOW="$NOW" \
    bash "$copy" recommend --snapshot "$TMP_ROOT/rp-unknown-scenario/snap.json")
  printf '%s\n' "$out" | grep -Fq 'why=unknown-scenario' \
    && fail "patched copy still printed why=unknown-scenario: $out"
  printf '%s\n' "$out" | grep -Fq 'why=already-on-scenario' \
    || fail "patched unknown-scenario copy should print already-on-scenario: $out"
  pass "revert-proof: unknown-scenario naming fails after a patched copy"
}

test_revert_proof_malformed_seat_set() {
  local copy out home
  copy=$(patched_copy \
    '    line("helper"; "unknown"; seat_pair("helper"); seat_pair("helper"); "stay"; "malformed"; "true"),
    extra_lines("unknown")' \
    'empty')
  home="$TMP_ROOT/rp-malformed-seats/home"
  write_alloc "$home" claude opus
  write_dispatch "$home"
  write_reviewer_successor "$home"
  printf '{"nope":true}\n' > "$TMP_ROOT/rp-malformed-seats/bad.json"
  out=$(env -i PATH="/usr/bin:/bin:$PATH" HOME="$home" TZ=UTC \
    FM_HOME="$home" FM_TEST_SEAM=1 FM_NOW="$NOW" \
    bash "$copy" recommend --snapshot "$TMP_ROOT/rp-malformed-seats/bad.json")
  printf '%s\n' "$out" | grep -Fq 'seat=helper' \
    && fail "patched malformed copy still printed helper: $out"
  printf '%s\n' "$out" | grep -Fq 'seat=reviewer' \
    && fail "patched malformed copy still printed reviewer: $out"
  pass "revert-proof: malformed helper and extra seats fail after a patched copy"
}

test_revert_proof_client_seat_without_harness() {
  local copy out home extra
  # Literal source anchors. The dollars are not shell expansions.
  # shellcheck disable=SC2016
  copy=$(patched_copy \
    '($ch == "" or $ch == $h or .key == $h)' \
    '($ch == $h or .key == $h)')
  home="$TMP_ROOT/rp-client-no-harness/home"
  extra=$(jq -n '{seats: {
    captain: {kind: "personal", harness: "claude", model: "opus"},
    worker: {kind: "personal", harness: "codex", model: "gpt-5.5"},
    helper: {kind: "personal", harness: "droid", model: "glm-5.3-flash"},
    "codex-home": {kind: "client", projects: ["acme"]}
  }}')
  write_alloc "$home" claude opus "$extra"
  write_dispatch "$home"
  write_snap "$TMP_ROOT/rp-client-no-harness/snap.json" \
    "$(provider agy 95 "" model:gemini)" "$(provider claude 40)" "$(provider codex 80)"
  out=$(env -i PATH="/usr/bin:/bin:$PATH" HOME="$home" TZ=UTC \
    FM_HOME="$home" FM_TEST_SEAM=1 FM_NOW="$NOW" \
    bash "$copy" recommend --snapshot "$TMP_ROOT/rp-client-no-harness/snap.json")
  printf '%s\n' "$out" | grep -Fq 'seat=worker scenario=gemini-fresh action=stay from=codex:gpt-5.5 to=codex:gpt-5.5 why=client-seat' \
    && fail "patched copy still blocked the worker for an unresolved client seat: $out"
  pass "revert-proof: unresolved client harness stay fails after a patched copy"
}

fm_test_run \
  test_absent_config_prints_nothing \
  test_gemini_fresh_stay_when_already_there \
  test_gemini_fresh_switch_from_claude_captain \
  test_claude_out_on_fresh_zero \
  test_stale_cursor_stays \
  test_keychain_prompt_stays \
  test_untagged_codex_is_not_client \
  test_client_tagged_seat_not_for_other_work \
  test_client_non_codex_seats_stay \
  test_hysteresis_no_flip_flop \
  test_dwell_not_elapsed_stays \
  test_omitted_setup_since_epoch_prints_lines \
  test_reset_soon_prefers_stay \
  test_claude_out_switches_captain_only_from_claude \
  test_missing_codex_row_worker_stays \
  test_unknown_current_never_switches \
  test_projects_string_fails_validation \
  test_unparsable_reset_does_not_switch \
  test_fractional_and_offset_reset_stay \
  test_fm_now_leading_zeros_rejected \
  test_live_read_is_refresh_free \
  test_agy_all_models_without_gemini_scope_does_not_switch \
  test_client_matching_project_stays_on_harness_change \
  test_unparsable_reset_unknown_or_non_string \
  test_missing_json_state_stays \
  test_quota_semantics_partial_stays \
  test_live_read_closes_stdin \
  test_unknown_scenario_is_named \
  test_malformed_snapshot_prints_the_normal_seat_set \
  test_client_seat_without_harness_blocks \
  test_revert_proof_gemini_fresh_anchor \
  test_revert_proof_stale_anchor \
  test_revert_proof_absent_config_anchor \
  test_revert_proof_dwell_anchor \
  test_revert_proof_reset_soon_anchor \
  test_revert_proof_hysteresis_anchor \
  test_revert_proof_client_anchor \
  test_revert_proof_seat_client_any_harness \
  test_revert_proof_omitted_dwell \
  test_revert_proof_no_headroom_target \
  test_revert_proof_missing_provider \
  test_revert_proof_unknown_current \
  test_revert_proof_not_on_claude \
  test_revert_proof_projects_string \
  test_revert_proof_unparsable_reset \
  test_revert_proof_fm_now_leading_zeros \
  test_revert_proof_agy_all_models_fallback \
  test_revert_proof_client_seat_harness \
  test_revert_proof_reset_unknown \
  test_revert_proof_reset_non_string \
  test_revert_proof_missing_json_state \
  test_revert_proof_quota_semantics_partial \
  test_revert_proof_live_stdin \
  test_revert_proof_unknown_scenario \
  test_revert_proof_malformed_seat_set \
  test_revert_proof_client_seat_without_harness
