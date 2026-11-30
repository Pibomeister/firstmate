#!/usr/bin/env bash
# Remote prelude: the offload snapshot is a depth-1 clone; give HEAD readable history
# (fetch the published ancestor 7d1eabf4 and graft HEAD onto it; trees unchanged), then run the suite.
set -u
gd=$(git rev-parse --absolute-git-dir) || exit 90
git fetch -q --depth=2147483647 https://github.com/Pibomeister/firstmate.git fm/unpr-plan-failover:refs/nm/base 2>&1 | tail -2
h=$(git rev-parse HEAD)
if [ -f "$gd/shallow" ]; then grep -v "^$h$" "$gd/shallow" > "$gd/shallow.nm" || true; if [ -s "$gd/shallow.nm" ]; then mv "$gd/shallow.nm" "$gd/shallow"; else rm -f "$gd/shallow" "$gd/shallow.nm"; fi; fi
git replace --graft "$h" refs/nm/base || exit 91
# Keep the shallow marks only if HEAD history is not fully readable without them.
cp "$gd/shallow" "$gd/shallow.keep" 2>/dev/null; rm -f "$gd/shallow"; git rev-list HEAD >/dev/null 2>&1 || mv "$gd/shallow.keep" "$gd/shallow"
echo "# history prelude: HEAD=$h shallow=$(git rev-parse --is-shallow-repository) roots=$(git rev-list --max-parents=0 HEAD | head -3 | tr '\n' ' ') tree=$(git rev-parse HEAD^{tree})"
exec bash tests/fm-control-relaunch.test.sh
