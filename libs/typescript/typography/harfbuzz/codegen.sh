#!/usr/bin/env bash
set -euo pipefail

# --- [ENTRY_POINTS] ---------------------------------------------------------------------

cp -R -- "$2/." "$1"
chmod -R u+w "$1"
cd "$1"
ln -s "${OLDPWD}/node_modules" node_modules
node_modules/.bin/tsdown --unbundle src/index.ts src/helpers.ts
mv dist engine
