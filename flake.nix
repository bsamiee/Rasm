{
  description = "Rasm polyglot engineering workspace and delivery devShells";

  # --- [INPUTS] -------------------------------------------------------------------------

  inputs = {
    platform = {
      url = "github:bsamiee/Parametric_Forge";
      inputs = {
        nix-darwin.follows = "";
        home-manager.follows = "";
        nix-index-database.follows = "";
        disko.follows = "";
        llm-agents.follows = "";
        nixos-apple-silicon.follows = "";
        nixos-wsl.follows = "";
        opnix.follows = "";
      };
    };
    flake-parts.follows = "platform/flake-parts";
    nixpkgs.follows = "platform/nixpkgs";
    openpbr-bsdf = {
      url = "github:adobe/openpbr-bsdf";
      flake = false;
    };
    aftereffects-reference = {
      url = "github:AdobeDocs/uxp-after-effects";
      flake = false;
    };
  };

  # --- [OUTPUTS] ------------------------------------------------------------------------

  outputs =
    inputs:
    inputs.flake-parts.lib.mkFlake { inherit inputs; } (
      { lib, ... }:
      {
        imports = [ inputs.platform.flakeModules.default ];

        devEnvs = {
          repository = "Rasm";
          routes.blender = [ "libs/python/blender" ];
          watch = [ ./Cargo.lock ];
          grammars = ./tools/ast-grep/grammars;
        };

        perSystem =
          { config, pkgs, ... }:
          let
            inherit (pkgs.stdenv.hostPlatform) isDarwin isLinux;
            linuxX64 = isLinux && pkgs.stdenv.hostPlatform.isx86_64;
            sysroot = pkgs.local.llvm23-sysroot;
            llvm = sysroot.llvmPackages;
            javaJdk = pkgs.jdk25;
            inherit (config.devShells.default) versions;
            inherit (inputs.platform.lib.inventory) applications;
            inherit (config.devShells.default.languages) node;
            blenderNative = [
              pkgs.hdf5_2
              llvm.openmp
            ];
            openpbr = pkgs.writeTextDir "lib/pkgconfig/openpbr-bsdf.pc" ''
              Name: OpenPBR BSDF
              Description: Adobe OpenPBR reference shading headers
              Version: ${inputs.openpbr-bsdf.shortRev}
              Cflags: -I${inputs.openpbr-bsdf}
            '';
            cppLlvmPackages = [
              sysroot
              (lib.getBin llvm.llvm)
              pkgs.sqlite
            ];
            build = {
              variables.HDF5_DIR = "@native@";
            }
            // lib.optionalAttrs isDarwin { compiler = llvm.stdenv.cc; };
            gungraunRunner =
              let
                locked =
                  lib.findFirst (crate: crate.name == "gungraun-runner") null
                    (lib.importTOML ./Cargo.lock).package;
              in
              pkgs.rustPlatform.buildRustPackage (finalAttrs: {
                pname = locked.name;
                inherit (locked) version;
                src = pkgs.fetchCrate {
                  inherit (finalAttrs) pname version;
                  unpack = false;
                  sha256 = locked.checksum;
                };
                cargoHash = "sha256-mIQjRNBRddKMwPMpFZyIWX+wYDWxQK0eHnXoFaHG/H0=";
                doCheck = false;
              });
            nodeSea =
              let
                release = "node-v${node.package.version}-darwin-arm64";
              in
              pkgs.runCommand "node-sea-${node.package.version}"
                {
                  src = pkgs.fetchurl {
                    url = "https://nodejs.org/dist/v${node.package.version}/${release}.tar.gz";
                    hash = "sha256-+vcg1/P4Ad3P5gQY1lNMJfrf2Pyrj8S1+E4rOQiwNbw=";
                  };
                }
                ''
                  mkdir -p "$out"
                  tar -xzf "$src" -C "$out" --strip-components=1 ${release}/bin/node
                '';
          in
          {

            # --- [SLICES]

            devEnvs.slices = {
              base = {
                node = { };
                setup.assets = ''
                  target=../Rasm-Assets
                  [[ -d $target ]] || target="$(git rev-parse --path-format=absolute --git-common-dir)/../../Rasm-Assets"
                  [[ -e assets || -L assets || ! -d $target ]] || ln -s -- "$target" assets
                '';
                packages = [
                  pkgs.local.uv
                  pkgs.bash
                  pkgs.jq
                  pkgs.ripgrep
                  pkgs.fd
                  pkgs.ast-grep
                  pkgs.gh
                ];
                variables = {
                  ARTIFACTS_DIR = "@root@/.artifacts";
                  CLOUDFLARE_DEV_REGISTRY_PATH = "@root@/.cache/.build/cloudflare/registry";
                  DPRINT_CACHE_DIR = "@cache@/dprint";
                  DPRINT_NODE_MODULES_CACHE = "0";
                  FOUNDRY_OUTPUT_DIR = "@root@/.artifacts/foundry";
                  FOUNDRY_CACHE_DIR = "@root@/.cache/.build/foundry";
                  HK_CACHE_DIR = "@root@/.cache/.build/hk";
                  HYPOTHESIS_STORAGE_DIRECTORY = "@root@/.cache/.build/hypothesis";
                  RYL_SCHEMA_ALLOWED_ORIGINS = "https://www.schemastore.org";
                  RYL_SCHEMA_CACHE_DIR = "@cache@/ryl/schemas";
                  TOMBI_CACHE_HOME = "@cache@/tombi";
                  UV_CACHE_DIR = "@cache@/uv-abi";
                  BUILDX_EXPERIMENTAL = "1";
                  CF_QUIET = "1";
                  NX_ISOLATE_PLUGINS = "false";
                  SHELLCHECK_OPTS = "--enable=all --exclude=SC2249 --external-sources --shell=bash";
                  SWIFT_BACKTRACE = "enable=yes,interactive=no,warnings=suppressed";
                }
                // lib.optionalAttrs isDarwin {
                  AFTER_EFFECTS_REFERENCE = "${inputs.aftereffects-reference}/src/pages/after-effects-api";
                };
              };

              interactive = {
                packages = [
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
                  pkgs.local.ryl
                  pkgs.editorconfig-checker
                  pkgs.jactionlint
                  pkgs.gh-actions-lock
                  pkgs.rsync
                  pkgs.nixfmt
                  pkgs.shellcheck
                  pkgs.shfmt
                  pkgs.local.tombi
                  pkgs.tree-sitter
                ];
              };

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

              native-build = {
                requires = [ "base" ];
                cpp.vcpkg = false;
                compilerCache = { };
                variables = {
                  PKG_CONFIG_PATH = lib.makeSearchPathOutput "dev" "lib/pkgconfig" (
                    [ pkgs.proj ] ++ lib.optional isLinux pkgs.openblasCompat ++ lib.optional isDarwin openpbr
                  );
                }
                // lib.optionalAttrs isDarwin {
                  XCODE_XCCONFIG_FILE = "@root@/.config/xcode/xcode.xcconfig";
                };
              };
              rust-src.rust.components = [ "rust-src" ];
              rust = {
                requires = [ "native-build" ];
                rust.aliases.stable.channel = "stable";
                packages = [
                  pkgs.cargo-edit
                  pkgs.cargo-insta
                  pkgs.cargo-mutants
                  pkgs.cargo-shear
                  pkgs.local.cargo-nextest
                  pkgs.local.cargo-dylint
                  pkgs.sqlite
                ]
                ++ lib.optionals isLinux [
                  pkgs.valgrind
                  gungraunRunner
                ];
                variables = {
                  DYLINT_HOME = "@cache@/dylint";
                  CLANG_PATH = lib.getExe' sysroot "clang";
                  LIBCLANG_PATH = "${sysroot}/lib";
                };
              };

              cpp-llvm = {
                requires = [ "native-build" ];
                cpp = {
                  vcpkg = false;
                  environmentPackages = cppLlvmPackages;
                };
                variables.CLANG_NO_DEFAULT_CONFIG = "1";
              };
              cpp-format = {
                cpp = {
                  vcpkg = false;
                  environmentPackages = [ pkgs.local.clang-tools ];
                };
                packages = [ pkgs.gersemi ];
                variables.CATCH2_CMAKE = "${pkgs.catch2_3.src}/extras/Catch.cmake";
              };
              cpp = {
                requires = [
                  "cpp-llvm"
                ]
                ++ lib.optional isDarwin "swift"
                ++ lib.optional isLinux "cpp-format";
                cpp.environmentIdentity = lib.optional isDarwin pkgs.local.rhino-sdk-cpp;
                variables = lib.optionalAttrs isDarwin { RHINO_SDK_CPP_ROOT = "${pkgs.local.rhino-sdk-cpp}"; };
              };

              dotnet-crash = {
                variables = {
                  DOTNET_DbgEnableMiniDump = "1";
                  DOTNET_DbgMiniDumpType = "1";
                  DOTNET_EnableCrashReport = "1";
                  DOTNET_DbgMiniDumpName.command = "mkdir -p .artifacts/dotnet && printf %s @root@/.artifacts/dotnet/%e.dmp";
                };
              };
              dotnet = {
                dotnet = { };
                packages = [
                  pkgs.local.yak
                  pkgs.local.svg_to_ico
                  pkgs.local.clangsharp
                  pkgs.resvg
                  pkgs.local.dotnet-dump
                  pkgs.local.dotnet-counters
                  pkgs.local.dotnet-stack
                  pkgs.local.dotnet-trace
                  pkgs.local.ilspycmd
                ];
                path = lib.optional isDarwin "${applications.rhino.path}/Contents/Resources/bin";
                variables = {
                  MonoGac = "${pkgs.mono}/lib/mono/gac";
                  NX_DOTNET_REQUIRE_PROJECT_GRAPH = "true";
                  NUGET_LOCAL_SOURCE = "${config.packages.nuget-local}";
                  NUGET_FALLBACK_PACKAGES = "${config.packages.nuget-local}";
                }
                // lib.optionalAttrs isLinux {
                  LD_LIBRARY_PATH = lib.makeLibraryPath [ pkgs.fontconfig ];
                };
                setup = lib.optionalAttrs isDarwin {
                  workloads = ''
                    TMPDIR=$(mktemp -d)
                    export TMPDIR
                    trap 'rm -rf -- "$TMPDIR"' EXIT
                    dotnet workload install macos wasm-tools-net11 --from-rollback-file .config/dotnet/workloads.json \
                      --source https://api.nuget.org/v3/index.json \
                      --source https://pkgs.dev.azure.com/dnceng/public/_packaging/dotnet${lib.versions.major (builtins.head versions.dotnet)}/nuget/v3/index.json
                    dotnet workload clean
                  '';
                };
              };
              swift = {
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
                  "wasm"
                  "cpp-llvm"
                  "swift"
                ];
                packages = lib.optionals isDarwin [
                  pkgs.local.swiftlint
                  pkgs.local.app-store-connect
                  pkgs.local.sparkle-tools
                ];
              };

              unreal.requires = [ "native-build" ];

              python-min.python = {
                sync = false;
                nativeLibs = lib.optional isLinux pkgs.stdenv.cc.cc;
              };
              python-tools = {
                requires = [ "native-build" ];
                packages = [
                  pkgs.local.ruff
                  pkgs.local.ty
                  pkgs.local.blender-ext
                ]
                ++ lib.optional linuxX64 pkgs.local.blender-daily-linux;
              };
              python = {
                requires = [ "python-tools" ];
                python = build // {
                  nativeLibs =
                    blenderNative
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
                variables.FONTCONFIG_FILE = "${pkgs.fontconfig.out}/etc/fonts/fonts.conf";
              };
              blender = {
                requires = [ "python-tools" ];
                python = build // {
                  project = "libs/python/blender";
                  nativeLibs = blenderNative;
                };
                variables.BLENDER_BUILD_HASH =
                  {
                    true.command = ''
                      binary=$(type -P "''${BLENDER_BIN:-blender}") || binary=${lib.escapeShellArg "${applications.blender.path}/Contents/MacOS/Blender"}
                      [[ -x ''${binary} && $("''${binary}" --version 2>/dev/null) =~ build[[:space:]]+hash:[[:space:]]*([[:alnum:]]+) ]] && printf '%s' "''${BASH_REMATCH[1]}"
                    '';
                  }
                  .${lib.boolToString isDarwin} or (pkgs.local.blender-daily-linux.buildHash or null);
              };

              wasm = {
                requires = [
                  "base"
                  "rust-src"
                ];
                packages = [
                  pkgs.coreutils
                  pkgs.sd
                  pkgs.local.icu4x-datagen
                  (pkgs.emscripten.override {
                    jre = javaJdk;
                    binaryen = pkgs.binaryen.overrideAttrs (
                      final: previous: {
                        version = "132";
                        src = previous.src.override {
                          rev = "version_${final.version}";
                          hash = "sha256-di/M4QidDwa1doomy79yfN7chCng9VcDB2KgmaEunDc=";
                        };
                      }
                    );
                  })
                ];
              };
              browser = {
                requires = [ "wasm" ];
                variables.PLAYWRIGHT_TRANSFORM_CACHE_DIR = "@root@/.cache/.build/playwright/transform";
                setup = {
                  browsers = "pnpm exec playwright install chromium firefox";
                  playwright = [
                    "pnpm"
                    "browsers"
                  ];
                };
              };
              pulumi.packages = [ pkgs.local.pulumi ];
              ts = {
                requires = [
                  "base"
                  "codegen"
                  "pulumi"
                ];
                packages = [
                  pkgs.local.mq
                  pkgs.local.docker-client
                  pkgs.regctl
                  pkgs.openssh
                  pkgs.zsh
                ];
              };
              codegen.packages = lib.optionals isLinux [
                pkgs.carapace
                pkgs.claude-code
              ];
              deploy = {
                requires = [
                  "base"
                  "pulumi"
                  "wasm"
                ];
                packages = [
                  pkgs._1password-cli
                  pkgs.doppler
                ];
              };

              derang = {
                requires = [
                  "rust"
                  "dotnet"
                  "python-min"
                ];
                packages = [
                  pkgs.local.flakenv
                  pkgs.local.lldb
                  pkgs.local.codelldb
                  pkgs.local.dncdbg
                  pkgs.local.extendscript-debug
                  pkgs.vscode-js-debug
                ];
                variables.EXTENDSCRIPT_DEBUG = "${pkgs.local.extendscript-debug}/share/extendscript-debug";
              };
              release = {
                requires = [
                  "python"
                  "dotnet"
                  "cpp"
                  "codegen"
                ];
                packages = lib.optional isDarwin pkgs.local.sparkle-tools;
              };
              publish.packages = [ pkgs.local.rclone ];
            };

            # --- [SHELLS]

            devEnvs.shells = {
              ci-release = [
                "release"
                "publish"
              ];
              default = [
                "interactive"
                "lint"
                "java"
                "dotnet-crash"
                "cpp-format"
                "derang"
                "ts"
                "browser"
                "release"
              ]
              ++ lib.optional isDarwin "apple";
              blender = [
                "interactive"
                "blender"
              ];
              rhino = [
                "cpp-llvm"
                "dotnet"
                "dotnet-crash"
              ]
              ++ lib.optional isDarwin "cpp";
              metal = [
                "dotnet"
                "dotnet-crash"
                "cpp"
                "apple"
              ];
            };

            # --- [OUTPUTS]

            packages = {
              inherit (pkgs.local) hk;
              nuget-local = pkgs.symlinkJoin {
                name = "nuget-local";
                paths = [
                  pkgs.local.language-ext
                  pkgs.local.rhino-sdk-dotnet
                ];
              };
              rustc-source = inputs.platform.lib.envs.fetchRustcSource pkgs {
                toolchain = ./rust-toolchain.toml;
                hash = "sha256-z2lW9nSBYwm0ojVueBMXi1/Ax+40asRa4AkkB/46he4=";
              };
            };

            legacyPackages.windows-toolchain = {
              exact = {
                inherit (versions)
                  cmake
                  dotnet
                  node
                  pnpm
                  resvg
                  svg_to_ico
                  uv
                  ;
                clangsharp = versions.ClangSharpPInvokeGenerator;
              };
              channels = [ "llvm" ];
            };
          };
      }
    );
}
