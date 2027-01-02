# [RUST]

Follow the workspace member and target that compile the Rust operation. A package can expose different code through its library, binaries, features, and platform configuration.

## [01]-[SKILLS]

| [INDEX] | [TARGET] | [SKILLS]                    | [CONDITION]                                      |
| :-----: | :------- | :-------------------------- | :----------------------------------------------- |
|  [01]   | Any Rust | `rust:rust-coding`               | Every target, whatever it imports                |
|  [02]   | Tests    | `rust:rust-testing`, `code:test` | Test package, `#[cfg(test)]` module, pass on one |

Use the `rust:rust-coding` reference for the domain of the operation. Follow workspace dependencies to their declarations when they own the behavior.

## [02]-[SOURCES]

Resolve the crate through the member's dependency graph, including the selected release, features, and target. A catalog entry can be absent from `Cargo.lock`, and the lock can include several releases.

- Standard library: follow re-exports across `std`, `alloc`, and `core`. For compiler internals, match the source to the selected nightly's commit
- Traits: read the extension trait and applicable implementations. A facade such as `futures` can expose traits defined in a companion crate
- Derives: find proc macros and helper attributes in the implementing crate. In rustdoc JSON, inspect `index` for proc macros missing from `paths`
- Documentation: compare the target's enabled features with those used for published documentation before relying on a member
- Values: compare a numeric type's complete domain with its proposed replacement, including signed zeros, infinities, subnormals, and NaN

## [03]-[MAPPING]

Follow each item through its module path, effective visibility, re-exports, and trait bounds. Rustdoc JSON can reveal inherent methods and implementations outside the declaration. Include hidden items for types generated inside `#[doc(hidden)]` modules.

- Readers: look beyond `use` items to fully qualified paths, macro bodies, derived implementations, and trait requirements
- Generated names: treat a generated error and its value type as parts of the same declaration. Preserve traits clients rely on
- Dependencies: trace `env!("CARGO_BIN_FILE_<NAME>")` and fixtures outside the module tree before removing an apparently unused entry
- Traversals: separate iteration from the policy choosing, skipping, or stopping. A block can bound a borrow or release a guard

## [04]-[MECHANISMS]

Choose the owner from the inputs. Methods borrow or consume a receiver. Free functions can combine independent inputs. Separate `impl` blocks can express different bounds or operations available only in a particular state. Restrict writes to fields whose values depend on one another.

[NAMES]:
- Namespaces: one `use` imports a module and its same-named function, and tuple or unit struct names are both type and constructor (`Meters(1.0)`)
- Associated items: `Fit::new`, `Fit::try_from`, `Fit::LIMIT`, and methods reach readers through one import, in place of `fit` and `FIT_LIMIT`
- Orphan rule: inherent `impl` blocks attach to a local type alone, and behavior over foreign types takes a function or trait implementation
- Visibility: private, `pub(super)`, `pub(crate)`, and `pub` reached from crate root, and rustc reports items wider than their reach
- Visibility follows the module tree. Expose related operations with `pub mod` and use `pub use` for a common type or a private implementation

[DERIVATION]:
- Conversions: `From`, `TryFrom`, `FromStr`, `Display`, and `AsRef` state each conversion once, readers calling `.into()`, `?`, `parse`, and `{}`
- Derives: `thiserror`, `derive_more`, `strum`, `serde`, `nutype`, and `enum-map` write impls a hand-written `impl` restates
- Spellings: `serde` and `derive_more` `rename_all` and `strum` `serialize_all` derive each wire or display name from its field or variant
- Kinds: `strum::EnumDiscriminants` derives a variant's fieldless kind, `VariantArray` lists variants, and `EnumMap` holds one value per kind
- Defaults: field defaults under `default_field_values` (`retries: u8 = 3`) replace hand-written `Default` impls and setters of constant values
- Literals: structs with public fields and no cross-field rule take literals and update syntax (`..base`) in place of `new` restating fields
- Stages: defaulted type parameter (`Job<R = Option<Retry>>`) holds each stage of one record, in place of structs restating its fields
- Kinds as parameters: `ConstParamTy` enum as const parameter (`Id<{ Kind::Order }>`) replaces marker types per kind

