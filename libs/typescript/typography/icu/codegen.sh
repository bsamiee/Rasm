#!/usr/bin/env bash
set -eo pipefail
shopt -s globstar inherit_errexit lastpipe nullglob
trap 'printf "defect: %s exited %s (pipeline %s) at %s:%s\n" "${BASH_COMMAND}" "$?" "${PIPESTATUS[*]}" "${BASH_SOURCE[0]}" "${LINENO}" >&2' ERR

# --- [CONSTANTS] ------------------------------------------------------------------------

readonly CRATE=icu_capi

# --- [COMPOSITION] ----------------------------------------------------------------------

work=${ mktemp -d;} staging=
trap 'rm -rf -- "${work}" ${staging:+"${staging}"}' EXIT
mkdir -p .cache
staging=${ mktemp -d "${PWD}/.cache/codegen.XXXXXXXX";}
output=${staging}/dist
mkdir "${output}"
cd "${work}"
icu4x-datagen --version | read -r _ version
curl --parallel --fail-early -fsSL \
    -o crate "https://static.crates.io/crates/${CRATE}/${CRATE}-${version}.crate" \
    -o index "https://index.crates.io/${CRATE:0:2}/${CRATE:2:2}/${CRATE}"
jq -er --arg version "${version}" 'select(.vers == $version) | .cksum | strings | select(test("^[[:xdigit:]]{64}$")) | "\(.)  crate"' index |
    sha256sum --check --quiet --strict
tar -xf crate --strip-components 1
booleans=${ rg --no-config -oI '^bool (\w+)\(' -r '$1' bindings/c | paste -sd '|' -;}
ast-grep scan --update-all --inline-rules "${|REPLY=$(<"${OLDPWD}/bindings.yml");}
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
icu4x-datagen --format baked --markers all --locales full --segmenter-models cjdict --out data
icu4x-datagen \
    --format blob \
    --markers SegmenterBreakGraphemeClusterV1 SegmenterBreakLineV3 SegmenterBreakWordV1 SegmenterBreakWordOverrideV1 \
    SegmenterDictionaryAutoV2 SegmenterDictionaryExtendedV2 \
    --locales full \
    --segmenter-models burmesedict khmerdict laodict thaidict \
    --out "${output}/dictionaries.postcard"
icu4x-datagen --format fs --markers SegmenterBreakWordOverrideV1 --locales full --out overrides
jq -nc '$ARGS.positional | map(split("/")[-1] | rtrimstr(".json"))' --args overrides/*/**/*.json >"${output}/word-overrides.json"
ICU4X_DATA_DIR="${work}/data" RUSTFLAGS='-Zunstable-options -Cpanic=immediate-abort -Copt-level=s -Clink-args=-zstack-size=100000' env -C "${OLDPWD}" cargo rustc \
    --manifest-path "${work}/Cargo.toml" --target-dir "${work}/target" \
    --locked --release --crate-type=cdylib \
    --config profile.release.codegen-units=1 \
    --config profile.release.lto=true \
    --config 'profile.release.trim-paths="all"' \
    --no-default-features \
    --features=std,compiled_data,buffer_provider,properties,segmenter,locale,casemap,icu_segmenter/unstable \
    -Zbuild-std=std,panic_abort \
    --target=wasm32-unknown-unknown \
    -- --emit "link=${output}/${CRATE}.wasm"
mv bindings/js "${output}/lib"
printf '%s\n' "export default { wasm_path: new URL('${CRATE}.wasm', import.meta.url) };" >"${output}/diplomat.config.mjs"
printf '%s\n' "import { DataProvider } from './lib/index.mjs';
const blob = new URL('dictionaries.postcard', import.meta.url);
export const dictionaries = DataProvider.fromByteSlice(globalThis.process?.getBuiltinModule('fs').readFileSync(blob) ?? new Uint8Array(await (await fetch(blob)).arrayBuffer()));" >"${output}/dictionaries.mjs"
printf '%s\n' "import type { DataProvider } from './lib/DataProvider.mjs';
export declare const dictionaries: DataProvider;" >"${output}/dictionaries.d.mts"
shopt -s failglob
decls=("${output}"/lib/**/*.d.ts)
eval "${ printf 'mv -- %q.d.{ts,mts}\n' "${decls[@]%.d.ts}";}"
mkdir -p "${OLDPWD}/dist"
mv --exchange --no-copy -T -- "${output}" "${OLDPWD}/dist"
