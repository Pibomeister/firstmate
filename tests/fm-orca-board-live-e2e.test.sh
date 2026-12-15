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
# `orca bot item list` and `orca bot item show`. Its first check uses a
# status-only policy; its second also reads question text, which it compares
# in scratch files and never prints.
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

# Read every list page: an open card is just as likely to sit past the
# first page, and the checks below choose from the whole list. Fail closed
# on an unreadable page, a bot change, a repeating cursor, or no end.
: > "$TMP_ROOT/items.ndjson"
cursor=; pages=0; seen_cursors=$'\n'; bot_id=
while :; do
  pages=$((pages + 1))
  [ "$pages" -le 200 ] || fail "the item list did not end"
  if [ -z "$cursor" ]; then
    orca bot item list --bot "$BOT" --all --json > "$TMP_ROOT/list-page.json" 2>/dev/null \
      || fail "orca bot item list --bot <bot> --all --json failed"
  else
    orca bot item list --bot "$BOT" --all --json --cursor "$cursor" > "$TMP_ROOT/list-page.json" 2>/dev/null \
      || fail "orca bot item list --bot <bot> --all --json --cursor failed"
  fi
  jq -se 'length == 1 and (.[0] | .ok == true and (.result.botId | type) == "string" and (.result.botId | test("\\A[^\\p{Cc}\\p{Z}]+\\z")) and (.result.items | type) == "array" and (.result.nextCursor == null or ((.result.nextCursor | type) == "string" and (.result.nextCursor | test("\\A[^\\p{Cc}\\p{Z}]+\\z")))))' \
    "$TMP_ROOT/list-page.json" >/dev/null 2>&1 || fail "an Orca list page was not usable"
  page_bot=$(jq -r '.result.botId' "$TMP_ROOT/list-page.json") \
    || fail "an Orca list page could not be read"
  if [ -z "$bot_id" ]; then
    bot_id=$page_bot
    cp "$TMP_ROOT/list-page.json" "$TMP_ROOT/list.json"
  else
    [ "$page_bot" = "$bot_id" ] || fail "an Orca list page belongs to a different bot"
  fi
  jq -c '.result.items[]' "$TMP_ROOT/list-page.json" >> "$TMP_ROOT/items.ndjson" \
    || fail "an Orca list page could not be read"
  cursor=$(jq -r '.result.nextCursor // empty' "$TMP_ROOT/list-page.json") \
    || fail "an Orca list page could not be read"
  [ -n "$cursor" ] || break
  case "$seen_cursors" in *$'\n'"$cursor"$'\n'*) fail "the Orca item list cursor did not advance" ;; esac
  seen_cursors="$seen_cursors$cursor"$'\n'
done
jq -cs '{result: {items: .}}' "$TMP_ROOT/items.ndjson" > "$TMP_ROOT/list-all.json" \
  || fail "the Orca item list could not be combined"
total=$(jq -r '[.result.counts[]?] | add // 0' "$TMP_ROOT/list.json")
[ -n "$bot_id" ] || fail "the list result carries no botId"
[ "$total" -gt 0 ] || fail "the bot has no items, so the guard would check nothing"

printf 'host = live\nbot = %s\nbot_id = %s\nmode = all\nfields = status\n' "$BOT" "$bot_id" > "$TMP_ROOT/policy"
out=$("$ROOT/bin/fm-orca-board.sh" plan --bot "$BOT" --policy "$TMP_ROOT/policy" --now 2026-01-02T03:04:05Z) \
  || fail "the preview failed against the live Orca"
assert_contains "$out" "items read: $total; opted in: $total; not opted in: 0; rendered: $total; withheld: 0" \
  "every item Orca counts for the bot is read, across list pages"
assert_equals "$total" "$(grep -c '^item live\.' <<<"$out")" "one block per item"

# Every open card on any list page must appear under its own item key
# with the ask event id Orca reports.
cards=0
while IFS=' ' read -r uid ask; do
  [ -n "$uid" ] || continue
  cards=$((cards + 1))
  grep -q "^labels: source=orca item=live\.$uid .* ask=$ask help=open\$" <<<"$out" \
    || fail "an item with an open card is not rendered with its ask event id"
done <<EOF2
$(jq -r '.result.items[] | select(.question != null) | "\(.uid) \(.question.eventId)"' "$TMP_ROOT/list-all.json")
EOF2
printf '# items=%s open cards checked=%s\n' "$total" "$cards"
pass "the preview reads every item of a live bot and reports each open card's ask event"

