import { describe, expect, it } from '@effect/vitest';
import type { Instrumentation } from '@opentelemetry/browser-api';
import type { LogRecordProcessor } from '@opentelemetry/sdk-logs';
import { BrowserTelemetry } from '@rasm/telemetry/sdk/browser';
import { Array, Deferred, Effect, Layer, Logger, Option, Predicate } from 'effect';
import { vi } from 'vitest';

// --- [MODELS] --------------------------------------------------------------------------

class DocumentStub extends EventTarget {
    readonly baseURI = 'https://example.test/app/';
    visibilityState: DocumentVisibilityState = 'visible';
}

// --- [OPERATIONS] ----------------------------------------------------------------------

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
                            BrowserTelemetry.install({ resource: { serviceName: 'browser' }, enabled: false, setGlobals: false, session: false, document: false, instrumentations: false, logs: { processors: [processor] }, traces: false, metrics: false, extraInstrumentations: [instrumentation], sinks: [] }),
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
