#!/usr/bin/env bash
# fm-leash-fallback-needed.sh - precheck for a fallback supervision automation.
#
# A fallback automation (for example a Droid copy of a Claude supervision
# round) should run when the primary round cannot: either the primary's
# provider is out of quota, or the primary's recent scheduled runs did not
# launch. This script answers that question for an Orca automation precheck.
#
# Usage:
#   fm-leash-fallback-needed.sh --automation <primary-id> --quota-check <path>
#                               [--failures <n>] [--timeout <seconds>]
#
# Exit 0 (run the fallback) when either:
#   - <path> exits 1 (the primary's provider is out of quota), or
#   - the newest <n> settled runs (the CLI lists runs newest first) of <primary-id> (default 2) all failed to
#     launch. A settled run has any status other than running, pending,
#     queued or scheduled. A run failed to launch when its status is
#     dispatch_failed or failed, or it carries an error and never launched.
#     skipped_precheck and completed runs are not failures.
# Exit 1 (do not run) otherwise, including when the run history cannot be
# read within the bound (default 20 s) or fewer than <n> runs are settled.
# The quota check's own exit 2 (reading unavailable) is not "out".
#
# Environment: FM_LEASH_ORCA_BIN overrides the orca CLI (tests).

set -u

SELF_DIR=$(d=${BASH_SOURCE[0]%/*}; [ "$d" != "${BASH_SOURCE[0]}" ] || d=.; CDPATH='' cd -- "$d" && pwd)
# shellcheck source=bin/fm-timeout-lib.sh
. "$SELF_DIR/fm-timeout-lib.sh"

automation=
quota_check=
failures=2
bound=20
while [ "$#" -gt 0 ]; do
  case "$1" in
    --automation) automation=${2:-}; shift 2 || exit 2 ;;
    --quota-check) quota_check=${2:-}; shift 2 || exit 2 ;;
    --failures) failures=${2:-}; shift 2 || exit 2 ;;
    --timeout) bound=${2:-}; shift 2 || exit 2 ;;
    -h|--help) sed -n '/^# Usage:/,/^# Environment/p' "${BASH_SOURCE[0]}" | sed '$d; s/^# \{0,1\}//'; exit 0 ;;
    *) printf 'fm-leash-fallback-needed: unknown option %s\n' "$1" >&2; exit 2 ;;
  esac
done
if [ -z "$automation" ] || [ -z "$quota_check" ]; then
  printf 'fm-leash-fallback-needed: --automation and --quota-check are required\n' >&2
  exit 2
fi
case "$failures" in ''|*[!0-9]*|0) printf 'fm-leash-fallback-needed: --failures must be a positive integer\n' >&2; exit 2 ;; esac

"$quota_check" </dev/null >/dev/null 2>&1
if [ "$?" -eq 1 ]; then
  printf 'fallback needed: primary provider is out of quota\n'
  exit 0
fi

out=$(fm_run_timed "$bound" "${FM_LEASH_ORCA_BIN:-orca}" automations runs --id "$automation" --limit 10 --json </dev/null 2>/dev/null) || {
  printf 'fallback not needed: run history unreadable\n'
  exit 1
}

printf '%s' "$out" | python3 -I -c '
import json, sys
n = int(sys.argv[1])
try:
    runs = json.load(sys.stdin)["result"]["runs"]
except Exception:
    print("fallback not needed: run history unreadable")
    sys.exit(1)
unsettled = {"running", "pending", "queued", "scheduled"}
settled = [r for r in runs if r.get("status") not in unsettled]
recent = settled[:n]
def failed(r):
    s = r.get("status")
    if s in ("dispatch_failed", "failed"):
        return True
    if s in ("completed", "skipped_precheck"):
        return False
    return bool(r.get("error")) and not r.get("launchedAt")
if len(recent) == n and all(failed(r) for r in recent):
    print("fallback needed: last %d primary runs failed to launch (%s)" % (n, ", ".join(str(r.get("runNumber")) for r in recent)))
    sys.exit(0)
print("fallback not needed")
sys.exit(1)
' "$failures"
