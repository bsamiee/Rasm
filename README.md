# [RASM]

Rasm is a polyglot monorepo with macOS-first development and portable code and tooling for Linux and Windows.

## [01]-[LAYOUT]

Folders name categories down to a project, the folder holding its manifest, and folders inside a project group its concepts. `libs/python/blender` is a uv workspace with categories of its own:

```text
Rasm/
├── products/
│   ├── ai/                   # MCP servers
│   ├── apps/                 # Projects based on other vendors' applications, by application
│   ├── cli/
│   ├── developer/            # Developer tools and plugins, by host or service
│   ├── macos/
│   └── web/
├── libs/                     # Packages by language, then category
│   ├── cpp/                  # C, C++, Objective-C and Metal
│   ├── dotnet/
│   ├── python/
│   ├── rust/
│   ├── swift/
│   └── typescript/
├── tests/                    # Suites, benchmarks, and harnesses
│   ├── products/
│   ├── libs/
│   ├── tools/                # Suites of checker configurations
│   ├── benchmarks/           # Benchmark suites by language
│   ├── e2e/                  # Suites against a served or installed product
│   └── support/              # Test and benchmark harnesses by language
├── tools/                    # Checks other checkers lack
│   ├── ast-grep/             # Rules and outline catalogs per language
│   └── conformance/          # Nx project graph and workspace files
├── assets/                   # Link to the Rasm-Assets checkout beside this one, ignored here, holding assets no product owns
├── infra/                    # Pulumi programs for cloud resources and local services
├── plugins/                  # Agent harness plugins, shared or per host
├── docs/                     # Repo guidelines and standards, with a workspace guide per ecosystem at the top
│   ├── architecture/         # Packages, files, visibility and names per language
│   ├── functional/           # Expressions per language
│   ├── <language>/           # Program design in one language
│   └── benchmarks/           # Benchmark suites per language and their comparison
├── .config/                  # Tool settings and the files they load
│   ├── cmake/                # Toolchains, triplets, overlay ports and shared modules
│   ├── dotnet/               # Binding generators, analyzer settings, host and packaging targets
│   ├── licenses/             # Build-time license files
│   ├── metal-textures/       # Shared precompiled Metal texture module
│   ├── nix/                  # Development shells
│   ├── pandoc/               # HTML edition of the language guides
│   ├── patches/              # Patches of npm and Git dependencies
│   ├── python/               # Links from import paths to project folders
│   ├── typescript/           # Compiler programs per runtime
│   ├── xcode/                # Workspace, schemes, test plans and app settings
│   ├── clippy.toml           # Rust lint settings
│   ├── dprint.json           # CSS and HTML formatting
│   ├── hk.pkl                # File checks and repairs
│   ├── jscpd.json            # Duplicate code detection
│   ├── knip.config.ts        # Unused files, exports and dependencies
│   ├── metal.cfg             # Metal compiler and analyzer flags
│   ├── nextest.toml          # Rust test runner
│   ├── nx.json               # Nx plugins, release and conformance
│   ├── pmd.xml               # Java rules for Ghidra scripts
│   ├── stylelint.config.ts   # Stylesheet rules
│   └── swiftlint.yml         # Swift lint and analyzer rules
├── flake.nix                 # Generator packages and delivery toolchains
├── flake.lock                # Forge and toolchain inputs
├── nx.json                   # Extends .config/nx.json
├── package.json              # TypeScript
├── pnpm-workspace.yaml       # TypeScript workspace and central package catalog
├── pnpm-lock.yaml            # TypeScript
├── tsconfig.json             # TypeScript
├── vitest.config.ts          # TypeScript
├── oxlint.config.ts          # TypeScript
├── .oxfmtrc.json             # TypeScript, JavaScript, and JSON
├── pyproject.toml            # Python workspace and central package catalog
├── uv.lock                   # Python
├── Workspace.slnx            # .NET workspace
├── global.json               # .NET test runner
├── Directory.Packages.props  # .NET central package catalog
├── Directory.Solution.props  # Solution and project restore
├── Directory.Build.props     # Runtime lines and project defaults
├── Directory.Build.targets   # Platform references, native assets and build imports
├── NuGet.config              # NuGet package sources
├── CMakeLists.txt            # C++ workspace
├── CMakePresets.json         # CMake toolchain families and build configurations
├── vcpkg.json                # C++ central package catalog
├── .clang-format             # C-family style
├── .clang-tidy               # C-family checks
├── .clangd                   # C++ compile database scope
├── Cargo.toml                # Rust workspace and central package catalog
├── Cargo.lock                # Rust
├── rust-toolchain.toml       # Rust
├── .rustfmt.toml             # Rust
├── .cargo/                   # Rust
├── Package.swift             # Swift workspace and central package catalog
├── Package.resolved          # Swift
├── .swift-format             # Swift
├── sgconfig.yml              # ast-grep
├── .editorconfig
├── .gitattributes            # Symbolic links and generated files
├── .gitignore
├── .github/                  # Workflows, issue forms and Arbitre settings
├── .claude-plugin/           # Marketplace Claude Code and Codex read, written by nx sync from plugins/
├── .vscode/
├── CLAUDE.md                 # Agent standards, linked as AGENTS.md
├── LICENSE
└── README.md
```

