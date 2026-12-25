import { assert, it } from '@effect/vitest';
import { context, DiagLogLevel, diag, logs, propagation, type TextMapPropagator, trace } from '@opentelemetry/api';
import type { Instrumentation } from '@opentelemetry/browser-api';
import { LoggerProvider, type LogRecordProcessor } from '@opentelemetry/sdk-logs';
import { NoopSpanProcessor, TracerProvider } from '@opentelemetry/sdk-trace';
import { BrowserTelemetry } from '@rasm/telemetry/telemetry.browser';
import { Array, Context, Effect, Exit, Fiber, Formatter, Function, Layer, Logger, Metric, Option, Queue, Record, References, Schedule, Schema, Scope, Struct, flow } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { FetchHttpClient, HttpClient, HttpClientResponse } from 'effect/http';
import { OtlpExporter } from 'effect/observability';
import { TestClock } from 'effect/testing';
import { vi } from 'vitest';

// --- [TYPES] ---------------------------------------------------------------------------

const Received = Schema.Array(Schema.Struct({ path: Schema.String, headers: Schema.Struct({ authorization: Schema.optionalKey(Schema.String), 'x-tenant': Schema.optionalKey(Schema.String) }), body: Schema.String }));

// --- [FIXTURES] ------------------------------------------------------------------------

const received = (page: string) => HttpClient.get(`/otlp/${page}`).pipe(Effect.flatMap(HttpClientResponse.schemaBodyJson(Received)), Effect.provide(FetchHttpClient.layer));

const arrived = (page: string, ...paths: readonly string[]) => Effect.repeat(received(page), { until: (requests) => paths.every((path) => requests.some((request) => request.path === path)), schedule: Schedule.spaced('20 millis') });

const become = (visibility: DocumentVisibilityState) =>
    Effect.sync(() => {
        vi.spyOn(document, 'visibilityState', 'get').mockReturnValue(visibility);
        document.dispatchEvent(new Event('visibilitychange'));
    });

const recorded = Effect.fnUntraced(function* () {
    const calls = yield* Queue.unbounded<'enable' | 'disable' | 'flush' | 'shutdown'>();
    const instrumentation: Instrumentation = {
        instrumentationName: 'cart',
        enable: () => {
            Queue.offerUnsafe(calls, 'enable');
        },
        disable: () => {
            Queue.offerUnsafe(calls, 'disable');
        },
        isEnabled: Function.constFalse,
    };
    const processor: LogRecordProcessor = {
        onEmit: Function.constVoid,
        forceFlush: () => {
            Queue.offerUnsafe(calls, 'flush');
            return Promise.resolve();
        },
        shutdown: () => {
            Queue.offerUnsafe(calls, 'shutdown');
            return Promise.resolve();
        },
    };
    return { calls, instrumentation, logs: { url: '/otlp/closed/v1/logs', processors: [processor] } };
});

const diagnosed = Effect.gen(function* () {
    const lines = yield* Queue.unbounded<string>();
    const record = (line: string) => {
        Queue.offerUnsafe(lines, line);
    };
    yield* Effect.acquireRelease(
        Effect.sync(() => diag.setLogger({ error: record, warn: record, info: Function.constVoid, debug: Function.constVoid, verbose: Function.constVoid }, { logLevel: DiagLogLevel.WARN, suppressOverrideMessage: true })),
        () => Effect.sync(() => diag.disable()),
    );
    return lines;
});

const configured = (options: Partial<Parameters<typeof BrowserTelemetry.layer>[0]>) => BrowserTelemetry.layer({ resource: { serviceName: 'shop' }, loggers: [], setGlobals: false, session: false, document: false, instrumentations: false, traces: false, metrics: false, ...options });

const installed = flow(configured, Layer.build);

// --- [TESTS] ---------------------------------------------------------------------------

