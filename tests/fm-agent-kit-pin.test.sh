#!/usr/bin/env bash
# Prove bin/fm-agent-kit-pin.sh accepts a matching pin and refuses drift or
# overlay/proof-gate version divergence.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

PIN="$ROOT/bin/fm-agent-kit-pin.sh"
TMP_ROOT=$(fm_test_tmproot fm-agent-kit-pin)

DEFAULT_GATE_BODY='// runner-verifier-attestation supervisor-readback-bubblewrap-v3'

write_pin_fixture() { # <repo> <ak-body> <ak-js-body> <gate-body> <ak-line> <ak-js-line> <gate-line> [version] [cat-ver]
  local repo=$1 ak_body=$2 ak_js_body=$3 gate_body=$4 ak_line=$5 ak_js_line=$6 gate_line=$7
  local version=${8:-0.1.155}
  local cat_ver=${9:-$version}
  mkdir -p "$repo/.cursor/bin"
  printf '%s\n' "$ak_body" >"$repo/.cursor/bin/ak"
  printf '%s\n' "$ak_js_body" >"$repo/.cursor/bin/ak.js"
  printf '%s\n' "$gate_body" >"$repo/.cursor/bin/ak-gate.mjs"
  cat >"$repo/.cursor/catalog.yaml" <<EOF
package:
  id: ak
  name: agent-kit
  version: $cat_ver
EOF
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
    shasum -a 256 < "$1" | awk '{print $1}'
  else
    sha256sum < "$1" | awk '{print $1}'
  fi
}

