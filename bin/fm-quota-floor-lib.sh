# shellcheck shell=bash
# fm-quota-floor-lib.sh - the launch quota floor.
#
# Reroutes a Claude or Codex launch away from an account whose weekly or 5-hour
# window has less than FM_QUOTA_FLOOR_PCT (15) percent left whenever another
# eligible account passes the floor (or has strictly more usable runway above
# 0% when all declared accounts are below the floor). An unmeasured account
# never passes the floor: it stays eligible when targeted directly and is only
# named as an advisory hint. When every measured eligible account is below the
# floor (and the target has usable runway above 0%),
# launches the strongest eligible account with explicit disclosure on stderr -
# never queueing or pausing work on a quota floor (AGENTS.md section 4).
# An exhausted account (0% remaining, no usable runway above 0%) still refuses
# before launch (which also keeps a new Codex launch from spending paid credits
# once its plan windows run out).
#
# bin/fm-spawn.sh applies the floor to every fresh spawn, relaunch, and
# secondmate launch before any endpoint, worktree, or record exists, and
# bin/fm-control.sh relaunch applies it before the running agent stops.
# This file is the single owner of the rule. docs/configuration.md "Launch
# quota floor" is the operator reference.
#
# What is read: one bounded quota-axi --json read of the account the launch
# would spend (including any static CLAUDE_CONFIG_DIR override passed in an
# unpinned raw Claude launch command; an unresolvable dynamic override fails
# closed when quota-axi is installed).
#   claude, pinned or listed root  CLAUDE_CONFIG_DIR=<root> --profile-only
#   claude, raw CLAUDE_CONFIG_DIR  CLAUDE_CONFIG_DIR=<override> --profile-only
#   claude, `ordinary`             CLAUDE_CONFIG_DIR unset (the vendor default)
#   claude, no pin and no list     the launching process's own account
#   codex                          the codex-home lane (or schema-5 first row)
# Other runners have no account Firstmate selects and are not read.
# QUOTA_AXI_SNAPSHOT, QUOTA_AXI_CLAUDE_PROFILES, and QUOTA_AXI_CLAUDE_SWAP are
# removed so a fixture or a multi-lane opt-in cannot answer for that account.
#
# Verdict: a window counts when its kind is weekly or session (the 5-hour
# window) and its percentRemaining is a number. Schema-6 Codex snapshots match
# only accountKey "codex-home" or "default" (matching bin/fm-quota-axi-lib.sh);
# an unrelated schema-6 row returns unknown.
#   >= 15%      ok (launch proceeds silently)
#   0% < p < 15 below (reroute if another eligible account is measured at or
#               above the floor or has greater measured remaining > 0%;
#               otherwise dispatch with explicit floor-breach disclosure on
#               stderr, naming unmeasured accounts only as advisory hints)
#   <= 0%       exhausted (refuse; no usable runway above 0%)
#   unmeasured  unknown (AGENTS.md section 4 keeps unknown eligible: proceed
#               with a notice on stderr; missing quota-axi proceeds silently)
#
# Test seam: FM_QUOTA_FLOOR_BIN replaces quota-axi under FM_TEST_SEAM=1.
# Requires bin/fm-timeout-lib.sh, and bin/fm-worker-account-lib.sh for the
# declared account list.

FM_QUOTA_FLOOR_PCT=15
FM_QUOTA_FLOOR_READ_SECONDS=20

fm_quota_floor_bin() {
  if [ "${FM_TEST_SEAM:-}" = 1 ] && [ -n "${FM_QUOTA_FLOOR_BIN:-}" ]; then
    printf '%s\n' "$FM_QUOTA_FLOOR_BIN"
  else
    printf '%s\n' quota-axi
  fi
}

# fm_quota_floor_gt <a> <b>: exits 0 when numeric <a> is strictly greater than <b>.
fm_quota_floor_gt() {
  LC_ALL=C awk -v a="$1" -v b="$2" 'BEGIN { exit !(a + 0 > b + 0) }'
}