it.live(
    'leaves the export of its metrics out of the requests it traces',
    Effect.fnUntraced(function* () {
        const page = SecureRandom.uuidV7Unsafe();
        const flush = OtlpExporter.Flusher.use((flusher) => flusher.flush);
        const instrumentations = { webVitals: false, errors: false, documentLoad: false, navigation: false } as const;
        yield* Effect.all([flush, Effect.withSpan(Effect.void, 'checkout'), flush], { discard: true }).pipe(Effect.provide(configured({ baseUrl: `/otlp/${page}`, logs: false, traces: {}, metrics: { fiberMetrics: false }, instrumentations })));
        const traces = (yield* arrived(page, 'v1/metrics', 'v1/traces')).filter(({ path }) => path === 'v1/traces');
        assert.deepStrictEqual(
            ['checkout', '/v1/metrics'].filter((text) => traces.some(({ body }) => body.includes(text))),
            ['checkout'],
        );
    }),
);

it.effect(
    'names a collector address other than HTTP and starts no signal without a processor of the page',
    Effect.fnUntraced(function* () {
        const diagnostics = yield* diagnosed;
        const { calls, instrumentation, logs: own } = yield* recorded();
        const refused = yield* Queue.unbounded<unknown>();
        const collector = { baseUrl: 'file:///tmp/logs', logs: { url: 'mailto:collector@shop.test' } };
        const options = { extraInstrumentations: [instrumentation], loggers: [Logger.make(({ fiber }) => Queue.offerUnsafe(refused, fiber.getRef(References.CurrentLogAnnotations)['url']))] };
        yield* installed({ ...options, ...collector });
        assert.sameMembers(yield* Queue.clear(refused), [collector.baseUrl, collector.logs.url]);
        assert.deepStrictEqual([yield* Queue.clear(calls), yield* Queue.clear(diagnostics)], [[], []]);
        yield* installed({ ...options, logs: { ...own, ...collector.logs } });
        assert.deepStrictEqual([yield* Queue.clear(calls), yield* Queue.clear(diagnostics)], [['enable'], ['Export configuration URL is missing. Configured processors should handle LogRecord exports.']]);
    }),
);

it.effect(
    'switches instrumentation once for requests made at the same time',
    Effect.fnUntraced(function* () {
        const { calls, instrumentation, logs: own } = yield* recorded();
        const telemetry = yield* installed({ consent: false, logs: own, extraInstrumentations: [instrumentation] }).pipe(Effect.map(Context.get(BrowserTelemetry)));
        yield* Effect.all([telemetry.enable, telemetry.enable, telemetry.enable], { concurrency: 'unbounded' });
        yield* Effect.all([telemetry.disable, telemetry.disable], { concurrency: 'unbounded' });
        assert.deepStrictEqual(yield* Queue.clear(calls), ['enable', 'disable']);
    }),
);

it.effect(
    'flushes when the page becomes hidden and not when it becomes visible',
    Effect.fnUntraced(function* () {
        const { calls, logs: own } = yield* recorded();
        yield* installed({ logs: own });
        yield* become('visible');
        yield* become('hidden');
        assert.strictEqual(yield* Queue.take(calls), 'flush');
        assert.deepStrictEqual(yield* Queue.clear(calls), []);
    }),
);

it.effect(
    'shuts down with its scope and stays off afterwards',
    Effect.fnUntraced(function* () {
        const diagnostics = yield* diagnosed;
        const { calls, instrumentation, logs: own } = yield* recorded();
        const scope = yield* Scope.make();
        const services = yield* installed({ logs: own, extraInstrumentations: [instrumentation] }).pipe(Scope.provide(scope));
        yield* Scope.close(scope, Exit.void);
        assert.deepStrictEqual(yield* Queue.clear(calls), ['enable', 'disable', 'shutdown']);
        yield* Effect.all([Context.get(services, BrowserTelemetry).enable, Context.get(services, OtlpExporter.Flusher).flush], { discard: true });
        assert.deepStrictEqual([yield* Queue.clear(calls), yield* Queue.clear(diagnostics)], [[], []]);
    }),
);

