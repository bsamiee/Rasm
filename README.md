# [RASM]

Rasm is a polyglot monorepo with macOS-first development and portable code and tooling for Linux and Windows.

## [01]-[LAYOUT]

Folders name categories down to a project, the first folder holding a manifest, and folders inside a project group its own concepts:

```text
Rasm/
├── products/
│   ├── apps/                 # Projects based on other vendors' applications
│   ├── developer/
│   ├── ai/
│   ├── macos/
│   ├── cli/
│   └── web/
├── libs/                     # Packages by language, then category
│   ├── cpp/
│   ├── dotnet/
│   ├── python/
│   ├── rust/
│   ├── swift/
│   └── typescript/
├── tests/                    # Suites, benchmarks, and harnesses
│   ├── products/
│   ├── libs/
│   ├── tools/
│   ├── benchmarks/           # Benchmark suites by language, baselines, and ledger
│   ├── e2e/                  # Suites against a served or installed product
│   └── support/              # Test and benchmark harnesses by language
├── tools/                    # Checks other checkers lack
│   ├── ast-grep/             # Rules and outline catalogs per language
│   ├── conformance/          # Nx project graph and workspace files
│   ├── dylint/               # Rust
│   └── refurb/               # Python
├── assets/                   # Repo submodule durable assets no product owns
├── infra/                    # Pulumi programs for cloud resources and local services
├── plugins/                  # Agent harness plugins, shared or per host
├── docs/                     # Repo guidelines and standards
├── flake.nix                 # Development environments and CI toolchains
├── flake.lock                # Forge and toolchain inputs
├── Package.swift             # Swift workspace and central package catalog
├── nx.json                   # Nx plugins, release, and conformance
├── package.json              # TypeScript
├── pnpm-workspace.yaml       # TypeScript workspace and central package catalog
├── tsconfig.*                # TypeScript
├── vitest.config.ts          # TypeScript
├── .oxfmtrc.json             # TypeScript, JavaScript, and data files
├── pyproject.toml            # Python workspace and central package catalog
├── Workspace.slnx            # .NET workspace
├── global.json               # .NET
├── Directory.Packages.props  # .NET central package catalog
├── Directory.Build.props     # .NET
├── Directory.Build.targets   # .NET
├── NuGet.config              # .NET
├── CMakeLists.txt            # C++ workspace
├── CMakePresets.json         # C++
├── vcpkg.json                # C++ central package catalog
├── .clang-format             # C-family style
├── .clang-tidy               # C-family checks
├── .clangd                   # C++ compile database scope
├── sgconfig.yml              # ast-grep
├── .editorconfig
├── Cargo.toml                # Rust workspace and central package catalog
├── rust-toolchain.toml       # Rust
├── .cargo/                   # Rust
├── .github/
├── .config/                  # Tool configuration and Xcode workspace of every app and root package
├── .claude-plugin/           # Marketplace Claude Code and Codex read, written by nx sync from plugins/
├── .vscode/
├── CLAUDE.md                 # Agent standards, linked as AGENTS.md
├── LICENSE
└── README.md
```

## [02]-[PRINCIPLES]

- Each fact sits once in the file its tool reads, and every other use derives it
- Each concern has one mechanism, the same on every machine and in CI
- Tool behavior comes from its source and docs at the installed version, and configuration sets only what departs from it
- Checkers report every finding as an error
- Each ecosystem pins every version, root tooling included, in its root catalog and lock, and targets build from the committed lock
- Changes start from reading the file and log line their claim cites, as docs and reviews state facts those files contradict
- `Doppler` project `rasm` and 1Password `op` hold every secret
- SQL schemas reconcile live databases to owning types with no migration files, and drop or retype only what an owning type retires
- Use `docs/Naming.md` for identifier, file, and folder names in every language
- Use `docs/Quality.md` for choosing, writing, and running checks

## [03]-[DEVELOPMENT_ENVIRONMENTS]

[Flake](flake.nix) composes locked Forge tools and native libraries for Apple silicon macOS, arm64 Linux, and x86-64 Linux. Rust and language dependencies retain their workspace locks. On macOS, select Xcode with the SDK the workspace uses.

From the checkout root, prepare workspace dependencies, analyzers, hooks, and editor binaries, then enter the default environment.

```sh
nix run .#setup
nix develop
```

