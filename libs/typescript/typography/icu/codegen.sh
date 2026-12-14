#!/usr/bin/env bash
set -Eeuo pipefail
shopt -s globstar inherit_errexit lastpipe nullglob
trap 'printf "defect: %s exited %s (pipeline %s) at %s:%s\n" "${BASH_COMMAND}" "$?" "${PIPESTATUS[*]}" "${BASH_SOURCE[0]}" "${LINENO}" >&2' ERR

# --- [CONSTANTS] ------------------------------------------------------------------------

readonly CRATE=icu_capi
declare -ar BAKED_MARKERS=(
    CaseMapUnfoldV1
    CaseMapV1
    LocaleAliasesV1
    LocaleExemplarCharactersAuxiliaryV1
    LocaleExemplarCharactersIndexV1
    LocaleExemplarCharactersMainV1
    LocaleExemplarCharactersNumbersV1
    LocaleExemplarCharactersPunctuationV1
    LocaleLikelySubtagsExtendedV1
    LocaleLikelySubtagsLanguageV1
    LocaleLikelySubtagsScriptRegionV1
    LocaleParentsV1
    LocaleScriptDirectionV1
    PropertyBinaryAlnumV1
    PropertyBinaryAlphabeticV1
    PropertyBinaryAsciiHexDigitV1
    PropertyBinaryBasicEmojiV1
    PropertyBinaryBidiControlV1
    PropertyBinaryBidiMirroredV1
    PropertyBinaryBlankV1
    PropertyBinaryCasedV1
    PropertyBinaryCaseIgnorableV1
    PropertyBinaryCaseSensitiveV1
    PropertyBinaryChangesWhenCasefoldedV1
    PropertyBinaryChangesWhenCasemappedV1
    PropertyBinaryChangesWhenLowercasedV1
    PropertyBinaryChangesWhenNfkcCasefoldedV1
    PropertyBinaryChangesWhenTitlecasedV1
    PropertyBinaryChangesWhenUppercasedV1
    PropertyBinaryDashV1
    PropertyBinaryDefaultIgnorableCodePointV1
    PropertyBinaryDeprecatedV1
    PropertyBinaryDiacriticV1
    PropertyBinaryEmojiComponentV1
    PropertyBinaryEmojiModifierBaseV1
    PropertyBinaryEmojiModifierV1
    PropertyBinaryEmojiPresentationV1
    PropertyBinaryEmojiV1
    PropertyBinaryExtendedPictographicV1
    PropertyBinaryExtenderV1
    PropertyBinaryFullCompositionExclusionV1
    PropertyBinaryGraphV1
    PropertyBinaryGraphemeBaseV1
    PropertyBinaryGraphemeExtendV1
    PropertyBinaryGraphemeLinkV1
    PropertyBinaryHexDigitV1
    PropertyBinaryHyphenV1
    PropertyBinaryIdCompatMathContinueV1
    PropertyBinaryIdCompatMathStartV1
    PropertyBinaryIdContinueV1
    PropertyBinaryIdeographicV1
    PropertyBinaryIdsBinaryOperatorV1
    PropertyBinaryIdStartV1
    PropertyBinaryIdsTrinaryOperatorV1
    PropertyBinaryIdsUnaryOperatorV1
    PropertyBinaryJoinControlV1
    PropertyBinaryLogicalOrderExceptionV1
    PropertyBinaryLowercaseV1
    PropertyBinaryMathV1
    PropertyBinaryModifierCombiningMarkV1
    PropertyBinaryNfcInertV1
    PropertyBinaryNfdInertV1
    PropertyBinaryNfkcInertV1
    PropertyBinaryNfkdInertV1
    PropertyBinaryNoncharacterCodePointV1
    PropertyBinaryPatternSyntaxV1
    PropertyBinaryPatternWhiteSpaceV1
    PropertyBinaryPrependedConcatenationMarkV1
    PropertyBinaryPrintV1
    PropertyBinaryQuotationMarkV1
    PropertyBinaryRadicalV1
    PropertyBinaryRegionalIndicatorV1
    PropertyBinarySegmentStarterV1
    PropertyBinarySentenceTerminalV1
    PropertyBinarySoftDottedV1
    PropertyBinaryTerminalPunctuationV1
    PropertyBinaryUnifiedIdeographV1
    PropertyBinaryUppercaseV1
    PropertyBinaryVariationSelectorV1
    PropertyBinaryWhiteSpaceV1
    PropertyBinaryXdigitV1
    PropertyBinaryXidContinueV1
    PropertyBinaryXidStartV1
    PropertyEnumBidiClassV1
    PropertyEnumBidiMirroringGlyphV1
    PropertyEnumBlockV1
    PropertyEnumCanonicalCombiningClassV1
    PropertyEnumEastAsianWidthV1
    PropertyEnumGeneralCategoryV1
    PropertyEnumGraphemeClusterBreakV1
    PropertyEnumHangulSyllableTypeV1
    PropertyEnumIndicConjunctBreakV1
    PropertyEnumIndicSyllabicCategoryV1
    PropertyEnumJoiningGroupV1
    PropertyEnumJoiningTypeV1
    PropertyEnumLineBreakV1
    PropertyEnumNumericTypeV1
    PropertyEnumScriptV1
    PropertyEnumSentenceBreakV1
    PropertyEnumVerticalOrientationV1
    PropertyEnumWordBreakV1
    PropertyNameLongBidiClassV1
    PropertyNameLongBlockV1
    PropertyNameLongCanonicalCombiningClassV1
    PropertyNameLongEastAsianWidthV1
    PropertyNameLongGeneralCategoryV1
    PropertyNameLongGraphemeClusterBreakV1
    PropertyNameLongHangulSyllableTypeV1
    PropertyNameLongIndicConjunctBreakV1
    PropertyNameLongIndicSyllabicCategoryV1
    PropertyNameLongJoiningGroupV1
    PropertyNameLongJoiningTypeV1
    PropertyNameLongLineBreakV1
    PropertyNameLongNumericTypeV1
    PropertyNameLongScriptV1
    PropertyNameLongSentenceBreakV1
    PropertyNameLongVerticalOrientationV1
    PropertyNameLongWordBreakV1
    PropertyNameParseBidiClassV1
    PropertyNameParseBlockV1
    PropertyNameParseCanonicalCombiningClassV1
    PropertyNameParseEastAsianWidthV1
    PropertyNameParseGeneralCategoryMaskV1
    PropertyNameParseGeneralCategoryV1
    PropertyNameParseGraphemeClusterBreakV1
    PropertyNameParseHangulSyllableTypeV1
    PropertyNameParseIndicConjunctBreakV1
    PropertyNameParseIndicSyllabicCategoryV1
    PropertyNameParseJoiningGroupV1
    PropertyNameParseJoiningTypeV1
    PropertyNameParseLineBreakV1
    PropertyNameParseNumericTypeV1
    PropertyNameParseScriptV1
    PropertyNameParseSentenceBreakV1
    PropertyNameParseVerticalOrientationV1
    PropertyNameParseWordBreakV1
    PropertyNameShortBidiClassV1
    PropertyNameShortBlockV1
    PropertyNameShortCanonicalCombiningClassV1
    PropertyNameShortEastAsianWidthV1
    PropertyNameShortGeneralCategoryV1
    PropertyNameShortGraphemeClusterBreakV1
    PropertyNameShortHangulSyllableTypeV1
    PropertyNameShortIndicConjunctBreakV1
    PropertyNameShortIndicSyllabicCategoryV1
    PropertyNameShortJoiningGroupV1
    PropertyNameShortJoiningTypeV1
    PropertyNameShortLineBreakV1
    PropertyNameShortNumericTypeV1
    PropertyNameShortScriptV1
    PropertyNameShortSentenceBreakV1
    PropertyNameShortVerticalOrientationV1
    PropertyNameShortWordBreakV1
    PropertyScriptWithExtensionsV1
    SegmenterBreakGraphemeClusterV1
    SegmenterBreakGraphemeClusterV2
    SegmenterBreakLineOverrideV2
    SegmenterBreakLineV1
    SegmenterBreakLineV2
    SegmenterBreakLineV3
    SegmenterBreakSentenceOverrideV1
    SegmenterBreakSentenceOverrideV2
    SegmenterBreakSentenceV1
    SegmenterBreakSentenceV2
    SegmenterBreakWordOverrideV1
    SegmenterBreakWordV1
    SegmenterBreakWordV2
    SegmenterDictionaryAutoV2
    SegmenterDictionaryExtendedV2
    SegmenterLstmAutoV1
    SegmenterUnihanRadicalV1
)

