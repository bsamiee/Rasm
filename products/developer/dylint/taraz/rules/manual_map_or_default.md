# [MANUAL_MAP_OR_DEFAULT]

Reports `Option::map_or_else` calls building an empty `Vec` or `String`, or calling `Default::default`, for `None`.

## [01]-[REASON]

`Option::map_or_default` returns the result type's `Default` for `None`, so naming its constructor restates the type. Clippy's `map_unwrap_or` covers `map(..).unwrap_or_default()` alone.

## [02]-[REWRITE]

```rust
fn flags(member: Option<u8>) -> Vec<u8> { member.map_or_else(Vec::new, |index| vec![3, index, 2]) }
```

```rust
fn flags(member: Option<u8>) -> Vec<u8> { member.map_or_default(|index| vec![3, index, 2]) }
```

- Reports skip a closure whose last call infers its output from the constructor (`collect`, `into`, `parse`)
- `cargo dylint --fix` applies the rewrite outside macro output