[VALUES]:
- Newtypes: `typed_floats` classes, `NonZero`, jiff spans and timestamps, and `Decimal` state numeric rules, and `nutype` a rule none states
- Enums: variants hold their state's data, and one `match` over every variant replaces flags tested beside an `Option`
- Iterators: `Iterator` and `itertools` adapters, `try_collect`, `partition_result`, set operators, and `gen` blocks hold each walk over a sequence
- Errors: return a source that explains the whole failure. For new failure cases, use one `thiserror` enum with `#[from]` or typed context
- Decisions: match values already available together. Keep fallible work in its arm. Use `?` when the first failure ends the operation
- Platforms: `cfg_select!` chooses differing expressions inside one item, and `#[cfg]` gates items one platform holds alone
- Traits: extension traits take public blanket implementations (`impl<T: Iterator> IterExt for T`), and repeated bounds sit once on their `impl` block
- Macros: local `macro_rules!` states one table no derive reaches once (a field list generating a codec's read and write)

Language and package constraints:
- Nightly: under a `rust-toolchain.toml` nightly, forms needing a library or language feature add it to their crate root's `#![feature]` line
- Float classes: `typed_floats` `PositiveFinite` refuses -0.0, which `nutype` `greater_or_equal = 0.0` accepts as IEEE comparison does
- Accessors: `derive_more` `AsRef` implements `AsRef<T>` per field type, and `#[as_ref]` fields sharing one type fail with E0119
- Error sources: `thiserror` `#[from]` writes one `From` per source type, and source types more than one variant holds take `map_err` at each call

## [05]-[PATTERNS]

Rust code repeats patterns below, each a candidate the map confirms before any rebuild:

| [INDEX] | [PATTERN]            | [LOOK_FOR]                                                      | [REBUILD]                                   |
| :-----: | :------------------- | :-------------------------------------------------------------- | :------------------------------------------ |
|  [01]   | Free builders        | `fn fit(..) -> Result<Fit, _>` exported beside `Fit`            | `Fit::new` or `TryFrom`, one export         |
|  [02]   | Hand-written impls   | `impl Display`, `From`, `Default`, getter a derive writes       | Derive, field defaults, `#[as_ref]`         |
|  [03]   | Restated newtypes    | `nutype` over a float sign class or nonzero integer             | `typed_floats` class, `NonZero`             |
|  [04]   | Cross-crate newtypes | One rule declared under a name per sibling crate                | One type in its field's library             |
|  [05]   | Kind tables          | Fieldless kind enum, one `fn` per column matching it            | `EnumDiscriminants`, one `match`, `EnumMap` |
|  [06]   | Field lists          | Macro or array spelling one struct's fields at each reader      | `EnumMap` keyed by fieldless enum           |
|  [07]   | Manual loops         | `let mut` buffer filled in `for` loop, index zip, second pass   | Adapters, `partition_result`, `gen` block   |
|  [08]   | Error restatement    | `map_err` to variant holding its source alone, `String` error   | `#[from]` and `?`, `#[error(transparent)]`  |
|  [09]   | Unread derives       | Derive list copied across types, `Hash` no reader keys on       | Derives each reader reads                   |
|  [10]   | Spelled names        | `const X: &str` per wire field or variant, `match` arm per name | `rename_all`, `serialize_all`               |
|  [11]   | Forwarded modules    | Module mirroring every declaration of another module            | Domain module or selected re-export         |
|  [12]   | Nested matches       | `match` in `if let` in `match`, closures in `and_then` chains   | Tuple `match`, let chain, `try` block, `?`  |

Rows hold under conditions below:
- Row [01] -> functions returning a foreign type stay free, as the orphan rule refuses an inherent `impl` on it
- Row [02] -> impls computing what no derive states stay, and fields sharing one type keep named getters, as `AsRef` selects by type
- Row [03] -> rules no `typed_floats` class states (open interval, -0.0 accepted, bound of 1, cross-field relation) keep `nutype`
- Row [04] -> rules differing at a boundary value (-0.0, subnormal) stay apart, each named for its own rule
- Row [06] -> fields of distinct types (quantities of different dimensions) keep their names, one macro table generating every site
- Row [08] -> `#[from]` requires a source error. Map context and collections of failures explicitly
- Row [09] -> keep traits required by public contracts, including `Debug` under `missing_debug_implementations` and serialization traits used by codecs
- Row [10] -> spellings no case rule derives (`"3.0"`, `"central directory"`) stay one literal at their codec
- Row [11] -> evaluate imports in real callers. A type useful in a specialist module and at the root can be reachable through both

## [06]-[TOOLS]

Compiler diagnostics cover the selected target and features. Read the other `cfg` arms and their consumers when changing a shared declaration.
