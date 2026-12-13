# [NEEDLESS_STRUCT]

Reports crate-private one-field structs with no impl beyond `Debug` that every use builds or destructures whole.

## [01]-[REASON]

One-field structs with no impl beyond `Debug`, built and destructured whole at every use, add a name the field type already states.

## [02]-[REWRITE]

```rust
#[derive(Debug)]
struct Window(Range<u32>);
```

```rust
Range<u32>
```

- Uses of the struct take its field type
- Diagnostics state the rewrite in their help, with no automatic fix
