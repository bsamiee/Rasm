# [DECODE_WITHOUT_PATH]

Reports untracked decodes into types other than primitives, text, dynamic documents, or derived unit enums decoded by `StrDeserializer`. Decodes run through a one-shot format function, called or passed as a value (`serde_json::from_value`), or through `Deserialize::deserialize` over a concrete deserializer.

## [01]-[REASON]

Untracked deserializers name a failure without its field path, so a nested decode error leaves its location unstated.

## [02]-[REWRITE]

```rust
fn decoded(value: serde_json::Value) -> Result<Port, serde_json::Error> { serde_json::from_value(value) }
```

```rust
fn decoded(value: serde_json::Value) -> Result<Port, serde_path_to_error::Error<serde_json::Error>> { serde_path_to_error::deserialize(value) }
```

- Dynamic documents (`serde_json::Value`, `plist::Value`, `rmpv::Value`, `serde::de::IgnoredAny`) hold no fields to name
- `UnitDeserializer` and Serde map or sequence adapters over `core::iter::Empty` hold no fields or indices to track
- `serde_saphyr` hands its deserializer to a `with_deserializer_*` closure, which calls `serde_path_to_error::deserialize`
- Diagnostics state the rewrite in their help, with no automatic fix
