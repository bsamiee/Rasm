# [MANUAL_REFERENCE_IMPL]

Reports manual `AsRef` or `AsMut` impls on crate-private newtypes that `derive_more` supplies.

## [01]-[REASON]

`AsRef` and `AsMut` impls returning a newtype's wrapped value restate `derive_more`.

## [02]-[REWRITE]

```rust
struct Title(String);

impl AsRef<str> for Title {
    fn as_ref(&self) -> &str { &self.0 }
}
```

```rust
#[derive(derive_more::AsRef)]
#[as_ref(str)]
struct Title(String);
```

- Diagnostics state the rewrite in their help, with no automatic fix
