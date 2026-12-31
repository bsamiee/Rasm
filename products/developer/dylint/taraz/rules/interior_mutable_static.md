# [INTERIOR_MUTABLE_STATIC]

Reports `static` items and `thread_local!` statics holding an interior mutable type.

## [01]-[REASON]

Global mutable state hides which operations read and write it, and couples each of them to every other.

## [02]-[REWRITE]

```rust
static HITS: AtomicU32 = AtomicU32::new(0);
```

```rust
fn main() {
    let hits = AtomicU32::new(0);
    serve(&hits);
}
```

- Build values in `main` and pass them to each operation that reads or writes them
- Diagnostics state the rewrite in their help, with no automatic fix
