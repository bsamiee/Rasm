# [UNWRAP_USED_IN_MACRO]

Reports `unwrap` and `unwrap_err` on `Option` and `Result` inside a local `macro_rules!` expansion, short of a call over constants a `const` block of the expansion asserts.

## [01]-[REASON]

Clippy's restriction lints skip macro output, so local `macro_rules!` expansions escape them. `unwrap` panics on the `None` or `Err` a caller could handle.

## [02]-[REWRITE]

```rust
macro_rules! port {
    ($text:expr) => {
        $text.parse::<u16>().unwrap()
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
- Calls over constants a `const` block of the expansion asserts stay unreported
- Diagnostics state the rewrite in their help, with no automatic fix
