#!/usr/bin/env bash
# Prove bin/fm-agent-kit-pin.sh accepts a matching pin and refuses drift or
# overlay/proof-gate version divergence.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

PIN="$ROOT/bin/fm-agent-kit-pin.sh"
TMP_ROOT=$(fm_test_tmproot fm-agent-kit-pin)

DEFAULT_GATE_BODY='// runner-verifier-attestation supervisor-readback-bubblewrap-v3'

write_pin_fixture() { # <repo> <ak-body> <ak-js-body> <gate-body> <ak-line> <ak-js-line> <gate-line> [version]
  local repo=$1 ak_body=$2 ak_js_body=$3 gate_body=$4 ak_line=$5 ak_js_line=$6 gate_line=$7 version=${8:-0.1.155}
  mkdir -p "$repo/.cursor/bin"
  printf '%s\n' "$ak_body" >"$repo/.cursor/bin/ak"
  printf '%s\n' "$ak_js_body" >"$repo/.cursor/bin/ak.js"
  printf '%s\n' "$gate_body" >"$repo/.cursor/bin/ak-gate.mjs"
  cat >"$repo/.cursor/agent-kit.md" <<EOF
# fixture pin

- Package: agent-kit \`$version\`

\`\`\`
$ak_line
$ak_js_line
$gate_line
\`\`\`
EOF
}

digest_text() { # hashes the file named in $1
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{print $1}'
  else
    sha256sum "$1" | awk '{print $1}'
  fi
}

make_valid_fixture() { # <repo> [gate-body] [version]
  local repo=$1 gate_body=${2:-$DEFAULT_GATE_BODY} version=${3:-0.1.155}
  local ak_hash ak_js_hash gate_hash
  write_pin_fixture "$repo" "ak-bytes" "ak-js-bytes" "$gate_body" "pending" "pending" "pending" "$version"
  ak_hash=$(digest_text "$repo/.cursor/bin/ak")
  ak_js_hash=$(digest_text "$repo/.cursor/bin/ak.js")
  gate_hash=$(digest_text "$repo/.cursor/bin/ak-gate.mjs")
  write_pin_fixture "$repo" "ak-bytes" "ak-js-bytes" "$gate_body" \
    "$ak_hash  .cursor/bin/ak" \
    "$ak_js_hash  .cursor/bin/ak.js" \
    "$gate_hash  .cursor/bin/ak-gate.mjs" \
    "$version"
}

test_repository_pin_matches() {
  local out
  out=$("$PIN") || fail "repository agent-kit bin pin does not match .cursor/agent-kit.md: $out"
  assert_contains "$out" "fm-agent-kit-pin: ok" "pin check did not report ok"
  pass "the recorded agent-kit bin digests and proof-gate floor match the vendored files"
}

test_overlay_matches_merge_gate_proof_contract() {
  local precond="$ROOT/bin/fm-merge-gate-preconditions.sh"
  local gate="$ROOT/.cursor/bin/ak-gate.mjs"
  local schema provenance
  schema=$(grep -oE 'runner-verifier-attestation' "$precond" | head -n1)
  provenance=$(grep -oE 'supervisor-readback-bubblewrap-v[0-9]+' "$precond" | head -n1)
  [ -n "$schema" ] || fail "could not read attestation schema from fm-merge-gate-preconditions.sh"
  [ -n "$provenance" ] || fail "could not read Bubblewrap provenance from fm-merge-gate-preconditions.sh"
  grep -Fq "$schema" "$gate" \
    || fail "vendored .cursor/bin/ak-gate.mjs lacks $schema required by fm-merge-gate-preconditions.sh"
  grep -Fq "$provenance" "$gate" \
    || fail "vendored .cursor/bin/ak-gate.mjs lacks $provenance required by fm-merge-gate-preconditions.sh"

  if command -v node >/dev/null 2>&1 && command -v jq >/dev/null 2>&1; then
    local cli_dir ev_dir proj out rc=0
    cli_dir="$TMP_ROOT/live-ak-gate-cli"
    ev_dir="$cli_dir/evidence"
    proj="$cli_dir/project"
    mkdir -p "$ev_dir" "$proj"
    fm_git_init_commit "$proj"
    out=$(cd / && env -u NODE_OPTIONS node "$gate" check --evidence --dir "$ev_dir" --run "pin-probe-1" --project "$proj" --json 2>/dev/null) || rc=$?
    expect_code 1 "$rc" "empty evidence dir must fail closed (exit 1), not usage/parse error"
    printf '%s' "$out" | jq -e '
      type == "object" and
      .run_id == "pin-probe-1" and
      .outcome == "refused" and
      (.reasons | type == "array" and length > 0) and
      (.inputs | type == "object" and has("evidence"))
    ' >/dev/null 2>&1 || fail "vendored ak-gate.mjs check --evidence --json output drifted from merge-gate contract: $out"
  fi
  pass "vendored .cursor/bin/ak-gate.mjs matches fm-merge-gate-preconditions.sh proof contract and CLI JSON shape"
}

test_matching_fixture_passes() {
  local repo out
  repo="$TMP_ROOT/match"
  make_valid_fixture "$repo"
  out=$("$PIN" --root "$repo") || fail "matching fixture pin was refused: $out"
  assert_contains "$out" "fm-agent-kit-pin: ok" "matching fixture did not report ok"
  pass "a fixture whose recorded digests and version match its bin files is accepted"
}

test_mismatched_ak_is_refused() {
  local repo ak_hash ak_js_hash gate_hash out rc
  repo="$TMP_ROOT/mismatch"
  make_valid_fixture "$repo"
  ak_hash=$(digest_text "$repo/.cursor/bin/ak")
  ak_js_hash=$(digest_text "$repo/.cursor/bin/ak.js")
  gate_hash=$(digest_text "$repo/.cursor/bin/ak-gate.mjs")
  write_pin_fixture "$repo" "ak-bytes" "ak-js-bytes" "$DEFAULT_GATE_BODY" \
    "0000000000000000000000000000000000000000000000000000000000000000  .cursor/bin/ak" \
    "$ak_js_hash  .cursor/bin/ak.js" \
    "$gate_hash  .cursor/bin/ak-gate.mjs"
  rc=0
  out=$("$PIN" --root "$repo" 2>&1) || rc=$?
  expect_code 1 "$rc" "a drifted .cursor/bin/ak digest must fail"
  assert_contains "$out" "$ak_hash" "refusal did not name the actual ak digest"
  pass "a drifted .cursor/bin/ak digest is refused"
}

test_mismatched_ak_js_is_refused() {
  local repo ak_js_hash out rc
  repo="$TMP_ROOT/mismatch-ak-js"
  make_valid_fixture "$repo"
  printf 'tampered-ak-js\n' >"$repo/.cursor/bin/ak.js"
  ak_js_hash=$(digest_text "$repo/.cursor/bin/ak.js")
  rc=0
  out=$("$PIN" --root "$repo" 2>&1) || rc=$?
  expect_code 1 "$rc" "a drifted .cursor/bin/ak.js digest must fail"
  assert_contains "$out" "$ak_js_hash" "refusal did not name the actual ak.js digest"
  pass "a drifted .cursor/bin/ak.js digest is refused"
}

test_missing_bin_is_refused() {
  local repo out rc
  repo="$TMP_ROOT/missing"
  make_valid_fixture "$repo"
  rm -f "$repo/.cursor/bin/ak-gate.mjs"
  rc=0
  out=$("$PIN" --root "$repo" 2>&1) || rc=$?
  expect_code 1 "$rc" "a missing ak-gate.mjs must fail"
  assert_contains "$out" "missing .cursor/bin/ak-gate.mjs" "refusal did not name the missing gate file"
  pass "a missing vendored bin file is refused"
}

test_duplicate_recorded_digest_is_refused() {
  local repo ak_hash ak_js_hash gate_hash out rc
  repo="$TMP_ROOT/dup"
  make_valid_fixture "$repo"
  ak_hash=$(digest_text "$repo/.cursor/bin/ak")
  ak_js_hash=$(digest_text "$repo/.cursor/bin/ak.js")
  gate_hash=$(digest_text "$repo/.cursor/bin/ak-gate.mjs")
  cat >"$repo/.cursor/agent-kit.md" <<EOF
- Package: agent-kit \`0.1.155\`
$ak_hash  .cursor/bin/ak
$ak_hash  .cursor/bin/ak
$ak_js_hash  .cursor/bin/ak.js
$gate_hash  .cursor/bin/ak-gate.mjs
EOF
  rc=0
  out=$("$PIN" --root "$repo" 2>&1) || rc=$?
  expect_code 1 "$rc" "duplicate recorded ak digest lines must fail"
  assert_contains "$out" "exactly one recorded digest for .cursor/bin/ak" \
    "refusal did not name the duplicate ak digest"
  pass "duplicate recorded digest lines are refused"
}

test_old_overlay_version_is_refused() {
  local repo out rc
  repo="$TMP_ROOT/old-version"
  make_valid_fixture "$repo" "$DEFAULT_GATE_BODY" "0.1.92"
  rc=0
  out=$("$PIN" --root "$repo" 2>&1) || rc=$?
  expect_code 1 "$rc" "an overlay version below 0.1.155 must fail"
  assert_contains "$out" "below minimum proof-gate version 0.1.155" "refusal did not name the version floor"
  pass "an overlay pinned below the proof-gate minimum version is refused"
}

test_missing_package_version_is_refused() {
  local repo ak_hash ak_js_hash gate_hash out rc
  repo="$TMP_ROOT/no-version"
  make_valid_fixture "$repo"
  ak_hash=$(digest_text "$repo/.cursor/bin/ak")
  ak_js_hash=$(digest_text "$repo/.cursor/bin/ak.js")
  gate_hash=$(digest_text "$repo/.cursor/bin/ak-gate.mjs")
  cat >"$repo/.cursor/agent-kit.md" <<EOF
$ak_hash  .cursor/bin/ak
$ak_js_hash  .cursor/bin/ak.js
$gate_hash  .cursor/bin/ak-gate.mjs
EOF
  rc=0
  out=$("$PIN" --root "$repo" 2>&1) || rc=$?
  expect_code 1 "$rc" "missing package version in .cursor/agent-kit.md must fail"
  assert_contains "$out" "exactly one recorded package version" "refusal did not name missing package version"
  pass "a manifest missing the recorded package version is refused"
}

test_overlay_missing_proof_contract_is_refused() {
  local repo out rc
  repo="$TMP_ROOT/missing-contract"
  make_valid_fixture "$repo" "// old gate without v3 bwrap" "0.1.155"
  rc=0
  out=$("$PIN" --root "$repo" 2>&1) || rc=$?
  expect_code 1 "$rc" "an ak-gate.mjs lacking proof-gate contract markers must fail"
  assert_contains "$out" "does not implement required proof-gate contract marker" \
    "refusal did not name missing contract marker"
  pass "a vendored ak-gate.mjs lacking Bubblewrap v3 contract markers is refused"
}

test_proof_gate_path_match_and_divergence() {
  local repo out rc
  repo="$TMP_ROOT/proof-gate-arg"
  make_valid_fixture "$repo"

  cp "$repo/.cursor/bin/ak-gate.mjs" "$repo/matching-gate.mjs"
  out=$("$PIN" --root "$repo" --proof-gate "$repo/matching-gate.mjs") \
    || fail "matching --proof-gate was refused: $out"
  assert_contains "$out" "fm-agent-kit-pin: ok" "matching --proof-gate did not report ok"

  printf '// different version of ak-gate.mjs\n' >"$repo/divergent-gate.mjs"
  rc=0
  out=$("$PIN" --root "$repo" --proof-gate "$repo/divergent-gate.mjs" 2>&1) || rc=$?
  expect_code 1 "$rc" "divergent --proof-gate must fail"
  assert_contains "$out" "diverges from vendored .cursor/bin/ak-gate.mjs" \
    "refusal did not report overlay/proof-gate divergence"

  ln -s "$repo/matching-gate.mjs" "$repo/symlink-gate.mjs"
  rc=0
  out=$("$PIN" --root "$repo" --proof-gate "$repo/symlink-gate.mjs" 2>&1) || rc=$?
  expect_code 1 "$rc" "symlinked --proof-gate must fail"
  assert_contains "$out" "missing or a symlink" "refusal did not reject symlinked proof-gate"
  pass "--proof-gate accepts an identical gate and refuses divergent or symlinked paths"
}

test_merge_gate_config_divergence() {
  command -v jq >/dev/null 2>&1 || { pass "jq unavailable; skipping --merge-gate-config test"; return 0; }
  local repo gate_hash out rc
  repo="$TMP_ROOT/mg-cfg"
  make_valid_fixture "$repo"
  gate_hash=$(digest_text "$repo/.cursor/bin/ak-gate.mjs")

  cp "$repo/.cursor/bin/ak-gate.mjs" "$repo/matching-gate.mjs"
  printf '// drifted proof gate\n' >"$repo/drifted-gate.mjs"

  jq -n --arg g "$repo/matching-gate.mjs" --arg h "$gate_hash" \
    '{verification_proof:{mode:"both",ak_gate:$g,ak_gate_sha256:$h}}' >"$repo/mg-match.json"
  out=$("$PIN" --root "$repo" --merge-gate-config "$repo/mg-match.json") \
    || fail "matching --merge-gate-config was refused: $out"

  jq -n --arg g "$repo/drifted-gate.mjs" \
    '{verification_proof:{mode:"ak-gate",ak_gate:$g}}' >"$repo/mg-drift-file.json"
  rc=0
  out=$("$PIN" --root "$repo" --merge-gate-config "$repo/mg-drift-file.json" 2>&1) || rc=$?
  expect_code 1 "$rc" "divergent verification_proof.ak_gate file must fail"
  assert_contains "$out" "diverges from vendored .cursor/bin/ak-gate.mjs" \
    "refusal did not report drifted verification_proof.ak_gate"

  jq -n --arg g "$repo/matching-gate.mjs" \
    '{verification_proof:{mode:"both",ak_gate:$g,ak_gate_sha256:"0000000000000000000000000000000000000000000000000000000000000000"}}' \
    >"$repo/mg-drift-sha.json"
  rc=0
  out=$("$PIN" --root "$repo" --merge-gate-config "$repo/mg-drift-sha.json" 2>&1) || rc=$?
  expect_code 1 "$rc" "divergent verification_proof.ak_gate_sha256 must fail"
  assert_contains "$out" "ak_gate_sha256" "refusal did not name drifted ak_gate_sha256"

  jq -n '{verification_proof:{mode:"attestation"}}' >"$repo/mg-att.json"
  out=$("$PIN" --root "$repo" --merge-gate-config "$repo/mg-att.json") \
    || fail "attestation-only --merge-gate-config should pass: $out"

  pass "--merge-gate-config refuses divergent ak_gate files and ak_gate_sha256 pins"
}

fm_test_run \
  test_repository_pin_matches \
  test_overlay_matches_merge_gate_proof_contract \
  test_matching_fixture_passes \
  test_mismatched_ak_is_refused \
  test_mismatched_ak_js_is_refused \
  test_missing_bin_is_refused \
  test_duplicate_recorded_digest_is_refused \
  test_old_overlay_version_is_refused \
  test_missing_package_version_is_refused \
  test_overlay_missing_proof_contract_is_refused \
  test_proof_gate_path_match_and_divergence \
  test_merge_gate_config_divergence
