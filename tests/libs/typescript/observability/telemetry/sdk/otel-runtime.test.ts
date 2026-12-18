import { assert, it } from '@effect/vitest';
import { metrics } from '@opentelemetry/api';
import { AggregationTemporality, InMemoryMetricExporter, MeterProvider, PeriodicExportingMetricReader } from '@opentelemetry/sdk-metrics';
import { NodeTelemetry } from '@rasm/telemetry/sdk/node';
import { Deferred, Effect, Exit, Fiber, Function, Layer, Logger, Queue, Scope } from 'effect';
import { TestClock } from 'effect/testing';

// --- [OPERATIONS] ----------------------------------------------------------------------

const telemetry = Layer.suspend(() => NodeTelemetry.layer({ resource: { serviceName: 'ingest' }, sinks: [], sdk: { metricReaders: [new PeriodicExportingMetricReader({ exporter: new InMemoryMetricExporter(AggregationTemporality.CUMULATIVE) })], spanProcessors: [], logRecordProcessors: [] } }));

const registered = Effect.acquireRelease(
    Effect.sync(() => {
        const provider = new MeterProvider();
        metrics.setGlobalMeterProvider(provider);
        return provider;
    }),
    (provider) => Effect.sync(() => metrics.disable()).pipe(Effect.andThen(Effect.promise(() => provider.shutdown()))),
);

const stopping = Effect.fnUntraced(function* (shutdown: () => Promise<void>) {
    const levels = yield* Queue.unbounded<string>();
    yield* Effect.void.pipe(
        Effect.provide(
            NodeTelemetry.layer({ resource: { serviceName: 'ingest' }, sinks: [], sdk: { metricReaders: [], spanProcessors: [], logRecordProcessors: [{ onEmit: Function.constVoid, forceFlush: () => Promise.resolve(), shutdown }] }, shutdownTimeout: '3 seconds' }).pipe(
                Layer.provide(Logger.layer([Logger.make(({ logLevel }) => Queue.offerUnsafe(levels, logLevel))])),
            ),
        ),
    );
    return yield* Queue.clear(levels);
});

// --- [COMPOSITION] ---------------------------------------------------------------------

it.effect(
    'registers its meter provider for the time of its scope',
    Effect.fnUntraced(function* () {
        const before = metrics.getMeterProvider();
        const during = yield* Effect.sync(() => metrics.getMeterProvider()).pipe(Effect.provide(telemetry));
        assert.instanceOf(during, MeterProvider);
        assert.strictEqual(metrics.getMeterProvider(), before);
    }),
);

it.effect(
    'leaves a meter provider registered before it in place',
    Effect.fnUntraced(function* () {
        const earlier = yield* registered;
        yield* Effect.void.pipe(Effect.provide(telemetry));
        assert.strictEqual(metrics.getMeterProvider(), earlier);
    }),
);

it.effect(
    'leaves a meter provider that replaced its own in place',
    Effect.fnUntraced(function* () {
        const scope = yield* Scope.make();
        yield* Layer.buildWithScope(telemetry, scope);
        metrics.disable();
        const later = yield* registered;
        yield* Scope.close(scope, Exit.void);
        assert.strictEqual(metrics.getMeterProvider(), later);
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
        assert.deepStrictEqual(yield* Fiber.join(stops), ['Warn']);
    }),
);

it.effect(
    'closes with a warning when a processor refuses to shut down',
    Effect.fnUntraced(function* () {
        assert.deepStrictEqual(yield* stopping(() => Promise.reject(new Error('export closed'))), ['Warn']);
    }),
);
