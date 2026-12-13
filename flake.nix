{
  description = "Rasm polyglot engineering workspace and multi-OS CI devShells";

  inputs = {
    platform = {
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
    nixpkgs.follows = "platform/nixpkgs";
    flake-parts.follows = "platform/flake-parts";
    aftereffects-reference = {
      url = "github:AdobeDocs/uxp-after-effects";
      flake = false;
    };
  };

  outputs =
    inputs@{
      flake-parts,
      platform,
      nixpkgs,
      ...
    }:
    let
      inherit (nixpkgs) lib;

      # --- [INPUTS] ---------------------------------------------------------------------

      relative = path: lib.removePrefix "${toString ./.}/" (toString path);
      rustManifest = ./rust-toolchain.toml;
      minimalRust = {
        inherit ((lib.importTOML rustManifest).toolchain) channel;
        profile = "minimal";
      };
      rustSlice = rust: {
        inherit rust;
        watchFiles = [ (relative rustManifest) ];
      };
      patches = {
        hk = ./.config/patches/hk.patch;
        clangSharp = ./.config/patches/ClangSharp.patch;
        metalAnalyzer = ./.config/patches/metal-analyzer.patch;
      };
      blender = ./libs/python/blender;
      uvWorkspace =
        root:
        let
          lock = root + "/uv.lock";
          project = root + "/pyproject.toml";
        in
        {
          inherit root lock;
          resolved = lib.importTOML lock;
          inherit ((lib.importTOML project).tool.uv) environments;
          watchFiles = map relative [ project lock ];
        };
      blenderWorkspace = uvWorkspace blender;
      blenderMembers =
        let
          inherit (blenderWorkspace.resolved) manifest package;
        in
        map ({ source, ... }: relative (blender + "/${source.editable or source.directory or source.virtual}")) (
          lib.filter (pkg: lib.elem pkg.name manifest.members) package
        );
      dotnetProps = ./Directory.Build.props;
      xcodeConfig = ./.config/xcode/xcode.xcconfig;
      projectName = (lib.importJSON ./package.json).name;
      rhinoMajor = lib.head (
        builtins.match ".*<RhinoSdkLine>\\[([0-9]+)\\..*" (builtins.readFile dotnetProps)
      );
      macosxDeploymentTarget = lib.head (
        builtins.match ".*MACOSX_DEPLOYMENT_TARGET[[:space:]]*=[[:space:]]*([^[:space:]]+).*" (
          builtins.readFile xcodeConfig
        )
      );
    in
    flake-parts.lib.mkFlake { inherit inputs; } {
      imports = [ platform.flakeModules.default ];

      # --- [ROUTES] ---------------------------------------------------------------------

      devEnvs = {
        allowUnfree = true;
        routes = {
          blender = blenderMembers;
          default = [ "." ];
        };
        routeWatches = map relative [
          blenderWorkspace.lock
          ./package.json
        ];
      };

      perSystem =
        { pkgs, ... }:
        let
          inherit (pkgs.stdenv.hostPlatform) isDarwin isLinux;

          # --- [TOOLS]

          dotnetSdk = pkgs.local.dotnet-sdk;
          nodeSea =
            let
              inherit (pkgs.nodejs_27) version;
              release = "node-v${version}-darwin-arm64";
              archive = pkgs.fetchurl {
                url = "https://nodejs.org/dist/v${version}/${release}.tar.gz";
                hash = "sha256-bNsLthl+YdRWthYeJZxf5TTD71Fvu7miTrhqWboTLiA=";
              };
            in
            pkgs.runCommand "node-sea-${version}" { } ''
              mkdir -p "$out"
              tar -xzf ${archive} -C "$out" --strip-components=1 ${release}/bin/node
            '';
          hk = pkgs.hk.overrideAttrs (previous: {
            inherit (pkgs.local.hk) version;
            src = previous.src.override {
              hash = "sha256-QLBeX3OkQmcy6UlNIjmTT6Km5x2ul9td8EabXBRnyTg=";
            };
            cargoHash = "sha256-SWEms4lK/WpPgbIxJ9YlCiHu0Fdj5LCZcP2Wrsb9NUs=";
            patches = (previous.patches or [ ]) ++ [ patches.hk ];
          });
          llvm = pkgs.llvmPackages_23;
          linuxX64 = isLinux && pkgs.stdenv.hostPlatform.isx86_64;
          xcrun = "/usr/bin/xcrun --sdk macosx";
          macosSdk = "${xcrun} --show-sdk-path";
          appleSdkVariables.SDKROOT.command = "${macosSdk} 2>/dev/null || true";
          workspace = [ "workspace" ];
          nodeShell = workspace ++ [
            "node"
            "uv"
            "hk"
            "base"
          ];
          buildShell = nodeShell ++ [ "native-build" ];
          rustShell = buildShell ++ [ "rust" ];
          nativeShell = buildShell ++ [
            "cpp-llvm"
            "rust-min"
          ];
          browserShell = nodeShell ++ [
            "rust-src"
            "wasm"
          ];
          pythonShell = buildShell ++ [
            "rust-min"
            "python-tools"
          ];
          blenderNative = [
            pkgs.hdf5_2
            llvm.openmp
          ];
          interpreters = with pkgs; [
            python315
            python313
          ];
          pythonInterpreter = workspace:
            platform.lib.envs.selectPython workspace.resolved.requires-python interpreters;
          pythonEnv =
            workspace: uv:
            let
              primary = pythonInterpreter workspace;
            in
            {
              inherit (workspace) watchFiles;
              python = {
                inherit primary;
                secondary = lib.remove primary interpreters;
                uv = {
                  inherit (workspace) environments;
                  package = pkgs.local.uv;
                  variables.HDF5_DIR = "@native@";
                  cacheDir = "${cache}/uv";
                }
                // lib.optionalAttrs isDarwin {
                  compiler = llvm.stdenv.cc;
                  sdk = pkgs.apple-sdk_27.sdkroot;
                  deploymentTarget = macosxDeploymentTarget;
                }
                // uv;
              };
            };
          workspacePython = uvWorkspace ./.;
          pythonNative =
            blenderNative
            ++ (with pkgs; [
              fontconfig
              icu78
              glib
              harfbuzz
              pango
              file
              pdal
            ])
            ++ lib.optionals isLinux [
              pkgs.openblas
              pkgs.openssl
            ];
          cache = "@root@/.cache";
          artifacts = "@root@/.artifacts";
          colimaHome = "${cache}/colima";
          colimaTemplate =
            pkgs.runCommand "colima.yaml" { nativeBuildInputs = [ pkgs.yq-go ]; }
              ''yq '. * load("${
                (pkgs.formats.yaml { }).generate "colima-departures.yaml" {
                  cpu = 8;
                  memory = 8;
                  disk = 20;
                  vmType = "vz";
                  rosetta = true;
                  portForwarder = "grpc";
                  autoActivate = false;
                  sshConfig = false;
                  mounts = null;
                  docker.log-driver = "local";
                }
              }")' ${pkgs.local.colima.src}/embedded/defaults/colima.yaml >"$out"'';
          colima = pkgs.symlinkJoin {
            name = "colima";
            paths = [ pkgs.local.colima ];
            nativeBuildInputs = [ pkgs.makeWrapper ];
            postBuild = ''
              wrapProgram "$out/bin/colima" --run ${lib.escapeShellArg ''${lib.getExe' pkgs.coreutils "mkdir"} -p "''${COLIMA_HOME:?}/_templates" && ${lib.getExe' pkgs.coreutils "ln"} -sfn ${colimaTemplate} "$COLIMA_HOME/_templates/default.yaml"''}
            '';
          };

          # --- [GRAMMARS] -------------------------------------------------------------------

          grammarSources = {
            python = ./tools/ast-grep/grammars/python.js;
            rust = ./tools/ast-grep/grammars/rust.js;
          };
          grammars = platform.lib.envs.mkTreeSitterGrammars pkgs {
            prebuilt = lib.genAttrs [ "swift" "c-sharp" "tsx" ] (
              name: pkgs.tree-sitter-grammars."tree-sitter-${name}"
            );
            custom = lib.mapAttrs (_: grammarJs: { inherit grammarJs; }) grammarSources;
          };

          # --- [CPP]

          nativeBuild =
            with pkgs;
            [
              cmake
              ninja
              pkg-config
            ]
            ++ lib.optional isLinux (lib.lowPrio pkgs.stdenv.cc);
          cppLlvm = with pkgs; [
            local.llvm23-sysroot
            (lib.getBin llvm.llvm)
            sqlite
          ];
          cppTools = [ pkgs.local.vcpkg ] ++ lib.optional isDarwin pkgs.local.rhino-sdk-cpp;
          cppStoreId = builtins.hashString "sha256" (builtins.toJSON {
            tools = map toString (nativeBuild ++ cppLlvm ++ cppTools);
            inherit macosxDeploymentTarget;
          });
          cppEnvId = if isDarwin then {
            command = ''
              sdk=$(${macosSdk} 2>/dev/null) || sdk=
              release="''${sdk%/Developer/*}/version.plist"
              printf '%s:%s' ${lib.escapeShellArg cppStoreId} "$sdk"
              [[ -n "$sdk" && -r "$release" ]] || exit 0
              digest=$(${lib.getExe' pkgs.coreutils "sha256sum"} < "$release") || exit "$?"
              printf ':%s' "''${digest%% *}"
            '';
          } else cppStoreId;
          vcpkgState = "${cache}/vcpkg";
          vcpkgDirectories = {
            VCPKG_DEFAULT_BINARY_CACHE = "${vcpkgState}/archives";
            VCPKG_DOWNLOADS = "${vcpkgState}/downloads";
            X_VCPKG_REGISTRIES_CACHE = "${vcpkgState}/registries";
          };
        in
        {
          treefmtConfig.checkSrc = lib.fileset.toSource {
            root = ./.;
            fileset = ./flake.nix;
          };

          # --- [SLICES]

          devEnvs = {
            slices = {
              workspace = {
                watchFiles = [
                  (relative dotnetProps)
                  (relative xcodeConfig)
                ];
                variables = {
                  ARTIFACTS_DIR = artifacts;
                  CACHE_DIR = cache;
                  CLOUDFLARE_DEV_REGISTRY_PATH = "${cache}/cloudflare/registry";
                  DOTNET_DbgMiniDumpName = "${artifacts}/dotnet/%e-%p.dmp";
                  FOUNDRY_OUTPUT_DIR = "${artifacts}/foundry";
                  FOUNDRY_CACHE_DIR = "${cache}/foundry";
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
                  SHELLCHECK_OPTS = "--enable=all --exclude=SC2249 --external-sources --shell=bash";
                  SWIFT_BACKTRACE = "enable=yes,interactive=no,warnings=suppressed";
                  TEST_RUNNER_SWIFT_BACKTRACE = "enable=yes,interactive=no";
                  DOPPLER_PROJECT = projectName;
                  DOPPLER_CONFIG = "dev";
                }
                // lib.optionalAttrs isDarwin {
                  AFTER_EFFECTS_REFERENCE = "${inputs.aftereffects-reference}/src/pages/after-effects-api";
                  MACOSX_DEPLOYMENT_TARGET = macosxDeploymentTarget;
                  XCODE_XCCONFIG_FILE = "@root@/${relative xcodeConfig}";
                };
              };

              node = {
                packages = [
                  pkgs.nodejs_27
                  pkgs.local.pnpm_12
                ];
                path = [ "@root@/node_modules/.bin" ];
                variables = {
                  NODE_COMPILE_CACHE = "${cache}/node";
                }
                // lib.optionalAttrs (isDarwin && pkgs.stdenv.hostPlatform.isAarch64) {
                  NODE_SEA_EXECUTABLE = "${nodeSea}/bin/node";
                };
                setup.pnpm = "pnpm install --frozen-lockfile";
              };

              uv.packages = [ pkgs.local.uv ];

              hk = {
                packages = [ hk ];
                variables.HK_CACHE_DIR = "${cache}/hk/${builtins.baseNameOf (toString hk)}";
                watchFiles = [ (relative patches.hk) ];
              };

              base = {
                packages = [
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

              rust-min = rustSlice minimalRust;
              rust-src = rustSlice (minimalRust // { components = [ "rust-src" ]; });

              rust =
                rustSlice {
                  default = rustManifest;
                  stable = minimalRust // { channel = "stable"; };
                }
                // {
                packages = [
                  pkgs.cargo-deny
                  pkgs.cargo-edit
                  pkgs.cargo-insta
                  pkgs.cargo-mutants
                  pkgs.cargo-shear
                  pkgs.local.cargo-nextest
                  pkgs.local.cargo-dylint
                  pkgs.sqlite
                ];
                variables.LIBCLANG_PATH = "${llvm.libclang.lib}/lib";
              };

              lint = {
                packages = [
                  pkgs.local.oxfmt
                  pkgs.local.ryl
                  pkgs.ast-grep
                  pkgs.editorconfig-checker
                  pkgs.jactionlint
                  pkgs.local.pkl
                  pkgs.shellcheck
                  pkgs.shfmt
                  pkgs.local.tombi
                  pkgs.tree-sitter
                ];
                variables.AST_GREP_TRUST_DIR = "${cache}/ast-grep";
                watchFiles = map relative (lib.attrValues grammarSources);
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
                ];
                variables = {
                  JAVA_HOME = "${pkgs.jdk27.home}";
                  GHIDRA_INSTALL_DIR = pkgs.local.ghidra.installDir;
                  GHIDRA_JAVA_OPTIONS = "-Dapplication.cachedir=${cache}/ghidra/cache -Dapplication.tempdir=${cache}/ghidra/tmp";
                  GHIDRA_PROJECT_DIR.command = ''
                    printf '%s/%s/ghidra/projects' ${
                      if isDarwin then ''"$HOME/Library/Caches"'' else ''"/var/tmp/''${HOME##*/}"''
                    } ${lib.escapeShellArg projectName}
                  '';
                  JAVAC_PLUGINS = pkgs.local.javac-plugins.classpath;
                };
              };

              python-min = {
                inherit (workspacePython) watchFiles;
                python.primary = pythonInterpreter workspacePython;
                setup.python = "uv python find >/dev/null";
              };

              python-tools = {
                packages = [
                  pkgs.local.ruff
                  pkgs.local.ty
                  pkgs.local.blender-ext
                ];
              };

              python = pythonEnv workspacePython { nativeLibs = pythonNative; } // {
                packages = lib.optional (isDarwin || linuxX64) pkgs.local.fontspector;
                variables.FONTCONFIG_FILE = "${pkgs.fontconfig.out}/etc/fonts/fonts.conf";
              };

              blender =
                pythonEnv blenderWorkspace {
                  nativeLibs = blenderNative;
                  project = relative blenderWorkspace.root;
                  step = "blender";
                }
                // {
                  packages = lib.optional linuxX64 pkgs.local.blender-daily-linux;
                  variables =
                    lib.optionalAttrs isDarwin {
                      BLENDER_BUILD_HASH.command = ''
                        binary=$(command -v "''${BLENDER_BIN:-blender}") || binary=/Applications/Blender.app/Contents/MacOS/Blender
                        if [[ -x "$binary" ]] && version=$("$binary" --version 2>/dev/null) && [[ "$version" =~ build[[:space:]]+hash:[[:space:]]*([[:alnum:]]+) ]]; then
                          printf '%s' "''${BASH_REMATCH[1]}"
                        fi
                      '';
                    }
                    // lib.optionalAttrs linuxX64 { BLENDER_BUILD_HASH = pkgs.local.blender-daily-linux.buildHash; };
                };

              dotnet = {
                packages = [
                  dotnetSdk
                  pkgs.local.yak
                  pkgs.local.svg_to_ico
                  (pkgs.local.clangsharp.override {
                    extraPatches = [ patches.clangSharp ];
                  })
                  pkgs.resvg
                ];
                watchFiles = [ (relative patches.clangSharp) ];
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

              native-build = {
                packages = nativeBuild;
                variables = lib.optionalAttrs isDarwin (appleSdkVariables // {
                  CC = "/usr/bin/clang";
                  CXX = "/usr/bin/clang++";
                });
              };

              cpp-llvm = {
                packages = cppLlvm;
                variables.CLANG_NO_DEFAULT_CONFIG = "1";
              };

              cpp-format = {
                packages = [ pkgs.gersemi ];
                variables.CATCH2_CMAKE = "${pkgs.catch2_3.src}/extras/Catch.cmake";
              };

              cpp = {
                packages = cppTools;
                variables = vcpkgDirectories // {
                  VCPKG_ROOT = pkgs.local.vcpkg.root;
                  VCPKG_DISABLE_METRICS = "1";
                  VCPKG_FORCE_SYSTEM_BINARIES = "1";
                  CMAKE_SYSTEM_ENVIRONMENT_ACTION = "REFRESH";
                  CMAKE_SYSTEM_ENVIRONMENT_ID = cppEnvId;
                }
                // lib.optionalAttrs isDarwin {
                  RHINO_SDK_CPP_ROOT = "${pkgs.local.rhino-sdk-cpp}";
                };
                setup.vcpkg = "mkdir -p -- ${
                  lib.concatMapStringsSep " " (name: ''"${"$"}${name}"'') (lib.attrNames vcpkgDirectories)
                }";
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
                pkgs.local.docker-client
                pkgs.regctl
                pkgs.openssh
                pkgs.zsh
              ];

              pulumi.packages = [ pkgs.local.pulumi ];

              deploy.packages = [
                pkgs.jq
                pkgs.doppler
                pkgs.gh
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
                  pkgs.local.app-store-connect
                  pkgs.local.sparkle-tools
                  colima
                  pkgs.local.lima
                  pkgs.docker-credential-helpers
                ];
                variables = appleSdkVariables // {
                  COLIMA_HOME = colimaHome;
                  COLIMA_CACHE_HOME = "${colimaHome}/downloads";
                  COLIMA_PROFILE = projectName;
                  COLIMA_SAVE_CONFIG = "false";
                  LIMA_HOME = null;
                  DOCKER_HOST = "unix://${colimaHome}/${projectName}/docker.sock";
                  TESTCONTAINERS_DOCKER_SOCKET_OVERRIDE = "/var/run/docker.sock";
                };
              };

              swift.setup = {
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

              editor = {
                watchFiles = lib.optional isDarwin (relative patches.metalAnalyzer);
                setup.editor = ''
                  mkdir -p "$CACHE_DIR"
                  nix build --no-update-lock-file .#editor-tools --out-link "$CACHE_DIR/editor-tools"
                '';
              };

              unreal.packages = [
                pkgs.cmake
                pkgs.ninja
                pkgs.gh
              ];
            };

            # --- [SHELLS]

            shells = {
              default =
                rustShell
                ++ [
                  "cpp-llvm"
                  "lint"
                  "java"
                  "python-tools"
                  "python"
                  "dotnet"
                  "dotnet-crash"
                  "dotnet-inspection"
                  "cpp"
                  "cpp-format"
                  "derang"
                  "wasm"
                  "ts"
                  "pulumi"
                  "browser"
                  "release"
                  "editor"
                ]
                ++ lib.optionals isDarwin [
                  "swift"
                  "apple"
                ];

              editor = workspace ++ [ "editor" ];
              blender = pythonShell ++ [ "blender" ];

              # --- [CI]

              ci-java = workspace ++ [
                "hk"
                "java"
              ];
              ci-lint = workspace ++ [
                "node"
                "hk"
                "lint"
              ];
              ci-deploy = workspace ++ [
                "node"
                "pulumi"
                "deploy"
              ];
              ci-derang = rustShell ++ [
                "dotnet"
                "python-min"
                "derang"
              ];
              ci-unreal = nodeShell ++ [
                "rust-min"
                "unreal"
              ];
              ci-rust = rustShell;
              ci-python = pythonShell ++ [ "python" ];
              ci-browser = browserShell ++ [ "browser" ];
              ci-ts = browserShell ++ [ "ts" "pulumi" ];
              ci-cpp = nativeShell ++ [ "cpp" ] ++ lib.optional isLinux "cpp-format";
              ci-dotnet =
                nativeShell
                ++ [
                  "dotnet"
                  "dotnet-crash"
                ]
                ++ lib.optional isDarwin "cpp";
              ci-release =
                nativeShell
                ++ [
                  "python"
                  "dotnet"
                  "cpp"
                  "release"
                ]
                ++ lib.optional isDarwin "swift";
            }
            // lib.optionalAttrs isDarwin {
              ci-apple = browserShell ++ [
                "cpp-llvm"
                "swift"
                "apple"
              ];
            };
          };

          # --- [OUTPUTS]

          legacyPackages.windows-toolchain =
            lib.mapAttrs (_: package: package.version) {
              node = pkgs.nodejs_27;
              pnpm = pkgs.local.pnpm_12;
              uv = pkgs.local.uv;
              cmake = pkgs.cmake;
              llvm = llvm.llvm;
              cargo-nextest = pkgs.local.cargo-nextest;
              clangsharp = pkgs.local.clangsharp;
              resvg = pkgs.resvg;
              svg_to_ico = pkgs.local.svg_to_ico;
            }
            // {
              dotnet = map (sdk: sdk.version) [
                pkgs.dotnetCorePackages.sdk_11_0-bin
                pkgs.dotnetCorePackages.sdk_10_0-bin
              ];
            };

          packages.rustc-source = platform.lib.envs.fetchRustcSource pkgs {
            date = lib.removePrefix "nightly-" minimalRust.channel;
            hash = "sha256-z2lW9nSBYwm0ojVueBMXi1/Ax+40asRa4AkkB/46he4=";
          };

          packages.editor-tools =
            let
              appleTool =
                name: executable:
                pkgs.writeShellScript name ''
                  export MACOSX_DEPLOYMENT_TARGET=${lib.escapeShellArg macosxDeploymentTarget}
                  exec ${xcrun} ${executable} "$@"
                '';
              clangd = lib.getExe' llvm.clang-tools "clangd";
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
                patches = [ patches.metalAnalyzer ];
                buildAndTestSubdir = "crates/metal-analyzer";
                meta.mainProgram = finalAttrs.pname;
              });
            in
            pkgs.runCommandLocal "editor-tools" { nativeBuildInputs = [ pkgs.makeBinaryWrapper ]; } ''
              mkdir -p "$out/bin"
              ln -s ${lib.getExe pkgs.local.ruff} "$out/bin/ruff"
              makeWrapper ${lib.getExe pkgs.local.ty} "$out/bin/ty" \
                --prefix PATH : ${lib.makeBinPath ([ pkgs.local.uv ] ++ interpreters)} \
                --set UV_PYTHON_DOWNLOADS never --set UV_PYTHON_PREFERENCE only-system
              ln -s ${if isDarwin then appleTool "clangd" clangd else clangd} "$out/bin/clangd"
              ${lib.optionalString isDarwin ''
                ln -s ${appleTool "metal-analyzer" (lib.getExe editorMetal)} "$out/bin/metal-analyzer"
                makeWrapper ${lib.getExe pkgs.swiftlint} "$out/bin/swiftlint" \
                  --set MACOSX_DEPLOYMENT_TARGET ${lib.escapeShellArg macosxDeploymentTarget}
              ''}
            '';
        };
    };
}
