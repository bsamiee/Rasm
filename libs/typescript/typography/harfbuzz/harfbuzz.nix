{
  emscripten,
  fetchFromGitHub,
  nodejs-slim,
  stdenvNoCC,
}:

# --- [COMPOSITION] ----------------------------------------------------------------------

stdenvNoCC.mkDerivation {
  pname = "harfbuzzjs";
  version = "1.6.4";
  src = fetchFromGitHub {
    owner = "harfbuzz";
    repo = "harfbuzzjs";
    rev = "2c6aa35a4140e067767e0e72970a553af1c9dc39";
    fetchSubmodules = true;
    hash = "sha256-eEo6ZGRUBonmGn6ZrtMezVTohgOHnIaF21Gh3wl8IxE=";
  };
  patches = [ ../../../../.config/patches/git/harfbuzzjs-native.patch ];
  nativeBuildInputs = [
    emscripten
    nodejs-slim
  ];

  preBuild = ''
    node --input-type=module <<'EOF'
    import { appendFileSync, readFileSync, writeFileSync } from 'node:fs';
    import { Symbols } from '${./symbols.ts}';

    const expose = (file, names) => {
        const required = [...Symbols.common, ...names].map(name => '_' + name);
        const symbols = new Set([...readFileSync(file, 'utf8').trimEnd().split('\n'), ...required]);
        writeFileSync(file, [...symbols].join('\n') + '\n');
    };
    expose('harfbuzz.symbols', [...Symbols.face, ...Symbols.font]);
    expose('harfbuzz-subset.symbols', Symbols.subset);

    const enumerate = ([name, [header, prefix, read = 'toString']]) => {
        const rows = readFileSync('harfbuzz/src/' + header, 'utf8').matchAll(new RegExp('^\\s*' + prefix + '(\\w+)\\s*(?:=\\s*(?:HB_TAG \\((.+?)\\)|(\\w+?)u?\\b))?', 'gm'));
        const entries = [...rows].map(([, key, tag, value], index) => [key, tag === undefined ? Number(value ?? index) : Buffer.from(tag.replaceAll(/\W/g, ""))[read]()]);
        return 'export const ' + name + ' = ' + JSON.stringify(Object.fromEntries(entries)) + ' as const;\nexport type ' + name + ' = ValueOf<typeof ' + name + '>;\n';
    };
    appendFileSync('src/types.ts', Object.entries(${
      builtins.toJSON {
        BaselineTag = [
          "hb-ot-layout.h"
          "HB_OT_LAYOUT_BASELINE_TAG_"
        ];
        GlyphClass = [
          "hb-ot-layout.h"
          "HB_OT_LAYOUT_GLYPH_CLASS_"
        ];
        MathConstant = [
          "hb-ot-math.h"
          "HB_OT_MATH_CONSTANT_"
        ];
        MathKern = [
          "hb-ot-math.h"
          "HB_OT_MATH_KERN_"
        ];
        MemoryMode = [
          "hb-blob.h"
          "HB_MEMORY_MODE_"
        ];
        MetricsTag = [
          "hb-ot-metrics.h"
          "HB_OT_METRICS_TAG_"
          "readUInt32BE"
        ];
        StyleTag = [
          "hb-style.h"
          "HB_STYLE_TAG_"
        ];
        SubsetFlags = [
          "hb-subset.h"
          "HB_SUBSET_FLAGS_"
        ];
        SubsetSets = [
          "hb-subset.h"
          "HB_SUBSET_SETS_"
        ];
      }
    }).map(enumerate).join('\n'));
    writeFileSync('src/helpers.ts', "import createHarfBuzz from './harfbuzz.js';\n" + readFileSync('src/helpers.ts', 'utf8') + 'init(await createHarfBuzz());\n');
    writeFileSync('src/index.ts', readFileSync('src/index.ts', 'utf8').replaceAll(/^(?:import|init).*$/gm, "") + "export { GlyphClass, MetricsTag } from './types';\n");
    writeFileSync('tsdown.config.ts', readFileSync('tsdown.config.ts', 'utf8').replace('dts: true', "dts: { generator: 'tsgo', tsgo: { moduleUrl: import.meta.resolve('@typescript/native') } }"));
    EOF
    export EM_CACHE=$NIX_BUILD_TOP/emscripten
    cp -r --no-preserve=mode ${emscripten}/share/emscripten/cache "$EM_CACHE"
  '';
  makeFlags = [
    "-f"
    "Makefile"
    "-f"
    (builtins.toFile "subset.mk" ''
      HARFBUZZ_SUBSET_CXXFLAGS += -DHB_EXPERIMENTAL_API
      HARFBUZZ_SUBSET_LDFLAGS := $(patsubst INITIAL_MEMORY=%,ALLOW_MEMORY_GROWTH,$(HARFBUZZ_SUBSET_LDFLAGS)) -s ALLOW_TABLE_GROWTH -s PURE_WASI
    '')
  ];
  buildFlags = [
    "harfbuzz"
    "harfbuzz-subset"
  ];
  enableParallelBuilding = true;

  installPhase = ''
    runHook preInstall
    mkdir "$out"
    cp -r package.json src tsconfig.json tsdown.config.ts "$out"
    cp -r dist "$out/engine"
    printf '%s\n' "import source subsetModule from './harfbuzz-subset.wasm';" 'export { subsetModule };' >"$out/engine/harfbuzz-subset.mjs"
    printf '%s\n' 'export declare const subsetModule: WebAssembly.Module;' >"$out/engine/harfbuzz-subset.d.mts"
    runHook postInstall
  '';
}
