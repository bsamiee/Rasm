# [MANUAL_SET_OPERATOR]

Reports `intersection`, `union`, `difference`, and `symmetric_difference` chains collected into the set their operator returns.

## [01]-[REASON]

Set operators return the collected set directly.

## [02]-[REWRITE]

```rust
fn shared(held: &BTreeSet<u32>, stated: &BTreeSet<u32>) -> BTreeSet<u32> { held.intersection(stated).copied().collect() }
```

```rust
fn shared(held: &BTreeSet<u32>, stated: &BTreeSet<u32>) -> BTreeSet<u32> { held & stated }
```

- `union`, `difference`, and `symmetric_difference` become `|`, `-`, and `^`
- `cargo dylint --fix` applies the rewrite outside macro output
