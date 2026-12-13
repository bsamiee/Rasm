# [PRINT_IN_MACRO]

Reports `print!`, `println!`, `eprint!`, and `eprintln!` inside a local `macro_rules!` expansion.

## [01]-[REASON]

Clippy's restriction lints skip macro output, so local `macro_rules!` expansions escape them. Standard output and error writes bypass the program's tracing subscriber.

## [02]-[REWRITE]

```rust
macro_rules! said {
    ($value:expr) => {
        println!("{}", $value)
    };
}
```

```rust
macro_rules! said {
    ($value:expr) => {
        tracing::info!(value = %$value, "said")
    };
}
```

- Diagnostics state the rewrite in their help, with no automatic fix
