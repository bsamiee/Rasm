# [RUST]

Categories, crate boundaries, and module layout of `libs/rust/`.

## [01]-[CATEGORIES]

Crates sit at `libs/rust/<category>/<crate>/` under these categories:

| [INDEX] | [CATEGORY]    | [FIELD]                                                                |
| :-----: | :------------ | :--------------------------------------------------------------------- |
|  [01]   | `data`        | Columnar records and storage                                           |
|  [02]   | `documents`   | Document formats: PDF, Typst, and spreadsheet workbooks                |
|  [03]   | `drawing`     | 2D drawing models, drafting annotation, and drawing views              |
|  [04]   | `geometry`    | Planar and solid geometry, meshes, implicit fields, and form finding   |
|  [05]   | `geospatial`  | Sites, solar geometry, and weather                                     |
|  [06]   | `graphs`      | Graph evaluation, analysis, and layout                                 |
|  [07]   | `interchange` | CAD and BIM exchange formats                                           |
|  [08]   | `numerics`    | Solvers, optimization, regression, statistics, signals, and simulation |

## [02]-[CRATES]

Root `Cargo.toml` joins crates through member glob `libs/rust/*/*`:
- Package names take `rasm-<crate folder>` in kebab case
- Manifests inherit edition, dependency requirements, and lint levels from root through `workspace = true`
- `lib.rs` sits beside `Cargo.toml`, as `[lib]` sets `path = "lib.rs"` and turns off `test`, `doctest`, and `bench`
- Suites are separate packages under `tests/libs/rust/<category>/<crate>/`, and benchmarks one package per category under `tests/benchmarks/rust/`
- Crates split where a dependency stack (HTTP, Arrow, process control) would reach crates that never call it

## [03]-[MODULES]

Modules follow files, and crate roots decide the public surface:
- Each module takes a `snake_case.rs` file, and its descendants a folder of the same stem
- Crate roots re-export items through `pub use` when callers read one API, and expose submodules as namespaces when callers group by domain
- Each item has one public path, and feature gates sit on the module or re-export needing them
- `pub(crate)` marks members shared inside a crate, and a crate-private item with one reader sits in that reader's module

## [04]-[ENFORCEMENT]

| [INDEX] | [CHECK]            | [REFUSES]                                                  | [SOURCE]                                          |
| :-----: | :----------------- | :--------------------------------------------------------- | :------------------------------------------------ |
|  [01]   | `mod_module_files` | `mod.rs` files                                             | `[workspace.lints.clippy]`                        |
|  [02]   | `inline_modules`   | Inline `mod` blocks outside tests                          | `[workspace.lints.clippy]`                        |
|  [03]   | `ORPHAN_MODULE`    | Source files no module declares and no Cargo target names  | [modules.rs](../../tools/dylint/items/modules.rs) |
|  [04]   | `SINGLE_READER`    | Crate-private items outside the module of their one reader | [modules.rs](../../tools/dylint/items/modules.rs) |
|  [05]   | `tests-layout`     | Benchmark manifests declaring a library                    | `nx.json` `conformance.rules`                     |
