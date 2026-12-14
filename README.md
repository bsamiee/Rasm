# [RASM]

Rasm is a polyglot monorepo with macOS-first development and portable code and tooling for Linux and Windows.

## [01]-[LAYOUT]

Folders name categories down to a project, the first folder holding a manifest, folders inside a project group its own concepts, and every folder holds tracked sources:

```text
Rasm/
├── products/
│   ├── apps/                 # Projects based on other vendors' applications
│   ├── developer/            # Nx plugins and taraz checkers, by host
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
│   └── conformance/          # Nx project graph and workspace files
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
- Tools write caches under `.cache/<tool>` and outputs under `.artifacts/<tool>/<project>`, set through each tool's own setting
- Installs, cleanups, and deploys keep no backup, older generation, or replaced copy
- Checkers report every finding as an error
- Ecosystems pin packages in their root catalog and lock, and targets build from the committed lock
- `flake.lock` pins toolchains and CLIs through Forge, and the Windows SDK action pins the same releases where Nix does not run
- Changes start from reading the file and log line their claim cites, as docs and reviews state facts those files contradict
- `Doppler` project `rasm` and 1Password `op` hold every secret
- SQL schemas reconcile live databases to owning types with no migration files, and drop or retype only what an owning type retires
- Use `docs/Naming.md` for identifier, file, and folder names in every language
- Use `docs/Quality.md` for choosing, writing, and running checks

## [03]-[DEVELOPMENT_ENVIRONMENTS]

[Flake](flake.nix) composes locked Forge tools and native libraries for Apple silicon macOS, arm64 Linux, and x86-64 Linux. Rust and language dependencies retain their workspace locks. On macOS, select Xcode with the SDK the workspace uses.

From the checkout root, prepare workspace dependencies, hooks, and editor binaries, then enter the default environment.

```sh
nix run .#setup
nix develop
```

- Forge-managed shells use `flakenv` for directory activation. Run `flakenv allow` if prompted
- Harnesses run `flakenv exec -- <command>`, and the shared terminal plugin activates Claude Code sessions through `flakenv hook claude`
- `devEnvs.routes` in `flake.nix` sends Blender lock members to shell `blender` and every other path to `default`
- `nix run .#<shell>-setup` prepares another shell (`blender`), and `dev-setup <step>` inside a shell reruns one setup step
- `nix build .#rustc-source --no-link --print-out-paths` prints Rust tool sources beside the toolchain's compiler and library sources
- Use `docs/Workflows.md` for CI runner setup

## [04]-[WORKSPACES]

Projects inherit versions and settings from their ecosystem root:

| [INDEX] | [ECOSYSTEM] | [VERSIONS]                                                 | [SETTINGS]                                               |
| :-----: | :---------- | :--------------------------------------------------------- | :------------------------------------------------------- |
|  [01]   | TypeScript  | `pnpm-workspace.yaml` `catalog`, manifests name `catalog:` | `tsconfig.base.json`, project `types` and `lib`          |
|  [02]   | Python      | `requires-python`, root group catalog, member lower bounds | Root `[tool.*]`, `[tool.uv]` and `[tool.ty]` per uv root |
|  [03]   | .NET        | Forge SDK, root `Directory.*.props`                        | Root and folder `Directory.Build.props`, name sets kind  |
|  [04]   | Rust        | `rust-toolchain.toml`, `[workspace.dependencies]`          | `Cargo.toml` `[workspace.*]`, `.cargo/config.toml`       |
|  [05]   | Swift       | `xcode-select`, root `Package.swift` `catalog`             | `Package.swift` `swiftSettings`                          |
|  [06]   | C++         | Forge LLVM and Rhino SDK, vcpkg `builtin-baseline`         | Root `CMakeLists.txt`, `CMakePresets.json` families      |

Ecosystem details where a host or tool decides:
- Host SDKs come from packages so every OS builds, checks, and packs host projects without installing the host (Unreal and native code aside)
- Projects compiling Metal sources build only on macOS; platform-limited projects record supported OSes in `metadata.platforms`
- `pack` places each `NativeLibrary` row's file under `runtimes/<rid>/native/` and refuses foreign runtime identifiers
- `Directory.Build.props` sets the Rhino target framework and builds Release with embedded PDBs unless `-c debug` is requested
- ImageSharp projects route through `Rasm.Imaging`, signed by `.config/licenses/sixlabors.lic`
- Swift modules live in root `Package.swift` and build through scheme `Rasm-Package` of `.config/xcode/Rasm.xcworkspace`
- `XCODE_XCCONFIG_FILE` lays `.config/xcode/xcode.xcconfig` over every Xcode target for caching, architecture, deployment target, and Metal math
- App projects take `.config/xcode/app.xcconfig` as their configuration file
- C++ packages use preset families `llvm`, `xcode`, and `unreal` via `.config/cmake/toolchains/`; `xcode` detects `RHINO_SDK_CPP_ROOT`
- `Rasm.RhinoCommon` and `Rasm.Metal` bind C headers via `.config/dotnet/ClangSharp.targets`, and `.config/cmake/ports/oidn` patches OIDN Metal code
- Forge's ClangSharp, whose patches the Windows SDK action also applies, binds `flag_enum` as `[Flags]` and escapes keyword enum members
- Unreal plug-ins sit beside their host `.uproject` and list C++ packages built with the engine compiler in `.uplugin` `nx.packages`
- Use `docs/DotNet.md` for any .NET project, MSBuild, NuGet, or solution file
- Use `docs/Swift.md` for Swift and Xcode workspace files
- Use `docs/Cpp.md` for C++ workspace files
- Use `docs/Python.md` for Python and Blender extension workspace files

