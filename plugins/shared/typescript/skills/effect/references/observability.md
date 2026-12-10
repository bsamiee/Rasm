# [OBSERVABILITY]

## [01]-[OTLP_AND_PROMETHEUS]

Libraries emit logs, spans, and metrics, and the entry point provides one layer that exports them:

| [INDEX] | [TRANSPORT]                     | [LAYER]                                                                |
| :-----: | :------------------------------ | :--------------------------------------------------------------------- |
|  [01]   | OTLP push, endpoint from env    | `Otlp.layerFromConfig({ resource })` over an `OtlpSerialization` layer |
|  [02]   | OTLP push, endpoint from code   | `Otlp.layerJson({ baseUrl })`, `Otlp.layerProtobuf({ baseUrl })`       |
|  [03]   | Prometheus scrape               | `PrometheusMetrics.layerHttp({ path })` on `HttpRouter`                |
|  [04]   | Browser OTLP through own origin | `OtlpProxy.layer({ baseUrl, headers })` on `HttpRouter`                |
|  [05]   | OpenTelemetry JS SDK            | `@effect/opentelemetry/NodeSdk` or `@effect/opentelemetry/WebSdk`      |

- `Otlp.layerFromConfig` exports a signal when `OTEL_EXPORTER_OTLP_ENDPOINT` or its signal form is set and `OTEL_<SIGNAL>_EXPORTER` lists `otlp`
- Endpoints without a signal gain `/v1/<signal>`, and an inactive setup provides a `Flusher` that does nothing
- Headers, resources, intervals, and queue sizes read their `OTEL_*` variables, and `OTEL_SDK_DISABLED` stops export
- `OTEL_*` names resolve through the installed `ConfigProvider`, so a `nested` one adds `ConfigProvider.orElse(ConfigProvider.fromEnv())`
- `OTEL_EXPORTER_OTLP_PROTOCOL` picks `OtlpSerialization.layerJson` or `layerProtobuf` at the entry point, as no layer reads it
- `OtlpExporter.Flusher` `flush` drains batches without a deadline, so a short-lived host bounds it with `Effect.timeoutOption`
- `Metric.enableRuntimeMetricsLayer` adds fiber runtime metrics

## [02]-[OPENTELEMETRY_SDK]

`@effect/opentelemetry` bridges into the OpenTelemetry JS SDK where a host needs its instrumentations:
- `NodeSdk` and `WebSdk` import by subpath alone, and the root exports `OtelLogger`, `OtelMetrics`, `OtelTracer`, and `Resource`
- `NodeSdk.layer` exports signals with a processor or reader given, and registers no instrumentation
- Instrumentations register before their module loads, or `@opentelemetry/sdk-node` starts under `OtelTracer.layerGlobal`
- `Layer.parentSpan(OtelTracer.makeExternalSpan(spanContext))` attaches a child process to its caller's span

## [03]-[LOGS_SPANS_METRICS]

Loggers are one list the entry point sets:
- `Logger.layer(loggers)` replaces the list, and `{ mergeWithExisting: true }` adds to it
- `Logger.map(Logger.formatSimple, (line) => host.log(line))` sends lines to a host, and `Logger.tracerLogger` writes them on the active span
- `Logger.LogToStderr` moves the default loggers to stderr, and `Logger.withConsoleError(Logger.formatJson)` writes JSON there
- `Logger.toFile(logger, path)` batches lines into a file it never rotates
- `References.MinimumLogLevel` drops a log before any logger sees it
- `Effect.annotateLogs`, `annotateLogsScoped`, and `withLogSpan` add fields to records

Metrics that depend on an outcome record after `Effect.exit`:

```ts
import { ATTR_ERROR_TYPE, METRIC_HTTP_CLIENT_REQUEST_DURATION } from '@opentelemetry/semantic-conventions';
import { Duration, Effect, Exit, Metric, type Record } from 'effect';

const requestDuration = Metric.mapInput(
    Metric.histogram(METRIC_HTTP_CLIENT_REQUEST_DURATION, { boundaries: [0.01, 0.1, 1, 10, 60] }),
    Duration.toSeconds,
);
const measured = Effect.fnUntraced(function* <A, E, R>(effect: Effect.Effect<A, E, R>, attributes: Record.ReadonlyRecord<string, string>) {
    const [elapsed, exit] = yield* effect.pipe(Effect.exit, Effect.timed);
    const failure = Exit.match(exit, { onFailure: (cause) => ({ [ATTR_ERROR_TYPE]: errorType(cause) }), onSuccess: () => ({}) });
    yield* Metric.update(Metric.withAttributes(requestDuration, { ...attributes, ...failure }), elapsed);
    return yield* exit;
});
```

`errorType` names a cause by its error's `_tag`, an interruption, or a defect:
- `Effect.track`, `trackDuration`, `trackErrors`, and `trackSuccesses` cover metrics with attributes known at the start
- `Metric.timer` records milliseconds, and conventions in seconds take `Duration.toSeconds`
- Experimental names import from `@opentelemetry/semantic-conventions/incubating`
- Spans take `{ attributes, links, parent, root, kind, sampled, level }`, and `Tracer.MinimumTraceLevel` leaves lower ones unsampled
- `HttpMiddleware.SpanNameGenerator` and `HttpClient.SpanNameGenerator` name spans `<method> <route>`, concrete values going in attributes
- `HttpTraceContext.toHeaders` and `fromHeaders` pass W3C headers, and `TRACEPARENT` passes them to a child process

## [04]-[DEVTOOLS]

`effect/devtools` streams a runtime's spans, metrics, and fibers to an inspector:
- `DevTools.layer(url)` and `DevTools.layerWebSocket(url)` connect a runtime to a `DevToolsServer`
- `DevToolsSchema` defines the frames for a custom inspector
