# [STATEMENT_CONTROL_FLOW]

Reports loops, `if` statements without `else`, a two-arm `match` with one empty arm, `map` run for its effect, `return` before the tail, `Err(..)?`, and reassignment of local variables.

## [01]-[REASON]

Loops, `if` without `else`, early `return`, `Err(..)?`, and reassignment run statements for their effect, where expressions produce each value once and keep flow visible. A two-arm `match` with one empty arm and an `Option` or `Result` `map` over a unit closure are `if let` without `else` in other spellings.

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
- A `for` loop that yields items from its enclosing `gen` body is itself part of the iterator. A nested closure or generator yields only for its own body
- Gate effects with `bool::then` or `Option::filter` and choose results with `?` or a tail `match`
- Run an effect over an `Option` or `Result` with `.into_iter().for_each(..)`, a `match` yielding `Some` from the acting arm and `None` from the empty one
- Refusals yield `Err` from their arm, and one `?` applies to the `match` (`match x { P(v) => Ok(v), _ => Err(e) }?`)
- Inline `FnOnce` callbacks with unit or boolean output can pass out one value through a captured local one statement writes before any read
- Visitor closures passed by `&mut` can update a captured bound in one verdict arm when another verdict arm tests that bound
- Diagnostics state the rewrite in their help, with no automatic fix
