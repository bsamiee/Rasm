# [FORWARDING_FUNCTION]

Reports functions and inherent methods whose body calls another function with each parameter once, in any order, and returns its result unchanged.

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

- Call sites of the forwarding function call its target
- Diagnostics state the rewrite in their help, with no automatic fix