# A two-item allowlist: the first item with an open card plus one other item.
# The card item's question lines must equal what Orca's own card and ask event
# say, derived here from `item show` without the preview. Item text is compared
# but never printed.
card_n=$(jq -r '[.result.items[] | select((.question.decisions // []) | length > 0)][0].number // empty' "$TMP_ROOT/list-all.json")
card_uid=$(jq -r '[.result.items[] | select((.question.decisions // []) | length > 0)][0].uid // empty' "$TMP_ROOT/list-all.json")
other_uid=$(jq -r --arg u "$card_uid" '[.result.items[] | select(.uid != $u)][0].uid // empty' "$TMP_ROOT/list-all.json")
if [ -z "$card_uid" ] || [ -z "$other_uid" ]; then
  [ "${FM_ORCA_BOARD_LIVE:-}" != 1 ] || fail "the bot has no open card plus a second item, so the allowlist check would check nothing"
  printf 'skip: live: the bot has no open card plus a second item to compare\n'
  exit 0
fi
printf 'host = live\nbot = %s\nbot_id = %s\nmode = allowlist\nitems = live.%s, live.%s\nfields = status, question\n' \
  "$BOT" "$bot_id" "$card_uid" "$other_uid" > "$TMP_ROOT/policy-two"
"$ROOT/bin/fm-orca-board.sh" plan --bot "$BOT" --policy "$TMP_ROOT/policy-two" --now 2026-01-02T03:04:05Z > "$TMP_ROOT/two.out" \
  || fail "the two-item preview failed against the live Orca"
assert_equals "$(printf 'item live.%s\nitem live.%s\n' "$card_uid" "$other_uid" | sort)" "$(grep '^item ' "$TMP_ROOT/two.out" | sort)" \
  "a two-item allowlist renders exactly those two items"

: > "$TMP_ROOT/events.ndjson"
cursor=; pages=0; ask_page=none
while :; do
  pages=$((pages + 1))
  [ "$pages" -le 200 ] || fail "the item's event history did not end"
  if [ -z "$cursor" ]; then
    orca bot item show "$card_n" --json > "$TMP_ROOT/page.json" 2>/dev/null || fail "orca bot item show failed"
    cp "$TMP_ROOT/page.json" "$TMP_ROOT/first.json"
  else
    orca bot item show "$card_n" --json --after "$cursor" > "$TMP_ROOT/page.json" 2>/dev/null || fail "orca bot item show --after failed"
  fi
  if jq -e --slurpfile first "$TMP_ROOT/first.json" 'any(.result.events[]; .id == $first[0].result.item.question.eventId)' "$TMP_ROOT/page.json" >/dev/null; then
    ask_page=$pages
  fi
  jq -c '.result.events[]' "$TMP_ROOT/page.json" >> "$TMP_ROOT/events.ndjson"
  cursor=$(jq -r '.result.nextCursor // empty' "$TMP_ROOT/page.json")
  [ -n "$cursor" ] || break
done
jq -rs --slurpfile first "$TMP_ROOT/first.json" '
  $first[0].result.item.question as $card
  | ([.[] | select(.id == $card.eventId) | .data.ask.questions?][0] // []) as $asked
  | $card.decisions[] | . as $d
  | [$asked | to_entries[] | select(.value.prompt == $d.question) | .key] as $at
  | (if ($at | length) == 1 then "q\($at[0])" else "q?" end)
    + ": " + ($d.question | gsub("[\\p{Cc}\\p{Cf}\\s]+"; " ") | sub("^ "; "") | sub(" $"; ""))' \
  "$TMP_ROOT/events.ndjson" > "$TMP_ROOT/expected-questions"
awk -v k="item live.$card_uid" '$0 == k {on = 1; next} /^item / {on = 0} on && /^  q[0-9?]+: / {sub(/^  /, ""); print}' \
  "$TMP_ROOT/two.out" > "$TMP_ROOT/actual-questions"
[ -s "$TMP_ROOT/expected-questions" ] || fail "Orca's card for the item carries no question to compare"
cmp -s "$TMP_ROOT/expected-questions" "$TMP_ROOT/actual-questions" \
  || fail "the card item's question lines differ from Orca's own card and ask event (text withheld)"
printf '# card item: questions compared=%s event pages=%s ask event on page %s\n' \
  "$(wc -l < "$TMP_ROOT/expected-questions" | tr -d ' ')" "$pages" "$ask_page"
pass "a two-item allowlist renders exactly those items and the open question matches Orca's card"
