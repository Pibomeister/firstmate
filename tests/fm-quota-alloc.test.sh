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
  assert_contains "$out" "seat=captain scenario=claude-out action=switch from=claude:opus" \
    "Claude captain is told to leave Claude"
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
    "$(provider claude 0 "" all_models exhausted_now)"
  out=$(run_rec "$home" --snapshot "$TMP_ROOT/reset/snap.json") || rc=$?
  expect_code 0 "$rc" "reset soon: $out"
  assert_contains "$out" "action=stay" "soon reset stays"
  assert_contains "$out" "why=reset-soon" "reset-soon is named"
  assert_not_contains "$out" "action=switch" "soon reset never switches away"
  pass "a window resetting soon is preferred over switching away"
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
    "$(provider claude 0 "" all_models exhausted_now)"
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
  copy=$(patched_copy '$gp >= ($cfg.switchBackPercent | numbers)' '$gp >= 0')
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

fm_test_run \
  test_absent_config_prints_nothing \
  test_gemini_fresh_stay_when_already_there \
  test_gemini_fresh_switch_from_claude_captain \
  test_claude_out_on_fresh_zero \
  test_stale_cursor_stays \
  test_keychain_prompt_stays \
  test_untagged_codex_is_not_client \
  test_client_tagged_seat_not_for_other_work \
  test_hysteresis_no_flip_flop \
  test_dwell_not_elapsed_stays \
  test_reset_soon_prefers_stay \
  test_live_read_is_refresh_free \
  test_revert_proof_gemini_fresh_anchor \
  test_revert_proof_stale_anchor \
  test_revert_proof_absent_config_anchor \
  test_revert_proof_dwell_anchor \
  test_revert_proof_reset_soon_anchor \
  test_revert_proof_hysteresis_anchor \
  test_revert_proof_client_anchor
