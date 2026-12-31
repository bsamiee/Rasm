# [SOURCE_IN_ERROR_MESSAGE]

Reports `#[error("..")]` messages that print the variant's `#[source]`, `#[from]`, or `source` field.

## [01]-[REASON]

`Report` and loggers print each source after its message. Messages printing their source show the cause twice.

## [02]-[REWRITE]

```rust
#[derive(Debug, thiserror::Error)]
enum Failure {
    #[error("cannot read {path}: {source}")]
    Read { path: String, source: io::Error },
}
```

```rust
#[derive(Debug, thiserror::Error)]
enum Failure {
    #[error("cannot read {path}")]
    Read { path: String, source: io::Error },
}
```

- Messages printing their source alone state the failure in its place
- Diagnostics state the rewrite in their help, with no automatic fix
