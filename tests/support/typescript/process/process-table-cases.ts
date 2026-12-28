import { constants } from 'node:os';
import { layer, type NodeServices } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { assertSome } from '@effect/vitest/utils';
import { runProcess } from '@rasm/process/run';
import { ProcessTable } from '@rasm/process/table';
import { ProcessTree } from '@rasm/process/tree';
import { ByteSize, DateTime, Duration, Effect, FileSystem, Layer, Option, Stream, Struct } from 'effect';
import { ChildProcess, ChildProcessSpawner } from 'effect/process';

// --- [FIXTURES] ------------------------------------------------------------------------

const READY = 'echo ready >&2; read -r line';

const start = Effect.fnUntraced(function* (script: string, ...words: readonly string[]) {
    const child = yield* ChildProcess.make('/bin/sh', ['-c', script, 'sh', ...words], { detached: true, stdin: 'pipe', forceKillAfter: '1 second' });
    assertSome(yield* child.stderr.pipe(Stream.decodeText, Stream.splitLines, Stream.runHead), 'ready');
    return child;
});

const entryOf = (pid: number) => Effect.flatMap(ProcessTree.read, (tree) => Effect.fromOption(tree.get(pid)));

const instanceOf = (pid: number) =>
    process.platform === 'linux'
        ? FileSystem.FileSystem.use(({ readFileString }) => Effect.map(Effect.all([readFileString('/proc/sys/kernel/random/boot_id'), readFileString(`/proc/${pid}/stat`)]), ([boot, stat]) => `${boot.trim()}:${stat.slice(stat.lastIndexOf(') ') + 2).split(' ')[19]}`))
        : runProcess(['ps', '-o', 'lstart=', '-p', String(pid)], { env: { LC_ALL: 'C', TZ: 'UTC' } }).pipe(Effect.map(({ text }) => String(DateTime.toEpochSeconds(DateTime.makeUnsafe(`${text.trim()} UTC`)))));

const cpuMicros = () => {
    const { user, system } = process.cpuUsage();
    return user + system;
};

// --- [TESTS] ---------------------------------------------------------------------------

