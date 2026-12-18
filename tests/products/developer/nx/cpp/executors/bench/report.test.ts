import { arch, platform } from 'node:process';
import { Report } from '@rasm/nx-cpp/executors/bench/report';
import { Effect, Formatter } from 'effect';
import { describe, expect, it } from 'vitest';

// --- [COMPOSITION] ---------------------------------------------------------------------

describe('google benchmark decoder', () => {
    it('decodes time units, PMU counters, zero-tolerance allocs, GPU time, errors, skips, and drops aggregates into canonical Suite', async () => {
        const raw = Formatter.formatJson({
            context: {
                date: '2026-12-10T00:00:00Z',
                num_cpus: 16,
                'metrics/measurement': Formatter.formatJson({ p_core_ratio: { polarity: 'higher', sampling: 'context' }, instructions: { budget: 'instructions' }, alloc_count: { budget: 'zero-tolerance' } }),
                'metrics/gpu': Formatter.formatJson({ '*_ms': { unit: 'ms' }, mpix_per_sec: { unit: 'MPix/s' } }),
            },
            benchmarks: [
                { name: 'BM_Op/repeats:2', run_name: 'BM_Op', run_type: 'iteration', cpu_time: 1.5, real_time: 2, time_unit: 'us', alloc_count: 0, instructions: 4200, p_core_ratio: 0.99, gpu_execute_ms: 0.4, kernel_submit_ms: 0.1, mpix_per_sec: 20 },
                { name: 'BM_Op/repeats:2', run_name: 'BM_Op', run_type: 'iteration', cpu_time: 1600, real_time: 2100, time_unit: 'ns', alloc_count: 0, instructions: 4210, p_core_ratio: 1, gpu_execute_ms: 0.42, kernel_submit_ms: 0.12, mpix_per_sec: 22 },
                { name: 'BM_Op_mean', run_name: 'BM_Op', run_type: 'aggregate', cpu_time: 999, time_unit: 'us' },
                { name: 'BM_Err', run_name: 'BM_Err', run_type: 'iteration', error_occurred: true, error_message: 'OOM' },
                { name: 'BM_Skip', run_name: 'BM_Skip', run_type: 'iteration', skipped: true, skip_message: 'unsupported' },
                { name: 'BM_Incomplete', run_type: 'iteration', cpu_time: 100, alloc_count: 0 },
                { name: 'BM_Incomplete', run_type: 'iteration', cpu_time: 101 },
            ],
        });

        const { suite } = await Effect.runPromise(Report.decode(raw, 'kernel_bench', 'out.json'));

        expect({ ecosystem: suite.ecosystem, host: suite.host, opMetrics: suite.benchmarks[0]?.metrics, errored: suite.erroredEntries() }).toStrictEqual({
            ecosystem: 'cpp',
            host: { platform, arch, pCoreRatio: 0.99, capturedAt: '2026-12-10T00:00:00Z', cpuCores: 16 },
            opMetrics: {
                cpu_ns: { samples: [1500, 1600], unit: 'ns', polarity: 'lower', budget: 'latency', sampling: 'sampled' },
                wall_ns: { samples: [2000, 2100], unit: 'ns', polarity: 'lower', budget: 'latency', sampling: 'sampled' },
                gpu_execute_ms: { samples: [0.4, 0.42], unit: 'ms', polarity: 'lower', budget: 'latency', sampling: 'sampled' },
                kernel_submit_ms: { samples: [0.1, 0.12], unit: 'ms', polarity: 'lower', budget: 'latency', sampling: 'sampled' },
                mpix_per_sec: { samples: [20, 22], unit: 'MPix/s', polarity: 'higher', budget: 'latency', sampling: 'sampled' },
                instructions: { samples: [4200, 4210], polarity: 'lower', budget: 'instructions', sampling: 'sampled' },
                alloc_count: { samples: [0, 0], polarity: 'lower', budget: 'zero-tolerance', sampling: 'sampled' },
                p_core_ratio: { samples: [0.99, 1], polarity: 'higher', budget: 'latency', sampling: 'context' },
            },
            errored: [
                { benchmark: 'BM_Err', message: 'OOM' },
                { benchmark: 'BM_Skip', message: 'unsupported' },
                { benchmark: 'BM_Incomplete', message: 'incomplete repetitions for alloc_count' },
            ],
        });
    });

    it('scales manual time to nanoseconds and keeps allocator totals out of count comparisons', async () => {
        const { suite } = await Effect.runPromise(
            Report.decode(
                Formatter.formatJson({
                    context: { 'metrics/measurement': Formatter.formatJson({ alloc_count: { budget: 'zero-tolerance' }, total_allocated_bytes: { sampling: 'context', unit: 'bytes' }, net_heap_growth: { sampling: 'context', unit: 'bytes' } }) },
                    benchmarks: [
                        { name: 'native/manual_time', real_time: 0.5, time_unit: 'ms', alloc_count: 2, total_allocated_bytes: 256, net_heap_growth: -64 },
                        { name: 'unscaled', total_allocated_bytes: 500, net_heap_growth: 80 },
                    ],
                }),
                'memory',
                'out.json',
            ),
        );

        const [native, aggregate] = suite.benchmarks.map(({ metrics }) => metrics);

        expect(native?.['gpu_ns']?.samples).toStrictEqual([500_000]);
        expect(aggregate?.['total_allocated_bytes']?.sampling).toBe('context');
        expect(suite.forGate('stored').benchmarks.map(({ name }) => name)).toStrictEqual(['native/manual_time']);
    });

    it('reports iteration rows without measured samples as errored', async () => {
        const raw = Formatter.formatJson({ benchmarks: [{ name: 'BM_Empty', run_type: 'iteration' }] });
        const { suite } = await Effect.runPromise(Report.decode(raw, 'kernel_bench', 'out.json'));

        expect(suite.erroredEntries()).toStrictEqual([{ benchmark: 'BM_Empty', message: 'benchmark recorded no metrics' }]);
    });
});
