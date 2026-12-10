# [RUST]

Crate taxonomy, Cargo workspace metadata, flat crate layout, module exports, errors, and lint checks for `libs/rust/`.

## [01]-[TAXONOMY]

Rust crates sit at uniform 2-level paths, `libs/rust/<category>/<crate>/`, inside the root Cargo workspace (`resolver = "3"`, `edition = "2024"`). Category names match TypeScript, Swift, C++, .NET, and Python without mechanism buckets.

| [INDEX] | [CATEGORY]      | [CRATES]                                                           | [BOUNDARY]                           |
| :-----: | :-------------- | :----------------------------------------------------------------- | :----------------------------------- |
|  [01]   | `ai`            | `mcp`                                                              | MCP servers and clients              |
|  [02]   | `data`          | `arrow`                                                            | Columnar interchange and Arrow       |
|  [03]   | `documents`     | `pdf`, `typst`, `workbooks`                                        | Documents, parsing, spreadsheets     |
|  [04]   | `drawing`       | `linework`, `views`, `drafting`                                    | 2D linework, views, drafting         |
|  [05]   | `geometry`      | `planar`, `mesh`, `proximity`, `implicit-modeling`, `form-finding` | Computational geometry and meshes    |
|  [06]   | `geospatial`    | `site`, `solar`, `weather`                                         | Site terrain, solar, weather         |
|  [07]   | `graphs`        | `dependencies`, `layout`, `network-analysis`                       | DAGs, layout, network analysis       |
|  [08]   | `interchange`   | `bcf`, `dwg`, `ifc`                                                | CAD and BIM format codecs            |
|  [09]   | `network`       | `http`                                                             | HTTP clients and transport           |
|  [10]   | `numerics`      | `analysis`, `optimization`, `regression`, `stats`                  | Solvers, statistics, signals         |
|  [11]   | `observability` | `telemetry`                                                        | Tracing, metrics, diagnostics        |
|  [12]   | `system`        | `cli`, `console`, `process`, `tui`                                 | Processes, CLI, console, terminal UI |

Category `numerics/` holds `signal-processing` and `dynamic-simulation` beside the crates listed above.

Category vocabulary stays shared across `libs/` (`data`, `developer`, `documents`, `drawing`, `geometry`, `graphics`, `macos`, `messaging`, `network`, `observability`, `rhino`, `system`, `typography`, `ui`, `web`) with Rust-specific domains (`ai`, `geospatial`, `graphs`, `interchange`, `numerics`). Category rules eliminate workspace drift and banned mechanism buckets (`runtime`, `services`, `terminal`, `shared`, `common`, `utils`, `helpers`, `misc`, `types`, `internal`, `bridge`):
- `runtime/telemetry` moves to `observability/telemetry`; `runtime/{cli,process}` and `terminal/{console,tui}` move to `system/`
- `services/http` moves to `network/http`; `services/mcp` moves to `ai/mcp`
- Focused crates (`rasm-http`, `rasm-process`, `rasm-arrow`) stay separate to limit transitive dependencies and maximize parallel builds

## [02]-[PROMOTION]

Crate splits, folds, promotions, and stutter renames follow dependency graph and domain rules:

| [INDEX] | [ACTION]        | [CONDITION]                                        | [EXAMPLE]                                                     |
| :-----: | :-------------- | :------------------------------------------------- | :------------------------------------------------------------ |
|  [01]   | Create category | Crates enter a shared domain or cohesive field     | `network/http`, `ai/mcp`, `observability/telemetry`           |
|  [02]   | Promote nested  | Sub-domain mixes axes or grows independent crates  | Promote nested domain up to `libs/rust/<category>/`           |
|  [03]   | Split crate     | Dependencies, feature graph, or build cost diverge | Keep `http`, `process`, `arrow` as separate crates            |
|  [04]   | Fold crate      | Single-file crate adds zero dependency boundary    | Merge into owning crate as a focused `.rs` module             |
|  [05]   | Dissolve folder | Submodule directory holds one file alone           | Collapse single child into `foo.rs`                           |
|  [06]   | Rename stutter  | Folder repeats parent category or banned term      | `planar-geometry` -> `planar`, `shared.rs` -> `primitives.rs` |

Stuttering crate folders rename while keeping globally unique `rasm-*` Cargo package names:

