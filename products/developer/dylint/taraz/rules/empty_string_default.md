# [EMPTY_STRING_DEFAULT]

Reports `Option` and `Result` fallbacks producing an empty string, path, or OS string outside an argument or field of an external non-standard crate.

## [01]-[REASON]

Empty strings, paths, and OS strings standing in for absence leave readers unable to tell absent from empty.

## [02]-[REWRITE]

```rust
fn labeled(name: Option<String>) -> Labeled { Labeled { name: name.unwrap_or_default(), rank: 1 } }
```

```rust
fn labeled(name: Option<String>) -> Labeled { Labeled { name, rank: 1 } }
```

- Keep the `Option` or `Result` through to the reader. Arguments and fields whose external type requires text stay unreported
- Diagnostics state the rewrite in their help, with no automatic fix
