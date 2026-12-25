import { assert, describe, it } from '@effect/vitest';
import { Suite } from '@rasm/benchmark/suite';
import { Array, Effect, Record, Schema, Struct } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeMeasurement = Schema.decodeSync(Suite.Measurement);

// --- [TESTS] ---------------------------------------------------------------------------

describe(Suite, () => {
    it.each([
        { metric: 'placement', series: { samples: [1], budget: 'residency' }, regime: 'context' },
        { metric: 'p_core_ratio', series: { samples: [1] }, regime: 'context' },
        { metric: 'bytes', series: { samples: [900], unit: 'B/s' }, regime: 'context' },
        { metric: 'jit_ns', series: { samples: [5], unit: 'ns', sampling: 'context' }, regime: 'context' },
        { metric: 'render', series: { samples: [5], unit: 'ms' }, regime: 'timing' },
        { metric: 'cycles', series: { samples: [5] }, regime: 'timing' },
        { metric: 'live_bytes', series: { samples: [0], budget: 'zero-tolerance', sampling: 'exact' }, regime: 'zero-tolerance' },
        { metric: 'passes', series: { samples: [3], sampling: 'exact' }, regime: 'exact' },
        { metric: 'alloc_count', series: { samples: [3] }, regime: 'sampled' },
    ] as const)('judges $metric of $series as $regime', ({ metric, series, regime }) => {
        assert.deepStrictEqual(
            decodeMeasurement({ benchmarks: [{ name: 'hot', metrics: { [metric]: series } }] }).benchmarks.flatMap(({ metrics }) => Array.fromNullishOr(metrics[metric]).map((reading) => Suite.regime(metric, reading))),
            [regime],
        );
    });

    it('infers polarity from camelCase, acronym, and snake_case metric names', () => {
        const polarities = { ...Struct.Record(['throughputMB', 'peakGBps', 'memoryBW', 'items_per_second', 'bytes_per_sec', 'IPC'], 'higher' as const), ...Struct.Record(['wallClock', 'cpu_time', 'allocs_per_iter', 'errors_per_second', 'ExceptionFrequency', 'alloc_ops', 'gc_ops', 'error_bps'], 'lower' as const) };
        const { benchmarks } = decodeMeasurement({ benchmarks: [{ name: 'hot', metrics: Record.map(polarities, () => ({ samples: [1] as const })) }] });

        assert.deepStrictEqual(
            benchmarks.map(({ metrics }) => Record.map(metrics, Struct.get('polarity'))),
            [polarities],
        );
    });

    it.effect(
        'refuses a measurement naming a case twice',
        Effect.fnUntraced(function* () {
            const metrics = { wall_ns: { samples: [1] as const, unit: 'ns' } };
            const { message } = yield* Effect.flip(
                Schema.decodeEffect(Suite.Measurement)({
                    benchmarks: [
                        { name: 'hot', metrics },
                        { name: 'cold', metrics },
                        { name: 'hot', metrics },
                    ],
                }),
            );

            assert.match(message, /Benchmark names repeat: hot/v);
        }),
    );
});
