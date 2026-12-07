# [OBSERVABILITY]

## [01]-[OTLP_AND_PROMETHEUS]

Libraries emit logs, spans, and metrics without exporting them. Host entry points provide one telemetry layer and flush it on shutdown (`teardown` in `NodeRuntime.runMain`). `effect/observability` provides dependency-free OTLP and Prometheus modules (`Otlp`, `OtlpExporter`, `OtlpLogger`, `OtlpMetrics`, `OtlpProxy`, `OtlpResource`, `OtlpSerialization`, `OtlpTracer`, `PrometheusMetrics`):

| [INDEX] | [TRANSPORT]                     | [LAYER]                                                                |
| :-----: | :------------------------------ | :--------------------------------------------------------------------- |
|  [01]   | OTLP push, endpoint from env    | `Otlp.layerFromConfig({ resource })` over an `OtlpSerialization` layer |
|  [02]   | OTLP push, endpoint from code   | `Otlp.layerJson({ baseUrl })`, `Otlp.layerProtobuf({ baseUrl })`       |
|  [03]   | Prometheus scrape               | `PrometheusMetrics.layerHttp({ path })` on `HttpRouter`                |
|  [04]   | Browser OTLP through own origin | `OtlpProxy.layer({ baseUrl, headers })` on `HttpRouter`                |
|  [05]   | OpenTelemetry JS SDK            | `@effect/opentelemetry/NodeSdk` or `@effect/opentelemetry/WebSdk`      |

OTLP export rules:
- `Otlp.layerFromConfig` exports when `OTEL_EXPORTER_OTLP_<SIGNAL>_ENDPOINT` or `_ENDPOINT` sets a URL and `OTEL_<SIGNAL>_EXPORTER` lists `otlp`
- Base `OTEL_EXPORTER_OTLP_ENDPOINT` URLs append `/v1/<signal>`; inactive setups provide a no-op `Flusher`
- Headers read `OTEL_EXPORTER_OTLP_<SIGNAL>_HEADERS` then `OTEL_EXPORTER_OTLP_HEADERS`; resources read `OTEL_SERVICE_*` and `OTEL_RESOURCE_ATTRIBUTES`
- `OTEL_SDK_DISABLED` disables export; `OTEL_METRIC_EXPORT_INTERVAL`, `OTEL_BSP_*`, and `OTEL_BLRP_*` tune intervals and queue sizes
- Map `OTEL_EXPORTER_OTLP_PROTOCOL` (`http/json`, `http/protobuf`) to `OtlpSerialization.layerJson` or `OtlpSerialization.layerProtobuf` at root
- `OtlpExporter.Flusher` `flush` drains pending batches without failing or timing out; bound with `Effect.timeoutOption` in short-lived hosts
- `Metric.enableRuntimeMetricsLayer` attaches fiber runtime metrics when metrics export

## [02]-[OPENTELEMETRY_SDK]

`@effect/opentelemetry` bridges Effect spans, metrics, and logs into the OpenTelemetry JS SDK when host auto-instrumentations are required:
- Root barrel `@effect/opentelemetry` exports `OtelLogger`, `OtelMetrics`, `OtelTracer`, and `Resource` alone
- `NodeSdk` and `WebSdk` are subpath-only imports: `@effect/opentelemetry/NodeSdk` and `@effect/opentelemetry/WebSdk`
- `NodeSdk.layer` activates signals only for supplied processors or readers and registers no auto-instrumentations
- Register Node auto-instrumentations before importing instrumented modules, or start `@opentelemetry/sdk-node` under `OtelTracer.layerGlobal`
- `Layer.parentSpan(OtelTracer.makeExternalSpan(spanContext))` attaches a child process span tree to an extracted `SpanContext`

## [03]-[LOGS_SPANS_METRICS]

Loggers live in `Logger.CurrentLoggers`, customized once at root composition:
- `Logger.layer(loggers)` replaces active loggers; `{ mergeWithExisting: true }` appends (OTLP loggers merge by default)
- `Logger.map(Logger.formatSimple, (line) => host.log(line))` forwards lines to custom hosts; `Logger.tracerLogger` writes events on active spans
- `Logger.LogToStderr` redirects default and pretty loggers to stderr; `Logger.withConsoleError(Logger.formatJson)` logs JSON to stderr
- `Logger.toFile(logger, path)` batches lines into an unrotated file
- `References.MinimumLogLevel` filters before loggers execute; per-logger floors set the lowest common floor and filter inside each logger
- `ErrorReporter.layer([ErrorReporter.make(report)], { mergeWithExisting: true })` receives errors; classes set `[ErrorReporter.severity]` or `ignore`
- `Effect.annotateLogs`, `Effect.annotateLogsScoped`, and `Effect.withLogSpan(label)` enrich log records
- Host entries wrap `ConfigProvider.fromEnv()` via `nested(app)` and `constantCase`, chaining `orElse(fromEnv())` to keep `OTEL_*` readable

Span and metric rules:
- Spans accept `{ attributes, links, parent, root, kind, sampled, level }`; spans below `Tracer.MinimumTraceLevel` stay unsampled with descendants
- Name spans `<method> <target>` via `HttpMiddleware.SpanNameGenerator` and `HttpClient.SpanNameGenerator`, placing concrete values in attributes
- `HttpTraceContext.toHeaders` and `fromHeaders` pass W3C headers; pass `TRACEPARENT` to children and extract via `W3CTraceContextPropagator`
- Take metric and attribute names from `@opentelemetry/semantic-conventions` (`METRIC_*`, `ATTR_*`, `/incubating`)
- Use `Effect.track`, `trackDuration`, `trackErrors`, and `trackSuccesses` for upfront attributes, or record outcomes after `Effect.exit`:

```ts
const operationDuration = Metric.mapInput(Metric.histogram(METRIC_MCP_SERVER_OPERATION_DURATION, { boundaries: [0.01, 0.1, 1, 10, 60] }), Duration.toSeconds);

const measured = Effect.fnUntraced(function* <A, E, R>(effect: Effect.Effect<A, E, R>, attributes: Record.ReadonlyRecord<string, string>) {
    const [duration, exit] = yield* effect.pipe(Effect.exit, Effect.timed);
    yield* Metric.update(Metric.withAttributes(operationDuration, { ...attributes, ...failureAttributes(exit) }), duration);
    return yield* exit;
});
```

`failureAttributes` maps exits to `ATTR_ERROR_TYPE` (`cancelled` on interrupt, failure `_tag`, or `ERROR_TYPE_VALUE_OTHER`); `Metric.timer` records milliseconds, mapping second-based conventions through `Duration.toSeconds`.

## [04]-[DEVTOOLS]

`effect/devtools` (`DevTools`, `DevToolsClient`, `DevToolsServer`, `DevToolsSchema`) streams live Effect runtime spans, metrics, and fibers:
- `DevTools.layer(url)` and `DevTools.layerWebSocket(url)` connect a running Effect runtime to an inspector collector over `Socket`
- `DevToolsClient` streams runtime telemetry frames; `DevToolsServer` collects streams for IDE and CLI inspectors
- `DevToolsSchema` defines wire protocol schemas for runtime inspection events
