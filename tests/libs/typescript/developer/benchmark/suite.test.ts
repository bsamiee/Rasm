import { readdirSync } from 'node:fs';
import { join } from 'node:path';
import { Suite } from '@rasm/benchmark/suite';
import { Runtime } from '@rasm/nx/runtime';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Array, Option } from 'effect';
import { describe, expect } from 'vitest';
import { Fixtures } from '#/fixtures';

// --- [CONSTANTS] -----------------------------------------------------------------------

const { it } = Workspace;
const { micro, suiteOf, observed } = Fixtures;

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(Suite, () => {
    it('retains each independent process reported by grouped readers when merging observations', async () => {
        const count = (values: Array.NonEmptyReadonlyArray<number>) => suiteOf([{ name: 'command', metrics: { instructions: observed(Array.map(values, (value) => [value] as const)) } }]);
        const first = count([781, 789, 793, 797]);
        const next = count([780, 784, 797, 800]);
        const combined = await Runtime(Suite.merge([first, next]));

        expect({
            rounds: combined.benchmarks[0]?.metrics['instructions']?.rounds,
            acquisition: micro.required(first, 'stored'),
        }).toStrictEqual({ rounds: [[781], [789], [793], [797], [780], [784], [797], [800]], acquisition: 1 });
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
        }).toStrictEqual({
            resolved: join(directory, 'cpp/darwin-arm64/boundary.json'),
            gpuResolved: join(directory, 'blender/darwin-arm64-metal/darkroom.json'),
            loaded: Option.some(payload),
            missing: Option.none(),
            files: ['boundary.json'],
        });
    });
});
