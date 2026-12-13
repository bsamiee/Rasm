import { Array, Effect, Formatter, Number, Record, Schema, Struct } from 'effect';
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
const DURATION_KEYS = Struct.keys(DURATIONS);

// --- [MODELS] --------------------------------------------------------------------------

const PerformanceMetrics = Schema.Struct({ metrics: Schema.Array(Schema.Struct({ name: Schema.String, value: Schema.Finite })) });
const decodeMetrics = Schema.decodeUnknownEffect(PerformanceMetrics);
const decodeDurations = Schema.decodeUnknownEffect(Schema.Struct(Struct.Record(DURATION_KEYS, Schema.Finite.check(Schema.isGreaterThanOrEqualTo(0)))));

// --- [OPERATIONS] ----------------------------------------------------------------------

const durations = Effect.promise(() => cdp().send('Performance.getMetrics')).pipe(
    Effect.flatMap(decodeMetrics),
    Effect.flatMap(({ metrics }) => decodeDurations(Record.fromIterableWith(metrics, ({ name, value }) => [name, value]))),
);

// --- [COMPOSITION] ---------------------------------------------------------------------

const provider: BenchmarkProvider = {
    run: (group) =>
        Effect.gen(function* () {
            const smoke = inject('benchSmoke');
            const measured = yield* Sampler.measure(group, {
                smoke,
                batches: {},
                format: (value) => Formatter.format(value, { ignoreToString: true }),
                probe: (subject) => (timing) =>
                    Effect.gen(function* () {
                        const value = yield* timing;
                        const ops = subject.iteration === undefined ? subject.batch * SPAN : 1;
                        const session = cdp();
                        yield* Effect.acquireRelease(
                            Effect.promise(() => session.send('Performance.enable')),
                            () => Effect.promise(() => session.send('Performance.disable')),
                        );
                        const run = Effect.gen(function* () {
                            const before = yield* durations;
                            yield* Effect.promise(() => Promise.resolve(Sampler.repeat(subject.cycle, ops)));
                            const after = yield* durations;
                            return Record.fromIterableWith(DURATION_KEYS, (name) => [DURATIONS[name], { samples: Array.of(Number.max((after[name] - before[name]) * 1e9, 0) / ops), unit: 'ns' as const, polarity: 'lower' as const, budget: 'latency' as const }]);
                        });
                        const metrics = yield* subject.phase(subject.iteration?.(run) ?? run);
                        return [value, { host: {}, metrics }] as const;
                    }).pipe(Effect.scoped),
            });
            yield* Sampler.record(group, { ...measured, host: {} });
            return measured.results;
        }).pipe(Effect.runPromise),
};

// --- [EXPORTS] -------------------------------------------------------------------------

export default provider;
