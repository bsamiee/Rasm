# [MANUAL_VEC_FROM_FN]

Reports `(0..n).map(f).collect::<Vec<_>>()` building a `Vec` from each index.

## [01]-[REASON]

`Vec::from_fn` builds a `Vec` from each index, which a mapped range restates.

## [02]-[REWRITE]

```rust
fn squares(count: usize) -> Vec<usize> { (0..count).map(|index| index * index).collect() }
```

```rust
fn squares(count: usize) -> Vec<usize> { Vec::from_fn(count, |index| index * index) }
```

- `cargo dylint --fix` applies the rewrite in crates linking `std`, and `no_std` crates get it as help
