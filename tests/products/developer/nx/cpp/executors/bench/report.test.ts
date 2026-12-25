import { it } from '@effect/vitest';
import { Report } from '@rasm/nx-cpp/executors/bench/report';
import { Array, Effect, Formatter, Record, Schema } from 'effect';
import { describe, expect } from 'vitest';

// --- [FIXTURES] ------------------------------------------------------------------------

const read = (benchmarks: readonly object[], context: object = {}) => Schema.decodeEffect(Report.Json)(Formatter.formatJson({ context, benchmarks }));
const decode = (benchmarks: readonly object[], context: object = {}) => Effect.map(read(benchmarks, context), ({ measurement }) => measurement);
const samples = ({ benchmarks }: Report['measurement']) => benchmarks.map(({ name, metrics }) => [name, Record.map(metrics, (reading) => ('samples' in reading ? reading.samples : reading.rounds))]);
const errors = ({ benchmarks }: Report['measurement']) => benchmarks.flatMap(({ name, error }) => Array.fromNullishOr(error).map((message) => [name, message]));

// --- [TESTS] ---------------------------------------------------------------------------

describe('Google Benchmark report', () => {
    it.effect('scales every time unit to nanoseconds, in the order of the repetitions', () =>
        Effect.gen(function* () {
            const measurement = yield* decode([
                { name: 'BM_Op/repeats:4', run_name: 'BM_Op', run_type: 'iteration', cpu_time: 1.5, real_time: 2, time_unit: 'us' },
                { name: 'BM_Op/repeats:4', run_name: 'BM_Op', run_type: 'iteration', cpu_time: 1600, real_time: 2100, time_unit: 'ns' },
                { name: 'BM_Op/repeats:4', run_name: 'BM_Op', run_type: 'iteration', cpu_time: 0.25, real_time: 0.5, time_unit: 'ms' },
                { name: 'BM_Op/repeats:4', run_name: 'BM_Op', run_type: 'iteration', cpu_time: 0.5, real_time: 2, time_unit: 's' },
                { name: 'BM_Op_mean', run_name: 'BM_Op', run_type: 'aggregate', cpu_time: 999, time_unit: 'us' },
            ]);

            expect(samples(measurement)).toStrictEqual([['BM_Op', { cpu_ns: [1500, 1600, 250_000, 500_000_000], wall_ns: [2000, 2100, 500_000, 2_000_000_000] }]]);
        }),
    );

    it.effect('reads the time of a manually timed case as GPU time', () =>
        Effect.gen(function* () {
            const measurement = yield* decode([{ name: 'BM_Dispatch/manual_time', real_time: 0.5, cpu_time: 1, time_unit: 'ms' }]);

            expect(samples(measurement)).toStrictEqual([['BM_Dispatch/manual_time', { cpu_ns: [1_000_000], gpu_ns: [500_000] }]]);
        }),
    );

    it.effect('gives each counter the class its name or a pattern states', () =>
        Effect.gen(function* () {
            const classes = { 'metrics/measurement': '{"alloc_count":{"budget":"zero-tolerance"},"heap_growth":{"sampling":"context","unit":"bytes"}}', 'metrics/gpu': '{"*_ms":{"unit":"ms"}}' };
            const { benchmarks } = yield* decode([{ name: 'BM_Counted', alloc_count: 2, heap_growth: -64, blur_ms: 0.4 }], classes);

            expect(benchmarks[0]?.metrics).toStrictEqual({ alloc_count: { samples: [2], budget: 'zero-tolerance' }, heap_growth: { samples: [-64], unit: 'bytes', sampling: 'context' }, blur_ms: { samples: [0.4], unit: 'ms' } });
        }),
    );

    it.effect('uses timing from the plain process and allocations from the counting process', () =>
        Effect.gen(function* () {
            const classes = { 'metrics/measurement': '{"invalid":{"sampling":"context"},"alloc_count":{"budget":"zero-tolerance"}}' };
            const [timed, counted] = yield* Effect.all([
                read(
                    [
                        { name: 'Settled', cpu_time: 100, real_time: 110 },
                        { name: 'Interrupted', cpu_time: 200, real_time: 210, invalid: 1 },
                    ],
                    classes,
                ),
                read(
                    [
                        { name: 'Interrupted', cpu_time: 2000, real_time: 2100, alloc_count: 3 },
                        { name: 'CountingOnly', alloc_count: 9 },
                        { name: 'Settled', cpu_time: 1000, real_time: 1100, alloc_count: 0 },
                    ],
                    classes,
                ),
            ]);

            expect(samples(timed.beside(counted))).toStrictEqual([
                ['Settled', { cpu_ns: [100], wall_ns: [110], alloc_count: [0] }],
                ['Interrupted', { alloc_count: [3], invalid: [1] }],
            ]);
        }),
    );

    it.effect('refuses cases skipped independently by the counting process', () =>
        Effect.gen(function* () {
            const timed = yield* read([
                { name: 'OnlyTimed', real_time: 100 },
                { name: 'Skipped', real_time: 3 },
            ]);
            const counted = yield* read([{ name: 'Skipped', skipped: true, skip_message: 'fixture unavailable' }]);

            expect(errors(timed.beside(counted))).toStrictEqual([
                ['OnlyTimed', 'the counting process skipped it'],
                ['Skipped', 'fixture unavailable'],
            ]);
        }),
    );

    it.effect('refuses to attach counts from a different workload', () =>
        Effect.gen(function* () {
            const classes = { 'metrics/measurement': '{"oracle":{"sampling":"context"},"alloc_count":{"budget":"zero-tolerance"}}' };
            const timed = yield* read([{ name: 'Alternating', real_time: 100, oracle: 14 }], classes);
            const counted = yield* read([{ name: 'Alternating', alloc_count: 0, oracle: 15 }], classes);

            expect(errors(timed.beside(counted))).toStrictEqual([['Alternating', 'workload digest differs between timing and counting processes']]);
        }),
    );

    it.effect('combines counted allocations from matching call stacks and retains unattributed bytes', () =>
        Effect.gen(function* () {
            const timed = yield* read([{ name: 'Build', real_time: 100, label: '{"sites":[{"stack":["timed"],"allocations":1,"bytes":999}]}' }]);
            const counted = yield* read([
                {
                    name: 'Build',
                    real_time: 800,
                    label: Formatter.formatJson({
                        sites: [
                            { stack: ['reserve', 'build'], allocations: 0.5, bytes: 32 },
                            { stack: [], allocations: 0.25, bytes: 20 },
                            { stack: ['reserve', 'build'], allocations: 0.25, bytes: 16 },
                        ],
                    }),
                },
            ]);

            expect(timed.beside(counted).benchmarks[0]?.notes).toStrictEqual(['0.75 allocations, 48 bytes per iteration in reserve < build', '0.25 allocations, 20 bytes per iteration in unattributed call sites']);
        }),
    );

    it.effect.each([
        { case: 'a case that reports an error', rows: [{ name: 'BM', error_occurred: true, error_message: 'out of memory' }], message: 'out of memory' },
        { case: 'a case that skips itself', rows: [{ name: 'BM', skipped: true, skip_message: 'no device' }], message: 'no device' },
        {
            case: 'a counter some repetitions lack',
            rows: [
                { name: 'BM', cpu_time: 100, items_per_second: 1 },
                { name: 'BM', cpu_time: 101 },
            ],
            message: 'incomplete repetitions for items_per_second',
        },
        { case: 'a counter no class covers', rows: [{ name: 'BM', cpu_time: 100, mystery: 1 }], message: 'unclassified counter mystery' },
    ])('marks $case as errored', ({ rows, message }) =>
        Effect.gen(function* () {
            expect(errors(yield* decode(rows))).toStrictEqual([['BM', message]]);
        }),
    );
});
