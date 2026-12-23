#!/usr/bin/env bash
set -euo pipefail

# --- [ENTRY_POINTS] ---------------------------------------------------------------------

cp -R -- "$2/." "$1"
chmod -R u+w "$1"
cd "$1"
git apply "${NX_WORKSPACE_ROOT:?}/.config/patches/git/harfbuzzjs-typescript.patch"
ln -s "${OLDPWD}/node_modules" node_modules
node_modules/.bin/tsdown
