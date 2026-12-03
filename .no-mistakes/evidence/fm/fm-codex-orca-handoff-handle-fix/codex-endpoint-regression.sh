#!/bin/bash
set -u
. tests/lib.sh
fm_test_run() { test_daemon_served_codex_handoff_uses_verified_launch; }
. tests/fm-successor-endpoint.test.sh