# --- [COMPOSITION] ----------------------------------------------------------------------

work=${ mktemp -d;} staging='' crate_stage=''
trap 'rm -rf -- "${work}" ${staging:+"${staging}"} ${crate_stage:+"${crate_stage}"}' EXIT
cache=${PWD}/.cache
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
icu4x-datagen --format baked --markers "${BAKED_MARKERS[@]}" --locales full --segmenter-models cjdict --out data
icu4x-datagen \
    --format blob \
    --markers SegmenterBreakGraphemeClusterV1 SegmenterBreakLineV3 SegmenterBreakWordV1 SegmenterBreakWordOverrideV1 \
    SegmenterDictionaryAutoV2 SegmenterDictionaryExtendedV2 \
    --locales full \
    --segmenter-models burmesedict khmerdict laodict thaidict \
    --out "${output}/dictionaries.postcard"
rg -q 'IdentifierNotFound' data/segmenter_break_word_override_v1.rs.data && status=0 || status=$?
case ${status} in
    0) printf '[]\n' >"${output}/word-overrides.json" ;;
    1)
        icu4x-datagen --format fs --markers SegmenterBreakWordOverrideV1 --locales full --out overrides
        jq -nc '$ARGS.positional | map(split("/")[-1] | rtrimstr(".json"))' --args overrides/*/**/*.json >"${output}/word-overrides.json"
        ;;
    *) exit "${status}" ;;
