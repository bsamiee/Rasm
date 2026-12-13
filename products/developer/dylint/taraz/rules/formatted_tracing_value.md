# [FORMATTED_TRACING_VALUE]

Reports tracing events and spans recording values rendered to text in place of typed fields.

## [01]-[REASON]

Values rendered into tracing text lose their type, so subscribers cannot filter, aggregate, or index them as fields.

## [02]-[REWRITE]

```rust
tracing::info!("loaded {} rows from {path}", rows);
```

```rust
tracing::info!(rows, path, "rows loaded");
```

- Fields record `tracing::Value` types bare, `Display` values as `%value`, and `Debug` values as `?value`
- Diagnostics hold the rewrite as a suggestion to review, as it can change meaning in some reported cases
