{
  lib,
  ast-grep,
  binaryen,
  fd,
  fetchurl,
  icu4x-datagen,
  jq,
  linkFarm,
  ripgrep,
  runCommand,
  rust,
  rustPlatform,
  stdenv,
  vendorCargo,
}:
let

  # --- [SOURCES] ------------------------------------------------------------------------

  inherit (icu4x-datagen) version;
  crate = "icu_capi";
  src = fetchurl {
    name = "${crate}-${version}.tar.gz";
    url = "https://static.crates.io/crates/${crate}/${crate}-${version}.crate";
    hash = "sha256-r7A4cr/kgNceakAGXq4QsIXtjjVijwaLjFzQq6uWhrI=";
  };
  archives =
    lib.mapAttrs
      (
        path: hash:
        fetchurl {
          url = "https://${path}";
          inherit hash;
        }
      )
      {
        "github.com/unicode-org/cldr-json/releases/download/49.0.0/cldr-49.0.0-json-full.zip" =
          "sha256-Ox9daE0pxUHTrPkf6DSz/jauDzR3Xj7lDpNVi/FMoXQ=";
        "github.com/unicode-org/icu/releases/download/release-79.1rc/icu4x-icuexportdata-79.1rc.zip" =
          "sha256-upWit0h3KkmEvOrZvFVvg0RI70bjdcQWPyeSnYwtmMk=";
        "github.com/unicode-org/lstm_word_segmentation/releases/download/v0.1.0/models.zip" =
          "sha256-3lEZwdJT2ZSfkgQ7EcsAQ7yycbYneA5ch36RvnFW5IA=";
        "www.unicode.org/Public/18.0.0/emoji/emoji-sequences.txt" =
          "sha256-GCPc5x892csK0Zdnl7ruT/vcGQl1b0OvjOTFf3MoQ6Q=";
        "www.unicode.org/Public/18.0.0/security/ReadMe.txt" =
          "sha256-QjV2vFNJSSZ7q1dk7DCUpzuq70rC3g7LfNpTFFIlLNs=";
        "www.unicode.org/Public/18.0.0/security/uts39-data-18.0.0.zip" =
          "sha256-V6YdxM8vzQHYiyPLz+yaYQ3/vrC4p1C1i2jOJqZhjUg=";
        "www.unicode.org/Public/18.0.0/ucd/UCD.zip" = "sha256-ez5VVRQGC5IpDRVPU2VcXrD6YrFusEwDQ0/3LRpmoNg=";
        "www.unicode.org/Public/18.0.0/ucd/Unihan.zip" =
          "sha256-TJPqnB9jZFFymoQJePFmelOIavN7qFT9zOEJchxj1D4=";
      };

  # --- [LOCALE_DATA] --------------------------------------------------------------------

  baked = [

    # --- [CASE_MAPPING]

    "CaseMapUnfoldV1"
    "CaseMapV1"

    # --- [LOCALES]

    "LocaleAliasesV1"
    "LocaleExemplarCharactersAuxiliaryV1"
    "LocaleExemplarCharactersIndexV1"
    "LocaleExemplarCharactersMainV1"
    "LocaleExemplarCharactersNumbersV1"
    "LocaleExemplarCharactersPunctuationV1"
    "LocaleLikelySubtagsExtendedV1"
    "LocaleLikelySubtagsLanguageV1"
    "LocaleLikelySubtagsScriptRegionV1"
    "LocaleParentsV1"
    "LocaleScriptDirectionV1"

    # --- [BINARY_PROPERTIES]

    "PropertyBinaryAlnumV1"
    "PropertyBinaryAlphabeticV1"
    "PropertyBinaryAsciiHexDigitV1"
    "PropertyBinaryBasicEmojiV1"
    "PropertyBinaryBidiControlV1"
    "PropertyBinaryBidiMirroredV1"
    "PropertyBinaryBlankV1"
    "PropertyBinaryCasedV1"
    "PropertyBinaryCaseIgnorableV1"
    "PropertyBinaryCaseSensitiveV1"
    "PropertyBinaryChangesWhenCasefoldedV1"
    "PropertyBinaryChangesWhenCasemappedV1"
    "PropertyBinaryChangesWhenLowercasedV1"
    "PropertyBinaryChangesWhenNfkcCasefoldedV1"
    "PropertyBinaryChangesWhenTitlecasedV1"
    "PropertyBinaryChangesWhenUppercasedV1"
    "PropertyBinaryDashV1"
    "PropertyBinaryDefaultIgnorableCodePointV1"
    "PropertyBinaryDeprecatedV1"
    "PropertyBinaryDiacriticV1"
    "PropertyBinaryEmojiComponentV1"
    "PropertyBinaryEmojiModifierBaseV1"
    "PropertyBinaryEmojiModifierV1"
    "PropertyBinaryEmojiPresentationV1"
    "PropertyBinaryEmojiV1"
    "PropertyBinaryExtendedPictographicV1"
    "PropertyBinaryExtenderV1"
    "PropertyBinaryFullCompositionExclusionV1"
    "PropertyBinaryGraphV1"
    "PropertyBinaryGraphemeBaseV1"
    "PropertyBinaryGraphemeExtendV1"
    "PropertyBinaryGraphemeLinkV1"
    "PropertyBinaryHexDigitV1"
    "PropertyBinaryHyphenV1"
    "PropertyBinaryIdCompatMathContinueV1"
    "PropertyBinaryIdCompatMathStartV1"
    "PropertyBinaryIdContinueV1"
    "PropertyBinaryIdeographicV1"
    "PropertyBinaryIdsBinaryOperatorV1"
    "PropertyBinaryIdStartV1"
    "PropertyBinaryIdsTrinaryOperatorV1"
    "PropertyBinaryIdsUnaryOperatorV1"
    "PropertyBinaryJoinControlV1"
    "PropertyBinaryLogicalOrderExceptionV1"
    "PropertyBinaryLowercaseV1"
    "PropertyBinaryMathV1"
    "PropertyBinaryModifierCombiningMarkV1"
    "PropertyBinaryNfcInertV1"
    "PropertyBinaryNfdInertV1"
    "PropertyBinaryNfkcInertV1"
    "PropertyBinaryNfkdInertV1"
    "PropertyBinaryNoncharacterCodePointV1"
    "PropertyBinaryPatternSyntaxV1"
    "PropertyBinaryPatternWhiteSpaceV1"
    "PropertyBinaryPrependedConcatenationMarkV1"
    "PropertyBinaryPrintV1"
    "PropertyBinaryQuotationMarkV1"
    "PropertyBinaryRadicalV1"
    "PropertyBinaryRegionalIndicatorV1"
    "PropertyBinarySegmentStarterV1"
    "PropertyBinarySentenceTerminalV1"
    "PropertyBinarySoftDottedV1"
    "PropertyBinaryTerminalPunctuationV1"
    "PropertyBinaryUnifiedIdeographV1"
    "PropertyBinaryUppercaseV1"
    "PropertyBinaryVariationSelectorV1"
    "PropertyBinaryWhiteSpaceV1"
    "PropertyBinaryXdigitV1"
    "PropertyBinaryXidContinueV1"
    "PropertyBinaryXidStartV1"

    # --- [ENUMERATED_PROPERTIES]

    "PropertyEnumBidiClassV1"
    "PropertyEnumBidiMirroringGlyphV1"
    "PropertyEnumBlockV1"
    "PropertyEnumCanonicalCombiningClassV1"
    "PropertyEnumEastAsianWidthV1"
    "PropertyEnumGeneralCategoryV1"
    "PropertyEnumGraphemeClusterBreakV1"
    "PropertyEnumHangulSyllableTypeV1"
    "PropertyEnumIndicConjunctBreakV1"
    "PropertyEnumIndicSyllabicCategoryV1"
    "PropertyEnumJoiningGroupV1"
    "PropertyEnumJoiningTypeV1"
    "PropertyEnumLineBreakV1"
    "PropertyEnumNumericTypeV1"
    "PropertyEnumScriptV1"
    "PropertyEnumSentenceBreakV1"
    "PropertyEnumVerticalOrientationV1"
    "PropertyEnumWordBreakV1"

    # --- [PROPERTY_NAMES]

    "PropertyNameLongBidiClassV1"
    "PropertyNameLongBlockV1"
    "PropertyNameLongCanonicalCombiningClassV1"
    "PropertyNameLongEastAsianWidthV1"
    "PropertyNameLongGeneralCategoryV1"
    "PropertyNameLongGraphemeClusterBreakV1"
    "PropertyNameLongHangulSyllableTypeV1"
    "PropertyNameLongIndicConjunctBreakV1"
    "PropertyNameLongIndicSyllabicCategoryV1"
    "PropertyNameLongJoiningGroupV1"
    "PropertyNameLongJoiningTypeV1"
    "PropertyNameLongLineBreakV1"
    "PropertyNameLongNumericTypeV1"
    "PropertyNameLongScriptV1"
    "PropertyNameLongSentenceBreakV1"
    "PropertyNameLongVerticalOrientationV1"
    "PropertyNameLongWordBreakV1"
    "PropertyNameParseBidiClassV1"
    "PropertyNameParseBlockV1"
    "PropertyNameParseCanonicalCombiningClassV1"
    "PropertyNameParseEastAsianWidthV1"
    "PropertyNameParseGeneralCategoryMaskV1"
    "PropertyNameParseGeneralCategoryV1"
    "PropertyNameParseGraphemeClusterBreakV1"
    "PropertyNameParseHangulSyllableTypeV1"
    "PropertyNameParseIndicConjunctBreakV1"
    "PropertyNameParseIndicSyllabicCategoryV1"
    "PropertyNameParseJoiningGroupV1"
    "PropertyNameParseJoiningTypeV1"
    "PropertyNameParseLineBreakV1"
    "PropertyNameParseNumericTypeV1"
    "PropertyNameParseScriptV1"
    "PropertyNameParseSentenceBreakV1"
    "PropertyNameParseVerticalOrientationV1"
    "PropertyNameParseWordBreakV1"
    "PropertyNameShortBidiClassV1"
    "PropertyNameShortBlockV1"
    "PropertyNameShortCanonicalCombiningClassV1"
    "PropertyNameShortEastAsianWidthV1"
    "PropertyNameShortGeneralCategoryV1"
    "PropertyNameShortGraphemeClusterBreakV1"
    "PropertyNameShortHangulSyllableTypeV1"
    "PropertyNameShortIndicConjunctBreakV1"
    "PropertyNameShortIndicSyllabicCategoryV1"
    "PropertyNameShortJoiningGroupV1"
    "PropertyNameShortJoiningTypeV1"
    "PropertyNameShortLineBreakV1"
    "PropertyNameShortNumericTypeV1"
    "PropertyNameShortScriptV1"
    "PropertyNameShortSentenceBreakV1"
    "PropertyNameShortVerticalOrientationV1"
    "PropertyNameShortWordBreakV1"

    # --- [SCRIPT_EXTENSIONS]

    "PropertyScriptWithExtensionsV1"

    # --- [SEGMENTATION]

    "SegmenterBreakGraphemeClusterV1"
    "SegmenterBreakGraphemeClusterV2"
    "SegmenterBreakLineOverrideV2"
    "SegmenterBreakLineV1"
    "SegmenterBreakLineV2"
    "SegmenterBreakLineV3"
    "SegmenterBreakSentenceOverrideV1"
    "SegmenterBreakSentenceOverrideV2"
    "SegmenterBreakSentenceV1"
    "SegmenterBreakSentenceV2"
    "SegmenterBreakWordOverrideV1"
    "SegmenterBreakWordV1"
    "SegmenterBreakWordV2"
    "SegmenterDictionaryAutoV2"
    "SegmenterDictionaryExtendedV2"
    "SegmenterLstmAutoV1"
    "SegmenterUnihanRadicalV1"
  ];
  data =
    runCommand "icu4x-data-${version}"
      {
        nativeBuildInputs = [
          icu4x-datagen
          jq
        ];
        ICU4X_SOURCE_CACHE = linkFarm "icu4x-sources-${version}" archives;
        inherit baked;
        exported = [
          "SegmenterBreakGraphemeClusterV1"
          "SegmenterBreakLineV3"
          "SegmenterBreakWordOverrideV1"
          "SegmenterBreakWordV1"
          "SegmenterDictionaryAutoV2"
          "SegmenterDictionaryExtendedV2"
        ];
        __structuredAttrs = true;
      }
      ''
        export ICU4X_SOURCE_CACHE
        mkdir "$out"
        icu4x-datagen --format baked --markers "''${baked[@]}" --locales full --segmenter-models cjdict --out "$out/baked"
        icu4x-datagen --format blob --markers "''${exported[@]}" --locales full \
          --segmenter-models burmesedict khmerdict laodict thaidict --out "$out/dictionaries.postcard"
        icu4x-datagen --format fs --markers SegmenterBreakWordOverrideV1 --locales full --out overrides
        find overrides -mindepth 2 -name '*.json' -printf '%f\n' |
          jq -cnR '[inputs | rtrimstr(".json")] | sort' >"$out/word-overrides.json"
      '';
