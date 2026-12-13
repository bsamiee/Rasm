# [DUPLICATE_TYPE]

Reports local types and variants that repeat another type's fields or variants, and variants that repeat each other's fields.

## [01]-[REASON]

Types restating another type's fields or variants hold one shape twice, so every edit and conversion follows both copies.

## [02]-[REWRITE]

```rust
struct Address {
    host: String,
    port: u16,
}

enum Target {
    Remote { host: String, port: u16 },
    Local,
}
```

```rust
enum Target {
    Remote(Address),
    Local,
}
```

- Variants repeating each other's fields become one variant or struct holding what they differ by as a field
- Diagnostics state the rewrite in their help, with no automatic fix
