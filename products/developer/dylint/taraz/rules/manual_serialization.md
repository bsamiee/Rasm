# [MANUAL_SERIALIZATION]

Reports serialized text passed to a constructor with a counterpart that serializes the value itself.

## [01]-[REASON]

Serializing a value to pass its text to a constructor restates a counterpart constructor that serializes the value itself.

## [02]-[REWRITE]

```rust
Content::text(serde_json::to_string(&port)?)
```

```rust
Content::json(&port)?
```

- Notes name the counterpart and the result type it returns
- Diagnostics state the rewrite in their help, with no automatic fix
