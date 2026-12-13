# [RENAMED_FUNCTION_PARAMS_IN_MACRO]

Reports trait impl methods a local `macro_rules!` expands with parameters the trait names differently.

## [01]-[REASON]

Clippy's `renamed_function_params` skips macro output, so impl methods a local `macro_rules!` expands keep parameter names that differ from the trait's.

## [02]-[REWRITE]

```rust
trait Offset {
    fn shift(&self, offset: u32) -> u32;
}

macro_rules! offset {
    () => {
        fn shift(&self, delta: u32) -> u32 { self.0 + delta }
    };
}
```

```rust
macro_rules! offset {
    () => {
        fn shift(&self, offset: u32) -> u32 { self.0 + offset }
    };
}
```

- Diagnostics state the rewrite in their help, with no automatic fix
