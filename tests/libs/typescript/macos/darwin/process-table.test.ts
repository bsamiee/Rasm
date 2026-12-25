import { layer as nodeServices } from '@effect/platform-node/NodeServices';
import { assert, layer } from '@effect/vitest';
import { DarwinProcessTable } from '@rasm/darwin/process-table';
import { ProcessTable } from '@rasm/process/table';
import { processTableCases } from '@rasm/testing-process/process-table-cases';
import { Effect, Layer, Struct } from 'effect';

// --- [TESTS] ---------------------------------------------------------------------------

processTableCases(DarwinProcessTable.layer);

layer(Layer.provideMerge(DarwinProcessTable.layer, nodeServices), { excludeTestServices: true })('DarwinProcessTable', (suite) => {
    suite.effect(
        'lists a process of another user by its program, as the kernel tells its command line to that user alone',
        Effect.fnUntraced(function* () {
            const processes = yield* ProcessTable.use(Struct.get('processes'));
            assert.strictEqual(processes.find(({ pid }) => pid === 1)?.commandLine, '/sbin/launchd');
        }),
    );
});
