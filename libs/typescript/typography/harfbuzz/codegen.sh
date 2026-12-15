#!/usr/bin/env bash
set -Eeuo pipefail
shopt -s inherit_errexit
enable mktemp
trap 'printf "defect: %s exited %s (pipeline %s) at %s:%s\n" "${BASH_COMMAND}" "$?" "${PIPESTATUS[*]}" "${BASH_SOURCE[0]}" "${LINENO}" >&2' ERR

# --- [CONSTANTS] ------------------------------------------------------------------------

readonly REVISION=2c6aa35a4140e067767e0e72970a553af1c9dc39

# --- [COMPOSITION] ----------------------------------------------------------------------

[[ -x node_modules/.bin/tsdown ]] || {
    printf '%s\n' 'Run the locked workspace dependency setup before codegen.' >&2
    exit 69
}
cache=${CACHE_DIR:?}/harfbuzzjs
mirror=${cache}/checkout
mkdir -p "${cache}" "${CACHE_DIR}/emscripten"
work=${ mktemp -d "${cache}/work.XXXXXXXX";} mirror_stage=
trap 'rm -rf -- "${work}" ${mirror_stage:+"${mirror_stage}"}' EXIT
[[ -d "${mirror}/.git" && -e "${mirror}/harfbuzz/.git" && ${ git -C "${mirror}" rev-parse HEAD 2>/dev/null || :;} == "${REVISION}" ]] || {
    mirror_stage=${ mktemp -d "${mirror}.XXXXXXXX";}
    git --no-advice clone --quiet --depth 1 --revision "${REVISION}" \
        --recurse-submodules --shallow-submodules https://github.com/harfbuzz/harfbuzzjs.git "${mirror_stage}"
    mkdir -p "${mirror}"
    mv --exchange --no-copy -T -- "${mirror_stage}" "${mirror}"
}
cp -a --reflink=auto "${mirror}/." "${work}/"
git -C "${work}" apply "${NX_WORKSPACE_ROOT:?}/.config/patches/git/harfbuzzjs.patch"
ln -s "${PWD}/node_modules" "${work}/node_modules"
EM_CACHE="${CACHE_DIR}/emscripten" make --jobs --directory "${work}" --old-file node_modules
mkdir -p dist
mv --exchange --no-copy -T -- "${work}/dist" dist
