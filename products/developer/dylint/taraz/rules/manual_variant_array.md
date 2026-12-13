# [MANUAL_VARIANT_ARRAY]

Reports borrowed slices listing every variant of a fieldless local `Copy` enum in declaration order.

## [01]-[REASON]

Slices listing every variant in declaration order restate `strum::VariantArray`, and miss a variant added later.

## [02]-[REWRITE]

```rust
[Mode::Fast, Mode::Slow].contains(&mode)
```

```rust
<Mode as strum::VariantArray>::VARIANTS.contains(&mode)
```

- Crates already depending on `strum` can derive `VariantArray` on enums lacking its implementation
- Enums with a hand-written `VariantArray` implementation may use a custom order or subset
- Diagnostics state the rewrite in their help, with no automatic fix
