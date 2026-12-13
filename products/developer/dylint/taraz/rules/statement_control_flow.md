# [STATEMENT_CONTROL_FLOW]

Reports loops, `if` statements without `else`, `return` before the tail, and reassignment of local variables.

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

- Use an iterator or stream operation for repeated work and `let` for each resulting value
- Gate effects with `bool::then` or `Option::filter` and choose results with `?` or a tail `match`
- Inline `FnOnce` callbacks with fixed unit or boolean output can transfer one value through a captured local
- Distance-ordered spatial visitors can update a captured bound on their continue branch when that bound determines when the search stops
- Diagnostics state the rewrite in their help, with no automatic fix