# fm_quota_floor_raw_claude_override <raw-command>
# Inspects leading env assignments and `env` prefixes on an unpinned raw Claude
# launch command. Prints:
#   none            - no CLAUDE_CONFIG_DIR override in the leading env
#   unset           - CLAUDE_CONFIG_DIR is unset or set empty
#   dir<TAB><path>  - CLAUDE_CONFIG_DIR is set to a statically resolved path
# Returns 1 when CLAUDE_CONFIG_DIR is overridden with an unresolvable dynamic
# shell expression or unsupported env flag.
fm_quota_floor_raw_claude_override() {
  perl -e '
    my $cmd = shift // "";
    my $home = $ENV{HOME} // "";
    my @tokens;
    my $len = length($cmd);
    my $i = 0;
    while ($i < $len) {
      while ($i < $len && substr($cmd, $i, 1) =~ /[ \t\r\n]/) { $i++; }
      last if $i >= $len;
      my ($val, $dynamic, $quoted) = ("", 0, 0);
      while ($i < $len) {
        my $c = substr($cmd, $i, 1);
        last if $c =~ /[ \t\r\n]/;
        if ($c eq "\x27") {
          $quoted = 1;
          $i++;
          my $start = $i;
          while ($i < $len && substr($cmd, $i, 1) ne "\x27") { $i++; }
          exit 1 if $i >= $len;
          $val .= substr($cmd, $start, $i - $start);
          $i++;
        } elsif ($c eq "\"") {
          $quoted = 1;
          $i++;
          my $chunk = "";
          while ($i < $len && substr($cmd, $i, 1) ne "\"") {
            my $ch = substr($cmd, $i, 1);
            if ($ch eq "\\") {
              $i++;
              exit 1 if $i >= $len;
              my $nx = substr($cmd, $i, 1);
              if ($nx eq "\$" || $nx eq "`" || $nx eq "\"" || $nx eq "\\") {
                $chunk .= $nx;
              } else {
                $chunk .= "\\" . $nx;
              }
              $i++;
            } elsif ($ch eq "\$" || $ch eq "`") {
              $dynamic = 1;
              $chunk .= $ch;
              $i++;
            } else {
              $chunk .= $ch;
              $i++;
            }
          }
          exit 1 if $i >= $len;
          $val .= $chunk;
          $i++;
        } elsif ($c eq "\\") {
          $i++;
          exit 1 if $i >= $len;
          $val .= substr($cmd, $i, 1);
          $i++;
        } else {
          $dynamic = 1 if $c eq "\$" || $c eq "`";
          $val .= $c;
          $i++;
        }
      }
      push @tokens, [$val, $dynamic, $quoted];
    }

    my ($state, $dir) = ("none", "");
    my $idx = 0;
    my $in_env = 0;
    while ($idx < scalar(@tokens)) {
      my ($val, $dyn, $quoted) = @{$tokens[$idx]};
      if (!$in_env && ($val eq "env" || $val eq "/usr/bin/env")) {
        $in_env = 1;
        $idx++;
        next;
      }
      if ($in_env) {
        if ($val eq "--") {
          last;
        } elsif ($val eq "-i" || $val eq "-" || $val eq "--ignore-environment") {
          $state = "unset";
          $dir = "";
          $idx++;
          next;
        } elsif ($val eq "-u") {
          $idx++;
          exit 1 if $idx >= scalar(@tokens);
          my ($uname, $udyn) = @{$tokens[$idx]};
          exit 1 if $udyn && $uname =~ /CLAUDE_CONFIG_DIR/;
          if ($uname eq "CLAUDE_CONFIG_DIR") {
            $state = "unset";
            $dir = "";
          }
          $idx++;
          next;
        } elsif ($val =~ /^--unset=(.*)$/s) {
          if ($1 eq "CLAUDE_CONFIG_DIR") {
            $state = "unset";
            $dir = "";
          }
          $idx++;
          next;
        } elsif ($val =~ /^-/) {
          for (my $j = $idx + 1; $j < scalar(@tokens); $j++) {
            exit 1 if $tokens[$j][0] =~ /CLAUDE_CONFIG_DIR/;
          }
          last;
        }
      }
      if ($val =~ /^([A-Za-z_][A-Za-z0-9_]*)=(.*)$/s) {
        my ($k, $v) = ($1, $2);
        if ($k eq "CLAUDE_CONFIG_DIR") {
          exit 1 if $dyn;
          if (!$quoted && $home ne "") {
            if ($v eq "~") { $v = $home; }
            elsif ($v =~ m{^~/(.*)$}s) { $v = "$home/$1"; }
          }
          if ($v eq "") {
            $state = "unset";
            $dir = "";
          } else {
            $state = "dir";
            $dir = $v;
          }
        }
        $idx++;
        next;
      }
      last;
    }

    if ($state eq "dir") {
      print "dir\t$dir\n";
    } elsif ($state eq "unset") {
      print "unset\n";
    } else {
      print "none\n";
    }
  ' -- "$1"
}

