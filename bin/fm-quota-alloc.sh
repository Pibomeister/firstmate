#!/usr/bin/env bash
# fm-quota-alloc.sh - recommend-only quota setup classifier.
#
# Usage: FM_HOME=<home> fm-quota-alloc.sh recommend [--snapshot FILE]
#
# Opt-in. Absent config/quota-alloc.json prints nothing and exits 0, the same
# silence as an unconfigured usage-warner check. Present config is the only
# thing that turns the command on. This command never writes state, never
# launches or relaunches, and never calls handoff or failover.
#
# Recommend reads one quota-axi snapshot and prints one line per seat:
#   seat=… scenario=… action=stay|switch from=… to=… why=… stale=…
# `from` is the seat's current harness:model in config/quota-alloc.json.
# `to` is the harness:model that scenario wants. Worker `to` values come from
# config/crew-dispatch.json rules whose why equals quota-alloc:<id> or that
# prefix plus a non-identifier delimiter, else the first-worked-case constants
# in this header. Captain `to` is
# agy:gemini-4-neon-high for gemini-fresh. Recommend may print the first
# config/supervisor-failover-candidates line and config/merge-review seat=
# values. It never edits those files.
#
# Snapshot. --snapshot FILE is a captured quota-axi default TOON or --json
# document, a regular file, not a symlink. With the flag omitted, one live
# read is quota-axi --json --no-credential-refresh, bounded by
# FM_QUOTA_ALLOC_READ_SECS (default 60; empty, any non-digit, or
# 0/leading-zero falls back to 60). This script never passes
# --allow-keychain-prompt. Classification uses that snapshot as quota-axi
# emitted it. It does not run fm_quota_toon_to_json, which drops
# spendPriority, confidence, limitedBy, and resetsAt.
#
# Scenario table, first worked case:
#   gemini-fresh  AGY gemini group remaining >= switchBackPercent on a fresh
#                 row. Captains on agy gemini-4-neon-high. Workers on Codex
#                 gpt-6.2-sol, then Droid. Helper on Droid glm-5.3-flash.
#                 Droid is crew and scout only.
#   claude-out    Every Claude row's all_models remaining is 0 or
#                 exhausted_now on fresh data, and gemini-fresh did not match.
#                 Captains leave Claude only for AGY when Gemini remaining is
#                 above switchAwayPercent. Otherwise stay why=no-headroom-target.
#                 A claude-out switch is only for a seat currently on Claude.
# gemini-fresh wins when both could apply.
#
# Unknown never authorizes a switch. action=stay when any of these hold:
#   a provider is known only when .state.status is exactly "fresh" and
#   .state.stale is exactly false, .state is missing on a JSON provider row,
#   quotaSemantics.status is partial, attention is present and not an array,
#   attention kind (lowercase, trimmed) is stale, headroom_unknown, or
#   auth_required, detail contains keychain_prompt_required, a needed
#   provider row is missing, the snapshot is malformed, dwell has not
#   elapsed, setupSinceEpoch is omitted (why=dwell-unknown), remaining sits
#   between switch-away and switch-back, a limiting window resets within
#   resetStaySeconds (this bound applies to every switch) and is not
#   exhausted_now, from is "-", a limiting resetsAt is unparsable (including
#   the string unknown or a non-string), scenario is unknown
#   (why=unknown-scenario), or claude-out has no AGY Gemini-scoped headroom
#   above switchAwayPercent. Gemini-fresh and the claude-out AGY check read
#   only Gemini-scoped AGY rows. They do not fall back to all_models.
#   generatedAt missing, unparsable, older than maxSnapshotAgeSeconds
#   (default 900), or more than 60 seconds ahead of now stays
#   why=stale-snapshot. A wanted target of "-" stays why=no-target. A target
#   provider with any applicable known row at 0 percent or exhausted_now, or
#   below the Cursor pool floor, stays why=exhausted-target. A switch target
#   needs at least one known applicable row above 0 percent.
# TOON input still synthesizes state.status=fresh. TOON staleness comes
# only from attention rows. TOON generatedAt is taken from the preamble.
# A missing attention section, fewer or extra attention or quota rows than
# the declared count, or anything but section headers after the counted
# attention rows, is unknown, so stay. A TOON percent outside 0-100 or
# non-numeric, or a second attention section, is unknown, so stay.
#
# Printed key=value tokens (seat keys, harness, model, merge-review seat
# value, first supervisor-failover-candidates line, selected quota-alloc:*
# crew-dispatch harness and model) match ^[A-Za-z0-9._:/@+[\]-]+\z.
# Otherwise exit 2 with no output. Model tokens may include [ and ].
#
# Client seats. The seats map is the only client tag. A kind=client captain,
# worker, or helper never gets a switch recommendation. Personal captain,
# worker, and helper never switch onto a client seat's harness or provider
# lane. A personal target is blocked when its harness equals the client's
# literal harness, or when provider_of of the client harness:model equals
# provider_of of the target, including a pi or pi-signed model with prefix
# codex-native/ mapping to the codex provider. A kind=client seat needs a
# resolvable harness: the harness field, else a map key that is a harness
# name. Without one, recommend prints warn seat=… why=client-seat-no-harness
# and treats that seat as matching every target harness. The command never
# infers client status from paths, pane text, or /status.
#
# Config schema is owned by docs/configuration.md "Quota allocation".
# This header owns flags, the live read, the printed line, and the classifier.
#
# Test seam: FM_TEST_SEAM=1 with FM_NOW fixes the clock (bin/fm-clock-lib.sh).
# FM_NOW must be a canonical non-negative integer with no leading zeros.
#
# Exit status: 0 on recommend, including silence; 2 for usage or invalid
# config; 1 for any other failure.
set -u
export LC_ALL=C

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
ALLOC_CONF="$CONFIG/quota-alloc.json"
READ_SECS=${FM_QUOTA_ALLOC_READ_SECS:-60}
case "$READ_SECS" in
  *[!0-9]*|''|0*) READ_SECS=60 ;;