make_valid_fixture() { # <repo> [gate-body] [version] [cat-ver]
  local repo=$1 gate_body=${2:-$DEFAULT_GATE_BODY} version=${3:-0.1.155}
  local cat_ver=${4:-$version}
  local ak_hash ak_js_hash gate_hash
  write_pin_fixture "$repo" "ak-bytes" "ak-js-bytes" "$gate_body" "pending" "pending" "pending" "$version" "$cat_ver"
  ak_hash=$(digest_text "$repo/.cursor/bin/ak")
  ak_js_hash=$(digest_text "$repo/.cursor/bin/ak.js")
  gate_hash=$(digest_text "$repo/.cursor/bin/ak-gate.mjs")
  write_pin_fixture "$repo" "ak-bytes" "ak-js-bytes" "$gate_body" \
    "$ak_hash  .cursor/bin/ak" \
    "$ak_js_hash  .cursor/bin/ak.js" \
    "$gate_hash  .cursor/bin/ak-gate.mjs" \
    "$version" "$cat_ver"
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
  grep -Fq -- "$schema" "$gate" \
    || fail "vendored .cursor/bin/ak-gate.mjs lacks $schema required by fm-merge-gate-preconditions.sh"
  grep -Fq -- "$provenance" "$gate" \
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

test_missing_bin_and_symlink_dir_are_refused() {
  local repo out rc
  repo="$TMP_ROOT/missing"
  make_valid_fixture "$repo"
  rm -f "$repo/.cursor/bin/ak-gate.mjs"
  rc=0
  out=$("$PIN" --root "$repo" 2>&1) || rc=$?
  expect_code 1 "$rc" "a missing ak-gate.mjs must fail"
  assert_contains "$out" "missing .cursor/bin/ak-gate.mjs" "refusal did not name the missing gate file"

  local symrepo="$TMP_ROOT/symdir"
  make_valid_fixture "$symrepo"
  mv "$symrepo/.cursor/bin" "$symrepo/real-bin"
  ln -s "$symrepo/real-bin" "$symrepo/.cursor/bin"
  rc=0
  out=$("$PIN" --root "$symrepo" 2>&1) || rc=$?
  expect_code 1 "$rc" "a symlinked .cursor/bin directory must fail"
  assert_contains "$out" "symlinked .cursor/bin" "refusal did not reject symlinked .cursor/bin"
  pass "missing vendored bin files and symlinked .cursor/bin directories are refused"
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

test_version_floor_and_catalog_parity_are_enforced() {
  local repo out rc
  repo="$TMP_ROOT/old-version"
  make_valid_fixture "$repo" "$DEFAULT_GATE_BODY" "0.1.92"
  rc=0
  out=$("$PIN" --root "$repo" 2>&1) || rc=$?
  expect_code 1 "$rc" "an overlay version below 0.1.155 must fail"
  assert_contains "$out" "below minimum proof-gate version 0.1.155" "refusal did not name the version floor"

  local lead_zero="$TMP_ROOT/lead-zero-version"
  make_valid_fixture "$lead_zero" "$DEFAULT_GATE_BODY" "00.01.0155"
  rc=0
  out=$("$PIN" --root "$lead_zero" 2>&1) || rc=$?
  expect_code 1 "$rc" "non-canonical leading-zero version must fail"
  assert_contains "$out" "invalid recorded package version" "refusal did not reject leading-zero semver"

  local cat_drift="$TMP_ROOT/catalog-drift"
  make_valid_fixture "$cat_drift" "$DEFAULT_GATE_BODY" "0.1.155" "0.1.92"
  rc=0
  out=$("$PIN" --root "$cat_drift" 2>&1) || rc=$?
  expect_code 1 "$rc" "stale .cursor/catalog.yaml version must fail"
  assert_contains "$out" "catalog.yaml version 0.1.92 diverges" "refusal did not report catalog.yaml drift"
  pass "version floor, canonical semver, and catalog.yaml version parity are enforced"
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
  repo="$TMP_ROOT/missing-both-markers"
  make_valid_fixture "$repo" "// old gate without attestation or bwrap" "0.1.155"
  rc=0
  out=$("$PIN" --root "$repo" 2>&1) || rc=$?
  expect_code 1 "$rc" "an ak-gate.mjs lacking proof-gate contract markers must fail"
  assert_contains "$out" "runner-verifier-attestation" "refusal did not name missing attestation marker"

  local pre_v3="$TMP_ROOT/missing-v3-only"
  make_valid_fixture "$pre_v3" "// runner-verifier-attestation without v3 bwrap" "0.1.155"
  rc=0
  out=$("$PIN" --root "$pre_v3" 2>&1) || rc=$?
  expect_code 1 "$rc" "a pre-v3 ak-gate.mjs lacking supervisor-readback-bubblewrap-v3 must fail"
  assert_contains "$out" "supervisor-readback-bubblewrap-v3" "refusal did not name missing v3 marker"
  pass "vendored ak-gate.mjs lacking either attestation or Bubblewrap v3 contract markers is refused"
}

test_proof_gate_path_match_divergence_and_cli_hygiene() {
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

  # Empty or duplicate flags must fail closed with exit 2 (never silently skip)
  rc=0
  out=$("$PIN" --root "$repo" --proof-gate "" 2>&1) || rc=$?
  expect_code 2 "$rc" "empty --proof-gate must fail with usage error"

  rc=0
  out=$("$PIN" --root "$repo" --merge-gate-config "" 2>&1) || rc=$?
  expect_code 2 "$rc" "empty --merge-gate-config must fail with usage error"

  rc=0
  out=$("$PIN" --root "$repo" --proof-gate "$repo/divergent-gate.mjs" --proof-gate "$repo/matching-gate.mjs" 2>&1) || rc=$?
  expect_code 2 "$rc" "duplicate --proof-gate must fail with usage error"

  # Symlinked parent directory behind '/./' traversal segment must be refused
  mkdir -p "$repo/real-gate-dir"
  cp "$repo/.cursor/bin/ak-gate.mjs" "$repo/real-gate-dir/ak-gate.mjs"
  ln -s "$repo/real-gate-dir" "$repo/sym-gate-dir"
  rc=0
  out=$("$PIN" --root "$repo" --proof-gate "$repo/sym-gate-dir/./ak-gate.mjs" 2>&1) || rc=$?
  expect_code 1 "$rc" "symlinked parent with '/./' segment must fail"
  assert_contains "$out" "unsafe path segments" "refusal did not reject '/./' traversal segment"

  # Literal filename '-' must hash the file, not stdin
  (
    cd "$repo" || exit 1
    printf '// different file named dash\n' > ./-
    rc=0
    out=$("$PIN" --root "$repo" --proof-gate - < "$repo/matching-gate.mjs" 2>&1) || rc=$?
    expect_code 1 "$rc" "literal file '-' must not read matching bytes from stdin"
    assert_contains "$out" "diverges from vendored .cursor/bin/ak-gate.mjs" \
      "refusal did not come from hashing literal './-'"
  ) || exit 1
  pass "--proof-gate accepts identical gates and refuses divergence, symlinks, traversal, empty/duplicate flags, and '-' stdin spoofing"
}

test_merge_gate_config_divergence() {
  command -v jq >/dev/null 2>&1 || { pass "jq unavailable; skipping --merge-gate-config test"; return 0; }
  local repo gate_hash out rc
  repo="$TMP_ROOT/mg-cfg"
  make_valid_fixture "$repo"
  gate_hash=$(digest_text "$repo/.cursor/bin/ak-gate.mjs")

  cp "$repo/.cursor/bin/ak-gate.mjs" "$repo/matching-gate.mjs"
  printf '// drifted proof gate\n' >"$repo/drifted-gate.mjs"

  # Valid passing configs: matching both, runner-attestation without ak_gate, and config without verification_proof
  jq -n --arg g "$repo/matching-gate.mjs" --arg h "$gate_hash" \
    '{verification_proof:{mode:"both",ak_gate:$g,ak_gate_sha256:$h}}' >"$repo/mg-match.json"
  out=$("$PIN" --root "$repo" --merge-gate-config "$repo/mg-match.json") \
    || fail "matching --merge-gate-config was refused: $out"

  jq -n '{verification_proof:{mode:"runner-attestation"}}' >"$repo/mg-att.json"
  out=$("$PIN" --root "$repo" --merge-gate-config "$repo/mg-att.json") \
    || fail "runner-attestation --merge-gate-config should pass: $out"

  jq -n --arg h "$gate_hash" '{verification_proof:{mode:"runner-attestation",ak_gate_sha256:$h}}' >"$repo/mg-att-match-sha.json"
  out=$("$PIN" --root "$repo" --merge-gate-config "$repo/mg-att-match-sha.json") \
    || fail "runner-attestation with matching ak_gate_sha256 and omitted ak_gate should pass: $out"

  jq -n '{schema:"fm-merge-gate-config.v1"}' >"$repo/mg-none.json"
  out=$("$PIN" --root "$repo" --merge-gate-config "$repo/mg-none.json") \
    || fail "config without verification_proof should pass: $out"

  # Divergent ak_gate file on disk fails
  jq -n --arg g "$repo/drifted-gate.mjs" \
    '{verification_proof:{mode:"ak-gate",ak_gate:$g}}' >"$repo/mg-drift-file.json"
  rc=0
  out=$("$PIN" --root "$repo" --merge-gate-config "$repo/mg-drift-file.json" 2>&1) || rc=$?
  expect_code 1 "$rc" "divergent verification_proof.ak_gate file must fail"
  assert_contains "$out" "diverges from vendored .cursor/bin/ak-gate.mjs" \
    "refusal did not report drifted verification_proof.ak_gate"

  # Divergent ak_gate_sha256 fails in both AND runner-attestation modes
  jq -n --arg g "$repo/matching-gate.mjs" \
    '{verification_proof:{mode:"both",ak_gate:$g,ak_gate_sha256:"0000000000000000000000000000000000000000000000000000000000000000"}}' \
    >"$repo/mg-drift-sha.json"
  rc=0
  out=$("$PIN" --root "$repo" --merge-gate-config "$repo/mg-drift-sha.json" 2>&1) || rc=$?
  expect_code 1 "$rc" "divergent verification_proof.ak_gate_sha256 must fail"
  assert_contains "$out" "ak_gate_sha256" "refusal did not name drifted ak_gate_sha256"

  jq -n '{verification_proof:{mode:"runner-attestation",ak_gate_sha256:"0000000000000000000000000000000000000000000000000000000000000000"}}' \
    >"$repo/mg-att-drift-sha.json"
  rc=0
  out=$("$PIN" --root "$repo" --merge-gate-config "$repo/mg-att-drift-sha.json" 2>&1) || rc=$?
  expect_code 1 "$rc" "divergent optional ak_gate_sha256 under runner-attestation must fail"
  assert_contains "$out" "ak_gate_sha256" "runner-attestation refusal did not reach ak_gate_sha256 check"

  # Literal filename '-' for --merge-gate-config must read './-', not stdin
  (
    cd "$repo" || exit 1
    cp "$repo/mg-drift-sha.json" ./-
    rc=0
    out=$("$PIN" --root "$repo" --merge-gate-config - < "$repo/mg-none.json" 2>&1) || rc=$?
    expect_code 1 "$rc" "literal config file '-' must not read valid JSON from stdin"
    assert_contains "$out" "ak_gate_sha256" "refusal did not come from reading literal config './-'"
  ) || exit 1

  # Malformed / fail-open verification_proof shapes must all exit 1 cleanly
  for bad_json in \
    '{"verification_proof":null}' \
    '{"verification_proof":"both"}' \
    '{"verification_proof":{"mode":"attestation"}}' \
    '{"verification_proof":{"mode":"ak_gate","ak_gate":"/tmp/x"}}' \
    '{"verification_proof":{"mode":"ak-gate"}}' \
    '{"verification_proof":{"mode":"both","ak_gate":"relative/ak-gate.mjs"}}' \
    '{"verification_proof":{"mode":"both","ak_gate":"'"$repo"'/matching-gate.mjs","ak_gate_sha256":false}}' \
    '{"verification_proof":{"mode":"both","ak_gate":"'"$repo"'/matching-gate.mjs","ak_gate_sha256":null}}' \
    '{"verification_proof":{"mode":"both","ak_gate":"'"$repo"'/matching-gate.mjs","ak_gate_sha256":""}}' \
    '{"verification_proof":{"mode":"both","ak_gate":"'"$repo"'/matching-gate.mjs","ak_gate_sha256":"'"$gate_hash"'\n"}}'
  do
    printf '%s\n' "$bad_json" >"$repo/mg-bad.json"
    rc=0
    out=$("$PIN" --root "$repo" --merge-gate-config "$repo/mg-bad.json" 2>&1) || rc=$?
    expect_code 1 "$rc" "malformed config must fail closed with exit 1: $bad_json"
    assert_contains "$out" "invalid merge-gate config" "refusal did not report invalid config for $bad_json"
  done

  pass "--merge-gate-config refuses divergent ak_gate files, divergent ak_gate_sha256 pins, and malformed verification_proof schemas"
}

fm_test_run \
  test_repository_pin_matches \
  test_overlay_matches_merge_gate_proof_contract \
  test_matching_fixture_passes \
  test_mismatched_ak_is_refused \
  test_mismatched_ak_js_is_refused \
  test_missing_bin_and_symlink_dir_are_refused \
  test_duplicate_recorded_digest_is_refused \
  test_version_floor_and_catalog_parity_are_enforced \
  test_missing_package_version_is_refused \
  test_overlay_missing_proof_contract_is_refused \
  test_proof_gate_path_match_divergence_and_cli_hygiene \
  test_merge_gate_config_divergence
