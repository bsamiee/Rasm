# [PANIC_IN_MACRO]

Reports `panic!`, `todo!`, `unimplemented!`, and `unreachable!` inside a local `macro_rules!` expansion.

## [01]-[REASON]

Clippy's restriction lints skip macro output, so local `macro_rules!` expansions escape them. `panic!`, `todo!`, `unimplemented!`, and `unreachable!` abort on input a caller could handle or on code left unwritten.

## [02]-[REWRITE]

```rust
macro_rules! checked {
    ($condition:expr) => {
        if !$condition {
            panic!("refused");
        }
    };
}
```

```rust
macro_rules! checked {
    ($condition:expr) => {
        $condition.then_some(()).ok_or(Refused)?
    };
}
```

- `todo!` and `unimplemented!` give way to the implementation, and other panics to a typed error or a type stating the invariant
- Diagnostics state the rewrite in their help, with no automatic fix
