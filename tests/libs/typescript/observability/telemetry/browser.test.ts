import { assert, it } from '@effect/vitest';
import { assertNone, assertSome } from '@effect/vitest/utils';
import { context, logs, propagation, type TextMapPropagator, trace } from '@opentelemetry/api';
import type { Instrumentation } from '@opentelemetry/browser-api';
import { LoggerProvider, type LogRecordProcessor } from '@opentelemetry/sdk-logs';
import { NoopSpanProcessor, TracerProvider } from '@opentelemetry/sdk-trace';
import { BrowserTelemetry } from '@rasm/telemetry/browser';
import { ConfigProvider, Context, Effect, Exit, Fiber, Formatter, Function, Layer, Logger, Metric, MutableRef, Queue, References, Scope } from 'effect';
import { HttpClient, HttpClientRequest, HttpClientResponse } from 'effect/http';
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
    return { calls, instrumentation, processor };
});

const installed = (options: Partial<Parameters<typeof BrowserTelemetry.layer>[0]>) =>
    BrowserTelemetry.layer({ resource: { serviceName: 'shop' }, sinks: [], setGlobals: false, session: false, document: false, instrumentations: false, traces: false, metrics: false, ...options }).pipe(Layer.build, Effect.map(Context.get(BrowserTelemetry)));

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
    'starts no signal for a collector address other than HTTP and names the address',
    Effect.fnUntraced(function* () {
        yield* opened();
        const { calls, instrumentation } = yield* recorded();
        const refused = yield* Queue.unbounded<unknown>();
        const collector = { baseUrl: 'file:///tmp/logs', logs: { url: 'mailto:collector@shop.test' } };
        yield* installed({ ...collector, extraInstrumentations: [instrumentation], sinks: [Logger.make(({ fiber }) => Queue.offerUnsafe(refused, fiber.getRef(References.CurrentLogAnnotations)['url']))] });
        assert.sameMembers(yield* Queue.clear(refused), [collector.baseUrl, collector.logs.url]);
        assert.deepStrictEqual(yield* Queue.clear(calls), []);
    }),
);

it.effect(
    'switches instrumentation once for requests made at the same time',
    Effect.fnUntraced(function* () {
        yield* opened();
        const { calls, instrumentation, processor } = yield* recorded();
        const telemetry = yield* installed({ enabled: false, logs: { processors: [processor] }, extraInstrumentations: [instrumentation] });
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
        const { calls, processor } = yield* recorded();
        yield* installed({ logs: { processors: [processor] } });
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
        const { calls, instrumentation, processor } = yield* recorded();
        const scope = yield* Scope.make();
        const telemetry = yield* installed({ logs: { processors: [processor] }, extraInstrumentations: [instrumentation] }).pipe(Scope.provide(scope));
        yield* Scope.close(scope, Exit.void);
        assert.deepStrictEqual(yield* Queue.clear(calls), ['enable', 'disable', 'shutdown']);
        yield* Effect.all([telemetry.enable, telemetry.flush], { discard: true });
        assert.deepStrictEqual(yield* Queue.clear(calls), []);
    }),
);

it.effect(
    'flushes OTLP protobuf metrics when the page becomes hidden',
    Effect.fnUntraced(
        function* () {
            const page = yield* opened(Function.constant('hidden'));
            const requests = yield* Queue.unbounded<Request>();
            const collector = HttpClient.make((request) =>
                HttpClientRequest.toWeb(request).pipe(
                    Effect.orDie,
                    Effect.flatMap((sent) => Queue.offer(requests, sent)),
                    Effect.as(HttpClientResponse.fromWeb(request, new Response())),
                ),
            );
            const metrics = { url: 'https://collector.test/v1/metrics', fiberMetrics: false };
            const clicks = Metric.counter('browser.clicks');
            yield* installed({ logs: false, metrics }).pipe(Effect.provideService(HttpClient.HttpClient, collector), Effect.provide(ConfigProvider.layer(ConfigProvider.fromEnvRecord({}))));
            yield* Metric.update(clicks, 1);
            page.dispatchEvent(new Event('visibilitychange'));
            const sent = yield* Queue.take(requests);
            const payload = new TextDecoder('latin1').decode(yield* Effect.promise(() => sent.bytes()));
            assert.deepStrictEqual([sent.method, sent.url, sent.headers.get('content-type')], ['POST', metrics.url, 'application/x-protobuf']);
            assert.isTrue(payload.includes(clicks.id));
        },
        Effect.provideService(Metric.MetricRegistry, new Map()),
    ),
);

it.effect(
    'registers its providers for the time of its scope and leaves those another library set',
    Effect.fnUntraced(function* () {
        yield* opened();
        const { processor } = yield* recorded();
        const fields = ['x-shop-trace'];
        const propagator: TextMapPropagator = { inject: Function.constVoid, extract: Function.identity, fields: () => fields };
        const signals = { setGlobals: true, logs: { processors: [processor] }, traces: { processors: [new NoopSpanProcessor()], propagators: [propagator] } };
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
        yield* installed(signals).pipe(Effect.scoped);
        assert.strictEqual(logs.getLoggerProvider(), earlier);
        assert.deepStrictEqual(propagation.fields(), []);
    }),
);

it.effect(
    'leaves a provider that replaced its own in place',
    Effect.fnUntraced(function* () {
        yield* opened();
        const { processor } = yield* recorded();
        const later = new LoggerProvider();
        yield* installed({ setGlobals: true, logs: { processors: [processor] } }).pipe(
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
        const closing = yield* installed({ logs: { processors: [processor] }, shutdownTimeout: '3 seconds' }).pipe(Effect.scoped, Effect.provide(Logger.layer([Logger.make(({ message }) => Queue.offerUnsafe(logged, Formatter.format(message)))])), Effect.forkChild({ startImmediately: true }));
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
