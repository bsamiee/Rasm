# [STATEMENT_CONTROL_FLOW]

Reports loops, `if` statements without `else`, `return` or `Err(..)?` before the tail, and reassignment of local variables.

## [01]-[REASON]

Loops, `if` without `else`, early `return` or `Err(..)?`, and reassignment run statements for their effect, where expressions produce each value once and keep flow visible.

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

- Use an iterator or stream operation for repeated work and `let` for each resulting value
- Gate effects with `bool::then` or `Option::filter` and choose results with `?` or a tail `match`
- Refusals yield `Err` from their arm, and one `?` applies to the `match` (`match x { P(v) => Ok(v), _ => Err(e) }?`)
- Inline `FnOnce` callbacks with fixed unit or boolean output can transfer one value through a captured local
- Visitor closures passed by `&mut` can update a captured bound on a branch yielding one variant of their verdict enum when a branch yielding another variant tests that bound
- Diagnostics state the rewrite in their help, with no automatic fix
