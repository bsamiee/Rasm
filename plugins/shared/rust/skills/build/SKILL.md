---
name: build
description: "Use when configuring, building, or laying out Rust crates in a Cargo workspace, covering manifests, dependency catalog, profiles, Cargo config, toolchain, and task commands"
---

# [RUST_BUILD]

Cargo workspaces on a dated nightly toolchain, every member reading one catalog, one lint table, and one `.cargo/config.toml`:
- Use `rust:testing` for suites and runner configuration
- Use `rust:debugging` for diagnosing runtime failures and compile errors
- Use `rust:coding` for code

## [01]-[LAYOUT]

Group targets that ship and version together in one package. Group complete packages by field. Keep optional backends, algorithms and transports of the same API in its module tree.

Root `members` globs name the package directories.

| [INDEX] | [MEMBER]   | [PATH]                                                                |
| :-----: | :--------- | :-------------------------------------------------------------------- |
|  [01]   | Library    | `<libs>/<category>/<crate>`                                           |
|  [02]   | Product    | `<products>/<product>`, its binaries                                  |
|  [03]   | Suite      | `<tests>/<libs>/<category>/<crate>`, `<tests>/<products>/<product>`   |
|  [04]   | Benchmarks | `<benches>/<category>`, one package per category                      |
|  [05]   | Harness    | `<support>/<harness>`, one crate per harness kind (tests, benchmarks) |

- Suites mirror library paths, one package per library, as affected-task runners key on the package and one library change rebuilds one suite
- Suites stay out of library packages, where `cargo install` of a library package would install its fixture binaries
- `exclude` lists folders where a tool unpacks packages under the root (Python sdists), as Cargo inside one finds the root and refuses a non-member
- Virtual manifests state `resolver = "3"`, as `[workspace.package] edition = "2024"` sets no resolver for them

## [02]-[MANIFESTS]

Each target is a separate crate. Name its root in the manifest and give it only the responsibilities that require that target.

- `[lib]` points to the API or host registration. `[[bin]]` points to program startup. A command needs a library only when there is a library contract
- Declare a shared module in its owning crate. A second `mod` in another target creates distinct types and separate statics
- Use additive Cargo features for capabilities with distinct dependencies. Gate their imports and nightly features with the implementation
- Inspect workspace feature unification before attributing a successful build to a member's own feature set

Member manifests hold only what differs from the workspace.

```toml
[package]
name                 = "<crate>"
version              = "0.1.0"
edition.workspace    = true
license.workspace    = true
repository.workspace = true
publish              = false
description          = "<contract>"

[lib]
path    = "lib.rs"
test    = false
doctest = false
bench   = false

[dependencies]
<dependency> = { workspace = true, public = true }
<facade>     = { workspace = true, optional = true }
<core>       = { workspace = true, optional = true, public = true }
tokio        = { workspace = true, features = ["rt", "time"] }

[features]
<feature> = ["dep:<facade>", "dep:<core>"]

[lints]
workspace = true
```

`<dependency>` is a crate whose types reach `<crate>`'s public API, and `<core>` the crate defining types `<facade>` re-exports into it. Suite packages declare an integration target and any peers the cases launch. Add a library only for code more than one target shares.

```toml
[package]
name              = "<package>"
edition.workspace = true

[[test]]
name = "<target>"
path = "<target>.rs"

[[bin]]
name  = "<fixture>"
path  = "<fixture>.rs"
test  = false
bench = false

[dependencies]
<crate>.workspace = true

[dev-dependencies]
<harness>.workspace = true

[lints]
workspace = true
```

