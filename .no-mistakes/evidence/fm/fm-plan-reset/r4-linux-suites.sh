#!/usr/bin/env bash
# Queue Linux host: put tasks-axi (CI installs it too) in the disposable snapshot, then run the changed suites.
uname -sm
npm install --silent --prefix "$PWD/zz-tools" tasks-axi >/dev/null 2>&1; echo "npm install exit=$?"
export PATH="$PWD/zz-tools/node_modules/.bin:$PATH"; tasks-axi --version
for t in fm-reset-audit fm-ledger; do
  s=$SECONDS; timeout 420 bash "tests/$t.test.sh" 2>&1; echo "== $t exit=$? secs=$((SECONDS-s))"
done
