# [NEEDLESS_STRUCT]

Reports crate-private one-field records that every use builds or destructures whole. A derived `Debug` is the only implementation these records can carry.

## [01]-[REASON]

One-field structs with no impl beyond `Debug`, built and destructured whole at every use, add a name the field type already states.

## [02]-[REWRITE]

```rust
#[derive(Debug)]
struct Window { range: Range<u32> }
```

```rust
Range<u32>
```

- Uses of the struct take its field type
- Explicit type uses and call arguments may rely on nominal identity, including through type inference or a trait object
- Diagnostics state the rewrite in their help, with no automatic fix
