# [STRINGIFIED_ERROR]

Reports errors rendered to text that is stored, returned, or compared, and values rendered to text that is compared, text adapters aside.

## [01]-[REASON]

Error text loses its type and source chain, so readers can no longer match the failure or reach its cause.

## [02]-[REWRITE]

```rust
fn port(text: &str) -> Result<u16, Failure> { text.parse().map_err(|error: ParseIntError| Failure { message: error.to_string() }) }
```

```rust
fn port(text: &str) -> Result<u16, Failure> { text.parse().map_err(|source| Failure { source }) }
```

- Comparisons match an error's variant, `kind()`, or `downcast_ref`, and values passed on stay typed until a person reads their rendering
- Diagnostics state the rewrite in their help, with no automatic fix