const processTableCases = <E>(table: Layer.Layer<ProcessTable, E, NodeServices>) =>
    it.layer(Layer.provideMerge(table, layer), { excludeTestServices: true })('process table contract', (suite) => {
        // --- [IDENTITY]

        suite.effect(
            'lists a live child with its parent, full command line, and native identity',
            Effect.fnUntraced(function* () {
                const words = ['two words', 'x'.repeat(4096)];
                const before = yield* DateTime.now;
                const child = yield* start(READY, ...words);
                const after = yield* DateTime.now;
                const entry = yield* entryOf(child.pid);

                assert.deepStrictEqual(Struct.pick(entry, ['parentPid', 'commandLine', 'instance']), { parentPid: process.pid, commandLine: ['/bin/sh', '-c', READY, 'sh', ...words].join(' '), instance: yield* instanceOf(child.pid) });
                const { instance } = yield* ProcessTable;
                assertSome(yield* instance(child.pid), entry.instance);
                assert.isTrue(DateTime.between(entry.started, { minimum: DateTime.subtractDuration(before, '2 seconds'), maximum: DateTime.addDuration(after, '2 seconds') }));
            }),
        );

        // --- [RESOURCES]

        suite.effect(
            'counts CPU time once for the current instance of a reused PID',
            Effect.fnUntraced(function* () {
                const entry = yield* entryOf(process.pid);
                const { cpuTime } = yield* ProcessTable;
                const stale = { ...entry, instance: `${entry.instance}:previous` };
                const before = cpuMicros();
                const measured = Duration.toMicros(yield* cpuTime([stale, entry, entry]));
                const after = cpuMicros();

                assert.isAbove(measured, 0);
                assert.isAtLeast(measured, before - 20_000);
                assert.isAtMost(measured, after + 20_000);
                const replaced = new ProcessTree({ processes: [entry, stale] });
                assert.strictEqual(Duration.toMicros(yield* replaced.cpuTime()), 0);
            }),
        );

        suite.effect(
            'lists each current writable file once with its size, newest first',
            Effect.fnUntraced(function* () {
                const fs = yield* FileSystem.FileSystem;
                const folder = yield* Effect.flatMap(fs.makeTempDirectoryScoped(), fs.realPath);
                const older = `${folder}/older`;
                const newer = `${folder}/newer`;
                const readOnly = `${folder}/read`;
                const removed = `${folder}/removed`;
                const link = `${folder}/link`;
                yield* Effect.all([fs.writeFileString(older, 'a'), fs.writeFileString(newer, 'abc'), fs.writeFileString(readOnly, ''), fs.writeFileString(removed, '')]);
                yield* Effect.all([fs.utimes(older, 1, 1), fs.utimes(newer, 2, 2), fs.symlink(older, link)]);
                const child = yield* start(`exec 3>>"$1" 4<>"$2" 5<"$3" 6>>"$1" 7>>"$4"; ${READY}`, older, newer, readOnly, removed);
                yield* fs.remove(removed);
                const tree = yield* ProcessTree.read;
                const subtree = Option.getOrThrow(tree.subtree(child.pid));
                const entry = Option.getOrThrow(subtree.get(child.pid));
                const { filesOpenForWrite } = yield* ProcessTable;
                const [all, selected, stale] = yield* Effect.all([subtree.filesOpenForWrite(), subtree.filesOpenForWrite([older, link, readOnly, removed]), filesOpenForWrite([{ ...entry, instance: `${entry.instance}:previous` }])]);
                const olderFile = { pid: child.pid, path: older, modified: DateTime.makeUnsafe(1000), size: ByteSize.bytes(1) };

                assert.deepStrictEqual(
                    all.filter(({ path }) => path.startsWith(folder)),
                    [{ pid: child.pid, path: newer, modified: DateTime.makeUnsafe(2000), size: ByteSize.bytes(3) }, olderFile],
                );
                assert.deepStrictEqual(selected, [olderFile]);
                assert.deepStrictEqual(stale, []);
                yield* Stream.make('done\n').pipe(Stream.encodeText, Stream.run(child.stdin));
                yield* child.exitStatus;
                assert.deepStrictEqual(yield* subtree.filesOpenForWrite(), []);
                assert.isTrue(Option.isNone(yield* ProcessTable.use(({ instance }) => instance(child.pid))));
            }),
        );

        // --- [SIGNALS]

        suite.effect(
            'signals the members of a real subtree and leaves a stale PID instance alone',
            Effect.fnUntraced(function* () {
                const owner = yield* start(`sleep 30 & worker=$!; trap 'wait "$worker" 2>/dev/null; exit "$?"' TERM; ${READY}`);
                const unaffected = yield* start(`${READY}; echo "$line"`);
                const ended = yield* ChildProcess.make('/bin/sh', ['-c', 'exit 0']);
                yield* ended.exitStatus;
                const tree = yield* ProcessTree.read;
                const subtree = Option.getOrThrow(tree.subtree(owner.pid));
                const stale = { ...Option.getOrThrow(tree.get(unaffected.pid)), instance: 'previous' };
                const selection = new ProcessTree({ processes: [...subtree.processes, stale, { ...stale, pid: ended.pid }] });

                assert.lengthOf(subtree.processes, 2);
                const unsupported = yield* Effect.flip(selection.signal(process.platform === 'linux' ? 'SIGINFO' : 'SIGSTKFLT'));
                assert.include(['Exited', 'Unknown'], unsupported.reason._tag);
                yield* selection.signal('SIGTERM');
                assert.deepStrictEqual(yield* owner.exitStatus.pipe(Effect.timeout('5 seconds')), { _tag: 'Exited', code: ChildProcessSpawner.ExitCode(128 + constants.signals.SIGTERM) });
                yield* Stream.make('alive\n').pipe(Stream.encodeText, Stream.run(unaffected.stdin));
                assert.strictEqual(yield* unaffected.stdout.pipe(Stream.decodeText, Stream.mkString), 'alive\n');
                const remaining = yield* ProcessTree.read;
                assert.deepStrictEqual(
                    [...subtree.processes, ended].filter(({ pid }) => Option.isSome(remaining.get(pid))),
                    [],
                );
            }),
        );
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { processTableCases };
