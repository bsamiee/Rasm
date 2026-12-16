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

- Match `Result` and handle actionable errors. Propagate other errors with `?`
- Name the error type for a deliberate fallback, as in `Ok(_) | Err(ParseIntError { .. }) => u32::default()`. An empty arm still drops the error
- Diagnostics state the rewrite in their help, with no automatic fix
