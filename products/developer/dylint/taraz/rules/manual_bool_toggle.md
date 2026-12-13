# [MANUAL_BOOL_TOGGLE]

Reports `x = !x` and `x ^= true` assignments negating the `bool` they write.

## [01]-[REASON]

Negating a `bool` by assignment restates `bool::toggle`.

## [02]-[REWRITE]

```rust
fn flipped(flag: &mut bool) { *flag = !*flag; }
```

```rust
fn flipped(flag: &mut bool) { <bool>::toggle(flag); }
```

- `cargo dylint --fix` applies the rewrite outside macro output