it.live(
    'sends the logs, spans and metrics of a page that becomes hidden to its collector, each with what a detector found',
    Effect.fnUntraced(
        function* () {
            const page = SecureRandom.uuidV7Unsafe();
            const detected = '26.3.1';
            const version = Promise.withResolvers<string>();
            yield* Effect.sleep('50 millis').pipe(
                Effect.andThen(
                    Effect.sync(() => {
                        version.resolve(detected);
                    }),
                ),
                Effect.forkChild,
            );
            const telemetry = configured({
                baseUrl: `/otlp/${page}/`,
                headers: { Authorization: 'Bearer page', 'X-Tenant': 'north' },
                logs: { headers: { authorization: 'Bearer logs' } },
                traces: {},
                metrics: { fiberMetrics: false },
                resourceDetectors: [
                    {
                        detect: () => {
                            throw new Error('blocked by policy');
                        },
                    },
                    { detect: () => ({ attributes: { 'browser.platform.version': version.promise } }) },
                ],
            });
            const sent = yield* Effect.gen(function* () {
                yield* Effect.logInfo('cart opened');
                yield* Effect.withSpan(Effect.void, 'checkout');
                yield* Metric.update(Metric.counter('browser.clicks'), 1);
                yield* become('hidden');
                return yield* arrived(page, 'v1/logs', 'v1/traces', 'v1/metrics');
            }).pipe(Effect.provide(telemetry));
            const requests = Array.groupBy(sent, Struct.get('path'));
            assert.deepStrictEqual(
                Record.map(requests, (each) => ({
                    headers: Array.dedupe(each.map(Struct.get('headers'))),
                    texts: ['cart opened', 'checkout', 'browser.clicks'].filter((text) => each.some(({ body }) => body.includes(text))),
                    detected: each.every(({ body }) => body.includes(detected)),
                })),
                { 'v1/logs': { headers: [{ authorization: 'Bearer logs', 'x-tenant': 'north' }], texts: ['cart opened'], detected: true }, 'v1/traces': { headers: [{ authorization: 'Bearer page', 'x-tenant': 'north' }], texts: ['checkout'], detected: true }, 'v1/metrics': { headers: [{ authorization: 'Bearer page', 'x-tenant': 'north' }], texts: ['browser.clicks'], detected: true } },
            );
        },
        Effect.provideService(Metric.MetricRegistry, new Map()),
    ),
);

it.live(
    'sends nothing recorded before consent or after it is withdrawn',
    Effect.fnUntraced(
        function* () {
            const page = SecureRandom.uuidV7Unsafe();
            const record = Effect.fnUntraced(function* (moment: string) {
                yield* Effect.logInfo(`log ${moment}`);
                yield* Effect.withSpan(Effect.void, `span ${moment}`);
                yield* Metric.update(Metric.counter(`metric ${moment}`), 1);
                yield* OtlpExporter.Flusher.use(({ flush }) => flush);
                return yield* received(page);
            });
            const [before, after] = yield* Effect.gen(function* () {
                const telemetry = yield* BrowserTelemetry;
                const unsent = yield* record('before');
                yield* telemetry.enable;
                yield* record('during');
                yield* telemetry.disable;
                return [unsent, yield* record('after')] as const;
            }).pipe(Effect.provide(configured({ consent: false, baseUrl: `/otlp/${page}`, logs: {}, traces: {}, metrics: { fiberMetrics: false } })));
            assert.deepStrictEqual(before, []);
            assert.deepStrictEqual(
                Record.fromIterableWith(['before', 'during', 'after'], (moment) => [moment, ['log', 'span', 'metric'].filter((kind) => after.some(({ body }) => body.includes(`${kind} ${moment}`)))]),
                { before: ['metric'], during: ['log', 'span', 'metric'], after: [] },
            );
        },
        Effect.provideService(Metric.MetricRegistry, new Map()),
    ),
);

