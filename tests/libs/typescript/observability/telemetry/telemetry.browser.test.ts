import { assert, it } from '@effect/vitest';
import { context, DiagLogLevel, diag, logs, propagation, type TextMapPropagator, trace } from '@opentelemetry/api';
import type { Instrumentation } from '@opentelemetry/browser-api';
import { ErrorsInstrumentation } from '@opentelemetry/browser-instrumentation/experimental/errors';
import { startLogsSdk } from '@opentelemetry/browser-sdk/logs';
import { LoggerProvider, type LogRecordProcessor } from '@opentelemetry/sdk-logs';
import { NoopSpanProcessor, TracerProvider } from '@opentelemetry/sdk-trace';
import { BrowserTelemetry } from '@rasm/telemetry/telemetry.browser';
import { Array, Context, Duration, Effect, Exit, Fiber, Formatter, Function, Layer, Logger, Metric, Option, Queue, Record, References, Schedule, Schema, Scope, Struct, flow } from 'effect';
import { SecureRandom } from 'effect/crypto';
import { FetchHttpClient, HttpClient, HttpClientResponse } from 'effect/http';
import { OtlpExporter } from 'effect/observability';
import { TestClock } from 'effect/testing';
import { vi } from 'vitest';

vi.mock(import('@opentelemetry/browser-sdk/logs'), { spy: true });
vi.mock(import('@opentelemetry/browser-instrumentation/experimental/errors'), { spy: true });

// --- [TYPES] ---------------------------------------------------------------------------

const Received = Schema.Array(Schema.Struct({ path: Schema.String, headers: Schema.Struct({ authorization: Schema.optionalKey(Schema.String), 'x-tenant': Schema.optionalKey(Schema.String) }), body: Schema.String, counts: Schema.Array(Schema.Struct({ name: Schema.String, value: Schema.Finite })) }));

// --- [FIXTURES] ------------------------------------------------------------------------

const received = (page: string) => HttpClient.get(`/otlp/${page}`).pipe(Effect.flatMap(HttpClientResponse.schemaBodyJson(Received)), Effect.provide(FetchHttpClient.layer));

const arrived = (page: string, ...paths: readonly string[]) => Effect.repeat(received(page), { until: (requests) => paths.every((path) => requests.some((request) => request.path === path)), schedule: Schedule.spaced('20 millis') });

const become = (visibility: DocumentVisibilityState) =>
    Effect.sync(() => {
        vi.spyOn(document, 'visibilityState', 'get').mockReturnValue(visibility);
        document.dispatchEvent(new Event('visibilitychange'));
    });

const makeRecorders = Effect.fnUntraced(function* () {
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
        const { calls, instrumentation, logs: ownLogs } = yield* makeRecorders();
        const refusedOptions = yield* Queue.unbounded<readonly unknown[]>();
        const collector = { baseUrl: 'file:///tmp/logs', logs: { url: 'mailto:collector@shop.test' } };
        const options = {
            extraInstrumentations: [instrumentation],
            loggers: [
                Logger.make(({ fiber }) => {
                    const { option, url } = fiber.getRef(References.CurrentLogAnnotations);
                    return Queue.offerUnsafe(refusedOptions, [option, url]);
                }),
            ],
        };
        yield* installed({ ...options, ...collector });
        assert.sameDeepMembers(yield* Queue.clear(refusedOptions), [
            ['baseUrl', collector.baseUrl],
            ['logs.url', collector.logs.url],
        ]);
        assert.deepStrictEqual([yield* Queue.clear(calls), yield* Queue.clear(diagnostics)], [[], []]);
        yield* installed({ ...options, logs: { ...ownLogs, ...collector.logs } });
        assert.deepStrictEqual([yield* Queue.clear(calls), yield* Queue.clear(diagnostics)], [['enable'], ['Export configuration URL is missing. Configured processors should handle LogRecord exports.']]);
    }),
);

it.effect(
    'switches instrumentation once for requests made at the same time',
    Effect.fnUntraced(function* () {
        const { calls, instrumentation, logs: ownLogs } = yield* makeRecorders();
        const telemetry = yield* installed({ consent: false, logs: ownLogs, extraInstrumentations: [instrumentation] }).pipe(Effect.map(Context.get(BrowserTelemetry)));
        yield* Effect.all([telemetry.enable, telemetry.enable, telemetry.enable], { concurrency: 'unbounded' });
        yield* Effect.all([telemetry.disable, telemetry.disable], { concurrency: 'unbounded' });
        assert.deepStrictEqual(yield* Queue.clear(calls), ['flush', 'enable', 'disable']);
    }),
);

