# [MANUAL_SERIALIZATION]

Reports compact and pretty JSON serialized to a `String` only to take its bytes.

## [01]-[REASON]

`serde_json::to_string` builds its text from `to_vec`. A caller taking the bytes can use the byte serializer directly. The pretty serializers follow the same pattern.

## [02]-[REWRITE]

```rust
serde_json::to_string(value).map(String::into_bytes)
```

```rust
serde_json::to_vec(value)
```

- Diagnostics name the byte serializer. The caller's existing `Result` handling stays in place
