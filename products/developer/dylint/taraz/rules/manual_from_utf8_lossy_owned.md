# [MANUAL_FROM_UTF8_LOSSY_OWNED]

Reports `String::from_utf8_lossy(&bytes)` converted to an owned `String` when nothing reads the buffer afterwards.

## [01]-[REASON]

`from_utf8_lossy` borrows the bytes and `into_owned` copies them, where `from_utf8_lossy_owned` reuses a buffer nothing reads afterwards.

## [02]-[REWRITE]

```rust
fn decoded(bytes: Vec<u8>) -> String { String::from_utf8_lossy(&bytes).into_owned() }
```

```rust
fn decoded(bytes: Vec<u8>) -> String { String::from_utf8_lossy_owned(bytes) }
```

- `cargo dylint --fix` applies the rewrite outside macro output
