import { describe, expect, it } from '@effect/vitest';
import { metrics } from '@opentelemetry/api';
import type { LogRecordProcessor } from '@opentelemetry/sdk-logs';
import { MeterProvider } from '@opentelemetry/sdk-metrics';
import { NodeTelemetry } from '@rasm/telemetry/sdk/node';
import { Deferred, type Duration, Effect, Fiber, Function, Layer, Logger } from 'effect';
import { TestClock } from 'effect/testing';
import { vi } from 'vitest';
import { Reader } from '#/reader';

// --- [OPERATIONS] ----------------------------------------------------------------------

const provider = Effect.acquireRelease(
    Effect.sync(() => new MeterProvider()),
    (meter) => Effect.promise(() => meter.shutdown()),
);

const withGlobal = Effect.acquireRelease(
    Effect.sync(() => {
        const previous = metrics.getMeterProvider();
        metrics.disable();
        return { previous, registered: previous !== metrics.getMeterProvider() };
    }),
    ({ previous, registered }) => Effect.sync(() => metrics.disable()).pipe(Effect.andThen(Effect.sync(() => metrics.setGlobalMeterProvider(previous)).pipe(Effect.when(Effect.succeed(registered))))),
);

const telemetry = () =>
    NodeTelemetry.layer({
        resource: { serviceName: 'ownership-fixture' },
        sinks: [],
        sdk: { metricReaders: [new Reader()], spanProcessors: [], logRecordProcessors: [] },
    });

const shuttingDown = (shutdown: LogRecordProcessor['shutdown'], timeout: Duration.Input, warn: (entry: Logger.Options<unknown>) => void) =>
    NodeTelemetry.layer({
        resource: { serviceName: 'shutdown-fixture' },
        sinks: [],
        sdk: {
            metricReaders: [],
            spanProcessors: [],
            logRecordProcessors: [{ onEmit: Function.constVoid, forceFlush: () => Promise.resolve(), shutdown }],
        },
        shutdownTimeout: timeout,
    }).pipe(Layer.provide(Logger.layer([Logger.make(warn)])));

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('SDK runtime ownership', () => {
    it.effect('releases only a provider installed by its own SDK launch', () =>
        Effect.gen(function* () {
            yield* withGlobal;
            const baseline = metrics.getMeterProvider();
            const active = yield* Effect.scoped(
                Effect.gen(function* () {
                    yield* Layer.build(telemetry());
                    return metrics.getMeterProvider();
                }),
            );

            expect(active).toBeInstanceOf(MeterProvider);
            expect(active).not.toBe(baseline);
            expect(metrics.getMeterProvider()).toBe(baseline);
        }),
    );

    it.effect('preserves a pre-existing global provider when startup did not register one', () =>
        Effect.gen(function* () {
            yield* withGlobal;
            const current = yield* provider;

            expect(metrics.setGlobalMeterProvider(current)).toBe(true);

            yield* Effect.void.pipe(Effect.provide(telemetry()));

            expect(metrics.getMeterProvider()).toBe(current);
        }),
    );

    it.effect('does not clobber a provider which replaced its SDK before release', () =>
        Effect.gen(function* () {
            yield* withGlobal;
            const later = yield* provider;
            yield* Effect.scoped(
                Effect.gen(function* () {
                    yield* Layer.build(telemetry());

                    expect(metrics.getMeterProvider()).toBeInstanceOf(MeterProvider);

                    metrics.disable();

                    expect(metrics.setGlobalMeterProvider(later)).toBe(true);
                }),
            );

            expect(metrics.getMeterProvider()).toBe(later);
        }),
    );

    it.effect('waits for successful shutdown and does not emit a warning', () =>
        Effect.gen(function* () {
            const start = yield* Deferred.make<undefined>();
            const finish = yield* Deferred.make<undefined>();
            yield* Effect.addFinalizer(() => Deferred.succeed(finish, undefined));
            const run = Effect.runPromiseWith(yield* Effect.context<never>());
            const shutdown = vi.fn<() => Promise<void>>(() => run(start.pipe(Deferred.succeed(undefined), Effect.andThen(Deferred.await(finish)))));
            const warn = vi.fn<(entry: Logger.Options<unknown>) => void>();
            const fiber = yield* Effect.forkChild(Effect.void.pipe(Effect.provide(shuttingDown(shutdown, '5 seconds', warn))));
            yield* Deferred.await(start);

            expect(fiber.pollUnsafe()).toBeUndefined();

            yield* Deferred.succeed(finish, undefined);
            yield* Fiber.join(fiber);

            expect(shutdown).toHaveBeenCalledOnce();
            expect(warn.mock.calls.filter(([entry]) => entry.logLevel === 'Warn')).toStrictEqual([]);
        }),
    );

    it.effect('returns after the shutdown deadline even if the SDK promise is pending', () =>
        Effect.gen(function* () {
            const start = yield* Deferred.make<undefined>();
            const finish = yield* Deferred.make<undefined>();
            const run = Effect.runPromiseWith(yield* Effect.context<never>());
            const shutdown = vi.fn<() => Promise<void>>(() => run(start.pipe(Deferred.succeed(undefined), Effect.andThen(Deferred.await(finish)))));
            yield* Effect.addFinalizer(() => Deferred.succeed(finish, undefined));
            const warn = vi.fn<(entry: Logger.Options<unknown>) => void>();
            const fiber = yield* Effect.forkChild(Effect.void.pipe(Effect.provide(shuttingDown(shutdown, '3 seconds', warn))));
            yield* Deferred.await(start);
            yield* TestClock.adjust('2999 millis');

            expect(fiber.pollUnsafe()).toBeUndefined();

            yield* TestClock.adjust('1 millis');
            yield* Fiber.join(fiber);

            expect(warn).toHaveBeenCalledWith(expect.objectContaining({ logLevel: 'Warn', message: ['OpenTelemetry SDK shutdown timed out'] }));
        }),
    );

    it.effect('reports shutdown rejection instead of throwing into the scope finalizer', () =>
        Effect.gen(function* () {
            const warn = vi.fn<(entry: Logger.Options<unknown>) => void>();
            yield* Effect.void.pipe(Effect.provide(shuttingDown(() => Promise.reject(new Error('export closed')), '1 second', warn)));

            expect(warn).toHaveBeenCalledWith(expect.objectContaining({ logLevel: 'Warn', message: ['OpenTelemetry SDK shutdown failed'] }));
        }),
    );
});
