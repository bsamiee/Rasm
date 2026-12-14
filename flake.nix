{
  description = "Rasm polyglot engineering workspace and multi-OS CI devShells";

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
      };
    };
    flake-parts.follows = "platform/flake-parts";
    nixpkgs.follows = "platform/nixpkgs";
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
      let
        projectName = (lib.importJSON ./package.json).name;
      in
      {
        imports = [ inputs.platform.flakeModules.default ];

        devEnvs = {
          repository = "Rasm";
          routes.blender = [ "libs/python/blender" ];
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
            inherit (config.devShells.default.languages) node;
            blenderNative = [
              pkgs.hdf5_2
              llvm.openmp
            ];
            cppLlvmPackages = [
              sysroot
              (lib.getBin llvm.llvm)
              pkgs.sqlite
            ];
            build = {
              variables.HDF5_DIR = "@native@";
            }
            // lib.optionalAttrs isDarwin { compiler = llvm.stdenv.cc; };
            nodeSea =
              let
                release = "node-v${node.package.version}-darwin-arm64";
              in
              pkgs.runCommand "node-sea-${node.package.version}"
                {
                  src = pkgs.fetchurl {
                    url = "https://nodejs.org/dist/v${node.package.version}/${release}.tar.gz";
                    hash = "sha256-bNsLthl+YdRWthYeJZxf5TTD71Fvu7miTrhqWboTLiA=";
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
                  CACHE_DIR = "@root@/.cache";
                  CLOUDFLARE_DEV_REGISTRY_PATH = "@root@/.cache/cloudflare/registry";
                  FOUNDRY_OUTPUT_DIR = "@root@/.artifacts/foundry";
                  FOUNDRY_CACHE_DIR = "@root@/.cache/foundry";
                  HK_CACHE_DIR = "@root@/.cache/hk";
                  HYPOTHESIS_STORAGE_DIRECTORY = "@root@/.cache/hypothesis";
                  NODE_COMPILE_CACHE = "@root@/.cache/node";
                  PNPM_CONFIG_STORE_DIR = "@root@/.cache/pnpm/store";
                  RUFF_CACHE_DIR = "@root@/.cache/ruff";
                  RYL_SCHEMA_ALLOWED_ORIGINS = "https://www.schemastore.org";
                  RYL_SCHEMA_CACHE_DIR = "@root@/.cache/ryl/schemas";
                  SE_CACHE_PATH = "@root@/.cache/selenium";
                  TOMBI_CACHE_HOME = "@root@/.cache/tombi";
                  UV_CACHE_DIR = "@root@/.cache/uv/cache";
                  BUILDX_EXPERIMENTAL = "1";
                  CF_QUIET = "1";
                  CTX7_TELEMETRY_DISABLED = "1";
                  NX_DB_NAME = projectName;
                  NX_ISOLATE_PLUGINS = "false";
                  NX_PARALLEL = "75%";
                  SHELLCHECK_OPTS = "--enable=all --exclude=SC2249 --external-sources --shell=bash";
                  SWIFT_BACKTRACE = "enable=yes,interactive=no,warnings=suppressed";
                }
                // lib.optionalAttrs isDarwin {
                  AFTER_EFFECTS_REFERENCE = "${inputs.aftereffects-reference}/src/pages/after-effects-api";
                };
              };

              interactive.packages = [
                pkgs.yq-go
                pkgs.sd
                pkgs.git-lfs
                pkgs.gh-token
              ]
              ++ lib.optional isDarwin pkgs.local.metal-analyzer;

              lint = {
                requires = [ "base" ];
                packages = [
                  pkgs.local.jscpd
                  pkgs.local.oxfmt
                  pkgs.local.ryl
                  pkgs.editorconfig-checker
                  pkgs.jactionlint
                  (pkgs.local.powershell.withModules (m: [ m.PSScriptAnalyzer ]))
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
                  GHIDRA_JAVA_OPTIONS = "-Dapplication.cachedir=@root@/.cache/ghidra/cache -Dapplication.tempdir=@root@/.cache/ghidra/tmp";
                  GHIDRA_PROJECT_DIR.command = ''printf '%s/%s/ghidra/projects' "''${XDG_CACHE_HOME:-$HOME/.cache}" ${projectName}'';
                  JAVAC_PLUGINS = pkgs.local.javac-plugins.classpath;
                };
              };

              native-build = {
                requires = [ "base" ];
                cpp.vcpkg = false;
                variables = lib.optionalAttrs isDarwin {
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
                ];
                variables = {
                  DYLINT_HOME = "@root@/.cache/dylint";
                  LIBCLANG_PATH = "${llvm.libclang.lib}/lib";
                  PKG_CONFIG_PATH = lib.makeSearchPathOutput "dev" "lib/pkgconfig" (
                    [ pkgs.proj ] ++ lib.optional isLinux pkgs.openblasCompat
                  );
                };
              };

              cpp-llvm = {
                requires = [ "native-build" ];
                cpp = {
                  vcpkg = false;
                  environmentPackages = cppLlvmPackages;
                };
                packages = cppLlvmPackages;
                variables.CLANG_NO_DEFAULT_CONFIG = "1";
              };
              cpp-format = {
                cpp = {
                  vcpkg = false;
                  environmentPackages = [ pkgs.local.clang-tools ];
                };
                packages = [
                  pkgs.gersemi
                  pkgs.local.clang-tools
                ];
                variables.CATCH2_CMAKE = "${pkgs.catch2_3.src}/extras/Catch.cmake";
              };
              cpp = {
                requires = [
                  "cpp-llvm"
                ]
                ++ lib.optional isDarwin "swift"
                ++ lib.optional isLinux "cpp-format";
                cpp.environmentPackages = lib.optional isDarwin pkgs.local.rhino-sdk-cpp;
                packages = lib.optional isDarwin pkgs.local.rhino-sdk-cpp;
                variables = lib.optionalAttrs isDarwin { RHINO_SDK_CPP_ROOT = "${pkgs.local.rhino-sdk-cpp}"; };
              };

              dotnet-crash = {
                variables = {
                  DOTNET_DbgEnableMiniDump = "1";
                  DOTNET_DbgMiniDumpType = "1";
                  DOTNET_EnableCrashReport = "1";
                  DOTNET_DbgMiniDumpName.command = "mkdir -p .artifacts/dotnet && printf %s @root@/.artifacts/dotnet/%e-%p.dmp";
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
                path = lib.optional isDarwin "/Applications/Rhino ${lib.versions.major pkgs.local.rhino-sdk-cpp.version}.app/Contents/Resources/bin";
                variables = {
                  MonoGac = "${pkgs.mono}/lib/mono/gac";
                  NX_DOTNET_REQUIRE_PROJECT_GRAPH = "true";
                  ROSLYN_CACHE_PATH = "@root@/.cache/roslyn";
                }
                // lib.optionalAttrs isLinux {
                  LD_LIBRARY_PATH = lib.makeLibraryPath [ pkgs.fontconfig ];
                };
                setup = lib.optionalAttrs isDarwin {
                  workloads = ''
                    dotnet workload install macos wasm-tools-net11 --from-rollback-file .config/dotnet/workloads.json \
                      --source https://api.nuget.org/v3/index.json \
                      --source https://pkgs.dev.azure.com/dnceng/public/_packaging/dotnet${lib.versions.major (builtins.head versions.dotnet)}/nuget/v3/index.json
                  '';
                };
              };
              swift = {
                requires = [ "base" ];
                swift = { };
                variables = {
                  NX_SWIFT_REQUIRE_PROJECT_GRAPH = "true";
                  TEST_RUNNER_SWIFT_BACKTRACE = "enable=yes,interactive=no";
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
                  pkgs.swiftlint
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
                # Build scripts declare the workspace range, which Blender's own Python precedes
                packages = [
                  (pkgs.linkFarm "python${pkgs.python315.pythonVersion}" {
                    "bin/python${pkgs.python315.pythonVersion}" = lib.getExe pkgs.python315;
                  })
                ];
                # Mesa's CPU drivers render where a machine has no GPU
                variables =
                  lib.optionalAttrs linuxX64 {
                    VK_ADD_DRIVER_FILES = "${pkgs.mesa}/share/vulkan/icd.d/lvp_icd.x86_64.json";
                    __EGL_VENDOR_LIBRARY_DIRS = "/etc/glvnd/egl_vendor.d:/usr/share/glvnd/egl_vendor.d:/run/opengl-driver/share/glvnd/egl_vendor.d:${pkgs.mesa}/share/glvnd/egl_vendor.d";
                  }
                  // {
                    BLENDER_BUILD_HASH =
                      {
                        true.command = ''
                          binary=$(command -v "''${BLENDER_BIN:-blender}") || binary=/Applications/Blender.app/Contents/MacOS/Blender
                          [[ -x "$binary" ]] && version=$("$binary" --version 2>/dev/null) && [[ "$version" =~ build[[:space:]]+hash:[[:space:]]*([[:alnum:]]+) ]] && printf '%s' "''${BASH_REMATCH[1]}" || true
                        '';
                      }
                      .${lib.boolToString isDarwin} or (pkgs.local.blender-daily-linux.buildHash or null);
                  };
              };

              wasm = {
                requires = [
                  "base"
                  "rust-src"
                ];
                packages = [
                  pkgs.coreutils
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
                variables = {
                  PLAYWRIGHT_BROWSERS_PATH = "@root@/.cache/playwright/browsers";
                  PLAYWRIGHT_TRANSFORM_CACHE_DIR = "@root@/.cache/playwright/transform";
                };
                setup = {
                  browsers = "pnpm exec playwright install";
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
                  "pulumi"
                ];
                packages = [
                  # @rasm/shell codegen reads completions from carapace
                  pkgs.carapace
                  pkgs.local.mq
                  pkgs.claude-code
                  pkgs.local.docker-client
                  pkgs.regctl
                  pkgs.openssh
                  pkgs.zsh
                ];
              };
              deploy = {
                requires = [
                  "base"
                  "pulumi"
                  "wasm"
                ];
                packages = [ pkgs.doppler ];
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
                ];
                packages = [
                  pkgs.local.rclone
                  pkgs.claude-code
                ]
                ++ lib.optional isDarwin pkgs.local.sparkle-tools;
              };
            };

            # --- [SHELLS]

            devEnvs.shells = {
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
              rustc-source = inputs.platform.lib.envs.fetchRustcSource pkgs {
                toolchain = ./rust-toolchain.toml;
                hash = "sha256-z2lW9nSBYwm0ojVueBMXi1/Ax+40asRa4AkkB/46he4=";
              };
            };

            legacyPackages = {
              windows-toolchain = {
                inherit (versions)
                  cmake
                  llvm
                  node
                  pnpm
                  resvg
                  svg_to_ico
                  uv
                  ;
                clangsharp = versions.ClangSharpPInvokeGenerator;
                dotnet = lib.tail versions.dotnet;
              };
              windows-ci = {
                inherit (versions) dotnet-dump;
                clangsharp-patch = lib.concatMapStrings builtins.readFile pkgs.local.clangsharp.patches;
              };
            };
          };
      }
    );
}
