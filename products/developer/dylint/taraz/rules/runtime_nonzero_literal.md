# [RUNTIME_NONZERO_LITERAL]

Reports `NonZero::new` over a nonzero constant outside a `const` context, refusing at run time a value the compiler checks.

## [01]-[REASON]

A constant argument decides the result at compile time, so the `Option` holds a `None` no input reaches and each caller handles it anyway.

## [02]-[REWRITE]

```rust
fn batch() -> Option<NonZero<usize>> { NonZero::new(64) }
```

```rust
fn batch() -> NonZero<usize> { const { NonZero::new(64).unwrap() } }
```

- A constant of 1 over an unsigned integer reads `NonZero::<T>::MIN`, as a signed `MIN` holds the type's least value
- Diagnostics state the rewrite in their help, with no automatic fix
