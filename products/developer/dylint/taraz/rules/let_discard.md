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

- `cargo dylint --fix` rewrites unannotated statements, and annotated statements get a suggestion, as inference can read the annotation

## [03]-[OWNERS]

Excluded values belong to other lints:

| [INDEX] | [VALUE]    | [OWNER]                                              |
| :-----: | :--------- | :--------------------------------------------------- |
|  [01]   | Destructor | `rustc` `let_underscore_drop`, `let_underscore_lock` |
|  [02]   | `()`       | Clippy `let_unit_value`                              |
|  [03]   | Future     | Clippy `let_underscore_future`                       |
|  [04]   | `Result`   | `DISCARDED_ERROR`                                    |
