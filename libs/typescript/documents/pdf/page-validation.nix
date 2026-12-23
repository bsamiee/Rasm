{
  fetchFromGitHub,
  jq,
  rust,
  rustPlatform,
  stdenv,
  vendorCargo,
  wasm-bindgen-cli_0_2_126,
}:
stdenv.mkDerivation (final: {
  pname = "page-validation";
  version = "0.14.1";
  src = fetchFromGitHub {
    owner = "josephbarbierdarnal";
    repo = "page";
    rev = "db2cb445e6f1203f4a1e38269ea15a3c4b62338a";
    hash = "sha256-J7B9igDQt5VgGrsBmaOpGZ/gEt9Az7++QE5ySVMR8vE=";
  };
  patches = [ ../../../../.config/patches/git/page-validation.patch ];
  cargoDeps = vendorCargo {
    inherit (final) pname version src;
    hash = "sha256-V9EtpghbSDfJA0fCEX715D9sRBG2TMckiZmpFFrpWuM=";
  };
  nativeBuildInputs = [
    jq
    rust
    rustPlatform.cargoSetupHook
    wasm-bindgen-cli_0_2_126
  ];

  buildPhase = ''
    runHook preBuild
    crate=crates/page_wasm
    bindgen=$(jq -er '.scripts["build:wasm"] | capture("(?<target>--target \\S+).*(?<folder>--out-dir \\S+).*(?<name>--out-name \\S+)") | "\(.target) \(.folder) \(.name)"' "$crate/package.json")
    cargo build \
      --locked \
      --release \
      --manifest-path "$crate/Cargo.toml" \
      --config 'profile.release.trim-paths="all"' \
      --target wasm32-unknown-unknown \
      --message-format json-render-diagnostics \
      -Zbuild-std=std,panic_abort >messages.json
    module=$(jq -r 'select(.reason == "compiler-artifact" and (.target.kind | index("cdylib"))) | .filenames[] | select(endswith(".wasm"))' messages.json)
    env -C "$crate" wasm-bindgen $bindgen "$module"
    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall
    mkdir -p "$out/conformance"
    mv "$crate/dist" "$out/conformance/page-validation"
    ln -s ../../conformance/page-validation "$crate/dist"
    cp -r --parents tsconfig.base.json "$crate"/{dist,package.json,src,tsconfig.json} "$out"
    runHook postInstall
  '';
})
