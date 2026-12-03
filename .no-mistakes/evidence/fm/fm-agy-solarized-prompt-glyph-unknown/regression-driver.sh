#!/bin/bash
set -u
. "$PWD/tests/lib.sh"
. "$1"
ESC=$(printf '\033')
assert_screen() {
  local label=$1 want=$2 out
  shift 2
  out=$(fm_composer_classify_screen "$@")
  [ "$out" = "$want" ] || fail "$label: expected $want, got '$out'"
  out=$(LC_ALL=C fm_composer_classify_screen "$@")
  [ "$out" = "$want" ] || fail "$label under LC_ALL=C: expected $want, got '$out'"
}

test_matrix_agy_solarized_prompt_glyph_and_mode_placeholder() {
  # Sanitized from live AGY 1.5.22 Herdr captures (2026-12-02): the prompt
  # glyph is Solarized Blue 38;2;38;139;210 (luminance 116.89, below the 128
  # ghost ceiling), the mode placeholder and footer are Solarized base01
  # 38;2;101;123;131, and the rules are Solarized base2 38;2;238;232;213.
  # Only the separator, prompt, placeholder, rewind, and footer rows are
  # kept; no transcript rows from the captures are reproduced.
  local rule agy_idle agy_working pi_idle caps_styled caps_plain caps_tmux
  local blue empty_row auto_row auto_full typed_row footer busy_footer rewind
  local screen
  rule=$(printf '%.0s─' $(seq 1 54))
  agy_idle=$(printf 'agy\tidle')
  agy_working=$(printf 'agy\tworking')
  pi_idle=$(printf 'pi\tidle')
  caps_styled=$'styled=1\ncursor=0\nidentity=1'
  caps_plain=$'styled=0\ncursor=0\nidentity=1'
  caps_tmux=$'styled=1\ncursor=1\nidentity=1'
  blue="${ESC}[38;2;38;139;210m"
  empty_row="${ESC}[0m${blue}>${ESC}[0m"
  auto_row="${ESC}[0m${blue}>${ESC}[0m ${ESC}[0m${ESC}[38;2;101;123;131mAuto mode: edits & safe commands auto-approved (...${ESC}[0m"
  auto_full="${ESC}[0m${blue}>${ESC}[0m ${ESC}[0m${ESC}[38;2;101;123;131mAuto mode: edits & safe commands auto-approved (shift+tab to cycle)${ESC}[0m"
  typed_row="${ESC}[0m${blue}>${ESC}[0m fix the login bug"
  footer="${ESC}[0m${ESC}[38;2;101;123;131m? for shortcuts${ESC}[0m           ${ESC}[0m${ESC}[38;2;203;75;22mauto${ESC}[0m${ESC}[38;2;101;123;131m · Gemini 4 Neon · xhigh${ESC}[0m"
  busy_footer="${ESC}[0m${ESC}[38;2;101;123;131mesc to cancel${ESC}[0m           ${ESC}[0m${ESC}[38;2;101;123;131m · Gemini 4 Neon · xhigh${ESC}[0m"
  rewind="${ESC}[0m${ESC}[38;2;101;123;131m  press esc again to rewind${ESC}[0m"
  # Case a: Solarized Blue empty prompt between rules, idle footer below.
  screen=$(printf 'transcript\n%s\n%s\n%s\n%s' "$rule" "$empty_row" "$rule" "$footer")
  assert_screen "agy solarized empty on herdr styled" empty "$caps_styled" "$screen" '' "$agy_idle"
  assert_screen "agy solarized empty on herdr plain" empty "$caps_plain" "$screen" '' "$agy_idle"
  screen=$(printf 'transcript\n%s\n>\n%s\n? for shortcuts           auto · Gemini 4 Neon · xhigh' "$rule" "$rule")
  assert_screen "agy plain-text empty" empty "$caps_styled" "$screen" '' "$agy_idle"
  assert_screen "agy plain-text empty unstyled" empty "$caps_plain" "$screen" '' "$agy_idle"
  # Case b: mode placeholder on the prompt row, rewind hint below the rule.
  screen=$(printf 'transcript\n%s\n%s\n%s\n%s\n%s' "$rule" "$auto_row" "$rule" "$rewind" "$footer")
  assert_screen "agy auto-mode rewind on herdr styled" empty "$caps_styled" "$screen" '' "$agy_idle"
  assert_screen "agy auto-mode rewind on herdr plain" empty "$caps_plain" "$screen" '' "$agy_idle"
  screen=$(printf 'transcript\n%s\n%s\n%s\n%s' "$rule" "$auto_full" "$rule" "$footer")
  assert_screen "agy auto-mode full placeholder styled" empty "$caps_styled" "$screen" '' "$agy_idle"
  assert_screen "agy auto-mode full placeholder plain" empty "$caps_plain" "$screen" '' "$agy_idle"
  screen=$(printf 'transcript\n%s\n%s\n%s\n%s' "$rule" "$auto_row" "$rule" "$footer")
  assert_screen "agy auto-mode without rewind styled" empty "$caps_styled" "$screen" '' "$agy_idle"
  screen=$(printf 'transcript\n%s\n%s\n%s\n%s' "$rule" "$empty_row" "$rule" "$footer")
  assert_screen "agy solarized empty on tmux" empty "$caps_tmux" "$screen" 2 "$agy_idle"
  screen=$(printf 'transcript\n%s\n%s\n%s\n%s\n%s' "$rule" "$auto_row" "$rule" "$rewind" "$footer")
  assert_screen "agy auto-mode rewind on tmux" empty "$caps_tmux" "$screen" 2 "$agy_idle"
  # Real typed text after the blue glyph stays pending in both captures.
  screen=$(printf 'transcript\n%s\n%s\n%s\n%s' "$rule" "$typed_row" "$rule" "$footer")
  assert_screen "agy typed after blue glyph styled" pending "$caps_styled" "$screen" '' "$agy_idle"
  assert_screen "agy typed after blue glyph plain" pending "$caps_plain" "$screen" '' "$agy_idle"
  screen=$(printf 'transcript\n%s\n%s\n%s\n%s' "$rule" \
    "${ESC}[0m${blue}> fix the login bug${ESC}[0m" "$rule" "$footer")
  assert_screen "agy typed in glyph colour styled" pending "$caps_styled" "$screen" '' "$agy_idle"
  screen=$(printf 'transcript\n%s\n%s\n%s\n%s\n%s' "$rule" \
    "${ESC}[0m${blue}>${ESC}[0m Auto mode: edits & safe commands auto-approved (shift+tab to cycle) extra words" \
    "$rule" "$rewind" "$footer")
  assert_screen "agy placeholder plus extra text is pending" pending "$caps_styled" "$screen" '' "$agy_idle"
  assert_screen "agy placeholder plus extra text plain is pending" pending "$caps_plain" "$screen" '' "$agy_idle"
  local draft caps cursor_row
  for draft in \
    "${ESC}[38;2;101;123;131mextra ${ESC}[0mAuto mode: edits & safe commands auto-approved (shift+tab to cycle)" \
    "Auto mode: edits & ${ESC}[38;2;101;123;131mextra ${ESC}[0msafe commands auto-approved (shift+tab to cycle)" \
    "Auto mode: edits & safe commands auto-approved (shift+tab to cycle)${ESC}[38;2;101;123;131m extra${ESC}[0m"; do
    screen=$(printf 'transcript\n%s\n%s %s\n%s\n%s' "$rule" "$empty_row" "$draft" "$rule" "$footer")
    for caps in "$caps_styled" "$caps_plain" "$caps_tmux"; do
      cursor_row=''
      [ "$caps" != "$caps_tmux" ] || cursor_row=2
      assert_screen "agy muted draft around placeholder remains pending" pending "$caps" "$screen" "$cursor_row" "$agy_idle"
    done
  done
  screen=$(printf 'transcript\n%s\n%s\n%s\n%s\n%s' "$rule" "$auto_full" \
    "${ESC}[38;2;101;123;131mextra${ESC}[0m" "$rule" "$footer")
  for caps in "$caps_styled" "$caps_plain" "$caps_tmux"; do
    cursor_row=''
    [ "$caps" != "$caps_tmux" ] || cursor_row=3
    assert_screen "agy muted continuation remains pending" pending "$caps" "$screen" "$cursor_row" "$agy_idle"
  done
  # Busy, missing, and unrecognized footers keep the strict unknown.
  screen=$(printf 'transcript\n%s\n%s\n%s\n%s' "$rule" "$empty_row" "$rule" "$busy_footer")
  assert_screen "agy busy footer stays unknown" unknown "$caps_styled" "$screen" '' "$agy_working"
  screen=$(printf 'transcript\n%s\n%s\n%s\n%s\n%s' "$rule" "$auto_row" "$rule" "$rewind" "$busy_footer")
  assert_screen "agy rewind over busy footer stays unknown" unknown "$caps_styled" "$screen" '' "$agy_idle"
  screen=$(printf 'transcript\n%s\n%s\n%s' "$rule" "$empty_row" "$rule")
  assert_screen "agy missing footer stays unknown" unknown "$caps_styled" "$screen" '' "$agy_idle"
  screen=$(printf 'transcript\n%s\n%s\n%s\nsome other footer' "$rule" "$empty_row" "$rule")
  assert_screen "agy unrecognized footer stays unknown" unknown "$caps_styled" "$screen" '' "$agy_idle"
  screen=$(printf 'transcript\n%s\n%s\n%s\n%s\n%s' "$rule" "$empty_row" "$rule" "$rewind" "$rewind")
  assert_screen "agy double rewind stays unknown" unknown "$caps_styled" "$screen" '' "$agy_idle"
  # The placeholder and glyph proofs are anchored to an agy identity.
  screen=$(printf 'transcript\n%s\n%s\n%s\n%s\n%s' "$rule" "$auto_row" "$rule" "$rewind" "$footer")
  assert_screen "agy shape under a non-owner identity stays unknown" unknown "$caps_styled" "$screen" '' "$(printf 'zsh\t')"
  assert_screen "agy placeholder under pi identity stays pending" pending "$caps_plain" "$screen" '' "$pi_idle"
  assert_screen "agy shape with absent identity stays unknown" unknown "$caps_styled" "$screen" '' probe-absent
  pass "matrix: agy Solarized prompt glyph and mode placeholder read empty, typed and busy stay refused"
}


test_matrix_agy_solarized_prompt_glyph_and_mode_placeholder
