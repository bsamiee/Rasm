# [RESTATED_CONSTANT]

Reports an environment key or OpenTelemetry identifier that a direct dependency already names.

## [01]-[REASON]

Environment methods and OpenTelemetry constructors identify the role of each string. Read the exported constant so edits to its value reach consumers.

## [02]-[REWRITE]

```rust
std::env::var_os("OTEL_EXPORTER_OTLP_ENDPOINT")
```

```rust
std::env::var_os(opentelemetry_otlp::OTEL_EXPORTER_OTLP_ENDPOINT)
```

- OpenTelemetry attributes and metric names read their constants from the corresponding semantic conventions table
- Matching text in labels, serialized fields, and general string expressions stays independent
