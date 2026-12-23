{
  emscripten,
  fetchFromGitHub,
  lib,
  stdenvNoCC,
}:
let
  called =
    file:
    builtins.split "'(hb_[a-z0-9_]+)'" (builtins.readFile file)
    |> lib.concatMap (match: if lib.isList match then match else [ ])
    |> lib.concatMapStringsSep " " (name: "_${name}");
in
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
  nativeBuildInputs = [ emscripten ];

  postPatch = ''
    printf '%s\n' ${called ./memory.ts} ${called ./face.ts} ${called ./font.ts} >>harfbuzz.symbols
    printf '%s\n' ${called ./memory.ts} ${called ./subset.ts} >>harfbuzz-subset.symbols
    substituteInPlace Makefile --replace-fail 'INITIAL_MEMORY=65MB' 'ALLOW_MEMORY_GROWTH -s PURE_WASI'
  '';
  preBuild = ''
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
