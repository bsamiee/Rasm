# [CHAINED_VEC_ALLOCATION]

Reports direct collection of a chain with an owned `Vec` followed by an array, an `Option`, a single item iterator, or another `Vec` of the same elements.

## [01]-[REASON]

`Vec` can reuse the allocation from its own consuming iterator. `Chain` loses that specialization and builds another buffer. Extending the original vector retains its elements and any spare capacity.

## [02]-[REWRITE]

```rust
fn joined(first: Vec<u32>, last: Option<u32>) -> Vec<u32> { iter::chain(first, last).collect() }
```

```rust
fn joined(mut first: Vec<u32>, last: Option<u32>) -> Vec<u32> {
    first.extend(last);
    first
}
```

- When operands do work, keep their original evaluation order
- Preserve a deliberate capacity change with an explicit capacity operation
- Diagnostics state the rewrite in their help, with no automatic fix
