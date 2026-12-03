#!/bin/bash
set -eu
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
export CODEX_HOME="$ROOT/.validation/code-home" FM_HOME="$ROOT/.validation/lab2" BASH_ENV="$ROOT/.validation/ack-env.sh"
exec /opt/homebrew/bin/codex app-server --listen "$(cat "$ROOT/.validation/guard-address")" --managed-daemon
