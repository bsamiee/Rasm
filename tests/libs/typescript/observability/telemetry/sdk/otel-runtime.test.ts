import { assert, it } from '@effect/vitest';
import { logs } from '@opentelemetry/api';
import { LoggerProvider } from '@opentelemetry/sdk-logs';
import { BrowserTelemetry } from '@rasm/telemetry/sdk/browser';
import { Array, Deferred, Effect, Exit, Fiber, Function, Layer, Logger, Queue, Scope } from 'effect';
import { TestClock } from 'effect/testing';
import { vi } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const configure = (shutdown: () => Promise<void> = () => Promise.resolve()) =>
    Layer.effectContext(
        Effect.suspend(() => {
            vi.stubGlobal('document', Object.assign(new EventTarget(), { baseURI: 'https://shop.test/' }));
            return BrowserTelemetry.install({ resource: { serviceName: 'shop' }, sinks: [], session: false, document: false, instrumentations: false, traces: false, metrics: false, logs: { processors: [{ onEmit: Function.constVoid, forceFlush: () => Promise.resolve(), shutdown }] }, shutdownTimeout: '3 seconds' });
        }),
    );
const telemetry = Layer.suspend(configure);

const registered = Effect.acquireRelease(
    Effect.sync(() => {
        const provider = new LoggerProvider();
        logs.setGlobalLoggerProvider(provider);
        return provider;
    }),
    (provider) => Effect.sync(() => logs.disable()).pipe(Effect.andThen(Effect.promise(() => provider.shutdown()))),
);

const stopping = Effect.fnUntraced(function* (shutdown: () => Promise<void>) {
    const warnings = yield* Queue.unbounded<unknown>();
    yield* Effect.void.pipe(Effect.provide(configure(shutdown).pipe(Layer.provide(Logger.layer([Logger.make(({ logLevel, message }) => Queue.offerUnsafe(warnings, [logLevel, Array.ensure(message)[0]]))])))));
    return yield* Queue.clear(warnings);
});

// --- [TESTS] ---------------------------------------------------------------------------

it.effect(
    'registers its logger provider for the time of its scope',
    Effect.fnUntraced(function* () {
        const before = logs.getLoggerProvider().constructor;
        const during = yield* Effect.sync(() => logs.getLoggerProvider()).pipe(Effect.provide(telemetry));
        assert.instanceOf(during, LoggerProvider);
        assert.strictEqual(logs.getLoggerProvider().constructor, before);
    }),
);

it.effect(
    'leaves a logger provider registered before it in place',
    Effect.fnUntraced(function* () {
        const earlier = yield* registered;
        yield* Effect.void.pipe(Effect.provide(telemetry));
        assert.strictEqual(logs.getLoggerProvider(), earlier);
    }),
);

it.effect(
    'leaves a logger provider that replaced its own in place',
    Effect.fnUntraced(function* () {
        const scope = yield* Scope.make();
        yield* Layer.buildWithScope(telemetry, scope);
        logs.disable();
        const later = yield* registered;
        yield* Scope.close(scope, Exit.void);
        assert.strictEqual(logs.getLoggerProvider(), later);
    }),
);

it.effect(
    'waits for a processor to shut down until the deadline',
    Effect.fnUntraced(function* () {
        const started = yield* Deferred.make<void>();
        const stopped = Promise.withResolvers<void>();
        const stops = yield* Effect.forkChild(
            stopping(() => {
                Deferred.doneUnsafe(started, Effect.void);
                return stopped.promise;
            }),
        );
        yield* Deferred.await(started);
        yield* TestClock.adjust('2999 millis');
        assert.isUndefined(stops.pollUnsafe());
        stopped.resolve();
        assert.deepStrictEqual(yield* Fiber.join(stops), []);
    }),
);

it.effect(
    'closes with a warning when a processor is not shut down at the deadline',
    Effect.fnUntraced(function* () {
        const started = yield* Deferred.make<void>();
        const stops = yield* Effect.forkChild(
            stopping(() => {
                Deferred.doneUnsafe(started, Effect.void);
                return Promise.withResolvers<void>().promise;
            }),
        );
        yield* Deferred.await(started);
        yield* TestClock.adjust('3 seconds');
        assert.deepStrictEqual(yield* Fiber.join(stops), [['Warn', 'browser logs telemetry shutdown timed out']]);
    }),
);

it.effect(
    'closes with a warning when a processor refuses to shut down',
    Effect.fnUntraced(function* () {
        assert.deepStrictEqual(yield* stopping(() => Promise.reject(new Error('export closed'))), [['Warn', 'browser logs telemetry shutdown failed']]);
    }),
);
