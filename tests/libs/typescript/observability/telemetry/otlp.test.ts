import { describe, expect, it } from '@effect/vitest';
import { OtlpTelemetry } from '@rasm/telemetry/otlp';
import { ConfigProvider, Effect, Layer, Metric, Predicate, Record } from 'effect';
import { HttpClient, HttpClientResponse } from 'effect/http';
import { OtlpExporter } from 'effect/observability';
import { vi } from 'vitest';

// --- [OPERATIONS] ----------------------------------------------------------------------

const config = (env: Readonly<Record<string, string | undefined>>) => ConfigProvider.layer(ConfigProvider.fromEnv({ env: Record.filter(env, Predicate.isString) }));

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('configured OTLP telemetry', () => {
    it.effect.each([
        { protocol: 'http/json', contentType: 'application/json' },
        { protocol: 'http/protobuf', contentType: 'application/x-protobuf' },
        { protocol: 'unsupported', contentType: 'application/x-protobuf' },
    ])('exports $protocol logs using $contentType', ({ protocol, contentType }) =>
        Effect.gen(function* () {
            const sent = vi.fn<(url: string, contentType: string | undefined, body: string) => void>();
            const transport = HttpClient.make((request, url) =>
                Effect.sync(() => {
                    sent(url.href, request.body._tag === 'Uint8Array' ? request.body.contentType : undefined, request.body._tag === 'Uint8Array' ? new TextDecoder().decode(request.body.body) : '');
                    return HttpClientResponse.fromWeb(request, new Response(null, { status: 200 }));
                }),
            );
            yield* Effect.gen(function* () {
                yield* Effect.logInfo('wire-marker');
                const flusher = yield* OtlpExporter.Flusher;
                yield* flusher.flush;
            }).pipe(
                Effect.provide(
                    OtlpTelemetry.layerFromConfig({ sinks: [], resource: { serviceName: 'sender' } }).pipe(
                        Layer.provide(Layer.succeed(HttpClient.HttpClient, transport)),
                        Layer.provide(config({ OTEL_LOGS_EXPORTER: 'otlp', OTEL_EXPORTER_OTLP_LOGS_ENDPOINT: 'https://collector.test/v1/logs', OTEL_EXPORTER_OTLP_PROTOCOL: protocol })),
                    ),
                ),
            );

            expect(sent).toHaveBeenCalledWith('https://collector.test/v1/logs', contentType, expect.stringContaining('wire-marker'));
        }),
    );

    it.effect.each([
        { settings: { OTEL_METRICS_EXPORTER: 'otlp', OTEL_EXPORTER_OTLP_ENDPOINT: 'https://collector.test' }, runtime: undefined, enabled: true },
        { settings: { OTEL_METRICS_EXPORTER: 'otlp' }, runtime: undefined, enabled: false },
        { settings: { OTEL_METRICS_EXPORTER: 'none', OTEL_EXPORTER_OTLP_ENDPOINT: 'https://collector.test' }, runtime: undefined, enabled: false },
        { settings: { OTEL_SDK_DISABLED: 'true', OTEL_METRICS_EXPORTER: 'otlp', OTEL_EXPORTER_OTLP_ENDPOINT: 'https://collector.test' }, runtime: undefined, enabled: false },
        { settings: {}, runtime: true, enabled: true },
        { settings: { OTEL_METRICS_EXPORTER: 'otlp', OTEL_EXPORTER_OTLP_METRICS_ENDPOINT: 'https://collector.test/v1/metrics' }, runtime: false, enabled: false },
    ])('gates runtime metrics on exporter, endpoint, disable flag, and explicit override ($settings / $runtime)', ({ settings, runtime, enabled }) =>
        Effect.gen(function* () {
            const transport = HttpClient.make((request) => Effect.succeed(HttpClientResponse.fromWeb(request, new Response(null, { status: 200 }))));
            const runtimeMetrics = yield* Metric.FiberRuntimeMetrics.pipe(Effect.provide(OtlpTelemetry.layerFromConfig({ sinks: [], runtimeMetrics: runtime, resource: { serviceName: 'metrics-fixture' } }).pipe(Layer.provide(Layer.succeed(HttpClient.HttpClient, transport)), Layer.provide(config(settings)))));

            expect(runtimeMetrics).toBe(enabled ? Metric.FiberRuntimeMetricsImpl : undefined);
        }),
    );
});
