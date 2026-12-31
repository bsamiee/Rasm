# [MANUAL_DEREF_PATTERN]

Reports `as_str`, `as_slice`, `as_deref`, or `&*` scrutinees that deref a value for its patterns.

## [01]-[REASON]

Deref patterns let literal or slice patterns match through `String`, `Vec`, `Option`, or smart pointers. Named constants keep their declared type during pattern matching. Commands declared as associated `&str` constants still need an `&str` scrutinee.

## [02]-[REWRITE]

```rust
fn sum(owned: Vec<u8>) -> u8 { if let [first, second] = owned.as_slice() { first + second } else { 0 } }
```

```rust
fn sum(owned: Vec<u8>) -> u8 { if let [first, second] = owned { first + second } else { 0 } }
```

- Crates stating `rust-version` get reports once the replacing API is stable, and other crates get the `#![feature(..)]` the rewrite needs
- Diagnostics hold the rewrite as a suggestion to review, as it can change meaning in some reported cases
