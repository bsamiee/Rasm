import { coldImport } from '@rasm/bench/cold-import';
import { Workload } from '@rasm/bench/workload';
import { shape } from '@rasm/harfbuzz/shape';
import { Struct } from 'effect';
import { assert, describe, it } from 'vitest';

// --- [BENCHMARKS] ----------------------------------------------------------------------

describe('@rasm/harfbuzz', () => {
    it('module load in a fresh worker', async ({ bench }) => {
        await Workload.measure(bench, [[1, import.meta.resolve('@rasm/harfbuzz/shape')]], (workload) => [workload('harfbuzz.import modules', { work: coldImport, verify: ({ exported }) => assert.includeMembers([...exported], Struct.keys({ shape })), digest: Struct.get('exported') })]);
    });
});
