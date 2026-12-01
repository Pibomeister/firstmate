#!/usr/bin/env bash
# Queue Linux host, disposable snapshot: launch and bootstrap files as committed, plus
# a throwaway copy of the reconcile file with only the two stat calls swapped.
uname -sm
npm install --silent --prefix "$PWD/zz-tools" tasks-axi >/dev/null 2>&1; echo "npm install exit=$?"
export PATH="$PWD/zz-tools/node_modules/.bin:$PATH"
sed -E "s/stat -f '%Lp' (\"[^\"]*\") 2>\/dev\/null \|\| stat -c '%a' (\"[^\"]*\")/stat -c '%a' \1 2>\/dev\/null || stat -f '%Lp' \2/" tests/fm-handoff-reconcile.test.sh > tests/zz-tmp-reconcile-swapped.test.sh
diff tests/fm-handoff-reconcile.test.sh tests/zz-tmp-reconcile-swapped.test.sh
run() { local s=$SECONDS; timeout "$2" bash "tests/$1.test.sh" 2>&1; echo "== $1 exit=$? secs=$((SECONDS-s))"; }
run zz-tmp-reconcile-swapped 200
run fm-handoff-launch 700
run fm-bootstrap 250