## [05]-[COMMANDS]

hk checks changed files and Nx runs project targets:
- `hk check` / `hk fix` -> checks or fixes uncommitted files, named paths when supplied, or all eligible files with `--all`
- `nx affected -t <target>` -> runs targets whose inputs changed since `origin/main`, uncommitted edits included
- `nx <target> <project>` / `nx run-many -t <target>` -> runs a target, `-c` selecting a configuration the target declares
- `nx show project <project>` -> lists targets and configurations, and `nx show projects --withTarget=<target>` lists projects with a target

Nx plugins infer every target from project manifests, projects hold no `project.json` or package `scripts`, and each operation has one name:
- `check` reports and `fix` applies checker diagnostics, and root project `rasm` runs workspace-wide checkers under both
- `build` compiles or bundles outputs, and `pack` writes release archives
- `test` runs portable suites, `test-host` runs suites inside a host application, and `bench` runs benchmarks
- `configure` writes CMake preset trees and compile databases
- `typegen` writes declarations, and `codegen` generates SDKs, bindings, and Icon Composer documents
- `serve` and `preview` run local servers and DevTools workbenches
- `upgrade` moves dependency pins and lockfiles forward
- `clean` removes declared outputs, root `rasm` clears `ARTIFACTS_DIR`, and its `cache` configuration clears `CACHE_DIR` and resets Nx

For C#, `hk check` checks formatting and file rules. Run `nx check <project>` for compiler, style, and Taraz diagnostics, including unused imports and implicit locals. It shares the compilation with `nx build`. See [the .NET commands](docs/DotNet.md#05-targets) for editor-only suggestions.

For C++ and Objective-C, `hk check` checks file rules and formatting, validates the clang-tidy configuration, and runs clang-tidy on standalone debugger fixtures and macOS test templates. Run `nx run rasm:configure` before selecting CMake projects on a fresh checkout. `nx check <project>` runs clang-tidy with the project's compiler flags. Metal edits and header changes reach the same shader analyzer through hk and Nx.

For Rust, `hk check` runs rustfmt on selected files. `nx check <crate>` runs Clippy, Taraz through Dylint on macOS and Linux, and rustdoc for libraries and binaries. `nx run rasm:check--rust` runs Cargo Shear across the workspace. Run `nx test <suite>` for nextest and `nx test taraz_tests` for lint fixtures that deliberately trigger diagnostics.

For Swift, `hk check` runs SwiftLint and swift-format on selected files. `nx run-many -p Rasm-Package -t check test` compiles the package and its suites, analyzes Metal, and runs the test plan. Use `nx affected -t build check test` to include affected apps and standalone packages.

Root workspace commands:
- `nx sync` -> updates executor schemas, plugin marketplaces, Xcode package schemes, and tsconfig `references` (never `--skip-sync`)
- `nx conformance:check` -> checks graph and workspace rules in `tools/conformance/`
- `nx upgrade` -> moves package and infrastructure pins, and the Update pins workflow moves Forge and Action pins
- `nx migrate <version>`, `nx migrate --run-migrations`, `pnpm dedupe` -> applies a new Nx release
- Use `docs/Nx.md` for plugin and `nx.json` rules, and `docs/Workflows.md` for CI, Deploy, Release, and host-test workflows

## [06]-[TESTING]

Suites under `tests/` separate unit and integration suites, end-to-end suites, benchmarks, and harnesses:
- `tests/{libs,products,tools}/` match source paths for unit and integration suites, omitting nested tool roots and plugin folders
- `tests/support/<lang>/` holds test and benchmark harnesses, and `tests/e2e/` holds suites against served or installed products
- Portable suites run on every OS, and host limits sit in `metadata.host` in place of custom tags
- C++ projects expose one configuration per available CMake preset (`nx test <project> -c asan`), defaulting to the first preset with tests
- Host suites bypass task caches and run through `test-host`, which `nx show projects --withTarget=test-host` lists