# fm_quota_floor_read <harness> <declared-account> <account-root>
fm_quota_floor_read() {
  local harness=$1 declared=$2 root=$3 bin
  local -a clean=(env -u QUOTA_AXI_SNAPSHOT -u QUOTA_AXI_CLAUDE_PROFILES -u QUOTA_AXI_CLAUDE_SWAP)
  bin=$(fm_quota_floor_bin)
  command -v "$bin" >/dev/null 2>&1 || return 2
  case "$harness" in
  claude)
    if [ -n "$root" ]; then
      fm_run_timed "$FM_QUOTA_FLOOR_READ_SECONDS" "${clean[@]}" CLAUDE_CONFIG_DIR="$root" \
        "$bin" --provider claude --profile-only --json
    elif [ -n "$declared" ]; then
      fm_run_timed "$FM_QUOTA_FLOOR_READ_SECONDS" "${clean[@]}" -u CLAUDE_CONFIG_DIR \
        "$bin" --provider claude --json --no-credential-refresh --max-age 5m
    else
      fm_run_timed "$FM_QUOTA_FLOOR_READ_SECONDS" "${clean[@]}" \
        "$bin" --provider claude --json --no-credential-refresh --max-age 5m
    fi
    ;;
  codex)
    fm_run_timed "$FM_QUOTA_FLOOR_READ_SECONDS" "${clean[@]}" \
      "$bin" --provider codex --json --no-credential-refresh --max-age 5m
    ;;
  *) return 3 ;;
  esac </dev/null 2>/dev/null
  return 0
}

