# shellcheck shell=bash
# fm-supervisor-failover-lib.sh - supervisor successor runtimes and the quota
# preflight shared by bin/fm-handoff-launch.sh and bin/fm-supervisor-failover.sh.
# Callers source bin/fm-timeout-lib.sh (fm_run_timed) and bin/fm-quota-axi-lib.sh.
#
# A supervisor successor runs on claude, codex, or agy.
# Muse is a verified primary but an unverified secondmate, and every other
# adapter is crewmate-only, so neither is a failover target.
#
# The preflight reads quota-axi for the successor's provider and judges the
# rows that bound its model with FM_QUOTA_ROW_JQ:
#   verdict=exhausted  on fresh data, an applicable runway reads
#                      exhausted_now, or a known scope has 0% left. A
#                      successor is never launched here.
#   verdict=ok         every applicable scope is known on fresh data and has
#                      headroom; the line names the tightest scope, its
#                      percent left, and runway.
#   verdict=unknown    quota-axi is missing, gave no valid snapshot, its row is
#                      stale (state.stale, a state.status other than fresh, or
#                      an attention entry naming stale or headroom_unknown),
#                      even one that reads exhausted, or an applicable scope
#                      is not known; the line names why.
#                      Unknown is never headroom, as bin/fm-quota-guard.sh
#                      judges it.
# A Claude read with an explicit account root runs quota-axi --profile-only
# against that root alone, exactly as bin/fm-claude-account-quota.sh does, so
# one account's reading never answers for another.
# --profile-only reads the root's credential file and nothing else, and macOS
# keeps a Claude login in the Keychain, so there that read finds no credentials.
# When it yields no fresh claude row, fm_failover_claude_store_read reads once
# more as the profile that root selects and keeps the result only when
# quota-axi's own attempt list shows every successful source was bound to that
# store (its credential file, its Keychain entry, or its profile endpoint).
# Any other source, or a quota-axi that prints no attempt list, stays unknown.
# Without a root it measures the account this process selects.
# Every field value is a safe token, so the line can ride logs and records.
# Data only: nothing here signs in, refreshes a login, or edits a pin.

FM_FAILOVER_QUOTA_SECONDS=${FM_FAILOVER_QUOTA_SECONDS:-45}

# fm_failover_read_secs - the bound for one quota-axi read: at most
# FM_FAILOVER_QUOTA_SECONDS and, when FM_FAILOVER_QUOTA_DEADLINE (an epoch) is
# set, at most the time left before it. Returns 1, printing nothing, when no
# time is left, so the caller skips the read and the candidate stays unmeasured.
fm_failover_read_secs() {
  local secs=$FM_FAILOVER_QUOTA_SECONDS left
  case "${FM_FAILOVER_QUOTA_DEADLINE:-}" in
    ''|*[!0-9]*) ;;
    *)
      left=$(( FM_FAILOVER_QUOTA_DEADLINE - $(date +%s) ))
      [ "$left" -ge 1 ] || return 1
      [ "$left" -ge "$secs" ] || secs=$left
      ;;
  esac
  printf '%s\n' "$secs"
}

# fm_failover_runtime_supported <harness> <primary|secondmate>
# Prints the refusal and returns 1 for a runtime that cannot take over.
fm_failover_runtime_supported() {
  case "$1" in
    claude|codex|agy) return 0 ;;
    muse)
      [ "$2" = secondmate ] && { printf '%s\n' 'muse is unverified as a secondmate and refused'; return 1; }
      printf '%s\n' 'muse has no verified successor launch'
      return 1
      ;;
    *) printf '%s\n' "$1 is not a verified supervisor runtime for failover"; return 1 ;;
  esac
}

# fm_failover_log <fields> - append one line to state/supervisor-failover.log:
#   SUPERVISOR v1 ts=<epoch> event=<event> <key=token>...
# Events: successor_preflight, successor_vetoed, and successor_ready from the
# launcher; failover_choice, failover_none, and failover_result from
# bin/fm-supervisor-failover.sh. Callers set STATE.
fm_failover_log() {
  printf 'SUPERVISOR v1 ts=%s %s\n' "$(date +%s)" "$1" >> "$STATE/supervisor-failover.log"
}

