import { layerTest } from '@effect/platform-node/NodeHttpServer';
import { assert, it } from '@effect/vitest';
import { assertNone, assertSome } from '@effect/vitest/utils';
import { context, DiagLogLevel, diag, logs, propagation, type TextMapPropagator, trace } from '@opentelemetry/api';
import type { Instrumentation } from '@opentelemetry/browser-api';
import { LoggerProvider, type LogRecordProcessor } from '@opentelemetry/sdk-logs';
import { NoopSpanProcessor, TracerProvider } from '@opentelemetry/sdk-trace';
import { BrowserTelemetry } from '@rasm/telemetry/browser';
import { ConfigProvider, Context, Effect, Exit, Fiber, Formatter, Function, Layer, Logger, Metric, MutableRef, Queue, References, Scope, flow } from 'effect';
import { type Headers, HttpServer, HttpServerRequest, HttpServerResponse } from 'effect/http';
import { TestClock } from 'effect/testing';
import { vi } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

class Page extends EventTarget {
    readonly baseURI = 'https://shop.test/app/';
    readonly #visibility: () => DocumentVisibilityState;

    constructor(visibility: () => DocumentVisibilityState) {
        super();
        this.#visibility = visibility;
    }

    get visibilityState(): DocumentVisibilityState {
        return this.#visibility();
    }
}

const opened = (visibility: () => DocumentVisibilityState = Function.constant('visible')) =>
    Effect.sync(() => {
        const page = new Page(visibility);
        vi.stubGlobal('document', page);
        return page;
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
    return { calls, instrumentation, logs: { url: 'https://collector.test/v1/logs', processors: [processor] } };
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

const configured = (options: Partial<Parameters<typeof BrowserTelemetry.layer>[0]>) => BrowserTelemetry.layer({ resource: { serviceName: 'shop' }, sinks: [], setGlobals: false, session: false, document: false, instrumentations: false, traces: false, metrics: false, ...options });

const installed = flow(configured, Layer.build, Effect.map(Context.get(BrowserTelemetry)));

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'leaves instrumentation off where there is no document',
    Effect.fnUntraced(function* () {
        const { calls, instrumentation } = yield* recorded();
        const telemetry = yield* installed({ baseUrl: 'https://collector.test', extraInstrumentations: [instrumentation] });
        yield* Effect.all([telemetry.enable, telemetry.flush, telemetry.disable], { discard: true });
        assertNone(yield* telemetry.sessionId);
        assert.deepStrictEqual(yield* Queue.clear(calls), []);
    }),
);

it.effect(
    'names a collector address other than HTTP and starts no signal without a processor of the page',
    Effect.fnUntraced(function* () {
        yield* opened();
        const diagnostics = yield* diagnosed;
        const { calls, instrumentation, logs: own } = yield* recorded();
        const refused = yield* Queue.unbounded<unknown>();
        const collector = { baseUrl: 'file:///tmp/logs', logs: { url: 'mailto:collector@shop.test' } };
        const options = { extraInstrumentations: [instrumentation], sinks: [Logger.make(({ fiber }) => Queue.offerUnsafe(refused, fiber.getRef(References.CurrentLogAnnotations)['url']))] };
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
        yield* opened();
        const { calls, instrumentation, logs: own } = yield* recorded();
        const telemetry = yield* installed({ enabled: false, logs: own, extraInstrumentations: [instrumentation] });
        yield* Effect.all([telemetry.enable, telemetry.enable, telemetry.enable], { concurrency: 'unbounded' });
        yield* Effect.all([telemetry.disable, telemetry.disable], { concurrency: 'unbounded' });
        assert.deepStrictEqual(yield* Queue.clear(calls), ['enable', 'disable']);
    }),
);

it.effect(
    'flushes when the page becomes hidden and not when it becomes visible',
    Effect.fnUntraced(function* () {
        const [visibility, reads] = yield* Effect.all([Effect.sync(() => MutableRef.make<DocumentVisibilityState>('visible')), Queue.unbounded<DocumentVisibilityState>()]);
        const page = yield* opened(() => {
            const state = MutableRef.get(visibility);
            Queue.offerUnsafe(reads, state);
            return state;
        });
        const { calls, logs: own } = yield* recorded();
        yield* installed({ logs: own });
        page.dispatchEvent(new Event('visibilitychange'));
        assert.strictEqual(yield* Queue.take(reads), 'visible');
        MutableRef.set(visibility, 'hidden');
        page.dispatchEvent(new Event('visibilitychange'));
        assert.strictEqual(yield* Queue.take(reads), 'hidden');
        assert.strictEqual(yield* Queue.take(calls), 'flush');
        assert.deepStrictEqual(yield* Queue.clear(calls), []);
    }),
);

it.effect(
    'shuts down with its scope and stays off afterwards',
    Effect.fnUntraced(function* () {
        yield* opened();
        const diagnostics = yield* diagnosed;
        const { calls, instrumentation, logs: own } = yield* recorded();
        const scope = yield* Scope.make();
        const telemetry = yield* installed({ logs: own, extraInstrumentations: [instrumentation] }).pipe(Scope.provide(scope));
        yield* Scope.close(scope, Exit.void);
        assert.deepStrictEqual(yield* Queue.clear(calls), ['enable', 'disable', 'shutdown']);
        yield* Effect.all([telemetry.enable, telemetry.flush], { discard: true });
        assert.deepStrictEqual([yield* Queue.clear(calls), yield* Queue.clear(diagnostics)], [[], []]);
    }),
);

it.live(
    'sends the logs, spans and metrics of a page that becomes hidden to its collector, each with what a detector found',
    Effect.fnUntraced(
        function* () {
            const page = yield* opened(Function.constant('hidden'));
            const server = Context.get(yield* Layer.build(layerTest), HttpServer.HttpServer);
            const requests = yield* Queue.unbounded<{ readonly url: string; readonly headers: Headers.Headers; readonly body: string }>();
            yield* HttpServer.serveEffect(
                Effect.gen(function* () {
                    const { url, headers, text } = yield* HttpServerRequest.HttpServerRequest;
                    yield* Queue.offer(requests, { url, headers, body: yield* text });
                    return HttpServerResponse.empty({ status: 200 });
                }),
            ).pipe(Effect.provideService(HttpServer.HttpServer, server));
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
                baseUrl: `${HttpServer.formatAddress(server.address)}/otlp/`,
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
                page.dispatchEvent(new Event('visibilitychange'));
                return yield* Queue.takeN(requests, 3);
            }).pipe(Effect.provide(telemetry));
            assert.sameDeepMembers(
                sent.map(({ url, headers, body }) => [url, headers['authorization'], headers['x-tenant'], ...['cart opened', 'checkout', 'browser.clicks', detected].filter((text) => body.includes(text))]),
                [
                    ['/otlp/v1/logs', 'Bearer logs', 'north', 'cart opened', detected],
                    ['/otlp/v1/traces', 'Bearer page', 'north', 'checkout', detected],
                    ['/otlp/v1/metrics', 'Bearer page', 'north', 'browser.clicks', detected],
                ],
            );
        },
        Effect.provideService(Metric.MetricRegistry, new Map()),
        Effect.provide(ConfigProvider.layer(ConfigProvider.fromEnvRecord({}))),
    ),
);

