# [NESTED_LOGIC]

Reports function bodies nesting closures, blocks, branch and arm bodies, and loops past three levels.

## [01]-[REASON]

Bodies nesting closures, blocks, branches, arms, and loops past three levels hide their flow, where one flat chain reads in one pass.

## [02]-[REWRITE]

```rust
fn total(orders: &[Order]) -> u32 {
    let mut sum = 0;
    for order in orders {
        if order.open {
            for line in &order.lines {
                if line.taxed {
                    sum += line.amount;
                }
            }
        }
    }
    sum
}
```

```rust
fn total(orders: &[Order]) -> u32 { orders.iter().filter(|order| order.open).flat_map(|order| &order.lines).filter(|line| line.taxed).map(|line| line.amount).sum() }
```

- Diagnostics point at the deepest level, with no automatic fix