Host prerequisites:
- Blender suites install the built ZIP in an isolated profile. Use the Linux host from the Blender shell or set `BLENDER_BIN` to an installed host
- Close interactive Rhino before licensed suites (`RhinoCore` owns main thread); pass `-c headless` for windowless Rhino cases
- Match Rhino major and build to the `RhinoSdkLine` lower bound in [Directory.Build.props](Directory.Build.props), which `nx upgrade` moves
- Metal tests and benchmarks run on Apple silicon alone as `metal` host projects
- .NET Metal projects build as `net11.0-macos` apps after `dev-setup workloads` installs the pinned macOS workload
- C++ Metal CTest suites enter the graph after `nx run-many -t configure -c xcode` configures the Xcode presets
- Swift Metal test targets and `swift-metal-benchmarks` split from their headless packages into separate host projects
- Set `CYCLES_METAL_PROFILING=1` on `rasm-darkroom-tests:test-host` to assert Metal path-tracing dispatches, never in timing runs

### [06.1]-[BENCHMARKS]

Benchmarks sit under `tests/benchmarks/<lang>/` beside `baselines/` and `ledger/`, run locally with caching and parallelism disabled, and `nx show projects --withTarget=bench` lists them.

Gated counts compare with the committed baseline for their host and toolchain. Timing uses paired builds.
- `-c update` records a count baseline and refuses one looser than `HEAD` without `--forceBaselineReset`
- `-c smoke` runs each benchmark once without a baseline and takes runner flags after `--`, which compared runs refuse as partial

## [07]-[DELIVERY]

Run `nx install <project>` to install a local build or start local services. List eligible projects with `nx show projects --withTarget=install`.

- Installers use the host's package manager where supported. File-based reinstalls replace owned copies and remove obsolete files
- App installs on macOS start bundled LaunchAgents from the installed app and report running apps that need to be reopened

Run `nx deploy <project>` to apply cloud infrastructure or update a Chrome Web Store listing. Use `nx dry-run <project>` to preview. See [Infrastructure](docs/Infrastructure.md) and [Chrome Extensions](docs/ChromeExtensions.md).

Use the [Release workflow](docs/Workflows.md#06-release) for tagged distribution. Select projects and supply an exact version or derive versions from conventional commits.

- New `release` projects start at `0.1.0` in their manifest, which `nx release` reads until a tag exists. Below `1.0.0`, `feat` bumps the patch
- First publishes to crates.io, NuGet, npm, PyPI, and dashboard-only stores run once by hand
- `attach` uploads built files to GitHub Releases. `nx-release-publish` publishes tagged packages, extensions, and Sparkle updates
- `doppler run --config release --command 'nx pack <app> -c release'` exports a Developer ID `.dmg` and notarizes it with `ASC_API_*` credentials

### [07.1]-[DEVELOPER_TOOLS]

Owners publish each first release under `<project>@<version>`. Replace source references with that version in one change. Tests and benchmarks keep building source.

Pin `oxlint-plugin-taraz` and `stylelint-taraz` in the `pnpm-workspace.yaml` catalog. Replace `workspace:*` with `catalog:` in the root `package.json`. Remove each released plugin's lint input glob from `.config/hk.pkl` and its project reference from `tsconfig.node.json`.

Pin NuGet versions in `Directory.Packages.props`. Keep the analyzer suite and Roslyn components outside the package references.
- `Taraz.Analyzers` uses a `GlobalPackageReference` for general rules, code fixes and banned APIs. Remove their references and the targets import
- `Taraz.Analyzers.Rhino` replaces its project reference with a private `PackageReference` under the same host and SDK conditions
- `Rasm.Rhino.Rui` replaces the writer reference and targets import in `products/apps/rhino/Directory.Build.targets` with a private `PackageReference`

Set `libraries = [{ git = "https://github.com/bsamiee/Rasm", tag = "taraz@<version>", pattern = "products/developer/dylint/taraz" }]` in `Cargo.toml` under `[workspace.metadata.dylint]`.

Build and test `refurb-taraz` in a separate uv workspace before consumers pin the PyPI release in their `dev` groups.

## [08]-[MACHINES]

Pulumi programs in `infra/` declare repository settings, cloud resources, and local containers with untracked generated SDKs, and Forge declares the NixOS hosts:
- `docker:serve` checks the engine Docker clients reach by default, Forge's Linux builder VM on macOS and Docker Engine on Linux
- Projects needing a Docker daemon carry tag `docker`, adding `test` and `install` dependencies on `docker:serve`
- Use `docs/Infrastructure.md` for machine roles, secrets, networking, and reinstall procedures
- Use `docs/Automation.md` for Rasad and Atelier architecture, and `docs/Icons.md` for iconography standards
