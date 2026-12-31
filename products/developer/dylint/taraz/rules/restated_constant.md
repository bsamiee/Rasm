# [RESTATED_CONSTANT]

Reports a literal that repeats a dependency constant or the length of an array initializer.

## [01]-[REASON]

Environment methods and OpenTelemetry constructors identify the role of each string. Read the exported constant to propagate edits to its value to consumers.

Array expressions set their own length. In local annotations, use `[T; _]` to keep the element type when needed. Keep named dimensions and lengths that set an inferred repeat count.

## [02]-[REWRITE]

```rust
std::env::var_os("OTEL_EXPORTER_OTLP_ENDPOINT")
```

```rust
std::env::var_os(opentelemetry_otlp::OTEL_EXPORTER_OTLP_ENDPOINT)
```

- OpenTelemetry attributes and metric names read their constants from the corresponding semantic conventions table
- Matching text in labels, serialized fields, and general string expressions stays independent

```rust
let outputs: [Option<u16>; _] = [None, Some(128)];
```
