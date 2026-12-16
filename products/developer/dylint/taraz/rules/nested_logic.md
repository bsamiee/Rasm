# [NESTED_LOGIC]

Reports function bodies nesting closures, branch and arm bodies, and loops past 3 levels.

## [01]-[REASON]

Deep bodies hide their flow, where one flat chain reads in one pass.

Levels are constructs an author writes: each closure or `async` block, `if` branch, `match` arm, `let`-`else` branch, and loop body. Forms adding no branch, loop, or closure count none:
- Scopes a desugaring writes (`_ = value`, `?`, `.await`), and `for` and `while` count once
- Async closures count once, as one closure
- Closures and `async` blocks a macro writes around authored code (`#[tokio::main]`, `#[stacksafe]`)
- Bare and `unsafe` blocks, and `else if` chains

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
