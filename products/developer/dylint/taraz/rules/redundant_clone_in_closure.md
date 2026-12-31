# [REDUNDANT_CLONE_IN_CLOSURE]

Reports clones of a captured variable inside an `FnOnce` closure or async block with no later read.

## [01]-[REASON]

`FnOnce` closures and async blocks can own a captured value. Cloning a capture nothing reads afterwards copies it for no reader.

## [02]-[REWRITE]

```rust
fn mapped(path: String, text: &str) -> Result<u16, ReadError> { text.parse().map_err(|source| ReadError { path: path.clone(), source }) }
```

```rust
fn mapped(path: String, text: &str) -> Result<u16, ReadError> { text.parse().map_err(|source| ReadError { path, source }) }
```

- `cargo dylint --fix` applies the rewrite outside macro output
