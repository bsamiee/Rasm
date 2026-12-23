import { Suite } from '@rasm/benchmark/suite';
import { Array, Effect, Record } from 'effect';
import { describe, expect, it } from 'vitest';
import { suiteOf } from '#/suite-builders';

// --- [TESTS] ---------------------------------------------------------------------------

describe(Suite, () => {
    it('preserves independent process boundaries and rejects changed workload, coverage, units, or exact counts', () => {
        const exact = { samples: [42], sampling: 'exact' } as const;
        const process = { name: 'command', digest: 'v1', metrics: { wall_ns: { samples: [780], unit: 'ns' }, ops: exact } } as const;
        const host = { platform: 'darwin', arch: 'arm64' };
        const first = suiteOf([{ ...process, metrics: { ...process.metrics, wall_ns: { rounds: [[781, 793], [797]], unit: 'ns' } } }], { ...host, pCoreRatio: 0.99 });
        const merge = (next: Suite) => Suite.merge([first, next]);
        const combined = Effect.runSync(merge(suiteOf([process], { ...host, pCoreRatio: 0.94 })));

        const changes = [
            suiteOf([]),
            suiteOf([{ ...process, digest: 'v2' }]),
            suiteOf([{ ...process, metrics: { ops: exact } }]),
            suiteOf([{ ...process, metrics: { ...process.metrics, wall_ns: { ...process.metrics.wall_ns, unit: 'ms' } } }]),
            suiteOf([{ ...process, metrics: { ...process.metrics, ops: { ...exact, samples: [43] } } }]),
        ];

        expect(combined).toMatchObject({ benchmarks: [{ metrics: { wall_ns: { samples: [781, 793, 797, 780], rounds: [[781, 793], [797], [780]] } } }], host: { pCoreRatio: 0.94 } });
        expect(changes.map((next) => merge(next).pipe(Effect.flip, Effect.runSync).reason)).toStrictEqual(Array.replicate({ _tag: 'Refused', detail: 'benchmark coverage, digest, or metric metadata changed between rounds', findings: ['command'] }, 5));
    });

    it('keeps timing and count metrics comparable, leaves context and rate metrics out, and catches ISA feature drift on instruction counts', () => {
        const host = { platform: 'darwin', arch: 'arm64', isaFeatures: 'neon' };
        const measured = suiteOf([{ name: 'hot', metrics: { wall_ns: { samples: [100], unit: 'ns' }, instructions: { samples: [500], budget: 'instructions' }, bytes_per_sec: { samples: [900], unit: 'B/s', polarity: 'higher' }, p_core_ratio: { samples: [1], sampling: 'context' } } }], host);
        const otherIsa = suiteOf(measured.benchmarks, { ...host, isaFeatures: 'neon sve' });

        expect({ comparable: measured.comparable().benchmarks.flatMap(({ metrics }) => Record.keys(metrics)), isaMismatch: measured.align(otherIsa).incompatible }).toStrictEqual({ comparable: ['wall_ns', 'instructions'], isaMismatch: ['hot [instructions]: ISA features differ'] });
    });

    it('infers polarity from camelCase, acronym, and snake_case metric names', () => {
        const higher = ['throughputMB', 'peakGBps', 'memoryBW', 'items_per_second', 'bytes_per_sec', 'IPC'];
        const lower = ['wallClock', 'cpu_time', 'allocs_per_iter', 'errors_per_second', 'ExceptionFrequency', 'alloc_ops', 'gc_ops', 'error_bps'];

        expect(Array.groupBy([...higher, ...lower], Suite.inferPolarity)).toStrictEqual({ higher, lower });
    });
});
