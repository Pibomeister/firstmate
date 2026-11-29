#!/usr/bin/env bash
cd "$1"; bash tests/fm-backend-herdr.test.sh; echo "EXIT=$?"
