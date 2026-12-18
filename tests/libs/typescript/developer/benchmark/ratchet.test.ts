import { join } from 'node:path';
import { Ratchet } from '@rasm/benchmark/ratchet';
import { Suite } from '@rasm/benchmark/suite';
import { Runtime } from '@rasm/nx/runtime';
import { Workspace } from '@rasm/testing-nx/workspace';
import { Option } from 'effect';
import { describe, expect } from 'vitest';
import { Fixtures } from '#/suite-builders';

// --- [CONSTANTS] -----------------------------------------------------------------------

const { it } = Workspace;
const { host, storedCounts } = Fixtures;

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(Ratchet, () => {
    it('keeps prior count samples within tolerance, rejects a loosened baseline without replacing it, and allows overrides under force', async ({ workspace }) => {
        const baseline = 'baselines/cpp/mixed.json';
        const path = join(workspace.root, baseline);
        const ratchet = new Ratchet({ root: workspace.root, policy: host });
        workspace.write({ [baseline]: storedCounts(1000, 1000).encode() }).committed();

        const updated = await Runtime(ratchet.updateSuite(path, storedCounts(800, 1010)));

        await expect(Runtime(ratchet.updateSuite(path, storedCounts(1300, 1200)))).rejects.toThrow(/floor-guard rejected loosened/v);
        await expect(Runtime(Suite.read(path))).resolves.toStrictEqual(Option.some(storedCounts(800, 1000)));
        expect(updated.retained).toStrictEqual(['hot [alloc_bytes]', 'hot [live_bytes]']);

        await Runtime(new Ratchet({ root: workspace.root, force: true, policy: host }).updateSuite(path, storedCounts(1300, 1200)));

        await expect(Runtime(Suite.read(path))).resolves.toStrictEqual(Option.some(storedCounts(1300, 1200)));
    });
});
