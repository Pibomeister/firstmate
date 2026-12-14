# shellcheck shell=bash
# fm-lavish-lib.sh - single owner of active Lavish session detection for
# worktree cleanup (bin/fm-teardown.sh and bin/fm-worktree-cleanup.sh).
#
# Usage: . bin/fm-lavish-lib.sh
#
# A worktree must not be removed or returned while it holds an active Lavish
# review session or an unretired Lavish process-event poll, because removal
# deletes the HTML artifact (and its local sibling assets) served by that
# session. Two authoritative sources are checked:
#   1. Lavish's persisted session store:
#      ${LAVISH_AXI_STATE_DIR:-$HOME/.lavish-axi}/state.json
#      A session whose status is "open", "feedback", or any unrecognized or
#      missing non-"ended" status is active. An "ended" session is still active
#      while pending_prompts > 0 or its prompts or artifact_failures arrays are
#      non-empty (the "Send & End" feedback window before a poller drains it).
#      An "ended" session with no pending feedback is inactive and allowed.
#   2. Unretired Firstmate process-event registrations under each supplied
#      <state-dir>/procevent/*.source whose adapter=lavish and whose argv
#      carries `poll <artifact>`.
#
# Path matching canonicalizes both the target worktree and each active artifact
# path (falling back to the nearest existing ancestor's realpath when the leaf
# file is missing) and checks exact directory boundaries so a sibling path
# prefix (such as <wt>-other) never blocks <wt>.
#
# Fail-closed boundary: an absent state.json or absent procevent directory is
# clean (no active sessions). An existing but unreadable, non-regular,
# dangling-symlink, or malformed state.json - or an unreadable/symlinked
# procevent directory or source file - fails closed with FM_LAVISH_ERROR set.
# Output summaries include only session status, session key / procevent source
# id, URL (when present), and artifact path; prompt, chat, and HTML contents
# are never emitted.

FM_LAVISH_MATCHES=
FM_LAVISH_ERROR=

fm_lavish_state_file() {
  printf '%s/state.json\n' "${LAVISH_AXI_STATE_DIR:-$HOME/.lavish-axi}"
}

fm_lavish_trim_slash() {  # <path>
  local path=$1
  while [ "${#path}" -gt 1 ] && [ "${path%/}" != "$path" ]; do
    path=${path%/}
  done
  printf '%s\n' "$path"
}

