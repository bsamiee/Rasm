# [MANUAL_ERROR_IMPL]

Reports hand-written `core::error::Error` impls with default members or a field as their source.

## [01]-[REASON]

Hand-written `core::error::Error` impls with default members or a field as their source restate what `derive_more::Error` generates.

## [02]-[REWRITE]

```rust
#[derive(Debug, derive_more::Display)]
#[display("manual failure")]
struct Manual;

impl Error for Manual {}
```

```rust
#[derive(Debug, derive_more::Display, derive_more::Error)]
#[display("manual failure")]
struct Manual;
```

- Impls returning a field from `source` mark that field `#[error(source, not(backtrace))]`, and other fields take `#[error(ignore)]`
- Diagnostics state the rewrite in their help, with no automatic fix
