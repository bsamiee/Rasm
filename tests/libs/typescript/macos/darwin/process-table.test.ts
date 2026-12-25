import process from 'node:process';
import { layer as nodeServices } from '@effect/platform-node/NodeServices';
import { assert, layer } from '@effect/vitest';
import { KernelProcessTable } from '@rasm/darwin/process-table';
import { ProcessTable } from '@rasm/process/table';
import { Array, DateTime, Duration, Effect, FileSystem, Layer, Stream, Struct } from 'effect';
import { ChildProcess } from 'effect/process';

// --- [FIXTURES] ------------------------------------------------------------------------

const listed = (pid: number) => ProcessTable.use(({ processes }) => Effect.flatMap(processes, (rows) => Effect.fromOption(Array.findFirst(rows, (row) => row.pid === pid))));
const shell = Effect.fnUntraced(function* (script: string, ...words: readonly string[]) {
    const child = yield* ChildProcess.make('/bin/sh', ['-c', script, 'sh', ...words], { stdin: 'pipe', stderr: 'inherit' });
    yield* child.stdout.pipe(Stream.take(1), Stream.runDrain);
    return { child, row: yield* listed(child.pid) };
});

// --- [TESTS] ---------------------------------------------------------------------------

layer(Layer.provideMerge(KernelProcessTable.layer, nodeServices), { excludeTestServices: true })('KernelProcessTable', (suite) => {
    suite.effect(
        'lists a child by its whole command line, and a process of another user by its program',
        Effect.fnUntraced(function* () {
            const { row } = yield* shell('echo; read -r line', 'two words');
            assert.deepStrictEqual(Struct.pick(row, ['parent', 'command']), { parent: process.pid, command: '/bin/sh -c echo; read -r line sh two words' });
            assert.strictEqual((yield* listed(1)).command, '/sbin/launchd');
        }),
    );

    suite.effect(
        'lists the regular files a process holds open for writing, newest change first, under whatever name they are asked for',
        Effect.fnUntraced(function* () {
            const fs = yield* FileSystem.FileSystem;
            const { filesOpenForWrite } = yield* ProcessTable;
            const folder = yield* Effect.flatMap(fs.makeTempDirectoryScoped(), fs.realPath);
            const older = `${folder}/older`;
            const newer = `${folder}/newer`;
            const read = `${folder}/read`;
            const removed = `${folder}/removed`;
            const link = `${folder}/link`;
            yield* Effect.forEach([older, newer, read, removed], (path) => fs.writeFileString(path, path));
            yield* Effect.all([fs.utimes(older, 1, 1), fs.utimes(newer, 2, 2), fs.symlink(older, link)]);
            const { row } = yield* shell('exec 3>>"$1" 4<>"$2" 5<"$3" 6>>"$1" 7>>"$4" 8>/dev/null; rm "$4"; echo; read -r line', older, newer, read, removed);
            const [all, named] = yield* Effect.all([filesOpenForWrite([row]), filesOpenForWrite([row], [link, read, `${folder}/missing`])]);
            const held = [
                { pid: row.pid, path: newer, modified: DateTime.makeUnsafe(2000) },
                { pid: row.pid, path: older, modified: DateTime.makeUnsafe(1000) },
            ];
            assert.deepStrictEqual(
                all.filter(({ path }) => path.startsWith(folder)),
                held,
            );
            assert.deepStrictEqual(named, held.slice(1));
        }),
    );

    suite.effect(
        'measures and signals the process it is given, and none that took over its number',
        Effect.fnUntraced(function* () {
            const { cpuTime, signal } = yield* ProcessTable;
            const { child, row } = yield* shell('count=0; while [ $count -lt 40000 ]; do count=$((count + 1)); done; echo; read -r line');
            const former = { ...row, instance: `${Number(row.instance) - 1}` };
            yield* signal([former], 'SIGKILL');
            assert.isTrue(yield* child.isRunning);
            assert.deepStrictEqual(yield* cpuTime([former]), Duration.zero);
            const spent = yield* cpuTime([row, former]);
            assert.isTrue(Duration.between(spent, { minimum: Duration.millis(1), maximum: Duration.seconds(5) }), Duration.format(spent));
            assert.strictEqual((yield* Effect.flip(signal([row], 'SIGSTKFLT')))._tag, 'PlatformError');
            yield* signal([former, row], 'SIGTERM');
            assert.deepStrictEqual(yield* child.exitStatus, { _tag: 'Signaled', signal: 'SIGTERM' });
            yield* signal([row], 'SIGTERM');
        }),
    );
});
