# [UNTYPED_ERROR]

Reports unmatchable `Result` error types, error variants holding erased, possibly empty, or text sources, and dependency errors built from text.

## [01]-[REASON]

Callers cannot branch on `String`, `()`, or `Box<dyn Error>` errors, and text or erased sources lose the cause.

## [02]-[REWRITE]

```rust
trait Source {
    fn read(&self) -> Result<u16, String>;
}
```

```rust
trait Source {
    fn read(&self) -> Result<u16, ReadError>;
}
```

- Errors from many items return `Result<_, NEVec<E>>` through `validated::Validated`, and variants hold their concrete source as `#[source]`
- Diagnostics state the rewrite in their help, with no automatic fix
