# [NEEDLESS_REFERENCE_FIELD]

Reports shared reference fields read only to copy one field of their referent.

## [01]-[REASON]

Reference fields read only to copy one field of their referent hold a borrow and a lifetime the copied value needs neither of.

## [02]-[REWRITE]

```rust
struct Walker<'settings> {
    settings: &'settings Settings,
}
```

```rust
struct Walker {
    depth: u32,
}
```

- Copy the field when its size and alignment fit the reference's storage and the struct uses Rust's default representation
- Remove a lifetime parameter once its last reference goes
- Diagnostics state the rewrite in their help, with no automatic fix