in

# --- [PACKAGE] --------------------------------------------------------------------------

stdenv.mkDerivation {
  pname = "icu4x";
  inherit version src;
  cargoDeps = vendorCargo {
    pname = crate;
    inherit version src;
    hash = "sha256-k52M6FkLkkE++zWuSqjh9BVm/701ENmlY9SPkrEA2Pw=";
  };
  nativeBuildInputs = [
    ast-grep
    binaryen
    fd
    jq
    ripgrep
    rust
    rustPlatform.cargoSetupHook
  ];
  env = {
    ICU4X_DATA_DIR = "${data}/baked";
    RUSTFLAGS = "-Zunstable-options -Cpanic=immediate-abort -Clink-args=-zstack-size=100000";
  };

  postPatch = ''
    booleans=$(rg --no-config -oI '^bool (\w+)\(' -r '$1' bindings/c | paste -sd '|' -)
    ast-grep scan --update-all --inline-rules "$(<${./bindings.yml})
    ---
    id: booleans
    language: JavaScript
    rule:
        pattern: return result
        inside: { stopBy: end, kind: statement_block, has: { pattern: 'const result = wasm.\$SYMBOL(\$\$\$)' } }
    constraints:
        SYMBOL: { regex: '^($booleans)\$' }
    fix: return result === 1;" src bindings/js
  '';

  buildPhase = ''
    runHook preBuild

    cargo rustc \
      --locked \
      --crate-type=cdylib \
      --no-default-features \
      --features=std,compiled_data,buffer_provider,properties,segmenter,locale,casemap,icu_segmenter/unstable \
      --release \
      --config profile.release.codegen-units=1 \
      --config profile.release.lto=true \
      --config 'profile.release.opt-level="s"' \
      --config 'profile.release.trim-paths="all"' \
      -Zbuild-std=std,panic_abort \
      --target=wasm32-unknown-unknown \
      -- --emit "link=$PWD/linked.wasm"
    wasm-opt -Oz --all-features --strip-debug linked.wasm -o ${crate}.wasm

    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall

    dist=$out/dist
    mkdir -p "$dist"
    cp ${crate}.wasm ${data}/{dictionaries.postcard,word-overrides.json} "$dist"
    printf '%s\n' "export default { wasm_path: new URL('${crate}.wasm', import.meta.url) };" >"$dist/diplomat.config.mjs"
    printf '%s\n' "import { DataProvider } from './lib/index.mjs';
    const blob = new URL('dictionaries.postcard', import.meta.url);
    export const dictionaries = DataProvider.fromByteSlice(globalThis.process?.getBuiltinModule('fs').readFileSync(blob) ?? new Uint8Array(await (await fetch(blob)).arrayBuffer()));" >"$dist/dictionaries.mjs"
    printf '%s\n' "import type { DataProvider } from './lib/DataProvider.mjs';
    export declare const dictionaries: DataProvider;" >"$dist/dictionaries.d.mts"

    cd bindings/js
    fd -e d.ts -x mv -- '{}' '{.}.mts'
    rg --no-config -o -r '$1' 'wasm\.(icu4x_\w+)' -g '*.mjs' . >../calls
    rg --no-config -o -r '$1' "from [\"']\./([\w-]+)\.mjs[\"']" -g '!index.*' . >../imports
    mapfile -t dead < <(
      rg --no-config --files -g '*.mjs' -g '!index.mjs' . |
        jq -nrR \
          --rawfile exports <(wasm-dis "$dist/${crate}.wasm" | rg --no-config -o '^\s*\(export "(\w+)"' -r '$1') \
          --rawfile calls ../calls \
          --rawfile imports ../imports '
            def edges: split("\n") | map(capture("^\\./(?<from>[^.]+)[^:]*:(?<to>.+)$"));
            def grow($graph): [.[], (.[] | $graph[.][]?)] | unique;
            ($exports | split("\n") | INDEX(.)) as $exported
            | ($imports | edges | group_by(.from) | INDEX(.[0].from) | map_values(map(.to))) as $graph
            | [$calls | edges[] | select($exported[.to]) | .from]
            | unique
            | until(grow($graph) == .; grow($graph)) as $kept
            | [inputs | ltrimstr("./") | rtrimstr(".mjs")] - $kept
            | .[]'
    )
    wait $!
    rm -- "''${dead[@]/%/.mjs}" "''${dead[@]/%/.d.mts}"
    dead_statement="{ any: [{ kind: import_statement }, { kind: export_statement }], has: { field: source, regex: '^.\./($(IFS='|' && printf %s "''${dead[*]}"))\.mjs.\$' } }"
    ast-grep scan --update-all --inline-rules "id: dead-modules
    language: JavaScript
    rule: $dead_statement
    fix: '''
    ---
    id: dead-declarations
    language: TypeScript
    rule: $dead_statement
    fix: '''" index.mjs index.d.mts
    cp -r . "$dist/lib"

    runHook postInstall
  '';
  dontFixup = true;

  passthru = { inherit data; };
  meta.description = "ICU4X as a WebAssembly module with its JavaScript bindings and dictionaries";
}