- `version` sits on libraries and products alone, and a package with no `version` is unpublishable, so suites and harnesses carry no `publish` key
- `publish = false` marks a versioned package kept off registries
- Libraries inherit `license` and state a `description`, as crates.io refuses a crate missing either
- Libraries set `test`, `doctest`, and `bench` false, as their tests sit in the suite package and each flag drops a harness `--all-targets` compiles
- Every `[[bin]]` with `test = false` also sets `bench = false`, as `--all-targets` includes `--benches` and builds a bench harness per binary
- Targets rooted outside `src/`, `tests/`, and `benches/` declare their `path`, as Cargo infers roots in those folders alone
- `[lib]` and `[[bin]]` targets read `[dependencies]` alone, the crates fixtures and shared types name, and tests add `[dev-dependencies]`
- `{ workspace = true }` rows add `features`, `optional`, and `public` alone, the version staying in the catalog
- Rows no member source names (artifact reads of `CARGO_BIN_FILE_<DEP>`, a peer's feature) sit in `[package.metadata.cargo-shear] ignored`
- `public = true` marks each crate defining a type the API exposes, as `exported_private_dependencies` traces re-exports and registry crates mark none
- Each `exported_private_dependencies` finding names the defining crate, its `public = true` row beside the facade's, optional under the same feature
- Rows sit in their table's divider block, as TOML files a row under the last table header above it whatever divider comment stands between
- Members state every feature their sources read, as workspace feature unification supplies a missing one to every build inside the workspace
- Cargo refuses member `[lints]` rows beside `workspace = true`, so a lint wrong for a whole target class changes once in its checker's configuration

| [INDEX] | [FOUND]                                                  | [REBUILD]                                                     |
| :-----: | :------------------------------------------------------- | :------------------------------------------------------------ |
|  [01]   | `<facade> = { workspace = true, public = true }` alone   | `<core>` row with `public = true`, under `<facade>`'s feature |
|  [02]   | Row appended below a later divider (`# --- [LINTS]`)     | Row in its own table's block beside related rows              |
|  [03]   | One crate-level `#![expect]` copied across sibling roots | Checker scope set once (`clippy.toml` key, Dylint rule)       |

## [03]-[CATALOG]

Root `[workspace.dependencies]` holds every version once:

```toml
[workspace.dependencies]
<package> = "<version>"
<core>    = "<version>"                                         # Defines <facade> types
<library> = { version = "<version>", features = ["<feature>"] }
<crate>   = { path = "<libs>/<category>/<crate>", version = "0.1.0" }
<bin>     = { path = "<products>/<product>", artifact = "bin" }
<fork>    = { version = "<release>", git = "<url>", rev = "<commit>" }

[patch.crates-io]
<crate> = { git = "<url>", rev = "<commit>" }
```

- Rows exist only while a member inherits them, and Cargo lint `unused_workspace_dependencies` reports dead ones
- Rows carry only features every consumer needs, and each consumer adds the rest
- Rows of crates defining types a facade re-exports carry `# Defines <facade> types`, as no member source names them
- Path and git rows state `version` beside their source; Cargo builds from the source locally, and published manifests keep `version` alone
- Cargo refuses a commit with a version outside `version`, so commits ahead of their release take a range covering both (`">=0.8.0, <0.10"`)
- Git rows needing API no release holds state no `version`, and Cargo packages no crate reading them
- Artifact rows (`artifact = "bin"`, `lib = true` to keep the library importable) give suites built binaries through `[unstable] bindeps`
- Stable Cargo refuses `artifact` keys, so every tool calling `cargo metadata` on the workspace (task runners, editors) runs the nightly
- Git and `[patch]` rows, which `cargo upgrade` skips, name in a comment the unreleased commit they need until a release holds it
- Capped ranges (`<<major>`) name in a comment the peer that links that release

## [04]-[PROFILES]

Profiles state each departure from Cargo's defaults once:

```toml
[profile.dev.package."*"]
debug = "line-tables-only"

[profile.release]
debug = "line-tables-only"

[profile.release.package.<lint-library>]
debug = "full"

[profile.bench]
codegen-units = 1
lto           = "thin"

[profile.dist]
inherits        = "bench"
panic           = "abort"
overflow-checks = true
```

- `dev` and `test` keep Cargo's `debug = true` for workspace crates, and the `"*"` row gives dependencies files and lines alone
- Thin LTO inlines and optimizes across crates in parallel, near fat LTO's code at a fraction of its link time
- `bench` holds LTO and one codegen unit, as `cargo dylint` compiles lint libraries under `release` with parallel codegen units
- `release` sets `line-tables-only` and no `strip` key, so installed panic backtraces name files and lines
- Lint libraries Dylint loads from their `release` build take `debug = "full"` for stops inside their passes
- Installed binaries build under `dist`, inheriting `bench` so benchmarks measure installed code, and `release` keeps unwinding for lint libraries
- `build-override` sets every build script, proc macro, and their dependencies, so one member's macro takes `[profile.<profile>.package.<macro>]`

## [05]-[CONFIG]

`.cargo/config.toml` holds build settings and unstable gates, as tools calling `cargo metadata` (nextest, cargo-mutants, task runners) pass no `-Z` flag:

```toml
[build]
target-dir  = "<artifacts>/cargo"
build-dir   = "{workspace-root}/<cache>/cargo"
fingerprint = "content"
incremental = false
warnings    = "deny"

[target."cfg(true)"]
rustflags = ["-Zunstable-options", "--jobs-frontend=0"]

[env]
CLIPPY_CONF_DIR  = { value = "<config>", relative = true }
DYLINT_RUSTFLAGS = "-Zflatten-format-args=no"

[resolver]
feature-unification        = "workspace"
incompatible-rust-versions = "allow"

[unstable]
bindeps                    = true
checksum-freshness         = true
feature-unification        = true
git                        = "shallow-deps"
gitoxide                   = true
hint-min-opt-level         = true
profile-hint-mostly-unused = true
public-dependency          = true
rustc-unicode              = true
rustdoc-depinfo            = true
rustdoc-mergeable-info     = true
section-timings            = true
```

| [INDEX] | [SETTING]                                       | [EFFECT]                                                               |
| :-----: | :---------------------------------------------- | :--------------------------------------------------------------------- |
|  [01]   | `build.warnings = "deny"`                       | Warnings fail the build, including warnings from cached units          |
|  [02]   | `build-dir`                                     | Intermediate units apart from final artifacts in `target-dir`          |
|  [03]   | `--jobs-frontend=0`                             | Parallel rustc frontend on every core, tokens from Cargo's jobserver   |
|  [04]   | `checksum-freshness`, `fingerprint = "content"` | Freshness by file content, a restored build folder staying fresh       |
|  [05]   | `feature-unification = "workspace"`             | One feature set per crate whatever packages a command selects          |
|  [06]   | `incompatible-rust-versions = "allow"`          | Newest releases whatever a member's `rust-version`, the nightly pinned |
|  [07]   | `public-dependency`                             | `public = true` rows and `exported_private_dependencies`               |
|  [08]   | `git = "shallow-deps"`, `gitoxide`              | Shallow fetches of git rows                                            |
|  [09]   | `profile-hint-mostly-unused`                    | Dependencies' `[hints] mostly-unused` defer codegen to use sites       |
|  [10]   | `hint-min-opt-level`                            | Dependencies' `[hints] min-opt-level` raise their optimization level   |
|  [11]   | `rustdoc-depinfo`, `rustdoc-mergeable-info`     | Incremental `cargo doc`, parallel runs merging shared indexes          |
|  [12]   | `section-timings`                               | `cargo build --timings` adds rustc sections to per-unit memory data    |
|  [13]   | `CLIPPY_CONF_DIR`                               | Clippy reads `clippy.toml` from a folder relative to the config file   |
|  [14]   | `DYLINT_RUSTFLAGS`                              | Unflattened format arguments Clippy's driver sets and Dylint's lacks   |
|  [15]   | `incremental = false`                           | No `incremental` sets, which Cargo adds per build hash and never drops |

- `[workspace.lints.*]` levels are `warn`, `deny` groups lowered, as a `deny` or `forbid` level drops rmeta and hides dependents under `--keep-going`
- `build.warnings = "deny"` alone fails the command, with no `warnings` lint row or `-D` flag beside it
- Flags for every target sit under `[target."cfg(true)"]`, as Cargo joins matching target tables and drops `build.rustflags` beside them
- `RUSTFLAGS` replaces every configured `rustflags` list, so a flag set there repeats the configured ones
- `{workspace-root}` in `build-dir` gives each nested workspace under the root its own build folder
- Shell `RUSTC_WRAPPER` routes rustc through sccache outside CI without a remote backend, caching `rlib`, `staticlib`, proc-macro, and metadata units
- `CARGO_INCREMENTAL=1` turns incremental compilation on for one command, `SCCACHE_ALLOW_INCREMENTAL=1` passing its crates through uncached
- Linux objects keep their DWARF (`split-debuginfo = "off"`), as `unpacked` writes `.dwo` files sccache leaves out of a hit
- `cargo -Zunstable-options config get --show-origin` prints merged configuration with the file setting each key

Settings held off take the form beside each, by its cause:

| [INDEX] | [FOUND]                         | [REBUILD]                                                                                         |
| :-----: | :------------------------------ | :------------------------------------------------------------------------------------------------ |
|  [01]   | `[unstable] fine-grain-locking` | Whole build-folder lock, the gate deadlocking concurrent commands on one folder                   |
|  [02]   | `resolver.lockfile-path`        | Root lock, nested workspace builds rewriting a moved lock and failing `--locked`                  |
|  [03]   | Wild linker                     | Platform linker, Wild lacking Mach-O and needing a `[target]` rustflags row on Linux              |
|  [04]   | Cranelift `codegen-backend`     | LLVM, Cranelift forcing `-Cpanic=abort` on macOS and Windows against `catch_unwind` and shrinking |
|  [05]   | `build-std` in config           | Per-command `-Zbuild-std` with `--target`, config rebuilding std on every build                   |
|  [06]   | `[unstable] gc`                 | No key, automatic cache GC being stable and `cargo -Zgc clean gc` taking it per command           |

## [06]-[TOOLCHAIN]

`rust-toolchain.toml` pins a dated nightly with the components the workspace runs:

```toml
[toolchain]
channel    = "nightly-<date>"
profile    = "minimal"
components = ["clippy", "llvm-tools", "rust-analyzer", "rust-docs-json", "rust-src", "rustc-dev", "rustfmt"]
```

- Dylint lint libraries link compiler crates through a `clippy_utils` git `rev` building on one nightly, `dylint_linting` tracking `cargo-dylint`
- Match the nightly to `rust-toolchain.toml` at the `clippy_utils` revision. Change both together when compiler APIs move
- Lint code matches `Ty::kind()` (`ty::Param(_)`, `ty::Adt(..)`), as rustc drops convenience methods and renames queries between nightlies
- Channel moves fail lint library builds at each removed or renamed compiler API, each call taking the form the new nightly's compiler source declares
- `rustc-dev` and `llvm-tools` build lint libraries, and `rust-src` serves `-Zbuild-std` and debugger std sources
- `rust-docs-json` writes rustdoc JSON of `core`, `alloc`, and `std` under `<sysroot>/share/doc/rust/json`

## [07]-[TASKS]

Each workspace task runs one Cargo command line, compiling ones under `--locked` and `--keep-going` so every crate reports in one run:

| [INDEX] | [TASK]  | [COMMAND]                                                                                  |
| :-----: | :------ | :----------------------------------------------------------------------------------------- |
|  [01]   | Check   | `cargo clippy --lib --bins --all-features`, `cargo dylint --all`, `cargo doc --no-deps`    |
|  [02]   | Panic   | `cargo clippy --profile dist` over crates installable binaries reach                       |
|  [03]   | Fix     | `cargo clippy --fix --allow-dirty`, `cargo dylint --all --fix`                             |
|  [04]   | Build   | `cargo build --profile <profile>`                                                          |
|  [05]   | Test    | `cargo nextest run --message-format libtest-json-plus`, `cargo test --doc` beside doctests |
|  [06]   | Bench   | `cargo bench --bench <kind>`                                                               |
|  [07]   | Install | `cargo install --path <product> --profile dist`                                            |
|  [08]   | Upgrade | `cargo dylint upgrade`, `cargo upgrade --incompatible allow`, `cargo update`               |
|  [09]   | Unused  | `cargo shear --deny-warnings`                                                              |

- Packages with tests or benchmarks add `--tests --benches` to check, as `--all-targets` compiles libraries again with development features
- `cargo build --unit-graph -Zunstable-options` prints each unit's package, features, and dependencies, which `Cargo.lock` holds only in part
- Dylint keys drivers by toolchain name under `DYLINT_HOME`, so shared hosts add the Dylint version and toolchain path to that folder
- `libtest-json-plus` needs `NEXTEST_EXPERIMENTAL_LIBTEST_JSON=1`
- `--locked` commands refuse a stale `Cargo.lock`, and `cargo update --workspace` refreshes it after manifest edits, moving no pinned release
- Bench packages take one `harness = false` `[[bench]]` per measurement profile, an allocator each, as `#[global_allocator]` binds one per binary
