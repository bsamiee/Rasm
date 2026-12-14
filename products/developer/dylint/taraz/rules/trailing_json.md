# [TRAILING_JSON]

Reports one-shot JSON reads that drop a deserializer built from a string or byte slice without consuming its input. The parser or a mutable borrow of it may be held in locals used only for the read.

## [01]-[REASON]

Serde reads one value from a deserializer. `end()` checks that only whitespace remains in a document or message.

## [02]-[REFUSED]

```rust
let mut input = serde_json::Deserializer::from_slice(bytes);
let value: Value = serde_path_to_error::deserialize(&mut input)?;
```

## [03]-[ACCEPTED]

```rust
let mut input = serde_json::Deserializer::from_slice(bytes);
let value: Value = serde_path_to_error::deserialize(&mut input)?;
input.end()?;
```

Use `Deserializer::into_iter` when reading a sequence of values.
