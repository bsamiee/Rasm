---
name: build
description: "Use when configuring, building, or laying out Rust crates in a Cargo workspace, covering member manifests, the dependency catalog, profiles, unstable Cargo and rustc gates, the nightly toolchain and its Dylint pin, and the Cargo commands each workspace task runs"
---

# [RUST_BUILD]

Cargo workspaces on a dated nightly toolchain, every member reading one catalog, one lint table, and one `.cargo/config.toml`. Use `rust:testing` for suites and runner configuration, `rust:debugging` for what a build's debug info lets a stop read, and `rust:coding` for code.

## [01]-[LAYOUT]

Members sit flat under field categories, each tier one glob in root `members`:

| [INDEX] | [MEMBER]   | [PATH]                                                                |
| :-----: | :--------- | :-------------------------------------------------------------------- |
|  [01]   | Library    | `<libs>/<category>/<crate>`                                           |
|  [02]   | Product    | `<products>/<product>`, its binaries                                  |
|  [03]   | Suite      | `<tests>/<libs>/<category>/<crate>`, `<tests>/<products>/<product>`   |
|  [04]   | Benchmarks | `<benches>/<category>`, one package per category                      |
|  [05]   | Harness    | `<support>/<harness>`, one crate per harness kind (tests, benchmarks) |

- Categories name a field its practitioners use (geometry, numerics, interchange), and a technical tier (`services`, `utils`) splits into fields
- Suites mirror library paths, one package per library, as affected-task runners key on the package and one library change rebuilds one suite
- Suites stay out of library packages, where `cargo install` of a library package would install its fixture binaries
- `exclude` keeps nested workspaces a tool unpacks under the root (sdists a Python build extracts into a cache folder) out of `members` globs
- Virtual manifests state `resolver = "3"`, as `[workspace.package] edition = "2024"` sets no resolver for them

## [02]-[MANIFESTS]

Member manifests hold only what differs from the workspace:

```toml
[package]
name              = "<crate>"
version           = "0.1.0"
edition.workspace = true
publish           = false
description       = "<contract>"

[lib]
path    = "lib.rs"
test    = false
doctest = false
bench   = false

[dependencies]
<dependency> = { workspace = true, public = true }
tokio        = { workspace = true, features = ["rt", "time"] }

[lints]
workspace = true
```

`<dependency>` is a crate whose types reach `<crate>`'s public API. Suite packages hold their tests, fixture binaries, and the types both share:

```toml
[package]
name              = "<package>"
edition.workspace = true

[lib]
path    = "lib.rs"
test    = false
doctest = false
bench   = false

[[test]]
name = "<target>"
path = "<target>/main.rs"

[[bin]]
name  = "peer"
path  = "peer/main.rs"
test  = false
bench = false

[dev-dependencies]
<crate>.workspace   = true
<support>.workspace = true

[lints]
workspace = true
```

- `version` sits on libraries and products alone, and a package with no `version` is unpublishable, so suites and harnesses carry no `publish` key
- `publish = false` marks a versioned package kept off registries
- Libraries set `test`, `doctest`, and `bench` false, as their tests sit in the suite package and each flag drops a harness `--all-targets` compiles
- Every `[[bin]]` with `test = false` also sets `bench = false`, as `--all-targets` includes `--benches` and builds a bench harness per binary
- `[[test]]` and `[[bench]]` targets with `path` declare their roots
- `autotests` and `autobenches` matter only where `tests/` or `benches/` holds files that must not become targets
- `{ workspace = true }` rows add `features`, `optional`, and `public` alone, the version staying in the catalog
- Library rows whose types reach the public API carry `public = true`, and rustc's `exported_private_dependencies` reports each one missing
- Each consumer of an async runtime family (`tokio`, `tokio-util`, `tokio-stream`) states the features its own sources read
- Workspace feature unification hides a missing feature until a build selects that package alone
- Cargo refuses member `[lints]` rows beside `workspace = true`, so a site exception is `#[expect(<lint>, reason = "<why>")]` in code

## [03]-[CATALOG]

Root `[workspace.dependencies]` holds every version once:

```toml
[workspace.dependencies]
tokio   = "1.54.1"
moka    = { version = "0.12.16", features = ["future", "sync"] }
<crate> = { path = "<libs>/<category>/<crate>", version = "0.1.0" }
<bin>   = { path = "<products>/<product>", artifact = "bin" }
<fork>  = { git = "<url>", rev = "<commit>" }

[patch.crates-io]
<crate> = { git = "<url>", rev = "<commit>" }
```

