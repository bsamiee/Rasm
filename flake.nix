{
  description = "Rasm development shells and delivery toolchains";

  # --- [INPUTS] -------------------------------------------------------------------------

  inputs = {
    platform.url = "github:bsamiee/Parametric_Forge";
    flake-parts.follows = "platform/flake-parts";
    nixpkgs.follows = "platform/nixpkgs";
    aftereffects-reference = {
      url = "github:AdobeDocs/uxp-after-effects";
      flake = false;
    };
    arbitre-recipe = {
      url = "file+https://raw.githubusercontent.com/NixOS/nixpkgs/be34f8f9fe230e12b19a08f4ff8f6db3347e6b88/pkgs/by-name/ar/arbitre/package.nix";
      flake = false;
    };
  };

  # --- [OUTPUTS] ------------------------------------------------------------------------

  outputs =
    inputs:
    inputs.flake-parts.lib.mkFlake { inherit inputs; } (
      { lib, ... }:
      {
        imports = [
          inputs.platform.flakeModules.default
          ./.config/nix/shells.nix
        ];
        perSystem =
          {
            config,
            pkgs,
            system,
            ...
          }:
          let
            # --- [PRODUCTS]

            product = lib.callPackageWith (
              pkgs
              // wasmTools
              // {
                inherit (pkgs.local) nodejs-slim;
                fetchFromGitHub = pkgs.fetchFromGitHub.override {
                  repoRevToNameMaybe = lib.repoRevToName "full";
                };
              }
            );
            wasmTools = rec {
              rust = (inputs.platform.inputs.rust-overlay.lib.mkRustBin { } pkgs).fromRustupToolchain {
                inherit ((lib.importTOML ./rust-toolchain.toml).toolchain) channel;
                profile = "minimal";
                components = [ "rust-src" ];
              };
              rustPlatform = pkgs.makeRustPlatform {
                cargo = rust;
                rustc = rust;
              };
              vendorCargo =
                crate:
                pkgs.symlinkJoin {
                  name = "${crate.pname}-${crate.version}-vendor";
                  paths = [ (rustPlatform.fetchCargoVendor crate) ];
                  postBuild = "${lib.getExe pkgs.lndir} -silent ${rust}/lib/rustlib/src/rust/library/vendor $out/source-registry-0";
                };
            };
            generators = {
              aftereffects-reference = pkgs.linkFarm "aftereffects-reference" {
                after-effects-api = "${inputs.aftereffects-reference}/src/pages/after-effects-api";
              };
              typesetting-data = product ./libs/typescript/typography/typesetting/typesetting-data.nix { };
              harfbuzz = product ./libs/typescript/typography/harfbuzz/harfbuzz.nix { };
              icu4x = product ./libs/typescript/typography/icu/icu4x.nix { };
              page-validation = product ./libs/typescript/documents/pdf/page-validation.nix { };
            };
          in
          {
            packages = {
              inherit (inputs.platform.inputs.llm-agents.packages.${system}) claude-code;
              carapace-exports = product ./libs/typescript/system/shell/programs/carapace.nix { };
            }
            // lib.optionalAttrs (system == "x86_64-linux") (
              generators
              // {
                generators = pkgs.linkFarmFromDrvs "generators" (
                  lib.attrValues generators ++ [ config.packages.fonts ]
                );
              }
            );
          };
      }
    );
}
