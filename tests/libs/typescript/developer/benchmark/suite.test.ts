import { readdirSync } from 'node:fs';
import { join } from 'node:path';
import { Policy } from '@rasm/benchmark/policy';
import { Suite } from '@rasm/benchmark/suite';
import { Runtime } from '@rasm/nx/runtime';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Array, Option, Record, Schema } from 'effect';
import { describe, expect } from 'vitest';
import { suiteOf } from '#/suite-builders';

// --- [CONSTANTS] -----------------------------------------------------------------------

const { it } = Workspace;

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

        expect({ rounds: combined.benchmarks[0]?.metrics['instructions']?.rounds, pCoreRatio: combined.host?.pCoreRatio, acquisition: new Policy({}).required(first, 'stored') }).toStrictEqual({ rounds: [[781], [789], [793], [797], [780], [784], [797], [800]], pCoreRatio: 0.94, acquisition: 1 });

        await expect(Runtime(Suite.merge([first, roundOf([780], { digest: 'v2', exact: 42 })]))).rejects.toThrow(/coverage, digest, or metric metadata changed/v);
        await expect(Runtime(Suite.merge([first, roundOf([780], { digest: 'v1', exact: 43 })]))).rejects.toThrow(/coverage, digest, or metric metadata changed/v);
    });

    it('filters context and rate metrics out of gates and catches ISA feature drift on instruction counts', () => {
        const measured = Schema.decodeSync(Suite)({
            ecosystem: 'cpp',
            suite: 'unit',
            host: { platform: 'darwin', arch: 'arm64', isaFeatures: 'neon' },
            benchmarks: [{ name: 'hot', metrics: { wall_ns: { samples: [100], unit: 'ns' }, instructions: { samples: [500], budget: 'instructions' }, bytes_per_sec: { samples: [900], unit: 'B/s', polarity: 'higher' }, p_core_ratio: { samples: [1], sampling: 'context' } } }],
        });
        const otherIsa = new Suite({ ...measured, host: { platform: 'darwin', arch: 'arm64', isaFeatures: 'neon sve' } });

        expect({ paired: Record.keys(measured.forGate('paired').benchmarks[0]?.metrics ?? {}), stored: Record.keys(measured.forGate('stored').benchmarks[0]?.metrics ?? {}), isaMismatch: measured.align(otherIsa, 'stored').incompatible }).toStrictEqual({
            paired: ['wall_ns'],
            stored: ['instructions'],
            isaMismatch: ['hot [instructions]: ISA features differ'],
        });
    });

    it('infers polarity from camelCase, acronym, and snake_case metric names', () => {
        const higher = ['throughputMB', 'peakGBps', 'memoryBW', 'items_per_second', 'bytes_per_sec', 'IPC'];
        const lower = ['wallClock', 'cpu_time', 'allocs_per_iter', 'errors_per_second', 'ExceptionFrequency', 'alloc_ops', 'gc_ops', 'error_bps'];

        expect(Array.groupBy([...higher, ...lower], Suite.inferPolarity)).toStrictEqual({ higher, lower });
    });

    it('resolves caller-scoped baseline paths and round-trips atomic writes with no staging residue', async ({ workspace }) => {
        const directory = join(workspace.root, 'baselines');
        const host = { directory, platform: 'darwin', arch: 'arm64' };
        const resolved = Suite.resolvePath({ ...host, ecosystem: 'cpp', suite: 'boundary' });
        const payload = suiteOf([{ name: 'eval', metrics: { cpu_time: { samples: [120, 122, 118, 121], unit: 'ns' } } }]);
        await Runtime(payload.writeAtomic(resolved));

        expect({
            resolved,
            gpuResolved: Suite.resolvePath({ ...host, ecosystem: 'blender', suite: 'darkroom', gpu: 'metal' }),
            loaded: await Runtime(Suite.read(resolved)),
            missing: await Runtime(Suite.read(join(workspace.root, 'nonexistent.json'))),
            files: readdirSync(join(directory, 'cpp/darwin-arm64')),
        }).toStrictEqual({ resolved: join(directory, 'cpp/darwin-arm64/boundary.json'), gpuResolved: join(directory, 'blender/darwin-arm64-metal/darkroom.json'), loaded: Option.some(payload), missing: Option.none(), files: ['boundary.json'] });
    });
});
