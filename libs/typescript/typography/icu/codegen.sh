#!/usr/bin/env bash
set -euo pipefail
shopt -s nullglob globstar

# --- [CONSTANTS] ------------------------------------------------------------------------

readonly CRATES_STATIC='https://static.crates.io/crates/icu_capi'
readonly CRATES_INDEX='https://index.crates.io/ic/u_/icu_capi'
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

join_by() {
    local IFS=$1
    shift
    printf '%s' "$*"
}

fetch_crate() {
    local -r work=$1 version=$2
    local -r archive="${work}/icu_capi.crate"

    curl -fsSL -o "${archive}" "${CRATES_STATIC}/icu_capi-${version}.crate"
    curl -fsSL "${CRATES_INDEX}" |
        jq -r --arg version "${version}" --arg crate "${archive}" 'select(.vers == $version) | "\(.cksum)  \($crate)"' |
        shasum -a 256 -c --status
    tar -xzf "${archive}" -C "${work}"
}

rewrite_bindings() {
    local -r root=$1 work=$2 crate_dir=$3
    local raw joined rules
    local -a symbols=()

    raw=${ rg -oNI '^bool (\w+)\(' -r '$1' "${crate_dir}/bindings/c";}
    mapfile -t symbols <<<"${raw}"
    joined=${ join_by '|' "${symbols[@]:?no boolean C bindings found}";}

    cat <<'EOF' >"${work}/sgconfig.yml"
languageGlobs:
  typescript: ['*.d.ts']
EOF
    rules=${
        cat "${root}/bindings.yml"
        cat <<EOF
---
id: booleans
language: JavaScript
rule:
  pattern: return result
  inside:
    stopBy: end
    kind: statement_block
    has:
      pattern: "const result = wasm.\$SYMBOL(\$\$\$)"
constraints:
  SYMBOL:
    regex: "^(${joined})\$"
fix: return result === 1;
EOF
    }
    ast-grep scan --config "${work}/sgconfig.yml" --update-all --inline-rules "${rules}" "${crate_dir}/src" "${crate_dir}/bindings/js"
}

generate_data() {
    local -r work=$1 staged=$2
    icu4x-datagen --format baked --markers all --locales full --segmenter-models cjdict --out "${work}/data"
    icu4x-datagen \
        --format blob \
        --markers "${DICTIONARY_MARKERS[@]}" \
        --locales full \
        --segmenter-models "${DICTIONARY_MODELS[@]}" \
        --out "${staged}/dictionaries.postcard"
    icu4x-datagen --format fs --syntax json --markers SegmenterBreakWordOverrideV1 --locales full --out "${work}/overrides"

    local -a overrides=()
    local file stem
    for file in "${work}/overrides/segmenter/break/word/override/v1/"*.json; do
        stem=${file##*/}
        overrides+=("${stem%.json}")
    done
    jq -nc '$ARGS.positional' --args "${overrides[@]}" >"${staged}/word-overrides.json"
}

build_wasm() {
    local -r work=$1 crate_dir=$2 staged=$3
    ICU4X_DATA_DIR="${work}/data" RUSTFLAGS="${CARGO_RUSTFLAGS}" cargo rustc \
        --manifest-path "${crate_dir}/Cargo.toml" \
        "${CARGO_FLAGS[@]}" \
        --target-dir "${work}/target" \
        -- --emit "link=${staged}/icu_capi.wasm"
}

emit_js_surface() {
    local -r crate_dir=$1 staged=$2
    cp -R "${crate_dir}/bindings/js" "${staged}/lib"

    cat <<'EOF' >"${staged}/diplomat.config.mjs"
export default { wasm_path: new URL('icu_capi.wasm', import.meta.url) };
EOF
    cat <<'EOF' >"${staged}/dictionaries.mjs"
import { DataProvider } from './lib/index.mjs';
const blob = new URL('dictionaries.postcard', import.meta.url);
export const dictionaries = DataProvider.fromByteSlice(globalThis.process?.getBuiltinModule('fs').readFileSync(blob) ?? new Uint8Array(await (await fetch(blob)).arrayBuffer()));
EOF
    cat <<'EOF' >"${staged}/dictionaries.d.mts"
import type { DataProvider } from './lib/DataProvider.mjs';
export declare const dictionaries: DataProvider;
EOF

    local -a decls=("${staged}/lib/"**/*.d.ts)
    if ((${#decls[@]})); then
        sd "from ['\"](\./[^'\"]+?)(?:\.d\.ts|\.mjs)?['\"]" "from '\$1.mjs'" "${decls[@]}"
        local decl
        for decl in "${decls[@]}"; do
            mv "${decl}" "${decl%.d.ts}.d.mts"
        done
    fi
}

main() {
    local -r work=$1 root=${PWD}
    local version
    version=${ icu4x-datagen --version;}
    version=${version##* }

    local -r crate_dir="${work}/icu_capi-${version}" staged="${work}/dist"
    mkdir "${staged}"

    fetch_crate "${work}" "${version}"
    rewrite_bindings "${root}" "${work}" "${crate_dir}"
    generate_data "${work}" "${staged}"
    build_wasm "${work}" "${crate_dir}" "${staged}"
    emit_js_surface "${crate_dir}" "${staged}"

    rm -rf "${root}/dist"
    mv "${staged}" "${root}/dist"
}

# --- [COMPOSITION] ----------------------------------------------------------------------

work=''
cleanup() { rm -rf "${work}"; }
trap cleanup EXIT
work=${ mktemp -d;}
main "${work}"