it.effect(
    'flushes when the page becomes hidden and not when it becomes visible',
    Effect.fnUntraced(function* () {
        const { calls, logs: ownLogs } = yield* makeRecorders();
        yield* installed({ logs: ownLogs });
        yield* become('visible');
        yield* become('hidden');
        assert.strictEqual(yield* Queue.take(calls), 'flush');
        assert.deepStrictEqual(yield* Queue.clear(calls), []);
    }),
);

it.effect(
    'ends a flush at its limit where an exporter never answers',
    Effect.fnUntraced(function* () {
        const processor: LogRecordProcessor = { onEmit: Function.constVoid, forceFlush: () => Promise.withResolvers<void>().promise, shutdown: () => Promise.resolve() };
        const flusher = Context.get(yield* installed({ logs: { url: '/otlp/closed/v1/logs', processors: [processor] }, flushTimeout: '2 seconds' }), OtlpExporter.Flusher);
        const flushing = yield* Effect.forkChild(flusher.flush, { startImmediately: true });
        yield* TestClock.adjust('1999 millis');
        assert.isUndefined(flushing.pollUnsafe());
        yield* TestClock.adjust('1 millis');
        yield* Fiber.join(flushing);
    }),
);

it.effect(
    'says that a signal is off where its SDK holds another copy of the provider',
    Effect.fnUntraced(function* () {
        const { logs: ownLogs } = yield* makeRecorders();
        const logMessages = yield* Queue.unbounded<string>();
        vi.mocked(startLogsSdk).mockReturnValueOnce({ shutdown: () => Promise.resolve(), loggerProvider: { getLogger: (name) => new LoggerProvider().getLogger(name) } });
        yield* installed({ logs: ownLogs, loggers: [Logger.make(({ message }) => Queue.offerUnsafe(logMessages, Formatter.format(message)))] });
        assert.deepStrictEqual(yield* Queue.clear(logMessages), ['["browser logs telemetry started no provider, its export is off"]']);
    }),
);

it.effect(
    'shuts down with its scope and stays off afterwards',
    Effect.fnUntraced(function* () {
        const diagnostics = yield* diagnosed;
        const { calls, instrumentation, logs: ownLogs } = yield* makeRecorders();
        const scope = yield* Scope.make();
        const services = yield* installed({ logs: ownLogs, extraInstrumentations: [instrumentation] }).pipe(Scope.provide(scope));
        yield* Scope.close(scope, Exit.void);
        assert.deepStrictEqual(yield* Queue.clear(calls), ['enable', 'disable', 'shutdown']);
        yield* Effect.all([Context.get(services, BrowserTelemetry).enable, Context.get(services, OtlpExporter.Flusher).flush], { discard: true });
        assert.deepStrictEqual([yield* Queue.clear(calls), yield* Queue.clear(diagnostics)], [[], []]);
    }),
);

