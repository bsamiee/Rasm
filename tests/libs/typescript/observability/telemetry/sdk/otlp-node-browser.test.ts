import process from 'node:process';
import { layer } from '@effect/platform-node/NodeServices';
import { describe, expect, it } from '@effect/vitest';
import { assertInstanceOf } from '@effect/vitest/utils';
import { diag, logs } from '@opentelemetry/api';
import type { Instrumentation } from '@opentelemetry/browser-api';
import { InMemoryLogRecordExporter, LoggerProvider, type LogRecordProcessor, SimpleLogRecordProcessor } from '@opentelemetry/sdk-logs';
import { OtlpTelemetry } from '@rasm/telemetry/otlp';
import { BrowserTelemetry } from '@rasm/telemetry/sdk/browser';
import { NodeTelemetry } from '@rasm/telemetry/sdk/node';
import { Array, ConfigProvider, Deferred, Effect, Exit, FileSystem, Layer, Logger, Metric, Option, Predicate, Record, Tracer } from 'effect';
import { HttpClient, HttpClientResponse, HttpTraceContext } from 'effect/http';
import { OtlpExporter } from 'effect/observability';
import { vi } from 'vitest';

// --- [MODELS] --------------------------------------------------------------------------

class DocumentStub extends EventTarget {
    readonly baseURI = 'https://example.test/app/';
    visibilityState: DocumentVisibilityState = 'visible';
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const config = (env: Readonly<Record<string, string | undefined>>) => ConfigProvider.layer(ConfigProvider.fromEnv({ env: Record.filter(env, Predicate.isString) }));

const env = (values: Readonly<Record<string, string | undefined>>) =>
    Effect.sync(() => {
        Record.toEntries({ OTEL_CONFIG_FILE: undefined, OTEL_SERVICE_NAME: 'test-fixture', OTEL_SDK_DISABLED: 'false', OTEL_LOGS_EXPORTER: 'none', OTEL_TRACES_EXPORTER: 'none', OTEL_METRICS_EXPORTER: 'none', ...values }).forEach(([key, value]) => {
            vi.stubEnv(key, value);
        });
    });

const document = Effect.acquireRelease(
    Effect.sync(() => {
        const stub = new DocumentStub();
        vi.stubGlobal('document', stub);
        return stub;
    }),
    () => Effect.sync(() => vi.unstubAllGlobals()),
);

const capture = () => {
    const emit = vi.fn<(entry: Logger.Options<unknown>) => void>();
    return { emit, sinks: [Logger.make(emit)] };
};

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

describe('Node telemetry SDK', () => {
    it.effect('extracts W3C parent trace context and percent-decoded baggage from the process environment', () =>
        Effect.gen(function* () {
            yield* env({ TRACEPARENT: '00-0123456789abcdef0123456789abcdef-abcdef0123456789-00', BAGGAGE: 'tenant=acme%20corp;ttl=30' });
            yield* Effect.gen(function* () {
                const parent = yield* Effect.serviceOption(Tracer.ParentSpan);
                const baggage = yield* HttpTraceContext.CurrentBaggage;

                expect(parent).toMatchObject({ _tag: 'Some', value: { traceId: '0123456789abcdef0123456789abcdef', spanId: 'abcdef0123456789', sampled: false } });
                expect(baggage.get('tenant')).toStrictEqual({ value: 'acme corp', properties: 'ttl=30' });
            }).pipe(Effect.provide(NodeTelemetry.layer({ resource: { serviceName: 'receiver' }, sinks: [] })));
        }),
    );

    it.live('deduplicates diagnostics by level and message, evicts the oldest entry after 256 distinct messages, and releases its provider', () =>
        Effect.gen(function* () {
            yield* env({});
            const previousReport = process.report.filename;
            const records = new InMemoryLogRecordExporter();
            const { emit, sinks } = capture();
            yield* Effect.gen(function* () {
                yield* Effect.logInfo('application log');
                diag.warn('repeated');
                diag.warn('repeated');
                diag.error('repeated');
                Array.makeBy(256, (index) => diag.warn(`uniquely-numbered-${index}`));
                diag.warn('repeated');
                const provider = logs.getLoggerProvider();

                assertInstanceOf(provider, LoggerProvider);

                yield* Effect.promise(() => provider.forceFlush());

                expect(records.getFinishedLogRecords().map(({ body }) => body)).toContain('application log');
            }).pipe(
                Effect.provide(
                    NodeTelemetry.layer({
                        resource: { serviceName: 'diagnostic-fixture' },
                        sinks,
                        sdk: { logLevel: 'WARN', spanProcessors: [], metricReaders: [], logRecordProcessors: [new SimpleLogRecordProcessor({ exporter: records })] },
                    }),
                ),
            );

            expect(emit.mock.calls.filter(([entry]) => Array.ensure(entry.message)[0] === 'repeated').map(([entry]) => entry.logLevel)).toStrictEqual(['Warn', 'Error', 'Warn']);
            expect(process.report.filename).toBe(previousReport);

            const replacement = yield* Effect.acquireRelease(
                Effect.sync(() => new LoggerProvider()),
                (provider) => Effect.promise(() => provider.shutdown()),
            );
            const registered = yield* Effect.acquireRelease(
                Effect.sync(() => logs.setGlobalLoggerProvider(replacement)),
                (owned) => (owned ? Effect.sync(() => logs.disable()) : Effect.void),
            );

            expect(registered).toBe(true);
            expect(logs.getLoggerProvider()).toBe(replacement);
        }),
    );

    it.live('honors disabled declarative configuration ahead of environment SDK overrides and retains local logging', () =>
        Effect.gen(function* () {
            const fs = yield* FileSystem.FileSystem;
            const directory = yield* fs.makeTempDirectoryScoped();
            const file = `${directory}/otel.yaml`;
            yield* fs.writeFileString(file, 'file_format: "1.0"\ndisabled: true\n');
            yield* env({ OTEL_CONFIG_FILE: file });
            const before = logs.getLoggerProvider();
            const { emit, sinks } = capture();
            const exporter = yield* Effect.acquireRelease(
                Effect.sync(() => new InMemoryLogRecordExporter()),
                (held) => Effect.promise(() => held.shutdown()),
            );
            yield* Effect.gen(function* () {
                expect(logs.getLoggerProvider()).toBe(before);

                yield* Effect.logInfo('local remains');

                expect(exporter.getFinishedLogRecords()).toStrictEqual([]);
            }).pipe(
                Effect.provide(
                    NodeTelemetry.layer({
                        resource: { serviceName: 'declarative' },
                        sinks,
                        sdk: { logRecordProcessors: [new SimpleLogRecordProcessor({ exporter })] },
                    }),
                ),
            );

            expect(emit.mock.calls.flatMap(([entry]) => Array.ensure(entry.message).filter(Predicate.isString))).toContain('local remains');
            expect(logs.getLoggerProvider()).toBe(before);
            expect(exporter.getFinishedLogRecords()).toStrictEqual([]);
        }).pipe(Effect.provide(layer)),
    );

    it.each([
        { exit: Exit.interrupt(1), code: 0 },
        { exit: Exit.die(new Error('failed')), code: 1 },
    ])('converts process termination to code $code', ({ exit, code }) => {
        const onExit = vi.fn<(code: number) => void>();
        NodeTelemetry.teardown(exit, onExit);

        expect(onExit).toHaveBeenCalledExactlyOnceWith(code);
    });
});

describe('browser telemetry SDK', () => {
    it.effect('provides inert server-side telemetry despite a configured collector', () =>
        Effect.gen(function* () {
            const enabled = vi.fn<Instrumentation['enable']>();
            const disabled = vi.fn<Instrumentation['disable']>();
            const instrumentation: Instrumentation = { instrumentationName: 'server-fixture', enable: enabled, disable: disabled, isEnabled: () => false };
            yield* BrowserTelemetry.use((telemetry) =>
                Effect.gen(function* () {
                    yield* telemetry.enable;
                    yield* telemetry.flush;
                    yield* telemetry.disable;

                    expect(yield* telemetry.sessionId).toStrictEqual(Option.none());
                }),
            ).pipe(Effect.provide(Layer.effectContext(BrowserTelemetry.install({ resource: { serviceName: 'ssr' }, baseUrl: 'https://collector.test', extraInstrumentations: [instrumentation] }))));

            expect(enabled).not.toHaveBeenCalled();
            expect(disabled).not.toHaveBeenCalled();
        }),
    );

    it.effect('rejects non-HTTP URLs without starting a signal or enabling instrumentation', () =>
        Effect.gen(function* () {
            yield* document;
            const { emit, sinks } = capture();
            const enabled = vi.fn<Instrumentation['enable']>();
            yield* BrowserTelemetry.use((telemetry) => telemetry.enable).pipe(
                Effect.provide(
                    Layer.effectContext(
                        BrowserTelemetry.install({
                            resource: { serviceName: 'invalid' },
                            baseUrl: 'file:///tmp/unwanted',
                            logs: { url: 'mailto:collector@example.test' },
                            metrics: false,
                            traces: false,
                            sinks,
                            extraInstrumentations: [{ instrumentationName: 'invalid', enable: enabled, disable: vi.fn<Instrumentation['disable']>(), isEnabled: () => false }],
                        }),
                    ),
                ),
            );

            expect(emit.mock.calls.flatMap(([entry]) => Array.ensure(entry.message).filter(Predicate.isString))).toStrictEqual(expect.arrayContaining(['invalid browser OTLP baseUrl', 'invalid browser OTLP signal url']));
            expect(enabled).not.toHaveBeenCalled();
        }),
    );

    it.live('serializes concurrent lifecycle transitions, flushes only when hidden, and stops after scope closure', () =>
        Effect.gen(function* () {
            const page = yield* document;
            const flushed = yield* Deferred.make<undefined>();
            const enable = vi.fn<Instrumentation['enable']>();
            const disable = vi.fn<Instrumentation['disable']>();
            const run = Effect.runPromiseWith(yield* Effect.context<never>());
            const forceFlush = vi.fn<() => Promise<void>>(() => run(flushed.pipe(Deferred.succeed(undefined), Effect.asVoid)));
            const shutdown = vi.fn<() => Promise<void>>(() => Promise.resolve());
            const processor: LogRecordProcessor = { onEmit: vi.fn<LogRecordProcessor['onEmit']>(), forceFlush, shutdown };
            const instrumentation: Instrumentation = { instrumentationName: 'browser-fixture', enable, disable, isEnabled: () => enable.mock.calls.length > disable.mock.calls.length };
            const service = yield* Effect.scoped(
                Effect.gen(function* () {
                    const telemetry = yield* BrowserTelemetry;

                    yield* Effect.all([telemetry.enable, telemetry.enable, telemetry.enable], { concurrency: 'unbounded' });

                    expect(enable).toHaveBeenCalledOnce();

                    yield* Effect.all([telemetry.disable, telemetry.disable], { concurrency: 'unbounded' });

                    expect(disable).toHaveBeenCalledOnce();

                    yield* telemetry.enable;

                    page.dispatchEvent(new Event('visibilitychange'));
                    yield* Effect.yieldNow;

                    expect(forceFlush).not.toHaveBeenCalled();

                    page.visibilityState = 'hidden';
                    page.dispatchEvent(new Event('visibilitychange'));
                    yield* Deferred.await(flushed);

                    expect(forceFlush).toHaveBeenCalledOnce();

                    return telemetry;
                }).pipe(
                    Effect.provide(
                        Layer.effectContext(
                            BrowserTelemetry.install({
                                resource: { serviceName: 'browser' },
                                enabled: false,
                                setGlobals: false,
                                session: false,
                                document: false,
                                instrumentations: false,
                                logs: { processors: [processor] },
                                traces: false,
                                metrics: false,
                                extraInstrumentations: [instrumentation],
                                sinks: [],
                            }),
                        ),
                    ),
                ),
            );

            expect(disable).toHaveBeenCalledTimes(2);
            expect(shutdown).toHaveBeenCalledOnce();

            yield* service.enable;
            yield* service.flush;
            page.dispatchEvent(new Event('visibilitychange'));
            yield* Effect.yieldNow;

            expect(enable).toHaveBeenCalledTimes(2);
            expect(forceFlush).toHaveBeenCalledOnce();
        }),
    );
});
