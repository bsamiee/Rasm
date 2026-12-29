# [UNTYPED_JSON_ACCESS]

Reports JSON documents accessed by variant or fixed key as an untyped `serde_json::Value` or `Map` outside test targets.

## [01]-[REASON]

Untyped JSON access by variant or fixed key defers each shape check to a read that returns `None` or panics, where a decoded struct checks the shape once.

## [02]-[REWRITE]

```rust
fn tool_name(document: &Value) -> Option<&str> { document["tool"]["name"].as_str() }
```

```rust
#[derive(serde::Deserialize)]
struct Document {
    tool: Tool,
}

#[derive(serde::Deserialize)]
struct Tool {
    name: String,
}
```

- Shape predicates such as `Value::is_array` may inspect arbitrary JSON without extracting an untyped field
- A `serde::Deserializer` implementation can dispatch on its receiver’s JSON variant to select a visitor method. Fixed keys still describe a specific document shape
- Reads rooted in `schemars::Schema` can inspect a generated schema by key or variant, including `Some(Value::Array(forms))` from `schema.get_mut("oneOf")`
- Test targets stay unreported
- Diagnostics state the rewrite in their help, with no automatic fix
