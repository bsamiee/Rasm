{
  description = "Rasm development shells and delivery toolchains";

  # --- [INPUTS] -------------------------------------------------------------------------

  inputs = {
    platform = {
      url = "github:bsamiee/Parametric_Forge";
      inputs = {
        disko.follows = "";
        home-manager.follows = "";
        llm-agents.follows = "";
        nix-darwin.follows = "";
        nix-index-database.follows = "";
        opnix.follows = "";
      };
    };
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
    openpbr-bsdf = {
      url = "github:adobe/openpbr-bsdf";
      flake = false;
    };
  };

  # --- [OUTPUTS] ------------------------------------------------------------------------

  outputs =
    inputs:
    inputs.flake-parts.lib.mkFlake { inherit inputs; } (
      { lib, ... }:
      let
        blenderProject = "libs/python/blender";
      in
      {
        imports = [ inputs.platform.flakeModules.default ];

        devEnvs = {
          repository = "Rasm";
          grammars = ./tools/ast-grep/grammars;
          routes.blender = [ blenderProject ];
          watch = [ ./Cargo.lock ];
        };

        perSystem =
          { config, pkgs, ... }:
          let

            # --- [PLATFORM]

            inherit (pkgs.stdenv.hostPlatform) isDarwin isLinux isx86_64;
            inherit (inputs.platform.lib.envs) applications;
            linuxX64 = isLinux && isx86_64;

            # --- [TOOLCHAINS]

            inherit (config.devShells.default) versions;
            javaJdk = pkgs.jdk25;

            sysroot = pkgs.local.llvm23-sysroot;
            inherit (sysroot) llvmPackages;

            # --- [PYTHON]

            pythonBuild = {
              nativeLibs = [
                pkgs.hdf5_2
                llvmPackages.openmp
              ];
              variables.HDF5_DIR = "@native@";
            }
            // lib.optionalAttrs isDarwin { compiler = llvmPackages.stdenv.cc; };

            # --- [PRODUCTS]

            wasmTools = rec {
              binaryen = pkgs.binaryen.overrideAttrs (
                final: previous: {
                  version = "132";
                  src = previous.src.override {
                    rev = "version_${final.version}";
                    hash = "sha256-di/M4QidDwa1doomy79yfN7chCng9VcDB2KgmaEunDc=";
                  };
                }
              );
              emscripten = pkgs.emscripten.override {
                inherit binaryen;
                jre = javaJdk;
              };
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
            product = lib.callPackageWith (
              pkgs
              // wasmTools
              // {
                fetchFromGitHub = pkgs.fetchFromGitHub.override {
                  repoRevToNameMaybe = lib.repoRevToName "full";
                };
              }
            );
          in
          {

            # --- [SLICES]

            devEnvs.slices = {

              # --- [WORKSPACE]

              base = {
                node = { };
                packages = [
                  pkgs.local.uv
                  pkgs.bash
                  pkgs.jq
                  pkgs.ripgrep
                  pkgs.fd
                  pkgs.ast-grep
                  pkgs.gh
                  pkgs.openssh
                  pkgs.rsync
                ];
                variables = {
                  ARTIFACTS_DIR = "@root@/.artifacts";
                  BUILDX_EXPERIMENTAL = "1";
                  CF_QUIET = "1";
                  CLOUDFLARE_DEV_REGISTRY_PATH = "@root@/.cache/.build/cloudflare/registry";
                  DPRINT_CACHE_DIR = "@cache@/dprint";
                  DPRINT_NODE_MODULES_CACHE = "0";
                  FOUNDRY_CACHE_DIR = "@root@/.cache/.build/foundry";
                  FOUNDRY_OUTPUT_DIR = "@root@/.artifacts/foundry";
                  HK_CACHE_DIR = "@root@/.cache/.build/hk";
                  HYPOTHESIS_STORAGE_DIRECTORY = "@root@/.cache/.build/hypothesis";
                  NX_ISOLATE_PLUGINS = "false";
                  NX_PARALLEL = "50%";
                  SHELLCHECK_OPTS = "--enable=all --exclude=SC2249 --external-sources --shell=bash";
                  SWIFT_BACKTRACE = "enable=yes,interactive=no,warnings=suppressed";
                  TOMBI_CACHE_HOME = "@cache@/tombi";
                  UV_CACHE_DIR = "@cache@/uv-abi";
                }
                // lib.optionalAttrs isDarwin {
                  AFTER_EFFECTS_REFERENCE = "${inputs.aftereffects-reference}/src/pages/after-effects-api";
                };
                setup.assets = ''
                  target=../Rasm-Assets
                  [[ -d $target ]] || target="$(git rev-parse --path-format=absolute --git-common-dir)/../$target"
                  [[ -e assets || -L assets || ! -d $target ]] || ln -s -- "$target" assets
                '';
              };

              interactive = {
                packages = [
                  pkgs.local.flakenv
                  pkgs.yq-go
                  pkgs.sd
                  pkgs.git-lfs
                  pkgs.gh-token
                ]
                ++ lib.optional isDarwin pkgs.local.metal-analyzer;
                variables = lib.optionalAttrs isDarwin {
                  METAL_ANALYZER_CACHE_DIR = "@root@/.cache/.build/metal-analyzer";
                };
              };

              lint = {
                requires = [ "base" ];
                packages = [
                  pkgs.local.jscpd
                  pkgs.local.pkl
                  pkgs.editorconfig-checker
                  (pkgs.callPackage inputs.arbitre-recipe.outPath { })
                  pkgs.gh-actions-lock
                  pkgs.nixfmt
                  pkgs.shellcheck
                  pkgs.shfmt
                  pkgs.local.ruff
                  pkgs.local.tombi
                  pkgs.tree-sitter
                ];
              };

              # --- [TEXT]

              fonts.variables.FONTCONFIG_FILE =
                let
                  portable = inputs.nixpkgs.legacyPackages.x86_64-linux;
                  fonts = pkgs.makeFontsConf.override { inherit (portable) dejavu_fonts; } {
                    fontDirectories = lib.attrValues {
                      inherit (portable)
                        dejavu_fonts
                        freefont_ttf
                        gyre-fonts
                        liberation_ttf
                        noto-fonts-cjk-sans
                        noto-fonts-color-emoji
                        unifont
                        ;
                    };
                    impureFontDirectories = [ ];
                  };
                in
                "${fonts.overrideAttrs (previous: {
                  buildCommand = ''
                    shopt -s extglob
                    includes=$(echo ${pkgs.fontconfig.out}/etc/fonts/conf.d/!(05-macos|50-user|51-local).conf)
                    ${previous.buildCommand}
                    conf=$(sed '/<dir prefix="xdg">/d' "$out")
                    echo "$conf" >"$out"
                  '';
                })}";

              # --- [JAVA]

              java = {
                requires = [ "base" ];
                java = {
                  jdk = javaJdk;
                  tools = [
                    (pkgs.pmd.override { jdk8.jre = javaJdk; })
                    pkgs.google-java-format
                  ];
                };
                packages = [
                  pkgs.local.ghidra
                  pkgs.local.javac-plugins
                ];
                variables = {
                  GHIDRA_INSTALL_DIR = pkgs.local.ghidra.installDir;
                  GHIDRA_JAVA_OPTIONS = "-Dapplication.cachedir=@root@/.cache/.build/ghidra/cache -Dapplication.tempdir=@root@/.cache/.build/ghidra/tmp";
                  JAVAC_PLUGINS = pkgs.local.javac-plugins.classpath;
                };
              };

              # --- [NATIVE]

              native-build =
                let
                  openpbr = pkgs.writeTextDir "lib/pkgconfig/openpbr-bsdf.pc" ''
                    Name: OpenPBR BSDF
                    Description: Adobe OpenPBR reference shading headers
                    Version: ${inputs.openpbr-bsdf.shortRev}
                    Cflags: -I${inputs.openpbr-bsdf}
                  '';
                in
                {
                  requires = [ "base" ];
                  compilerCache = { };
                  cpp.vcpkg = false;
                  variables = {
                    PKG_CONFIG_PATH = lib.makeSearchPathOutput "dev" "lib/pkgconfig" (
                      [ pkgs.proj ] ++ lib.optional isLinux pkgs.openblasCompat ++ lib.optional isDarwin openpbr
                    );
                  }
                  // lib.optionalAttrs isDarwin {
                    XCODE_XCCONFIG_FILE = "@root@/.config/xcode/xcode.xcconfig";
                  };
                };

              cpp-format = {
                cpp = {
                  vcpkg = false;
                  environmentPackages = [ pkgs.local.clang-tools ];
                };
                packages = [ pkgs.gersemi ];
                variables.CATCH2_CMAKE = "${pkgs.catch2_3.src}/extras/Catch.cmake";
              };

              cpp-llvm = {
                requires = [ "native-build" ];
                cpp = {
                  vcpkg = false;
                  environmentPackages = [
                    sysroot
                    (lib.getBin llvmPackages.llvm)
                    pkgs.sqlite
                  ];
                };
                variables.CLANG_NO_DEFAULT_CONFIG = "1";
              };

              cpp = {
                requires = [ "cpp-llvm" ] ++ lib.optional isDarwin "swift" ++ lib.optional isLinux "cpp-format";
                cpp.environmentIdentity = lib.optional isDarwin pkgs.local.rhino-sdk-cpp;
                variables = lib.optionalAttrs isDarwin { RHINO_SDK_CPP_ROOT = "${pkgs.local.rhino-sdk-cpp}"; };
              };

              rust = {
                requires = [ "native-build" ];
                rust = { };
                packages = [
                  pkgs.cargo-edit
                  pkgs.cargo-insta
                  pkgs.cargo-mutants
                  pkgs.cargo-shear
                  pkgs.local.cargo-nextest
                  pkgs.local.cargo-dylint
                  pkgs.sqlite
                ]
                ++ lib.optional isLinux pkgs.valgrind;
                variables = {
                  CLANG_PATH = lib.getExe' sysroot "clang";
                  DYLINT_HOME = "@cache@/dylint";
                  LIBCLANG_PATH = "${sysroot}/lib";
                }
                // lib.optionalAttrs isLinux { GUNGRAUN_RUNNER = "@cache@/gungraun/bin/gungraun-runner"; };
                setup = lib.optionalAttrs isLinux {
                  gungraun = ''
                    locked=$(cargo pkgid gungraun-runner)
                    cargo install --locked --root "''${GUNGRAUN_RUNNER%/bin/*}" "''${locked##*#}"
                  '';
                };
              };

              unreal = {
                requires = [ "native-build" ];
                cpp = { };
              };

              # --- [DOTNET]

              dotnet = {
                requires = [ "fonts" ];
                dotnet = lib.optionalAttrs isLinux {
                  sdk = pkgs.local.dotnet-sdk.override (previous: {
                    buildEnv =
                      args:
                      previous.buildEnv (
                        args
                        // {
                          postBuild = args.postBuild + ''
                            chmod u+w "$out/share/dotnet/dotnet"
                            ${lib.getExe pkgs.patchelf} --force-rpath --add-rpath ${
                              lib.makeLibraryPath [ pkgs.fontconfig ]
                            } "$out/share/dotnet/dotnet"
                          '';
                        }
                      );
                  });
                };
                packages = [
                  pkgs.local.yak
                  pkgs.local.svg_to_ico
                  pkgs.local.clangsharp
                  pkgs.resvg
                ];
                path = lib.optional isDarwin applications.rhino;
                variables = rec {
                  MonoWindowsForms = "${config.packages.mono-windows-forms}/System.Windows.Forms.dll";
                  NUGET_FALLBACK_PACKAGES = NUGET_LOCAL_SOURCE;
                  NUGET_LOCAL_SOURCE = "${config.packages.nuget-local}";
                  NX_DOTNET_REQUIRE_PROJECT_GRAPH = "true";
                  RhinoMacAssemblies = "${config.packages.rhino-mac-assemblies}";
                };
                setup = lib.optionalAttrs isDarwin {
                  workloads = ''
                    TMPDIR=$(mktemp -d)
                    export TMPDIR
                    trap 'rm -rf -- "$TMPDIR"' EXIT
                    dotnet workload install macos wasm-tools-net11 --from-rollback-file .config/dotnet/workloads.json \
                      --source https://api.nuget.org/v3/index.json \
                      --source https://pkgs.dev.azure.com/dnceng/public/_packaging/dotnet${lib.versions.major (builtins.head versions.dotnet)}/nuget/v3/index.json
                  '';
                };
              };

              dotnet-diagnostics = {
                packages = [
                  pkgs.local.dotnet-dump
                  pkgs.local.dotnet-counters
                  pkgs.local.dotnet-stack
                  pkgs.local.dotnet-trace
                  pkgs.local.ilspycmd
                ];
                variables = {
                  DOTNET_DbgEnableMiniDump = "1";
                  DOTNET_DbgMiniDumpName.command = "mkdir -p .artifacts/dotnet && printf %s @root@/.artifacts/dotnet/%e.dmp";
                  DOTNET_DbgMiniDumpType = "1";
                  DOTNET_EnableCrashReport = "1";
                };
              };

              # --- [APPLE]

              swift =
                let
                  inherit (config.devShells.default.languages.node.package) version;
                  release = "node-v${version}-darwin-arm64";
                  nodeSea =
                    pkgs.runCommand "node-sea-${version}"
                      {
                        src = pkgs.fetchurl {
                          url = "https://nodejs.org/dist/v${version}/${release}.tar.gz";
                          hash = "sha256-+vcg1/P4Ad3P5gQY1lNMJfrf2Pyrj8S1+E4rOQiwNbw=";
                        };
                      }
                      ''
                        mkdir -p "$out"
                        tar -xzf "$src" -C "$out" --strip-components=1 ${release}/bin/node
                      '';
                in
                {
                  requires = [ "base" ];
                  swift = { };
                  variables = {
                    NX_SWIFT_REQUIRE_PROJECT_GRAPH = "true";
                  }
                  // lib.optionalAttrs isDarwin { NODE_SEA_EXECUTABLE = "${nodeSea}/bin/node"; };
                };

              apple = {
                requires = [
                  "ts"
                  "cpp-llvm"
                  "swift"
                ];
                packages = lib.optionals isDarwin [
                  pkgs.local.swiftlint
                  pkgs.local.app-store-connect
                ];
              };

              # --- [PYTHON]

              python-tools = {
                requires = [ "native-build" ];
                packages = [
                  pkgs.local.ruff
                  pkgs.local.ty
                ];
              };

              python = {
                requires = [
                  "python-tools"
                  "fonts"
                ];
                python = pythonBuild // {
                  nativeLibs =
                    pythonBuild.nativeLibs
                    ++ [
                      pkgs.fontconfig
                      pkgs.icu78
                      pkgs.glib
                      pkgs.harfbuzz
                      pkgs.pango
                      pkgs.file
                      pkgs.pdal
                    ]
                    ++ lib.optionals isLinux [
                      pkgs.openblas
                      pkgs.openssl
                    ];
                };
                packages = lib.optional (isDarwin || linuxX64) pkgs.local.fontspector;
              };

              blender-ext.packages = [ pkgs.local.blender-ext ];

              blender = {
                requires = [
                  "python-tools"
                  "blender-ext"
                ];
                python = pythonBuild // {
                  project = blenderProject;
                };
                packages = lib.optional linuxX64 pkgs.local.blender-daily-linux;
                variables.BLENDER_BUILD_HASH =
                  if isDarwin then
                    {
                      command = ''
                        binary=$(type -P "''${BLENDER_BIN:-blender}") || binary=${lib.escapeShellArg applications.blender}
                        [[ -x ''${binary} && $("''${binary}" --version 2>/dev/null) =~ build[[:space:]]+hash:[[:space:]]*([[:alnum:]]+) ]] && printf '%s' "''${BASH_REMATCH[1]}"
                      '';
                    }
                  else
                    pkgs.local.blender-daily-linux.buildHash or null;
              };

              # --- [WEB]

              browser = {
                requires = [
                  "base"
                  "fonts"
                ];
                variables = {
                  PLAYWRIGHT_BROWSERS_PATH =
                    if isDarwin then
                      { command = ''printf %s "$HOME/Library/Caches/ms-playwright"''; }
                    else
                      "@cache@/ms-playwright";
                  PLAYWRIGHT_TRANSFORM_CACHE_DIR = "@root@/.cache/.build/playwright/transform";
                };
                setup = {
                  browsers = "playwright install chromium firefox";
                  playwright = [
                    "pnpm"
                    "browsers"
                  ];
                };
              };

              ts = {
                requires = [ "base" ];
                packages = [
                  pkgs.local.mq
                  pkgs.local.docker-client
                  pkgs.regctl
                  pkgs.dash
                  pkgs.zsh
                ];
              };

              # --- [DELIVERY]

              pulumi.packages = [ pkgs.local.pulumi ];

              deploy = {
                requires = [
                  "base"
                  "pulumi"
                ];
                packages = [
                  pkgs._1password-cli
                  pkgs.doppler
                ];
              };

              release = {
                requires = [
                  "python"
                  "blender-ext"
                  "dotnet"
                  "cpp"
                ];
                packages = lib.optional isDarwin pkgs.local.sparkle-tools;
              };

              publish.packages = [ pkgs.local.rclone ];

              # --- [DEBUGGING]

              debugging.variables.DERANG_DEV_SHELL = "debug";

              derang = {
                requires = [
                  "rust"
                  "dotnet"
                  "python"
                ];
                packages = [
                  pkgs.local.flakenv
                  pkgs.local.lldb
                  pkgs.local.codelldb
                  pkgs.local.dncdbg
                  pkgs.local.extendscript-debug
                  pkgs.vscode-js-debug
                ];
                variables = {
                  DERANG_DEV_SHELL = null;
                  EXTENDSCRIPT_DEBUG = "${pkgs.local.extendscript-debug}/share/extendscript-debug";
                };
              };
            };

            # --- [SHELLS]

            devEnvs.shells = {
              default = [
                "interactive"
                "lint"
                "java"
                "rust"
                "dotnet"
                "dotnet-diagnostics"
                "python"
                "blender-ext"
                "cpp"
                "cpp-format"
                "ts"
                "pulumi"
                "browser"
                "debugging"
              ]
              ++ lib.optional isDarwin "apple";
              debug = config.devEnvs.shells.default ++ [ "derang" ];
              blender = [
                "interactive"
                "blender"
              ];
              ci-release = [
                "release"
                "publish"
              ];
              metal = [
                "dotnet"
                "dotnet-diagnostics"
                "cpp"
                "apple"
              ];
              rhino = [
                "cpp-llvm"
                "dotnet"
                "dotnet-diagnostics"
              ]
              ++ lib.optional isDarwin "cpp";
            };

            # --- [PACKAGES]

            packages = {
              nuget-local = pkgs.symlinkJoin {
                name = "nuget-local";
                paths = [
                  pkgs.local.language-ext
                  pkgs.local.rhino-sdk-dotnet
                ];
              };
              mono-windows-forms = pkgs.runCommand "mono-windows-forms-${pkgs.mono.version}" { } ''
                install -D -m 444 -t "$out" ${pkgs.mono}/lib/mono/gac/System.Windows.Forms/*/System.Windows.Forms.dll
              '';
              rhino-mac-assemblies =
                let
                  inherit (lib.importJSON "${inputs.platform}/modules/packages/pins.json") rhino-mac;
                in
                pkgs.runCommand "rhino-mac-assemblies-${rhino-mac.version}" { nativeBuildInputs = [ pkgs._7zz ]; }
                  ''
                    7zz e -bso0 -o"$out" ${pkgs.fetchurl { inherit (rhino-mac) url hash; }} \
                      '*/Rhino ${lib.versions.major rhino-mac.version}.app/Contents/Frameworks/RhCore.framework/Versions/A/Resources/System.Drawing.Common.dll'
                  '';
              rustc-source = inputs.platform.lib.envs.fetchRustcSource pkgs {
                toolchain = ./rust-toolchain.toml;
                hash = "sha256-TSjsDysM35eCnMcddOQunzxeZDrGzdF+tYB1ZOmIdRE=";
              };
              inherit (pkgs) claude-code;
              carapace-exports = product ./libs/typescript/system/shell/programs/carapace.nix {
                specs = {
                  google = { };
                  redeploy = { };
                };
              };
              typography-data = product ./libs/typescript/typography/typesetting/typography-data.nix { };
            }
            // lib.optionalAttrs linuxX64 {
              harfbuzz = product ./libs/typescript/typography/harfbuzz/harfbuzz.nix { };
              icu4x = product ./libs/typescript/typography/icu/icu4x.nix { inherit (pkgs.local) icu4x-datagen; };
              page-validation = product ./libs/typescript/documents/pdf/page-validation.nix { };
            };

            # --- [WINDOWS_TOOLCHAIN]

            legacyPackages.windows-toolchain = {
              exact = {
                clangsharp = versions.ClangSharpPInvokeGenerator;
                inherit (versions)
                  dotnet
                  node
                  pnpm
                  resvg
                  svg_to_ico
                  uv
                  ;
              };
              channels = [
                "cmake"
                "llvm"
              ];
              folders = pkgs.linkFarm "windows-toolchain-folders" {
                inherit (config.devEnvs.slices.dotnet.variables)
                  NUGET_FALLBACK_PACKAGES
                  NUGET_LOCAL_SOURCE
                  RhinoMacAssemblies
                  ;
              };
            };
          };
      }
    );
}
