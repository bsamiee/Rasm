#!/usr/bin/env bash
set -euo pipefail

# --- [VALUES] ---------------------------------------------------------------------------

readonly CRATE=$2/crates/page_wasm
readonly MODULE=$1/conformance/page-validation

# --- [ENTRY_POINTS] ---------------------------------------------------------------------

mkdir -p "${MODULE%/*}"
cp -R -- "${CRATE}/dist" "${MODULE}"
chmod -R u+w "${MODULE}"
node_modules/.bin/tsc --project "${CRATE}" --declarationMap false --outDir "${MODULE}"
entry=$(<"${MODULE}/index.js")
printf '%s\n' "${entry//..\/dist\//./}" >"${MODULE}/index.js"
