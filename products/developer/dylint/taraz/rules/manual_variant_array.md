# [MANUAL_VARIANT_ARRAY]

Reports borrowed slices listing every variant of a fieldless local `Copy` enum in declaration order.

## [01]-[REASON]

Slices listing every variant in declaration order restate `strum::VariantArray`, and miss a variant added later.

## [02]-[REWRITE]

```rust
[Mode::Fast, Mode::Slow].contains(&mode)
```

```rust
Mode::VARIANTS.contains(&mode)
```

- Enums lacking the trait add `#[derive(strum::VariantArray)]`
- A hand-written `VariantArray` implementation can choose its own variants or order. Its enum's arrays stay unreported
- Diagnostics state the rewrite in their help, with no automatic fix
