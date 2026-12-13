# [DECODE_WITHOUT_PATH]

Reports `Deserialize::deserialize` calls on concrete untracked deserializers, except primitives, text, `serde_json::Value`, or derived unit enums decoded by `StrDeserializer`.

`UnitDeserializer` and Serde map or sequence adapters backed by `core::iter::Empty` carry no fields or indices to track.

## [01]-[REASON]

Untracked deserializers name a failure without its field path, so a nested decode error leaves its location unstated.

## [02]-[REWRITE]

```rust
fn decoded(text: &str) -> Result<Port, serde_json::Error> { Port::deserialize(&mut serde_json::Deserializer::from_str(text)) }
```

```rust
fn decoded(text: &str) -> Result<Port, serde_path_to_error::Error<serde_json::Error>> { serde_path_to_error::deserialize(&mut serde_json::Deserializer::from_str(text)) }
```

- Diagnostics state the rewrite in their help, with no automatic fix