fm_lavish_path_in_dir() {  # <file> <dir>
  local file=$1 dir=$2
  [ -n "$file" ] && [ -n "$dir" ] || return 1
  if [ "$dir" = / ]; then
    case "$file" in
      /*) return 0 ;;
      *) return 1 ;;
    esac
  fi
  case "$file" in
    "$dir"|"$dir"/*) return 0 ;;
    *) return 1 ;;
  esac
}

fm_lavish_canonicalize_path_bash() {  # <path>
  local target=$1 cur parent base tail='' resolved
  [ -n "$target" ] || return 1
  if [ -d "$target" ]; then
    (CDPATH='' cd -- "$target" 2>/dev/null && pwd -P) && return 0
  fi
  cur=$(fm_lavish_trim_slash "$target")
  while [ -n "$cur" ] && [ "$cur" != / ]; do
    if [ -d "$cur" ] && resolved=$(CDPATH='' cd -- "$cur" 2>/dev/null && pwd -P); then
      if [ -n "$tail" ]; then
        if [ "$resolved" = / ]; then
          printf '/%s\n' "$tail"
        else
          printf '%s/%s\n' "$resolved" "$tail"
        fi
      else
        printf '%s\n' "$resolved"
      fi
      return 0
    fi
    case "$cur" in
      */*)
        base=${cur##*/}
        parent=${cur%/*}
        [ -n "$parent" ] || parent=/
        ;;
      *) break ;;
    esac
    if [ -n "$tail" ]; then
      tail="$base/$tail"
    else
      tail=$base
    fi
    cur=$parent
  done
  printf '%s\n' "$target"
}

# Read active entries from Lavish's state.json into <raw-out>, each line:
#   <raw-file>\037<state>\037<id>\037<url>\037store
fm_lavish_read_store_active() {  # <store-path> <raw-out>
  local store=$1 raw_out=$2 store_dir
  store_dir=${store%/*}
  if [ "$store_dir" != "$store" ] && [ -n "$store_dir" ]; then
    if [ ! -e "$store_dir" ] && [ ! -L "$store_dir" ]; then
      return 0
    fi
    if [ ! -d "$store_dir" ] || [ ! -r "$store_dir" ] || [ ! -x "$store_dir" ]; then
      FM_LAVISH_ERROR="Lavish session store directory is unreadable: $store_dir"
      return 1
    fi
  fi
  if [ ! -e "$store" ] && [ ! -L "$store" ]; then
    return 0
  fi
  if [ ! -f "$store" ] || [ ! -r "$store" ]; then
    FM_LAVISH_ERROR="Lavish session store is unreadable: $store"
    return 1
  fi
  if [ ! -s "$store" ]; then
    FM_LAVISH_ERROR="Lavish session store is empty or invalid JSON: $store"
    return 1
  fi
  if command -v jq >/dev/null 2>&1; then
    jq -rs '
      def clean: gsub("[\\x00-\\x1f\\x7f]"; " ");
      if (length != 1) or (.[0] | type != "object") or (.[0].sessions | type != "object") then
        error("invalid Lavish session store")
      else
        .[0].sessions | to_entries[] |
        if (.value | type) != "object" then
          error("invalid Lavish session entry")
        else
          .key as $k | .value as $v |
          (if ($v | has("status")) and ($v.status != null) then
             if ($v.status | type) == "string" then $v.status else "unknown" end
           else "" end) as $raw_status |
          (
            (if ($v | has("pending_prompts")) and ($v.pending_prompts != null) then
               if ($v.pending_prompts | type) == "number" then ($v.pending_prompts > 0) else true end
             else false end)
            or (if ($v | has("prompts")) and ($v.prompts != null) then
                  if ($v.prompts | type) == "array" then (($v.prompts | length) > 0) else true end
                else false end)
            or (if ($v | has("artifact_failures")) and ($v.artifact_failures != null) then
                  if ($v.artifact_failures | type) == "array" then (($v.artifact_failures | length) > 0) else true end
                else false end)
          ) as $has_pending |
          if ($raw_status == "ended") and ($has_pending | not) then
            empty
          else
            (if $raw_status == "ended" then "feedback-pending"
             elif $raw_status == "" then "unknown"
             else ($raw_status | clean) end) as $state |
            ($v.file // "" | if type == "string" then . else "" end) as $file |
            ($v.key // $k | if type == "string" and length > 0 then . else $k end | clean) as $id |
            ($v.url // "" | if type == "string" then . else "" end | clean) as $url |
            if ($file == "") or ($file | test("[\\x00\\n\\r\\x1f]")) then
              error("Lavish session entry has missing or unsafe file path")
            else
              [$file, $state, $id, $url, "store"] | join("\u001f")
            end
          end
        end
      end
    ' "$store" >> "$raw_out" 2>/dev/null || {
      FM_LAVISH_ERROR="Lavish session store is invalid JSON or malformed: $store"
      return 1
    }
    return 0
  fi
  if command -v perl >/dev/null 2>&1; then
    perl -MJSON::PP -e '
      use strict;
      use warnings;
      my ($path) = @ARGV;
      open my $fh, "<:raw", $path or exit 1;
      local $/;
      my $raw = <$fh>;
      close $fh or exit 1;
      binmode STDOUT, ":encoding(UTF-8)";
      my $doc = eval { decode_json($raw) };
      exit 1 if $@ || ref($doc) ne "HASH" || ref($doc->{sessions}) ne "HASH";
      my $clean = sub {
        my ($s) = @_;
        $s = "" unless defined $s;
        $s =~ s/[\x00-\x1f\x7f]/ /g;
        return $s;
      };
      for my $k (sort keys %{$doc->{sessions}}) {
        my $v = $doc->{sessions}{$k};
        exit 1 unless ref($v) eq "HASH";
        my $raw_status = !defined($v->{status}) ? ""
          : ref($v->{status}) ? "unknown" : $v->{status};
        my $pending = 0;
        if (defined $v->{pending_prompts}) {
          $pending = (!ref($v->{pending_prompts}) && $v->{pending_prompts} =~ /\A-?[0-9]+(?:\.[0-9]+)?\z/)
            ? ($v->{pending_prompts} > 0 ? 1 : 0) : 1;
        }
        if (defined $v->{prompts}) {
          $pending = 1 if ref($v->{prompts}) ne "ARRAY" || @{$v->{prompts}} > 0;
        }
        if (defined $v->{artifact_failures}) {
          $pending = 1 if ref($v->{artifact_failures}) ne "ARRAY" || @{$v->{artifact_failures}} > 0;
        }
        next if $raw_status eq "ended" && !$pending;
        my $state = $raw_status eq "ended" ? "feedback-pending"
          : $raw_status eq "" ? "unknown" : $clean->($raw_status);
        my $file = (defined($v->{file}) && !ref($v->{file})) ? $v->{file} : "";
        exit 1 if $file eq "" || $file =~ /[\x00\n\r\x1f]/;
        my $id = (defined($v->{key}) && !ref($v->{key}) && length($v->{key}))
          ? $clean->($v->{key}) : $clean->($k);
        my $url = (defined($v->{url}) && !ref($v->{url})) ? $clean->($v->{url}) : "";
        print join("\x1f", $file, $state, $id, $url, "store"), "\n";
      }
    ' "$store" >> "$raw_out" 2>/dev/null || {
      FM_LAVISH_ERROR="Lavish session store is invalid JSON or malformed: $store"
      return 1
    }
    return 0
  fi
  FM_LAVISH_ERROR="cannot parse Lavish session store at $store (neither jq nor perl is available)"
  return 1
}

# Read unretired adapter=lavish procevent sources from <state-dir>/procevent/
# into <raw-out>, each line:
#   <raw-file>\037armed\037<source-id>\037\037procevent
fm_lavish_read_procevent_sources() {  # <state-dir> <raw-out>
  local state_dir=$1 raw_out=$2 reg src source_id adapter in_argv prev_arg artifact line
  [ -n "$state_dir" ] || return 0
  reg="$state_dir/procevent"
  if [ ! -e "$reg" ] && [ ! -L "$reg" ]; then
    return 0
  fi
  if [ -L "$reg" ] || [ ! -d "$reg" ] || [ ! -r "$reg" ] || [ ! -x "$reg" ]; then
    FM_LAVISH_ERROR="procevent registry is unreadable or unsafe: $reg"
    return 1
  fi
  for src in "$reg"/*.source; do
    [ -e "$src" ] || [ -L "$src" ] || continue
    if [ -L "$src" ] || [ ! -f "$src" ] || [ ! -r "$src" ]; then
      FM_LAVISH_ERROR="procevent source is unreadable or unsafe: $src"
      return 1
    fi
    adapter=''
    in_argv=0
    prev_arg=''
    artifact=''
    while IFS= read -r line || [ -n "$line" ]; do
      if [ "$in_argv" -eq 0 ]; then
        case "$line" in
          adapter=*) adapter=${line#adapter=} ;;
          argv:) in_argv=1 ;;
        esac
      else
        if [ "$prev_arg" = poll ] && [ -z "$artifact" ]; then
          artifact=$line
          break
        fi
        prev_arg=$line
      fi
    done < "$src"
    [ "$adapter" = lavish ] || continue
    if [ -z "$artifact" ]; then
      FM_LAVISH_ERROR="procevent lavish source is missing its artifact path: $src"
      return 1
    fi
    case "$artifact" in
      *$'\037'*|*$'\r'*)
        FM_LAVISH_ERROR="procevent source carries an unsafe artifact path: $src"
        return 1
        ;;
    esac
    source_id=${src##*/}
    source_id=${source_id%.source}
    printf '%s\037armed\037%s\037\037procevent\n' "$artifact" "$source_id" >> "$raw_out"
  done
}

