# [ASSERTIONS_OUTSIDE_TESTS]

Reports assertion macros outside test and benchmark targets, `const` contexts, `const fn` constructors over `'static` data, and libraries other packages read as a development dependency alone.

## [01]-[REASON]

Assertions panic at run time on failures input can cause, where a typed error lets callers handle them and types or `const` blocks state invariants at compile time.

## [02]-[REWRITE]

```rust
fn bounded(values: &[usize]) -> &[usize] {
    assert!(values.len() <= LIMIT, "too many values");
    values
}
```

```rust
fn bounded(values: &[usize]) -> Result<&[usize], TooMany> { (values.len() <= LIMIT).then_some(values).ok_or(TooMany { count: values.len() }) }
```

- Test and benchmark targets, `const` contexts, `const fn` constructors over `'static` data, and libraries other packages read only as a development dependency keep their assertions
- Diagnostics state the rewrite in their help, with no automatic fix
