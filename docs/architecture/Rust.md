# [RUST]

Rust library layout, public APIs, and workspace checks.

## [01]-[PLACEMENT]

Place libraries under `libs/rust/<category>/<crate>/`. Name crate folders for their own concepts and give Cargo packages unique kebab-case names. Use [Naming.md](../Naming.md) for source names.

| [INDEX] | [CATEGORY]    | [CRATES]                                                                    | [DOMAIN]                   |
| :-----: | :------------ | :-------------------------------------------------------------------------- | :------------------------- |
|  [01]   | `data`        | `arrow`                                                                     | Columnar interchange       |
|  [02]   | `documents`   | `pdf`, `typst`, `workbooks`                                                 | Documents and spreadsheets |
|  [03]   | `drawing`     | `drafting`, `drawing`, `drawing-views`                                      | 2D drawing                 |
|  [04]   | `geometry`    | `form-finding`, `implicit-modeling`, `mesh`, `planar-geometry`, `proximity` | Geometry and meshes        |
|  [05]   | `geospatial`  | `site`, `solar-geometry`, `weather`                                         | Site, sun, and weather     |
|  [06]   | `graphs`      | `dependency-graph`, `graph-layout`, `network-analysis`                      | Graph analysis and layout  |
|  [07]   | `interchange` | `bcf`, `dwg`, `ifc`                                                         | CAD and BIM formats        |
|  [08]   | `numerics`    | `numerical-analysis`, `optimization`, `regression`, `stats`                 | Solvers and statistics     |
|  [09]   | `numerics`    | `signal-processing`, `dynamic-simulation`                                   | Signals and simulation     |
|  [10]   | `runtime`     | `cli`, `process`, `telemetry`                                               | CLIs, processes, telemetry |
|  [11]   | `services`    | `http`, `mcp`                                                               | HTTP and MCP services      |
|  [12]   | `terminal`    | `console`, `tui`                                                            | Terminal output and UI     |

Crate boundaries follow dependencies and API:

| [INDEX] | [DECISION]      | [CRITERION]                                                        |
| :-----: | :-------------- | :----------------------------------------------------------------- |
|  [01]   | Create category | Distinct crates share a domain                                     |
|  [02]   | Promote domain  | Nested domain spans categories or needs independently built crates |
|  [03]   | Split crate     | Dependencies, feature sets, or build costs warrant isolation       |
|  [04]   | Merge crates    | Capabilities share an API and dependency boundary                  |
|  [05]   | Remove folder   | One module file holds the folder's concern                         |

Keep HTTP, process lifecycle, and Arrow storage in separate crates to limit transitive dependencies and let independent crates build in parallel. `rasm-process` holds platform-specific process handling in `lib.rs`. `derang` and `mcp-muxer` use its API.

## [02]-[CRATE_LAYOUT]

Root `Cargo.toml` sets the resolver, records member globs, and owns the edition in `[workspace.package]`. Library manifests inherit the edition through `edition.workspace = true`, dependency requirements through `[workspace.dependencies]`, and lint levels through `[lints] workspace = true`.

Place `lib.rs` beside `Cargo.toml`. In `[lib]`, set `path = "lib.rs"`, `test = false`, `doctest = false`, and `bench = false`.

```text
libs/rust/data/arrow/
├── Cargo.toml
├── lib.rs
└── storage.rs
```

Library suites are separate Cargo packages under `tests/libs/rust/<category>/<crate>/` and depend on the library through the workspace. Benchmark packages group related crates under `tests/benchmarks/rust/<category>/`. Each package declares its test or benchmark entry points in its manifest.

## [03]-[MODULE_EXPORTS]

Keep submodules private and re-export named items at the crate root when callers use a single API. `rasm-arrow` declares `mod storage;` and names the exported storage operations in `pub use`. Expose submodules as namespaces when callers group them by domain, as in `rasm_ifc::schemas` and `rasm_telemetry::export`. Give each item one public path and apply feature gates to modules or re-exports that require them.

Use `pub(crate)` for members shared only within a crate. Give each module a `snake_case.rs` file and place any descendants in a folder with the same stem. Use [FileOrganization.md](../FileOrganization.md) for declaration order.

## [04]-[ERRORS]

Model failures callers handle separately as variants of a `<Domain>Error` enum. Preserve typed sources when adding domain context. CLI entry points report failures and select exit codes, and protocol boundaries map failures to responses. Use [functional/Rust.md](../functional/Rust.md) for modeling absence, failures, and error conversion.

## [05]-[CHECKS]

| [INDEX] | [COMMAND]                               | [SCOPE]                                                            |
| :-----: | :-------------------------------------- | :----------------------------------------------------------------- |
|  [01]   | `hk check <file.rs>`                    | Formatting through `rustfmt`                                       |
|  [02]   | `nx check <crate>`                      | Clippy, Dylint on non-Windows hosts, rustdoc for buildable targets |
|  [03]   | `nx run rasm:check--rust`               | Dependency bans, licenses, sources, and unused dependencies        |
|  [04]   | `nx run rasm:check--rust -c advisories` | Dependency advisories                                              |

`[workspace.lints]` defines Cargo, rustc, Clippy, and rustdoc lint levels and denies rustc warnings. Cargo checks kebab-case package and feature names. Clippy denies `mod.rs` through `mod_module_files`, inline modules outside tests through `inline_modules`, and unchecked `unwrap` and `expect` calls through their respective lints.

Dylint's `ORPHAN_MODULE` requires source files in module directories to have a module declaration or Cargo target. `SINGLE_READER` checks crate-private item placement, and `FORWARDING_FUNCTION` detects calls that pass each parameter unchanged and return the result. [modules.rs](../../tools/dylint/items/modules.rs)

Use [Quality.md](../Quality.md) to choose where a new check belongs.