- Forge-managed shells use `flakenv` for directory activation. Run `flakenv allow` if prompted
- Use `flakenv exec -- <command>` from a harness. The shared terminal plugin calls `flakenv hook claude` for Claude Code sessions
- Use `nix run .#blender-setup -- blender` and `nix develop .#blender` for Blender's isolated Python environment from the checkout root
- `lib.devEnvRoutes` selects `blender` for members of the Blender lock and `default` elsewhere. Both shells derive tools from the same flake
- `nix build .#rustc-source --no-link --print-out-paths` prints Rust tool sources beside the toolchain's compiler and library sources
- Run `nix run .#editor-setup` to refresh the editor tool link at `.cache/editor-tools`. Use `docs/Python.md` for Python editor environments
- Use `docs/Workflows.md` for `ci-*` shells, matching setup apps, and the native Windows SDK actions

## [04]-[WORKSPACES]

Projects inherit versions and settings from their ecosystem root:

| [INDEX] | [ECOSYSTEM] | [VERSIONS]                                                 | [SETTINGS]                                                |
| :-----: | :---------- | :--------------------------------------------------------- | :-------------------------------------------------------- |
|  [01]   | TypeScript  | `pnpm-workspace.yaml` `catalog`, manifests name `catalog:` | `tsconfig.base.json`, project `types` and `lib`           |
|  [02]   | Python      | `requires-python`, root group catalog, member lower bounds | Root `[tool.*]`, `[tool.uv]` and `[tool.ty]` per uv root  |
|  [03]   | .NET        | `global.json`, root `Directory.*.props`                    | Root and folder `Directory.Build.props`, folder sets kind |
|  [04]   | Rust        | `rust-toolchain.toml`, `[workspace.dependencies]`          | `Cargo.toml` `[workspace.*]`, `.cargo/config.toml`        |
|  [05]   | Swift       | `xcode-select`, root `Package.swift` `dependencies`        | `Package.swift` `swiftSettings`                           |
|  [06]   | C++         | Forge LLVM and Rhino SDK, vcpkg `builtin-baseline`         | Root `CMakeLists.txt`, `CMakePresets.json` families       |

Ecosystem details where a host or tool decides:
- Python uses CPython 3.15 for the general workspace and CPython 3.13 for Blender. Forge supplies native libraries
- Host SDKs come from packages so every OS builds, checks, and packs host projects without installing the host (Unreal and native code aside)
- Projects compiling Metal sources build only on macOS; platform-limited projects record supported OSes in `metadata.platforms`
- `pack` places each `NativeLibrary` row's file under `runtimes/<rid>/native/` and refuses foreign runtime identifiers
- Rhino projects target `net10.0` while standalone tools target `net11.0`, defaulting to Release with embedded PDBs unless `-c debug` is requested
- ImageSharp projects route through `Rasm.Imaging`, signed by `.config/licenses/sixlabors.lic`
- Swift modules live in root `Package.swift` and build via `.config/xcode/Rasm.xcworkspace` (`Rasm-Package`, `-c asan`, `-c tsan`)
- `.config/xcode/xcode.xcconfig` enables Xcode compilation caching (`CompilationCachingDiskSizeLimit` `4G`); apps include `.config/xcode/app.xcconfig`
- C++ packages use preset families `llvm`, `xcode`, and `unreal` via `.config/cmake/toolchains/`; `xcode` detects `RHINO_SDK_CPP_ROOT`
- Forge supplies the macOS Rhino C++ SDK. `Directory.Build.props` declares the compatible RhinoCommon build range
- `Rasm.Rhino` and `Rasm.Metal` bind C headers via `.config/ClangSharp.targets`, and `.config/cmake/ports/oidn` patches OIDN Metal code
- Forge ClangSharp and the Windows SDK action both build the generator with `.config/patches/ClangSharp.patch`
- `.config/patches/ClangSharp.patch` escapes keyword enum members, strips enum names from members in any case, and binds `flag_enum` as `[Flags]`
- Unreal plug-ins sit beside their host `.uproject` and list C++ packages built with the engine compiler in `.uplugin` `nx.packages`
- Shared TypeScript UI, chat, and terminal SDKs live in `@rasm/web-ui`, `@rasm/chat`, and `@rasm/tui`

## [05]-[COMMANDS]

hk checks changed files and Nx runs project targets:
- `hk check` / `hk fix` -> checks or fixes uncommitted files (`<paths>` for named files, `--all` for every tracked file)
- `commit-msg` hook validates conventional commit type, scope against `nx show projects`, and absence of breaking markers
- `nx affected -t <target>` -> runs targets whose inputs changed since `origin/main` (uncommitted edits included)
- `nx <target> <project>` / `nx run-many -t <target>` -> runs targets; `-c` selects variants (`release`, `debug`, `headless`, `ui`, `asan`, `tsan`)
- Edits to `nx.json`, `.gitignore`, `.nxignore`, or `tsconfig.base.json` outside `paths` invalidate every task cache

