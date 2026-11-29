#!/usr/bin/env bash
cd "$1"; bash tests/fm-composer-lib.test.sh; echo "EXIT=$?"
