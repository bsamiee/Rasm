# [RUST]

Start with the operation an outside caller needs. A Cargo package groups targets that ship together. Each crate has a module tree. Its public API consists of the items callers can reach through that tree, its trait implementations and its exported macros.

Use [API design](../API.md) for what callers need from a crate, [File organization](../FileOrganization.md) for shared boundaries, [Functional Rust](../functional/Rust.md) for implementations and `rust:build` for manifests and toolchains.

## [01]-[PACKAGES]

Give a package its own version, dependencies and public API when callers can use it as a complete product. Workspace members share build settings and a lockfile.

- Put libraries in `libs/rust/<category>/<package>` under the field a caller would search for across languages
- Name packages in kebab case. Cargo derives the Rust crate identifier with underscores. A registry prefix belongs to the package name
- Keep formats, algorithms and optional backends of one model together. A backend that brings a large dependency tree can be a feature
- Merge siblings that exchange private state, mirror each other's types or force callers to assemble a single operation across packages
- Keep a separate package when its API solves an independent problem. A shared dependency or a shared consumer alone establishes no boundary
- Products in `products/` compose library capabilities with their own commands, host registrations, defaults and content
- Suites mirror their subject under `tests/libs/rust/` or `tests/products/`. Benchmarks group related workloads under `tests/benchmarks/rust/`

For example, `terminal/cli` owns command invocation, structured output and interactive sessions. `system/processes` groups child lifetimes, exit observation and login environments under `supervision`. Entry points subscribe to termination events and get process exit codes through `signals`. A transport can launch a command with `capture` or attach to standard streams through `stdio`. `observability/telemetry` owns signal export and recording for any instrumented program.

## [02]-[TARGETS]

