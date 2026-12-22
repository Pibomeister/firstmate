#!/usr/bin/env bash
# Public manager contract: an uninstalled unit is uncovered, and rendered units
# restart the foreground owner without depending on a captain turn. Units carry
# a PATH with ~/.local/bin, and a watcher whose owner started with launchd's bare
# PATH still finds tools installed only there.
set -eu

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"
# shellcheck disable=SC2034 # make_case in wake-helpers.sh reads this fixture root.
TMP_ROOT=$(fm_test_tmproot fm-monitor-watchdog-manager-tests)
SCRIPT="$ROOT/bin/fm-monitor-watchdog.sh"
home=$(make_case manager)
mkdir -p "$home/config"

name=$(FM_HOME="$home" bash "$SCRIPT" manager-name)
case "$name" in firstmate-monitor-watchdog-*) ;; *) fail "invalid manager name: $name" ;; esac

if [ "$(uname -s)" = Darwin ]; then
  FM_HOME="$home" bash "$SCRIPT" manager-status > "$home/status.out" 2>&1 && fail 'uninstalled manager appeared covered'
  grep -q 'uncovered' "$home/status.out" || fail 'uninstalled manager was not reported uncovered'
  FM_HOME="$home" bash "$SCRIPT" render-launchd > "$home/$name.plist" || fail 'launchd render failed'
  plutil -lint "$home/$name.plist" >/dev/null || fail 'invalid launchd plist'
  grep -q '<key>KeepAlive</key>' "$home/$name.plist" || fail 'launchd unit does not restart owner'
  grep -q '<key>RunAtLoad</key>' "$home/$name.plist" || fail 'launchd unit does not start at login'
else
  FM_HOME="$home" bash "$SCRIPT" render-systemd > "$home/$name.service" || fail 'systemd render failed'
  grep -q '^Restart=always$' "$home/$name.service" || fail 'systemd unit does not restart owner'
  grep -q '^WantedBy=default.target$' "$home/$name.service" || fail 'systemd unit is not enableable'
fi
pass 'native manager render and uncovered status'

BARE_PATH=/usr/bin:/bin:/usr/sbin:/sbin
user_home="$TMP_ROOT/user & home"
user_bin="$user_home/.local/bin"
mkdir -p "$user_bin"

# Both renderers are plain text, so each is checked on every platform.
HOME="$user_home" PATH="$BARE_PATH" FM_HOME="$home" bash "$SCRIPT" render-launchd > "$home/path.plist" \
  || fail 'launchd render failed under a bare PATH'
grep -qF "<key>PATH</key><string>$BARE_PATH:$TMP_ROOT/user &amp; home/.local/bin</string>" "$home/path.plist" \
  || fail "launchd unit does not carry the user bin directory: $(cat "$home/path.plist")"
if command -v plutil >/dev/null 2>&1; then
  plutil -lint "$home/path.plist" >/dev/null || fail 'launchd unit with an escaped PATH is invalid'
fi
HOME="$user_home" PATH="$BARE_PATH" FM_HOME="$home" bash "$SCRIPT" render-systemd > "$home/path.service" \
  || fail 'systemd render failed under a bare PATH'
grep -qxF "Environment=\"PATH=$BARE_PATH:$user_bin\"" "$home/path.service" \
  || fail "systemd unit does not carry the user bin directory: $(cat "$home/path.service")"
pass 'rendered launchd and systemd units carry a PATH with the user bin directory'

# A host may also have a system jq, so a tool that exists only in the fixture
# keeps this case meaningful there.
real_jq=$(command -v jq) || { echo 'skip: jq not found'; exit 0; }
ln -s "$real_jq" "$user_bin/jq"
printf '#!/bin/sh\nexit 0\n' > "$user_bin/fm-user-bin-only"
probe="$TMP_ROOT/heartbeat-probe"
cat > "$probe" <<'SH'
#!/bin/bash
{ command -v fm-user-bin-only && jq -n '"jq runs"'; } > "$FM_STATE_OVERRIDE/probe.tmp" 2>&1
printf 'rc=%s\n' "$?" >> "$FM_STATE_OVERRIDE/probe.tmp"
mv -f "$FM_STATE_OVERRIDE/probe.tmp" "$FM_STATE_OVERRIDE/probe.out"
SH
chmod +x "$user_bin/fm-user-bin-only" "$probe"

home=$(make_case bare-path)
mkdir -p "$home/config"
fm_test_track_watcher_state "$home/state"
HOME="$user_home" PATH="$BARE_PATH" LC_ALL=C \
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
  FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
  FM_ARM_CONFIRM_TIMEOUT=30 FM_HEARTBEAT_BIN="$probe" \
  bash "$SCRIPT" run > "$home/watchdog.out" 2>&1 &
owner=$!
i=0
while [ ! -f "$home/state/probe.out" ] && [ "$i" -lt 300 ]; do
  sleep 0.1
  i=$((i + 1))
done
kill -TERM "$owner" 2>/dev/null || true
wait "$owner" 2>/dev/null || true
[ -f "$home/state/probe.out" ] || fail "the watcher never launched a heartbeat: $(cat "$home/watchdog.out")"
assert_equals "$user_bin/fm-user-bin-only
\"jq runs\"
rc=0" "$(cat "$home/state/probe.out")" 'a watcher started with a bare PATH could not run tools in the user bin directory'
pass 'a watcher started with a bare launchd PATH finds jq in the user bin directory'
