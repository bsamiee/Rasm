#!/usr/bin/env bash
set -Eeuo pipefail
shopt -s inherit_errexit lastpipe
trap 'printf "defect: %s exited %s (pipeline %s) at %s:%s\n" "${BASH_COMMAND}" "$?" "${PIPESTATUS[*]}" "${BASH_SOURCE[0]}" "${LINENO}" >&2' ERR

# --- [CONSTANTS] ------------------------------------------------------------------------

readonly REPO=https://github.com/harfbuzz/harfbuzzjs.git
readonly REVISION=2c6aa35a4140e067767e0e72970a553af1c9dc39
declare -ar WASM_OUTPUTS=(harfbuzz.js harfbuzz.wasm harfbuzz-subset.wasm)

# --- [COMPOSITION] ----------------------------------------------------------------------

[[ -x node_modules/.bin/tsdown ]] || {
    printf '%s\n' 'Run the locked workspace dependency setup before codegen.' >&2
    exit 69
}
cache=${PWD}/.cache
mirror=${cache}/harfbuzzjs
mkdir -p "${cache}/emscripten" "${cache}/wasm"
work=${ mktemp -d "${cache}/codegen.XXXXXXXX";}
mirror_stage=
wasm_stage=
trap 'rm -rf -- "${work}" ${mirror_stage:+"${mirror_stage}"} ${wasm_stage:+"${wasm_stage}"}' EXIT
[[ -d "${mirror}/.git" && -e "${mirror}/harfbuzz/.git" && ${ git -C "${mirror}" rev-parse HEAD 2>/dev/null || :;} == "${REVISION}" ]] || {
    mirror_stage=${ mktemp -d "${cache}/harfbuzzjs.XXXXXXXX";}
    git --no-advice clone --quiet --depth 1 --revision "${REVISION}" \
        --recurse-submodules --shallow-submodules "${REPO}" "${mirror_stage}"
    mkdir -p "${mirror}"
    mv --exchange --no-copy -T -- "${mirror_stage}" "${mirror}"
}
cp -a --reflink=auto "${mirror}/." "${work}/"
git -C "${work}" apply "${PWD}/bindings.patch"
work="${work}" awk '{ print >>(ENVIRON["work"] "/" FILENAME) }' config-override*.h
ln -s "${PWD}/node_modules" "${work}/node_modules"
{
    printf '%s\n' "${REVISION}"
    em++ --version
    cat "${work}/Makefile" "${work}/harfbuzz.symbols" "${work}/harfbuzz-subset.symbols" "${work}/em.runtime" \
        "${work}/config-override.h" "${work}/config-override-subset.h"
    git -C "${work}/harfbuzz" diff
} | sha256sum | read -r wasm_key _
wasm_cache=${cache}/wasm/${wasm_key}
mkdir -p "${work}/dist"
[[ -f "${wasm_cache}/${WASM_OUTPUTS[0]}" && -f "${wasm_cache}/${WASM_OUTPUTS[1]}" && -f "${wasm_cache}/${WASM_OUTPUTS[2]}" ]] || {
    cxx=${|type -P sccache >/dev/null && REPLY='sccache em++' || REPLY='em++';}
    EM_CACHE="${cache}/emscripten" make --jobs=2 --directory "${work}" --old-file node_modules CXX="${cxx}" harfbuzz harfbuzz-subset
    wasm_stage=${ mktemp -d "${cache}/wasm/.stage.XXXXXXXX";}
    cp -a --reflink=auto "${WASM_OUTPUTS[@]/#/"${work}/dist/"}" "${wasm_stage}/"
    mv -T -- "${wasm_stage}" "${wasm_cache}" 2>/dev/null || [[ -d ${wasm_cache} ]]
}
cp -a --reflink=auto "${WASM_OUTPUTS[@]/#/"${wasm_cache}/"}" "${work}/dist/"
env -C "${work}" "${PWD}/node_modules/.bin/tsdown"
mkdir -p dist
mv --exchange --no-copy -T -- "${work}/dist" dist
