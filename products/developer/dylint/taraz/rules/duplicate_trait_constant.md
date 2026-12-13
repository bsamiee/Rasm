# [DUPLICATE_TRAIT_CONSTANT]

Reports trait constants that every impl sets to the same value.

## [01]-[REASON]

Values every impl restates belong to the trait as its default, which a new impl receives without writing it.

Exported traits keep their default or require downstream impls to supply the constant.

## [02]-[REWRITE]

```rust
trait Arity {
    const ARITY: usize;
}

impl Arity for Pair {
    const ARITY: usize = 2;
}

impl Arity for Span {
    const ARITY: usize = 2;
}
```

```rust
trait Arity {
    const ARITY: usize = 2;
}

impl Arity for Pair {}

impl Arity for Span {}
```

- Diagnostics state the rewrite in their help, with no automatic fix
