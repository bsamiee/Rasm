# [TOKIO_PIN]

Reports Tokio pinning macros with the standard `core::pin::pin!` replacement outside external macro output.

## [01]-[REASON]

`core::pin::pin!` pins a value in place, so Tokio's pinning macros restate the standard library.

## [02]-[REWRITE]

```rust
tokio::pin!(future);
```

```rust
let future = pin!(future);
```

- Reports skip pinning inside external macro output
- Diagnostics state the rewrite in their help, with no automatic fix
