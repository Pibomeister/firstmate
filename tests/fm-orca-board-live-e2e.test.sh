#!/usr/bin/env bash
# tests/fm-orca-board-live-e2e.test.sh - live drift guard for the Orca item
# read surface that bin/fm-orca-board.sh depends on.
#
# The portable suite (tests/fm-orca-board.test.sh) pins the preview's logic
# against fixture pages, so it cannot notice the installed Orca changing the
# JSON `orca bot item list/show` returns. This guard runs the preview against
# the real local Orca and checks its answer against Orca's own.
#
# It spends no model tokens and writes nothing: the only Orca commands run are
# `orca bot item list` and `orca bot item show`, and the policy it uses emits
# status only, so no item text is printed.
#
#   FM_ORCA_BOARD_LIVE_BOT=<bot name> bash tests/fm-orca-board-live-e2e.test.sh
#
# Without FM_ORCA_BOARD_LIVE_BOT it reports a skip, because it cannot guess
# which bot to read. FM_ORCA_BOARD_LIVE=1 makes a missing bot name or a
# missing orca CLI a failure instead; FM_ORCA_BOARD_LIVE=0 turns it off.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

fm_live_gate default-on FM_ORCA_BOARD_LIVE orca jq
BOT=${FM_ORCA_BOARD_LIVE_BOT:-}
if [ -z "$BOT" ]; then
  [ "${FM_ORCA_BOARD_LIVE:-}" != 1 ] || fail "FM_ORCA_BOARD_LIVE=1 needs FM_ORCA_BOARD_LIVE_BOT=<bot name>"
  printf 'skip: live: FM_ORCA_BOARD_LIVE_BOT names no bot to read\n'
  exit 0
fi

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP_ROOT=$(fm_test_tmproot fm-orca-board-live) || fail "no scratch root"
printf '# orca %s\n' "$(orca --version 2>/dev/null | head -n 1)"

orca bot item list --bot "$BOT" --all --json > "$TMP_ROOT/list.json" 2>/dev/null \
  || fail "orca bot item list --bot <bot> --all --json failed"
bot_id=$(jq -r '.result.botId // empty' "$TMP_ROOT/list.json")
total=$(jq -r '[.result.counts[]?] | add // 0' "$TMP_ROOT/list.json")
[ -n "$bot_id" ] || fail "the list result carries no botId"
[ "$total" -gt 0 ] || fail "the bot has no items, so the guard would check nothing"

printf 'host = live\nbot = %s\nbot_id = %s\nmode = all\nfields = status\n' "$BOT" "$bot_id" > "$TMP_ROOT/policy"
out=$("$ROOT/bin/fm-orca-board.sh" plan --bot "$BOT" --policy "$TMP_ROOT/policy" --now 2026-01-02T03:04:05Z) \
  || fail "the preview failed against the live Orca"
assert_contains "$out" "items read: $total; opted in: $total; not opted in: 0; rendered: $total; withheld: 0" \
  "every item Orca counts for the bot is read, across list pages"
assert_equals "$total" "$(grep -c '^item live\.' <<<"$out")" "one block per item"

# Every open card on the first list page must appear under its own item key
# with the ask event id Orca reports.
cards=0
while IFS=' ' read -r uid ask; do
  [ -n "$uid" ] || continue
  cards=$((cards + 1))
  grep -q "^labels: source=orca item=live\.$uid .* ask=$ask help=open\$" <<<"$out" \
    || fail "an item with an open card is not rendered with its ask event id"
done <<EOF2
$(jq -r '.result.items[] | select(.question != null) | "\(.uid) \(.question.eventId)"' "$TMP_ROOT/list.json")
EOF2
printf '# items=%s open cards checked=%s\n' "$total" "$cards"
pass "the preview reads every item of a live bot and reports each open card's ask event"
