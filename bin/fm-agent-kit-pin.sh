#!/usr/bin/env bash
# fm-agent-kit-pin.sh - prove the vendored Cursor agent-kit bin files match the
# recorded pin and stay aligned with Firstmate's proof-gate ak-gate contract.
#
# Usage:
#   bin/fm-agent-kit-pin.sh [--root <repo>] [--proof-gate <path>] [--merge-gate-config <path>]
#
# Reads the package version (`- Package: agent-kit \`X.Y.Z\``) and sha256 digests
# (`<64 hex>  .cursor/bin/<name>`) from <repo>/.cursor/agent-kit.md, compares
# the files on disk, checks .cursor/catalog.yaml package.version when present,
# verifies the overlay meets the minimum proof-gate version floor (0.1.155) and
# carries the Bubblewrap v3 verification-proof contract markers expected by
# bin/fm-merge-gate-preconditions.sh, and (when --proof-gate or
# --merge-gate-config is given) fails closed if the proof-gate ak-gate.mjs or
# ak_gate_sha256 pin diverges from the vendored overlay.
# Non-network. Requires `shasum -a 256` or `sha256sum` (and `jq` for --merge-gate-config).
set -euo pipefail
export LC_ALL=C

ROOT="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
MIN_PROOF_GATE_VERSION="0.1.155"
ROOT_SET=0
PROOF_GATE=""
PROOF_GATE_SET=0
MERGE_GATE_CONFIG=""
MERGE_GATE_CONFIG_SET=0

usage() {
  printf 'Usage: %s [--root <repo>] [--proof-gate <path>] [--merge-gate-config <path>]\n' "$(basename -- "$0")" >&2
  exit 2
}

fail() {
  printf 'fm-agent-kit-pin: %s\n' "$1" >&2
  exit 1
}

while [ $# -gt 0 ]; do
  case "$1" in
    --root)
      [ $# -ge 2 ] && [ -n "$2" ] && [ "$ROOT_SET" -eq 0 ] || usage
      [ -d "$2" ] || fail "root directory not found: $2"
      ROOT="$(CDPATH='' cd -- "$2" && pwd)"
      ROOT_SET=1
      shift 2
      ;;
    --proof-gate)
      [ $# -ge 2 ] && [ -n "$2" ] && [ "$PROOF_GATE_SET" -eq 0 ] || usage
      PROOF_GATE=$2
      PROOF_GATE_SET=1
      shift 2
      ;;
    --merge-gate-config)
      [ $# -ge 2 ] && [ -n "$2" ] && [ "$MERGE_GATE_CONFIG_SET" -eq 0 ] || usage
      MERGE_GATE_CONFIG=$2
      MERGE_GATE_CONFIG_SET=1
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
  local file=$1 digest
  if command -v shasum >/dev/null 2>&1; then
    digest=$(shasum -a 256 < "$file" | awk '{print $1}') || return 1
  elif command -v sha256sum >/dev/null 2>&1; then
    digest=$(sha256sum < "$file" | awk '{print $1}') || return 1
  else
    printf 'fm-agent-kit-pin: shasum or sha256sum is required\n' >&2
    return 1
  fi
  [[ "$digest" =~ ^[0-9a-f]{64}$ ]] || return 1
  printf '%s\n' "$digest"
}

count_lines() {
  local text=$1
  if [ -z "$text" ]; then
    printf '0\n'
    return 0
  fi
  printf '%s\n' "$text" | grep -c . || true
}

