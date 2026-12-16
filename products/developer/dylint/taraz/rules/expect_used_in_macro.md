# [EXPECT_USED_IN_MACRO]

Reports runtime `expect` and `expect_err` on `Option` and `Result` inside local declarative macros.

## [01]-[REASON]

Clippy's restriction lints skip macro output, so local `macro_rules!` expansions escape them. `expect` panics on the `None` or `Err` a caller could handle.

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
- Put compile-time construction inside `const { .. }` so rustc evaluates the expectation
- A block can open with `const { assert!(T::holds(value)) };` before `T::try_new(value).expect(..)` when the constructor checks the same predicate
- Diagnostics state the rewrite in their help, with no automatic fix
