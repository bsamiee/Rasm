# [WRAPPING_ARITHMETIC]

Reports `wrapping_*` and `overflowing_*` integer methods and arithmetic operators on `Wrapping`.

## [01]-[REASON]

Wrapping turns an overflow into a wrong value no reader sees.

## [02]-[REWRITE]

```rust
const fn stepped(value: u32) -> u32 { value.wrapping_add(1) }
```

```rust
const fn stepped(value: u32) -> Option<u32> { value.checked_add(1) }
```

- Callers return `None` from a `checked_*` call as an error, or call `saturating_*` to clamp at the type's bounds, and `Wrapping` values hold their integer type
- Diagnostics state the rewrite in their help, with no automatic fix
