import { Workload } from '@rasm/bench/workload';
import { Struct } from 'effect';
import { Buffer, shape } from 'harfbuzzjs';
import { assert, describe, it } from 'vitest';
import { coldImport } from '#/cold-import';

// --- [BENCHMARKS] ----------------------------------------------------------------------

describe('harfbuzzjs', () => {
    it('module load in a fresh worker', async ({ bench }) => {
        await Workload.measure(bench, [[1, 'harfbuzzjs']], (workload) => [workload('harfbuzz.import modules', { work: coldImport, verify: ({ exported }) => assert.includeMembers([...exported], Struct.keys({ Buffer, shape })), digest: Struct.get('exported') })]);
    });
});
