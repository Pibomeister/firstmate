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

# Both renderers are plain text, so each is checked on every platform. The
# expected PATH is spelled out in full: whatever the installer's own PATH holds,
# a unit must carry exactly the user bin and the standard directories.
STANDARD_PATH=/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin
assert_unit_paths() {  # <label> <installer HOME> <installer PATH> <expected launchd PATH> <expected systemd PATH>
  local label=$1 render_home=$2 render_path=$3 want_launchd=$4 want_systemd=$5
  HOME="$render_home" PATH="$render_path" FM_HOME="$home" /bin/bash "$SCRIPT" render-launchd > "$home/path.plist" \
    || fail "launchd render failed: $label"
  grep -qF "<key>PATH</key><string>$want_launchd</string></dict>" "$home/path.plist" \
    || fail "launchd unit carries the wrong PATH: $label: $(cat "$home/path.plist")"
  if [ -x /usr/bin/plutil ]; then
    /usr/bin/plutil -lint "$home/path.plist" >/dev/null || fail "invalid launchd plist: $label"
  fi
  HOME="$render_home" PATH="$render_path" FM_HOME="$home" /bin/bash "$SCRIPT" render-systemd > "$home/path.service" \
    || fail "systemd render failed: $label"
  # The assignment and the line after it, so a split line cannot pass.
  assert_equals "Environment=\"PATH=$want_systemd\"
ExecStart=/bin/bash \"$SCRIPT\" run" "$(grep -A1 'PATH=' "$home/path.service")" "systemd unit carries the wrong PATH: $label"
}
want_launchd="$TMP_ROOT/user &amp; home/.local/bin:$STANDARD_PATH"
want_systemd="$user_bin:$STANDARD_PATH"
temporary_dir="$TMP_ROOT/temporary-tools"
mkdir -p "$temporary_dir"
while IFS='|' read -r label entry_path; do
  assert_unit_paths "$label" "$user_home" "$entry_path" "$want_launchd" "$want_systemd"
done <<EOF
bare PATH|$BARE_PATH
leading empty entry|:$BARE_PATH
inner empty entry|/usr/bin::/bin
trailing empty entry|$BARE_PATH:
relative entries|./tools:.:tools:$BARE_PATH
temporary entry|$temporary_dir:$BARE_PATH
EOF
assert_unit_paths 'newline-containing entry' "$user_home" "$BARE_PATH:/opt/x
ExecStart=/bin/false" "$want_launchd" "$want_systemd"
assert_unit_paths 'relative HOME' relative-home "$BARE_PATH" "$STANDARD_PATH" "$STANDARD_PATH"
assert_unit_paths 'newline-containing HOME' "$user_home
x" "$BARE_PATH" "$STANDARD_PATH" "$STANDARD_PATH"
pass 'rendered units carry only the user bin and standard directories, whatever the installer PATH holds'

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
