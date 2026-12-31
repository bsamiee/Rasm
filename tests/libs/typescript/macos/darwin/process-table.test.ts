import { assert, it } from '@effect/vitest';
import { DarwinProcessTable } from '@rasm/darwin/process-table';
import { Processes } from '@rasm/darwin/processes';
import { ProcessTable } from '@rasm/process/table';
import { processTableCases } from '@rasm/testing-process/process-table-cases';
import { DateTime, Effect, FileSystem, Layer, Option, PlatformError, Struct } from 'effect';

// --- [TESTS] ---------------------------------------------------------------------------

processTableCases(DarwinProcessTable.layer);

it.effect(
    'uses the executable and then the command name when another user’s arguments are unavailable',
    Effect.fnUntraced(function* () {
        const process = Processes.Entry.make({ pid: 70, instance: '100', started: DateTime.makeUnsafe(0), ppid: 1, pgid: 70, uid: 502, ruid: 502, rgid: 20, stat: 'SRUN', comm: 'demo', executable: Option.some('/Applications/Demo.app/Contents/MacOS/demo') });
        const kernel = Layer.mock(Processes, { list: Effect.succeed([process, { ...process, pid: 71, executable: Option.none<string>() }]), invocation: ({ pid }) => Effect.fail(PlatformError.systemError({ _tag: 'PermissionDenied', module: Processes.key, method: 'invocation', pathOrDescriptor: pid })) });
        const table = DarwinProcessTable.layerNoDeps.pipe(Layer.provide([kernel, FileSystem.layerNoop({})]));
        const processes = yield* ProcessTable.use(Struct.get('processes')).pipe(Effect.provide(table));
        assert.deepStrictEqual(processes.map(Struct.get('commandLine')), ['/Applications/Demo.app/Contents/MacOS/demo', 'demo']);
    }),
);
