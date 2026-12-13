# [SINGLE_IMPL_TRAIT]

Reports crate-private safe traits with one implementor.

## [01]-[REASON]

Crate-private traits with one implementor add indirection for a choice no caller makes.

## [02]-[REWRITE]

```rust
trait Store {
    fn get(&self, key: u32) -> Option<u32>;
}

impl Store for Memory {
    fn get(&self, key: u32) -> Option<u32> { self.values.get(&key).copied() }
}
```

```rust
impl Memory {
    fn get(&self, key: u32) -> Option<u32> { self.values.get(&key).copied() }
}
```

- Blanket impls over a bound become that bound at each site with generic functions over it
- Diagnostics state the rewrite in their help, with no automatic fix