# fm_quota_floor_judge <harness> <snapshot-text>
fm_quota_floor_judge() {
  local verdict
  verdict=$(printf '%s\n' "$2" | jq -r --arg h "$1" --argjson floor "$FM_QUOTA_FLOOR_PCT" '
    [(.providers // [])[]? | select(.provider == $h)] as $rows |
    (if $h == "codex" then
       if .schemaVersion == 6 then
         (([$rows[] | select(.accountKey == "codex-home")] | first) //
          ([$rows[] | select(.accountKey == "default")] | first) // null)
       else
         (([$rows[] | select(.accountKey == "codex-home")] | first) //
          ([$rows[] | select(.accountKey == "default")] | first) // ($rows | first) // null)
       end
     else ($rows | first) // null end) as $row |
    if $row == null then "unknown no \($h) quota row"
    else
      [($row.windows // [])[] | select(.kind == "weekly" or .kind == "session")
        | select((.percentRemaining | type) == "number")] as $ws |
      if ($ws | length) == 0 then "unknown no weekly or 5-hour window"
      else ($ws | min_by(.percentRemaining)) as $w |
        (if $w.percentRemaining <= 0 then "exhausted"
         elif $w.percentRemaining < $floor then "below"
         else "ok" end) + " \($w.id) \($w.percentRemaining)"
      end
    end' 2>/dev/null) || verdict=
  [ -n "$verdict" ] || verdict="unknown quota-axi printed no snapshot"
  printf '%s\n' "$verdict"
}

# fm_quota_floor_measure <harness> <declared-account> <account-root>
fm_quota_floor_measure() {
  local snap rc=0
  snap=$(fm_quota_floor_read "$1" "$2" "$3") || rc=$?
  [ "$rc" -eq 0 ] || return 0
  fm_quota_floor_judge "$1" "$snap"
}

# fm_quota_floor_scan_listed <declared-account> <config-dir> <target-pct>
fm_quota_floor_scan_listed() {
  local declared=$1 config=$2 target_pct=$3 listed entry root v pct
  FM_QF_ABOVE_LINES=
  FM_QF_UNKNOWN_LINES=
  FM_QF_BEST_ENTRY=
  FM_QF_BEST_PCT=$target_pct
  listed=$(fm_worker_account_list claude "$config" 2>/dev/null) || listed=
  [ -n "$listed" ] || return 1
  while IFS= read -r entry; do
    [ -n "$entry" ] && [ "$entry" != "$declared" ] || continue
    root=$entry
    [ "$entry" != ordinary ] || root=
    v=$(fm_quota_floor_measure claude "$entry" "$root")
    case "$v" in
    ok\ *)
      FM_QF_ABOVE_LINES="${FM_QF_ABOVE_LINES}reroute: --account $entry (lowest weekly or 5-hour window ${v##* }%)"$'\n'
      ;;
    unknown\ *)
      FM_QF_UNKNOWN_LINES="${FM_QF_UNKNOWN_LINES}reroute: --account $entry (quota not measured)"$'\n'
      ;;
    below\ *)
      pct=${v##* }
      if fm_quota_floor_gt "$pct" "$FM_QF_BEST_PCT"; then
        FM_QF_BEST_ENTRY=$entry
        FM_QF_BEST_PCT=$pct
      fi
      ;;
    esac
  done <<< "$listed"
  return 0
}

# fm_quota_floor_check <harness> <declared-account> <account-root> <config-dir> <kind> <id> [raw-command]
fm_quota_floor_check() {
  local harness=$1 declared=$2 root=$3 config=$4 kind=$5 id=$6 raw=${7:-}
  local bin raw_ov raw_mode=0 verdict label pct win amb_v amb_pct
  case "$harness" in claude | codex) ;; *) return 0 ;; esac
  bin=$(fm_quota_floor_bin)
  command -v "$bin" >/dev/null 2>&1 || return 0

  if [ "$harness" = claude ] && [ -z "$declared" ] && [ -n "$raw" ]; then
    if ! raw_ov=$(fm_quota_floor_raw_claude_override "$raw"); then
      printf 'quota-floor: refused claude raw launch for %s: CLAUDE_CONFIG_DIR override cannot be resolved statically for the quota check\n' \
        "$id" >&2
      return 1
    fi
    case "$raw_ov" in
    dir$'\t'*)
      declared=${raw_ov#dir$'\t'}
      root=$declared
      raw_mode=1
      ;;
    unset)
      declared=ordinary
      root=
      raw_mode=1
      ;;
    esac
  fi

  verdict=$(fm_quota_floor_measure "$harness" "$declared" "$root")
  [ -n "$verdict" ] || return 0
  label=${declared:-the launching account}

  case "$verdict" in
  ok\ *)
    return 0
    ;;
  unknown\ *)
    printf 'notice: quota floor: could not measure %s quota for account %s (%s); launching %s anyway\n' \
      "$harness" "$label" "${verdict#unknown }" "$id" >&2
    return 0
    ;;
  exhausted\ *)
    pct=${verdict##* }
    win=${verdict#exhausted }
    win=${win% *}
    {
      printf 'quota-floor: refused %s account %s: %s at %s%% (exhausted; no usable runway above 0%%); not launching %s on it\n' \
        "$harness" "$label" "$win" "$pct" "$id"
      [ "$harness" != codex ] || printf 'quota-floor: Firstmate never spends Codex credits, which a Codex plan falls back to once its windows run out\n'
      if [ "$raw_mode" -eq 1 ]; then
        amb_v=$(fm_quota_floor_measure claude "" "")
        case "$amb_v" in
        ok\ * | below\ *)
          printf 'reroute: drop the raw CLAUDE_CONFIG_DIR override to use the launching account (lowest weekly or 5-hour window %s%%)\n' "${amb_v##* }"
          ;;
        unknown\ *)
          printf 'reroute: drop the raw CLAUDE_CONFIG_DIR override to use the launching account (quota not measured)\n'
          ;;
        *)
          printf 'reroute: choose another runtime or account with usable quota left (bin/fm-quota-reroute.sh suggest names one)\n'
          ;;
        esac
      elif [ "$harness" = claude ] && fm_quota_floor_scan_listed "$declared" "$config" 0; then
        [ "$kind" != secondmate ] || printf 'reroute: bin/fm-supervisor-failover.sh secondmate %s (run with FM_HOME set to its owning home)\n' "$id"
        if [ -n "$FM_QF_ABOVE_LINES" ]; then
          printf '%s' "$FM_QF_ABOVE_LINES"
        elif [ -n "$FM_QF_BEST_ENTRY" ]; then
          printf 'reroute: --account %s (lowest weekly or 5-hour window %s%%; all declared Claude accounts are under %s%%, greatest remaining above 0%%)\n' \
            "$FM_QF_BEST_ENTRY" "$FM_QF_BEST_PCT" "$FM_QUOTA_FLOOR_PCT"
        fi
        if [ -n "$FM_QF_ABOVE_LINES$FM_QF_BEST_ENTRY$FM_QF_UNKNOWN_LINES" ]; then
          printf '%s' "$FM_QF_UNKNOWN_LINES"
        else
          printf 'reroute: no other declared Claude account has usable runway above 0%%; choose another runtime (bin/fm-quota-reroute.sh suggest names one)\n'
        fi
      elif [ "$kind" = secondmate ]; then
        printf 'reroute: bin/fm-supervisor-failover.sh secondmate %s (run with FM_HOME set to its owning home)\n' "$id"
      else
        printf 'reroute: choose another runtime or account with usable quota left (bin/fm-quota-reroute.sh suggest names one)\n'
      fi
    } >&2
    return 1
    ;;
  below\ *)
    pct=${verdict##* }
    win=${verdict#below }
    win=${win% *}
    if [ "$raw_mode" -eq 1 ]; then
      amb_v=$(fm_quota_floor_measure claude "" "")
      case "$amb_v" in
      ok\ *)
        {
          printf 'quota-floor: refused claude account %s: %s at %s%% (under %s%%); not launching %s on it\n' \
            "$label" "$win" "$pct" "$FM_QUOTA_FLOOR_PCT" "$id"
          printf 'reroute: drop the raw CLAUDE_CONFIG_DIR override to use the launching account (lowest weekly or 5-hour window %s%%)\n' "${amb_v##* }"
        } >&2
        return 1
        ;;
      below\ *)
        amb_pct=${amb_v##* }
        if fm_quota_floor_gt "$amb_pct" "$pct"; then
          {
            printf 'quota-floor: refused claude account %s: %s at %s%% (under %s%%); not launching %s on it\n' \
              "$label" "$win" "$pct" "$FM_QUOTA_FLOOR_PCT" "$id"
            printf 'reroute: drop the raw CLAUDE_CONFIG_DIR override to use the launching account (lowest weekly or 5-hour window %s%%; greatest remaining above 0%%)\n' "$amb_pct"
          } >&2
          return 1
        fi
        ;;
      esac
      {
        printf 'notice: quota-floor: breach on claude account %s: %s at %s%% (under %s%%); no known account is at or above %s%%, dispatching %s with disclosure (never pausing work on a quota floor)\n' \
          "$label" "$win" "$pct" "$FM_QUOTA_FLOOR_PCT" "$FM_QUOTA_FLOOR_PCT" "$id"
        case "$amb_v" in
        unknown\ *) printf 'reroute: drop the raw CLAUDE_CONFIG_DIR override to use the launching account (quota not measured)\n' ;;
        esac
      } >&2
      return 0
    fi

    if [ "$harness" = claude ] && fm_quota_floor_scan_listed "$declared" "$config" "$pct"; then
      if [ -n "$FM_QF_ABOVE_LINES" ]; then
        {
          printf 'quota-floor: refused claude account %s: %s at %s%% (under %s%%); not launching %s on it\n' \
            "$label" "$win" "$pct" "$FM_QUOTA_FLOOR_PCT" "$id"
          [ "$kind" != secondmate ] || printf 'reroute: bin/fm-supervisor-failover.sh secondmate %s (run with FM_HOME set to its owning home)\n' "$id"
          printf '%s' "$FM_QF_ABOVE_LINES" "$FM_QF_UNKNOWN_LINES"
        } >&2
        return 1
      fi
      if [ -n "$FM_QF_BEST_ENTRY" ]; then
        {
          printf 'quota-floor: refused claude account %s: %s at %s%% (under %s%%); not launching %s on it\n' \
            "$label" "$win" "$pct" "$FM_QUOTA_FLOOR_PCT" "$id"
          [ "$kind" != secondmate ] || printf 'reroute: bin/fm-supervisor-failover.sh secondmate %s (run with FM_HOME set to its owning home)\n' "$id"
          printf 'reroute: --account %s (lowest weekly or 5-hour window %s%%; all declared Claude accounts are under %s%%, greatest remaining above 0%%)\n' \
            "$FM_QF_BEST_ENTRY" "$FM_QF_BEST_PCT" "$FM_QUOTA_FLOOR_PCT"
          printf '%s' "$FM_QF_UNKNOWN_LINES"
        } >&2
        return 1
      fi
      {
        printf 'notice: quota-floor: breach on claude account %s: %s at %s%% (under %s%%); all declared Claude accounts are below %s%%, dispatching %s on strongest eligible account with disclosure (never pausing work on a quota floor)\n' \
          "$label" "$win" "$pct" "$FM_QUOTA_FLOOR_PCT" "$FM_QUOTA_FLOOR_PCT" "$id"
        [ "$kind" != secondmate ] || printf 'reroute: bin/fm-supervisor-failover.sh secondmate %s (run with FM_HOME set to its owning home)\n' "$id"
        printf '%s' "$FM_QF_UNKNOWN_LINES"
      } >&2
      return 0
    fi

    {
      printf 'notice: quota-floor: breach on %s account %s: %s at %s%% (under %s%%); no other declared account is at or above %s%%, dispatching %s with disclosure (never pausing work on a quota floor)\n' \
        "$harness" "$label" "$win" "$pct" "$FM_QUOTA_FLOOR_PCT" "$FM_QUOTA_FLOOR_PCT" "$id"
      [ "$harness" != codex ] || printf 'notice: quota-floor: Codex falls back to paid credits once its windows reach 0%%; choose another runtime with at least %s%% left when one is available\n' "$FM_QUOTA_FLOOR_PCT"
      if [ "$kind" = secondmate ]; then
        printf 'reroute: bin/fm-supervisor-failover.sh secondmate %s (run with FM_HOME set to its owning home)\n' "$id"
      else
        printf 'reroute: choose another runtime or account with at least %s%% left (bin/fm-quota-reroute.sh suggest names one)\n' "$FM_QUOTA_FLOOR_PCT"
      fi
    } >&2
    return 0
    ;;
  esac
  return 0
}
