{
  ast-grep,
  binaryen,
  cacert,
  fd,
  fetchFromGitHub,
  jq,
  lib,
  nodejs-slim,
  runCommand,
  rust,
  rustPlatform,
  stdenv,
  vendorCargo,
}:
let

  # --- [SOURCES] ------------------------------------------------------------------------

  version = "2.4.1";
  src = fetchFromGitHub {
    owner = "unicode-org";
    repo = "icu4x";
    tag = "ind/icu_capi@${version}";
    hash = "sha256-k2rkrCeZasuMdBcMay+PGky0ek32hRCILyrimTM4xU0=";
  };
  cargoDeps = vendorCargo {
    pname = "icu4x";
    inherit version src;
    hash = "sha256-r7+kr6Yg84ldBSyAQz/LEMHf44r9hOZ3t4r2LdmIlcw=";
  };
  components = lib.concatStringsSep "," [
    "casemap"
    "locale"
    "locale_fallback"
    "properties"
    "segmenter"
  ];

  # --- [LOCALE_DATA] --------------------------------------------------------------------

  datagen = rustPlatform.buildRustPackage {
    pname = "icu4x-datagen";
    inherit version src cargoDeps;
    buildAndTestSubdir = "provider/icu4x-datagen";
    buildFeatures = [ "unstable" ];
    doCheck = false;
  };
  markers = "$(basename -s .rs.data ${src}/provider/data/{${components}}/data/*.rs.data | sed -E 's/(^|_)(.)/\\U\\2/g')";
  sources =
    runCommand "icu4x-sources-${version}"
      {
        nativeBuildInputs = [
          cacert
          datagen
        ];
        outputHash = "sha256-BZibcI8VKy95WrYUgLbk+rGaexZxkXrvsMwrxSWSIpc=";
        outputHashMode = "recursive";
      }
      "ICU4X_SOURCE_CACHE=$out icu4x-datagen --format baked --markers ${markers} --locales full --out baked";
  data =
    runCommand "icu4x-data-${version}"
      {
        nativeBuildInputs = [ datagen ];
        ICU4X_SOURCE_CACHE = sources;
      }
      ''
        mkdir "$out"
        icu4x-datagen --format baked --markers ${markers} --locales full --segmenter-models cjdict --out "$out/baked"
        icu4x-datagen --format blob --locales full --segmenter-models burmesedict khmerdict laodict thaidict \
          --markers SegmenterBreak{GraphemeCluster,Word,WordOverride}V1 SegmenterBreakLineV3 SegmenterDictionary{Auto,Extended}V2 \
          --out "$out/dictionaries.postcard"
      '';
in

# --- [PACKAGE] --------------------------------------------------------------------------

