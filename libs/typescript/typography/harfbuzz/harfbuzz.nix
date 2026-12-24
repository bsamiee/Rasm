{
  emscripten,
  fetchFromGitHub,
  nodejs-slim,
  stdenvNoCC,
}:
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
    import { readFileSync, writeFileSync } from 'node:fs';
    import { FACE, FONT, SHARED, SUBSET } from '${./symbols.ts}';

    const expose = (file, names) => {
        const required = [...SHARED, ...names].filter(name => name.startsWith('hb_')).map(name => '_' + name);
        const symbols = new Set([...readFileSync(file, 'utf8').trimEnd().split('\n'), ...required]);
        writeFileSync(file, [...symbols].join('\n') + '\n');
    };
    expose('harfbuzz.symbols', [...FACE, ...FONT]);
    expose('harfbuzz-subset.symbols', SUBSET);
    EOF
    makeFlagsArray+=("HARFBUZZ_SUBSET_LDFLAGS=--no-entry -s EXPORTED_FUNCTIONS=@harfbuzz-subset.symbols -s ALLOW_MEMORY_GROWTH -s PURE_WASI")
    export EM_CACHE=$NIX_BUILD_TOP/emscripten
    cp -r --no-preserve=mode ${emscripten}/share/emscripten/cache "$EM_CACHE"
  '';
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
    runHook postInstall
  '';
}
