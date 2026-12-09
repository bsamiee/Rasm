#!/usr/bin/env bash
set -euo pipefail
shopt -s nullglob globstar

# --- [CONSTANTS] ------------------------------------------------------------------------

readonly REPO='https://github.com/harfbuzz/harfbuzzjs.git'
readonly REVISION='2c6aa35a4140e067767e0e72970a553af1c9dc39'
readonly OVERRIDES=(config-override.h config-override-subset.h)

# --- [OPERATIONS] -----------------------------------------------------------------------

build() {
    local -r root=$1 work=$2
    local -r repo="${work}/harfbuzzjs" staged="${work}/dist"
    mkdir "${staged}"

    git -c advice.detachedHead=false clone --quiet --depth 1 --revision "${REVISION}" --recurse-submodules --shallow-submodules "${REPO}" "${repo}"
    git -C "${repo}" apply "${root}/bindings.patch"

    local header
    for header in "${OVERRIDES[@]}"; do
        cat "${root}/${header}" >>"${repo}/${header}"
    done

    make --jobs --directory "${repo}" --old-file dist harfbuzz harfbuzz-subset \
        HARFBUZZ_TARGET="${staged}/harfbuzz.js" \
        HARFBUZZ_SUBSET_TARGET="${staged}/harfbuzz-subset.wasm"
    ln -s "${root}/node_modules" "${work}/node_modules"
    tsdown --config "${repo}/tsdown.config.ts" --out-dir "${staged}"

    rm -rf "${root}/dist"
    mv "${staged}" "${root}/dist"
}

# --- [COMPOSITION] ----------------------------------------------------------------------

work=''
cleanup() { rm -rf "${work}"; }
trap cleanup EXIT
work=${ mktemp -d;}
build "${PWD}" "${work}"
