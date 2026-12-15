# [LET_DISCARD]

Reports `let _` statements discarding a value that is not `()`, a future, a `Result`, or a value with a destructor, which `_ =` discards with no binding.

## [01]-[REASON]

`let _` reads as a binding and invites a type annotation, where `_ =` states the discard as one assignment.

## [02]-[REWRITE]

```rust
fn trimmed(values: &mut Vec<u32>) -> usize {
    let _ = values.pop();
    values.len()
}
```

```rust
fn trimmed(values: &mut Vec<u32>) -> usize {
    _ = values.pop();
    values.len()
}
```

- `rustc` `let_underscore_drop` and `let_underscore_lock` own values with a destructor, Clippy `let_unit_value` owns `()`, Clippy `let_underscore_future` owns futures, and `DISCARDED_ERROR` owns `Result`s
- `cargo dylint --fix` applies the rewrite to untyped statements, and a statement with a type annotation takes it as a suggestion, as inference can read the annotation
