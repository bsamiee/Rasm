#!/usr/bin/env bash
set -euo pipefail

# --- [ENTRY_POINTS] ---------------------------------------------------------------------

rsync --recursive --chmod=u+w --mkpath "$2/crates/page_wasm/dist/" "$1/conformance/page-validation"
node_modules/.bin/tsc --project "$2/crates/page_wasm" --outDir "$1/conformance/page-validation"
