import { Array, Effect, Number, Record, Schema } from 'effect';
import { type BenchmarkProvider, inject } from 'vitest';
import { cdp } from 'vitest/browser';
import { Sampler } from '#/bench/sampler';

// --- [TYPES] ---------------------------------------------------------------------------

declare module 'vitest' {
    interface ProvidedContext {
        readonly benchSmoke: boolean;
    }
}

// --- [CONSTANTS] -----------------------------------------------------------------------

const SPAN = 10;
const DURATIONS = { LayoutDuration: 'layout_ns', RecalcStyleDuration: 'style_ns', ScriptDuration: 'script_ns' } as const;

// --- [MODELS] --------------------------------------------------------------------------

const PerformanceMetrics = Schema.Struct({ metrics: Schema.Array(Schema.Struct({ name: Schema.String, value: Schema.Finite })) });
const decodeMetrics = Schema.decodeUnknownEffect(PerformanceMetrics);

// --- [OPERATIONS] ----------------------------------------------------------------------

const durations = Effect.promise(() => cdp().send('Performance.getMetrics')).pipe(
    Effect.flatMap(decodeMetrics),
    Effect.map(({ metrics }) =>
        Record.fromIterableWith(
            Array.filter(metrics, ({ name }) => name in DURATIONS),
            ({ name, value }) => [name, value],
        ),
    ),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const provider: BenchmarkProvider = {
    run: (group) =>
        Effect.gen(function* () {
            const smoke = inject('benchSmoke');
            const measured = yield* Sampler.measure(group, {
                smoke,
                batches: {},
                probe: (subject) => (timing) =>
                    Effect.gen(function* () {
                        const value = yield* timing;
                        const ops = subject.batch * SPAN;
                        yield* Effect.promise(() => cdp().send('Performance.enable'));
                        const metrics = yield* subject.phase(
                            Effect.gen(function* () {
                                const before = yield* durations;
                                yield* Effect.promise(() => Promise.resolve(Sampler.repeat(subject.cycle, ops)));
                                const after = yield* durations;
                                return Record.mapEntries(DURATIONS, (metric, name) => [metric, { samples: Array.of(Number.max(((after[name] ?? 0) - (before[name] ?? 0)) * 1e9, 0) / ops), unit: 'ns', polarity: 'lower' as const, budget: 'latency' as const }]);
                            }),
                        );
                        return [value, { host: {}, metrics }] as const;
                    }),
            });
            yield* Sampler.record(group, { ...measured, host: {} });
            return measured.results;
        }).pipe(Effect.runPromise),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export default provider;
