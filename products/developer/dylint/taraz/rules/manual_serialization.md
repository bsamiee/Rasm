# [MANUAL_SERIALIZATION]

Reports compact and pretty JSON serialized to a `String` only to take its bytes.

## [01]-[REASON]

`serde_json::to_string` builds its text from `to_vec`. Callers taking bytes can use the byte serializer directly. Pretty serializers follow the same pattern.

## [02]-[REWRITE]

```rust
serde_json::to_string(value).map(String::into_bytes)
```

```rust
serde_json::to_vec(value)
```

- `cargo dylint --fix` applies the rewrite outside macro output
