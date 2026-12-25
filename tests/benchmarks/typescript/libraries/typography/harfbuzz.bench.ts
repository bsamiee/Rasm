import { coldImport } from '@rasm/bench/cold-import';
import { Workload } from '@rasm/bench/workload';
import { Struct } from 'effect';
import { Buffer, shape } from 'harfbuzzjs';
import { assert, describe, it } from 'vitest';

// --- [BENCHMARKS] ----------------------------------------------------------------------

describe('harfbuzzjs', () => {
    it('module load in a fresh worker', async ({ bench }) => {
        await Workload.measure(bench, [[1, import.meta.resolve('harfbuzzjs')]], (workload) => [workload('harfbuzz.import modules', { work: coldImport, verify: ({ exported }) => assert.includeMembers([...exported], Struct.keys({ Buffer, shape })), digest: Struct.get('exported') })]);
    });
});
