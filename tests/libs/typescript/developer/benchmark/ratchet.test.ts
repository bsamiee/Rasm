import { join } from 'node:path';
import { Policy } from '@rasm/benchmark/policy';
import { Ratchet } from '@rasm/benchmark/ratchet';
import { Suite } from '@rasm/benchmark/suite';
import { Runtime } from '@rasm/nx/runtime';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Array, Option, Result, Struct } from 'effect';
import { describe, expect } from 'vitest';
import { suiteOf } from '#/suite-builders';

// --- [CONSTANTS] -----------------------------------------------------------------------

const { it } = Workspace;
const host = new Policy({ alpha: 0.05, minDeltaRatio: 0.08, allocTolerance: 0.01, allocToleranceBytes: 64 });

const storedCounts = (instructions: number, bytes: number, live = 0) =>
    suiteOf([{ name: 'hot', metrics: { instructions: { samples: [instructions], budget: 'instructions', sampling: 'exact' }, alloc_bytes: { rounds: Array.makeBy(6, (index) => [bytes + index] as const), unit: 'bytes' }, live_bytes: { samples: [live], unit: 'bytes', budget: 'zero-tolerance' } } }]);

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(Ratchet, () => {
    it('keeps prior count samples within tolerance, rejects a loosened baseline against HEAD even when disk was tampered, and allows overrides under force', async ({ workspace }) => {
        const baseline = 'baselines/cpp/mixed.json';
        const path = join(workspace.root, baseline);
        const ratchet = new Ratchet({ root: workspace.root, policy: host });
        workspace.write({ [baseline]: storedCounts(1000, 1000).encode() }).committed();

        const updated = await Runtime(ratchet.updateSuite(path, storedCounts(800, 1010)));

        await expect(Runtime(ratchet.updateSuite(path, storedCounts(1300, 1200)))).rejects.toThrow(/floor-guard rejected loosened/v);
        await expect(Runtime(Suite.read(path))).resolves.toStrictEqual(Option.some(storedCounts(800, 1000)));
        expect(updated.retained).toStrictEqual(['hot [alloc_bytes]', 'hot [live_bytes]']);

        const tampered = storedCounts(2000, 2000).encode();
        workspace.write({ [baseline]: tampered });

        await expect(Runtime(ratchet.updateSuite(path, storedCounts(1500, 1500)))).rejects.toThrow(/floor-guard rejected loosened/v);
        await expect(Runtime(Suite.read(path))).resolves.toStrictEqual(Option.some(storedCounts(2000, 2000)));

        await Runtime(new Ratchet({ root: workspace.root, force: true, policy: host }).updateSuite(path, storedCounts(1300, 1200)));

        await expect(Runtime(Suite.read(path))).resolves.toStrictEqual(Option.some(storedCounts(1300, 1200)));
    });

    it('refuses dropped benchmarks, dropped metrics, changed digests, zero-tolerance leaks, and underpowered candidates while accepting added benchmarks', () => {
        const prior = storedCounts(1000, 1000);
        const instructions = (samples: number) => ({ samples: [samples], budget: 'instructions', sampling: 'exact' }) as const;
        const reconcile = (candidate: Suite) => Result.match(Ratchet.reconcileSuites(prior, candidate, host), { onFailure: (findings): readonly string[] => findings, onSuccess: ({ suite }) => suite.benchmarks.map(Struct.get('name')) });

        expect({
            droppedBenchmark: reconcile(suiteOf([{ name: 'other', metrics: { instructions: instructions(100) } }])),
            droppedMetric: reconcile(suiteOf([{ name: 'hot', metrics: { instructions: instructions(1000) } }])),
            changedDigest: reconcile(suiteOf(prior.benchmarks.map((entry) => ({ ...entry, digest: 'mutated' })))),
            leaked: reconcile(storedCounts(1000, 1000, 1)).map((line) => line.includes('zero-tolerance')),
            underpowered: reconcile(suiteOf([{ name: 'hot', metrics: { instructions: instructions(1000), alloc_bytes: { rounds: Array.replicate([1000] as const, 2), unit: 'bytes' }, live_bytes: { samples: [0], unit: 'bytes', budget: 'zero-tolerance' } } }])).map((line) => line.includes('insufficient-resolution')),
            extended: reconcile(suiteOf([...prior.benchmarks, { name: 'extra', metrics: { instructions: instructions(50) } }])),
        }).toStrictEqual({
            droppedBenchmark: ['hot: removed from baseline'],
            droppedMetric: ['hot [alloc_bytes]: removed from baseline', 'hot [live_bytes]: removed from baseline'],
            changedDigest: ['hot [instructions]: workload digest differs', 'hot [alloc_bytes]: workload digest differs', 'hot [live_bytes]: workload digest differs'],
            leaked: [true],
            underpowered: [true],
            extended: ['hot', 'extra'],
        });
    });
});