it.effect(
    'registers its providers for the time of its scope and leaves those another library set',
    Effect.fnUntraced(function* () {
        yield* opened();
        const { logs: own } = yield* recorded();
        const fields = ['x-shop-trace'];
        const propagator: TextMapPropagator = { inject: Function.constVoid, extract: Function.identity, fields: () => fields };
        const signals = { setGlobals: true, logs: own, traces: { url: 'https://collector.test/v1/traces', processors: [new NoopSpanProcessor()], propagators: [propagator] } };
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
        assert.deepStrictEqual(
            (yield* Queue.clear(diagnostics)).map((line) => /duplicate registration of API: (?<api>\w+)/v.exec(line)?.groups?.['api']),
            ['logs', 'trace'],
        );
        assert.deepStrictEqual(propagation.fields(), []);
    }),
);

it.effect(
    'leaves a provider that replaced its own in place',
    Effect.fnUntraced(function* () {
        yield* opened();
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
        yield* opened();
        const logged = yield* Queue.unbounded<string>();
        const stopped = Promise.withResolvers<void>();
        const processor: LogRecordProcessor = { onEmit: Function.constVoid, forceFlush: () => Promise.resolve(), shutdown: () => shutdown(stopped.promise) };
        const closing = yield* installed({ logs: { url: 'https://collector.test/v1/logs', processors: [processor] }, shutdownTimeout: '3 seconds' }).pipe(
            Effect.scoped,
            Effect.provide(Logger.layer([Logger.make(({ message }) => Queue.offerUnsafe(logged, Formatter.format(message)))])),
            Effect.forkChild({ startImmediately: true }),
        );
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
        yield* opened();
        const session = { store: { get: () => Promise.resolve({ id: 'returning', startTimestamp: 0 }), save: () => Promise.resolve() } };
        const telemetry = yield* installed({ enabled: false, session });
        assertNone(yield* telemetry.sessionId);
        yield* telemetry.enable;
        assertSome(yield* telemetry.sessionId, 'returning');
        yield* telemetry.disable;
        assertNone(yield* telemetry.sessionId);
    }),
);
