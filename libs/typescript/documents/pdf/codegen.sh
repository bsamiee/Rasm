#!/usr/bin/env bash
set -Eeuo pipefail
shopt -s inherit_errexit lastpipe
enable mktemp
trap 'printf "defect: %s exited %s (pipeline %s) at %s:%s\n" "${BASH_COMMAND}" "$?" "${PIPESTATUS[*]}" "${BASH_SOURCE[0]}" "${LINENO}" >&2' ERR

# --- [VALUES] ---------------------------------------------------------------------------

readonly CRATE=crates/page_wasm
readonly MODULE=conformance/page-validation
readonly TAG=v0.14.1

# --- [ENTRY_POINTS] ---------------------------------------------------------------------

# --- [WORKSPACE]

work=${ mktemp -d;} staging='' mirror_stage=''
trap 'rm -rf -- "${work}" ${staging:+"${staging}"} ${mirror_stage:+"${mirror_stage}"}' EXIT
root=${PWD}
cache=${CACHE_DIR:?}/page-validation
mirror=${cache}/checkout
mkdir -p "${cache}"
staging=${ mktemp -d "${cache}/dist.XXXXXXXX";}

# --- [SOURCES]

{ [[ -e ${mirror}/.git ]] && git -C "${mirror}" rev-parse --quiet --verify "refs/tags/${TAG}^{commit}" >/dev/null; } || {
    mirror_stage=${ mktemp -d "${mirror}.XXXXXXXX";}
    git --no-advice clone --quiet --depth 1 --branch "${TAG}" https://github.com/josephbarbierdarnal/page.git "${mirror_stage}"
    mkdir -p "${mirror}"
    mv --exchange --no-copy -T -- "${mirror_stage}" "${mirror}"
}
git -C "${mirror}" archive "${TAG}" | tar -x -C "${work}"
cd "${work}"
git apply "${NX_WORKSPACE_ROOT:?}/.config/patches/git/page-validation.patch"
yq -p toml -oy '.package[] | select(.name == "wasm-bindgen") | .version' Cargo.lock | read -r bindgen
jq -er '.scripts["build:wasm"] | [capture("--target (?<v>\\S+)").v, capture("--out-dir (?<v>\\S+)").v, capture("--out-name (?<v>\\S+)").v] | @tsv' "${CRATE}/package.json" |
    IFS=$'\t' read -r target out name

# --- [COMPILATION]

export PATH="${cache}/wasm-bindgen/bin:${PATH}"
cargo install --locked --root "${cache}/wasm-bindgen" "wasm-bindgen-cli@${bindgen}"
cargo build \
    --locked \
    --release \
    --manifest-path "${CRATE}/Cargo.toml" \
    --target wasm32-unknown-unknown \
    --target-dir "${cache}/target" \
    --message-format json-render-diagnostics \
    -Zbuild-std=std,panic_abort |
    jq -r 'select(.reason == "compiler-artifact" and (.target.kind | index("cdylib"))) | .filenames[] | select(endswith(".wasm"))' |
    read -r module

# --- [BINDINGS]

wasm-bindgen --target "${target}" --out-dir "${CRATE}/${out}" --out-name "${name}" "${module}"
"${root}/node_modules/.bin/tsc" --project "${CRATE}/tsconfig.json" --declarationMap false
sd -F -- "../${out}/" ./ "${CRATE}/${out}"/*.js

# --- [INSTALLATION]

mv -T -- "${CRATE}/${out}" "${staging}/${out}"
mkdir -p "${root}/${MODULE}"
mv --exchange --no-copy -T -- "${staging}/${out}" "${root}/${MODULE}"
