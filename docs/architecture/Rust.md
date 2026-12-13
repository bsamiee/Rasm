# [RUST]

Division of Rust code into categories, Cargo packages, crates, modules, and folders, and the public API each crate exposes.

Use [File organization](../FileOrganization.md) for rules every language shares, and `rust:build` for member manifests, dependency catalog, profiles, and Cargo commands of each target.

## [01]-[CATEGORIES]

Library paths read `libs/rust/<category>/<crate>/[<domain>/]<module>.rs`, crates sitting 2 levels under `libs/rust/` for the workspace `members` glob.

## [02]-[PACKAGES]

Cargo builds, versions, publishes, and switches features per package, and each target compiles to one crate, the boundary `pub(crate)` draws:
- Dependency stacks some consumers never call sit behind a feature of the crate owning the concern, gating the modules calling them
- Macros are `macro_rules!` rules (`derive()`, `attr()`) in the module declaring items they expand to, as `#[macro_export]` roots them anywhere
- Procedural macros enter for input `macro_rules!` cannot parse, as package `<package>-macros` consumers depend on beside its library
- Procedural expansions name library items by `::<crate>::<Item>`, as a `proc-macro` crate exports macros alone and has no `$crate`

| [INDEX] | [SMELL]                                               | [REBUILD]                                               |
| :-----: | :---------------------------------------------------- | :------------------------------------------------------ |
|  [01]   | Crate split to isolate one dependency stack           | Feature of the owning crate gating modules that call it |
|  [02]   | `-macros` package of expansions `macro_rules!` states | `derive()` or `attr()` rule in the crate it expands to  |

## [03]-[ENTRY_FILES]

Library and product packages hold one target, a `[lib]` or a `[[bin]]`, compiled from one crate root at package root. Roots state crate attributes, module tree, public API, and the entries a host resolves at crate root alone:

| [INDEX] | [TARGET]             | [ROOT]    | [HOLDS]                                                                        |
| :-----: | :------------------- | :-------- | :----------------------------------------------------------------------------- |
|  [01]   | Library              | `lib.rs`  | `#![feature]` gates, `mod` lines, `pub use` lines                              |
|  [02]   | Binary               | `main.rs` | `#![feature]` gates, `mod` lines, `fn main`                                    |
|  [03]   | Library a host loads | `lib.rs`  | Library lines, each entry its host requires at root (`#[proc_macro]` function) |

- Library roots hold no item with a body, and crate-level constants sit in the module of the concept they quantify
- `fn main` builds the async runtime the composed program runs on, and binary crates declare their error in `errors.rs`
- Products hold one `[[bin]]` named for the product, and a second program is a product of its own
- Suites run products through their built binary (`artifact = "bin"` row), and logic a test calls in process belongs in a library
- Roots take `lib.rs` or `main.rs`, as a root named `<concept>.rs` resolves `mod` lines beside it where every other module resolves into its folder
- Gates sit in the root of each crate reading them, `#![cfg_attr(feature = "<feature>", feature(..))]` where one feature's modules alone read one

| [INDEX] | [SMELL]                                                    | [REBUILD]                                                     |
| :-----: | :--------------------------------------------------------- | :------------------------------------------------------------ |
|  [01]   | Product package of 2 or more `[[bin]]` targets             | Product per program, shared capability in its field's library |
|  [02]   | Root named for its concept (`[lib] path = "<concept>.rs"`) | `lib.rs`, the concept in its root concept module              |

## [04]-[EXPORTS]

