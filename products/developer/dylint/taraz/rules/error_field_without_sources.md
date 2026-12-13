# [ERROR_FIELD_WITHOUT_SOURCES]

Reports tracing fields recording an error outside `std::error::Report`.

## [01]-[REASON]

Errors recorded through `Display` or `Debug` print their own message alone, and `Report` prints each source after it.

## [02]-[REWRITE]

```rust
tracing::warn!(error = %error, "port unread");
```

```rust
tracing::warn!(error = %Report::new(&error), "port unread");
```

- Crates stating `rust-version` get reports once the replacing API is stable, and other crates get the `#![feature(..)]` the rewrite needs
- Diagnostics state the rewrite in their help, with no automatic fix
