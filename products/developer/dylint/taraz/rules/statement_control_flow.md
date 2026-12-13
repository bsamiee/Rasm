# [STATEMENT_CONTROL_FLOW]

Reports loops, `if` statements without `else`, `return` before the tail, and assignment to locals.

## [01]-[REASON]

Loops, `if` without `else`, early `return`, and reassignment run statements for their effect, where expressions produce each value once and keep flow visible.

## [02]-[REWRITE]

```rust
fn first_even(values: &[u32]) -> Option<u32> {
    for value in values {
        if value % 2 == 0 {
            return Some(*value);
        }
    }
    None
}
```

```rust
fn first_even(values: &[u32]) -> Option<u32> { values.iter().copied().find(|value| value % 2 == 0) }
```

- Loops become iterator or stream chains, `if` without `else` becomes `bool::then` or `Option::filter`, an early `return` becomes `?` or a tail `match`, and a reassigned local binds each value once with `let`
- Diagnostics state the rewrite in their help, with no automatic fix
