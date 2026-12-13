# [USE_DEBUG_IN_MACRO]

Reports `{:?}` in `print!`, `println!`, `eprint!`, `eprintln!`, `write!`, and `writeln!` inside a local `macro_rules!` expansion.

## [01]-[REASON]

Clippy's restriction lints skip macro output, so local `macro_rules!` expansions escape them. `{:?}` prints a value's structure where a reader expects its `Display` text.

## [02]-[REWRITE]

```rust
macro_rules! shown {
    ($out:expr, $value:expr) => {
        write!($out, "{:?}", $value)
    };
}
```

```rust
macro_rules! shown {
    ($out:expr, $value:expr) => {
        write!($out, "{}", $value)
    };
}
```

- Diagnostics state the rewrite in their help, with no automatic fix
