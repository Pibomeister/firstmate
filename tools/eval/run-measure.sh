#!/usr/bin/env bash
# Cross-platform launcher for the fleet-heartbeat-snapshot-overhead eval harness.
# Runs natively on Linux/WSL/macOS, and delegates into WSL Ubuntu when invoked
# from Windows Git Bash / MSYS (where jq and Linux bash/python3 live in WSL).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

case "$(uname -s)" in
  MINGW*|MSYS*|CYGWIN*)
    win_root="$(cygpath -m "$REPO_ROOT" 2>/dev/null || printf '%s' "$REPO_ROOT")"
    drive="${win_root%%:*}"
    drive="$(printf '%s' "$drive" | tr '[:upper:]' '[:lower:]')"
    rest="${win_root#*:}"
    wsl_root="/mnt/${drive}${rest}"
    exec wsl.exe -- python3 "${wsl_root}/tools/eval/measure_heartbeat_snapshot.py" --repo-root "${wsl_root}" "$@"
    ;;
  *)
    exec python3 "${SCRIPT_DIR}/measure_heartbeat_snapshot.py" --repo-root "${REPO_ROOT}" "$@"
    ;;
esac
