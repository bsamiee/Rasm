import { it } from '@effect/vitest';
import { Report } from '@rasm/nx-cpp/executors/bench/report';
import { Effect, Formatter, Record } from 'effect';
import { describe, expect } from 'vitest';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decode = (benchmarks: readonly object[], context: object = {}) => Effect.map(Report.decode(Formatter.formatJson({ context, benchmarks }), 'kernels', 'kernels.json'), ({ suite }) => suite);

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('Google Benchmark report', () => {
    it.effect('scales every time unit to nanoseconds, in the order of the repetitions', () =>
        Effect.gen(function* () {
            const { benchmarks } = yield* decode([
                { name: 'BM_Op/repeats:4', run_name: 'BM_Op', run_type: 'iteration', cpu_time: 1.5, real_time: 2, time_unit: 'us' },
                { name: 'BM_Op/repeats:4', run_name: 'BM_Op', run_type: 'iteration', cpu_time: 1600, real_time: 2100, time_unit: 'ns' },
                { name: 'BM_Op/repeats:4', run_name: 'BM_Op', run_type: 'iteration', cpu_time: 0.25, real_time: 0.5, time_unit: 'ms' },
                { name: 'BM_Op/repeats:4', run_name: 'BM_Op', run_type: 'iteration', cpu_time: 0.5, real_time: 2, time_unit: 's' },
                { name: 'BM_Op_mean', run_name: 'BM_Op', run_type: 'aggregate', cpu_time: 999, time_unit: 'us' },
            ]);

            expect(benchmarks.map(({ name, metrics }) => [name, Record.map(metrics, ({ samples }) => samples)])).toStrictEqual([['BM_Op', { cpu_ns: [1500, 1600, 250_000, 500_000_000], wall_ns: [2000, 2100, 500_000, 2_000_000_000] }]]);
        }),
    );

    it.effect('reads the time of a manually timed case as GPU time', () =>
        Effect.gen(function* () {
            const { benchmarks } = yield* decode([{ name: 'BM_Dispatch/manual_time', real_time: 0.5, cpu_time: 1, time_unit: 'ms' }]);

            expect(benchmarks.map(({ metrics }) => Record.map(metrics, ({ samples }) => samples))).toStrictEqual([{ cpu_ns: [1_000_000], gpu_ns: [500_000] }]);
        }),
    );

    it.effect('gives each counter the class its name or a pattern states, and gates none a class calls context', () =>
        Effect.gen(function* () {
            const classes = { 'metrics/measurement': '{"alloc_count":{"budget":"zero-tolerance"},"heap_growth":{"sampling":"context","unit":"bytes"}}', 'metrics/gpu': '{"*_ms":{"unit":"ms"}}' };
            const suite = yield* decode(
                [
                    { name: 'BM_Counted', alloc_count: 2, heap_growth: -64, blur_ms: 0.4 },
                    { name: 'BM_Context', heap_growth: 80 },
                ],
                classes,
            );

            expect(suite.benchmarks[0]?.metrics).toMatchObject({ alloc_count: { samples: [2], budget: 'zero-tolerance' }, heap_growth: { samples: [-64], unit: 'bytes', sampling: 'context' }, blur_ms: { samples: [0.4], unit: 'ms' } });
            expect(suite.forGate('stored').benchmarks.map(({ name }) => name)).toStrictEqual(['BM_Counted']);
        }),
    );

    it.effect.each([
        { case: 'a case that reports an error', rows: [{ name: 'BM', error_occurred: true, error_message: 'out of memory' }], message: 'out of memory' },
        { case: 'a case that skips itself', rows: [{ name: 'BM', skipped: true, skip_message: 'no device' }], message: 'no device' },
        { case: 'a row without a sample', rows: [{ name: 'BM', run_type: 'iteration' }], message: 'benchmark recorded no metrics' },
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
            const suite = yield* decode(rows);

            expect(suite.erroredEntries()).toStrictEqual([{ benchmark: 'BM', message }]);
        }),
    );

    it.effect('refuses a file that is no report, naming it', () =>
        Effect.gen(function* () {
            const failure = yield* Effect.flip(Report.decode('{"benchmarks":[{"run_type":"iteration"}]}', 'kernels', 'kernels.json'));

            expect(failure.message).toContain('kernels.json');
        }),
    );
});