# fm_failover_token <text> - one safe log token.
fm_failover_token() {
  local t=${1:-none}
  t=${t//[^A-Za-z0-9_.:\/-]/_}
  printf '%s\n' "${t:-none}"
}

# fm_failover_claude_store_read <root> <out-file> <seconds> [<quota-axi arg>...]
# Writes quota-axi's JSON for one Claude store, by the two reads the header
# describes, each bounded by <seconds> and the second also by
# fm_failover_read_secs, so it is skipped when no time is left. The second
# read passes --no-credential-refresh, so a reading never renews a login,
# and drops QUOTA_AXI_CLAUDE_PROFILES, so it reports the one lane this root
# selects. The vendor default store is selected by an unset
# CLAUDE_CONFIG_DIR, because Claude keys its Keychain entry differently for a
# set one, even $HOME/.claude (bin/fm-worker-account-lib.sh). The kept
# snapshot carries no account identity fields.
fm_failover_claude_store_read() {
  local root=$1 out=$2 seconds=$3 again left
  shift 3
  fm_run_timed "$seconds" env -u QUOTA_AXI_SNAPSHOT CLAUDE_CONFIG_DIR="$root" \
    quota-axi --provider claude --json "$@" --profile-only > "$out" 2>/dev/null </dev/null || true
  jq -e '[.providers[]? | select(.provider == "claude")
          | select((.state.status // "fresh") == "fresh" and (.state.stale // false) != true)] | length > 0' \
    "$out" >/dev/null 2>&1 && return 0
  left=$(fm_failover_read_secs) || return 0
  [ "$left" -ge "$seconds" ] || seconds=$left
  again=$(mktemp "${TMPDIR:-/tmp}/fm-failover-quota.XXXXXX") || return 0
  if [ "$root" = "${HOME:-}/.claude" ]; then
    fm_run_timed "$seconds" env -u QUOTA_AXI_SNAPSHOT -u QUOTA_AXI_CLAUDE_PROFILES -u CLAUDE_CONFIG_DIR \
      quota-axi --provider claude --json "$@" --full --no-credential-refresh > "$again" 2>/dev/null </dev/null || true
  else
    fm_run_timed "$seconds" env -u QUOTA_AXI_SNAPSHOT -u QUOTA_AXI_CLAUDE_PROFILES CLAUDE_CONFIG_DIR="$root" \
      quota-axi --provider claude --json "$@" --full --no-credential-refresh > "$again" 2>/dev/null </dev/null || true
  fi
  if fm_quota_json_valid < "$again" && jq -e '
      [.providers[]? | select(.provider == "claude")] as $rows |
      ($rows | length) == 1 and
      ($rows[0].account.identityStatus // "") == "verified" and
      ([$rows[0].attempts[]? | select(.status == "success") | .source] as $won |
        ($won | length) > 0 and
        all($won[]; . == "oauth-file" or . == "keychain" or . == "oauth-profile"))' "$again" >/dev/null 2>&1; then
    jq '.providers |= map(del(.account, .accountKeys, .label))' "$again" > "$out" 2>/dev/null || : > "$out"
  fi
  rm -f "$again"
}

# fm_failover_quota_read <harness> <out-file> [<claude-root>]
# Writes a validated quota-axi JSON snapshot. On failure prints why, returns 1.
fm_failover_quota_read() {
  local harness=$1 out=$2 root=${3:-} provider secs
  provider=$(fm_quota_single_provider_for_harness "$harness") || { printf '%s\n' "no_quota_provider_for_$harness"; return 1; }
  command -v quota-axi >/dev/null 2>&1 || { printf '%s\n' quota-axi_not_installed; return 1; }
  secs=$(fm_failover_read_secs) || { printf '%s\n' no_time_left_before_the_deadline; return 1; }
  if [ "$harness" = claude ] && [ -n "$root" ]; then
    fm_failover_claude_store_read "$root" "$out" "$secs"
  else
    fm_run_timed "$secs" quota-axi --provider "$provider" --json > "$out" 2>/dev/null </dev/null || true
  fi
  # quota-axi exits nonzero when it cannot measure a provider yet still prints
  # a valid snapshot naming that state, so only the snapshot is judged.
  fm_quota_json_valid < "$out" || { printf '%s\n' "no_valid_${provider}_snapshot"; return 1; }
}

# fm_failover_quota_verdict <snapshot-file> <harness> <model>
fm_failover_quota_verdict() {
  local provider
  provider=$(fm_quota_single_provider_for_harness "$2") || { printf '%s\n' "verdict=unknown why=no_quota_provider_for_$2"; return 0; }
  jq -r --arg provider "$provider" --arg harness "$2" --arg model "${3:-default}" "$FM_QUOTA_ROW_JQ"'
    def tok: tostring | gsub("[^A-Za-z0-9_.:/-]"; "_");
    quota_lane($harness; $model) as $lane |
    quota_row(.; $provider; $lane) as $p |
    if $p == null then "verdict=unknown why=no_\($provider)_quota_row"
    else
      quota_applicable($p; $model) as $a |
      [$a[] | select(.status == "known")] as $k |
      ([$a[] | select((.runway.status // "") == "exhausted_now")] | first) as $x |
      ([$k[] | select(.effectivePercentRemaining == 0)] | first) as $z |
      ([$a[] | select(.status != "known")] | first) as $u |
      ([(.attention // [])[]?, ($p.attention // [])[]?
        | select(type == "object" and ((.provider // $provider) == $provider)
          and (((.kind // "") | tostring) | test("stale|headroom_unknown")))] | first) as $att |
      if $p.state.stale == true then "verdict=unknown why=stale_\($provider)_quota"
      elif (($p.state.status // "fresh") != "fresh") then "verdict=unknown why=\($provider)_quota_\($p.state.status | tok)"
      elif $att != null then "verdict=unknown why=\($provider)_quota_attention_\($att.kind | tok)"
      elif $x != null then "verdict=exhausted scope=\($x.scope | tok) runway=exhausted_now"
      elif $z != null then "verdict=exhausted scope=\($z.scope | tok) remaining=0"
      elif ($k | length) == 0 then "verdict=unknown why=no_known_\($provider)_scope"
      elif $u != null then "verdict=unknown why=headroom_unknown_on_\($u.scope | tok)"
      else ($k | min_by(.effectivePercentRemaining)) as $m |
        "verdict=ok scope=\($m.scope | tok) remaining=\($m.effectivePercentRemaining | tok) runway=\(($m.runway.status // "unknown") | tok)"
      end
    end' "$1" 2>/dev/null || printf '%s\n' "verdict=unknown why=unreadable_${provider}_snapshot"
}

# fm_failover_quota_check <harness> <model> [<claude-root>]
# Prints one verdict line. Returns 0 for ok, 1 for exhausted, 2 for unknown.
fm_failover_quota_check() {
  local harness=$1 model=${2:-default} root=${3:-} snap why line
  snap=$(mktemp "${TMPDIR:-/tmp}/fm-failover-quota.XXXXXX") || { printf '%s\n' 'verdict=unknown why=no_scratch_file'; return 2; }
  if why=$(fm_failover_quota_read "$harness" "$snap" "$root"); then
    line=$(fm_failover_quota_verdict "$snap" "$harness" "$model")
  else
    line="verdict=unknown why=$why"
  fi
  rm -f "$snap"
  printf '%s\n' "$line"
  case "$line" in
    verdict=ok*) return 0 ;;
    verdict=exhausted*) return 1 ;;
    *) return 2 ;;
  esac
}

# fm_failover_agy_trusted <dir>
# True when agy's own store trusts the logical cwd of <dir> (pwd -L) and, when
# it differs, the exact <dir> a tmux -c launch passes. agy compares the pane's
# logical working directory; a physical-only entry still parks on the
# folder-trust dialog, and no launch flag suppresses it, so a successor must
# not start there unattended.
fm_failover_agy_trusted() {
  local dir=$1 logical store="${HOME:-}/.gemini/antigravity-cli/settings.json"
  [ -n "${HOME:-}" ] && [ -f "$store" ] || return 1
  logical=$(CDPATH='' cd -- "$dir" 2>/dev/null && pwd -L) || return 1
  [ -n "$logical" ] || return 1
  jq -e --arg logical "$logical" --arg exact "$dir" \
    '(.trustedWorkspaces | type) == "array" and ((.trustedWorkspaces | index($logical)) != null) and ($exact == $logical or ((.trustedWorkspaces | index($exact)) != null))' \
    "$store" >/dev/null 2>&1
}
