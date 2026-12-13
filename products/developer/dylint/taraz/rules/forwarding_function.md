# [FORWARDING_FUNCTION]

Reports a function or inherent method that calls another operation with each unchanged argument and returns the same result.

## [01]-[REASON]

Functions passing their parameters unchanged to another function add a name and a call with no behavior.
An untracked function that calls a `#[track_caller]` operation fixes the location that operation sees, including when it reports a panic.

## [02]-[REWRITE]

```rust
fn scaled(value: u32, factor: u32) -> u32 { value.strict_mul(factor) }

fn forwarded(value: u32, factor: u32) -> u32 { scaled(value, factor) }
```

```rust
fn scaled(value: u32, factor: u32) -> u32 { value.strict_mul(factor) }
```

- Call the target directly, preserving the order in which arguments are evaluated
- Keep the function where it supplies a fixed generic choice, input conversion, or safe interface over an unsafe call
- A function-pointer coercion can make a tracked operation see its definition site through a compiler-generated shim