Collapsed target names across every ecosystem:
- `check` reports and `fix` applies project checker diagnostics
- Root `rasm` exposes `check--{typescript,jscpd,python,rust,dotnet,cpp,conformance}`
- `build` compiles or bundles outputs; `pack` writes release archives (`.tgz`, `.whl`, `.nupkg`, `.yak`, `.zip`, `.dmg`, `.ccx`)
- `test` runs portable suites; `test-host` runs isolated host suites (Blender, Rhino, Metal); `bench` runs local benchmarks
- `configure` builds CMake preset trees and compile databases; `typegen` writes declarations (`cloudflare`, `claude-code`, `unreal`)
- `codegen` generates SDKs (`pulumi`) and Icon Composer documents (`swift`); `serve` and `preview` run local servers and DevTools workbenches
- `install` loads development builds into their local host or starts local services (`@rasm/infra:install`)
- `deploy` and `dry-run` apply or preview Pulumi stacks (`--stack=<name>`) or Chrome Web Store listings
- `upgrade` moves dependency pins and lockfiles forward; `clean` removes declared outputs (`clean -c cache` clears caches and runs `nx reset`)

Root workspace commands:
- `nx sync` -> updates executor schemas, plugin marketplaces, Xcode package schemes, and tsconfig `references` (never `--skip-sync`)
- `nx conformance:check` / `nx run rasm:check--conformance` -> checks graph and workspace rules in `tools/conformance/`
- `nx upgrade` -> updates dependency pins for inferred package and infrastructure targets. Use the Update pins workflow for Forge and Actions
- `nx clean` / `nx clean -c cache` -> removes outputs, caches, and workspace data
- `nx migrate <version>`, `nx migrate --run-migrations`, `pnpm dedupe` -> applies a new Nx release
- Use `docs/Nx.md` for plugin and `nx.json` rules, and `docs/Workflows.md` for CI, Deploy, Release, and Maintenance workflows

## [06]-[TESTING]

Suites under `tests/` separate unit and integration suites, end-to-end suites, benchmarks, and harnesses:
- `tests/{libs,products,tools}/` match source paths for unit and integration suites, omitting nested tool roots and plugin folders
- `tests/support/<lang>/` holds test and benchmark harnesses, and `tests/e2e/` holds suites against served or installed products
- Portable projects run on every OS; platform and host limits sit in `metadata.platforms` and `metadata.host` in place of custom tags
- C++ projects expose one configuration per available CMake preset (`nx test <project> -c asan`), defaulting to the first preset with tests
- Host suites bypass task caches (`cache: false`) and run directly through `test-host`:

| [INDEX] | [SUITE]                           | [NX_COMMAND]                                  |
| :-----: | :-------------------------------- | :-------------------------------------------- |
|  [01]   | Blender extension                 | `nx run rasm-extension-tests:test-host`       |
|  [02]   | Blender extension UI              | `nx run rasm-extension-tests:test-host -c ui` |
|  [03]   | Blender Darkroom queue            | `nx run rasm-darkroom-tests:test-host`        |
|  [04]   | RhinoCommon                       | `nx run Rasm.Rhino.Tests:test-host`           |
|  [05]   | Rasm.Rhino.Modeling               | `nx run Rasm.Rhino.Modeling.Tests:test-host`  |
|  [06]   | Grasshopper 2                     | `nx run Rasm.Grasshopper.Tests:test-host`     |
|  [07]   | Arches in Rhino                   | `nx run Arches.Tests:test-host`               |
|  [08]   | Darkroom in desktop Rhino for Mac | `nx run Darkroom.Installed.Tests:test-host`   |
|  [09]   | Apple silicon Metal               | `nx run Rasm.Metal.Tests:test-host`           |

Host prerequisites:
- Blender suites install the built ZIP in an isolated profile. Use the Linux host from the Blender shell or set `BLENDER_BIN` to an installed host
- Close interactive Rhino before licensed suites (`RhinoCore` owns main thread); pass `-c headless` for windowless Rhino cases
- Match Rhino major and build to the `RhinoSdkLine` lower bound in [Directory.Build.props](Directory.Build.props), which `rasm:upgrade--dotnet` moves
- Set `CYCLES_METAL_PROFILING=1` on `Darkroom.Installed.Tests:test-host` to assert Metal path-tracing dispatches, never in timing runs
- Use `docs/Python.md` for locked pytest environments, Blender profiles, and Python benchmarks