[Cargo targets](https://doc.rust-lang.org/cargo/reference/cargo-targets.html) have separate crate roots. A package can have one library and any number of executables. Name the path of each target explicitly in its manifest.

| [INDEX] | [TARGET]                 | [ROOT]               | [RESPONSIBILITY]                                                          |
| :-----: | :----------------------- | :------------------- | :------------------------------------------------------------------------ |
|  [01]   | Library                  | `lib.rs`             | Declare modules and expose the shared public API                          |
|  [02]   | Executable               | `main.rs`            | Supply process inputs, compose the operation and return its exit status   |
|  [03]   | Host plug-in             | `lib.rs`             | Declare the library type the host loads and register the required symbols |
|  [04]   | Integration test or peer | Manifest target path | Drive the public contract or play the other end of a protocol             |
|  [05]   | Build script             | `build.rs`           | Perform build-time work Cargo cannot express through the manifest         |

- Keep only targets with a distinct reader. A binary uses its package's library through its crate name when both targets are needed
- Register lint passes in the library that Dylint loads. Keep each rule with the syntax or type it inspects
- Executables own process inputs, runtime setup, shutdown and exit status. Commands and services own the work
- Declare a shared file in one module tree. Repeating `mod` across targets compiles different copies with distinct type identities
- Group related cases under a target named for the subject. Custom harnesses and process-wide allocators can need separate targets
- Name a fixture program's root after the program. Give it a directory when it has child modules
- Crate attributes belong to the target that uses them. Gate an unstable feature with `cfg_attr` when only optional modules need it

## [03]-[PUBLIC_API]

Start with the imports a caller needs. A primary type can be reachable at the root. A caller exploring a capability should find its operations, parameters, result types and applicable traits together in rustdoc. The public module tree can differ from the layout of the implementation.

```rust
mod encoding;
pub mod layout;
pub mod text;

pub use encoding::Document;
pub use text::Span;
```

Here callers can name `Document` without depending on the private codec. A span shared by document and layout operations is convenient at the root. `text::Span` still belongs beside the text operations. Both paths name the same type. Renaming a public module affects its callers even when a root re-export survives.

- Keep crate attributes, the root module tree and its selected exports in `lib.rs`. Put implementations with their domain
- Let a domain module choose the paths of its children. `layout.rs` can declare `mod flow;` and export `pub use flow::Lines;` as `layout::Lines`
- Keep distinct operations in their domains. A root with a growing inventory of every type and function obscures those boundaries
- Use `pub use` where it hides an implementation choice, makes a signature nameable or simplifies a common import
- Name each re-exported item, as globs publish every public item the source module adds later
- Give a method the receiver whose state it reads or consumes. A free function fits an operation on foreign types or a composition across peers
- Import foreign types from their owner, or re-export one an exported signature names
- Mark each direct dependency appearing in the public contract `public = true`
- Reach every item an exported `macro_rules!` names through `$crate` and a public path, and the caller's package through `::core::env!`
- Procedural macros run in their own compiler target

[Tokio](https://docs.rs/tokio/latest/tokio/) groups operations by capability and feature. [Petgraph](https://docs.rs/petgraph/latest/petgraph/) separates graph storage, traversal and algorithms. [Serde JSON](https://docs.rs/serde_json/latest/serde_json/) combines common root operations with focused modules.

## [04]-[VISIBILITY]

[Rust visibility](https://doc.rust-lang.org/reference/visibility-and-privacy.html) expresses which callers can depend on a declaration. Use the smallest scope that includes them.

| [INDEX] | [READERS]                        | [FORM]                                    |
| :-----: | :------------------------------- | :---------------------------------------- |
|  [01]   | One expression or calculation    | Local binding, closure or nested function |
|  [02]   | Declaring module and descendants | Private item                              |
|  [03]   | Parent and its descendants       | `pub(super)`                              |
|  [04]   | Subtree of a named ancestor      | `pub(in crate::domain)`                   |
|  [05]   | Domains within one target        | `pub(crate)`                              |
|  [06]   | Other targets or packages        | `pub` reachable through a public path     |

- Keep algorithms, resource lifetimes and recovery decisions named even with one caller. Inline simple expressions at their only use
- Child modules can read private items of their ancestors. A sibling imports from the declaring module through their common ancestor
- Binaries expose no Rust library API. Host entries follow their loader's visibility and calling convention
- Make public parameter and result types nameable. Use `pub mut(self)` for fields whose writes require a local invariant
- Restrict implementations with `pub impl(crate) trait` when only the defining crate can uphold the contract

## [05]-[MODULES]

[Rust module lookup](https://doc.rust-lang.org/reference/items/modules.html) reads `text.rs` beside `text/` and `text/shaping.rs` for its child. Name modules in snake case after their subject.

- Group a model with its invariants and operations. Keep types together when they participate in the same decision
- Split at a distinct responsibility, such as shaping text or watching a process exit. Keep each child with the inputs and decisions it owns
- Let a parent state the shared model or declare the capabilities below it. Collapse a chain of forwarding modules into its owner
- Place embedded assets beside their reader. Use the native file tree in place of `mod.rs`, inline modules and `#[path]` redirects
- Keep internal details private even when a test exercises them through a public operation. Preserve complete capabilities with no current caller

## [06]-[FEATURES]

[Cargo unifies features](https://doc.rust-lang.org/cargo/reference/features.html#feature-unification) requested by different consumers. Enabling another capability must preserve existing calls and matches.

- Give a capability its own errors when its failures are independent. Mark a shared public enum `#[non_exhaustive]` when features add variants
- Give a feature its capability's name and activate optional dependencies with `dep:<package>`
- Gate the module that needs the stack. Gate an individual trait implementation where the type exists with or without it
- Put parameters that vary per call on the operation. Select platform implementations with `cfg` or `cfg_select!`
- Declare dependency features where their APIs are used. A workspace build can supply missing features through unrelated consumers
- Keep the default installation useful. A caller selecting one transport should pay only for that transport and its prerequisites

## [07]-[FAILURES]

Return a source error directly when it already describes the failure. Introduce a failure type when a caller needs another recovery choice or missing context.

- Put a local failure beside the operation that creates it. Share one error across a domain whose callers handle the same alternatives
- Use `errors.rs` for a recovery contract shared across modules. Expose the shared error where callers handle it
- Carry the original source and the path, position or input the source lacks. Derive conversions for unambiguous cases
- Preserve the identity of each independent refusal. Render diagnostics and choose a status once at the program boundary

## [08]-[ENFORCEMENT]

Read the public paths in the suite's imports and generated API alongside the manifest. Use those imports to exercise construction, typical work, failure handling and shutdown. Review what a caller has to import and whether a change to a private implementation would break that code.

| [INDEX] | [CHECK]                         | [REFUSES]                                      | [SOURCE]                                   |
| :-----: | :------------------------------ | :--------------------------------------------- | :----------------------------------------- |
|  [01]   | `mod_module_files`              | `mod.rs` files                                 | `[workspace.lints.clippy]`                 |
|  [02]   | `inline_modules`                | Inline `mod` blocks                            | `[workspace.lints.clippy]`                 |
|  [03]   | `multiple_inherent_impl`        | Second inherent `impl` block of a type         | `[workspace.lints.clippy]`                 |
|  [04]   | `error_impl_error`              | Error types named `Error`                      | `[workspace.lints.clippy]`                 |
|  [05]   | `redundant_feature_names`       | Feature names with `use-`, `with-`, `-support` | `[workspace.lints.clippy]` `cargo` group   |
|  [06]   | `negative_feature_names`        | Feature names with `no-` or `not-`             | `[workspace.lints.clippy]` `cargo` group   |
|  [07]   | `unreachable_pub`               | `pub` items with no accessible path            | `[workspace.lints.rust]`                   |
|  [08]   | `unnameable_types`              | Public types consumers cannot name             | `[workspace.lints.rust]`                   |
|  [09]   | `dead_code_pub_in_binary`       | `pub` items of binary crates nothing reads     | `[workspace.lints.rust]`                   |
|  [10]   | `exported_private_dependencies` | Signatures naming a non-`public` dependency    | Manifest `cargo-features`                  |
|  [11]   | `non_kebab_case_packages`       | Package names off kebab case                   | `[workspace.lints.cargo]`                  |
|  [12]   | `non_kebab_case_features`       | Feature names off kebab case                   | `[workspace.lints.cargo]`                  |
|  [13]   | `non_kebab_case_bins`           | Binary names off kebab case                    | `[workspace.lints.cargo]` `pedantic` group |
|  [14]   | `ORPHAN_MODULE`                 | Source files no module or target declares      | [Taraz][orphan-module]                     |
|  [15]   | `SINGLE_READER`                 | Movable expressions with one reader            | [Taraz][single-reader]                     |
|  [16]   | `FORWARDING_FUNCTION`           | Functions forwarding parameters unchanged      | [Taraz][forwarding-function]               |
|  [17]   | `REEXPORTED_DEPENDENCY`         | Dependency re-exports no signature names       | [Taraz][reexported-dependency]             |
|  [18]   | `NEEDLESS_IMPORT_RENAME`        | Named aliases in imports and exports           | [Taraz][needless-import-rename]            |

[orphan-module]: ../../products/developer/dylint/taraz/rules/orphan_module.md
[single-reader]: ../../products/developer/dylint/taraz/rules/single_reader.md
[forwarding-function]: ../../products/developer/dylint/taraz/rules/forwarding_function.md
[reexported-dependency]: ../../products/developer/dylint/taraz/rules/reexported_dependency.md
[needless-import-rename]: ../../products/developer/dylint/taraz/rules/needless_import_rename.md
