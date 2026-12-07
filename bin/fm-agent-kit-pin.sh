#!/usr/bin/env bash
# fm-agent-kit-pin.sh - prove the vendored Cursor agent-kit bin files match the
# recorded pin and stay aligned with Firstmate's proof-gate ak-gate contract.
#
# Usage:
#   bin/fm-agent-kit-pin.sh [--root <repo>] [--proof-gate <path>] [--merge-gate-config <path>]
#
# Reads the package version (`- Package: agent-kit \`X.Y.Z\``) and sha256 digests
# (`<64 hex>  .cursor/bin/<name>`) from <repo>/.cursor/agent-kit.md, compares
# the files on disk, verifies the overlay meets the minimum proof-gate version
# floor (0.1.155) and carries the Bubblewrap v3 verification-proof contract
# markers expected by bin/fm-merge-gate-preconditions.sh, and (when --proof-gate
# or --merge-gate-config is given) fails closed if the proof-gate ak-gate.mjs
# diverges from the vendored overlay.
# Non-network. Requires `shasum -a 256` or `sha256sum` (and `jq` for --merge-gate-config).
set -eu

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MIN_PROOF_GATE_VERSION="0.1.155"
PROOF_GATE=""
MERGE_GATE_CONFIG=""

usage() {
  printf 'Usage: %s [--root <repo>] [--proof-gate <path>] [--merge-gate-config <path>]\n' "$(basename "$0")" >&2
  exit 2
}

while [ $# -gt 0 ]; do
  case "$1" in
    --root)
      [ $# -ge 2 ] || usage
      ROOT="$(cd "$2" && pwd)"
      shift 2
      ;;
    --proof-gate)
      [ $# -ge 2 ] || usage
      PROOF_GATE=$2
      shift 2
      ;;
    --merge-gate-config)
      [ $# -ge 2 ] || usage
      MERGE_GATE_CONFIG=$2
      shift 2
      ;;
    -h|--help)
      usage
      ;;
    *)
      usage
      ;;
  esac
done

digest_file() {
  local file=$1
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$file" | awk '{print $1}'
  elif command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$file" | awk '{print $1}'
  else
    printf 'fm-agent-kit-pin: shasum or sha256sum is required\n' >&2
    return 1
  fi
}

fail() {
  printf 'fm-agent-kit-pin: %s\n' "$1" >&2
  exit 1
}

count_lines() {
  local text=$1 n
  n=$(printf '%s' "$text" | grep -c . || true)
  printf '%s\n' "$n"
}

