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
      nightlyChannel = (lib.importTOML ./rust-toolchain.toml).toolchain.channel;
      nightlyDate = lib.removePrefix "nightly-" nightlyChannel;
      rustcSrcHash = "sha256-z2lW9nSBYwm0ojVueBMXi1/Ax+40asRa4AkkB/46he4=";
      blenderMembers =
        let
          baseParts = [
            "libs"
            "python"
            "blender"
          ];
          normalizeMember =
            raw:
            let
              rawParts = lib.splitString "/" raw;
              resolved = lib.foldl' (
                acc: seg:
                if seg == "" || seg == "." || seg == "*" then
                  acc
                else if seg == ".." then
                  lib.init acc
                else
                  acc ++ [ seg ]
              ) baseParts rawParts;
            in
            if resolved == [ ] then "." else lib.concatStringsSep "/" resolved;
        in
        lib.unique (
          map normalizeMember (lib.importTOML ./libs/python/blender/pyproject.toml).tool.uv.workspace.members
        );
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
      systems = [
        "aarch64-darwin"
        "aarch64-linux"
        "x86_64-linux"
      ];
      imports = [ forge.flakeModules.default ];

      # --- [ROUTES] -----------------------------------------------------------------------

      devEnvs = {
        routes = {
          blender = blenderMembers;
          default = [ "." ];
        };
        routeWatches = [ "libs/python/blender/pyproject.toml" ];
      };

      perSystem =
        { pkgs, system, ... }:
        let
          inherit (pkgs.stdenv.hostPlatform) isDarwin isLinux;
          dotnetSdk = forge.lib.envs.mkDotnetSdk pkgs;
          rustcSrc = forge.lib.envs.fetchRustcSource pkgs {
            date = nightlyDate;
            hash = rustcSrcHash;
          };
          grammars = forge.lib.envs.mkTreeSitterGrammars pkgs {
            prebuilt = {
              swift = pkgs.tree-sitter-grammars.tree-sitter-swift;
              c-sharp = pkgs.tree-sitter-grammars.tree-sitter-c-sharp;
              tsx = pkgs.tree-sitter-grammars.tree-sitter-tsx;
            };
            custom = {
              python = {
                src = pkgs.tree-sitter-grammars.tree-sitter-python.src;
                grammarJs = ./tools/ast-grep/grammars/python.js;
              };
              rust = {
                src = pkgs.tree-sitter-grammars.tree-sitter-rust.src;
                grammarJs = ./tools/ast-grep/grammars/rust.js;
              };
            };
          };
          cppEnvId =
            let
              nixInputs = builtins.concatStringsSep ";" (
                [
                  "${pkgs.cmake}"
                  "${pkgs.ninja}"
                  "${pkgs.local.llvm23-sysroot}"
                  "${pkgs.local.vcpkg}"
                ]
                ++ lib.optional isDarwin "${pkgs.local.rhino-sdk-cpp}"
              );
            in
            if isDarwin then
              {
                command = ''(vp=''${SDKROOT%/Developer/*}/version.plist; vh=""; [[ -f "$vp" ]] && vh=$(${pkgs.coreutils}/bin/sha256sum "$vp"); printf '%s;%s' ${lib.escapeShellArg "${macosxDeploymentTarget};${nixInputs}"} "''${vh%% *}" | ${pkgs.coreutils}/bin/sha256sum | ${pkgs.coreutils}/bin/cut -d' ' -f1)'';
              }
            else
              builtins.hashString "sha256" nixInputs;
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
              env = {
                watchFiles = [
                  "Directory.Build.props"
                  ".config/xcode/xcode.xcconfig"
                ];
                path = [ "@root@/node_modules/.bin" ];
                variables = {
                  ARTIFACTS_DIR = "@root@/.artifacts";
                  CACHE_DIR = "@root@/.cache";
                  AST_GREP_TRUST_DIR = "@root@/.cache/ast-grep";
                  CLOUDFLARE_DEV_REGISTRY_PATH = "@root@/.cache/cloudflare/registry";
                  DOTNET_DbgMiniDumpName = "@root@/.artifacts/dotnet/%e-%p.dmp";
                  FOUNDRY_OUTPUT_DIR = "@root@/.artifacts/foundry";
                  FOUNDRY_CACHE_DIR = "@root@/.cache/foundry";
                  HK_CACHE_DIR = "@root@/.cache/hk";
                  HYPOTHESIS_STORAGE_DIRECTORY = "@root@/.cache/hypothesis";
                  NODE_COMPILE_CACHE = "@root@/.cache/node";
                  NX_WORKSPACE_DATA_DIRECTORY.default = "@root@/.cache/nx/workspace-data";
                  PLAYWRIGHT_BROWSERS_PATH = "@root@/.cache/playwright/browsers";
                  PLAYWRIGHT_TRANSFORM_CACHE_DIR = "@root@/.cache/playwright/transform";
                  RUFF_CACHE_DIR = "@root@/.cache/ruff";
                  RYL_SCHEMA_ALLOWED_ORIGINS = "https://www.schemastore.org";
                  RYL_SCHEMA_CACHE_DIR = "@root@/.cache/ryl/schemas";
                  SE_CACHE_PATH = "@root@/.cache/selenium";
                  TOMBI_CACHE_HOME = "@root@/.cache/tombi";
                  UV_CACHE_DIR = "@root@/.cache/uv";
                  VCPKG_DEFAULT_BINARY_CACHE = "@root@/.cache/vcpkg/archives";
                  VCPKG_DOWNLOADS = "@root@/.cache/vcpkg/downloads";
                  X_VCPKG_REGISTRIES_CACHE = "@root@/.cache/vcpkg/registries";
                  BUILDX_EXPERIMENTAL = "1";
                  CF_QUIET = "1";
                  CTX7_TELEMETRY_DISABLED = "1";
                  DOTNET_NOLOGO = "1";
                  MSBUILDDISABLENODEREUSE = "1";
                  NX_DB_NAME = "rasm";
                  NX_ISOLATE_PLUGINS = "false";
                  NX_PARALLEL = "100%";
                  RUSTUP_AUTO_INSTALL = "0";
                  RUSTUP_TOOLCHAIN = null;
                  SHELLCHECK_OPTS = "--enable=all --exclude=SC2249 --external-sources --shell=bash";
                  SWIFT_BACKTRACE = "enable=yes,interactive=no,warnings=suppressed";
                  TEST_RUNNER_SWIFT_BACKTRACE = "enable=yes,interactive=no";
                  VCPKG_DISABLE_METRICS = "1";
                  VCPKG_FORCE_SYSTEM_BINARIES = "1";
                  DOPPLER_PROJECT = "rasm";
                  DOPPLER_CONFIG = "dev";
                }
                // lib.optionalAttrs isDarwin {
                  MACOSX_DEPLOYMENT_TARGET = macosxDeploymentTarget;
                  SDKROOT.command = "env -u SDKROOT xcrun --sdk macosx --show-sdk-path 2>/dev/null || true";
                  XCODE_XCCONFIG_FILE = "@root@/.config/xcode/xcode.xcconfig";
                };
              };

              base = {
                packages = [
                  pkgs.nodejs_27
                  pkgs.local.pnpm
                  pkgs.local.hk
                  pkgs.local.mq
                  pkgs.uv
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
                variables.pnpm_config_manage_package_manager_versions = "false";
                path = lib.optional isDarwin "/Applications/Rhino ${rhinoMajor}.app/Contents/Resources/bin";
                setup = [
                  {
                    name = "hk";
                    run = "hk install";
                  }
                  {
                    name = "pnpm";
                    run = "pnpm install --frozen-lockfile";
                  }
                  {
                    name = "playwright";
                    run = "playwright install chromium";
                  }
                ];
              };

              rust-min = {
                rust = {
                  channel = nightlyChannel;
                  profile = "minimal";
                };
                watchFiles = [ "rust-toolchain.toml" ];
              };

              rust-src = {
                rust = {
                  channel = nightlyChannel;
                  profile = "minimal";
                  components = [ "rust-src" ];
                };
                watchFiles = [ "rust-toolchain.toml" ];
              };

              rust = {
                rust = ./rust-toolchain.toml;
                watchFiles = [ "rust-toolchain.toml" ];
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
                setup = [
                  {
                    name = "rust";
                    run = ''${pkgs.coreutils}/bin/mkdir -p "@root@/.cargo" && ${pkgs.coreutils}/bin/ln -sfn "${rustcSrc}" "@root@/.cargo/rustc-source"'';
                  }
                ];
              };

              lint = {
                packages = [
                  pkgs.nodejs_27
                  pkgs.local.oxfmt
                  pkgs.local.ryl
                  pkgs.local.hk
                  pkgs.ast-grep
                  pkgs.editorconfig-checker
                  pkgs.jactionlint
                  pkgs.pkl
                  pkgs.shellcheck
                  pkgs.shfmt
                  pkgs.tombi
                  pkgs.tree-sitter
                ];
                variables.pnpm_config_manage_package_manager_versions = "false";
                watchFiles = [
                  "tools/ast-grep/grammars/python.js"
                  "tools/ast-grep/grammars/rust.js"
                ];
                extraShellHook = ''
                  if [[ -d "$__dev_root/.cache/ast-grep" || -w "$__dev_root" ]]; then
                    ${pkgs.coreutils}/bin/mkdir -p "$__dev_root/.cache/ast-grep"
                    for __so in "${grammars}/share/ast-grep/"*.so; do
                      [[ -e "$__so" ]] || continue
                      __dst="$__dev_root/.cache/ast-grep/''${__so##*/}"
                      [[ -L "$__dst" && $(${pkgs.coreutils}/bin/readlink "$__dst" 2>/dev/null) == "$__so" ]] || ${pkgs.coreutils}/bin/ln -sfn "$__so" "$__dst"
                    done
                    unset __so __dst
                  fi
                '';
                setup = [
                  {
                    name = "ast-grep";
                    run = ''
                      ${pkgs.coreutils}/bin/mkdir -p "@root@/.cache/ast-grep" "$AST_GREP_TRUST_DIR"
                      for so in "${grammars}/share/ast-grep/"*.so; do
                        [[ -e "$so" ]] || continue
                        ${pkgs.coreutils}/bin/ln -sfn "$so" "@root@/.cache/ast-grep/''${so##*/}"
                      done
                      node -e "const { mkdirSync, realpathSync, writeFileSync } = require('node:fs'); mkdirSync(process.env.AST_GREP_TRUST_DIR, { recursive: true }); writeFileSync(process.env.AST_GREP_TRUST_DIR + '/trusted-configs.json', JSON.stringify([realpathSync('sgconfig.yml')]))"
                    '';
                  }
                ];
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
                  GHIDRA_JAVA_OPTIONS = "-Dapplication.cachedir=@root@/.cache/ghidra/cache -Dapplication.tempdir=@root@/.cache/ghidra/tmp";
                  GHIDRA_PROJECT_DIR =
                    if isDarwin then
                      { command = ''printf '%s/Library/Caches/rasm/ghidra/projects' "$HOME"''; }
                    else
                      { command = ''printf '/var/tmp/%s/rasm/ghidra/projects' "''${HOME##*/}"''; };
                  JAVAC_PLUGINS = pkgs.local.javac-plugins.classpath;
                };
              };

              python-min = {
                python.primary = pkgs.python315;
                setup = [
                  {
                    name = "python";
                    run = "uv python find >/dev/null";
                  }
                ];
              };

              python = {
                nativeLibs = [
                  pkgs.fontconfig
                  pkgs.icu78
                  pkgs.glib
                  pkgs.harfbuzz
                  pkgs.pango
                  pkgs.hdf5_2
                  pkgs.file
                  pkgs.pdal
                  pkgs.llvmPackages_23.openmp
                ]
                ++ lib.optionals isLinux [
                  pkgs.openblas
                  pkgs.openssl
                ];
                python = {
                  primary = pkgs.python315;
                  secondary = [ pkgs.python313 ];
                };
                packages = [
                  pkgs.ruff
                  pkgs.ty
                  pkgs.local.blender-ext
                ]
                ++ lib.optional (isDarwin || (isLinux && pkgs.stdenv.hostPlatform.isx86_64)) pkgs.local.fontspector;
                variables = {
                  HDF5_DIR = "@native@";
                  FONTCONFIG_FILE = "${pkgs.fontconfig.out}/etc/fonts/fonts.conf";
                  VIRTUAL_ENV.ifDir = "@root@/.venv";
                };
                path = [ "@root@/.venv/bin" ];
                setup = [
                  {
                    name = "uv";
                    run = "uv sync --locked --all-packages";
                  }
                ];
              };

              blender = {
                python = {
                  primary = pkgs.python313;
                  secondary = [ pkgs.python315 ];
                };
                packages = [
                  pkgs.uv
                  pkgs.ruff
                  pkgs.ty
                  pkgs.local.blender-ext
                ]
                ++ lib.optional (isLinux && pkgs.stdenv.hostPlatform.isx86_64) pkgs.local.blender-daily-linux;
                variables = {
                  UV_PROJECT = "@root@/libs/python/blender";
                  VIRTUAL_ENV.ifDir = "@root@/libs/python/blender/.venv";
                }
                // lib.optionalAttrs (isDarwin || (isLinux && pkgs.stdenv.hostPlatform.isx86_64)) {
                  BLENDER_BUILD_HASH =
                    if isDarwin then
                      {
                        command = ''(b=$(command -v "''${BLENDER_BIN:-blender}" 2>/dev/null || printf '%s' /Applications/Blender.app/Contents/MacOS/Blender); [[ -x $b ]] && out=$("$b" --version 2>/dev/null) && [[ $out =~ build[[:space:]]+hash:[[:space:]]*([[:alnum:]]+) ]] && printf '%s' "''${BASH_REMATCH[1]}" || true)'';
                      }
                    else
                      pkgs.local.blender-daily-linux.buildHash;
                };
                path = [ "@root@/libs/python/blender/.venv/bin" ];
                setup = [
                  {
                    name = "blender";
                    dir = "libs/python/blender";
                    run = "uv sync --locked --no-active --all-packages";
                  }
                ];
              };

              dotnet = {
                packages = [
                  dotnetSdk
                  pkgs.local.dotnet-counters
                  pkgs.local.dotnet-dump
                  pkgs.local.dotnet-stack
                  pkgs.local.dotnet-trace
                  pkgs.local.yak
                  pkgs.local.svg_to_ico
                  (pkgs.local.clangsharp.override {
                    extraPatches = [ ./.config/patches/ClangSharp.patch ];
                  })
                  pkgs.local.ilspycmd
                  pkgs.resvg
                ];
                watchFiles = [ ".config/patches/ClangSharp.patch" ];
                variables.DOTNET_ROOT = "${dotnetSdk}/share/dotnet";
                setup = [
                  {
                    name = "msbuild-analyzer";
                    dir = "products/developer/nx/dotnet/analyzer";
                    run = "dotnet publish --output dist";
                  }
                  {
                    name = "analyzers";
                    steps = [ "msbuild-analyzer" ];
                  }
                ];
              };

              cpp-llvm = {
                packages = [
                  pkgs.cmake
                  pkgs.local.llvm23-sysroot
                  pkgs.sqlite
                ];
                variables.CLANG_NO_DEFAULT_CONFIG = "1";
              };

              cpp = {
                packages = [
                  pkgs.cmake
                  pkgs.local.llvm23-sysroot
                  pkgs.sqlite
                  pkgs.local.vcpkg
                  pkgs.ninja
                  pkgs.pkgconf
                  pkgs.gersemi
                ]
                ++ lib.optional isDarwin pkgs.local.rhino-sdk-cpp;
                variables = {
                  CLANG_NO_DEFAULT_CONFIG = "1";
                  VCPKG_ROOT = pkgs.local.vcpkg.root;
                  CMAKE_SYSTEM_ENVIRONMENT_ACTION = "REFRESH";
                  CMAKE_SYSTEM_ENVIRONMENT_ID = cppEnvId;
                }
                // lib.optionalAttrs isDarwin {
                  RHINO_SDK_CPP_ROOT = "${pkgs.local.rhino-sdk-cpp}";
                };
                setup = [
                  {
                    name = "vcpkg";
                    run = ''node -e "const { globSync, mkdirSync, readFileSync } = require('node:fs'); const { execFileSync } = require('node:child_process'); const { join } = require('node:path'); const root = join(process.env.CACHE_DIR, 'vcpkg', 'functions'); mkdirSync(process.env.VCPKG_DEFAULT_BINARY_CACHE, { recursive: true }); mkdirSync(process.env.X_VCPKG_REGISTRIES_CACHE, { recursive: true }); const ports = [...globSync('.config/cmake/ports/*/vcpkg.json').map((manifest) => JSON.parse(readFileSync(manifest, 'utf8'))).flatMap((port) => [port.dependencies, ...Object.values(port.features ?? {}).map((feature) => feature.dependencies)].flat()).filter((dependency) => dependency?.host).map((dependency) => dependency.name), 'catch2']; execFileSync('vcpkg', ['x-set-installed', ...new Set(ports), '--x-install-root=' + join(root, 'installed'), '--x-buildtrees-root=' + join(root, 'buildtrees'), '--x-packages-root=' + join(root, 'packages')], { stdio: 'inherit' })"'';
                  }
                ];
              };

              derang = {
                packages = [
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
                # Temporary Wave-D bridge for check--mise until Wave F removes .config/mise/ and check--mise
                pkgs.local.mise
                pkgs.claude-code
                pkgs.pulumi
                pkgs.docker-client
                pkgs.docker-buildx
                pkgs.regctl
                pkgs.openssh
                pkgs.zsh
              ];

              deploy = {
                packages = [
                  pkgs.nodejs_27
                  pkgs.local.pnpm
                  pkgs.jq
                  pkgs.pulumi
                  pkgs.doppler
                  pkgs.uv
                ];
                variables.pnpm_config_manage_package_manager_versions = "false";
                setup = [
                  {
                    name = "pnpm";
                    run = "pnpm install --frozen-lockfile";
                  }
                ];
              };

              release.packages = [
                pkgs.local.rclone
                pkgs.local.blender-ext
                pkgs.claude-code
                pkgs.gh
              ]
              ++ lib.optional isDarwin pkgs.local.sparkle-tools;

              apple = {
                packages = lib.optionals isDarwin [
                  pkgs.swiftlint
                  pkgs.local.metal-analyzer
                  pkgs.local.app-store-connect
                  pkgs.local.sparkle-tools
                  pkgs.local.colima
                  pkgs.local.lima
                  pkgs.docker-credential-helpers
                ];
                variables = lib.optionalAttrs isDarwin {
                  COLIMA_HOME = "@root@/.cache/colima";
                  COLIMA_PROFILE = "rasm";
                  DOCKER_HOST = "unix://@root@/.cache/colima/rasm/docker.sock";
                  TESTCONTAINERS_DOCKER_SOCKET_OVERRIDE = "/var/run/docker.sock";
                };
                setup = lib.optionals isDarwin [
                  {
                    name = "nx-swift";
                    dir = "products/developer/nx/swift/analyzer";
                    run = ''swift build --configuration release --scratch-path .build --force-resolved-versions --disable-index-store && node --input-type=module -e 'import { workspaceRoot } from "@nx/devkit"; import { globWithWorkspaceContext, hashFile } from "@nx/devkit/internal"; import { writeFileSync } from "node:fs"; import { join, relative } from "node:path"; const sources = JSON.parse(process.argv[1]).map((glob) => join(relative(workspaceRoot, process.cwd()), glob)); writeFileSync(".build/out/Products/Release/nx-swift-analyzer.hash", JSON.stringify({ sources, files: Object.fromEntries((await globWithWorkspaceContext(workspaceRoot, sources)).map((file) => [file, hashFile(join(workspaceRoot, file))])) }));' '["Package.swift","Package.resolved","Sources/**/*"]' '';
                  }
                  {
                    name = "analyzers";
                    steps = [ "nx-swift" ];
                  }
                ];
              };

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
              default = [
                "env"
                "base"
                "rust"
                "lint"
                "java"
                "python"
                "dotnet"
                "cpp"
                "derang"
                "wasm"
                "ts"
                "release"
              ]
              ++ lib.optional isDarwin "apple";

              blender = [
                "env"
                "base"
                "rust-min"
                "blender"
              ];

              ci-actions = [
                "env"
                "actions"
              ];
              ci-advisories = [
                "env"
                "rust-min"
                "advisories"
              ];
              ci-apple = {
                slices = [
                  "env"
                  "base"
                  "rust-src"
                  "wasm"
                  "apple"
                ];
                systems = [ "aarch64-darwin" ];
              };
              ci-blender = [
                "env"
                "base"
                "rust-min"
                "blender"
              ];
              ci-browser = [
                "env"
                "base"
                "rust-src"
                "wasm"
              ];
              ci-cpp = [
                "env"
                "base"
                "rust-min"
                "cpp"
              ];
              ci-deploy = [
                "env"
                "rust-min"
                "deploy"
              ];
              ci-derang = [
                "env"
                "base"
                "rust"
                "dotnet"
                "python-min"
                "derang"
              ];
              ci-dotnet = [
                "env"
                "base"
                "rust-min"
                "dotnet"
                "cpp-llvm"
              ];
              ci-dotnet-macos = {
                slices = [
                  "env"
                  "base"
                  "rust-min"
                  "dotnet"
                  "cpp"
                ];
                systems = [ "aarch64-darwin" ];
              };
              ci-java = [
                "env"
                "java"
              ];
              ci-lint = [
                "env"
                "lint"
              ];
              ci-python = [
                "env"
                "base"
                "rust-min"
                "python"
              ];
              ci-release = [
                "env"
                "base"
                "rust-min"
                "dotnet"
                "cpp"
                "release"
              ];
              ci-rust = [
                "env"
                "base"
                "rust"
              ];
              ci-ts = [
                "env"
                "base"
                "rust-src"
                "wasm"
                "ts"
              ];
              ci-unreal = [
                "env"
                "base"
                "rust-min"
                "unreal"
              ];
            };
          };

          # --- [OUTPUTS] ------------------------------------------------------------------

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
