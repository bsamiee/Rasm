import { assert, it } from '@effect/vitest';
import { assertNone } from '@effect/vitest/utils';
import type { Instrumentation } from '@opentelemetry/browser-api';
import type { LogRecordProcessor } from '@opentelemetry/sdk-logs';
import { BrowserTelemetry } from '@rasm/telemetry/sdk/browser';
import { ConfigProvider, Context, Effect, Exit, Function, Logger, Metric, MutableRef, Queue, References, Scope } from 'effect';
import { HttpClient, HttpClientRequest, HttpClientResponse } from 'effect/http';
import { vi } from 'vitest';

// --- [MODELS] --------------------------------------------------------------------------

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

// --- [OPERATIONS] ----------------------------------------------------------------------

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

const installed = (options: Partial<Parameters<typeof BrowserTelemetry.install>[0]>) =>
    BrowserTelemetry.install({ resource: { serviceName: 'shop' }, sinks: [], setGlobals: false, session: false, document: false, instrumentations: false, traces: false, metrics: false, ...options }).pipe(Effect.map(Context.get(BrowserTelemetry)));

// --- [COMPOSITION] ---------------------------------------------------------------------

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
