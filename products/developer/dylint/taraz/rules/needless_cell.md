# [NEEDLESS_CELL]

Reports uncaptured local cells over copyable values used only for native value access and replacement.

## [01]-[REASON]

Uncaptured cells over copyable values only stand in for a value an iterator fold threads through.

## [02]-[REWRITE]

```rust
fn summed(items: &[u32]) -> u32 {
    let total = Cell::new(0);
    for item in items {
        total.update(|current| current + item);
    }
    total.get()
}
```

```rust
fn summed(items: &[u32]) -> u32 { items.iter().fold(0, |total, item| total + item) }
```

- `fold`, `scan`, and `try_fold` thread the value in place of the cell
- Diagnostics state the rewrite in their help, with no automatic fix
