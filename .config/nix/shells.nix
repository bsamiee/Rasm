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
      profiles = withSystem "x86_64-linux" (
        { config, ... }:
        lib.mapAttrs (_: shell: builtins.unsafeDiscardStringContext shell.profile) config.devShells
      );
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
            ROSLYN_CACHE_PATH = "$PRJ_ROOT/.cache/.build/roslyn";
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
          variables = lib.optionalAttrs isDarwin {
            NODE_SEA_EXECUTABLE = lib.getExe pkgs.local.nodejs-standalone;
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
            run = "playwright install chromium firefox";
          };
        };

        ts = {
          requires = [ "base" ];
          variables.AFTER_EFFECTS_REFERENCE = "${inputs.aftereffects-reference}/src/pages/after-effects-api";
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
        drivers = isLinux;
        docker = true;
        programs = [
          "nx"
          "npx"
          "tsc"
          "vitest"
          "pytest"
          pkgs.local.docker-client
        ]
        ++ lib.optionals isLinux [
          "oxlint"
          pkgs.local.ty
        ];
        definition = {
          project.name = "rasm";
          sandbox = {
            machine = "large";
            environment = "rasm";
          };
          sync.history = "full";
          build.output_dirs = [
            ".artifacts"
            ".cache/.build"
          ];
          run = {
            script = "flakenv exec --";
            github_token = true;
            pass_env = [
              "CI"
              "NX_BASE"
              "NX_HEAD"
              "NX_SKIP_NX_CACHE"
              "NX_VERBOSE_LOGGING"
              "BENCH_BATCHES"
              "DOPPLER_TOKEN"
              "GH_TOKEN"
              "GITHUB_REF"
              "GITHUB_SHA"
              "GOOGLE_CREDENTIALS"
            ];
            env = {
              BLENDER_BIN = withSystem "x86_64-linux" (
                { pkgs, ... }: builtins.unsafeDiscardStringContext (lib.getExe pkgs.local.blender-daily-linux)
              );
              CALLER_PLATFORM = pkgs.stdenv.hostPlatform.node.platform;
              CARGO_INCREMENTAL = "1";
              IMAGE_ROOTS = "$HOME/.local/share/pnpm /usr/local/cargo $HOME/.nuget/packages $PWD/.venv $PWD/${blenderRoot}/.venv";
              NODE_COMPILE_CACHE = "$HOME/.cache/node-compile-cache";
              OTEL_EXPORTER_OTLP_TIMEOUT = "2000";
              OTEL_RESOURCE_ATTRIBUTES = "host.name=boat,boat.sandbox.name=$BOATPARTY_MEMBER";
              UV_LINK_MODE = "copy";
              UV_NO_CACHE = "1";
              __VITE_ADDITIONAL_SERVER_ALLOWED_HOSTS = ".on.boat.dev";
              pnpm_config_store_dir = "$HOME/.local/share/pnpm/store";
            };
          };
          setup = [
            {
              name = "machine-id";
              check = ''cmp -s "$HOME/.local/state/machine-id" /etc/machine-id'';
              run = ''
                set -eu
                kept="$HOME/.local/state/machine-id"
                test -s "$kept" || install -D -m 444 /etc/machine-id "$kept"
                sudo mount --bind "$kept" /etc/machine-id
              '';
            }
            {
              name = "images";
              check = ''find "$HOME/.local/images" -name '*.sqsh' 2>/dev/null | xargs -r -d '\n' -n1 basename -s .sqsh | xargs -r -d '\n' -n1 systemd-escape -u -p | xargs -r -d '\n' -n1 mountpoint -q'';
              run = ''
                set -eu
                attach() {
                    target="$(systemd-escape -u -p "$(basename -s .sqsh "$1")")"
                    lower="/run/images$target"
                    upper="/var/tmp/images$target"
                    sudo mkdir -p "$lower" "$upper/upper" "$upper/work"
                    mkdir -p "$target" 2>/dev/null || sudo mkdir -p "$target"
                    mountpoint -q "$lower" || sudo mount -t squashfs -o loop,ro "$1" "$lower"
                    sudo chown --reference="$lower" "$upper/upper"
                    sudo chmod --reference="$lower" "$upper/upper"
                    mountpoint -q "$target" || sudo mount -t overlay overlay -o "lowerdir=$lower,upperdir=$upper/upper,workdir=$upper/work" "$target"
                }
                find "$HOME/.local/images" -name '*.sqsh' | while read -r image; do attach "$image"; done
              '';
            }
            {
              name = "sysctl";
              run = "sudo sysctl -q --system";
            }
          ];
          ensure = [
            {
              name = "snapshot-scope";
              check = ''test -f "$HOME/.boatignore"'';
              run = ''
                set -eu
                printf '%s\n' $IMAGE_ROOTS | grep -v "^$HOME/" | while read -r root; do
                    sudo install -d -o "$(id -u)" -g "$(id -g)" "$root"
                done
                {
                    printf '%s\n' $IMAGE_ROOTS | grep "^$HOME/" | sed "s|^$HOME||; s|\$|/|"
                    printf '/%s/.cache/.build/**/incremental/\n' "''${PWD#"$HOME"/}"
                } > "$HOME/.boatignore"
              '';
            }
            {
              name = "workspace";
              key_files = [
                "pnpm-lock.yaml"
                "uv.lock"
              ];
              timeout_seconds = 3600;
              check = ''
                test -x .venv/bin/python && test -d node_modules && git ls-files -z -- package.json '*/package.json' |
                    perl -MFile::Basename -0ne 'chomp; s{package\.json$}{node_modules}; for (glob("$_/* $_/\@*/*")) { my $t = readlink // next; my $p = $t =~ m{^/} ? $t : dirname("$ENV{PWD}/$_") . "/$t"; 1 while $p =~ s{/[^/]+/\.\./}{/}; index($p, "$ENV{pnpm_config_store_dir}/") or -f "$p/package.json" or exit 1 }'
              '';
              run = ''
                [ "''${BOATPARTY_ENSURE_REPAIR:-0}" = 0 ] || git ls-files -z -- package.json '*/package.json' | xargs -0 dirname -z | xargs -0 -I{} rm -rf {}/node_modules
                : ${profiles.default}
                flakenv exec -- dev-setup
              '';
            }
            {
              name = "codegen";
              key_files = [
                "flake.lock"
                "infra/Pulumi.json"
                "pnpm-lock.yaml"
              ];
              timeout_seconds = 1800;
              run = "flakenv exec -- nx run-many -t codegen -p 'tag:npm:*' || echo 'codegen failed, so type-aware rules of `hk` read the sources generated before' >&2";
            }
            {
              name = "sysctl-file";
              check = "test -f /etc/sysctl.d/90-sandbox.conf";
              run = ''printf '%s\n' 'kernel.perf_event_paranoid = 1' 'kernel.yama.ptrace_scope = 0' | sudo tee /etc/sysctl.d/90-sandbox.conf >/dev/null && sudo sysctl -q --system'';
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
              name = "blender";
              key_files = [ "${blenderRoot}/uv.lock" ];
              timeout_seconds = 1800;
              check = "test -x ${blenderRoot}/.venv/bin/python";
              run = ''
                : ${profiles.blender}
                flakenv exec --dev-shell blender -- dev-setup ${baseNameOf blenderRoot}
              '';
            }
          ];
          base = {
            max_age_hours = 24;
            warm = ''
              set -eu
              flakenv exec -- nx show projects >/dev/null
              flakenv exec -- cargo fetch --locked
              flakenv exec -- pnpm store prune
              mkdir -p "$HOME/.local/images"
              pack() {
                  image="$HOME/.local/images/$(systemd-escape -p "$1")"
                  sudo mksquashfs "$1" "$image.new" -comp zstd -Xcompression-level 3 -b 1M -noappend -no-progress -quiet
                  sudo chown "$(id -u):$(id -g)" "$image.new"
                  mv "$image.new" "$image.sqsh"
                  mountpoint -q "$1" || sudo find "$1" -mindepth 1 -delete
              }
              for root in $IMAGE_ROOTS; do pack "$root"; done
            '';
          };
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