it.live(
    'sends the logs, spans and metrics of a page that becomes hidden, each with what a detector found after the page had started',
    Effect.fnUntraced(
        function* () {
            const page = SecureRandom.uuidV7Unsafe();
            const detected = '26.3.1';
            const version = Promise.withResolvers<string>();
            const telemetry = configured({
                baseUrl: `${location.origin.replace('//', '//reader:password@')}/otlp/${page}/`,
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
            const sentRequests = yield* Effect.gen(function* () {
                yield* Effect.logInfo('cart opened');
                yield* Effect.withSpan(Effect.void, 'checkout');
                yield* Metric.update(Metric.counter('browser.clicks'), 1);
                yield* become('hidden');
                yield* Effect.sync(() => version.resolve(detected));
                return yield* arrived(page, 'v1/logs', 'v1/traces', 'v1/metrics');
            }).pipe(Effect.provide(telemetry));
            const requests = Array.groupBy(sentRequests, Struct.get('path'));
            assert.deepStrictEqual(
                Record.map(requests, (each) => ({ headers: Array.dedupe(each.map(Struct.get('headers'))), texts: ['cart opened', 'checkout', 'browser.clicks'].filter((text) => each.some(({ body }) => body.includes(text))), detected: each.every(({ body }) => body.includes(detected)) })),
                {
                    'v1/logs': { headers: [{ authorization: 'Bearer logs', 'x-tenant': 'north' }], texts: ['cart opened'], detected: true },
                    'v1/traces': { headers: [{ authorization: 'Bearer page', 'x-tenant': 'north' }], texts: ['checkout'], detected: true },
                    'v1/metrics': { headers: [{ authorization: 'Bearer page', 'x-tenant': 'north' }], texts: ['browser.clicks'], detected: true },
                },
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
            });
            const flush = OtlpExporter.Flusher.use((flusher) => flusher.flush);
            const sentRequests = yield* Effect.gen(function* () {
                const telemetry = yield* BrowserTelemetry;
                yield* record('before');
                yield* telemetry.enable;
                yield* record('during');
                yield* flush;
                yield* telemetry.disable;
                yield* record('after');
                yield* flush;
                return yield* received(page);
            }).pipe(Effect.provide(configured({ consent: false, baseUrl: `/otlp/${page}`, logs: {}, traces: {}, metrics: { fiberMetrics: false } })));
            assert.deepStrictEqual(
                Record.fromIterableWith(['before', 'during', 'after'], (moment) => [
                    moment,
                    [...['log', 'span'].filter((kind) => sentRequests.some(({ body }) => body.includes(`${kind} ${moment}`))), ...sentRequests.flatMap(({ counts }) => counts).flatMap(({ name }) => (name === `metric ${moment}` ? ['metric'] : []))],
                ]),
                { before: [], during: ['log', 'span', 'metric'], after: [] },
            );
        },
        Effect.provideService(Metric.MetricRegistry, new Map()),
    ),
);

it.live(
    'sends what a page counted last although the page goes at once',
    Effect.fnUntraced(
        function* () {
            const page = SecureRandom.uuidV7Unsafe();
            const frame = yield* Effect.acquireRelease(
                Effect.sync(() => document.createElement('iframe')),
                (element) => Effect.sync(() => element.remove()),
            );
            document.body.append(frame);
            const view = yield* Effect.fromNullishOr(frame.contentWindow);
            const telemetry = configured({ baseUrl: `/otlp/${page}`, logs: false, metrics: { fiberMetrics: false } }).pipe(Layer.provide(Layer.succeed(FetchHttpClient.Fetch, view.fetch.bind(view))));
            yield* OtlpExporter.Flusher.use((flusher) => flusher.flush).pipe(
                Effect.andThen(Metric.update(Metric.counter('page.orders'), 3)),
                Effect.andThen(become('hidden')),
                Effect.andThen(Effect.sync(() => frame.remove())),
                Effect.andThen(Effect.repeat(received(page), { until: (requests) => requests.some(({ counts }) => counts.length > 0), schedule: Schedule.spaced('20 millis') })),
                Effect.map((requests) => assert.deepStrictEqual(requests.flatMap(Struct.get('counts')), [{ name: 'page.orders', value: 3 }])),
                Effect.provide(telemetry),
            );
        },
        Effect.provideService(Metric.MetricRegistry, new Map()),
    ),
);

it.live.each([
    { sanitizer: 'its default', sanitizeUrl: undefined, visibleParts: ['/orders'], removedParts: ['secret', 'fragment', 'reader:'] },
    { sanitizer: 'the page’s own', sanitizeUrl: (url: string) => url.replace(/\/orders/v, '/<page>'), visibleParts: ['/<page>', 'token=secret'], removedParts: ['/orders'] },
])(
    'cleans each address of the page by $sanitizer before it leaves',
    Effect.fnUntraced(function* ({ sanitizeUrl, visibleParts, removedParts }) {
        const page = SecureRandom.uuidV7Unsafe();
        const other = SecureRandom.uuidV7Unsafe();
        const visit = (address: string) => Effect.sync(() => history.pushState(null, '', address));
        yield* Effect.acquireRelease(
            Effect.sync(() => location.href),
            (address) => visit(address),
        );
        yield* visit('/orders?token=secret#fragment');
        const instrumentations = { webVitals: false, errors: false, documentLoad: false } as const;
        const sentRequests = yield* Effect.gen(function* () {
            yield* visit('/orders/1?token=secret#fragment');
            yield* HttpClient.get(`/otlp/${other}/orders?token=secret`).pipe(Effect.provide(FetchHttpClient.layer));
            yield* Effect.logInfo('order opened');
            yield* OtlpExporter.Flusher.use((flusher) => flusher.flush);
            return yield* arrived(page, 'v1/logs', 'v1/traces');
        }).pipe(Effect.provide(configured({ baseUrl: `/otlp/${page}`, logs: {}, traces: {}, document: {}, instrumentations, ...(sanitizeUrl && { sanitizeUrl }) })));
        const text = sentRequests.map(Struct.get('body')).join('\n');
        assert.deepStrictEqual({ visibleParts: visibleParts.filter((part) => text.includes(part)), removedParts: removedParts.filter((part) => text.includes(part)) }, { visibleParts, removedParts: [] });
        assert.isAtLeast(text.split('browser.navigation').length + text.split('url.full').length, 4);
    }),
);

it.effect(
    'names an uncaught error of the page by the reason it holds',
    Effect.fnUntraced(function* () {
        const { logs: ownLogs } = yield* makeRecorders();
        yield* installed({ logs: ownLogs, instrumentations: { webVitals: false, navigation: false } });
        const [config] = vi.mocked(ErrorsInstrumentation).mock.lastCall ?? [];
        assert.deepStrictEqual(config?.applyCustomAttributes?.('refused', { _tag: 'CheckoutError', reason: { _tag: 'Declined' } }), { 'error.type': 'Declined' });
    }),
);

it.live(
    'tells when a session starts and ends, naming the one before it, past a limit below zero',
    Effect.fnUntraced(function* () {
        const events = yield* Queue.unbounded<readonly unknown[]>();
        const ids = ['first', 'second'].values();
        const processor: LogRecordProcessor = {
            onEmit: ({ eventName, attributes }) => {
                Queue.offerUnsafe(events, [eventName, attributes['session.id'], attributes['session.previous_id']]);
            },
            forceFlush: () => Promise.resolve(),
            shutdown: () => Promise.resolve(),
        };
        const saved = yield* Queue.unbounded<number>();
        const store = {
            get: () => Promise.resolve(null),
            save: ({ startTimestamp }: { readonly startTimestamp: number }) => {
                Queue.offerUnsafe(saved, startTimestamp);
                return Promise.resolve();
            },
        };
        const session = { idGenerator: { generateSessionId: () => ids.next().value ?? 'later' }, store, maxDuration: Duration.seconds(-1), inactivityTimeout: '50 millis' } as const;
        yield* installed({ logs: { url: '/otlp/closed/v1/logs', processors: [processor] }, session });
        assert.deepStrictEqual(yield* Queue.takeN(events, 3), [
            ['session.start', 'first', undefined],
            ['session.end', 'first', undefined],
            ['session.start', 'second', 'first'],
        ]);
        const [first, second] = yield* Effect.all([Queue.take(saved), Queue.take(saved)]);
        assert.isAtLeast(second - first, 49);
    }),
);

it.effect(
    'registers its providers for the time of its scope and leaves those another library set',
    Effect.fnUntraced(function* () {
        const { logs: ownLogs } = yield* makeRecorders();
        const fields = ['x-shop-trace'];
        const propagator: TextMapPropagator = { inject: Function.constVoid, extract: Function.identity, fields: () => fields };
        const signals = { setGlobals: true, logs: ownLogs, traces: { url: '/otlp/closed/v1/traces', processors: [new NoopSpanProcessor()], propagators: [propagator] } };
        const read = Effect.sync(() => [logs.getLoggerProvider() instanceof LoggerProvider, trace.getTracer('shop').startSpan('view').isRecording(), propagation.fields()]);
        const initialProviders = yield* read;
        assert.deepStrictEqual(yield* Effect.andThen(installed(signals), read).pipe(Effect.scoped), [true, true, fields]);
        assert.deepStrictEqual(yield* read, initialProviders);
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
        const { logs: ownLogs } = yield* makeRecorders();
        const later = new LoggerProvider();
        yield* installed({ setGlobals: true, logs: ownLogs }).pipe(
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
        const logMessages = yield* Queue.unbounded<string>();
        const stopped = Promise.withResolvers<void>();
        const processor: LogRecordProcessor = { onEmit: Function.constVoid, forceFlush: () => Promise.resolve(), shutdown: () => shutdown(stopped.promise) };
        const scope = yield* Scope.make();
        yield* installed({ logs: { url: '/otlp/closed/v1/logs', processors: [processor] }, shutdownTimeout: '3 seconds' }).pipe(Scope.provide(scope), Effect.provide(Logger.layer([Logger.make(({ message }) => Queue.offerUnsafe(logMessages, Formatter.format(message)))])));
        const closing = yield* Scope.close(scope, Exit.void).pipe(Effect.forkChild({ startImmediately: true }));
        yield* TestClock.adjust('2999 millis');
        stopped.resolve();
        yield* Effect.promise(() => stopped.promise);
        yield* TestClock.adjust('1 millis');
        yield* Fiber.join(closing);
        assert.deepStrictEqual(
            (yield* Queue.clear(logMessages)).map((line) => warnings.find((warning) => line.includes(warning)) ?? line),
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
