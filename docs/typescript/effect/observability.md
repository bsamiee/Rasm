# [EFFECT_OBSERVABILITY]

Native OTLP export, Prometheus scraping, Effect runtime DevTools, and OpenTelemetry SDK bridging over `effect/observability`, `effect/devtools`, and `@effect/opentelemetry` 4.2.1.

## [01]-[OBSERVABILITY]

`effect/observability` exports 9 dependency-free modules for OpenTelemetry Protocol export and Prometheus metrics:

| [INDEX] | [MODULE]            | [ROLE]                                                                                        |
| :-----: | :------------------ | :-------------------------------------------------------------------------------------------- |
|  [01]   | `Otlp`              | Combined `layer` configuring OTLP traces, metrics, and logs over `HttpClient`                 |
|  [02]   | `OtlpTracer`        | Batched span exporter forwarding Effect spans to `/v1/traces`                                 |
|  [03]   | `OtlpMetrics`       | Periodic metric reader exporting counters, gauges, histograms, and summaries to `/v1/metrics` |
|  [04]   | `OtlpLogger`        | Structured log exporter forwarding Effect `Logger` records to `/v1/logs`                      |
|  [05]   | `OtlpExporter`      | Shared batching, retry, and shutdown exporter engine                                          |
|  [06]   | `OtlpSerialization` | OTLP JSON and Protobuf payload encoders (`layerJson`, `layerProtobuf`)                        |
|  [07]   | `OtlpResource`      | Service name, version, and resource attribute builders                                        |
|  [08]   | `OtlpProxy`         | HTTP proxy forwarding browser/worker OTLP signals to an upstream collector                    |
|  [09]   | `PrometheusMetrics` | Text-format Prometheus metric serializer for `/metrics` scrape endpoints                      |

Selection guidance:
- `effect/observability` runs with zero `@opentelemetry/*` dependencies on Cloudflare Workers, browsers, and Node services
- `OtlpProxy` lets browser apps forward traces and metrics through a first-party origin without exposing collector credentials
- `Mount.untraced` of `@rasm/web-hosting/mount` leaves the routes of `PrometheusMetrics.layerHttp` and `OtlpProxy` layers untraced

## [02]-[OPENTELEMETRY_SDK]

`@effect/opentelemetry@4.2.1` bridges Effect spans, metrics, and logs into the official OpenTelemetry JS SDK when host instrumentations (`@opentelemetry/instrumentation-runtime-node`, `@opentelemetry/sdk-node`) are required:

| [INDEX] | [MODULE]      | [ROLE]                                                                        |
| :-----: | :------------ | :---------------------------------------------------------------------------- |
|  [01]   | `NodeSdk`     | `layer` composing `@opentelemetry/sdk-node` span, metric, and log processors  |
|  [02]   | `WebSdk`      | `layer` composing `@opentelemetry/browser-sdk` for browser telemetry          |
|  [03]   | `OtelTracer`  | Connects Effect `Effect.withSpan` directly to active OpenTelemetry `Tracer`   |
|  [04]   | `OtelMetrics` | Bridges Effect `Metric` registries to OpenTelemetry `MeterProvider`           |
|  [05]   | `OtelLogger`  | Bridges Effect `Logger` output to OpenTelemetry `LoggerProvider`              |
|  [06]   | `Resource`    | Builds OpenTelemetry `Resource` descriptors from Effect config and attributes |

Workspace overrides pin `@effect/opentelemetry>@opentelemetry/{resources,sdk-logs,sdk-metrics}` and `@opentelemetry/api` to `catalog:` so one SDK instance serves every package.

## [03]-[EFFECT_DEVTOOLS]

`effect/devtools` exports 4 modules for live Effect fiber, span, and metric inspection (separate from `@effect/ui-devtools` MVU inspection):

| [INDEX] | [MODULE]         | [ROLE]                                                                     |
| :-----: | :--------------- | :------------------------------------------------------------------------- |
|  [01]   | `DevTools`       | `layer(url)` and `layerWebSocket(url)` connecting a running Effect runtime |
|  [02]   | `DevToolsClient` | Client stream pushing spans, metrics, and fiber dumps over `Socket`        |
|  [03]   | `DevToolsServer` | WebSocket server collecting runtime telemetry for IDE and CLI inspectors   |
|  [04]   | `DevToolsSchema` | Wire protocol schemas for runtime inspection messages                      |