- Rows exist only while a member inherits them, and Cargo lint `unused_workspace_dependencies` reports dead ones
- `cargo shear` reports member rows no source reads
- Rows carry only features every consumer needs, and each consumer adds the rest
- Path rows of versioned crates state `version` beside `path`, which publishing reads in place of the path
- Artifact rows (`artifact = "bin"`, `lib = true` to keep the library importable) give suites built binaries through `[unstable] bindeps`
- Stable Cargo refuses `artifact` keys, so every tool calling `cargo metadata` on the workspace (task runners, editors) runs the nightly
- Git rows and `[patch]` rows name in a comment the unreleased commit they need, and each upgrade checks for a release holding it
- `cargo upgrade` skips git rows, and capped ranges (`<61`) name in a comment the peer that links that release

## [04]-[PROFILES]

Profiles state each departure from Cargo's defaults once:

```toml
[profile.dev.package."*"]
debug = "line-tables-only"

[profile.release]
codegen-units = 1
lto           = "thin"
debug         = "line-tables-only"

[profile.release.package.<lint library>]
debug = "full"

[profile.dist]
inherits        = "release"
panic           = "abort"
overflow-checks = true
```

- `dev` and `test` keep Cargo's `debug = true` for workspace crates, and the `"*"` row gives dependencies files and lines alone
- Thin LTO drops dependency code no call reaches in less link time than fat LTO, and `line-tables-only` keeps panic backtraces naming files and lines
- `strip = "symbols"` leaves installed panics printing bare addresses, and `strip = "debuginfo"` drops line tables while names stay
- Lint libraries Dylint loads from their `release` build take `debug = "full"` for stops inside their passes
- Installed binaries build under `dist`, a profile of its own as `cargo dylint` builds lint libraries under unwinding `release`
- Code reading the panic strategy branches on `cfg!(panic = "abort")`, so one dev pass compiles both arms
- `[profile.<profile>.build-override]` covers the build scripts and proc macros of every dependency, and pays off only for a member's own
- Profile `rustflags` need `-Zprofile-rustflags` and repeat in every profile, so lint and unsafe exceptions stay local `#[expect]` attributes

## [05]-[CONFIG]

`.cargo/config.toml` holds build settings and unstable gates, as tools calling `cargo metadata` (nextest, cargo-mutants, task runners) pass no `-Z` flag:

```toml
[build]
target-dir  = "<artifacts>/cargo"
build-dir   = "{workspace-root}/<cache>/cargo"
rustflags   = ["-Zunstable-options", "--jobs-frontend=0"]
fingerprint = "content"
warnings    = "deny"

[resolver]
feature-unification = "workspace"

[unstable]
bindeps                    = true
feature-unification        = true
git                        = "shallow-deps"
gitoxide                   = true
public-dependency          = true
checksum-freshness         = true
profile-hint-mostly-unused = true
rustc-unicode              = true
rustdoc-depinfo            = true
rustdoc-mergeable-info     = true
mem-stats                  = true
section-timings            = true
```

| [INDEX] | [SETTING]                                       | [EFFECT]                                                             |
| :-----: | :---------------------------------------------- | :------------------------------------------------------------------- |
|  [01]   | `build.warnings = "deny"`                       | Cargo fails the command once units finish, replaying cached warnings |
|  [02]   | `build-dir`                                     | Intermediate units apart from final artifacts in `target-dir`        |
|  [03]   | `--jobs-frontend=0`                             | Parallel rustc frontend on every core, tokens from Cargo's jobserver |
|  [04]   | `checksum-freshness`, `fingerprint = "content"` | Freshness by file content, a restored build folder staying fresh     |
|  [05]   | `feature-unification = "workspace"`             | One feature set per crate whatever packages a command selects        |
|  [06]   | `public-dependency`                             | `public = true` rows and `exported_private_dependencies`             |
|  [07]   | `git = "shallow-deps"`, `gitoxide`              | Shallow fetches of git rows                                          |
|  [08]   | `profile-hint-mostly-unused`                    | Dependencies' `[hints] mostly-unused` defer codegen to use sites     |
|  [09]   | `rustdoc-depinfo`, `rustdoc-mergeable-info`     | Incremental `cargo doc`, parallel runs merging shared indexes        |
|  [10]   | `mem-stats`, `section-timings`                  | `cargo build --timings` adds peak memory and rustc sections per unit |

