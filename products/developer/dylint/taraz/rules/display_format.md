# [DISPLAY_FORMAT]

Reports `format!` wrapping one non-text `Display` value without formatting options.

## [01]-[REASON]

`format!` with one plain `{}` runs formatting to do what `ToString::to_string` states.

## [02]-[REWRITE]

```rust
fn kind(error: &io::Error) -> String { format!("{}", error.kind()) }
```

```rust
fn kind(error: &io::Error) -> String { error.kind().to_string() }
```

- `cargo dylint --fix` applies the rewrite in crates linking `std`, and `no_std` crates get it as help