| [INDEX] | [STUTTERING_PATH]             | [TARGET_PATH]         | [PACKAGE_NAME]            |
| :-----: | :---------------------------- | :-------------------- | :------------------------ |
|  [01]   | `drawing/drawing`             | `drawing/linework`    | `rasm-drawing`            |
|  [02]   | `drawing/drawing-views`       | `drawing/views`       | `rasm-drawing-views`      |
|  [03]   | `geometry/planar-geometry`    | `geometry/planar`     | `rasm-planar-geometry`    |
|  [04]   | `graphs/dependency-graph`     | `graphs/dependencies` | `rasm-dependency-graph`   |
|  [05]   | `graphs/graph-layout`         | `graphs/layout`       | `rasm-graph-layout`       |
|  [06]   | `numerics/numerical-analysis` | `numerics/analysis`   | `rasm-numerical-analysis` |
|  [07]   | `geospatial/solar-geometry`   | `geospatial/solar`    | `rasm-solar-geometry`     |

Module naming rules:
- Package names use kebab-case `rasm-<domain>` (`cargo::non_kebab_case_packages = "deny"`)
- Source filenames use `snake_case.rs` naming domain concepts; `shared.rs`, `utils.rs`, `helpers.rs`, `common.rs`, `types.rs`, `bridge.rs` stay banned
- Rust 2018+ module layout (`foo.rs` + `foo/bar.rs`) is mandatory; `mod.rs` files stay banned (`clippy::mod_module_files = "deny"`)

## [03]-[CRATE_LAYOUT]

Cargo defaults to `src/lib.rs`, whereas Rasm omits `src/` and `internal/` across all workspace crates to match flat roots across `libs/` and pair with external `tests/libs/rust/`:

```text
libs/rust/system/process/
├── Cargo.toml         # [lib] path = "lib.rs", test = false, doctest = false, bench = false
├── lib.rs             # Crate root, [COMPOSITION] mod declarations, [EXPORTS] pub use
├── command.rs
└── signal.rs
```

Trade-off and manifest discipline:
- Every library `Cargo.toml` sets `[lib] path = "lib.rs"` with `test = false`, `doctest = false`, `bench = false`, keeping tests in `tests/libs/rust/`
- Omitting `src/lib.rs` departs from Cargo's default to keep zero `src/` folders monorepo-wide, validated by `tools/dylint` `ORPHAN_MODULE`
- Root `[workspace.package]` owns shared metadata (`edition`, `authors`, `license`, `repository`, `homepage`), inherited via `*.workspace = true`
- `[workspace.dependencies]` is a zero-cost version catalog; glob entries under `[workspace].members` stay sorted alphabetically
- `[lints] workspace = true` appears in every crate manifest

## [04]-[MODULE_EXPORTS]

Crate root `lib.rs` follows one visibility policy without mixing duplicate exports:
- Single-domain crates keep submodules private (`mod`) and re-export public items at root via explicit `pub use`, never wildcard `pub use foo::*`
- Multi-domain or feature-gated crates expose `pub mod <domain>` (`rasm_telemetry::otlp`, `rasm_ifc::schema`) without duplicating root exports
- Internal cross-module items use `pub(crate)` in place of `pub`; orphan module files fail `tools/dylint` `ORPHAN_MODULE`

## [05]-[ERRORS]

Error enums model domain failures as exhaustive algebraic types:
- Fallible crates define a `<Domain>Error` enum (`LineworkError`, `ProcessError`, `McpError`) implementing `std::error::Error`, `Display`, and `Debug`
- Pure domain errors stay free of HTTP status codes, CLI exit codes, or transport framing; host binaries map crate errors at entry points
- Fallible functions return `Result<T, E>` or `Option<T>`; `unwrap` and `expect` stay denied in library crates

## [06]-[ENFORCEMENT]

Checks verify compilation, clippy, cargo lints, custom dylint rules, dependencies, and workspace hygiene with warnings denied:

| [INDEX] | [CHECKER]               | [ENFORCED_INVARIANTS]                                                                          |
| :-----: | :---------------------- | :--------------------------------------------------------------------------------------------- |
|  [01]   | `rustc` (`-D warnings`) | `nonstandard_style`, `unreachable_pub`, `unsafe_code`, edition `2024` diagnostics              |
|  [02]   | `clippy`                | `all`, `cargo`, `nursery`, `pedantic`, `mod_module_files`, `inline_modules`, `unwrap_used`     |
|  [03]   | `cargo` lints           | `[workspace.lints.cargo]`: `non_kebab_case_packages`, `non_kebab_case_features`, `pedantic`    |
|  [04]   | `tools/dylint`          | `ORPHAN_MODULE`, `SINGLE_READER`, `FORWARDING_FUNCTION`, error and concurrency lints           |
|  [05]   | `cargo deny` / `shear`  | License allowlist, advisory audit, unused dependency detection                                 |
|  [06]   | `rustfmt`               | Uniform formatting via `hk check`                                                              |
|  [07]   | `nx conformance:check`  | Target rules to add: ban `runtime/`/`services/`/`terminal/`/`src/`, verify `workspace.package` |