it.effect(
    'registers its providers for the time of its scope and leaves those another library set',
    Effect.fnUntraced(function* () {
        const { logs: own } = yield* recorded();
        const fields = ['x-shop-trace'];
        const propagator: TextMapPropagator = { inject: Function.constVoid, extract: Function.identity, fields: () => fields };
        const signals = { setGlobals: true, logs: own, traces: { url: '/otlp/closed/v1/traces', processors: [new NoopSpanProcessor()], propagators: [propagator] } };
        const read = Effect.sync(() => [logs.getLoggerProvider() instanceof LoggerProvider, trace.getTracer('shop').startSpan('view').isRecording(), propagation.fields()]);
        const before = yield* read;
        assert.deepStrictEqual(yield* Effect.andThen(installed(signals), read).pipe(Effect.scoped), [true, true, fields]);
        assert.deepStrictEqual(yield* read, before);
        const earlier = new LoggerProvider();
        yield* Effect.acquireRelease(
            Effect.sync(() => {
                logs.setGlobalLoggerProvider(earlier);
                trace.setGlobalTracerProvider(new TracerProvider());
            }),
            () => Effect.sync(() => [logs, trace, context].forEach((api) => api.disable())),
        );
        const diagnostics = yield* diagnosed;
        yield* installed(signals).pipe(Effect.scoped);
        assert.strictEqual(logs.getLoggerProvider(), earlier);
        assert.lengthOf(yield* Queue.clear(diagnostics), 2);
        assert.deepStrictEqual(propagation.fields(), []);
    }),
);

it.effect(
    'leaves a provider that replaced its own in place',
    Effect.fnUntraced(function* () {
        const { logs: own } = yield* recorded();
        const later = new LoggerProvider();
        yield* installed({ setGlobals: true, logs: own }).pipe(
            Effect.andThen(
                Effect.sync(() => {
                    logs.disable();
                    logs.setGlobalLoggerProvider(later);
                }),
            ),
            Effect.scoped,
        );
        assert.strictEqual(logs.getLoggerProvider(), later);
        logs.disable();
    }),
);

it.effect.each([
    { processor: 'shuts down at the deadline', shutdown: (stopped: Promise<void>) => stopped, warnings: [] },
    { processor: 'never shuts down', shutdown: () => Promise.withResolvers<void>().promise, warnings: ['browser logs telemetry shutdown timed out'] },
    { processor: 'refuses to shut down', shutdown: () => Promise.reject(new Error('export closed')), warnings: ['browser logs telemetry shutdown failed'] },
])(
    'closes with $warnings when a processor $processor',
    Effect.fnUntraced(function* ({ shutdown, warnings }) {
        const logged = yield* Queue.unbounded<string>();
        const stopped = Promise.withResolvers<void>();
        const processor: LogRecordProcessor = { onEmit: Function.constVoid, forceFlush: () => Promise.resolve(), shutdown: () => shutdown(stopped.promise) };
        const scope = yield* Scope.make();
        yield* installed({ logs: { url: '/otlp/closed/v1/logs', processors: [processor] }, shutdownTimeout: '3 seconds' }).pipe(Scope.provide(scope), Effect.provide(Logger.layer([Logger.make(({ message }) => Queue.offerUnsafe(logged, Formatter.format(message)))])));
        const closing = yield* Scope.close(scope, Exit.void).pipe(Effect.forkChild({ startImmediately: true }));
        yield* TestClock.adjust('2999 millis');
        stopped.resolve();
        yield* Effect.promise(() => stopped.promise);
        yield* TestClock.adjust('1 millis');
        yield* Fiber.join(closing);
        assert.deepStrictEqual(
            (yield* Queue.clear(logged)).map((line) => warnings.find((warning) => line.includes(warning)) ?? line),
            warnings,
        );
    }),
);

it.effect(
    'tells the session of the page while instrumentation is on',
    Effect.fnUntraced(function* () {
        const session = { store: { get: () => Promise.resolve({ id: 'returning', startTimestamp: 0 }), save: () => Promise.resolve() } };
        const telemetry = yield* installed({ consent: false, session }).pipe(Effect.map(Context.get(BrowserTelemetry)));
        assert.deepStrictEqual(yield* telemetry.sessionId, Option.none());
        yield* telemetry.enable;
        assert.deepStrictEqual(yield* telemetry.sessionId, Option.some('returning'));
        yield* telemetry.disable;
        assert.deepStrictEqual(yield* telemetry.sessionId, Option.none());
    }),
);
