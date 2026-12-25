import { assert, describe, it } from '@effect/vitest';
import { PytestBenchmark } from '@rasm/benchmark/pytest-benchmark';
import { Effect, Record, Schema, Struct } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeReport = Schema.decodeEffect(PytestBenchmark);
const encodeReport = Schema.encodeEffect(Schema.fromJsonString(Schema.Unknown));

// --- [TESTS] ---------------------------------------------------------------------------

describe('pytest-benchmark reports', () => {
    it.effect(
        'judges the instructions of a case by the budget their threshold is stated for',
        Effect.fnUntraced(function* () {
            const { benchmarks } = yield* Effect.flatMap(encodeReport({ benchmarks: [{ name: 'hot', stats: { data: [0.001] }, extra_info: { instructions: 1000, live_bytes: 0, passes: 3 } }] }), (report) => decodeReport(report));
            assert.deepStrictEqual(
                benchmarks.map(({ metrics }) => Record.map(metrics, Struct.get('budget'))),
                [{ instructions: 'instructions', live_bytes: 'zero-tolerance', passes: 'ceiling', wall_ns: 'latency' }],
            );
        }),
    );
});