### [06.1]-[BENCHMARKS]

Benchmarks sit under `tests/benchmarks/<lang>/` beside `baselines/` and `ledger/` and run locally with caching and parallelism disabled:

| [INDEX] | [SUITE]                | [NX_COMMAND]                         | [ARTIFACTS]                                           |
| :-----: | :--------------------- | :----------------------------------- | :---------------------------------------------------- |
|  [01]   | Python libraries       | `nx bench rasm-libraries-bench`      | `.artifacts/pytest-benchmark/rasm-libraries-bench/`   |
|  [02]   | Python imaging         | `nx bench rasm-imaging-bench`        | `.artifacts/pytest-benchmark/rasm-imaging-bench/`     |
|  [03]   | .NET libraries         | `nx bench Rasm.Libraries.Benchmarks` | `.artifacts/dotnet/bench/Rasm.Libraries.Benchmarks/`  |
|  [04]   | Blender Darkroom queue | `nx bench rasm-darkroom-bench`       | `.artifacts/bench/blender/rasm-darkroom-bench/bench/` |
|  [05]   | TypeScript libraries   | `nx bench @rasm/bench-libraries`     | `.artifacts/vitest/@rasm/bench-libraries/bench/`      |
|  [06]   | Stylelint rules        | `nx bench @rasm/bench-stylelint`     | `.artifacts/vitest/@rasm/bench-stylelint/bench/`      |
|  [07]   | Nx workspace           | `nx bench @rasm/bench-nx`            | `.artifacts/bench/nx/`                                |
|  [08]   | Adobe hosts            | `nx bench @rasm/bench-adobe`         | `.artifacts/bench/adobe/`                             |

Runs compare with the committed baseline of their platform and architecture, failing on a regression or a missing benchmark:
- First runs on a platform and architecture without a baseline record one
- `-c update` records a new baseline and refuses one looser than `HEAD` without `--forceBaselineReset`
- `-c smoke` runs each benchmark once without a baseline and takes runner flags after `--`, which compared runs refuse as partial
- Blender benchmarks write `benchmark.json` into their configured host artifact directory

## [07]-[DELIVERY]

Products deliver locally through `install` and publicly through `nx release`, `attach`, and `nx-release-publish`:
- `install` replaces the product in the format its local host loads, through the host package manager where one owns installation
- `install` stages owned files before swapping them and preserves user data and settings
- Targets derive every deliverable from built outputs (store screenshots and promo tiles included)
- `doppler run --config release --command 'nx pack <app>'` signs and notarizes Mac `.dmg` archives when `ASC_API_*` secrets are set
- Apps declaring `SUFeedURL` publish Sparkle feeds via `nx-release-publish` (`rclone` to Cloudflare R2)
- Commit scopes name one exact `nx show projects` project or stay omitted so `nx release --skip-publish` versions each `release` project cleanly
- Release projects stay below `1.0.0`, where `feat` bumps patches and `commit-msg` refuses breaking markers
- New `release` projects start at `0.1.0` with manual annotated tag `<project>@0.1.0`
- `nx release <version> --projects=<projects> --skip-publish` promotes exact versions, `1.0.0` included
- `nx run-many -t attach -c release` creates missing GitHub Releases and uploads archives
- `nx run-many -t nx-release-publish -c release` uploads to npm, PyPI, NuGet, crates.io, Yak, Chrome Web Store, Blender Extensions, and Sparkle R2
- `NX_DRY_RUN=true` previews publishing without uploading; first publishes for crates.io, NuGet, npm, or dashboard-only stores run manually once
- Use `docs/ChromeExtensions.md` for Chrome extension builds, store listings, and publishing

## [08]-[MACHINES]

Pulumi manages repository settings, cloud resources, and local containers. Forge manages the NixOS hosts:
- `nx install @rasm/infra` runs the local container stack `local.rasm.localhost`
- Project `docker` provisions a local daemon: `docker:serve` leases Colima (`COLIMA_HOME`, `COLIMA_PROFILE`) on macOS or checks Docker Engine on Linux
- `docker:clean` prunes images and cache, and `nx clean -c cache` deletes the Colima VM
- Projects needing a Docker daemon carry tag `docker`, adding `test` and `install` dependencies on `docker:serve`
- Use `docs/Infrastructure.md` for machine roles, secrets, networking, and reinstall procedures
- Use `docs/Automation.md` for Rasad and Atelier architecture, and `docs/Icons.md` for iconography standards