semver_valid() { # canonical X.Y.Z without leading zeros
  [[ "$1" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]]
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

check_parent_non_symlink() { # <path> <label>
  local p=$1 parent label=$2
  case "$p" in
    */./* | */../* | */. | */.. | ../* | .. | *$'\n'* | *$'\r'*)
      fail "$label contains unsafe path segments: $p"
      ;;
  esac
  parent=$(dirname -- "$p")
  [ -d "$parent" ] && [ ! -L "$parent" ] || fail "$label parent directory is missing or a symlink: $parent"
}

check_safe_abs_path() { # <path> <label>
  local p=$1 label=$2
  case "$p" in
    /*) ;;
    *) fail "$label must be an absolute path: $p" ;;
  esac
  case "$p" in
    / | */ | *//* | */.. | */../* | */. | */./* | *$'\n'* | *$'\r'*)
      fail "$label contains unsafe path segments: $p"
      ;;
  esac
}

check_proof_gate_file() { # <path> <expected-overlay-sha256> <label>
  local target=$1 expected=$2 label=$3 actual
  check_parent_non_symlink "$target" "$label"
  [ -f "$target" ] && [ ! -L "$target" ] || fail "$label is missing or a symlink: $target"
  actual=$(digest_file "$target") || fail "$label unreadable: $target"
  if [ "$actual" != "$expected" ]; then
    fail "$label digest $actual diverges from vendored .cursor/bin/ak-gate.mjs ($expected)"
  fi
}

CURSOR_DIR="$ROOT/.cursor"
BIN_DIR="$CURSOR_DIR/bin"
MANIFEST="$CURSOR_DIR/agent-kit.md"
CATALOG="$CURSOR_DIR/catalog.yaml"
AK="$BIN_DIR/ak"
AK_JS="$BIN_DIR/ak.js"
GATE="$BIN_DIR/ak-gate.mjs"

[ -d "$CURSOR_DIR" ] && [ ! -L "$CURSOR_DIR" ] || fail "missing or symlinked .cursor directory"
[ -d "$BIN_DIR" ] && [ ! -L "$BIN_DIR" ] || fail "missing or symlinked .cursor/bin directory"
[ -f "$MANIFEST" ] && [ ! -L "$MANIFEST" ] || fail "missing .cursor/agent-kit.md"
[ -f "$AK" ] && [ ! -L "$AK" ] || fail "missing .cursor/bin/ak"
[ -f "$AK_JS" ] && [ ! -L "$AK_JS" ] || fail "missing .cursor/bin/ak.js"
[ -f "$GATE" ] && [ ! -L "$GATE" ] || fail "missing .cursor/bin/ak-gate.mjs"

# Read manifest once to avoid intra-check TOCTOU across version and digest parsing.
manifest_text=$(tr -d '\r' < "$MANIFEST") || fail "unreadable .cursor/agent-kit.md"

# shellcheck disable=SC2016 # Backticks are literal markdown syntax.
recorded_version=$(printf '%s\n' "$manifest_text" | sed -n 's/^- Package: agent-kit `\([^`]*\)`$/\1/p')
expected_ak=$(printf '%s\n' "$manifest_text" | sed -n 's/^\([0-9a-f]\{64\}\)  \.cursor\/bin\/ak$/\1/p')
expected_ak_js=$(printf '%s\n' "$manifest_text" | sed -n 's/^\([0-9a-f]\{64\}\)  \.cursor\/bin\/ak\.js$/\1/p')
expected_gate=$(printf '%s\n' "$manifest_text" | sed -n 's/^\([0-9a-f]\{64\}\)  \.cursor\/bin\/ak-gate\.mjs$/\1/p')

[ "$(count_lines "$recorded_version")" = 1 ] || fail "need exactly one recorded package version in .cursor/agent-kit.md"
semver_valid "$recorded_version" || fail "invalid recorded package version in .cursor/agent-kit.md: $recorded_version"
[ "$(count_lines "$expected_ak")" = 1 ] || fail "need exactly one recorded digest for .cursor/bin/ak"
[ "$(count_lines "$expected_ak_js")" = 1 ] || fail "need exactly one recorded digest for .cursor/bin/ak.js"
[ "$(count_lines "$expected_gate")" = 1 ] || fail "need exactly one recorded digest for .cursor/bin/ak-gate.mjs"

if ! semver_ge "$recorded_version" "$MIN_PROOF_GATE_VERSION"; then
  fail "overlay agent-kit $recorded_version is below minimum proof-gate version $MIN_PROOF_GATE_VERSION"
fi

if [ -e "$CATALOG" ] || [ -L "$CATALOG" ]; then
  [ -f "$CATALOG" ] && [ ! -L "$CATALOG" ] || fail ".cursor/catalog.yaml must be a regular non-symlink file"
  catalog_version=$(tr -d '\r' < "$CATALOG" | awk '
    /^package:[[:space:]]*$/ { in_pkg = 1; next }
    in_pkg && /^[^[:space:]#]/ { in_pkg = 0 }
    in_pkg && /^[[:space:]]+version:[[:space:]]*/ {
      sub(/^[[:space:]]+version:[[:space:]]*/, "")
      sub(/[[:space:]]*$/, "")
      gsub(/^["'\'']|["'\'']$/, "")
      print
    }
  ')
  [ "$(count_lines "$catalog_version")" = 1 ] || fail "need exactly one package.version in .cursor/catalog.yaml"
  if [ "$catalog_version" != "$recorded_version" ]; then
    fail ".cursor/catalog.yaml version $catalog_version diverges from .cursor/agent-kit.md ($recorded_version)"
  fi
fi

actual_ak=$(digest_file "$AK") || fail ".cursor/bin/ak unreadable"
actual_ak_js=$(digest_file "$AK_JS") || fail ".cursor/bin/ak.js unreadable"
actual_gate=$(digest_file "$GATE") || fail ".cursor/bin/ak-gate.mjs unreadable"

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
# proof-gate contract expected by bin/fm-merge-gate-preconditions.sh, and
# re-verify its digest after inspection to close intra-check TOCTOU.
for marker in runner-verifier-attestation supervisor-readback-bubblewrap-v3; do
  if ! grep -Fq -- "$marker" "$GATE"; then
    fail ".cursor/bin/ak-gate.mjs does not implement required proof-gate contract marker: $marker"
  fi
done
recheck_gate=$(digest_file "$GATE") || fail ".cursor/bin/ak-gate.mjs unreadable"
[ "$recheck_gate" = "$actual_gate" ] || fail ".cursor/bin/ak-gate.mjs changed during verification"

if [ "$PROOF_GATE_SET" -eq 1 ]; then
  check_proof_gate_file "$PROOF_GATE" "$actual_gate" "proof-gate ak-gate.mjs"
fi

if [ "$MERGE_GATE_CONFIG_SET" -eq 1 ]; then
  command -v jq >/dev/null 2>&1 || fail "jq is required for --merge-gate-config"
  check_parent_non_symlink "$MERGE_GATE_CONFIG" "merge-gate config"
  [ -f "$MERGE_GATE_CONFIG" ] && [ ! -L "$MERGE_GATE_CONFIG" ] \
    || fail "merge-gate config is missing or a symlink: $MERGE_GATE_CONFIG"
  # Validate and extract verification_proof in a single jq pass (aligned with
  # bin/fm-merge-gate-preconditions.sh:145-163) to prevent fail-open schemas or TOCTOU.
  if ! parsed_vp=$(jq -r -e -s '
    if length != 1 or (.[0] | type != "object") then
      error("invalid-root")
    elif (.[0] | has("verification_proof") | not) then
      "absent\u001f\u001f"
    else
      .[0].verification_proof |
      if (type != "object")
        or (.mode | type != "string" or (IN("runner-attestation", "ak-gate", "both") | not))
        or (if has("ak_gate") then (.ak_gate | type != "string" or (test("^/") | not) or test("[[:cntrl:]]")) else (.mode == "ak-gate" or .mode == "both") end)
        or (if has("ak_gate_sha256") then (.ak_gate_sha256 | type != "string" or length != 64 or (test("^[0-9a-f]{64}$") | not)) else false end)
      then
        error("invalid-vp")
      else
        [.mode, (.ak_gate // ""), (.ak_gate_sha256 // "")] | join("\u001f")
      end
    end
  ' < "$MERGE_GATE_CONFIG" 2>/dev/null); then
    fail "invalid merge-gate config or verification_proof schema: $MERGE_GATE_CONFIG"
  fi
  IFS=$'\x1f' read -r vp_mode vp_gate vp_gate_sha <<< "$parsed_vp"
  if [ "$vp_mode" != "absent" ]; then
    if [ -n "$vp_gate" ]; then
      check_safe_abs_path "$vp_gate" "merge-gate config verification_proof.ak_gate"
      check_proof_gate_file "$vp_gate" "$actual_gate" "merge-gate config verification_proof.ak_gate"
    fi
    if [ -n "$vp_gate_sha" ] && [ "$vp_gate_sha" != "$actual_gate" ]; then
      fail "merge-gate config verification_proof.ak_gate_sha256 ($vp_gate_sha) diverges from vendored .cursor/bin/ak-gate.mjs ($actual_gate)"
    fi
  fi
fi

printf 'fm-agent-kit-pin: ok version=%s ak=%s ak.js=%s ak-gate.mjs=%s\n' "$recorded_version" "$actual_ak" "$actual_ak_js" "$actual_gate"
