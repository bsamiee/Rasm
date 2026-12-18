import { decodeBlenderBenchmark } from '@rasm/nx-blender/executors/test-host/decode';
import { Effect, Formatter } from 'effect';
import { describe, expect, it } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const BENCH_VERDICT = { blender_version: '5.4.0', blender_build_hash: '51d3ae372f', ru_maxrss_bytes: 1_048_576, phys_footprint_bytes: 2_097_152, instructions: 500_000, pcore_ratio: 0.99 };

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('@rasm/nx-blender/executors/test-host/decode', () => {
    it('decodes Blender pytest-benchmark JSON, session-exit.json counters, and structured Cycles telemetry into canonical Suite', async () => {
        const suite = await decodeBlenderBenchmark({
            benchmarkText: Formatter.formatJson({ benchmarks: [{ name: 'test_mesh_eval', stats: { data: [0.01, 0.011, 0.012] }, extra_info: { digest: 'abc123', allocs: 0 } }] }),
            verdictText: Formatter.formatJson({ ...BENCH_VERDICT, pcore_ratio: 0.92, energy_nj: 42_000 }),
            metricsText: Formatter.formatJson({ render: { test_mesh_eval: [{ render_ns: 1_250_000_000, render_sample_ns: 20_000_000, render_peak_bytes: 268_959_744 }] } }),
            suiteName: 'darkroom',
            subject: 'benchmark.json',
            gpu: 'metal',
        }).pipe(Effect.runPromise);

        expect({
            ecosystem: suite.ecosystem,
            gpu: suite.host?.gpu,
            pCoreRatio: suite.host?.pCoreRatio,
            toolchain: suite.host?.toolchain,
            wall: suite.benchmarks[0]?.metrics['wall_ns']?.samples,
            allocBudget: suite.benchmarks[0]?.metrics['allocs']?.budget,
            digest: suite.benchmarks[0]?.digest,
            sessionName: suite.benchmarks[1]?.name,
            cyclesRender: suite.benchmarks[0]?.metrics['render_ns']?.samples,
            cyclesPeak: suite.benchmarks[0]?.metrics['render_peak_bytes']?.samples,
            instructionsBudget: suite.benchmarks[1]?.metrics['instructions']?.budget,
        }).toStrictEqual({
            ecosystem: 'blender',
            gpu: 'metal',
            pCoreRatio: 0.92,
            toolchain: `${BENCH_VERDICT.blender_version}-${BENCH_VERDICT.blender_build_hash}`,
            wall: [10_000_000, 11_000_000, 12_000_000],
            allocBudget: 'ceiling',
            digest: 'abc123',
            sessionName: '__session__',
            cyclesRender: [1_250_000_000],
            cyclesPeak: [268_959_744],
            instructionsBudget: 'instructions',
        });
    });
});
