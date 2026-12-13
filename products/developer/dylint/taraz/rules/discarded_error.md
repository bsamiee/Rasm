# [DISCARDED_ERROR]

Reports `Result` errors replaced by a non-saturating fallback, success, or `None`, skipped by a pattern or loop, tested into a `bool` outside a `bool` body, or dropped by a statement or `Err(_)`.

## [01]-[REASON]

Errors replaced by a fallback, a success, or `None`, skipped, tested into a `bool`, or dropped leave a failure unhandled and unreported.

## [02]-[REWRITE]

```rust
fn port(text: &str) -> u16 { text.parse().unwrap_or(0) }
```

```rust
fn port(text: &str) -> Result<u16, ParseIntError> { text.parse() }
```

- Callers match the `Result`, handle each error they act on, and return the rest with `?`, and a discard on purpose names the error type, `Err(<Type> { .. })`
- Diagnostics state the rewrite in their help, with no automatic fix
