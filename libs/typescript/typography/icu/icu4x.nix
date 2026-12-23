{
  ast-grep,
  binaryen,
  cacert,
  fd,
  icu4x-datagen,
  fetchurl,
  jq,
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
  crate = {
    pname = "icu_capi";
    inherit version;
    src = fetchurl {
      name = "icu_capi-${version}.tar.gz";
      url = "https://static.crates.io/crates/icu_capi/icu_capi-${version}.crate";
      hash = "sha256-r7A4cr/kgNceakAGXq4QsIXtjjVijwaLjFzQq6uWhrI=";
    };
    hash = "sha256-k52M6FkLkkE++zWuSqjh9BVm/701ENmlY9SPkrEA2Pw=";
  };

  # --- [LOCALE_DATA] --------------------------------------------------------------------

  markers = "$(basename -s .rs.data ${rustPlatform.fetchCargoVendor crate}/source-registry-0/icu_{casemap,locale,properties,segmenter}*_data-*/data/*.rs.data | sed -E 's/(^|_)(.)/\\U\\2/g')";
  sources =
    runCommand "icu4x-sources-${version}"
      {
        nativeBuildInputs = [
          cacert
          icu4x-datagen
        ];
        outputHash = "sha256-BZibcI8VKy95WrYUgLbk+rGaexZxkXrvsMwrxSWSIpc=";
        outputHashMode = "recursive";
      }
      "ICU4X_SOURCE_CACHE=$out icu4x-datagen --format baked --markers ${markers} --locales full --out baked";
  data =
    runCommand "icu4x-data-${version}"
      {
        nativeBuildInputs = [
          icu4x-datagen
          jq
        ];
        ICU4X_SOURCE_CACHE = sources;
      }
      ''
        mkdir "$out"
        icu4x-datagen --format baked --markers ${markers} --locales full --segmenter-models cjdict --out "$out/baked"
        icu4x-datagen --format blob --locales full --segmenter-models burmesedict khmerdict laodict thaidict \
          --markers SegmenterBreak{GraphemeCluster,Word,WordOverride}V1 SegmenterBreakLineV3 SegmenterDictionary{Auto,Extended}V2 \
          --out "$out/dictionaries.postcard"
        icu4x-datagen --format fs --locales full --markers SegmenterBreakWordOverrideV1 --out overrides
        find overrides -mindepth 2 -name '*.json' -printf '%f\n' |
          jq -cnR '[inputs | rtrimstr(".json")] | sort' >"$out/word-overrides.json"
      '';
in

# --- [PACKAGE] --------------------------------------------------------------------------

stdenv.mkDerivation {
  pname = "icu4x";
  inherit version;
  inherit (crate) src;
  cargoDeps = vendorCargo crate;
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
    wasm-opt -Oz --all-features --strip-debug linked.wasm -o icu_capi.wasm

    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall

    dist=$out/dist
    mkdir -p "$dist"
    cp icu_capi.wasm ${data}/{dictionaries.postcard,word-overrides.json} "$dist"
    printf '%s\n' "export default { wasm_path: new URL('icu_capi.wasm', import.meta.url) };" >"$dist/diplomat.config.mjs"
    printf '%s\n' "import { DataProvider } from './lib/index.mjs';
    const blob = new URL('dictionaries.postcard', import.meta.url);
    export const dictionaries = DataProvider.fromByteSlice(globalThis.process?.getBuiltinModule('fs').readFileSync(blob) ?? new Uint8Array(await (await fetch(blob)).arrayBuffer()));" >"$dist/dictionaries.mjs"
    printf '%s\n' "import type { DataProvider } from './lib/DataProvider.mjs';
    export declare const dictionaries: DataProvider;" >"$dist/dictionaries.d.mts"

    cd bindings/js
    fd -e d.ts -x mv -- '{}' '{.}.mts'
    wasm-dis "$dist/icu_capi.wasm" | rg --no-config -o '^\s*\(export "(\w+)"' -r '$1' >../exports
    rg --no-config -o -r '$1' 'wasm\.(icu4x_\w+)' -g '*.mjs' . >../calls
    rg --no-config -o -r '$1' "from [\"']\./([\w-]+)\.mjs[\"']" -g '!index.*' . >../imports
    rg --no-config --files -g '*.mjs' -g '!index.mjs' . |
      jq -nrR --rawfile exports ../exports --rawfile calls ../calls --rawfile imports ../imports '
        def edges: split("\n") | map(capture("^\\./(?<from>[^.]+)[^:]*:(?<to>.+)$"));
        def grow($graph): [.[], (.[] | $graph[.][]?)] | unique;
        ($exports | split("\n") | INDEX(.)) as $exported
        | ($imports | edges | group_by(.from) | INDEX(.[0].from) | map_values(map(.to))) as $graph
        | [$calls | edges[] | select($exported[.to]) | .from]
        | unique
        | until(grow($graph) == .; grow($graph)) as $kept
        | [inputs | ltrimstr("./") | rtrimstr(".mjs")] - $kept
        | .[]' >../dead
    mapfile -t dead <../dead
    rm -f -- "''${dead[@]/%/.mjs}" "''${dead[@]/%/.d.mts}"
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
