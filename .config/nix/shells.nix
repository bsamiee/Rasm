{
  inputs,
  lib,
  withSystem,
  ...
}:
{
  perSystem =
    { config, pkgs, ... }:
    let
      inherit (pkgs.stdenv.hostPlatform) isDarwin isLinux isx86_64;
      inherit (config.devShells.default) versions;
      sysroot = pkgs.local.llvm-sysroot;
      inherit (sysroot) llvmPackages;
      blenderRoot = config.devEnvs.blender.python.project;
      pythonBuild = {
        nativeLibs = [
          pkgs.hdf5_2
          llvmPackages.openmp
        ];
        variables.HDF5_DIR = "@native@";
      }
      // lib.optionalAttrs isDarwin { compiler = llvmPackages.stdenv.cc; };
    in
    {
      # --- [FORMATTER]

      formatter = pkgs.nixfmt-tree;
      treefmt.flakeFormatter = false;

      # --- [ENVIRONMENTS]

      devEnvs = {

        # --- [WORKSPACE]

        base = {
          node = { };
          packages = [
            pkgs.ast-grep
            pkgs.bash
            pkgs.fd
            pkgs.gh
            pkgs.gh-token
            pkgs.git-lfs
            pkgs.hyperfine
            pkgs.jq
            pkgs.local.hk
            pkgs.local.uv
            pkgs.openssh
            pkgs.ripgrep
            pkgs.rsync
            pkgs.sd
            pkgs.yq-go
          ];
          variables = {
            ARTIFACTS_DIR = "$PRJ_ROOT/.artifacts";
            BUILDX_EXPERIMENTAL = "1";
            CACHE_DIR = "$PRJ_ROOT/.cache/.build";
            CF_QUIET = "1";
            CLOUDFLARE_DEV_REGISTRY_PATH = "$PRJ_ROOT/.cache/.build/cloudflare/registry";
            DPRINT_CACHE_DIR = "$XDG_CACHE_HOME/dprint";
            DOPPLER_CONFIG = "dev";
            DOPPLER_PROJECT = "rasm";
            DPRINT_NODE_MODULES_CACHE = "0";
            FOUNDRY_CACHE_DIR = "$PRJ_ROOT/.cache/.build/foundry";
            FOUNDRY_OUTPUT_DIR = "$PRJ_ROOT/.artifacts/foundry";
            HK_CACHE_DIR = "$PRJ_ROOT/.cache/.build/hk";
            HYPOTHESIS_STORAGE_DIRECTORY = "$PRJ_ROOT/.cache/.build/hypothesis";
            LANG = "en_US.UTF-8";
            NODE_OPTIONS = "--disable-warning=ExperimentalWarning";
            NX_ISOLATE_PLUGINS = "false";
            NX_PARALLEL = if isLinux then "100%" else "50%";
            SHELLCHECK_OPTS = "--enable=all --exclude=SC2249 --external-sources --shell=bash";
            SWIFT_BACKTRACE = "enable=yes,interactive=no,warnings=suppressed";
            TOMBI_CACHE_HOME = "$XDG_CACHE_HOME/tombi";
            TZ = "America/Chicago";
          };
          links.assets = ''$(git -C "$PRJ_ROOT" rev-parse --path-format=absolute --git-common-dir)/../../Rasm-Assets'';
        };

        # --- [TEXT]

        fonts.variables.FONTCONFIG_FILE =
          let
            portable = inputs.nixpkgs.legacyPackages.x86_64-linux;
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
            fonts = portable.runCommand "fonts" { nativeBuildInputs = [ portable.xmlstarlet ]; } ''
              root=${portable.fontconfig.out}/etc/fonts
              mkdir -p "$out/conf.d"
              ln -s "$root"/conf.d/*.conf "$out/conf.d/"
              rm "$out"/conf.d/{50-user,51-local}.conf
              xmlstarlet ed -d /fontconfig/dir -u /fontconfig/include -v "$out/conf.d" \
                ${
                  lib.concatMapStringsSep " " (path: "-s /fontconfig -t elem -n dir -v ${path}") fontDirectories
                } \
                "$root/fonts.conf" >"$out/fonts.conf"
            '';
          in
          "${fonts}/fonts.conf";

        # --- [JAVA]

        java = {
          requires = [ "base" ];
          java = {
            jdk = pkgs.jdk25;
            tools = [
              pkgs.pmd
              pkgs.google-java-format
            ];
          };
          packages = [
            pkgs.local.ghidra
            pkgs.local.javac-plugins
          ];
          variables = {
            GHIDRA_INSTALL_DIR = pkgs.local.ghidra.installDir;
            GHIDRA_JAVA_OPTIONS = "-Dapplication.cachedir=$PRJ_ROOT/.cache/.build/ghidra/cache -Dapplication.tempdir=$PRJ_ROOT/.cache/.build/ghidra/tmp";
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
            cpp.vcpkg = false;
            variables = {
              PKG_CONFIG_PATH = lib.makeSearchPathOutput "dev" "lib/pkgconfig" (
                [ pkgs.proj ] ++ lib.optional isLinux pkgs.openblasCompat ++ lib.optional isDarwin openpbr
              );
              PROJ_NETWORK = "ON";
              TOOLCHAIN_LTO_CACHE_DIR = "$XDG_CACHE_HOME/llvm/lto";
            }
            // lib.optionalAttrs isDarwin {
              XCODE_XCCONFIG_FILE = "$PRJ_ROOT/.config/xcode/xcode.xcconfig";
            };
          };

        cpp = {
          requires = [ "native-build" ] ++ lib.optional isDarwin "swift";
          cpp = {
            environmentPackages = [
              sysroot
              (lib.getBin llvmPackages.llvm)
              pkgs.sqlite
            ];
            environmentIdentity = [ pkgs.local.ctcache ] ++ lib.optional isDarwin pkgs.local.rhino-sdk-cpp;
          };
          packages = [ pkgs.local.ctcache ];
          variables = lib.optionalAttrs isDarwin { RHINO_SDK_CPP_ROOT = "${pkgs.local.rhino-sdk-cpp}"; };
        };

        rust-build = {
          requires = [ "base" ];
          rust.components = [ ];
        };

        rust = {
          requires = [
            "native-build"
            "rust-build"
          ];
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
            LIBCLANG_PATH = "${sysroot}/lib";
            RUST_BACKTRACE = "1";
            RUST_LIB_BACKTRACE = "0";
          };
        };

        unreal = {
          requires = [ "native-build" ];
          cpp = { };
        };

        # --- [DOTNET]

        dotnet = {
          requires = [
            "base"
            "fonts"
          ];
          dotnet = { };
          packages = [
            pkgs.local.yak
            pkgs.local.svg_to_ico
            pkgs.local.clangsharp
            pkgs.resvg
          ];
          variables = rec {
            MonoWindowsForms = "${config.packages.mono-windows-forms}/System.Windows.Forms.dll";
            NUGET_FALLBACK_PACKAGES = NUGET_LOCAL_SOURCE;
            NUGET_LOCAL_SOURCE = "${config.packages.nuget-local}";
            RhinoMacAssemblies = "${pkgs.local.rhino-sdk-dotnet.macAssemblies}";
          };
          links.".cache/nuget-local" = "${config.packages.nuget-local}";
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
          setup.dumps = ''mkdir -p "$PRJ_ROOT/.artifacts/dotnet"'';
          packages = [
            pkgs.local.dotnet-dump
            pkgs.local.dotnet-counters
            pkgs.local.dotnet-stack
            pkgs.local.dotnet-trace
            pkgs.local.ilspycmd
          ];
          variables = {
            DOTNET_DbgEnableMiniDump = "1";
            DOTNET_DbgMiniDumpName = "$PRJ_ROOT/.artifacts/dotnet/%e.dmp";
            DOTNET_DbgMiniDumpType = "1";
            DOTNET_EnableCrashReport = "1";
          };
        };

        # --- [APPLE]

        swift = {
          requires = [ "base" ];
          swift = { };
          variables =
            lib.optionalAttrs isDarwin {
              NODE_SEA_EXECUTABLE = lib.getExe pkgs.local.nodejs-standalone;
            }
            // lib.optionalAttrs isLinux {
              MACOS_RESOURCE_DIR = "${pkgs.linkFarm "macos-resource-dir" (
                lib.genAttrs [ "apinotes" "clang" "module.modulemap" "shims" ] (
                  name: "${pkgs.local.swift-toolchain}/lib/swift/${name}"
                )
              )}";
              MACOS_SDKROOT = "${inputs.nixpkgs.legacyPackages.aarch64-darwin.apple-sdk_27.src}";
            };
        };

        apple = {
          requires = [
            "ts"
            "cpp"
            "swift"
          ];
          packages = lib.optionals isDarwin [
            pkgs.local.app-store-connect
            pkgs.local.metal-analyzer
            pkgs.local.rclone
            pkgs.local.sparkle-tools
            pkgs.local.swiftlint
          ];
          variables = lib.optionalAttrs isDarwin {
            METAL_ANALYZER_CACHE_DIR = "$PRJ_ROOT/.cache/.build/metal-analyzer";
          };
        };

        # --- [PYTHON]

        python = {
          requires = [
            "native-build"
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
          packages = [
            pkgs.local.blender-ext
            pkgs.local.ruff
            pkgs.local.ty
          ]
          ++ lib.optional (isDarwin || isx86_64) pkgs.local.fontspector;
        };

        blender = {
          requires = [
            "native-build"
            "dotnet"
          ];
          python = pythonBuild // {
            project = "libs/python/blender";
          };
          packages = [
            pkgs.local.blender-ext
            pkgs.local.ruff
            pkgs.local.ty
          ]
          ++ lib.optional (isLinux && isx86_64) pkgs.local.blender-daily-linux;
          variables.BLENDER_BUILD_HASH = pkgs.local.blender-daily-linux.buildHash or null;
        };

        # --- [WEB]

        browser = {
          requires = [
            "base"
            "fonts"
          ];
          variables = {
            PLAYWRIGHT_BROWSERS_PATH =
              if isDarwin then "$HOME/Library/Caches/ms-playwright" else "$XDG_CACHE_HOME/ms-playwright";
            PLAYWRIGHT_TRANSFORM_CACHE_DIR = "$PRJ_ROOT/.cache/.build/playwright/transform";
          };
          setup.browsers = {
            needs = [ "pnpm" ];
            run = "playwright install chromium firefox webkit";
          };
        };

        ts = {
          requires = [ "base" ];
          packages = [
            config.packages.claude-code
            pkgs.local.mq
            pkgs.local.docker-client
            pkgs.regctl
            pkgs.dash
            pkgs.zsh
          ];
        };

        # --- [DELIVERY]

        deploy = {
          requires = [ "base" ];
          packages = [
            pkgs._1password-cli
            pkgs.doppler
            pkgs.local.boat
            pkgs.local.pulumi
          ];
        };

        release.requires = [
          "python"
          "dotnet"
          "cpp"
          "rust-build"
        ]
        ++ lib.optional isDarwin "apple";

        # --- [DEBUGGING]

        derang = {
          requires = [
            "rust"
            "dotnet"
            "python"
          ];
          packages = [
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

        # --- [SHELLS]

        default = {
          requires = [
            "java"
            "rust"
            "dotnet"
            "dotnet-diagnostics"
            "python"
            "cpp"
            "swift"
            "ts"
            "browser"
            "deploy"
          ]
          ++ lib.optional isDarwin "apple";
          packages = [
            (pkgs.callPackage inputs.arbitre-recipe.outPath { })
            pkgs.gersemi
            pkgs.gh-actions-lock
            pkgs.local.jscpd
            pkgs.local.pkl
            pkgs.local.tombi
            pkgs.nixfmt
            pkgs.shellcheck
            pkgs.shfmt
          ];
          variables = {
            CATCH2_CMAKE = "${pkgs.catch2_3.src}/extras/Catch.cmake";
            DERANG_DEV_SHELL = "debug";
          };
          links.".cache/editor-tools" = "${config.devShells.default.editorTools}";
        };
        debug.requires = [
          "default"
          "derang"
        ];
        metal.requires = [
          "dotnet"
          "dotnet-diagnostics"
          "apple"
        ];
        rhino.requires = [
          "dotnet"
          "dotnet-diagnostics"
          "cpp"
        ];
      };

      # --- [SANDBOX]

      devSandbox = {
        docker = true;
        programs = [
          "nx"
          "pytest"
          "tsc"
          "vitest"
        ]
        ++ lib.optional isLinux "oxlint";
        sysctl = {
          "kernel.perf_event_paranoid" = 1;
          "kernel.yama.ptrace_scope" = 0;
          "net.ipv6.conf.default.addr_gen_mode" = 1;
        };
        warm = [ "nx show projects" ];
        definition = {
          project.name = "rasm";
          sandbox.environment = "rasm";
          sync.history = "full";
          build.output_dirs = [
            ".artifacts"
            ".cache/.build"
          ];
          run = {
            pass_env = [
              "CI"
              "NX_BASE"
              "NX_HEAD"
              "NX_SKIP_NX_CACHE"
              "NX_VERBOSE_LOGGING"
              "REMOTE_PLATFORMS"
              "BENCH_BATCHES"
              "DOPPLER_TOKEN"
              "GH_TOKEN"
              "GITHUB_REF"
              "GITHUB_SHA"
              "GOOGLE_CREDENTIALS"
            ];
            shards = {
              "nx affected" = [ "--shard=<index>/<count>" ];
              "nx run-many" = [ "--shard=<index>/<count>" ];
            };
            env = {
              BLENDER_BIN = withSystem "x86_64-linux" (
                { pkgs, ... }: builtins.unsafeDiscardStringContext (lib.getExe pkgs.local.blender-daily-linux)
              );
              CALLER_PLATFORM = pkgs.stdenv.hostPlatform.node.platform;
              CARGO_INCREMENTAL = "1";
              NODE_COMPILE_CACHE = "$HOME/.cache/node-compile-cache";
              __VITE_ADDITIONAL_SERVER_ALLOWED_HOSTS = ".on.boat.dev";
            };
          };
          setup = [
            {
              name = "machine-id";
              runs_on = "sandbox";
              check = ''cmp -s "$HOME/.local/state/machine-id" /etc/machine-id'';
              run = ''
                set -eu
                kept="$HOME/.local/state/machine-id"
                test -s "$kept" || install -D -m 444 /etc/machine-id "$kept"
                sudo mount --bind "$kept" /etc/machine-id
              '';
            }
          ];
          ensure = [
            {
              name = "browser-libraries";
              runs_on = "sandbox";
              check = "dpkg -s libgstreamer-plugins-bad1.0-0 >/dev/null 2>&1";
              run = "flakenv exec -- playwright install-deps webkit";
            }
            {
              name = "codegen";
              key_files = [
                "infra/Pulumi.json"
                "**/codegen.ts"
              ];
              timeout_seconds = 1800;
              run = "flakenv exec -- nx run-many -t codegen -p 'tag:npm:*' || echo 'codegen failed, so type-aware rules of `hk` read the sources generated before' >&2";
            }
            {
              name = "assets";
              check = "test -e ../Rasm-Assets/fonts/perso-arabic/corpus.toml";
              run = ''
                set -eu
                test -d ../Rasm-Assets || git clone --filter=blob:none --sparse https://github.com/bsamiee/Rasm-Assets ../Rasm-Assets
                git -C ../Rasm-Assets sparse-checkout set --no-cone /fonts/perso-arabic/corpus.toml /fonts/perso-arabic/naskh/Bawwab/Bawwab-Regular.ttf /fonts/perso-arabic/naskh/Mansub/Mansub-Regular.ttf
                git -C ../Rasm-Assets pull --ff-only
              '';
            }
            {
              name = "rhino";
              runs_on = "sandbox";
              timeout_seconds = 900;
              check = "dpkg -s rhino3d rhino-compute aspnetcore-runtime-10.0 >/dev/null 2>&1";
              run = ''
                set -eu
                packages="$(mktemp -d)"
                curl -fsSL --output-dir "$packages" --remote-name-all ${
                  withSystem "x86_64-linux" (
                    { pkgs, ... }:
                    lib.concatMapStringsSep " " (package: lib.head package.src.urls) [
                      pkgs.local.rhino-linux
                      pkgs.local.rhino-compute
                    ]
                  )
                }
                sudo apt-get update
                sudo DEBIAN_FRONTEND=noninteractive apt-get install -y --allow-downgrades "$packages"/*.deb aspnetcore-runtime-10.0
              '';
            }
          ];
        };
      };

      # --- [PACKAGES]

      packages = {
        nuget-local = pkgs.symlinkJoin {
          name = "nuget-local";
          paths = [
            pkgs.local.clangsharp.feed
            pkgs.local.language-ext
            pkgs.local.rhino-sdk-dotnet
          ];
        };
        mono-windows-forms = pkgs.runCommand "mono-windows-forms-${pkgs.mono.version}" { } ''
          install -D -m 444 -t "$out" ${pkgs.mono}/lib/mono/gac/System.Windows.Forms/*/System.Windows.Forms.dll
        '';
        rustc-source =
          let
            date = lib.removePrefix "nightly-" (lib.importTOML ../../rust-toolchain.toml).toolchain.channel;
          in
          pkgs.runCommand "rustc-nightly-${date}-src"
            {
              src = pkgs.fetchurl {
                url = "https://static.rust-lang.org/dist/${date}/rustc-nightly-src.tar.xz";
                hash = "sha256-TSjsDysM35eCnMcddOQunzxeZDrGzdF+tYB1ZOmIdRE=";
              };
            }
            ''
              mkdir -p "$out"
              tar -xf "$src" -C "$out" --strip-components=1 --exclude='*/src/llvm-project'
            '';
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
          inherit (config.devEnvs.dotnet.variables)
            NUGET_FALLBACK_PACKAGES
            NUGET_LOCAL_SOURCE
            RhinoMacAssemblies
            ;
        };
      };
    };
}
