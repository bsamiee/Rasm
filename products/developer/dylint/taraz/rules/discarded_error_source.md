# [DISCARDED_ERROR_SOURCE]

Reports `map_err` and `or_else` closures that replace a failure without reading it.

## [01]-[REASON]

Closures replacing an error without reading it discard the cause and end the error's source chain early.

## [02]-[REWRITE]

```rust
fn port(text: &str) -> Result<u16, Failure> { text.parse().map_err(|_| Failure::Missing) }
```

```rust
fn port(text: &str) -> Result<u16, Failure> { text.parse().map_err(|source| Failure::Unparsed { source }) }
```

- Text errors move into a field the replacing error's message prints
- Diagnostics state the rewrite in their help, with no automatic fix
