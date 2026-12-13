# [SENTINEL_DEFAULT]

Reports `Option::unwrap_or_default`, `unwrap_or`, `map_or`, and `map_or_default` calls producing a native `Copy` number, flag, character, or slice default tested immediately.

## [01]-[REASON]

Defaults tested right after `unwrap_or` merge `None` with a `Some` holding that default.

## [02]-[REWRITE]

```rust
fn empty(count: Option<u32>) -> bool { count.unwrap_or_default() == 0 }
```

```rust
fn empty(count: Option<u32>) -> bool { count.is_none_or(|count| count == 0) }
```

- `is_none_or`, `is_some_and`, and `match` keep `None` distinct from the default
- Diagnostics state the rewrite in their help, with no automatic fix