stdenv.mkDerivation {
  pname = "icu4x";
  inherit version src cargoDeps;
  nativeBuildInputs = [
    ast-grep
    binaryen
    fd
    jq
    nodejs-slim
    rust
    rustPlatform.cargoSetupHook
  ];
  env = {
    ICU4X_DATA_DIR = "${data}/baked";
    RUSTFLAGS = "-Zunstable-options -Cpanic=immediate-abort -Clink-args=-zstack-size=100000";
  };

  postPatch = ''
    ast-grep scan --update-all --inline-rules "$(<${./rewrites.yml})" ffi/capi/src components/segmenter/src/complex
  '';

  buildPhase = ''
    runHook preBuild

    cargo rustc \
      --locked \
      --package=icu_capi \
      --crate-type=cdylib \
      --no-default-features \
      --features=std,compiled_data,buffer_provider,${components},icu_segmenter/unstable \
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
    cp icu_capi.wasm ${data}/dictionaries.postcard "$dist"
    printf '%s\n' "export default { wasm_path: new URL('icu_capi.wasm', import.meta.url) };" >"$dist/diplomat.config.mjs"
    printf '%s\n' "import { DataProvider } from './lib/index.mjs';
    const blob = new URL('dictionaries.postcard', import.meta.url);
    export const dictionaries = DataProvider.fromByteSlice(globalThis.process?.getBuiltinModule('fs').readFileSync(blob) ?? new Uint8Array(await (await fetch(blob)).arrayBuffer()));" >"$dist/dictionaries.mjs"
    printf '%s\n' "import type { DataProvider } from './lib/DataProvider.mjs';
    export declare const dictionaries: DataProvider;" >"$dist/dictionaries.d.mts"

    cd ffi/capi/bindings/js
    exports=$(node -e 'console.log(JSON.stringify(WebAssembly.Module.exports(new WebAssembly.Module(process.getBuiltinModule("node:fs").readFileSync(process.argv[1]))).filter(({ kind, name }) => kind === "function" && name.startsWith("icu4x_")).map(({ name }) => name)))' "$dist/icu_capi.wasm")
    plan=$(
      ast-grep scan --inline-rules '
    { id: call, language: JavaScript, rule: { pattern: "wasm.$SYMBOL($$$)" } }
    ---
    { id: import, language: JavaScript, rule: { kind: import_statement, has: { field: source, has: { kind: string_fragment, pattern: $SOURCE } } } }
    ---
    { id: ts-import, language: TypeScript, rule: { kind: import_statement, has: { field: source, has: { kind: string_fragment, pattern: $SOURCE } } } }
    ---
    { id: bool, language: TypeScript, rule: { kind: method_signature, all: [{ has: { field: name, pattern: $METHOD } }, { has: { field: return_type, has: { kind: predefined_type, regex: "^boolean$" } } }], inside: { stopBy: end, kind: class_declaration, has: { field: name, pattern: $CLASS } } } }' --json=stream . |
        jq -n --argjson exports "$exports" --rawfile base ${./rewrites.yml} --args '
          def stem: ltrimstr("./") | rtrimstr(".d.ts") | rtrimstr(".d.mts") | rtrimstr(".mjs");
          def reach(next): [[], unique] | until(last == []; [add, ([last[] | next] | unique) - add]) | first;
          ($exports | INDEX(.)) as $exported | [inputs | .file |= stem | select(.file != "index")] as $hits
          | ($hits | map(select(.ruleId | IN("import", "ts-import")) | { from: .file, to: (.metaVariables.single.SOURCE.text | select(startswith("./")) | stem) }) | INDEX(group_by(.from)[]; .[0].from) | map_values(map(.to) | unique)) as $graph
          | [$hits[] | select(.ruleId == "call" and $exported[.metaVariables.single.SYMBOL.text]) | .file] | reach($graph[.][]?) as $kept
          | ($kept | INDEX(.)) as $live | (($ARGS.positional | map(stem)) - $kept - ["index"]) as $dead
          | ($hits | map(select(.ruleId == "bool" and $live[.file]) | { class: .metaVariables.single.CLASS.text, method: .metaVariables.single.METHOD.text }) | group_by(.class) | map({ has: { field: "name", regex: "^(\(map(.method) | unique | join("|")))$" }, inside: { stopBy: "end", kind: "class_declaration", has: { field: "name", regex: "^\(.[0].class)$" } } })) as $bools
          | [
              (select($dead | length > 0) | { any: [{ kind: "import_statement" }, { kind: "export_statement" }], has: { field: "source", has: { kind: "string_fragment", regex: "^\\./(\($dead | join("|")))(\\.d\\.ts|\\.mjs)?$" } } } as $s | ("JavaScript", "TypeScript") | { id: "dead-\(.)", language: ., rule: $s, fix: "" }),
              (select($bools | length > 0) | { id: "booleans", language: "JavaScript", rule: { pattern: "return result", inside: { stopBy: "end", kind: "method_definition", has: { stopBy: "end", pattern: "const result = wasm.$_($$$)" }, any: $bools } }, fix: "return result === 1;" })
            ]
          | { dead: $dead, rules: ([$base, (.[] | tojson)] | join("\n---\n")) }' ./*.mjs
    )
    mapfile -t dead < <(jq -r '.dead[]' <<<"$plan") && wait $!
    (( ''${#dead[@]} == 0 )) || rm -f -- "''${dead[@]/%/.mjs}" "''${dead[@]/%/.d.ts}"
    fd -e d.ts -x mv -- '{}' '{.}.mts'
    rules=$(jq -r .rules <<<"$plan")
    ast-grep scan --update-all --inline-rules "$rules" .
    sed -i '/^[[:space:]]*$/d' index.mjs index.d.mts
    cp -r . "$dist/lib"

    runHook postInstall
  '';
  dontFixup = true;

  passthru = { inherit data; };
  meta.description = "ICU4X as a WebAssembly module with its JavaScript bindings and dictionaries";
}
