{
  inputs,
  lib,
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
      mingw = pkgs.stdenvNoCC.mkDerivation (final: {
        pname = "llvm-mingw";
        version = "20261215";
        src = pkgs.fetchurl {
          url = "https://github.com/mstorsjo/llvm-mingw/releases/download/${final.version}/llvm-mingw-${final.version}-ucrt-ubuntu-22.04-x86_64.tar.xz";
          hash = "sha256-f06UxMOiJkTVXRYcFcPAy0quI3OoOvh+Rgu4wK9wWL4=";
        };
        nativeBuildInputs = [ pkgs.autoPatchelfHook ];
        buildInputs = [
          pkgs.stdenv.cc.cc.lib
          pkgs.zlib
          pkgs.zstd
        ];
        dontStrip = true;
        dontAutoPatchelf = true;
        postFixup = ''autoPatchelf "$out"/bin "$out"/lib/*.so.*'';
        installPhase = ''
          mkdir -p "$out"
          cp -a bin lib include {generic,x86_64,aarch64}-w64-mingw32 "$out/"
          rm -r "$out"/bin/{i686-*,armv7-*,arm64ec-*,aarch64-*-widl,x86_64-*-widl,lldb*,clangd} "$out"/lib/liblldb*
        '';
      });
      pythonBuild = {
        nativeLibs = [
          pkgs.hdf5_2
          llvmPackages.openmp
        ];
        variables.HDF5_DIR = "@native@";
      }
      // lib.optionalAttrs isDarwin { compiler = llvmPackages.stdenv.cc; };
      uvSteps = {
        default = {
          name = "uv";
          project = ".";
        };
        blender = {
          name = "blender";
          inherit (config.devEnvs.blender.python) project;
        };
      };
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
            CALLER_PLATFORM = "\${CALLER_PLATFORM:-${pkgs.stdenv.hostPlatform.node.platform}}";
            CF_QUIET = "1";
            CLOUDFLARE_DEV_REGISTRY_PATH = "$CACHE_DIR/cloudflare/registry";
            DPRINT_CACHE_DIR = "$XDG_CACHE_HOME/dprint";
            DOPPLER_CONFIG = "dev";
            DOPPLER_PROJECT = "rasm";
            DPRINT_NODE_MODULES_CACHE = "0";
            HK_CACHE_DIR = "$CACHE_DIR/hk";
            LANG = "en_US.UTF-8";
            NODE_OPTIONS = "--disable-warning=ExperimentalWarning";
            NX_ISOLATE_PLUGINS = "false";
            NX_PARALLEL = "\${NX_PARALLEL:-$(${lib.getExe' pkgs.coreutils "nproc"})}";
            SHELLCHECK_OPTS = "--enable=all --exclude=SC2249 --external-sources --shell=bash";
            TOMBI_CACHE_HOME = "$XDG_CACHE_HOME/tombi";
            TZ = "America/Chicago";
          };
          links.assets = ''$(git -C "$PRJ_ROOT" rev-parse --path-format=absolute --git-common-dir)/../../Rasm-Assets'';
        };

        # --- [TEXT]

        fonts.variables.FONTCONFIG_FILE = "${inputs.self.packages.x86_64-linux.fonts}/fonts.conf";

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
            GHIDRA_JAVA_OPTIONS = "-Dapplication.cachedir=$CACHE_DIR/ghidra/cache -Dapplication.tempdir=$CACHE_DIR/ghidra/tmp";
            JAVAC_PLUGINS = pkgs.local.javac-plugins.classpath;
          };
        };

        # --- [NATIVE]

        native-build = {
          requires = [ "base" ];
          cpp.vcpkg = false;
          variables = {
            PKG_CONFIG_PATH = lib.makeSearchPathOutput "dev" "lib/pkgconfig" (
              [ pkgs.proj ] ++ lib.optional isLinux pkgs.openblasCompat
            );
            PROJ_NETWORK = "ON";
            TOOLCHAIN_LTO_CACHE_DIR = "$XDG_CACHE_HOME/llvm/lto";
          }
          // lib.optionalAttrs isDarwin {
            LIBCXX_HEADERS = "${sysroot}/include/c++/v1";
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
            environmentIdentity = lib.optional isDarwin pkgs.local.rhino-sdk-cpp;
          };
          packages = [ pkgs.local.ctcache ] ++ lib.optional isDarwin pkgs.gnused;
          variables = {
            CLANG_TIDY_LAUNCHER = "${lib.getExe pkgs.local.ctcache};";
          }
          // lib.optionalAttrs isDarwin { RHINO_SDK_CPP_ROOT = "${pkgs.local.rhino-sdk-cpp}"; };
        };

        clang = {
          packages = [ sysroot ];
          variables = {
            CLANG_PATH = lib.getExe' sysroot "clang";
            LIBCLANG_PATH = "${sysroot}/lib";
          };
        };

        rust-build = {
          requires = [ "base" ];
          rust.components = [ ];
        };

        rust = {
          requires = [
            "native-build"
            "rust-build"
            "clang"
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
          }
          // lib.optionalAttrs isLinux { RhinoApplication = "${pkgs.local.rhino-linux}/lib/rhino3d"; };
          links.".cache/nuget-local" = "${config.packages.nuget-local}";
        };

        dotnet-diagnostics = {
          requires = [ "base" ];
          setup.dumps = ''mkdir -p "$ARTIFACTS_DIR/dotnet"'';
          packages = [
            pkgs.local.dotnet-dump
            pkgs.local.dotnet-counters
            pkgs.local.dotnet-stack
            pkgs.local.dotnet-trace
            pkgs.local.ilspycmd
          ];
          variables = {
            DOTNET_DbgEnableMiniDump = "1";
            DOTNET_DbgMiniDumpName = "$ARTIFACTS_DIR/dotnet/%e.dmp";
            DOTNET_DbgMiniDumpType = "1";
            DOTNET_EnableCrashReport = "1";
          };
        };

        # --- [APPLE]

        swift = {
          requires = [ "base" ];
          swift = { };
          variables = {
            SWIFT_BACKTRACE = "enable=yes,interactive=no,warnings=suppressed";
          }
          // lib.optionalAttrs isDarwin {
            NODE_SEA_EXECUTABLE = lib.getExe pkgs.local.nodejs-standalone;
          }
          // lib.optionalAttrs isLinux {
            MACOS_RESOURCE_DIR = "${pkgs.linkFarm "macos-resource-dir" (
              lib.genAttrs [ "apinotes" "clang" "module.modulemap" "shims" ] (
                name: "${pkgs.local.swift-toolchain}/lib/swift/${name}"
              )
            )}";
            MACOS_SDKROOT =
              let
                darwin = inputs.nixpkgs.legacyPackages.aarch64-darwin;
                sdk = lib.findFirst (n: darwin ? "apple-sdk_${toString n}") (throw "no apple-sdk_* in nixpkgs") (
                  lib.reverseList (lib.range 1 99)
                );
              in
              "${darwin."apple-sdk_${toString sdk}".src}";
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
            METAL_ANALYZER_CACHE_DIR = "$CACHE_DIR/metal-analyzer";
          };
          setup = lib.optionalAttrs isDarwin {
            clangd = {
              needs = [
                "pnpm"
                "vcpkg"
              ];
              run = "nx configure rasm -c xcode-lint";
            };
          };
        };

        # --- [PYTHON]

        python-tools =
          let
            inherit (pkgs.local) blender-daily blender-ext;
            bundled = lib.meta.availableOn pkgs.stdenv.hostPlatform blender-daily;
          in
          {
            requires = [
              "native-build"
              "fonts"
            ];
            packages = [
              blender-ext
              pkgs.local.ruff
              pkgs.local.ty
            ]
            ++ lib.optional bundled blender-daily
            ++ lib.optional (isLinux && isx86_64) pkgs.weston;
            variables = {
              BLENDER_BUILD_HASH = blender-ext.buildHash;
            }
            // lib.optionalAttrs bundled { BLENDER_BIN = lib.getExe blender-daily; };
          };

        python = {
          requires = [ "python-tools" ];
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
          packages = lib.optional (isDarwin || isx86_64) pkgs.local.fontspector;
          variables = {
            FOUNDRY_CACHE_DIR = "$CACHE_DIR/foundry";
            FOUNDRY_OUTPUT_DIR = "$ARTIFACTS_DIR/foundry";
          };
        };

        blender = {
          requires = [
            "python-tools"
            "dotnet"
            "clang"
          ];
          python = pythonBuild // {
            project = "libs/python/blender";
          };
          variables = {
            MAHAK_SOURCE = "$PRJ_ROOT/libs/cpp";
            MAHAK_WORKER = "navgan run -- flakenv exec --dev-shell blender -- sh -c";
            MAHAK_WORKERS = "48";
          };
        };

        # --- [WEB]

        browser =
          let
            inherit (pkgs.local) playwright-nix-ld;
            packages = lib.optional isLinux playwright-nix-ld;
            loader = lib.optionalString isLinux (lib.getExe playwright-nix-ld);
          in
          {
            requires = [
              "base"
              "fonts"
            ];
            inherit packages;
            libraries = packages;
            variables = {
              PLAYWRIGHT_TRANSFORM_CACHE_DIR = "$CACHE_DIR/playwright/transform";
            }
            // lib.optionalAttrs isLinux playwright-nix-ld.variables
            // lib.optionalAttrs isDarwin {
              PLAYWRIGHT_BROWSERS_PATH = "\${PLAYWRIGHT_BROWSERS_PATH:-$XDG_CACHE_HOME/ms-playwright}";
            };
            setup.browsers = {
              needs = [ "pnpm" ];
              run = ''
                stamp_file="$PLAYWRIGHT_BROWSERS_PATH/.stamp"
                key="$(playwright --version):${loader}"
                ${lib.optionalString isLinux ''test -e "$PLAYWRIGHT_BROWSERS_PATH/nix-ld" && ''}test "$(cat "$stamp_file" 2>/dev/null || true)" = "$key" && exit 0
                mkdir -p "$PLAYWRIGHT_BROWSERS_PATH"
                playwright install chromium firefox webkit
                ${loader}
                printf '%s\n' "$key" > "$stamp_file.$$" && mv -f "$stamp_file.$$" "$stamp_file"
              '';
            };
          };

        ts = {
          requires = [ "base" ];
          packages = [
            config.packages.claude-code
            pkgs.local.docker-client
            pkgs.regctl
            pkgs.dash
            pkgs.zsh
          ]
          ++ lib.optionals isDarwin [
            pkgs.coreutils
            pkgs.findutils
          ]
          ++ lib.optional isLinux pkgs.lsof;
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

        windows = lib.mkIf (isLinux && isx86_64) {
          requires = [ "cpp" ];
          dotnet = { };
          variables.LLVM_MINGW = "${mingw}";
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
            pkgs.local.pandoc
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
          "vitest"
        ];
        sysctl = {
          "kernel.perf_event_paranoid" = 1;
          "kernel.yama.ptrace_scope" = 0;
          "net.ipv6.conf.default.addr_gen_mode" = 1;
        };
        warm = [ "nx show projects" ];
        definition = rec {
          project.name = "rasm";
          sandbox.environment = project.name;
          base.environment = "bp-builder";
          sync.history = "full";
          run = {
            github_token = true;
            pass_env = [
              "CALLER_PLATFORM"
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
            env.__VITE_ADDITIONAL_SERVER_ALLOWED_HOSTS = ".on.boat.dev";
          };
          ensure = [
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
          ]
          ++ lib.mapAttrsToList (shell: step: {
            name = "${step.name}-members";
            key_files = [
              ".config/nix/shells.nix"
              "flake.lock"
            ]
            ++ map (
              member: lib.removePrefix "/" (toString (/. + "/${step.project}/${member}/pyproject.toml"))
            ) (lib.importTOML (../.. + "/${step.project}/pyproject.toml")).tool.uv.workspace.members;
            run = "flakenv exec --dev-shell ${shell} -- dev-setup ${step.name}";
          }) uvSteps;
        };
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
        rustc-source =
          let
            date = lib.removePrefix "nightly-" (lib.importTOML ../../rust-toolchain.toml).toolchain.channel;
          in
          pkgs.runCommand "rustc-nightly-${date}-src"
            {
              src = pkgs.fetchurl {
                url = "https://static.rust-lang.org/dist/${date}/rustc-nightly-src.tar.xz";
                hash = "sha256-V9U5nJSgfQs0IXQDnzWcV2lbd9YqomkEDeXYRIGN1uQ=";
              };
            }
            ''
              mkdir -p "$out"
              tar -xf "$src" -C "$out" --strip-components=1 --exclude='*/src/llvm-project'
            '';
      }
      // lib.optionalAttrs (isLinux && isx86_64) {
        fonts =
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
          in
          portable.runCommand "fonts" { nativeBuildInputs = [ portable.xmlstarlet ]; } ''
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
        folders = pkgs.linkFarm "windows-toolchain-folders" ({
          inherit (config.devEnvs.dotnet.variables)
            NUGET_FALLBACK_PACKAGES
            NUGET_LOCAL_SOURCE
            RhinoMacAssemblies
            ;
          ClangSharpFeed = pkgs.local.clangsharp.feed;
        });
      };
    };
}
