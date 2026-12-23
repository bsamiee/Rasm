#!/usr/bin/env bash
set -euo pipefail

# --- [ENTRY_POINTS] ---------------------------------------------------------------------

rsync --recursive --chmod=u+w "$2/" "$1"
ln -s "${PWD}/node_modules" "$1"
cd "$1"
node_modules/.bin/tsdown --unbundle --out-dir engine src/index.ts src/helpers.ts
