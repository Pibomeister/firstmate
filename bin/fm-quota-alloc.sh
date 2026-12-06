#!/usr/bin/env bash
# fm-quota-alloc.sh - recommend-only quota setup classifier.
#
# Usage: FM_HOME=<home> fm-quota-alloc.sh recommend [--snapshot FILE] [--project ID]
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
# config/crew-dispatch.json rules whose why starts with quota-alloc:<id>, else
# the first-worked-case constants in this header. Captain `to` is
# agy:gemini-4-neon-high for gemini-fresh. Recommend may print the first
# config/supervisor-failover-candidates line and config/merge-review seat=
# values. It never edits those files.
#
# Snapshot. --snapshot FILE is a captured quota-axi default TOON or --json
# document, a regular file, not a symlink. With the flag omitted, one live
# read is quota-axi --json --no-credential-refresh, bounded by
# FM_QUOTA_ALLOC_READ_SECS (default 60). This script never passes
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
#                 Captains leave Claude. Workers stay non-Claude.
# gemini-fresh wins when both could apply.
#
# Unknown never authorizes a switch. action=stay when any of these hold:
#   state.stale is true, state.status is not fresh, attention kind is stale,
#   headroom_unknown, or auth_required, detail contains
#   keychain_prompt_required, a needed provider row is missing, the snapshot
#   is malformed, dwell has not elapsed, remaining sits between switch-away
#   and switch-back, or the current window resets within resetStaySeconds
#   and is not exhausted_now.
#
# Client seats. The seats map is the only client tag. A kind=client seat is
# recommended only when --project is one of that seat's projects. The command
# never infers client status from paths, pane text, or /status.
#
# Config schema is owned by docs/configuration.md "Quota allocation".
# This header owns flags, the live read, the printed line, and the classifier.
#
# Test seam: FM_TEST_SEAM=1 with FM_NOW fixes the clock (bin/fm-clock-lib.sh).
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
      if (($head | valid_preamble) | not) or ($quota_lines | length) != $quota_count then
        error("invalid quota-axi TOON envelope")
      else
        (if $att_rel == null then 0
         else ($lines[$rest_index + $att_rel] | attention_count($k))
         end) as $attention_count |
        (if $att_rel == null then []
         else $lines[($rest_index + $att_rel + 1):($rest_index + $att_rel + 1 + $attention_count)]
         end) as $attention_rows |
        ($quota_lines | map(decoded_row | keyed_row($k) + {
          scope: .[1 + $k],
          effectivePercentRemaining: (.[2 + $k] | tonumber),
          spendPriority: (.[3 + $k] | tonumber),
          runway: .[4 + $k],
          confidence: .[5 + $k],
          limitedBy: .[6 + $k],
          resetsAt: .[7 + $k]
        })) as $rows |
        ($attention_rows | map(decoded_row | keyed_row($k) + {
          scope: .[1 + $k], kind: .[2 + $k], detail: .[3 + $k], remedy: .[4 + $k]
        })) as $attention |
        {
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
  def epoch($s):
    if ($s | type) != "string" or $s == "" or $s == "unknown" then null
    else try ($s | fromdateiso8601) catch null end;
  def att_entries:
    [($snap.attention // [])[]?, ($snap.providers[]?.attention // [])[]?];
  def why_unknown:
    (att_entries | map(select((.detail // "") | tostring | test("keychain_prompt_required"))) | first) as $kc |
    (att_entries | map(select((.kind // "") == "auth_required")) | first) as $ar |
    (att_entries | map(select((.kind // "") == "headroom_unknown")) | first) as $hu |
    (att_entries | map(select((.kind // "") == "stale")) | first) as $st |
    if $kc != null then "keychain_prompt_required"
    elif $ar != null then "auth_required"
    elif $hu != null then "headroom_unknown"
    elif $st != null then "stale"
    elif any($snap.providers[]?; .state.stale == true or ((.state.status // "fresh") != "fresh")) then "stale"
    else "unknown" end;
  def snapshot_unknown:
    ($snap.providers | type) != "array" or
    any($snap.providers[]?;
      .state.stale == true or ((.state.status // "fresh") != "fresh")) or
    any(att_entries[];
      ((.kind // "") | tostring | test("^(stale|headroom_unknown|auth_required)$")) or
      ((.detail // "") | tostring | test("keychain_prompt_required")));
  def agy_row:
    quota_row($snap; "agy"; "");
  def gemini_rows:
    agy_row as $p |
    if $p == null then []
    else
      quota_applicable($p; "gemini-4-neon-high") as $g |
      if ($g | length) > 0 then $g else quota_applicable($p; "default") end
    end;
  def gemini_pct:
    ([gemini_rows[] | select(.status == "known") | .effectivePercentRemaining | numbers] | first) // null;
  def gemini_runway:
    ([gemini_rows[] | select(.status == "known") | .runway.status // empty] | first) // null;
  def gemini_reset:
    agy_row as $p |
    if $p == null then null
    else
      ([gemini_rows[] | .resetsAt // .runway.resetsAt // empty] | first) as $row |
      ([($p.windows // [])[] |
        select((.kind // "") == "five_hour" or (.id // "") == "five_hour" or ((.id // "") | test("five_hour"))) |
        .resetsAt // empty] | first) as $win |
      epoch($row // $win // "")
    end;
  def claude_rows:
    [$snap.providers[]? | select(.provider == "claude")];
  def claude_out:
    (claude_rows | length) > 0 and
    all(claude_rows[];
      quota_applicable(.; "default") as $rows |
      ($rows | length) > 0 and
      all($rows[];
        .status == "known" and
        (.runway.status == "exhausted_now" or
         ((.effectivePercentRemaining | type) == "number" and .effectivePercentRemaining == 0))));
  def worker_for($id):
    ([($dispatch.rules // [])[] |
      select((.why // "") | tostring | startswith("quota-alloc:" + $id))] | first) as $rule |
    if $rule == null then
      if $id == "gemini-fresh" or $id == "claude-out" then "codex:gpt-6.2-sol" else "-" end
    else
      ($rule.use | if type == "array" then .[0] else . end) as $p |
      pair($p.harness; $p.model)
    end;
  def helper_for($id):
    if $id == "gemini-fresh" or $id == "claude-out" then "droid:glm-5.3-flash" else "-" end;
  def captain_for($id):
    if $id == "gemini-fresh" then "agy:gemini-4-neon-high"
    elif $id == "claude-out" then
      if (gemini_pct != null and gemini_pct > 0) then "agy:gemini-4-neon-high"
      elif ($successor // "") != "" then $successor
      else "codex:gpt-6.2-sol" end
    else seat_pair("captain") end;
  def current_is($id; $seat; $target):
    seat_pair($seat) == $target and $id != "unknown";
  def client_blocks($target):
    ($target | split(":") | .[0]) as $h |
    [$cfg.seats | to_entries[]? |
      select((.value.kind // "") == "client") |
      select($h == "codex" and
        (.key == "codex" or .key == "codex-home" or (.value.harness // "") == "codex"))] as $hits |
    any($hits[];
      ($project == "") or
      (((.value.projects // []) | index($project)) == null));
  def dwell_ok:
    ($cfg.setupSinceEpoch | numbers) as $since |
    if $since == null then true
    else ($now - $since) >= ($cfg.minDwellSeconds | numbers)
    end;
  def reset_stay($reset; $runway):
    $reset != null and
    $runway != "exhausted_now" and
    ($reset - $now) >= 0 and
    ($reset - $now) <= ($cfg.resetStaySeconds | numbers);
  def classify:
    (gemini_pct) as $gp |
    if $gp != null and $gp >= ($cfg.switchBackPercent | numbers) then "gemini-fresh"
    elif claude_out then "claude-out"
    else "unknown" end;
  def hold_gemini:
    (seat_pair("captain") == "agy:gemini-4-neon-high") as $on |
    (gemini_pct) as $gp |
    $on and $gp != null and $gp > ($cfg.switchAwayPercent | numbers);
  def scenario:
    if hold_gemini then "gemini-fresh" else classify end;
  def line($seat; $sc; $from; $to; $action; $why; $stale):
    "seat=\($seat) scenario=\($sc) action=\($action) from=\($from) to=\($to) why=\($why) stale=\($stale)";
  def decide($seat; $sc; $to):
    seat_pair($seat) as $from |
    ($to // "-") as $want |
    snapshot_unknown as $unk |
    (if $unk then why_unknown else "ok" end) as $unk_why |
    ((agy_row == null) and ($want | startswith("agy:"))) as $missing_agy |
    client_blocks($want) as $client |
    reset_stay(gemini_reset; gemini_runway) as $soon |
    if $unk then line($seat; $sc; $from; $from; "stay"; $unk_why; "true")
    elif $missing_agy then line($seat; $sc; $from; $from; "stay"; "missing-provider"; "true")
    elif $client and $from != $want then line($seat; $sc; $from; $from; "stay"; "client-seat"; "false")
    elif $from == $want then line($seat; $sc; $from; $want; "stay"; "already-on-scenario"; "false")
    elif (dwell_ok | not) then line($seat; $sc; $from; $from; "stay"; "dwell"; "false")
    elif $soon and $from != $want then line($seat; $sc; $from; $from; "stay"; "reset-soon"; "false")
    elif $sc == "unknown" then line($seat; $sc; $from; $from; "stay"; "unknown"; "false")
    else line($seat; $sc; $from; $want; "switch"; "switch-to-scenario"; "false")
    end;
  (($snap | type) == "object" and (($snap.providers | type) == "array")) as $ok |
  if ($ok | not) then
    line("captain"; "unknown"; seat_pair("captain"); seat_pair("captain"); "stay"; "malformed"; "true"),
    line("worker"; "unknown"; seat_pair("worker"); seat_pair("worker"); "stay"; "malformed"; "true")
  else
    scenario as $sc |
    decide("captain"; $sc; captain_for($sc)),
    decide("worker"; $sc; worker_for($sc)),
    decide("helper"; $sc; helper_for($sc)),
    (if ($reviewer // "") != "" then
      line("reviewer"; $sc; $reviewer; $reviewer; "stay"; "merge-review"; "false")
     else empty end),
    (if ($successor // "") != "" then
      line("captain-successor"; $sc; $successor; $successor; "stay"; "supervisor-failover-candidates"; "false")
     else empty end)
  end
'

CMD=
SNAPSHOT=
PROJECT=

while [ $# -gt 0 ]; do
  case "$1" in
    recommend) CMD=recommend; shift ;;
    --snapshot)
      [ -n "${2-}" ] || die "--snapshot needs a path"
      SNAPSHOT=$2
      shift 2
      ;;
    --project)
      [ -n "${2-}" ] || die "--project needs an id"
      PROJECT=$2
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
  type == "object" and
  (.switchAwayPercent | type) == "number" and
  (.switchBackPercent | type) == "number" and
  .switchAwayPercent < .switchBackPercent and
  (.minDwellSeconds | type) == "number" and .minDwellSeconds >= 0 and
  (.resetStaySeconds | type) == "number" and .resetStaySeconds >= 0 and
  ((has("setupSinceEpoch") | not) or ((.setupSinceEpoch | type) == "number")) and
  (.seats | type) == "object" and
  all(.seats[]; type == "object" and ((.kind == "personal") or (.kind == "client")))
' "$ALLOC_CONF" >/dev/null 2>&1; then
  die "invalid config/quota-alloc.json"
fi

WORK=$(mktemp "${TMPDIR:-/tmp}/fm-quota-alloc.XXXXXX") || die "cannot create a scratch file" 1
DISP_WORK=$(mktemp "${TMPDIR:-/tmp}/fm-quota-alloc.XXXXXX") || die "cannot create a scratch file" 1
trap 'rm -f "$WORK" "$DISP_WORK"' EXIT

RAW=
if [ -n "$SNAPSHOT" ]; then
  [ -f "$SNAPSHOT" ] && [ ! -L "$SNAPSHOT" ] || die "snapshot is not a regular file: $SNAPSHOT"
  RAW=$(cat -- "$SNAPSHOT") || die "cannot read snapshot: $SNAPSHOT" 1
else
  if command -v quota-axi >/dev/null 2>&1; then
    RAW=$(fm_run_timed "$READ_SECS" quota-axi --json --no-credential-refresh 2>/dev/null) || RAW=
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

if [ -f "$CONFIG/crew-dispatch.json" ] && [ ! -L "$CONFIG/crew-dispatch.json" ] &&
  jq -e 'type == "object"' "$CONFIG/crew-dispatch.json" >/dev/null 2>&1; then
  cat -- "$CONFIG/crew-dispatch.json" > "$DISP_WORK"
else
  printf '{}\n' > "$DISP_WORK"
fi

REVIEWER=
if [ -f "$CONFIG/merge-review" ] && [ ! -L "$CONFIG/merge-review" ]; then
  REVIEWER=$(awk -F= '
    /^[[:space:]]*#/ { next }
    /^[[:space:]]*$/ { next }
    $1 == "seat" {
      n = split($2, a, ":")
      if (n >= 3) { printf "%s:%s", a[2], a[3]; exit }
    }
  ' "$CONFIG/merge-review")
fi

SUCCESSOR=
if [ -f "$CONFIG/supervisor-failover-candidates" ] && [ ! -L "$CONFIG/supervisor-failover-candidates" ]; then
  SUCCESSOR=$(awk '
    /^[[:space:]]*#/ { next }
    /^[[:space:]]*$/ { next }
    { print; exit }
  ' "$CONFIG/supervisor-failover-candidates")
fi

NOW=$(fm_now)

jq -n -r --slurpfile cfgfile "$ALLOC_CONF" --slurpfile snapfile "$WORK" \
  --slurpfile dispatchfile "$DISP_WORK" \
  --argjson now "$NOW" --arg project "${PROJECT:-}" \
  --arg reviewer "${REVIEWER:-}" --arg successor "${SUCCESSOR:-}" \
  "$ALLOC_CLASSIFY_JQ" || die "classifier failed" 1