- Lint levels stay `warn` under `build.warnings = "deny"`, as a deny-level lint drops the crate's rmeta and hides dependents under `--keep-going`
- `{workspace-root}` in `build-dir` gives each nested workspace under the root its own build folder
- Cargo turns incremental compilation off when `CI` is set, so CI needs no `CARGO_INCREMENTAL`
- `cargo -Zunstable-options config get --show-origin` prints merged configuration with the file setting each key

Settings held off, each by its cause:
- `fine-grain-locking` deadlocks concurrent Cargo commands sharing one build folder until its upstream fix
- `resolver.lockfile-path` takes no `{workspace-root}` and reaches nested workspaces, whose builds rewrite the moved lock and fail `--locked`
- Wild linker has no Mach-O backend, and on Linux needs target rustflags that replace `build.rustflags`
- Cranelift `codegen-backend` forces `-Cpanic=abort` on macOS and Windows, breaking `catch_unwind` harnesses and proptest shrinking
- `RUSTC_WRAPPER=sccache` splits task cache keys where a runner hashes the variable and CI alone sets it, and a restored build folder serves CI
- Config-level `build-std` rebuilds std on every build and needs `--target`, so `-Zbuild-std` stays per invocation (sanitizers, checked std)
- `[unstable] gc` adds nothing, as automatic global cache GC is stable and `cargo -Zgc clean gc` takes the flag per command

## [06]-[TOOLCHAIN]

`rust-toolchain.toml` pins a dated nightly with the components the workspace runs:

```toml
[toolchain]
channel    = "nightly-<date>"
profile    = "minimal"
components = ["clippy", "rustfmt", "rust-src", "rust-docs-json", "llvm-tools", "rustc-dev"]
```

- Dylint lint libraries link compiler crates through `clippy_utils` at a git `rev`, and each rev builds on one nightly alone
- `cargo dylint upgrade` moves the `clippy_utils` rev and the channel together, picking clippy_utils version-bump commits
- Channel and rev move only through `cargo dylint upgrade`, and a hand move of either breaks the lint library build
- `dylint_linting` tracks the installed `cargo-dylint` release
- `rustc-dev` and `llvm-tools` build lint libraries, `rust-src` serves `-Zbuild-std` and debugger std sources, and `rust-docs-json` gives `core`, `alloc`, and `std` rustdoc JSON under `<sysroot>/share/doc/rust/json`

## [07]-[TASKS]

Each workspace task runs one Cargo command line, compiling ones under `--locked` and lint passes under `--keep-going`:

| [INDEX] | [TASK]   | [COMMAND]                                                                             |
| :-----: | :------- | :------------------------------------------------------------------------------------ |
|  [01]   | Check    | `cargo clippy`, `cargo dylint --all`, `cargo doc` in one dev pass                     |
|  [02]   | Panic    | `cargo clippy --profile <abort profile>` over crates installable binaries reach       |
|  [03]   | Fix      | `cargo clippy --fix --allow-dirty`, `cargo dylint --all --fix`                        |
|  [04]   | Build    | `cargo build --profile <profile>`                                                     |
|  [05]   | Test     | `cargo nextest run --message-format libtest-json-plus`, then `cargo test --doc`       |
|  [06]   | Mutation | `cargo mutants --package <crate> --test-package <suite>`                              |
|  [07]   | Bench    | `cargo bench --bench <kind>`                                                          |
|  [08]   | Install  | `cargo install --path <product> --profile <abort profile>`                            |
|  [09]   | Cache    | `cargo -Zgc clean gc --max-download-age="0 seconds"`, Dylint drivers in `DYLINT_HOME` |
|  [10]   | Upgrade  | `cargo dylint upgrade`, `cargo upgrade --incompatible allow`, `cargo update`          |
|  [11]   | Unused   | `cargo shear --deny-warnings`                                                         |

- `libtest-json-plus` needs `NEXTEST_EXPERIMENTAL_LIBTEST_JSON=1`, and nextest runs no doctest
- Mutation pairs each library with its suite from `cargo metadata`, a suite naming its library among its dependencies
- Bench targets take `harness = false` and one measure kind each: timing (criterion), alloc, counters, paired (tango-bench), and heap (DHAT)
- Allocator kinds need a binary each, as `#[global_allocator]` holds one allocator per binary
- Criterion writes reports and saved baselines under `<target-dir>/criterion`, and a runner reading them takes the path from `cargo metadata`