Folder layout fences in Markdown take this tree shape (`├──`, `│`, `└──`) with one aligned `#` comment column.

## [02]-[PRINCIPLES]

- Each fact sits once in the file its tool reads, and every other use derives it
- Each concern has one mechanism, the same on every machine and in CI
- Tool behavior comes from its source and docs at the installed version, and configuration sets only what departs from it
- Package, download, and browser stores keyed by version or content stay at each tool's per-user location
- Caches derived from a checkout's sources and toolchain sit under `.cache/.build/<tool>`, which Xcode skips and no checkout copies
- Outputs sit under `.artifacts/<tool>/<project>`
- Nx shares one task cache across every checkout and worktree in `~/.nx`
- Agents and shells leave `cacheDirectory`, `NX_CACHE_DIRECTORY`, and `NX_WORKSPACE_DATA_DIRECTORY` unset, as each gives a checkout an empty cache
- Installs, cleanups, and deploys keep no backup, older generation, or replaced copy
- Ecosystems pin packages in their root catalog and lock, and targets build from the committed lock
- `flake.lock` pins toolchains and CLIs through Forge
- Changes start from reading the file and log line their claim cites, as docs and reviews state facts those files contradict
- `Doppler` project `rasm` and 1Password `op` hold every secret
- SQL schemas reconcile live databases to owning types with no migration files, and drop or retype only what an owning type retires
- Use [API design](docs/API.md) for the operations a package offers and [file organization](docs/FileOrganization.md) for where they belong
- Use `docs/Naming.md` for identifier, file, and folder names in every language
- Use `docs/Quality.md` for choosing and running checks, and `docs/LintPlugins.md` for writing rules

## [03]-[DEVELOPMENT_ENVIRONMENTS]

[Development shells](.config/nix/shells.nix) compose locked Forge tools and native libraries for Apple silicon macOS, arm64 Linux, and x86-64 Linux. Rust and language dependencies retain their workspace locks. On macOS, select Xcode with the SDK the workspace uses.

From the checkout root, prepare workspace dependencies with `flakenv exec -- dev-setup`. Shell activation links the editor tools at `.cache/editor-tools`.

- `flakenv` enters the environment of each directory, `blender` for the Blender root and its members and `default` elsewhere
- Run `flakenv exec -- <command>` in the directory’s environment without changing your shell, `--dev-shell <name>` for another shell
- Machines supply `flakenv` and `sccache`. CI runners enter shells through `nix develop`, which copies and evaluates the checkout on every call
- `dev-setup` prepares the shell it runs in, `dev-setup <step>` one setup step, and `nix run .#setup` a checkout on machines without `flakenv`
- `dev-setup browsers` lets Playwright install missing browser revisions and remove revisions no installed client needs
- Playwright uses its per-user store or `PLAYWRIGHT_BROWSERS_PATH`. Linux shells keep a separate store for binaries rewritten to load through nix-ld
- `nix build .#rustc-source --no-link --print-out-paths` prints Rust tool sources beside the toolchain's compiler and library sources
- Machines without Forge install Nix with its settings, which name the cache and the language features the flake needs (`curl` and `jq` at hand):

```sh
settings=https://raw.githubusercontent.com/bsamiee/Parametric_Forge/main/.github/actions/nix-env/versions.json
curl -sSfL https://channels.nixos.org/nix-latest/nix-installer | sh -s -- install --extra-conf "$(curl -fsSL "$settings" | jq -r .conf.base)"
nix run .#setup
nix develop
```

- Name a checkout `git+file://$PWD` in flake references and `builtins.getFlake`, as a bare path copies ignored files into the Nix store
- `nix flake metadata --inputs-from . nixpkgs --json | jq -r .path` prints an input's store path
- Use `docs/Workflows.md` for deployment and release runners

## [04]-[WORKSPACES]