semver_ge() { # <actual X.Y.Z> <minimum X.Y.Z>
  local a_maj a_min a_pat m_maj m_min m_pat
  IFS=. read -r a_maj a_min a_pat <<< "$1"
  IFS=. read -r m_maj m_min m_pat <<< "$2"
  a_maj=$((10#$a_maj))
  a_min=$((10#$a_min))
  a_pat=$((10#$a_pat))
  m_maj=$((10#$m_maj))
  m_min=$((10#$m_min))
  m_pat=$((10#$m_pat))
  if [ "$a_maj" -gt "$m_maj" ]; then return 0; fi
  if [ "$a_maj" -lt "$m_maj" ]; then return 1; fi
  if [ "$a_min" -gt "$m_min" ]; then return 0; fi
  if [ "$a_min" -lt "$m_min" ]; then return 1; fi
  [ "$a_pat" -ge "$m_pat" ]
}

check_proof_gate_file() { # <path> <expected-overlay-sha256> <label>
  local target=$1 expected=$2 label=$3 actual
  [ -f "$target" ] && [ ! -L "$target" ] || fail "$label is missing or a symlink: $target"
  actual=$(digest_file "$target")
  if [ "$actual" != "$expected" ]; then
    fail "$label digest $actual diverges from vendored .cursor/bin/ak-gate.mjs ($expected)"
  fi
}

MANIFEST="$ROOT/.cursor/agent-kit.md"
AK="$ROOT/.cursor/bin/ak"
AK_JS="$ROOT/.cursor/bin/ak.js"
GATE="$ROOT/.cursor/bin/ak-gate.mjs"

[ -f "$MANIFEST" ] && [ ! -L "$MANIFEST" ] || fail "missing .cursor/agent-kit.md"
[ -f "$AK" ] && [ ! -L "$AK" ] || fail "missing .cursor/bin/ak"
[ -f "$AK_JS" ] && [ ! -L "$AK_JS" ] || fail "missing .cursor/bin/ak.js"
[ -f "$GATE" ] && [ ! -L "$GATE" ] || fail "missing .cursor/bin/ak-gate.mjs"

# shellcheck disable=SC2016 # Backticks are literal markdown syntax.
recorded_version=$(tr -d '\r' < "$MANIFEST" | sed -n 's/^- Package: agent-kit `\([0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\)`$/\1/p')
expected_ak=$(tr -d '\r' < "$MANIFEST" | sed -n 's/^\([0-9a-f]\{64\}\)  \.cursor\/bin\/ak$/\1/p')
expected_ak_js=$(tr -d '\r' < "$MANIFEST" | sed -n 's/^\([0-9a-f]\{64\}\)  \.cursor\/bin\/ak\.js$/\1/p')
expected_gate=$(tr -d '\r' < "$MANIFEST" | sed -n 's/^\([0-9a-f]\{64\}\)  \.cursor\/bin\/ak-gate\.mjs$/\1/p')

[ "$(count_lines "$recorded_version")" = 1 ] || fail "need exactly one recorded package version in .cursor/agent-kit.md"
[ "$(count_lines "$expected_ak")" = 1 ] || fail "need exactly one recorded digest for .cursor/bin/ak"
[ "$(count_lines "$expected_ak_js")" = 1 ] || fail "need exactly one recorded digest for .cursor/bin/ak.js"
[ "$(count_lines "$expected_gate")" = 1 ] || fail "need exactly one recorded digest for .cursor/bin/ak-gate.mjs"

if ! semver_ge "$recorded_version" "$MIN_PROOF_GATE_VERSION"; then
  fail "overlay agent-kit $recorded_version is below minimum proof-gate version $MIN_PROOF_GATE_VERSION"
fi

actual_ak=$(digest_file "$AK")
actual_ak_js=$(digest_file "$AK_JS")
actual_gate=$(digest_file "$GATE")

if [ "$actual_ak" != "$expected_ak" ]; then
  fail ".cursor/bin/ak digest $actual_ak does not match recorded $expected_ak"
fi
if [ "$actual_ak_js" != "$expected_ak_js" ]; then
  fail ".cursor/bin/ak.js digest $actual_ak_js does not match recorded $expected_ak_js"
fi
if [ "$actual_gate" != "$expected_gate" ]; then
  fail ".cursor/bin/ak-gate.mjs digest $actual_gate does not match recorded $expected_gate"
fi

# Verify the vendored ak-gate.mjs actually implements the Bubblewrap v3
# proof-gate contract expected by bin/fm-merge-gate-preconditions.sh.
for marker in runner-verifier-attestation supervisor-readback-bubblewrap-v3; do
  if ! grep -Fq "$marker" "$GATE"; then
    fail ".cursor/bin/ak-gate.mjs does not implement required proof-gate contract marker: $marker"
  fi
done

if [ -n "$PROOF_GATE" ]; then
  check_proof_gate_file "$PROOF_GATE" "$actual_gate" "proof-gate ak-gate.mjs"
fi

if [ -n "$MERGE_GATE_CONFIG" ]; then
  command -v jq >/dev/null 2>&1 || fail "jq is required for --merge-gate-config"
  [ -f "$MERGE_GATE_CONFIG" ] && [ ! -L "$MERGE_GATE_CONFIG" ] || fail "merge-gate config is missing or a symlink: $MERGE_GATE_CONFIG"
  jq -e -s 'length == 1 and (.[0] | type == "object")' "$MERGE_GATE_CONFIG" >/dev/null 2>&1 \
    || fail "invalid merge-gate config JSON: $MERGE_GATE_CONFIG"
  vp_mode=$(jq -r '.verification_proof.mode // ""' "$MERGE_GATE_CONFIG")
  if [ "$vp_mode" = "ak-gate" ] || [ "$vp_mode" = "both" ]; then
    vp_gate=$(jq -r '.verification_proof.ak_gate // ""' "$MERGE_GATE_CONFIG")
    vp_gate_sha=$(jq -r '.verification_proof.ak_gate_sha256 // ""' "$MERGE_GATE_CONFIG")
    [ -n "$vp_gate" ] || fail "merge-gate config verification_proof.ak_gate is empty"
    check_proof_gate_file "$vp_gate" "$actual_gate" "merge-gate config verification_proof.ak_gate"
    if [ -n "$vp_gate_sha" ] && [ "$vp_gate_sha" != "$actual_gate" ]; then
      fail "merge-gate config verification_proof.ak_gate_sha256 ($vp_gate_sha) diverges from vendored .cursor/bin/ak-gate.mjs ($actual_gate)"
    fi
  fi
fi

printf 'fm-agent-kit-pin: ok version=%s ak=%s ak.js=%s ak-gate.mjs=%s\n' "$recorded_version" "$actual_ak" "$actual_ak_js" "$actual_gate"
