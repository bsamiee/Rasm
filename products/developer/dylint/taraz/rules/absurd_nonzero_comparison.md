# [ABSURD_NONZERO_COMPARISON]

Reports comparisons of a `NonZero` value with `0` or `1` that the type decides.

## [01]-[REASON]

`NonZero` holds no zero, so its comparison with `0` or `1` has one result the type decides.

## [02]-[REWRITE]

```rust
fn empty(count: NonZero<u32>) -> bool { count.get() == 0 }
```

```rust
fn empty(_: NonZero<u32>) -> bool { false }
```

- Comparisons with operands that run code keep that evaluation beside the constant
- `cargo dylint --fix` applies the rewrite outside macro output
