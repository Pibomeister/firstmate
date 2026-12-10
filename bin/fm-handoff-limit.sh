#!/usr/bin/env bash
# fm-handoff-limit.sh <backend> <terminal>
# Reads a primary's recorded terminal once and says whether it still shows
# its usage limit. A machine-watchdog takeover of a primary starts from a
# primary the watchdog saw stopped at a usage limit (bin/fm-watchdog.sh,
# supervisor failover), and that limit can clear while the successor is chosen
# and launched; fm_handoff_predecessor_at_limit in bin/fm-handoff-lib.sh runs
# this before the launch and again at the transfer.
# The read is the watchdog's own: the viewport where the backend has one, else
# the last 60 rows, judged for a usage-limit dialog (fm_wd_observe_dialog) or
# the auto-wait footer (fm_wd_usage_limit_autowait). It bypasses the Orca CLI
# cache, so it never replays an earlier screen, and it is bounded to 10
# seconds. It prints nothing and changes nothing.
# Exit 0: the limit still shows. 1: the screen shows no limit, so the primary
# resumed. 2: no usable endpoint, or a screen that cannot be read in time or
# reads blank.
set -u
case "${1:-}" in
  -h|--help) sed -n '2,${/^#/!q;p;}' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
esac
backend=${1:-} terminal=${2:-}
case "$backend" in ''|unknown|*[!A-Za-z0-9_-]*) exit 2 ;; esac
case "$terminal" in ''|unknown|*[!A-Za-z0-9_.:%-]*) exit 2 ;; esac
export FM_ORCA_CLI_CACHE=0
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 2
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh" || exit 2
# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh" || exit 2
# shellcheck source=bin/fm-composer-lib.sh
. "$SCRIPT_DIR/fm-composer-lib.sh" || exit 2
# shellcheck source=bin/fm-watchdog-lib.sh
. "$SCRIPT_DIR/fm-watchdog-lib.sh" || exit 2
if fm_backend_visible_capture_supported "$backend"; then
  screen=$(fm_run_timed_fn 10 fm_backend_visible_capture "$backend" "$terminal" 2>/dev/null </dev/null) || exit 2
else
  screen=$(fm_run_timed_fn 10 fm_backend_capture "$backend" "$terminal" 60 2>/dev/null </dev/null) || exit 2
fi
[ -n "$(printf '%s' "$screen" | tr -d '[:space:]')" ] || exit 2
dialog=$(fm_wd_observe_dialog "$screen" 2>/dev/null) || dialog=
fm_wd_usage_limit_kind "$dialog" && exit 0
fm_wd_usage_limit_autowait "$screen" && exit 0
exit 1
