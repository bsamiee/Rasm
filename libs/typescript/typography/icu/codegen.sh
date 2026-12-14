#!/usr/bin/env bash
set -Eeuo pipefail
shopt -s globstar inherit_errexit lastpipe nullglob
trap 'printf "defect: %s exited %s (pipeline %s) at %s:%s\n" "${BASH_COMMAND}" "$?" "${PIPESTATUS[*]}" "${BASH_SOURCE[0]}" "${LINENO}" >&2' ERR

# --- [CONSTANTS] ------------------------------------------------------------------------

readonly CRATE=icu_capi
declare -ar Build=(
    cargo rustc --locked --crate-type=cdylib --no-default-features
    --features=std,compiled_data,buffer_provider,properties,segmenter,locale,casemap,icu_segmenter/unstable
)

# --- [COMPOSITION] ----------------------------------------------------------------------

work=${ mktemp -d;} staging='' crate_stage=''
trap 'rm -rf -- "${work}" ${staging:+"${staging}"} ${crate_stage:+"${crate_stage}"}' EXIT
root=${PWD}
cache=${root}/.cache
binaryen=${ em-config BINARYEN_ROOT;}
mkdir -p "${cache}/crates" "${cache}/target"
staging=${ mktemp -d "${cache}/codegen.XXXXXXXX";}
output=${staging}/dist
mkdir "${output}"
cd "${work}"
icu4x-datagen --version | read -r _ version
cached_crate=${cache}/crates/${CRATE}-${version}.crate
[[ -f ${cached_crate} ]] || {
    crate_stage=${ mktemp "${cache}/crates/.${CRATE}-${version}.XXXXXXXX";}
    curl --parallel --fail-early -fsSL \
        -o "${crate_stage}" "https://static.crates.io/crates/${CRATE}/${CRATE}-${version}.crate" \
        -o index "https://index.crates.io/${CRATE:0:2}/${CRATE:2:2}/${CRATE}"
    jq -er --arg version "${version}" --arg path "${crate_stage}" 'select(.vers == $version) | .cksum | strings | select(test("^[[:xdigit:]]{64}$")) | "\(.)  \($path)"' index |
        sha256sum --check --quiet --strict
    mv -f -- "${crate_stage}" "${cached_crate}"
    crate_stage=
}
tar -xf "${cached_crate}" --strip-components 1
booleans=${ rg --no-config -oI '^bool (\w+)\(' -r '$1' bindings/c | paste -sd '|' -;}
ast-grep scan --update-all --inline-rules "${|REPLY=$(<"${root}/bindings.yml");}
---
id: booleans
language: JavaScript
rule:
    pattern: return result
    inside: { stopBy: end, kind: statement_block, has: { pattern: 'const result = wasm.\$SYMBOL(\$\$\$)' } }
constraints:
    SYMBOL: { regex: '^(${booleans})\$' }
fix: return result === 1;
---
id: declaration-modules
language: TypeScript
rule: { kind: string, pattern: \$SOURCE, regex: '^.\./' }
transform: { MODULE: { replace: { source: \$SOURCE, replace: '^.(.+?)(\.d\.ts|\.mjs)?.\$', by: \$1.mjs } } }
fix: \"'\$MODULE'\"" src bindings/js
export CARGO_TARGET_DIR=${cache}/target
"${Build[@]}" -- --emit "link=${work}/markers"
icu4x-datagen --format baked --markers-for-bin "${work}/markers" --locales full --segmenter-models cjdict --out data
icu4x-datagen \
    --format blob \
    --markers SegmenterBreakGraphemeClusterV1 SegmenterBreakLineV3 SegmenterBreakWordV1 SegmenterBreakWordOverrideV1 \
    SegmenterDictionaryAutoV2 SegmenterDictionaryExtendedV2 \
    --locales full \
    --segmenter-models burmesedict khmerdict laodict thaidict \
    --out "${output}/dictionaries.postcard"
icu4x-datagen --format fs --markers SegmenterBreakWordOverrideV1 --locales full --out overrides
jq -nc '$ARGS.positional | map(split("/")[-1] | rtrimstr(".json"))' --args overrides/*/**/*.json >"${output}/word-overrides.json"
ICU4X_DATA_DIR="${work}/data" RUSTFLAGS='-Zunstable-options -Cpanic=immediate-abort -Copt-level=s -Clink-args=-zstack-size=100000' "${Build[@]}" \
    --release \
    --config profile.release.codegen-units=1 \
    --config 'profile.release.lto="thin"' \
    --config 'profile.release.trim-paths="all"' \
    -Zbuild-std=std,panic_abort \
    --target=wasm32-unknown-unknown \
    -- --emit "link=${output}/${CRATE}.wasm"
"${binaryen}/bin/wasm-opt" -Oz --all-features --strip-debug "${output}/${CRATE}.wasm" -o "${output}/${CRATE}.wasm"
mv bindings/js "${output}/lib"
printf '%s\n' "export default { wasm_path: new URL('${CRATE}.wasm', import.meta.url) };" >"${output}/diplomat.config.mjs"
printf '%s\n' "import { DataProvider } from './lib/index.mjs';
const blob = new URL('dictionaries.postcard', import.meta.url);
export const dictionaries = DataProvider.fromByteSlice(globalThis.process?.getBuiltinModule('fs').readFileSync(blob) ?? new Uint8Array(await (await fetch(blob)).arrayBuffer()));" >"${output}/dictionaries.mjs"
printf '%s\n' "import type { DataProvider } from './lib/DataProvider.mjs';
export declare const dictionaries: DataProvider;" >"${output}/dictionaries.d.mts"
cd "${output}/lib"
fd -e d.ts -x mv -- {} {.}.mts
rg --no-config --files -g '*.mjs' -g '!index.mjs' . |
    jq -nrR \
        --arg exports "${ "${binaryen}/bin/wasm-dis" "../${CRATE}.wasm" | rg --no-config -o '^\s*\(export "(\w+)"' -r '$1';}" \
        --arg calls "${ rg --no-config -o -r '$1' 'wasm\.(icu4x_\w+)' -g '*.mjs' .;}" \
        --arg imports "${ rg --no-config -o -r '$1' "from [\"']\./([\w-]+)\.mjs[\"']" -g '!index.*' .;}" '
        def edges: split("\n") | map(capture("^\\./(?<from>[^.]+)[^:]*:(?<to>.+)$"));
        def grow($graph): [.[], (.[] | $graph[.][]?)] | unique;
        ($exports | split("\n") | INDEX(.)) as $exported
        | ($imports | edges | group_by(.from) | INDEX(.[0].from) | map_values(map(.to))) as $graph
        | [$calls | edges[] | select($exported[.to]) | .from]
        | unique
        | until(grow($graph) == .; grow($graph)) as $kept
        | [inputs | ltrimstr("./") | rtrimstr(".mjs")] - $kept
        | .[]' |
    mapfile -t dead
rm -f -- "${dead[@]/%/.mjs}" "${dead[@]/%/.d.mts}"
sd -A "^[^\n]*[\"']\./(?:${|local IFS='|' && REPLY=${dead[*]};})\.mjs[\"'][^\n]*\n" '' index.mjs index.d.mts
mkdir -p "${root}/dist"
mv --exchange --no-copy -T -- "${output}" "${root}/dist"
