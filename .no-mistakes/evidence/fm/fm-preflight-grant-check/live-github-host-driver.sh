#!/usr/bin/env bash
set -euo pipefail
ROOT=$PWD
LAB="$ROOT/.test-phase/live"
export FM_HOME="$LAB/home" FM_STATE_OVERRIDE="$LAB/home/state" FM_DATA_OVERRIDE="$LAB/home/data" FM_CONFIG_OVERRIDE="$LAB/home/config" FM_PROJECTS_OVERRIDE="$LAB/home/projects"
export HOME="$LAB/user" GH_CONFIG_DIR="$LAB/user/gh" LIVE_REAL_GH
LIVE_REAL_GH=$(command -v gh)
export LIVE_GH_ARGS="$LAB/real-gh.args" LIVE_GH_DEBUG="$LAB/real-gh.debug"
mkdir -p "$LAB/traced-tools"
cat > "$LAB/traced-tools/gh" <<'TRACE'
#!/usr/bin/env bash
# Instrumentation only: preserve the real gh implementation, output and exit.
printf '%q ' "$@" > "$LIVE_GH_ARGS"
printf '\n' >> "$LIVE_GH_ARGS"
exec "$LIVE_REAL_GH" "$@" 2> "$LIVE_GH_DEBUG"
TRACE
chmod +x "$LAB/traced-tools/gh"
export PATH="$LAB/traced-tools:$PATH"
export GH_HOST=git.example.invalid GH_DEBUG=api GH_TOKEN=intentionally-invalid-disposable-test-token
unset GITHUB_TOKEN TASKS_AXI_BACKEND
. "$ROOT/bin/fm-lane-preflight-lib.sh"
PROJ="$LAB/project"
printf 'project tool available true\n' > "$FM_CONFIG_OVERRIDE/lane-preflight"
tasks-axi add lane-host 'Host-pinned repository access' --kind ship --file "$FM_DATA_OVERRIDE/backlog.md" >/dev/null
rc=0
fm_lane_preflight lane-host "$PROJ" ship tmux '' "$FM_HOME" "$FM_CONFIG_OVERRIDE" "$FM_STATE_OVERRIDE" "$FM_DATA_OVERRIDE" no-mistakes 'bin/fm-spawn.sh lane-host project --mode no-mistakes --yolo off' || rc=$?
printf 'ambient_GH_HOST=%s\nreal_gh=' "$GH_HOST"; cat "$LIVE_GH_ARGS"
# Print only host, URL and response status; omit every header.
python3 - "$LIVE_GH_DEBUG" <<'PY'
import sys
for line in open(sys.argv[1]):
 if any(s in line for s in ('Request to ', '> GET ', '> Host:', '< HTTP/', '401 Unauthorized')):
  print(line.rstrip())
PY
printf 'host_pinned_refusal_exit=%s\n' "$rc"; test "$rc" = 4
python3 - "$LIVE_GH_ARGS" "$LIVE_GH_DEBUG" <<'PY'
import pathlib,sys
args=pathlib.Path(sys.argv[1]).read_text()
debug=pathlib.Path(sys.argv[2]).read_text()
assert '--hostname github.com' in args
assert 'https://api.github.com/repos/' in debug
print('real_gh_target=github.com; ambient enterprise host did not redirect the access read')
PY
