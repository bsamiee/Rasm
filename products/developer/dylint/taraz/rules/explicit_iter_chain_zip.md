# [EXPLICIT_ITER_CHAIN_ZIP]

Reports `chain` and `zip` calls on a value converted through `into_iter`, `iter`, or `iter_mut` that `iter::chain` and `iter::zip` convert themselves.

## [01]-[REASON]

`iter::chain` and `iter::zip` take `IntoIterator` operands and convert both sides alike.

## [02]-[REWRITE]

```rust
fn joined(left: Vec<u32>, right: Vec<u32>) -> Vec<u32> { left.into_iter().chain(right).collect() }
```

```rust
fn joined(left: Vec<u32>, right: Vec<u32>) -> Vec<u32> { iter::chain(left, right).collect() }
```

- Diagnostics hold the rewrite as a suggestion to review, as it can change meaning in some reported cases
