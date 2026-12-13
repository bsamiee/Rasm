# [RESTATED_CONSTANT]

Reports string literals equal to a public `&str` constant of a direct dependency named after the uppercased literal.

## [01]-[REASON]

Literals spelling a dependency's public `&str` constant restate it, and drift when the dependency renames the value.

## [02]-[REWRITE]

```rust
const ENDPOINT: &str = "OTEL_EXPORTER_OTLP_ENDPOINT";
```

```rust
opentelemetry_otlp::OTEL_EXPORTER_OTLP_ENDPOINT
```

- Constants named after the uppercased literal match, so `"service.name"` reads `SERVICE_NAME`
- Diagnostics hold the rewrite as a suggestion to review, as it can change meaning in some reported cases
