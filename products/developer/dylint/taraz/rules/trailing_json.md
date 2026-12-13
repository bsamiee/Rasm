# [TRAILING_JSON]

`trailing_json` reports a single read that discards its temporary JSON deserializer.

## [01]-[REASON]

Serde reads one value from a deserializer. `end()` checks that only whitespace remains in a document or message.

## [02]-[REFUSED]

```rust
let value = Value::deserialize(&mut serde_json::Deserializer::from_slice(bytes))?;
```

## [03]-[ACCEPTED]

```rust
let value: Value = serde_json::from_slice(bytes)?;
```

Use `Deserializer::end` after a tracked document decode and `Deserializer::into_iter` when reading a sequence of values.
