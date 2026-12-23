#!/usr/bin/env bash
set -Eeuo pipefail
shopt -s inherit_errexit
enable mktemp
trap 'printf "defect: %s exited %s (pipeline %s) at %s:%s in %s\n" "${BASH_COMMAND}" "$?" "${PIPESTATUS[*]}" "${BASH_SOURCE[0]}" "${LINENO}" "${FUNCNAME[*]-main}" >&2' ERR

# --- [VALUES] ---------------------------------------------------------------------------

declare -Ar PATCHES=([emscripten]=native [tsdown]=typescript)
readonly REVISION=2c6aa35a4140e067767e0e72970a553af1c9dc39

# --- [OPERATIONS] -----------------------------------------------------------------------

Build.emscripten() {
    make --jobs --directory "${work}" harfbuzz harfbuzz-subset
    Dist.exchange "${wasm}"
}

Build.tsdown() {
    cp -a --reflink=auto "${wasm}/." "${work}/dist"
    ln -s "${PWD}/node_modules" "${work}/node_modules"
    env -C "${work}" node_modules/.bin/tsdown
    Dist.exchange dist
}

Dist.exchange() { mkdir -p "$1" && mv --exchange --no-copy -T -- "${work}/dist" "$1"; }

# --- [ENTRY_POINTS] ---------------------------------------------------------------------

# --- [INPUTS]

step=${1:?${!PATCHES[*]}}
patch=${NX_WORKSPACE_ROOT:?}/.config/patches/git/harfbuzzjs-${PATCHES[${step}]:?${!PATCHES[*]}}.patch
cache=${CACHE_DIR:?}/harfbuzzjs
mirror=${cache}/checkout
wasm=${ARTIFACTS_DIR:?}/emscripten/${NX_TASK_TARGET_PROJECT:?}
mkdir -p "${cache}"

# --- [WORKSPACE]

work=${ mktemp -d "${cache}/work.XXXXXXXX";} mirror_stage=
trap 'rm -rf -- "${work}" ${mirror_stage:+"${mirror_stage}"}' EXIT

# --- [SOURCES]

{ [[ -e "${mirror}/harfbuzz/.git" ]] && git -C "${mirror}" rev-parse --quiet --verify "${REVISION}^{commit}" >/dev/null; } || {
    mirror_stage=${ mktemp -d "${mirror}.XXXXXXXX";}
    git --no-advice clone --quiet --depth 1 --revision "${REVISION}" \
        --recurse-submodules --shallow-submodules https://github.com/harfbuzz/harfbuzzjs.git "${mirror_stage}"
    mkdir -p "${mirror}"
    mv --exchange --no-copy -T -- "${mirror_stage}" "${mirror}"
}
cp -a --reflink=auto "${mirror}/." "${work}/"
git -C "${work}" apply "${patch}"

# --- [COMPILATION]

"Build.${step}"
