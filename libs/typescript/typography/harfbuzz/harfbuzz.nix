{
  emscripten,
  fetchFromGitHub,
  stdenvNoCC,
}:
stdenvNoCC.mkDerivation (final: {
  pname = "harfbuzzjs";
  version = "1.6.4";
  src = stdenvNoCC.mkDerivation {
    pname = "harfbuzzjs-native";
    inherit (final) version;
    src = fetchFromGitHub {
      owner = "harfbuzz";
      repo = "harfbuzzjs";
      rev = "2c6aa35a4140e067767e0e72970a553af1c9dc39";
      fetchSubmodules = true;
      hash = "sha256-eEo6ZGRUBonmGn6ZrtMezVTohgOHnIaF21Gh3wl8IxE=";
    };
    patches = [ ../../../../.config/patches/git/harfbuzzjs-native.patch ];
    nativeBuildInputs = [ emscripten ];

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
      cp -r dist package.json src tsconfig.json tsdown.config.ts "$out"
      runHook postInstall
    '';
  };
  patches = [ ../../../../.config/patches/git/harfbuzzjs-typescript.patch ];
  installPhase = "cp -r . $out";
})