# Collect all active Lavish sessions (from Lavish's state.json and any supplied
# Firstmate state directories' procevent registries) into <out-file>.
# Each output row is delimited by ASCII unit separator (\037):
#   <canon-file>\037<raw-file>\037<state>\037<id>\037<url>\037<origin>
# Returns 0 on success, 1 on failure (with FM_LAVISH_ERROR set).
fm_lavish_collect_active_sessions() {  # <out-file> [<state-dir>...]
  local out=$1 store raw_tmp state_dir raw_file state id url origin canon
  shift
  FM_LAVISH_ERROR=
  raw_tmp=$(mktemp "${TMPDIR:-/tmp}/fm-lavish-raw.XXXXXX") || {
    FM_LAVISH_ERROR="cannot create temporary file for Lavish session scan"
    return 1
  }
  store=$(fm_lavish_state_file)
  if ! fm_lavish_read_store_active "$store" "$raw_tmp"; then
    rm -f -- "$raw_tmp"
    return 1
  fi
  for state_dir in "$@"; do
    if ! fm_lavish_read_procevent_sources "$state_dir" "$raw_tmp"; then
      rm -f -- "$raw_tmp"
      return 1
    fi
  done
  if [ ! -s "$raw_tmp" ]; then
    : > "$out" || {
      rm -f -- "$raw_tmp"
      FM_LAVISH_ERROR="cannot write Lavish session cache: $out"
      return 1
    }
    rm -f -- "$raw_tmp"
    return 0
  fi
  if command -v perl >/dev/null 2>&1; then
    if ! perl -MCwd=realpath -e '
      use strict;
      use warnings;
      sub canon_path {
        my ($p) = @_;
        return "" unless defined $p && length $p;
        my $r = realpath($p);
        return $r if defined $r;
        my @tail;
        my $cur = $p;
        $cur =~ s{/+$}{} if length($cur) > 1;
        while (length $cur && $cur ne "/") {
          my $try = realpath($cur);
          if (defined $try) {
            return @tail ? ($try eq "/" ? "/" . join("/", @tail) : join("/", $try, @tail)) : $try;
          }
          if ($cur =~ m{\A(.*)/([^/]+)\z}) {
            my ($parent, $base) = ($1, $2);
            unshift @tail, $base;
            $cur = length($parent) ? $parent : "/";
          } else {
            last;
          }
        }
        return $p;
      }
      while (my $line = <STDIN>) {
        chomp $line;
        my @f = split /\x1f/, $line, -1;
        next unless @f >= 5;
        my $c = canon_path($f[0]);
        $c =~ s{/+$}{} if length($c) > 1;
        print join("\x1f", $c, @f[0..4]), "\n";
      }
    ' < "$raw_tmp" > "$out"; then
      rm -f -- "$raw_tmp"
      FM_LAVISH_ERROR="cannot canonicalize Lavish session paths"
      return 1
    fi
  else
    : > "$out" || {
      rm -f -- "$raw_tmp"
      FM_LAVISH_ERROR="cannot write Lavish session cache: $out"
      return 1
    }
    while IFS=$'\037' read -r raw_file state id url origin; do
      [ -n "$raw_file" ] || continue
      canon=$(fm_lavish_canonicalize_path_bash "$raw_file")
      canon=$(fm_lavish_trim_slash "$canon")
      printf '%s\037%s\037%s\037%s\037%s\037%s\n' \
        "$canon" "$raw_file" "$state" "$id" "$url" "$origin" >> "$out"
    done < "$raw_tmp"
  fi
  rm -f -- "$raw_tmp"
  return 0
}

