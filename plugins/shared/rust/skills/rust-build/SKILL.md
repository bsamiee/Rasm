---
name: rust-build
description: "Use when configuring, packaging, or tuning Cargo builds, covering targets, features, build scripts, profiles, and toolchains"
---

# [RUST_BUILD]

- Use `rust:rust-coding` for Rust module boundaries and implementations.
- Use `rust:rust-testing` for suites and runner configuration.
- Use `rust:rust-debugging` for compiler diagnostics and optimized debug information.

## [01]-[TARGETS]

Group targets that ship and version together. Split packages for independent consumers, host and target roles, or distinct dependency graphs.

- A `[[bin]]` owns startup and imports the package's `[lib]` through its crate name. Declaring a module in two targets creates distinct types and statics.
- Give a procedural macro a `[lib]` with `proc-macro = true`. Keep the runtime library in a separate crate when callers need it. Place internal binaries in a private package when installation should expose only the product commands.
- Declare a non-inferred root with the target's `path`. Set `required-features` on a binary, example, test or benchmark that needs an optional capability. Cargo skips ineligible targets in bulk selection and rejects an explicit request for one. Gate optional library items with `#[cfg]`.
- Select the deliverable's target. `--all-targets` can add development dependencies and harnesses. Set `test`, `bench`, or `doctest` to `false` for a target whose corresponding harness serves no callers.
- Set `resolver = "3"` in a virtual workspace. Explicitly exclude local path dependencies that live under the workspace but belong to another package set.
- Set `publish = false` on private packages. A registry package declares its version, description and license or license file. Use `cargo package --list -p <package>` when a packaged build cannot find an input.

## [02]-[DEPENDENCIES_AND_FEATURES]

Put shared source and version constraints in `[workspace.dependencies]`. Each member declares the dependencies and features its own targets use. Inherited features are additive, so put only universal features in the catalog and set `default-features = false` there when consumers need to opt in individually.

```toml
[workspace.dependencies]
serde = { version = "1", default-features = false }
```

```toml
[dependencies]
serde = { workspace = true, optional = true, features = ["derive"] }

[features]
serialization = ["dep:serde"]
std = ["serde?/std"]
```

The member can support the standard library independently of serialization. `dep:serde` keeps the capability's name independent of the package. `serde?/std` forwards `std` only when another feature activates Serde.

- Make features additive. Put per-call choices in parameters. Give incompatible native stacks separate adapters or binaries when both cannot link into one executable.
- Use the same platform predicate in `[target.'cfg(...)'.dependencies]` and the source that imports those dependencies. `[features]` activates optional packages. `#[cfg]` removes items before name resolution, while `cfg!` leaves both paths subject to type checking.
- A workspace build can supply features a member forgot to declare. Resolver 3 separates normal features from build dependency and proc-macro features, skips inactive platform edges, and includes dev features for commands that build dev targets. With nightly `resolver.feature-unification = "workspace"`, `-p` still uses the workspace union. Set `CARGO_RESOLVER_FEATURE_UNIFICATION=selected` to diagnose the member in isolation.
- Mark a normal dependency `public = true` when the public API exposes its items. A facade can expose the original type through a re-export. Use `-Zpublic-dependency` on the diagnostic invocation for `exported_private_dependencies`. Cargo applies the flag to registry units in that invocation too.
- Pair a local `path` or `git` dependency with a registry version range when publishing. Cargo uses the range in the published manifest, so publish any newly required dependency API first.
- Declare `artifact = "bin:<name>"` with nightly `-Zbindeps`. A build dependency defaults to the host and exposes `CARGO_BIN_FILE_<DEP>_<name>` to `build.rs`. Normal and dev dependencies default to the consumer target and expose that variable at compilation. Use a build dependency with `target = "target"` when the script packages a target executable. Set `lib = true` when the consumer also imports the library.

## [03]-[BUILD_SCRIPTS]

Keep generated sources, native compilation and link metadata in the package that owns them. Cargo compiles `build.rs` and its build dependencies for the host. Select work for the build target from `TARGET` and `CARGO_CFG_*`. An ordinary `cfg` in the script describes the machine running it.

```rust
use std::path::Path;

fn main() {
    let native = Path::new("native");
    println!("cargo::rerun-if-changed={}", native.display());
    cc::Build::new()
        .include(native)
        .file(native.join("decoder.c"))
        .compile("decoder");
}
```

Track files when the inputs are fixed. Track their narrowest directory when discovery, includes or additions can change the output. `cc` emits environment triggers and leaves source and header triggers to the script.

- A `rerun-if` directive replaces Cargo's package-wide scan with the declared inputs. Watch caller-provided settings with `cargo::rerun-if-env-changed`. For a script without external inputs, watch `build.rs` alone.
- Write current outputs under `OUT_DIR`, which persists across runs. Watch the source inputs to prevent writes from triggering another run. Path directives still use modification times under content fingerprints.
- Give the native library's owner `links` and emit link settings and `cargo::metadata` for immediate dependents' build scripts. Share Cargo's jobserver with parallel native compilers.

## [04]-[PROFILES_AND_CODEGEN]

Set profiles in the root manifest. Scope each override to the consumer that needs it.