Library modules stay private, and root `pub use` lines are the crate's public API, each item at one path, `<crate>::<Item>`:
- Roots declare each top-level module as `mod <module>;` and list each public item once by its full path (`pub use <domain>::<module>::<Item>;`)
- `unreachable_pub` refuses a `pub` item no `pub use` reaches, and rustc refuses a `pub use` of a narrower item, so keywords and list agree
- Folders and module names organize readers alone, as no consumer path names them, and a module moves without breaking any consumer
- Imports read `crate::<Item>` for public items, `super::<Item>` for a parent's private items, and `crate::<path>::<Item>` for other crate items
- Every type a public signature names is public API, as `unnameable_types` refuses a type consumers cannot name
- Operations are members of the type their module declares, the value they return or options they read (`<Type>::read(&<model>)`)
- Models 2 or more modules read hold operations on the model alone (open, save), and every other module's operations take it as a parameter
- Free functions stand at root where no crate type owns the operation (a foreign type's operation, a workflow across types), named for that operation
- Dependencies a public signature names take `public = true` on their row, and consumers import their types from the dependency
- `#[macro_export]` macros take the crate root path Rust gives them and expand to public items through `$crate::<Item>`

| [INDEX] | [SMELL]                                                           | [REBUILD]                                                 |
| :-----: | :---------------------------------------------------------------- | :-------------------------------------------------------- |
|  [01]   | `pub mod <module>` beside or in place of root `pub use`           | Private module, its public items listed at root           |
|  [02]   | `pub use <module>::*`                                             | Each item named                                           |
|  [03]   | `pub use <module>::<Item> as <Other>`                             | Item renamed at its declaration                           |
|  [04]   | `<domain>.rs` re-exporting its children for the root              | Root names each item by its full path                     |
|  [05]   | `pub(crate) use` of another module's item                         | Readers import from the declaring module                  |
|  [06]   | `pub use <dependency>::<Item>`                                    | Consumers import from dependency, its row `public = true` |
|  [07]   | Free function at root whose name needs its module (`read`, `set`) | Associated function of the type it returns or reads       |
|  [08]   | Model `impl` holding operations of the modules reading it         | Operations move to the types those modules declare        |
|  [09]   | `#[doc(hidden)] pub` item or `__private` module for a macro       | Macro expands to public items alone                       |

## [05]-[VISIBILITY]

Each declaration takes the narrowest scope its readers need, stated by Rust's visibility and restriction keywords:

| [INDEX] | [SCOPE]               | [MECHANISM]                                                 |
| :-----: | :-------------------- | :---------------------------------------------------------- |
|  [01]   | One function          | Closure or nested `fn` in its body                          |
|  [02]   | Module and children   | No modifier                                                 |
|  [03]   | Crate                 | `pub(crate)`                                                |
|  [04]   | Consumers             | `pub`, listed in a root `pub use`                           |
|  [05]   | Field writes          | `pub mut(self)` field, read anywhere, written in its module |
|  [06]   | Trait implementations | `pub impl(crate) trait`, implemented in its crate alone     |

- Private is the default and reaches a module's children, and an item takes `pub(crate)` once a module outside that subtree reads it
- Child modules the root's `pub use` lines or another module reads are `pub(crate) mod`, and children their parent alone reads are `mod`
- `pub(crate)` names the crate where `pub(super)` and `pub(in <path>)` name a module position each folder move changes, so crates use it alone
- Binary crates have no consumers, so their items are private or `pub(crate)`
- Workspace crates reach each other through public API alone, as Rust has no scope between crate and world

| [INDEX] | [SMELL]                                                           | [REBUILD]               |
| :-----: | :---------------------------------------------------------------- | :---------------------- |
|  [01]   | `_name`, `internal`, `private`, or `detail` module, `Impl` suffix | Narrowest mechanism     |
|  [02]   | Sealed trait (`mod private { pub trait Sealed }`)                 | `pub impl(crate) trait` |
|  [03]   | Getter per field of a record its constructor guards               | `pub mut(self)` field   |
|  [04]   | `pub(super)` or `pub(in crate::<path>)`                           | `pub(crate)`            |
|  [05]   | `pub` item in a binary crate                                      | `pub(crate)` or private |

## [06]-[MODULES]

Modules are `.rs` files, `<concept>.rs` holding `<Concept>` with every `impl` of it:
- Types consumers name apart take modules of their own, and a module's subordinate types are those its primary type alone names
- Trait impls for a crate type sit in that type's module, and impls of a crate trait for foreign types in the trait's module
- Crate-private items with one reader live in that reader's module, or inside its body where one function reads them

## [07]-[FOLDERS]

Rust reads a module from `<module>.rs` and its children from `<module>/`, so a folder exists only as a module's children, beside the file of its stem:
- Package roots hold `Cargo.toml`, `build.rs` for a build script, the crate root, `errors.rs`, and the root concept module
- Files a module embeds (`include_str!`, `include_bytes!`) sit beside that module, as both macros resolve paths from their reading file
- `<domain>.rs` declares its children and holds the concept they share (a trait its kinds implement), `mod` lines alone where they share none
- Suites and fixtures sit at the crate's path under `tests/libs/rust/` or `tests/products/`, benchmarks per category under `tests/benchmarks/rust/`

| [INDEX] | [SMELL]                                                               | [REBUILD]                                 |
| :-----: | :-------------------------------------------------------------------- | :---------------------------------------- |
|  [01]   | `mod.rs`, inline `mod` block, or `#[path]` attribute                  | `<module>.rs` beside `<module>/`          |
|  [02]   | Module named for its folder (`<domain>/<domain>.rs`)                  | Its items move into `<domain>.rs`         |
|  [03]   | `#[cfg(test)]` module, `tests/` or `benches/` folder inside a package | Suite or benchmark package under `tests/` |

## [08]-[FEATURES]

Cargo unifies features across every package of a build, so each feature adds modules and items and changes no item another feature set compiles:
- Features enable optional dependencies through `dep:<crate>`, which keeps an optional dependency's implicit feature out of the public API
- Features name the capability they add in kebab case (`fetch`, `geometry`), and one adding impls of a foreign crate's traits takes its name (`serde`)
- `default` lists features the crate's whole concern needs, and a consumer skips a stack it never calls through `default-features = false`
- `#[cfg(feature = "<feature>")]` sits on the `mod` line of each module calling a gated dependency and on each `pub use` line listing its items
- Always-built modules implementing a gated trait carry the gate on that `impl` alone
- Platforms differ through `cfg(target_os = "<os>")` and `cfg_select!` on the differing part, as a feature names capability a consumer picks

| [INDEX] | [SMELL]                                                                 | [REBUILD]                                         |
| :-----: | :---------------------------------------------------------------------- | :------------------------------------------------ |
|  [01]   | Features excluding each other (`compile_error!` on both)                | Parameter, type parameter, or crates of their own |
|  [02]   | Feature changing behavior of items other features compile               | Parameter, or a module the feature adds           |
|  [03]   | Feature name with a placeholder or negative word (`with-<x>`, `no-<x>`) | Capability or integrated crate name               |
|  [04]   | `testing` or `test-utils` feature exposing crate-private items          | Suite driving the public API                      |
|  [05]   | `#[cfg(feature)]` inside shared module bodies                           | Gated part in a module of its own                 |
|  [06]   | Feature selecting a platform                                            | `cfg_select!` on the target                       |

## [09]-[ERRORS]

Each crate declares one error enum in root `errors.rs`, `<Crate>Error` with its crate or product folder name in PascalCase, beside the fieldless reason enums its variants hold:
- Refusals of a part nest as variants of the one error (`Box<Self>`, `NEVec<(<Key>, Self)>`)
- Errors a derive generates (`nutype` `<Name>Error`) reach the crate error as one `#[from]` variant
- Binary crates convert their error into the exit status `fn main` returns
- Use `rust:coding` for variants, messages, sources, and exit statuses

| [INDEX] | [SMELL]                                            | [REBUILD]                            |
| :-----: | :------------------------------------------------- | :----------------------------------- |
|  [01]   | `error.rs`, `failure.rs`, or a type named `Error`  | `errors.rs` declaring `<Crate>Error` |
|  [02]   | Crate error named for a word other than its folder | `<Crate>Error`                       |

## [10]-[NAMES]

Names derive from path and concept, so each fact sits in one place, with identifier casing from `docs/Naming.md`:

| [INDEX] | [NAME]          | [FORM]                                                                                     |
| :-----: | :-------------- | :----------------------------------------------------------------------------------------- |
|  [01]   | Category        | Field term in kebab case, one across languages                                             |
|  [02]   | Crate folder    | Concept name in kebab case, no category word                                               |
|  [03]   | Library package | `<prefix>-<folder>`, `<prefix>-<category>-<folder>` where another field shares the word    |
|  [04]   | Library crate   | Package name with `_`, as Cargo derives it, no `[lib] name`                                |
|  [05]   | Product         | Product name in kebab case, one spelling for folder, package, and binary                   |
|  [06]   | Domain folder   | Field term in snake case, plural for kinds of one concept, other than its parent's word    |
|  [07]   | Module file     | Concept in snake case, `<concept>.rs` holding `<Concept>`                                  |
|  [08]   | Public item     | Unique at crate root, a role word shared by 2 concepts qualified by each (`<Concept>Kind`) |
|  [09]   | Feature         | Capability in kebab case, or integrated crate's name                                       |
|  [10]   | Error           | `<Crate>Error` in `errors.rs`                                                              |

- `<prefix>` names the owner's crates.io identity, as crates.io holds one global namespace, and no other name carries a repository word

| [INDEX] | [SMELL]                                           | [REBUILD]               |
| :-----: | :------------------------------------------------ | :---------------------- |
|  [01]   | `-rs` or `-rust` in a package name                | Concept name            |
|  [02]   | Package or binary name other than its folder word | One field term for both |

## [11]-[ENFORCEMENT]

| [INDEX] | [CHECK]                         | [REFUSES]                                      | [SOURCE]                                                                                           |
| :-----: | :------------------------------ | :--------------------------------------------- | :------------------------------------------------------------------------------------------------- |
|  [01]   | `mod_module_files`              | `mod.rs` files                                 | `[workspace.lints.clippy]`                                                                         |
|  [02]   | `inline_modules`                | Inline `mod` blocks                            | `[workspace.lints.clippy]`                                                                         |
|  [03]   | `multiple_inherent_impl`        | Second inherent `impl` block of a type         | `[workspace.lints.clippy]`                                                                         |
|  [04]   | `error_impl_error`              | Error types named `Error`                      | `[workspace.lints.clippy]`                                                                         |
|  [05]   | `redundant_feature_names`       | Feature names with `use-`, `with-`, `-support` | `[workspace.lints.clippy]` `cargo` group                                                           |
|  [06]   | `negative_feature_names`        | Feature names with `no-` or `not-`             | `[workspace.lints.clippy]` `cargo` group                                                           |
|  [07]   | `unreachable_pub`               | `pub` items no root `pub use` reaches          | `[workspace.lints.rust]`                                                                           |
|  [08]   | `unnameable_types`              | Public types consumers cannot name             | `[workspace.lints.rust]`                                                                           |
|  [09]   | `dead_code_pub_in_binary`       | `pub` items of binary crates nothing reads     | `[workspace.lints.rust]`                                                                           |
|  [10]   | `exported_private_dependencies` | Signatures naming a non-`public` dependency    | `.cargo/config.toml` `public-dependency`                                                           |
|  [11]   | `non_kebab_case_packages`       | Package names off kebab case                   | `[workspace.lints.cargo]`                                                                          |
|  [12]   | `non_kebab_case_features`       | Feature names off kebab case                   | `[workspace.lints.cargo]`                                                                          |
|  [13]   | `non_kebab_case_bins`           | Binary names off kebab case                    | `[workspace.lints.cargo]` `pedantic` group                                                         |
|  [14]   | `ORPHAN_MODULE`                 | Source files no module or target declares      | [orphan_module.md](../../products/developer/dylint/taraz/rules/orphan_module.md)                   |
|  [15]   | `SINGLE_READER`                 | Crate-private items outside their one reader   | [single_reader.md](../../products/developer/dylint/taraz/rules/single_reader.md)                   |
|  [16]   | `FORWARDING_FUNCTION`           | Functions forwarding parameters unchanged      | [forwarding_function.md](../../products/developer/dylint/taraz/rules/forwarding_function.md)       |
|  [17]   | `REEXPORTED_DEPENDENCY`         | Dependency re-exports no signature names       | [reexported_dependency.md](../../products/developer/dylint/taraz/rules/reexported_dependency.md)   |
|  [18]   | `NEEDLESS_IMPORT_RENAME`        | `use .. as` renames no name clash forces       | [needless_import_rename.md](../../products/developer/dylint/taraz/rules/needless_import_rename.md) |
|  [19]   | `tests-layout`                  | Benchmark manifests declaring a library        | `nx.json` `conformance.rules`                                                                      |
