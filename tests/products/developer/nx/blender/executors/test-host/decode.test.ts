import { assert, describe, it } from '@effect/vitest';
import { BenchmarkError } from '@rasm/benchmark/errors';
import { decodeBlenderBenchmark } from '@rasm/nx-blender/executors/test-host/decode';
import { matchError } from '@rasm/testing-nx/match-error';
import { Effect, Formatter, Record } from 'effect';

// --- [CONSTANTS] -----------------------------------------------------------------------

const VERDICT = { blender_version: '5.4.0', blender_build_hash: '51d3ae372f' };
const RENDER = { render_ns: 1_250_000_000, render_sample_ns: 20_000_000, render_peak_bytes: 268_959_744 };

// --- [OPERATIONS] ----------------------------------------------------------------------

const decoded = ({ verdict = VERDICT, render = {} }: { readonly verdict?: object; readonly render?: object }) =>
    decodeBlenderBenchmark({ benchmarkText: Formatter.formatJson({ benchmarks: [{ name: 'test_mesh', stats: { data: [0.01, 0.011, 0.012] } }] }), verdictText: Formatter.formatJson(verdict), metricsText: Formatter.formatJson({ render }), suiteName: 'darkroom', subject: 'session', gpu: 'metal' });

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(decodeBlenderBenchmark, () => {
    it.effect(
        'joins the render samples of a case to its wall time, and the counters Blender measured to the session',
        Effect.fnUntraced(function* () {
            const { benchmarks, host } = yield* decoded({ verdict: { ...VERDICT, instructions: 500_000, pcore_ratio: 0.92, undo_memory_bytes: null }, render: { test_mesh: [RENDER, { ...RENDER, render_ns: 1_300_000_000, render_peak_bytes: null }] } });

            assert.deepStrictEqual(
                Record.fromIterableWith(benchmarks, ({ name, metrics }) => [name, Record.map(metrics, ({ samples }) => [...samples])]),
                { test_mesh: { wall_ns: [10_000_000, 11_000_000, 12_000_000], render_ns: [1_250_000_000, 1_300_000_000], render_sample_ns: [20_000_000, 20_000_000], render_peak_bytes: [268_959_744] }, __session__: { instructions: [500_000], pcore_ratio: [0.92] } },
            );
            assert.deepInclude(host, { gpu: 'metal', pCoreRatio: 0.92, toolchain: '5.4.0-51d3ae372f' });
        }),
    );

    it.effect.each([
        { case: 'a rendered case the report lacks', input: { render: { test_unreported: [RENDER] } }, refusal: /lacks cases Cycles rendered.*test_unreported/v },
        { case: 'a case rendered without samples', input: { render: { test_mesh: [] } }, refusal: /session: undecodable/v },
        { case: 'a render metric it does not know', input: { render: { test_mesh: [{ ...RENDER, render_watts: 12 }] } }, refusal: /session: undecodable/v },
        { case: 'a negative render time', input: { render: { test_mesh: [{ ...RENDER, render_ns: -1 }] } }, refusal: /session: undecodable/v },
        { case: 'a core residency above 1', input: { verdict: { ...VERDICT, pcore_ratio: 1.01 } }, refusal: /session: undecodable/v },
    ])(
        'refuses $case',
        Effect.fnUntraced(function* ({ input, refusal }) {
            const error = yield* Effect.flip(decoded(input));

            assert.instanceOf(error, BenchmarkError);
            assert.isTrue(matchError(refusal)(error), error.message);
        }),
    );
});