- Keep symbols at the detail callers need. `debug = "line-tables-only"` gives source lines without variable and type debug data. A package override can retain full debug info for one dependency. Choose the split-debug mode with the installed artifact's symbol path in mind.
- Keep benchmark and shipped optimization settings under one profile definition when a benchmark claims shipped performance. Run the built binary itself where panic strategy, process startup or final linking matters. Cargo's default test or benchmark harness can use unwind even when the shipped binary aborts.
- Thin LTO enables cross-crate optimization. Fewer codegen units reduce partition boundaries at the cost of parallelism. Measure compiler time and the resulting artifact for the target that matters before changing both.
- Use `[profile.<profile>.build-override]` for build scripts, proc macros and their dependencies as a class. A named package override applies to both roles of a package also used as a normal dependency. Divergent settings can split a unit even in a native build.
- Inspect the crate instantiating a costly generic. An optimization override on the defining dependency may leave downstream instances under the caller's settings. Try `opt-level = 1` for development optimization that can still share generic instances across crates.
- Move type-independent work repeated across monomorphizations into a concrete shared body. Preserve generic code where specializing the kernel reduces runtime work.
- Use `-Zprofile-hint-mostly-unused` with a package override when a broad dependency's consumers exercise little of its API. A dependency can supply the default as `[hints] mostly-unused = true`. Use `-Zhint-min-opt-level` with `[hints] min-opt-level` when a package needs a numeric optimization floor. Targeted profile overrides take precedence.

## [05]-[BUILD_COST]

Start with the command and target that incur the cost. Distinguish a unit waiting on dependencies, a compiler phase consuming CPU, graph expansion, and fallout from changed inputs.

| [INDEX] | [QUESTION] | [COMMAND] | [EVIDENCE] |
| :-----: | :--------- | :-------- | :--------- |
| [01] | Who requests this dependency or feature? | `cargo tree -p <package> -e normal,build,features -i <dependency>` | Requesting edges. Match the original platform and features, and include dev edges when relevant. |
| [02] | What will Cargo compile twice? | Add `-Zunstable-options --unit-graph` to the affected build command | Target, mode, features and profile of repeated units. |
| [03] | Which unit delays dependents? | `cargo build -p <package> -Zsection-timings --timings` | Dependency chain on the timeline and the phase making it wait. |
| [04] | Which type and const arguments generate code? | `cargo rustc -p <package> --lib --profile <profile> -- -Zprint-mono-items=yes` | Concrete instances for the selected target. Use the binary where it instantiates the library generics. |

- Compare a clean build and a representative edit separately. A separate crate can reduce the work invalidated by one edit and lengthen the clean build's critical path. Confirm which change matters before splitting packages.
- Keep final artifacts in `target-dir` and intermediate artifacts in `build-dir` when their storage or consumers differ. A `{workspace-root}` or `{workspace-path-hash}` template keeps build directories distinct. For restored build directories, nightly `[unstable] checksum-freshness = true` with `[build] fingerprint = "content"` fingerprints compiler source inputs by content.
- Align toolchain, target, features, profiles and flags when sharing outputs. Cargo freshness skips units, rustc incremental state reuses work inside a unit, and sccache reuses compiler outputs. For incremental units sccache's `SCCACHE_ALLOW_INCREMENTAL=1` passes through and `cache` can reuse the compiler output. A cache hit leaves local incremental state unchanged.
- Use sccache's `SCCACHE_CACHE_PROC_MACROS=1` for eligible proc-macro links on hosts with matching system toolchains. The key covers the linker executable, while system libraries and linker-wrapper environment remain inputs outside it.
- Put durable platform settings under `[target.<tuple>]`. Cargo takes encoded environment flags, `RUSTFLAGS`, joined matching target entries, or `build.rustflags` in that order. An explicit `--target`, including `host-tuple`, keeps target flags off host build scripts and proc macros. For one target's compiler experiment, pass extra flags through `cargo rustc --lib` or `cargo rustc --bin <name>`.
- Trace effective settings with `cargo -Zunstable-options config get --show-origin`. Collect unexplained rebuilds with `-Zbuild-analysis` and `CARGO_BUILD_ANALYSIS_ENABLED=true`. Find the invocation with `cargo -Zbuild-analysis report sessions`, then read `cargo -Zbuild-analysis report rebuilds --id <session>`.
- For large rustdoc builds, `-Zrustdoc-depinfo` tracks documentation input files and `-Zrustdoc-mergeable-info` lets independent rustdoc runs build their indexes in parallel for Cargo to merge.

## [06]-[TOOLCHAIN_AND_DELIVERY]

Pin a dated nightly and the components the workspace uses in `rust-toolchain.toml`. Enable persistent manifest features in Cargo configuration when consumers invoke Cargo themselves. Pass diagnostic flags with the affected command.

- Inherit the shared lint table with `[lints] workspace = true`. Cargo treats inheritance as the whole table, so a change for a class of targets belongs in the owning lint's configuration or the shared policy.
- Match Dylint's nightly pin to the revision of `clippy_utils` and its compiler crate APIs. Use `rustc-dev` for private compiler crates, `rust-src` for sysroot builds and debugger source maps, `llvm-tools` for toolchain-matched LLVM utilities, and `rust-docs-json` for tools reading sysroot API metadata.
- Select the target and supply any native toolchain it needs. Use nightly `-Zbuild-std` on the affected command when the target needs a sysroot built from source. A freestanding target can request `-Zbuild-std=core,alloc` when those are its sysroot crates, and a custom JSON target takes `-Zjson-target-spec`.
- Build deliverables with the package, target and profile that will ship, such as `cargo build --locked -p <package> --bin <name> --profile <profile>`. Take the executable path from Cargo's `compiler-artifact` message when automating delivery.
- Keep dependency updates explicit. `cargo update --workspace` updates workspace member versions in the lockfile and keeps locked dependency versions where possible. Use `cargo update -p <dependency>` when deliberately moving one dependency, then build against the resolved lock.
