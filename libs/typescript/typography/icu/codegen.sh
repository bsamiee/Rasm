#!/usr/bin/env bash
set -Eeuo pipefail
shopt -s globstar inherit_errexit lastpipe nullglob
enable ln mkdir mktemp rm
trap 'printf "defect: %s exited %s (pipeline %s) at %s:%s in %s\n" "${BASH_COMMAND}" "$?" "${PIPESTATUS[*]}" "${BASH_SOURCE[0]}" "${LINENO}" "${FUNCNAME[*]-main}" >&2' ERR

# --- [CONSTANTS] ------------------------------------------------------------------------

readonly CRATE=icu_capi
readonly CARGO_RUSTFLAGS='-Zunstable-options -Cpanic=immediate-abort -Copt-level=s -Clink-args=-zstack-size=100000 -Zwasm-c-abi=spec'
readonly CARGO_FLAGS=(
    --locked --release --crate-type=cdylib
    --config 'profile.release.panic="abort"'
    --config profile.release.codegen-units=1
    --config profile.release.lto=true
    --config 'profile.release.trim-paths="all"'
    --no-default-features
    '--features=std,compiled_data,buffer_provider,properties,segmenter,locale,casemap,icu_segmenter/unstable'
    '-Zbuild-std=std,panic_abort'
    --target=wasm32-unknown-unknown
)
readonly DICTIONARY_MARKERS=(
    SegmenterBreakGraphemeClusterV1
    SegmenterBreakLineV3
    SegmenterBreakWordV1
    SegmenterBreakWordOverrideV1
    SegmenterDictionaryAutoV2
    SegmenterDictionaryExtendedV2
)
readonly DICTIONARY_MODELS=(burmesedict khmerdict laodict thaidict)

# --- [OPERATIONS] -----------------------------------------------------------------------

fetch_crate() {
    curl --fail-early -fsSL --output-dir "${work}" --remote-name-all "https://static.crates.io/crates/${CRATE}/${CRATE}-${version}.crate" "https://index.crates.io/${CRATE:0:2}/${CRATE:2:2}/${CRATE}"
    jq -r --arg version "${version}" --arg crate "${crate_dir}.crate" 'select(.vers == $version) | "\(.cksum)  \($crate)"' "${work}/${CRATE}" |
        shasum -a 256 -c --status
    tar -xf "${crate_dir}.crate" -C "${work}"
}

rewrite_bindings() {
    local -a symbols
    rg -oNI '^bool (\w+)\(' -r '$1' "${crate_dir}/bindings/c" | mapfile -t symbols
    local -r rules="${|REPLY=$(<bindings.yml);}
---
id: booleans
language: JavaScript
rule:
  pattern: return result
  inside:
    stopBy: end
    kind: statement_block
    has:
      pattern: 'const result = wasm.\$SYMBOL(\$\$\$)'
constraints:
  SYMBOL:
    regex: '^(${| local IFS='|' && REPLY=${symbols[*]};})\$'
fix: return result === 1;"
    ast-grep scan --config /dev/null --update-all --inline-rules "${rules}" "${crate_dir}/src" "${crate_dir}/bindings/js"
}

generate_data() {
    icu4x-datagen --format baked --markers all --locales full --segmenter-models cjdict --out "${work}/data"
    icu4x-datagen \
        --format blob \
        --markers "${DICTIONARY_MARKERS[@]}" \
        --locales full \
        --segmenter-models "${DICTIONARY_MODELS[@]}" \
        --out "${staged}/dictionaries.postcard"
    icu4x-datagen --format fs --syntax json --markers SegmenterBreakWordOverrideV1 --locales full --out "${work}/overrides"
    jq -nc '$ARGS.positional | map(split("/")[-1] | rtrimstr(".json"))' --args "${work}/overrides/"*/**/*.json >"${staged}/word-overrides.json"
}

build_wasm() {
    ICU4X_DATA_DIR="${work}/data" RUSTFLAGS="${CARGO_RUSTFLAGS}" cargo rustc \
        --manifest-path "${crate_dir}/Cargo.toml" \
        "${CARGO_FLAGS[@]}" \
        --target-dir "${work}/target" \
        -- --emit "link=${staged}/${CRATE}.wasm"
}

emit_js_surface() {
    mv "${crate_dir}/bindings/js" "${staged}/lib"
    printf '%s\n' "export default { wasm_path: new URL('${CRATE}.wasm', import.meta.url) };" >"${staged}/diplomat.config.mjs"
    printf '%s\n' "import { DataProvider } from './lib/index.mjs';
const blob = new URL('dictionaries.postcard', import.meta.url);
export const dictionaries = DataProvider.fromByteSlice(globalThis.process?.getBuiltinModule('fs').readFileSync(blob) ?? new Uint8Array(await (await fetch(blob)).arrayBuffer()));" >"${staged}/dictionaries.mjs"
    printf '%s\n' "import type { DataProvider } from './lib/DataProvider.mjs';
export declare const dictionaries: DataProvider;" >"${staged}/dictionaries.d.mts"
    local -ar decls=("${staged}/lib/"**/*.d.ts)
    sd "from ['\"](\./[^'\"]+?)(?:\.d\.ts|\.mjs)?['\"]" "from '\$1.mjs'" "${decls[@]:?no declarations in the crate JavaScript bindings}"
    eval "${ printf 'ln -- %q.d.{,m}ts\n' "${decls[@]%.d.ts}";}"
    rm -- "${decls[@]}"
}

main() {
    local version
    icu4x-datagen --version | read -r _ version
    local -r crate_dir="${work}/${CRATE}-${version}" staged="${work}/dist"
    mkdir "${staged}"
    fetch_crate
    rewrite_bindings
    generate_data
    build_wasm
    emit_js_surface
    rm -rf -- dist
    mv "${staged}" dist
}

# --- [COMPOSITION] ----------------------------------------------------------------------

work=${ mktemp -d;}
trap 'rm -rf -- "${work}"' EXIT
main