# Check a pre-collected active-session cache against one worktree path.
# Returns:
#   0  one or more active Lavish sessions live under <worktree-path>
#      (FM_LAVISH_MATCHES holds one human-readable line per session)
#   1  no active Lavish sessions live under <worktree-path>
#   2  cache unreadable or worktree path empty (FM_LAVISH_ERROR set)
fm_lavish_worktree_active_sessions() {  # <cache-file> <worktree-path>
  local cache=$1 wt=$2 wt_raw wt_phys canon raw state id url origin
  local i found idx line detail pe_existing
  local -a m_canon=() m_file=() m_state=() m_id=() m_url=() m_origin=() m_pe=()
  FM_LAVISH_MATCHES=
  FM_LAVISH_ERROR=
  if [ -z "$wt" ]; then
    FM_LAVISH_ERROR="worktree path is empty"
    return 2
  fi
  if [ ! -f "$cache" ] || [ ! -r "$cache" ]; then
    FM_LAVISH_ERROR="Lavish session cache is unreadable: $cache"
    return 2
  fi
  [ -s "$cache" ] || return 1
  wt_raw=$(fm_lavish_trim_slash "$wt")
  wt_phys=$(CDPATH='' cd -- "$wt" 2>/dev/null && pwd -P) || wt_phys=$wt_raw
  wt_phys=$(fm_lavish_trim_slash "$wt_phys")
  while IFS=$'\037' read -r canon raw state id url origin; do
    [ -n "$raw" ] || continue
    if ! fm_lavish_path_in_dir "$canon" "$wt_phys" \
       && ! fm_lavish_path_in_dir "$raw" "$wt_phys" \
       && ! fm_lavish_path_in_dir "$raw" "$wt_raw"; then
      continue
    fi
    if [ "$origin" = procevent ]; then
      found=0
      for ((i = 0; i < ${#m_canon[@]}; i++)); do
        if [ "${m_canon[$i]}" = "$canon" ] && [ "${m_origin[$i]}" = store ]; then
          pe_existing=${m_pe[$i]}
          case ",$pe_existing," in
            *,"$id",*) ;;
            ,,) m_pe[i]=$id ;;
            *) m_pe[i]="$pe_existing,$id" ;;
          esac
          found=1
        elif [ "${m_canon[$i]}" = "$canon" ] && [ "${m_origin[$i]}" = procevent ] && [ "${m_id[$i]}" = "$id" ]; then
          found=1
        fi
      done
      [ "$found" -eq 0 ] || continue
    fi
    m_canon+=("$canon")
    m_file+=("$raw")
    m_state+=("$state")
    m_id+=("$id")
    m_url+=("$url")
    m_origin+=("$origin")
    m_pe+=("")
  done < "$cache"
  [ "${#m_file[@]}" -gt 0 ] || return 1
  for ((idx = 0; idx < ${#m_file[@]}; idx++)); do
    if [ "${m_origin[$idx]}" = procevent ]; then
      line="armed procevent ${m_id[$idx]}: ${m_file[$idx]}"
    else
      detail=
      if [ -n "${m_url[$idx]}" ]; then
        detail="${m_url[$idx]}"
      fi
      if [ -n "${m_pe[$idx]}" ]; then
        if [ -n "$detail" ]; then
          detail="$detail, procevent ${m_pe[$idx]}"
        else
          detail="procevent ${m_pe[$idx]}"
        fi
      fi
      if [ -n "$detail" ]; then
        line="${m_state[$idx]} session ${m_id[$idx]} ($detail): ${m_file[$idx]}"
      else
        line="${m_state[$idx]} session ${m_id[$idx]}: ${m_file[$idx]}"
      fi
    fi
    if [ -n "$FM_LAVISH_MATCHES" ]; then
      FM_LAVISH_MATCHES="$FM_LAVISH_MATCHES
$line"
    else
      FM_LAVISH_MATCHES=$line
    fi
  done
  return 0
}

# One-shot check for a single worktree against Lavish's session store and any
# supplied Firstmate state directories.
# Returns: 0 = active session(s) found (FM_LAVISH_MATCHES set),
#          1 = no active sessions,
#          2 = inspection failed (FM_LAVISH_ERROR set).
fm_lavish_check_worktree() {  # <worktree-path> [<state-dir>...]
  local wt=$1 cache rc=0
  shift
  FM_LAVISH_MATCHES=
  FM_LAVISH_ERROR=
  cache=$(mktemp "${TMPDIR:-/tmp}/fm-lavish-cache.XXXXXX") || {
    # shellcheck disable=SC2034 # Output variable read by callers.
    FM_LAVISH_ERROR="cannot create temporary cache for Lavish session check"
    return 2
  }
  if ! fm_lavish_collect_active_sessions "$cache" "$@"; then
    rm -f -- "$cache"
    return 2
  fi
  fm_lavish_worktree_active_sessions "$cache" "$wt" || rc=$?
  rm -f -- "$cache"
  return "$rc"
}