Projects inherit versions and settings from their ecosystem root:

| [INDEX] | [ECOSYSTEM] | [VERSIONS]                                                 | [SETTINGS]                                               |
| :-----: | :---------- | :--------------------------------------------------------- | :------------------------------------------------------- |
|  [01]   | TypeScript  | `pnpm-workspace.yaml` `catalog`, manifests name `catalog:` | `.config/typescript/` base and runtime programs          |
|  [02]   | Python      | `requires-python`, root group catalog, member lower bounds | Root `[tool.*]`, `[tool.uv]` and `[tool.ty]` per uv root |
|  [03]   | .NET        | Forge SDK, `Directory.Packages.props`                      | Root and folder `Directory.Build.{props,targets}`        |
|  [04]   | Rust        | `rust-toolchain.toml`, `[workspace.dependencies]`          | `Cargo.toml` `[workspace.*]`, `.cargo/config.toml`       |
|  [05]   | Swift       | `xcode-select`, root `Package.swift` `catalog`             | `Package.swift` and `.config/xcode/*.xcconfig`           |
|  [06]   | C++         | Forge LLVM and Rhino SDK, vcpkg `builtin-baseline`         | Root `CMakeLists.txt`, `CMakePresets.json` families      |

Ecosystem details where a host or tool decides:
- Host SDKs come from packages so every OS builds, checks, and packs host projects without installing the host (Unreal and native code aside)
- The [Forge pin manifest](https://github.com/bsamiee/Parametric_Forge/blob/main/modules/packages/_manifest.nix) selects Blender’s shared main alpha and Rhino’s Mac daily, Windows SDKs and Linux host
- `nix flake update platform` selects those tools for [the shells](.config/nix/shells.nix). Update [Rhino’s package range and locks](docs/DotNet.md) and [Blender’s Python dependencies](docs/Python.md) with the pin
- A Mac switch installs the pinned apps and regenerates `assets/sdks/{blender,rhino}`. Each `sources.tsv` records the inputs. Commit those reference changes in Rasm-Assets
- Metal shaders compile and pack only on macOS, and C# beside them compiles on every OS
- Platform-limited projects record supported OSes in `metadata.platforms`
- Use `docs/<Ecosystem>.md` for workspace files (`Cpp`, `DotNet`, `Python`, `Swift`, `TypeScript`)
- Blender extensions are in the Python guide, and Xcode projects in the Swift guide
- Use `docs/architecture/` before placing or exposing code, `docs/functional/` for expressions, and `docs/<language>/` for program design
- Objective-C and Metal share the C++ workspace and architecture guides

## [05]-[COMMANDS]

Use hk for files and Nx for projects.
- Run `hk check` once to repair and format edited files and report remaining file issues
- It selects uncommitted changes by default. Name paths to narrow the work or use `--all` to include unchanged files
- Run `nx check <project>` for project diagnostics or `nx affected -t check` when other projects read the change
- `nx affected -t <target>` -> runs targets whose inputs changed since `origin/main`, uncommitted edits included
- `nx <target> <project>` / `nx run-many -t <target>` -> runs a target, `-c` selecting a configuration the target declares
- `nx show project <project>` -> lists targets and configurations, and `nx show projects --withTarget=<target>` lists projects with a target

Nx plugins infer every target from project manifests, projects hold no `project.json` or package `scripts`, and each operation has one name:
- `check` reports compiler, analyzer, style and lint findings. `fix` applies available project repairs. Project `rasm` owns workspace rules
- `build` compiles or bundles outputs, `archive` writes Xcode app archives, and `pack` writes release archives
- `test` runs portable suites, `test-host` runs suites inside a host application, and `bench` runs benchmarks
- `explore` runs generated tests uncached and prints a fresh seed. `--seed=<number>` on `test` or `test-host` replays it on runners taking seeds
- `configure` writes CMake preset trees and compile databases, and `resolve` digests Cargo's units
- `restore` resolves the .NET packages of a solution or project
- `codegen` generates declarations, SDKs, bindings, WebAssembly packages, and Icon Composer documents
- `serve` and `preview` run local servers and DevTools workbenches
- `upgrade` moves dependency pins and lockfiles forward
- `clean` removes declared outputs, `-c cache` also tool caches of the project, and on root `rasm` the checkout's Nx graph data

Root workspace commands:
- `nx sync` -> updates executor schemas, plugin marketplaces, and on macOS Xcode package schemes (never `--skip-sync`)
- `nx conformance:check` -> checks graph and workspace rules in `tools/conformance/`
- `nx upgrade` -> moves package, infrastructure, Forge, and GitHub Action pins
- `nx migrate <version>`, `nx migrate --run-migrations`, `pnpm dedupe` -> applies a new Nx release
- Use `docs/Nx.md` for plugin and `nx.json` rules, and `docs/Workflows.md` for the Deploy and Release workflows

## [06]-[TESTING]

Suites under `tests/` separate unit and integration suites, end-to-end suites, benchmarks, and harnesses:
- `tests/{libs,products,tools}/` match source paths for unit and integration suites, omitting nested tool roots and plugin folders
- Standalone Swift packages keep their suites in `Tests/` within the package
- `tests/support/<lang>/` holds test and benchmark harnesses, and `tests/e2e/` holds suites against served or installed products
- Portable suites run on every OS, and host limits sit in `metadata.host` in place of custom tags
- C++ projects expose one configuration per available CMake preset (`nx test <project> -c asan`), defaulting to the first preset with tests
- Host suites bypass task caches and run through `test-host`

Host prerequisites:
- Blender suites install the built ZIP in an isolated profile
- Both Python environments export `BLENDER_BUILD_HASH` and supply Blender on Linux x64. On macOS use the matching build through `BLENDER_BIN` or `blender` on `PATH`
- Pass `-c headless` for windowless Rhino cases
- On a Mac with a running Forge Windows guest, [in-process Rhino suites](docs/DotNet.md) also run headless in Windows. Pass `--windows=only` for the guest alone or `--windows=off` for the Mac alone
- Rhino suites and benchmarks on a Mac run one at a time, and wait until an open Rhino is closed
- Use the same Rhino major and at least the build at the lower bound of `RhinoSdkLine` in [Directory.Build.props](Directory.Build.props)
- Metal tests and benchmarks run on Apple silicon alone as `metal` host projects
- Cases running Vision recognition run as `vision` host projects
- On Apple silicon, .NET Metal and AppKit suites and benchmarks build as macOS apps. Restore installs the workloads their host declares
- Swift Metal test targets and the `MetalBenchmarks` executable declare the host on their own Nx projects
- Set `CYCLES_METAL_PROFILING=1` on `Darkroom.Installed.Tests:test-host` to assert Metal path-tracing dispatches, never in timing runs

### [06.1]-[BENCHMARKS]

Benchmarks sit under `tests/benchmarks/<lang>/` and run alone, without caching or parallelism.

- `nx bench <project>` compares the working tree with the merge base of `HEAD` and `defaultBase` (`--base=<ref>` for another ref)
- Benchmarks of suites Linux runs go to their worktree's sandbox as any `nx` call does, and Metal and Swift benchmarks run on a Mac
- Use `docs/benchmarks/gate.md` for comparison regimes, reports, and metric names

## [07]-[DELIVERY]

Run `nx install <project>` to install a local build or start local services.

- Installers use the host's package manager where supported. File-based reinstalls replace owned copies and remove obsolete files
- App installs on macOS start bundled LaunchAgents from the installed app and report running apps that need to be reopened

Run `nx deploy <project>` to apply [cloud infrastructure](docs/Infrastructure.md) or update a [Chrome Web Store listing](docs/ChromeExtensions.md).

Use `docs/LintPlugins.md` for the first release of a developer tool.

Run `gh workflow run release.yml` to [release changed projects](docs/Workflows.md#02-release) from `main`. GitHub Actions builds and publishes each project on its runner.

- New `release` projects start at `0.1.0` in their manifest, which `nx release` reads until a tag exists. Below `1.0.0`, `feat` bumps the patch
- Each version gets a `<project>@<version>` tag and GitHub release. Projects with archives attach them to that release
- Projects with a publisher also send packages, extensions or Sparkle updates to their configured channel

## [08]-[MACHINES]

Pulumi programs in `infra/` declare repository settings, cloud resources, and local containers with untracked generated SDKs, and Forge declares the NixOS hosts:
- Container suites use the Docker engine on the machine running the suite, including the sandbox engine when Nx runs on Boat
- Tests that depend on a Docker client receive `DOCKER_*` and `TESTCONTAINERS_*` through the `containers` channel
- Use [Compute](docs/Compute.md) for Navgan, sandbox configuration, linked commands and shared stores
- Use `docs/Infrastructure.md` for machine roles, secrets, networking, and reinstall procedures
- Use [Automation](docs/Automation.md) to inspect macOS applications with Rasad and Atelier and extend their shared Accessibility APIs
- Use `docs/Icons.md` for iconography standards
