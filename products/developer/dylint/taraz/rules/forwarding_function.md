# [FORWARDING_FUNCTION]

Reports a function or inherent method that calls another operation with each unchanged argument and returns the same result.

## [01]-[REASON]

Functions passing their parameters unchanged to another function add a name and a call with no behavior.

## [02]-[REWRITE]

```rust
fn scaled(value: u32, factor: u32) -> u32 { value.strict_mul(factor) }

fn forwarded(value: u32, factor: u32) -> u32 { scaled(value, factor) }
```

```rust
fn scaled(value: u32, factor: u32) -> u32 { value.strict_mul(factor) }
```

- Call the target directly, preserving the order in which arguments are evaluated
- Fixed generic choices, input conversions, caller locations, and safe interfaces over unsafe calls add behavior