esac

# shellcheck source=bin/fm-clock-lib.sh
. "$SCRIPT_DIR/fm-clock-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"
# shellcheck source=bin/fm-quota-axi-lib.sh
. "$SCRIPT_DIR/fm-quota-axi-lib.sh"

die() { printf 'fm-quota-alloc: %s\n' "$1" >&2; exit "${2:-2}"; }
usage() {
  awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "${BASH_SOURCE[0]}"
}

# Decode quota-axi default TOON on stdin, keeping spendPriority, limitedBy,
# and resetsAt on each availability row. fm_quota_toon_to_json is not used.
alloc_toon_keep_fields() {
  jq -Rse '
    def valid_preamble:
      ((length == 2) and
       (.[0] | test("^bin: (quota-axi|.*/quota-axi)$")) and
       (.[1] | test("^generatedAt: .+$"))) or
      ((length == 3) and
       (.[0] | test("^bin: (quota-axi|.*/quota-axi)$")) and
       (.[1] | test("^description: .+$")) and
       (.[2] | test("^generatedAt: .+$")));
    def decoded_fields:
      def parse($remaining; $fields):
        if $remaining == "" then $fields
        elif ($remaining | startswith("\"")) then
          ($remaining | capture("^(?<field>\"(?:\\\\.|[^\"])*\")(?<rest>,.*|)$")) as $match |
          ($match.field | fromjson) as $field |
          if $match.rest == "," then $fields + [$field, ""]
          else parse(($match.rest | sub("^,"; "")); $fields + [$field])
          end
        else
          ($remaining | capture("^(?<field>[^,\"]*)(?<rest>,.*|)$")) as $match |
          if $match.rest == "," then $fields + [$match.field, ""]
          else parse(($match.rest | sub("^,"; "")); $fields + [$match.field])
          end
        end;
      parse(.; []);
    def decoded_row: sub("^  "; "") | decoded_fields;
    def key_col($k): if $k == 1 then "accountKey," else "" end;
    def keyed_row($k): if $k == 1 then {provider: .[0], accountKey: .[1]} else {provider: .[0]} end;
    def pct($v):
      (try ($v | tonumber) catch error("non-numeric percent")) as $n |
      if ($n < 0 or $n > 100) then error("percent out of range") else $n end;
    def attention_count($k):
      if . == "attention[0]:" or . == "attention: []" then 0
      else
        capture("^attention\\[(?<count>[1-9][0-9]*)\\]\\{provider," + key_col($k) + "scope,kind,detail,remedy\\}:$").count |
        tonumber
      end;
    (split("\n") | map(select(length > 0))) as $lines |
    ($lines | map(test("^quota\\[[1-9][0-9]*\\]\\{provider,(accountKey,)?scope,effectivePercentRemaining,spendPriority,runway,confidence,limitedBy,resetsAt\\}:$")) | index(true)) as $quota_index |
    if $quota_index == null then error("missing quota section")
    else
      (if ($lines[$quota_index] | contains("{provider,accountKey,")) then 1 else 0 end) as $k |
      ($lines[:$quota_index]) as $head |
      ($lines[$quota_index] | capture("^quota\\[(?<count>[1-9][0-9]*)\\]").count | tonumber) as $quota_count |
      ($lines[($quota_index + 1):($quota_index + 1 + $quota_count)]) as $quota_lines |
      ($quota_index + 1 + $quota_count) as $rest_index |
      ($lines[$rest_index:] | map(test("^attention\\[")) | index(true)) as $att_rel |
      def is_header: test("^[A-Za-z][A-Za-z0-9]*\\[");
      if (($head | valid_preamble) | not) or ($quota_lines | length) != $quota_count then
        error("invalid quota-axi TOON envelope")
      elif $att_rel == null then
        error("missing attention section")
      elif (($lines[$rest_index:] | map(select(test("^attention\\["))) | length) > 1) then
        error("second attention section")
      elif any($lines[$rest_index:$rest_index+$att_rel][]; is_header | not) then
        error("extra quota rows")
      else
        ($lines[$rest_index + $att_rel] | attention_count($k)) as $attention_count |
        $lines[($rest_index + $att_rel + 1):($rest_index + $att_rel + 1 + $attention_count)] as $attention_rows |
        if ($attention_rows | length) != $attention_count then
          error("truncated attention")
        elif any($lines[$rest_index+$att_rel+1+$attention_count:][]; is_header | not) then
          error("trailing attention rows")
        else
          ($quota_lines | map(decoded_row | keyed_row($k) + {
            scope: .[1 + $k],
            effectivePercentRemaining: pct(.[2 + $k]),
            spendPriority: (.[3 + $k] | tonumber),
            runway: .[4 + $k],
            confidence: .[5 + $k],
            limitedBy: .[6 + $k],
            resetsAt: .[7 + $k]
          })) as $rows |
          ($attention_rows | map(decoded_row | keyed_row($k) + {
            scope: .[1 + $k], kind: .[2 + $k], detail: .[3 + $k], remedy: .[4 + $k]
          })) as $attention |
          ($head | map(select(startswith("generatedAt: "))) | first // "") as $genline |
          ($genline | sub("^generatedAt: "; "") |
            if startswith("\"") then (try fromjson catch .) else . end) as $generatedAt |
          {
            generatedAt: $generatedAt,
            schemaVersion: (if $k == 1 then 6 else 5 end),
            attention: $attention,
            providers: ($rows | group_by([.provider, .accountKey]) | map(
              (.[0] | {provider} + (if has("accountKey") then {accountKey} else {} end)) + {
                state: {status: "fresh", stale: false},
                quotaSemantics: {
                  status: "known",
                  effectiveAvailability: [.[] | {
                    scope, status: "known",
                    effectivePercentRemaining,
                    selection: {spendPriority},
                    runway: {status: .runway, resetsAt: .resetsAt},
                    limitedBy, resetsAt, confidence
                  }]
                }
              }
            ))
          }
        end
      end
    end
  ' 2>/dev/null
}

# shellcheck disable=SC2016
ALLOC_CLASSIFY_JQ="$FM_QUOTA_ROW_JQ"'
  $cfgfile[0] as $cfg | $snapfile[0] as $snap | $dispatchfile[0] as $dispatch |
  def pair($h; $m):
    if ($h // "") == "" then "-"
    elif ($m // "") == "" then $h
    else "\($h):\($m)" end;
  def seat_pair($name):
    ($cfg.seats[$name] // {}) as $s |
    pair($s.harness; $s.model);
  def cfg_num($k):
    $cfg[$k] | numbers // null;
  def epoch($s):
    if ($s | type) != "string" or $s == "" or $s == "unknown" then null
    else
      ($s | sub("\\.[0-9]+"; "")) as $n |
      try (
        if ($n | test("Z$")) then
          ($n | fromdateiso8601)
        elif ($n | test("[+-][0-9]{2}:[0-9]{2}$")) then
          ($n | capture("^(?<t>.*)(?<sign>[+-])(?<hh>[0-9]{2}):(?<mm>[0-9]{2})$")) as $c |
          ((($c.t + "Z") | fromdateiso8601)
            - ((if $c.sign == "+" then 1 else -1 end)
               * ((($c.hh | tonumber) * 3600) + (($c.mm | tonumber) * 60))))
        elif ($n | test("[+-][0-9]{4}$")) then
          ($n | capture("^(?<t>.*)(?<sign>[+-])(?<hh>[0-9]{2})(?<mm>[0-9]{2})$")) as $c |
          ((($c.t + "Z") | fromdateiso8601)
            - ((if $c.sign == "+" then 1 else -1 end)
               * ((($c.hh | tonumber) * 3600) + (($c.mm | tonumber) * 60))))
        else null end
      ) catch null
    end;
  def att_kind:
    ((.kind // "") | tostring | ascii_downcase | gsub("^\\s+|\\s+$"; ""));
  def att_list($a):
    if ($a | type) == "array" then $a[] else empty end;
  def att_entries:
    [att_list($snap.attention), ($snap.providers[]? | att_list(.attention))];
  def attention_bad($obj):
    ($obj | has("attention")) and (($obj.attention | type) != "array");
  def why_unknown:
    (att_entries | map(select((.detail // "") | tostring | test("keychain_prompt_required"))) | first) as $kc |
    (att_entries | map(select(att_kind == "auth_required")) | first) as $ar |
    (att_entries | map(select(att_kind == "headroom_unknown")) | first) as $hu |
    (att_entries | map(select(att_kind == "stale")) | first) as $st |
    if $kc != null then "keychain_prompt_required"
    elif $ar != null then "auth_required"
    elif $hu != null then "headroom_unknown"
    elif $st != null then "stale"
    elif any($snap.providers[]?;
      ((.state | type) == "object") and
      ((.state.status == "fresh" and .state.stale == false) | not)) then "stale"
    else "unknown" end;
  def snapshot_unknown:
    ($snap.providers | type) != "array" or
    attention_bad($snap) or
    any($snap.providers[]?;
      (has("state") | not) or
      (.state | type) != "object" or
      .state.status != "fresh" or
      .state.stale != false or
      ((.quotaSemantics.status // "") == "partial") or
      attention_bad(.)) or
    any(att_entries[];
      (att_kind == "stale" or att_kind == "headroom_unknown" or att_kind == "auth_required") or
      ((.detail // "") | tostring | test("keychain_prompt_required")));
  def agy_row:
    quota_row($snap; "agy"; "");
  def gemini_rows:
    agy_row as $p |
    if $p == null then []
    else quota_applicable($p; "gemini-4-neon-high")
    end;
  def gemini_pct:
    ([gemini_rows[] | select(.status == "known") | .effectivePercentRemaining | numbers] | first) // null;
  def gemini_runway:
    ([gemini_rows[] | select(.status == "known") | .runway.status // empty] | first) // null;
  def gemini_reset_raw:
    ([gemini_rows[] | .resetsAt // .runway.resetsAt // empty] | first) //
    ([((agy_row // {}).windows // [])[] |
      select((.kind // "") == "five_hour" or (.id // "") == "five_hour" or ((.id // "") | test("five_hour"))) |
      .resetsAt // empty] | first) // null;
  def claude_rows:
    [$snap.providers[]? | select(.provider == "claude")];
  def claude_avail:
    [claude_rows[] | quota_applicable(.; "default")[]];
  def claude_reset_raw:
    ([claude_avail[] | .resetsAt // .runway.resetsAt // empty] | first) //
    ([claude_rows[] | (.windows // [])[] | .resetsAt // empty] | first) // null;
  def claude_runway:
    ([claude_avail[] | .runway.status // empty] | first) // null;
  def claude_out:
    (claude_rows | length) > 0 and
    all(claude_rows[];
      quota_applicable(.; "default") as $rows |
      ($rows | length) > 0 and
      all($rows[];
        .status == "known" and
        (.runway.status == "exhausted_now" or
         ((.effectivePercentRemaining | type) == "number" and .effectivePercentRemaining == 0))));
  def rule_matches($why; $id):
    ($why | tostring) as $w |
    ("quota-alloc:" + $id) as $p |
    ($w == $p) or
    (($w | startswith($p)) and
      (($w[($p | length):(($p | length) + 1)] | test("[^A-Za-z0-9_-]"))));
  def worker_for($id):
    ([($dispatch.rules // [])[] |
      select(rule_matches(.why // ""; $id))] | first) as $rule |
    if $rule == null then
      if $id == "gemini-fresh" or $id == "claude-out" then "codex:gpt-6.2-sol" else "-" end
    elif ($rule.use | type) != "array" then error("malformed quota-alloc use")
    else
      ($rule.use[0]) as $p |
      if $p == null then "-"
      elif ($p | type) != "object" then error("malformed quota-alloc use")
      else pair($p.harness; $p.model)
      end
    end;
  def helper_for($id):
    if $id == "gemini-fresh" or $id == "claude-out" then "droid:glm-5.3-flash" else "-" end;
  def captain_for($id):
    if $id == "gemini-fresh" then "agy:gemini-4-neon-high"
    elif $id == "claude-out" then
      if (gemini_pct != null and gemini_pct > (cfg_num("switchAwayPercent") // 0)) then
        "agy:gemini-4-neon-high"
      else "-" end
    else seat_pair("captain") end;
  def seat_client_blocks($seat):
    (($cfg.seats[$seat] // {}).kind // "") == "client";
  def known_harness($h):
    ($h | type) == "string" and $h != "" and
    ($h | test("^(agy|claude|codex|droid|cursor|muse|opencode|grok|kimi|pi|pi-signed|omp|gemini)$"));
  def provider_of($want):
    ($want | split(":")) as $parts |
    ($parts[0] // "") as $h |
    (($parts[1:] | join(":")) // "") as $m |
    if $h == "muse" then "meta"
    elif $h == "opencode" then "codex"
    elif ($h == "pi" or $h == "pi-signed") and ($m | startswith("codex-native/")) then "codex"
    else $h end;
  def client_harness_of($ent):
    (($ent.value.harness // "") | if type == "string" then . else "" end) as $h |
    if $h != "" then $h
    elif known_harness($ent.key) then $ent.key
    else "" end;
  def client_want($ent):
    client_harness_of($ent) as $h |
    (($ent.value.model // "") | if type == "string" then . else "" end) as $m |
    if $h == "" then "" else pair($h; $m) end;
  def target_client_blocks($target):
    ($target | split(":") | .[0]) as $th |
    ($th != "" and $th != "-") and
    any($cfg.seats | to_entries[]?;
      ((.value.kind // "") == "client") and
      (client_want(.) as $cw |
        if $cw == "" then true
        else
          (($cw | split(":") | .[0]) == $th or
           provider_of($cw) == provider_of($target))
        end));
  def client_blocks($seat; $target):
    seat_client_blocks($seat) or target_client_blocks($target);
  def dwell_known:
    ($cfg | has("setupSinceEpoch")) and (($cfg.setupSinceEpoch | numbers // null) != null);
  def dwell_ok:
    dwell_known and
    ($now - ($cfg.setupSinceEpoch | numbers)) >= (cfg_num("minDwellSeconds") // 0);
  def reset_stay($reset; $runway):
    $reset != null and
    $runway != "exhausted_now" and
    ($reset - $now) >= 0 and
    ($reset - $now) <= (cfg_num("resetStaySeconds") // 0);
  def reset_raw($sc):
    if $sc == "gemini-fresh" then gemini_reset_raw
    elif $sc == "claude-out" then claude_reset_raw
    else null end;
  def reset_runway($sc):
    if $sc == "gemini-fresh" then gemini_runway
    elif $sc == "claude-out" then claude_runway
    else null end;
  def reset_unparsable($raw):
    if $raw == null then false
    elif ($raw | type) != "string" then true
    elif $raw == "" or $raw == "unknown" then true
    else epoch($raw) == null
    end;
  def usable_row($r; $model):
    $r != null and
    (($r.state | type) == "object") and
    ($r.state.stale != true) and
    (($r.state.status // "fresh") == "fresh") and
    (quota_applicable($r; $model) as $app |
      ($app | map(select(.status == "known"))) as $known |
      ($app | length) > 0 and
      ($known | length) > 0 and
      (any($app[]; (.runway.status // "") == "exhausted_now") | not) and
      (any($known[]; .effectivePercentRemaining == 0) | not) and
      (any($known[]; quota_below_pool_floor(.)) | not) and
      any($known[];
        (.effectivePercentRemaining | type) == "number" and
        .effectivePercentRemaining > 0));
  def target_provider_rows($want):
    provider_of($want) as $p |
    [$snap.providers[]? | select(.provider == $p)];
  def missing_target($want):
    ($want | split(":")) as $parts |
    ($parts[0] // "") as $h |
    if $h == "" or $h == "-" then false
    else (target_provider_rows($want) | length) == 0 end;
  def exhausted_target($want):
    ($want | split(":")) as $parts |
    ($parts[0] // "") as $h |
    (($parts[1:] | join(":")) | if . == "" then "default" else . end) as $model |
    if $h == "" or $h == "-" then false
    else
      target_provider_rows($want) as $rows |
      ($rows | length) > 0 and (any($rows[]; usable_row(.; $model)) | not)
    end;
  def snapshot_stale:
    (epoch(($snap.generatedAt // "") | tostring) as $g |
      $g == null or
      ($now - $g) > (cfg_num("maxSnapshotAgeSeconds") // 900) or
      ($g - $now) > 60);
  def on_claude($from):
    $from == "claude" or ($from | startswith("claude:"));
  def classify:
    (gemini_pct) as $gp |
    if $gp != null and $gp >= (cfg_num("switchBackPercent") // 0) then "gemini-fresh"
    elif claude_out then "claude-out"
    else "unknown" end;
  def hold_gemini:
    (seat_pair("captain") == "agy:gemini-4-neon-high") as $on |
    (gemini_pct) as $gp |
    $on and $gp != null and (
      $gp > (cfg_num("switchAwayPercent") // 0) or
      reset_stay(epoch(gemini_reset_raw); gemini_runway)
    );
  def scenario:
    if hold_gemini then "gemini-fresh" else classify end;
  def line($seat; $sc; $from; $to; $action; $why; $stale):
    "seat=\($seat) scenario=\($sc) action=\($action) from=\($from) to=\($to) why=\($why) stale=\($stale)";
  def decide($seat; $sc; $to):
    seat_pair($seat) as $from |
    ($to // "-") as $want |
    snapshot_unknown as $unk |
    (if $unk then why_unknown else "ok" end) as $unk_why |
    reset_raw($sc) as $raw |
    if $unk then line($seat; $sc; $from; $from; "stay"; $unk_why; "true")
    elif snapshot_stale then line($seat; $sc; $from; $from; "stay"; "stale-snapshot"; "true")
    elif $from == "-" then line($seat; $sc; $from; $from; "stay"; "unknown-current"; "false")
    elif $sc == "unknown" then line($seat; $sc; $from; $from; "stay"; "unknown-scenario"; "false")
    elif $from == $want then line($seat; $sc; $from; $want; "stay"; "already-on-scenario"; "false")
    elif client_blocks($seat; $want) then line($seat; $sc; $from; $from; "stay"; "client-seat"; "false")
    elif (dwell_known | not) then line($seat; $sc; $from; $from; "stay"; "dwell-unknown"; "false")
    elif (dwell_ok | not) then line($seat; $sc; $from; $from; "stay"; "dwell"; "false")
    elif $sc == "claude-out" and $seat == "captain" and $want == "-" then
      line($seat; $sc; $from; $from; "stay"; "no-headroom-target"; "false")
    elif $want == "-" then line($seat; $sc; $from; $from; "stay"; "no-target"; "false")
    elif $sc == "claude-out" and (on_claude($from) | not) then
      line($seat; $sc; $from; $from; "stay"; "not-on-claude"; "false")
    elif missing_target($want) then line($seat; $sc; $from; $from; "stay"; "missing-provider"; "false")
    elif exhausted_target($want) then line($seat; $sc; $from; $from; "stay"; "exhausted-target"; "false")
    elif reset_unparsable($raw) then line($seat; $sc; $from; $from; "stay"; "unparsable-reset"; "true")
    elif reset_stay(epoch($raw); reset_runway($sc)) then
      line($seat; $sc; $from; $from; "stay"; "reset-soon"; "false")
    else line($seat; $sc; $from; $want; "switch"; "switch-to-scenario"; "false")
    end;
  def extra_lines($sc):
    (if ($reviewer // "") != "" then
      line("reviewer"; $sc; $reviewer; $reviewer; "stay"; "merge-review"; "false")
     else empty end),
    (if ($successor // "") != "" then
      line("captain-successor"; $sc; $successor; $successor; "stay"; "supervisor-failover-candidates"; "false")
     else empty end);
  def warn_lines:
    ($cfg.seats | to_entries[]? |
      select((.value.kind // "") == "client" and (client_harness_of(.) == "")) |
      "warn seat=\(.key) why=client-seat-no-harness");
  (($snap | type) == "object" and (($snap.providers | type) == "array")) as $ok |
  if ($ok | not) then
    line("captain"; "unknown"; seat_pair("captain"); seat_pair("captain"); "stay"; "malformed"; "true"),
    line("worker"; "unknown"; seat_pair("worker"); seat_pair("worker"); "stay"; "malformed"; "true"),
    line("helper"; "unknown"; seat_pair("helper"); seat_pair("helper"); "stay"; "malformed"; "true"),
    extra_lines("unknown"),
    warn_lines
  else
    scenario as $sc |
    decide("captain"; $sc; captain_for($sc)),
    decide("worker"; $sc; worker_for($sc)),
    decide("helper"; $sc; helper_for($sc)),
    extra_lines($sc),
    warn_lines
  end
'

CMD=
SNAPSHOT=

while [ $# -gt 0 ]; do
  case "$1" in
    recommend) CMD=recommend; shift ;;
    --snapshot)
      [ -n "${2-}" ] || die "--snapshot needs a path"
      SNAPSHOT=$2
      shift 2
      ;;
    -h|--help|help) usage; exit 0 ;;
    --) shift; break ;;
    -*) die "unknown option: $1" ;;
    *)
      [ -z "$CMD" ] || die "unexpected argument: $1"
      CMD=$1
      shift
      ;;
  esac
done

[ -n "$CMD" ] || die "missing command"
[ "$CMD" = recommend ] || die "unknown command: $CMD"

# Absent config keeps current behavior: nothing printed, exit 0.
[ -e "$ALLOC_CONF" ] || exit 0
[ -f "$ALLOC_CONF" ] && [ ! -L "$ALLOC_CONF" ] || die "config/quota-alloc.json is not a regular file"

command -v jq >/dev/null 2>&1 || die "jq is required" 1

if ! jq -e '
  def token: type == "string" and test("^[A-Za-z0-9._:/@+-]+\\z");
  def model_token: type == "string" and test("^[A-Za-z0-9._:/@+[\\]-]+\\z");
  type == "object" and
  (.switchAwayPercent | type) == "number" and
  (.switchBackPercent | type) == "number" and
  .switchAwayPercent >= 0 and .switchAwayPercent <= 100 and
  .switchBackPercent >= 0 and .switchBackPercent <= 100 and
  .switchAwayPercent < .switchBackPercent and
  (.minDwellSeconds | type) == "number" and .minDwellSeconds >= 0 and
  (.resetStaySeconds | type) == "number" and .resetStaySeconds >= 0 and
  ((has("setupSinceEpoch") | not) or ((.setupSinceEpoch | type) == "number")) and
  ((has("maxSnapshotAgeSeconds") | not) or
    ((.maxSnapshotAgeSeconds | type) == "number" and .maxSnapshotAgeSeconds >= 0)) and
  (.seats | type) == "object" and
  all(.seats | keys_unsorted[]; test("^[A-Za-z0-9._:/@+-]+\\z")) and
  all(.seats | to_entries[];
    (.value | type) == "object" and
    ((.value.kind == "personal") or (.value.kind == "client")) and
    ((.value | has("harness") | not) or (
      (.value.harness | token) and
      (.value.kind != "client" or (
        (.value.harness == (.value.harness | ascii_downcase)) and
        (.value.harness == (.value.harness | gsub("^\\s+|\\s+$"; ""))))))) and
    ((.value | has("model") | not) or (.value.model | model_token)))
' "$ALLOC_CONF" >/dev/null 2>&1; then
  die "invalid config/quota-alloc.json"
fi

WORK=
DISP_WORK=
trap 'rm -f "$WORK" "$DISP_WORK"' EXIT
WORK=$(mktemp "${TMPDIR:-/tmp}/fm-quota-alloc.XXXXXX") || die "cannot create a scratch file" 1
DISP_WORK=$(mktemp "${TMPDIR:-/tmp}/fm-quota-alloc.XXXXXX") || die "cannot create a scratch file" 1

RAW=
if [ -n "$SNAPSHOT" ]; then
  [ -f "$SNAPSHOT" ] && [ ! -L "$SNAPSHOT" ] || die "snapshot is not a regular file: $SNAPSHOT"
  RAW=$(cat -- "$SNAPSHOT") || die "cannot read snapshot: $SNAPSHOT" 1
else
  if command -v quota-axi >/dev/null 2>&1; then
    RAW=$(fm_run_timed "$READ_SECS" quota-axi --json --no-credential-refresh 2>/dev/null </dev/null) || RAW=
  fi
fi

SNAP_JSON=
if [ -n "$RAW" ] && printf '%s\n' "$RAW" | jq -e 'type == "object"' >/dev/null 2>&1; then
  schema=$(printf '%s\n' "$RAW" | jq -r '.schemaVersion // empty' 2>/dev/null) || schema=
  case "$schema" in
    5|6)
      if printf '%s\n' "$RAW" | fm_quota_json_valid; then
        SNAP_JSON=$RAW
      fi
      ;;
  esac
elif [ -n "$RAW" ]; then
  SNAP_JSON=$(printf '%s\n' "$RAW" | alloc_toon_keep_fields) || SNAP_JSON=
fi

if [ -n "$SNAP_JSON" ]; then
  printf '%s\n' "$SNAP_JSON" > "$WORK"
else
  printf '{"providers":null}\n' > "$WORK"
fi

DISP="$CONFIG/crew-dispatch.json"
if [ -e "$DISP" ] || [ -L "$DISP" ]; then
  [ -f "$DISP" ] && [ ! -L "$DISP" ] || die "config/crew-dispatch.json is not a regular file"
  if ! jq -e 'type == "object"' "$DISP" >/dev/null 2>&1; then
    die "invalid config/crew-dispatch.json"
  fi
  if ! jq -e '
    def token: type == "string" and test("^[A-Za-z0-9._:/@+-]+\\z");
    def model_token: type == "string" and test("^[A-Za-z0-9._:/@+[\\]-]+\\z");
    def rule_matches($why; $id):
      ($why | tostring) as $w |
      ("quota-alloc:" + $id) as $p |
      ($w == $p) or
      (($w | startswith($p)) and
        (($w[($p | length):(($p | length) + 1)] | test("[^A-Za-z0-9_-]"))));
    def alloc_rule:
      rule_matches(.why // ""; "gemini-fresh") or rule_matches(.why // ""; "claude-out");
    ((has("rules") | not) or (
      (.rules | type) == "array" and
      all(.rules[] | select(alloc_rule);
        ((has("use") | not) or (.use | type) != "array" or
          all(.use[];
            type != "object" or (
              ((has("harness") | not) or ((.harness | token) and .harness != "-")) and
              ((has("model") | not) or (.model | model_token)))))))
    )
  ' "$DISP" >/dev/null 2>&1; then
    die "invalid config/crew-dispatch.json"
  fi
  cat -- "$DISP" > "$DISP_WORK"
else
  printf '{}\n' > "$DISP_WORK"
fi

alloc_trim() {
  local s=$1
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

alloc_token_ok() {
  case "$1" in
    ''|*[!]A-Za-z0-9._:/@+[-]*) return 1 ;;
  esac
  return 0
}

REVIEWER=
if [ -e "$CONFIG/merge-review" ] || [ -L "$CONFIG/merge-review" ]; then
  [ -f "$CONFIG/merge-review" ] && [ ! -L "$CONFIG/merge-review" ] \
    || die "config/merge-review is not a regular file"
  while IFS= read -r line || [ -n "$line" ]; do
    line=$(alloc_trim "$line")
    case "$line" in
      ''|'#'*) continue ;;
      *=*) ;;
      *) continue ;;
    esac
    key=$(alloc_trim "${line%%=*}")
    val=$(alloc_trim "${line#*=}")
    [ "$key" = seat ] || continue
    rest=${val#*:}
    [ "$rest" != "$val" ] || die "invalid config/merge-review"
    case "$rest" in
      *:*) ;;
      *) die "invalid config/merge-review" ;;
    esac
    harness=${rest%%:*}
    model=${rest#*:}
    model=${model%%:*}
    [ -n "$harness" ] && [ -n "$model" ] || die "invalid config/merge-review"
    REVIEWER="${harness}:${model}"
    break
  done < "$CONFIG/merge-review"
fi

SUCCESSOR=
if [ -e "$CONFIG/supervisor-failover-candidates" ] || [ -L "$CONFIG/supervisor-failover-candidates" ]; then
  [ -f "$CONFIG/supervisor-failover-candidates" ] && [ ! -L "$CONFIG/supervisor-failover-candidates" ] \
    || die "config/supervisor-failover-candidates is not a regular file"
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%$'\r'}
    case "$line" in ''|'#'*) continue ;; esac
    SUCCESSOR=$line
    break
  done < "$CONFIG/supervisor-failover-candidates"
fi

if [ -n "$REVIEWER" ] && ! alloc_token_ok "$REVIEWER"; then
  die "invalid config/merge-review"
fi
if [ -n "$SUCCESSOR" ] && ! alloc_token_ok "$SUCCESSOR"; then
  die "invalid config/supervisor-failover-candidates"
fi

if [ "${FM_TEST_SEAM:-}" = 1 ]; then
  case "${FM_NOW:-}" in
    ''|*[!0-9]*|0[0-9]*) die "FM_NOW must be a canonical non-negative integer" 2 ;;
  esac
fi
NOW=$(fm_now)
case "$NOW" in
  ''|*[!0-9]*|0[0-9]*)
    if [ "${FM_TEST_SEAM:-}" = 1 ]; then
      die "FM_NOW must be a canonical non-negative integer" 2
    fi
    die "clock epoch must be a canonical non-negative integer" 1
    ;;
esac

OUT=
if ! OUT=$(jq -n -r --slurpfile cfgfile "$ALLOC_CONF" --slurpfile snapfile "$WORK" \
  --slurpfile dispatchfile "$DISP_WORK" \
  --argjson now "$NOW" \
  --arg reviewer "${REVIEWER:-}" --arg successor "${SUCCESSOR:-}" \
  "$ALLOC_CLASSIFY_JQ" 2>/dev/null); then
  die "classifier failed" 1
fi
if [ -n "$OUT" ]; then
  while IFS= read -r line || [ -n "$line" ]; do
    [ -n "$line" ] || continue
    case "$line" in
      seat=*|warn*) ;;
      *) die "invalid printed token" ;;
    esac
    set -f
    # Word-split detects spaces in a printed token.
    # shellcheck disable=SC2086
    set -- $line
    set +f
    for field in "$@"; do
      case "$field" in
        *=*)
          alloc_token_ok "${field#*=}" || die "invalid printed token"
          ;;
        warn) ;;
        *) die "invalid printed token" ;;
      esac
    done
  done < <(printf '%s\n' "$OUT")
  printf '%s\n' "$OUT"
fi
