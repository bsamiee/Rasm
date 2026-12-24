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
    import { Symbols } from '${./symbols.ts}';

    const expose = (file, names) => {
        const required = [...Symbols.common, ...names].map(name => '_' + name);
        const symbols = new Set([...readFileSync(file, 'utf8').trimEnd().split('\n'), ...required]);
        writeFileSync(file, [...symbols].join('\n') + '\n');
    };
    expose('harfbuzz.symbols', [...Symbols.face, ...Symbols.font]);
    expose('harfbuzz-subset.symbols', Symbols.subset);
    EOF
    export EM_CACHE=$NIX_BUILD_TOP/emscripten
    cp -r --no-preserve=mode ${emscripten}/share/emscripten/cache "$EM_CACHE"
  '';
  makeFlags = [
    "-f"
    "Makefile"
    "-f"
    (builtins.toFile "subset.mk" ''
      HARFBUZZ_SUBSET_LDFLAGS := $(patsubst INITIAL_MEMORY=%,ALLOW_MEMORY_GROWTH,$(HARFBUZZ_SUBSET_LDFLAGS)) -s PURE_WASI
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
    runHook postInstall
  '';
}
