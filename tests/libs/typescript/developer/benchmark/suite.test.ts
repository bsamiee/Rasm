import { Suite } from '@rasm/benchmark/suite';
import { Runtime } from '@rasm/nx/runtime';
import { Array, Record, Schema } from 'effect';
import { describe, expect, it } from 'vitest';

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(Suite, () => {
    it('retains each independent process and minimum pCoreRatio when merging, and refuses divergent coverage, digest, unit, or exact counts', async () => {
        const roundOf = (values: Array.NonEmptyReadonlyArray<number>, extra: { readonly digest?: string; readonly pCoreRatio?: number; readonly exact?: number } = {}) =>
            Schema.decodeSync(Suite)({
                ecosystem: 'cpp',
                suite: 'unit',
                ...(extra.pCoreRatio !== undefined && { host: { platform: 'darwin', arch: 'arm64', pCoreRatio: extra.pCoreRatio } }),
                benchmarks: [{ name: 'command', ...(extra.digest !== undefined && { digest: extra.digest }), metrics: { instructions: { samples: values, rounds: Array.map(values, (value) => [value] as const) }, ...(extra.exact !== undefined && { ops: { samples: [extra.exact], sampling: 'exact' } }) } }],
            });
        const first = roundOf([781, 789, 793, 797], { digest: 'v1', pCoreRatio: 0.99, exact: 42 });
        const next = roundOf([780, 784, 797, 800], { digest: 'v1', pCoreRatio: 0.94, exact: 42 });
        const combined = await Runtime(Suite.merge([first, next]));

        expect({ rounds: combined.benchmarks[0]?.metrics['instructions']?.rounds, pCoreRatio: combined.host?.pCoreRatio }).toStrictEqual({ rounds: [[781], [789], [793], [797], [780], [784], [797], [800]], pCoreRatio: 0.94 });

        await expect(Runtime(Suite.merge([first, roundOf([780], { digest: 'v2', exact: 42 })]))).rejects.toThrow(/coverage, digest, or metric metadata changed/v);
        await expect(Runtime(Suite.merge([first, roundOf([780], { digest: 'v1', exact: 43 })]))).rejects.toThrow(/coverage, digest, or metric metadata changed/v);
    });

    it('keeps timing and count metrics comparable, leaves context and rate metrics out, and catches ISA feature drift on instruction counts', () => {
        const measured = Schema.decodeSync(Suite)({
            ecosystem: 'cpp',
            suite: 'unit',
            host: { platform: 'darwin', arch: 'arm64', isaFeatures: 'neon' },
            benchmarks: [{ name: 'hot', metrics: { wall_ns: { samples: [100], unit: 'ns' }, instructions: { samples: [500], budget: 'instructions' }, bytes_per_sec: { samples: [900], unit: 'B/s', polarity: 'higher' }, p_core_ratio: { samples: [1], sampling: 'context' } } }],
        });
        const otherIsa = new Suite({ ...measured, host: { platform: 'darwin', arch: 'arm64', isaFeatures: 'neon sve' } });

        expect({ comparable: Record.keys(measured.comparable().benchmarks[0]?.metrics ?? {}), isaMismatch: measured.align(otherIsa).incompatible }).toStrictEqual({ comparable: ['wall_ns', 'instructions'], isaMismatch: ['hot [instructions]: ISA features differ'] });
    });

    it('infers polarity from camelCase, acronym, and snake_case metric names', () => {
        const higher = ['throughputMB', 'peakGBps', 'memoryBW', 'items_per_second', 'bytes_per_sec', 'IPC'];
        const lower = ['wallClock', 'cpu_time', 'allocs_per_iter', 'errors_per_second', 'ExceptionFrequency', 'alloc_ops', 'gc_ops', 'error_bps'];

        expect(Array.groupBy([...higher, ...lower], Suite.inferPolarity)).toStrictEqual({ higher, lower });
    });
});
