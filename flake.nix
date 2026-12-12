{
  description = "Rasm polyglot engineering workspace and multi-OS CI devShells";

  inputs = {
    forge = {
      url = "github:bsamiee/Parametric_Forge";
      inputs = {
        nix-darwin.follows = "";
        home-manager.follows = "";
        nix-index-database.follows = "";
        disko.follows = "";
        deploy-rs.follows = "";
        niks3.follows = "";
        llm-agents.follows = "";
      };
    };
    nixpkgs.follows = "forge/nixpkgs";
    flake-parts.follows = "forge/flake-parts";
    aftereffects-reference = {
      url = "github:AdobeDocs/uxp-after-effects";
      flake = false;
    };
  };

  outputs =
    inputs@{
      flake-parts,
      forge,
      nixpkgs,
      ...
    }:
    let
      inherit (nixpkgs) lib;

      # --- [INPUTS] -----------------------------------------------------------------------

      relative = path: lib.removePrefix "${toString ./.}/" (toString path);
      rustManifest = ./rust-toolchain.toml;
      minimalRust = {
        inherit ((lib.importTOML rustManifest).toolchain) channel;
        profile = "minimal";
      };
      rustWatch.watchFiles = [ (relative rustManifest) ];
      rustcSrcHash = "sha256-z2lW9nSBYwm0ojVueBMXi1/Ax+40asRa4AkkB/46he4=";
      blenderLock = ./libs/python/blender/uv.lock;
      blenderManifest = dirOf blenderLock + "/pyproject.toml";
      blenderRoot = relative (dirOf blenderLock);
      blenderWorkspace = lib.importTOML blenderLock;
      blenderMembers = map (
        { source, ... }:
        relative (dirOf blenderLock + "/${source.editable or source.directory or source.virtual}")
      ) (lib.filter (pkg: lib.elem pkg.name blenderWorkspace.manifest.members) blenderWorkspace.package);
      projectName = (lib.importJSON ./package.json).name;
      systems = [
        "aarch64-darwin"
        "aarch64-linux"
        "x86_64-linux"
      ];
      darwinSystems = lib.filter (system: (lib.systems.elaborate system).isDarwin) systems;
      rhinoMajor = lib.head (
        builtins.match ".*<RhinoSdkLine>\\[([0-9]+)\\..*" (builtins.readFile ./Directory.Build.props)
      );
      macosxDeploymentTarget = lib.head (
        builtins.match ".*MACOSX_DEPLOYMENT_TARGET[[:space:]]*=[[:space:]]*([^[:space:]]+).*" (
          builtins.readFile ./.config/xcode/xcode.xcconfig
        )
      );
    in
    flake-parts.lib.mkFlake { inherit inputs; } {
      inherit systems;
      imports = [ forge.flakeModules.default ];

      # --- [ROUTES] -----------------------------------------------------------------------

      devEnvs = {
        routes = {
          blender = blenderMembers;
          default = [ "." ];
        };
        routeWatches = [
          (relative blenderLock)
          "package.json"
        ];
      };

      perSystem =
        {
          config,
          pkgs,
          system,
          ...
        }:
        let
          inherit (pkgs.stdenv.hostPlatform) isDarwin isLinux;

          # --- [TOOLS] ----------------------------------------------------------------------

          dotnetSdk = pkgs.local.dotnet-sdk;
          llvm = pkgs.llvmPackages_23;
          linuxX64 = isLinux && pkgs.stdenv.hostPlatform.isx86_64;
          macosSdk = "/usr/bin/env -u SDKROOT /usr/bin/xcrun --sdk macosx --show-sdk-path";
          nodeShell = [
            "workspace"
            "node"
            "base"
          ];
          nativeShell = nodeShell ++ [
            "native-build"
            "cpp-llvm"
            "rust-min"
          ];
          browserStack = [
            "rust-src"
            "wasm"
          ];
          pythonStack = [
            "rust-min"
            "native-build"
            "python-tools"
          ];
          dotnetStack = [
            "dotnet"
            "dotnet-crash"
          ];
          linuxAndDarwin = lib.mapAttrs' (lane: slices: lib.nameValuePair "ci-${lane}" slices);
          darwin = slices: {
            inherit slices;
            systems = darwinSystems;
          };
          ciShells =
            linuxAndDarwin (
              (lib.mapAttrs (_: slices: [ "workspace" ] ++ slices) {
                actions = [ "actions" ];
                advisories = [
                  "rust-min"
                  "advisories"
                ];
                java = [ "java" ];
              })
              // (lib.mapAttrs (_: slices: nodeShell ++ slices) {
                blender = pythonStack ++ [ "blender" ];
                browser = browserStack ++ [ "browser" ];
                derang = [
                  "rust"
                  "dotnet"
                  "python-min"
                  "derang"
                ];
                python = pythonStack ++ [ "python" ];
                rust = [ "rust" ];
                ts = browserStack ++ [ "ts" ];
                unreal = [
                  "rust-min"
                  "unreal"
                ];
              })
              // {
                cpp = nativeShell ++ [ "cpp" ];
                deploy = [
                  "workspace"
                  "node"
                  "rust-min"
                  "deploy"
                ];
                dotnet = nativeShell ++ dotnetStack;
                lint = [
                  "workspace"
                  "node"
                  "lint"
                ];
                release = nativeShell ++ [
                  "python"
                  "dotnet"
                  "cpp"
                  "release"
                ];
              }
            )
            // {
              ci-apple = darwin (nodeShell ++ browserStack ++ [ "cpp-llvm" "apple" ]);
              ci-dotnet-macos = darwin (nativeShell ++ dotnetStack ++ [ "cpp" ]);
            };
          blenderNative = with pkgs; [
            hdf5_2
            llvmPackages_23.openmp
          ];
          interpreters = with pkgs; [
            python315
            python313
          ];
          pythonForManifest =
            manifest:
            forge.lib.envs.selectPython (lib.importTOML manifest).project.requires-python interpreters;
          python = pythonForManifest ./pyproject.toml;
          blenderPython = pythonForManifest blenderManifest;
          pythonEnv = primary: uvOptions: {
            inherit primary;
            secondary = lib.remove primary interpreters;
            uv = {
              package = pkgs.local.uv;
              cacheDir = "${cache}/uv";
            }
            // lib.optionalAttrs isDarwin {
              compiler = llvm.stdenv.cc;
              sdk = pkgs.apple-sdk_27.sdkroot;
              deploymentTarget = macosxDeploymentTarget;
            }
            // uvOptions;
          };
          cache = "@root@/.cache";
          artifacts = "@root@/.artifacts";
          colimaHome = "${cache}/colima";
          # --- [RUST_SOURCE] ----------------------------------------------------------------

          rustcSrc = forge.lib.envs.fetchRustcSource pkgs {
            date = lib.removePrefix "nightly-" minimalRust.channel;
            hash = rustcSrcHash;
          };

          # --- [GRAMMARS] -------------------------------------------------------------------

          grammarNames = [
            "python"
            "rust"
          ];
          grammarFor = name: ./tools/ast-grep/grammars + "/${name}.js";
          grammars = forge.lib.envs.mkTreeSitterGrammars pkgs {
            prebuilt = lib.genAttrs [ "swift" "c-sharp" "tsx" ] (
              name: pkgs.tree-sitter-grammars."tree-sitter-${name}"
            );
            custom = lib.genAttrs grammarNames (name: {
              grammarJs = grammarFor name;
            });
          };

          # --- [CPP] ------------------------------------------------------------------------

          nativeBuild = with pkgs; [
            cmake
            ninja
            pkgconf
          ];
          cppLlvm = with pkgs; [
            local.llvm23-sysroot
            sqlite
          ];
          cppTools = [ pkgs.local.vcpkg ] ++ lib.optional isDarwin pkgs.local.rhino-sdk-cpp;
          cppEnvId =
            let
              id = builtins.hashString "sha256" (
                builtins.toJSON {
                  tools = map toString (nativeBuild ++ cppLlvm ++ cppTools);
                  inherit macosxDeploymentTarget;
                }
              );
            in
            if isDarwin then
              {
                command = ''
                  sdk=$(${macosSdk} 2>/dev/null) || sdk=
                  release="''${sdk%/Developer/*}/version.plist"
                  printf '%s:%s' ${lib.escapeShellArg id} "''${sdk}"
                  if [[ -n ''${sdk} && -r ''${release} ]]; then
                    digest=$(${lib.getExe' pkgs.coreutils "sha256sum"} < "''${release}") || exit "$?"
                    printf ':%s' "''${digest%% *}"
                  fi
                '';
              }
            else
              id;
          vcpkgState = "${cache}/vcpkg";
          vcpkgManifest = lib.importJSON ./vcpkg.json;
          ports =
            lib.filesystem.listFilesRecursive ./.config/cmake/ports
            |> lib.filter (file: baseNameOf (toString file) == "vcpkg.json");
          vcpkgPackages = lib.unique (
            map (port: port.name or port) vcpkgManifest.features.catch2.dependencies
            ++ lib.concatMap (
              file:
              let
                manifest = lib.importJSON file;
                deps =
                  (manifest.dependencies or [ ])
                  ++ lib.concatMap (feature: feature.dependencies or [ ]) (lib.attrValues (manifest.features or { }));
              in
              map (port: port.name) (lib.filter (port: builtins.isAttrs port && (port.host or false)) deps)
            ) ports
          );
        in
        {
          _module.args.pkgs = import nixpkgs {
            inherit system;
            overlays = [ forge.overlays.default ];
            config.allowUnfree = true;
          };

          # Check Nix files cleanly under checks.treefmt without scanning unrelated monorepo files (hk owns repo formatting)
          treefmtConfig.checkSrc = lib.fileset.toSource {
            root = ./.;
            fileset = ./flake.nix;
          };

          # --- [SLICES] -------------------------------------------------------------------

          devEnvs = {
            slices = {
              workspace = {
                watchFiles = [
                  "Directory.Build.props"
                  ".config/xcode/xcode.xcconfig"
                ];
                variables = {
                  ARTIFACTS_DIR = artifacts;
                  CACHE_DIR = cache;
                  CLOUDFLARE_DEV_REGISTRY_PATH = "${cache}/cloudflare/registry";
                  DOTNET_DbgMiniDumpName = "${artifacts}/dotnet/%e-%p.dmp";
                  FOUNDRY_OUTPUT_DIR = "${artifacts}/foundry";
                  FOUNDRY_CACHE_DIR = "${cache}/foundry";
                  HK_CACHE_DIR = "${cache}/hk";
                  HYPOTHESIS_STORAGE_DIRECTORY = "${cache}/hypothesis";
                  NX_WORKSPACE_DATA_DIRECTORY.default = "${cache}/nx/workspace-data";
                  RUFF_CACHE_DIR = "${cache}/ruff";
                  RYL_SCHEMA_ALLOWED_ORIGINS = "https://www.schemastore.org";
                  RYL_SCHEMA_CACHE_DIR = "${cache}/ryl/schemas";
                  SE_CACHE_PATH = "${cache}/selenium";
                  TOMBI_CACHE_HOME = "${cache}/tombi";
                  BUILDX_EXPERIMENTAL = "1";
                  CF_QUIET = "1";
                  CTX7_TELEMETRY_DISABLED = "1";
                  DOTNET_NOLOGO = "1";
                  MSBUILDDISABLENODEREUSE = "1";
                  NX_DB_NAME = projectName;
                  NX_ISOLATE_PLUGINS = "false";
                  NX_PARALLEL = "100%";
                  RUSTUP_AUTO_INSTALL = "0";
                  RUSTUP_TOOLCHAIN = null;
                  SHELLCHECK_OPTS = "--enable=all --exclude=SC2249 --external-sources --shell=bash";
                  SWIFT_BACKTRACE = "enable=yes,interactive=no,warnings=suppressed";
                  TEST_RUNNER_SWIFT_BACKTRACE = "enable=yes,interactive=no";
                  DOPPLER_PROJECT = projectName;
                  DOPPLER_CONFIG = "dev";
                }
                // lib.optionalAttrs isDarwin {
                  AFTER_EFFECTS_REFERENCE = "${inputs.aftereffects-reference}/src/pages/after-effects-api";
                  MACOSX_DEPLOYMENT_TARGET = macosxDeploymentTarget;
                  SDKROOT.command = "${macosSdk} 2>/dev/null || true";
                  XCODE_XCCONFIG_FILE = "@root@/.config/xcode/xcode.xcconfig";
                };
              };

              node = {
                packages = [
                  pkgs.nodejs_27
                  pkgs.local.pnpm_12
                  pkgs.local.uv
                ];
                path = [ "@root@/node_modules/.bin" ];
                variables = {
                  NODE_COMPILE_CACHE = "${cache}/node";
                  pnpm_config_manage_package_manager_versions = "false";
                };
                setup.pnpm = "pnpm install --frozen-lockfile";
              };

              base = {
                packages = [
                  pkgs.local.hk
                  pkgs.local.mq
                  pkgs.jq
                  pkgs.yq-go
                  pkgs.ripgrep
                  pkgs.fd
                  pkgs.sd
                  pkgs.carapace
                  pkgs.ast-grep
                  pkgs.git-lfs
                  pkgs.gh-token
                ];
                path = lib.optional isDarwin "/Applications/Rhino ${rhinoMajor}.app/Contents/Resources/bin";
                setup.hk = "hk install";
              };

              browser = {
                variables = {
                  PLAYWRIGHT_BROWSERS_PATH = "${cache}/playwright/browsers";
                  PLAYWRIGHT_TRANSFORM_CACHE_DIR = "${cache}/playwright/transform";
                };
                setup = {
                  chromium = "pnpm exec playwright install chromium";
                  playwright = [
                    "pnpm"
                    "chromium"
                  ];
                };
              };

              rust-min = rustWatch // {
                rust = minimalRust;
              };
              rust-src = rustWatch // {
                rust = minimalRust // {
                  components = [ "rust-src" ];
                };
              };

              rust = rustWatch // {
                rust = {
                  default = rustManifest;
                  stable = {
                    channel = "stable";
                    profile = "minimal";
                  };
                };
                packages = [
                  pkgs.cargo-deny
                  pkgs.cargo-edit
                  pkgs.cargo-insta
                  pkgs.cargo-mutants
                  pkgs.cargo-shear
                  pkgs.local.cargo-nextest
                  pkgs.local.cargo-dylint
                  pkgs.pkgconf
                  pkgs.sqlite
                ];
                setup.rust = ''
                  ${lib.getExe' pkgs.coreutils "mkdir"} -p "@root@/.cargo"
                  ${lib.getExe' pkgs.coreutils "ln"} -sfn "${rustcSrc}" "@root@/.cargo/rustc-source"
                '';
              };

              lint = {
                packages = [
                  pkgs.local.oxfmt
                  pkgs.local.ryl
                  pkgs.local.hk
                  pkgs.ast-grep
                  pkgs.editorconfig-checker
                  pkgs.jactionlint
                  pkgs.pkl
                  pkgs.shellcheck
                  pkgs.shfmt
                  pkgs.local.tombi
                  pkgs.tree-sitter
                ];
                variables.AST_GREP_TRUST_DIR = "${cache}/ast-grep";
                watchFiles = map (name: relative (grammarFor name)) grammarNames;
                setup.ast-grep = ''
                  ${lib.getExe' pkgs.coreutils "mkdir"} -p "$AST_GREP_TRUST_DIR"
                  ${lib.getExe' pkgs.coreutils "ln"} -sft "$AST_GREP_TRUST_DIR" "${grammars}/share/ast-grep/"*.so
                  # ast-grep's trust command requires a TTY, including for previously approved paths.
                  config=$(${lib.getExe' pkgs.coreutils "realpath"} sgconfig.yml)
                  approved=$(${lib.getExe pkgs.jq} -cn --arg config "$config" '[$config]')
                  trust="$AST_GREP_TRUST_DIR/trusted-configs.json"
                  if [[ ! -f "$trust" || $(<"$trust") != "$approved" ]]; then
                    temporary=$(${lib.getExe' pkgs.coreutils "mktemp"} "$trust.XXXXXX")
                    trap '${lib.getExe' pkgs.coreutils "rm"} -f -- "$temporary"' EXIT
                    printf '%s\n' "$approved" > "$temporary"
                    ${lib.getExe' pkgs.coreutils "mv"} -f -- "$temporary" "$trust"
                  fi
                '';
              };

              java = {
                packages = [
                  pkgs.fd
                  pkgs.jdk27
                  pkgs.pmd
                  pkgs.google-java-format
                  pkgs.local.ghidra
                  pkgs.local.javac-plugins
                  pkgs.local.hk
                ];
                variables = {
                  JAVA_HOME = "${pkgs.jdk27.home}";
                  GHIDRA_INSTALL_DIR = pkgs.local.ghidra.installDir;
                  GHIDRA_JAVA_OPTIONS = "-Dapplication.cachedir=${cache}/ghidra/cache -Dapplication.tempdir=${cache}/ghidra/tmp";
                  GHIDRA_PROJECT_DIR.command =
                    if isDarwin then
                      ''printf '%s/Library/Caches/%s/ghidra/projects' "$HOME" ${lib.escapeShellArg projectName}''
                    else
                      ''printf '/var/tmp/%s/%s/ghidra/projects' "''${HOME##*/}" ${lib.escapeShellArg projectName}'';
                  JAVAC_PLUGINS = pkgs.local.javac-plugins.classpath;
                };
              };

              python-min = {
                python.primary = python;
                setup.python = "uv python find >/dev/null";
              };

              python-tools = {
                packages = [
                  pkgs.local.ruff
                  pkgs.local.ty
                  pkgs.local.blender-ext
                  (lib.lowPrio pkgs.stdenv.cc)
                ];
                variables.HDF5_DIR = "@native@";
              };

              python = {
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
                python = pythonEnv python { };
                watchFiles = [ "pyproject.toml" ];
                packages = lib.optional (isDarwin || linuxX64) pkgs.local.fontspector;
                variables.FONTCONFIG_FILE = "${pkgs.fontconfig.out}/etc/fonts/fonts.conf";
              };

              blender = {
                nativeLibs = blenderNative;
                python = pythonEnv blenderPython {
                  project = blenderRoot;
                  step = "blender";
                };
                packages = lib.optional linuxX64 pkgs.local.blender-daily-linux;
                watchFiles = [ (relative blenderManifest) ];
                variables = lib.optionalAttrs (isDarwin || linuxX64) {
                  BLENDER_BUILD_HASH =
                    if isDarwin then
                      {
                        command = ''
                          binary=$(command -v "''${BLENDER_BIN:-blender}") || binary=/Applications/Blender.app/Contents/MacOS/Blender
                          if [[ -x "''${binary}" ]] && version=$("''${binary}" --version 2>/dev/null) && [[ "''${version}" =~ build[[:space:]]+hash:[[:space:]]*([[:alnum:]]+) ]]; then
                            printf '%s' "''${BASH_REMATCH[1]}"
                          fi
                        '';
                      }
                    else
                      pkgs.local.blender-daily-linux.buildHash;
                };
              };

              dotnet = {
                packages = [
                  dotnetSdk
                  pkgs.local.yak
                  pkgs.local.svg_to_ico
                  (pkgs.local.clangsharp.override {
                    extraPatches = [ ./.config/patches/ClangSharp.patch ];
                  })
                  pkgs.resvg
                ];
                watchFiles = [ ".config/patches/ClangSharp.patch" ];
                variables.DOTNET_ROOT = "${dotnetSdk}/share/dotnet";
                setup = {
                  msbuild-analyzer = {
                    dir = "products/developer/nx/dotnet/analyzer";
                    run = "dotnet publish --output dist";
                  };
                  analyzers = [ "msbuild-analyzer" ];
                };
              };

              dotnet-crash.packages = [ pkgs.local.dotnet-dump ];

              dotnet-inspection.packages = [
                pkgs.local.dotnet-counters
                pkgs.local.dotnet-stack
                pkgs.local.dotnet-trace
                pkgs.local.ilspycmd
              ];

              native-build.packages = nativeBuild;

              cpp-llvm = {
                packages = cppLlvm;
                variables.CLANG_NO_DEFAULT_CONFIG = "1";
              };

              cpp = {
                packages = [ pkgs.gersemi ] ++ cppTools;
                watchFiles = [
                  "vcpkg.json"
                  ".config/cmake/ports"
                ]
                ++ map relative ports;
                variables = {
                  VCPKG_ROOT = pkgs.local.vcpkg.root;
                  VCPKG_DEFAULT_BINARY_CACHE = "${vcpkgState}/archives";
                  VCPKG_DOWNLOADS = "${vcpkgState}/downloads";
                  VCPKG_DISABLE_METRICS = "1";
                  VCPKG_FORCE_SYSTEM_BINARIES = "1";
                  X_VCPKG_REGISTRIES_CACHE = "${vcpkgState}/registries";
                  CMAKE_SYSTEM_ENVIRONMENT_ACTION = "REFRESH";
                  CMAKE_SYSTEM_ENVIRONMENT_ID = cppEnvId;
                }
                // lib.optionalAttrs isDarwin {
                  RHINO_SDK_CPP_ROOT = "${pkgs.local.rhino-sdk-cpp}";
                };
                setup.vcpkg = ''
                  mkdir -p "$VCPKG_DEFAULT_BINARY_CACHE" "$VCPKG_DOWNLOADS" "$X_VCPKG_REGISTRIES_CACHE"
                  vcpkg x-set-installed ${lib.escapeShellArgs vcpkgPackages} \
                    --x-install-root="${vcpkgState}/functions/installed" \
                    --x-buildtrees-root="${vcpkgState}/functions/buildtrees" \
                    --x-packages-root="${vcpkgState}/functions/packages"
                '';
              };

              derang = {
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

              wasm.packages = [
                pkgs.local.icu4x-datagen
                pkgs.emscripten
                pkgs.gh
              ];

              ts.packages = [
                pkgs.local.jscpd
                pkgs.claude-code
                pkgs.pulumi
                pkgs.local.docker-client
                pkgs.coreutils
                pkgs.flock
                pkgs.regctl
                pkgs.openssh
                pkgs.zsh
              ];

              deploy.packages = [
                pkgs.jq
                pkgs.pulumi
                pkgs.doppler
              ];

              release.packages = [
                pkgs.local.rclone
                pkgs.local.blender-ext
                pkgs.claude-code
                pkgs.gh
              ]
              ++ lib.optional isDarwin pkgs.local.sparkle-tools;

              apple = lib.optionalAttrs isDarwin {
                packages = [
                  pkgs.swiftlint
                  pkgs.local.metal-analyzer
                  pkgs.local.app-store-connect
                  pkgs.local.sparkle-tools
                  pkgs.local.colima
                  pkgs.local.lima
                  pkgs.docker-credential-helpers
                ];
                variables = {
                  COLIMA_HOME = colimaHome;
                  COLIMA_CACHE_HOME = "${colimaHome}/downloads";
                  COLIMA_PROFILE = projectName;
                  DOCKER_HOST = "unix://${colimaHome}/${projectName}/docker.sock";
                  TESTCONTAINERS_DOCKER_SOCKET_OVERRIDE = "/var/run/docker.sock";
                };
                setup = {
                  swift-analyzer = {
                    dir = "products/developer/nx/swift/analyzer";
                    run = "node build.mjs";
                  };
                  nx-swift = [
                    "pnpm"
                    "swift-analyzer"
                  ];
                  analyzers = [ "nx-swift" ];
                };
              };

              editor.setup.editor = ''
                mkdir -p "$CACHE_DIR"
                nix build .#editor-tools --out-link "$CACHE_DIR/editor-tools"
              '';

              actions.packages = [
                pkgs.jactionlint
                pkgs.jq
                pkgs.shellcheck
                pkgs.gh-actions-lock
              ];

              advisories.packages = [ pkgs.cargo-deny ];

              unreal.packages = [
                pkgs.cmake
                pkgs.ninja
                pkgs.gh
              ];
            };

            # --- [SHELLS] -----------------------------------------------------------------

            shells = {
              default =
                nodeShell
                ++ [
                  "native-build"
                  "cpp-llvm"
                  "rust"
                  "lint"
                  "java"
                  "python-tools"
                  "python"
                  "dotnet"
                  "dotnet-crash"
                  "dotnet-inspection"
                  "cpp"
                  "derang"
                  "wasm"
                  "ts"
                  "browser"
                  "release"
                  "editor"
                ]
                ++ lib.optional isDarwin "apple";

              editor = [
                "workspace"
                "editor"
              ];
            }
            // ciShells;
          };

          # --- [OUTPUTS] ------------------------------------------------------------------

          devShells.blender = config.devShells.ci-blender;
          apps.blender-setup = config.apps.ci-blender-setup;

          packages.hk-config =
            let
              version = pkgs.local.hk.version;
              release = "package://github.com/jdx/hk/releases/download/v";
              parts = builtins.split "${lib.escapeRegex release}[^/]+/hk@[^#/]+#/(Config|Builtins)[.]pkl" (
                builtins.readFile ./.config/hk.pkl
              );
              packages = lib.concatLists (builtins.filter builtins.isList parts);
            in
            assert
              lib.sort builtins.lessThan packages == [
                "Builtins"
                "Config"
              ];
            pkgs.writeText "hk.pkl" (
              lib.concatMapStrings (
                part:
                if builtins.isList part then "${release}${version}/hk@${version}#/${lib.head part}.pkl" else part
              ) parts
            );

          packages.editor-tools =
            let
              clangd =
                let
                  executable = lib.getExe' llvm.clang-tools "clangd";
                in
                if isDarwin then
                  pkgs.writeShellScript "clangd" ''
                    exec /usr/bin/xcrun --sdk macosx ${executable} "$@"
                  ''
                else
                  executable;
              editorMetal = pkgs.rustPlatform.buildRustPackage (finalAttrs: {
                pname = "metal-analyzer";
                version = "0.1.26";
                src = pkgs.fetchFromGitHub {
                  owner = "computer-graphics-tools";
                  repo = finalAttrs.pname;
                  tag = finalAttrs.version;
                  hash = "sha256-C73NAdGznxykDBAymmPDYpg1rFtgGkzGdrKUBLqdmOw=";
                };
                cargoHash = "sha256-P5XwQE/it/+OrJgwqesxCD5353BXHhCTaN/RTyHXzNc=";
                patches = [ ./.config/patches/metal-analyzer.patch ];
                buildAndTestSubdir = "crates/metal-analyzer";
                meta.mainProgram = finalAttrs.pname;
              });
            in
            pkgs.runCommandLocal "editor-tools" { nativeBuildInputs = [ pkgs.makeBinaryWrapper ]; } ''
              mkdir -p "$out/bin"
              ln -s ${clangd} "$out/bin/clangd"
              ln -s ${lib.getExe pkgs.local.ruff} "$out/bin/ruff"
              makeWrapper ${lib.getExe pkgs.local.ty} "$out/bin/ty" \
                --prefix PATH : ${lib.makeBinPath ([ pkgs.local.uv ] ++ interpreters)} \
                --set UV_PYTHON_DOWNLOADS never --set UV_PYTHON_PREFERENCE only-system
              ${lib.optionalString isDarwin ''
                ln -s ${lib.getExe editorMetal} "$out/bin/metal-analyzer"
                makeWrapper ${lib.getExe pkgs.swiftlint} "$out/bin/swiftlint" \
                  --set MACOSX_DEPLOYMENT_TARGET ${lib.escapeShellArg macosxDeploymentTarget}
              ''}
            '';

          checks.flake-lock =
            let
              issues = lib.filterAttrs (_: errs: errs != [ ]) (
                forge.lib.checkFlakeLock {
                  lockFile = ./flake.lock;
                  bannedInputs = [
                    "flake-compat"
                    "opnix"
                    "pyproject-build-systems"
                    "treefmt-nix"
                  ];
                }
              );
            in
            if issues == { } then
              pkgs.writeText "flake-lock-ok" "ok\n"
            else
              throw "flake.lock hygiene check failed: ${builtins.toJSON issues}";
        };
    };
}