esac
CARGO_TARGET_DIR="${cache}/target" ICU4X_DATA_DIR="${work}/data" RUSTFLAGS='-Zunstable-options -Cpanic=immediate-abort -Copt-level=s -Clink-args=-zstack-size=100000' cargo rustc \
    --locked --release --crate-type=cdylib \
    --config profile.release.codegen-units=1 \
    --config 'profile.release.lto="thin"' \
    --config 'profile.release.trim-paths="all"' \
    --no-default-features \
    --features=std,compiled_data,buffer_provider,properties,segmenter,locale,casemap,icu_segmenter/unstable \
    -Zbuild-std=std,panic_abort \
    --target=wasm32-unknown-unknown \
    -- --emit "link=${output}/${CRATE}.wasm"
wasm_opt=${ type -P wasm-opt || { type -P em-config >/dev/null && printf '%s/bin/wasm-opt' "${ em-config BINARYEN_ROOT;}"; } || :;}
[[ ! -x ${wasm_opt} ]] || {
    "${wasm_opt}" -Oz --all-features --strip-debug "${output}/${CRATE}.wasm" -o "${output}/${CRATE}.wasm.opt"
    mv -f -- "${output}/${CRATE}.wasm.opt" "${output}/${CRATE}.wasm"
}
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
node --input-type=module -e '
import { existsSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
const [wasmPath, libDir] = process.argv.slice(1);
const exported = new Set(WebAssembly.Module.exports(new WebAssembly.Module(readFileSync(wasmPath))).map(({ name }) => name));
const modules = readdirSync(libDir).filter((file) => file.endsWith(".mjs") && file !== "index.mjs");
const parsed = new Map(
    modules.map((file) => {
        const source = readFileSync(join(libDir, file), "utf8");
        const declPath = join(libDir, file.replace(/\.mjs$/u, ".d.mts"));
        const texts = existsSync(declPath) ? [source, readFileSync(declPath, "utf8")] : [source];
        const deps = texts.flatMap((text) => [...text.matchAll(/from\s+["\x27]\.\/([^"\x27]+\.mjs)["\x27]/gu)].map((match) => match[1]));
        const refs = [...source.matchAll(/(?<![\w-])wasm\.(icu4x_[A-Za-z0-9_]+)/gu)].map((match) => match[1]);
        return [file, { deps, live: refs.some((symbol) => exported.has(symbol)) }];
    }),
);
const reach = (seen, frontier) => {
    const next = new Set(frontier.flatMap((file) => (parsed.get(file)?.deps ?? []).filter((dep) => !seen.has(dep))));
    return next.size === 0 ? seen : reach(new Set([...seen, ...next]), [...next]);
};
const seeds = ["diplomat-runtime.mjs", "diplomat-wasm.mjs", ...modules.filter((file) => parsed.get(file)?.live === true)];
const keep = reach(new Set(seeds), seeds);
modules
    .filter((file) => !keep.has(file))
    .forEach((file) => {
        rmSync(join(libDir, file), { force: true });
        rmSync(join(libDir, file.replace(/\.mjs$/u, ".d.mts")), { force: true });
    });
["index.mjs", "index.d.mts"].forEach((index) => {
    const indexPath = join(libDir, index);
    const lines = readFileSync(indexPath, "utf8")
        .split("\n")
        .filter((line) => {
            const match = /from\s+["\x27]\.\/([^"\x27]+\.mjs)["\x27]/u.exec(line);
            return match === null || keep.has(match[1]);
        });
    writeFileSync(indexPath, lines.join("\n"));
});
' -- "${output}/${CRATE}.wasm" "${output}/lib"
mkdir -p "${OLDPWD}/dist"
mv --exchange --no-copy -T -- "${output}" "${OLDPWD}/dist"
