# [RUST]

Categories, crate boundaries, and module layout of `libs/rust/`.

## [01]-[CATEGORIES]

Crates sit at `libs/rust/<category>/<crate>/` under these categories:

| [INDEX] | [CATEGORY]    | [FIELD]                                                                |
| :-----: | :------------ | :--------------------------------------------------------------------- |
|  [01]   | `ai`          | MCP services and routed MCP servers                                    |
|  [02]   | `data`        | Columnar records and storage                                           |
|  [03]   | `documents`   | Document formats: PDF, Typst, and spreadsheet workbooks                |
|  [04]   | `drawing`     | 2D drawing models, drafting annotation, and drawing views              |
|  [05]   | `geometry`    | Planar and solid geometry, meshes, implicit fields, and form finding   |
|  [06]   | `geospatial`  | Sites, solar geometry, and weather                                     |
|  [07]   | `graphs`      | Graph evaluation, analysis, and layout                                 |
|  [08]   | `interchange` | CAD and BIM exchange formats                                           |
|  [09]   | `network`     | HTTP serving                                                           |
|  [10]   | `numerics`    | Solvers, optimization, regression, statistics, signals, and simulation |
|  [11]   | `runtime`     | Process entry, child process ownership, and telemetry                  |
|  [12]   | `terminal`    | Line-mode console output and terminal user interfaces                  |

## [02]-[CRATES]

Root `Cargo.toml` joins crates through member glob `libs/rust/*/*`:
- Package names take `rasm-<crate folder>` in kebab case
- Manifests inherit edition, dependency requirements, and lint levels from root through `workspace = true`
- `lib.rs` sits beside `Cargo.toml`, as `[lib]` sets `path = "lib.rs"` and turns off `test`, `doctest`, and `bench`
- Suites are one package per library under `tests/libs/rust/<category>/<crate>/` and per product under `tests/products/ai/<product>/`
- Suites stay out of their library, as Nx selects affected work by package and a folded suite makes fixture binaries installable
- Benchmarks are one package per category under `tests/benchmarks/rust/<category>/`, and harnesses sit under `tests/support/rust/{testing,bench}/`
- Products sit at `products/ai/<product>/`
- Crates split where a dependency stack (HTTP, Arrow, process control) would reach crates that never call it

## [03]-[MODULES]

Modules follow files, and crate roots decide the public surface:
- Each module takes a `snake_case.rs` file, and its descendants a folder of the same stem
- Crate roots re-export items through `pub use` when callers read one API, and expose submodules as namespaces when callers group by domain
- Each item has one public path, and feature gates sit on the module or re-export needing them
- `pub(crate)` marks members shared inside a crate, and a crate-private item with one reader sits in that reader's module
- Crate-private functions called from one body alone live in that body, inlined at one call and a `let` closure at several
- Exported records a constructor guards expose fields as `pub mut(self)`, and exported traits whose impls read crate internals are `pub impl(crate)`

## [04]-[TARGETS]

`@rasm/nx-rust` infers these targets from Cargo manifests:
- `check` runs one dev pass of clippy, dylint, and rustdoc, and `-c clippy` runs clippy alone
- Crates an installable binary reaches gain one `check` configuration per non-dev panic profile (`-c dist`), linting under `--profile <name>`
- `fix` applies clippy and dylint fixes, and `build -c <profile>` builds under a Cargo profile
- `test` runs nextest with libtest JSON and doctests
- `test -c mutants` runs cargo-mutants over the versioned crates a suite depends on, writing `.artifacts/cargo-mutants/<project>`
- `bench` takes its profile from the target name (timing, alloc, counters, paired, heap) and writes `.artifacts/cargo/bench/<project>`
- `bench` configurations cover each profile, `update-<profile>`, `smoke`, and `paired-baseline`
- `install` and `build -c release` build binaries under the `dist` profile
- `clean -c cache` on the Cargo workspace project runs `cargo -Zgc clean gc --max-download-age="0 seconds"`
- `upgrade` moves Cargo pins, and root `check--rust` runs cargo-shear

## [05]-[ENFORCEMENT]

| [INDEX] | [CHECK]            | [REFUSES]                                                  | [SOURCE]                                          |
| :-----: | :----------------- | :--------------------------------------------------------- | :------------------------------------------------ |
|  [01]   | `mod_module_files` | `mod.rs` files                                             | `[workspace.lints.clippy]`                        |
|  [02]   | `inline_modules`   | Inline `mod` blocks outside tests                          | `[workspace.lints.clippy]`                        |
|  [03]   | `ORPHAN_MODULE`    | Source files no module declares and no Cargo target names  | [modules.rs](../../tools/dylint/items/modules.rs) |
|  [04]   | `SINGLE_READER`    | Crate-private items outside the module of their one reader | [modules.rs](../../tools/dylint/items/modules.rs) |
|  [05]   | `tests-layout`     | Benchmark manifests declaring a library                    | `nx.json` `conformance.rules`                     |
