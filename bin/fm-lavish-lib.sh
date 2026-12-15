# shellcheck shell=bash
# fm-lavish-lib.sh - single owner of active Lavish session detection for
# worktree cleanup (bin/fm-teardown.sh and bin/fm-worktree-cleanup.sh).
#
# Usage: . bin/fm-lavish-lib.sh
#
# Check the same LAVISH_AXI_STATE_DIR as Lavish (default $HOME/.lavish-axi).
# A missing state.json permits cleanup. An inspection error blocks it.
# An artifact inside the target by recorded or resolved path protects it,
# even if Git ignores the file. Open, feedback and unknown states block cleanup.
# An ended session clears the guard only when no pending prompts, queued
# prompts or artifact failures remain. A process-event registration alone
# does not keep the worktree.
fm_lavish_check_worktree() {
  local target=$1 dir=${LAVISH_AXI_STATE_DIR:-$HOME/.lavish-axi} match
  FM_LAVISH_ERROR=
  if ! match=$(perl -MJSON::PP -MCwd=realpath -MEncode=encode_utf8 -e '
    use strict;
    use warnings;
    my ($dir, $target) = @ARGV;
    my $store = "$dir/state.json";
    for my $path ($dir, $store) {
      unless (lstat($path)) {
        exit 0 if $!{ENOENT};
        die;
      }
      die unless $path eq $dir ? (-d $dir && -r $dir && -x $dir) : -f $store;
    }
    my $root = realpath($target) // die;
    open my $fh, "<:raw", $store or die;
    local $/;
    my $doc = decode_json(scalar <$fh>);
    close $fh or die;
    die unless ref($doc) eq "HASH" && ref($doc->{sessions}) eq "HASH";
    for my $v (values %{$doc->{sessions}}) {
      die unless ref($v) eq "HASH";
      my $status = $v->{status} // "";
      if ($status eq "ended") {
        my $count = $v->{pending_prompts} // 0;
        my $pending = ref($count) || $count !~ /\A0+\z/;
        for my $field (qw(prompts artifact_failures)) {
          my $items = $v->{$field} // [];
          $pending ||= ref($items) ne "ARRAY" || @$items;
        }
        next unless $pending;
        $status = "feedback-pending";
      } elsif ($status ne "open" && $status ne "feedback") {
        $status = "unknown";
      }
      my $file = encode_utf8($v->{file} // "");
      die unless $file =~ m{\A/} && $file !~ /[\x00-\x1f\x7f]/;
      my $path = $file;
      my $tail = "";
      while (!lstat($path)) {
        die unless $!{ENOENT} && $path =~ s{/([^/]+)\z}{};
        $tail = "/$1$tail";
        $path ||= "/";
      }
      my $resolved = (realpath($path) // die) . $tail;
      if ($resolved eq $root || index($resolved, "$root/") == 0 ||
          index($file, "$root/") == 0 || index($file, "$target/") == 0) {
        print "$status $file";
        last;
      }
    }
  ' "$dir" "$target" 2>/dev/null); then
    FM_LAVISH_ERROR="cannot inspect Lavish sessions"
    return 1
  fi
  if [ -n "$match" ]; then
    FM_LAVISH_ERROR="active Lavish session ($match)"
    return 1
  fi
}
