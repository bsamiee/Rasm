# [EXPECT_USED_IN_MACRO]

Reports runtime `expect` and `expect_err` on `Option` and `Result` inside local declarative macros.

## [01]-[REASON]

Clippy's restriction lints skip macro output. Local `macro_rules!` expansions escape them. `expect` panics on `None` or `Err` values a caller could handle.

## [02]-[REWRITE]

```rust
macro_rules! port {
    ($text:expr) => {
        $text.parse::<u16>().expect("a port")
    };
}
```

```rust
macro_rules! port {
    ($text:expr) => {
        $text.parse::<u16>()?
    };
}
```

- `None` converts into an error through `ok_or_else` before `?`
- Place compile-time construction inside `const { .. }` for rustc to evaluate the expectation
- Blocks can open with `const { assert!(T::holds(value)) };` before `T::try_new(value).expect(..)` when the constructor checks the same predicate
- Diagnostics state the rewrite in their help, with no automatic fix
