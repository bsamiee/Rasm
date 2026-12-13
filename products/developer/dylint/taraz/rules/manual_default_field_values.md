# [MANUAL_DEFAULT_FIELD_VALUES]

Reports hand-written `Default` impls building each field of a local struct from a constant, directly or through a constructor.

## [01]-[REASON]

`Default` impls building each field from a constant restate default field values and a derived `Default`.

## [02]-[REWRITE]

```rust
struct Retry {
    attempts: u32,
    label: String,
}

impl Default for Retry {
    fn default() -> Self { Self { attempts: 3, label: String::new() } }
}
```

```rust
#[derive(Default)]
struct Retry {
    attempts: u32 = 3,
    label: String,
}
```

- `const` impls take `#[derive_const(Default)]`
- Crates stating `rust-version` get reports once the replacing API is stable, and other crates get the `#![feature(..)]` the rewrite needs
- Diagnostics state the rewrite in their help, with no automatic fix
