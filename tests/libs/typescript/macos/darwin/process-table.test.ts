import { layer as nodeServices } from '@effect/platform-node/NodeServices';
import { assert, layer } from '@effect/vitest';
import { KernelProcessTable } from '@rasm/darwin/process-table';
import { ProcessTable } from '@rasm/process/table';
import { processTableCases } from '@rasm/testing-process/process-table-cases';
import { Effect, Layer, Struct } from 'effect';

// --- [TESTS] ---------------------------------------------------------------------------

processTableCases(KernelProcessTable.layer);

layer(Layer.provideMerge(KernelProcessTable.layer, nodeServices), { excludeTestServices: true })('KernelProcessTable', (suite) => {
    suite.effect(
        'lists a process of another user by its program, as the kernel tells its command line to that user alone',
        Effect.fnUntraced(function* () {
            const processes = yield* ProcessTable.use(Struct.get('processes'));
            assert.strictEqual(processes.find(({ pid }) => pid === 1)?.commandLine, '/sbin/launchd');
        }),
    );
});
