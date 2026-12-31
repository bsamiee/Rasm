# [NESTED_LOGIC]

Reports function bodies nesting closures, branch and arm bodies, and loops past 3 levels.

## [01]-[REASON]

Nested decisions can obscure which items an operation visits and when it stops. Combine predicates over the same inputs. Keep distinct algorithms and resource lifetimes explicit.

Levels are constructs an author writes: each closure or `async` block, `if` branch, `match` arm, `let`-`else` branch, and loop body. Forms adding no branch, loop, or closure count none:
- Compiler-generated scopes for `_ = value`, `?` and `.await`. Each `for` or `while` loop counts once
- Closures and `async` blocks a macro writes around authored code (`#[tokio::main]`, `#[stacksafe]`)
- Plain and `unsafe` blocks, and the extra level a nested `else if` would imply

Each async closure counts once.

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
