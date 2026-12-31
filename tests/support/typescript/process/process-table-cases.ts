import { convertProcessSignalToExitCode } from 'node:util';
import { layer, type NodeServices } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { assertNone, assertSome } from '@effect/vitest/utils';
import { ProcessTable } from '@rasm/process/table';
import { ProcessTree } from '@rasm/process/tree';
import { ByteSize, DateTime, Duration, Effect, FileSystem, Layer, Option, Stream, Struct } from 'effect';
import { ChildProcess, ChildProcessSpawner } from 'effect/process';

// --- [VALUES] --------------------------------------------------------------------------

const READY = 'echo ready >&2; read -r line';

// --- [OPERATIONS] ----------------------------------------------------------------------

const processTableCases = <E>(table: Layer.Layer<ProcessTable, E, NodeServices>) =>
    it.layer(Layer.provideMerge(table, layer), { excludeTestServices: true })('process table contract', (suite) => {
        suite.effect(
            'identifies a child by its start and command and counts the current parent’s CPU time once',
            Effect.fnUntraced(function* () {
                const words = ['two words', 'x'.repeat(4096)];
                const before = yield* DateTime.now;
                const child = yield* start(READY, ...words);
                const after = yield* DateTime.now;
                const tree = yield* ProcessTree.read;
                const entry = Option.getOrThrow(tree.get(child.pid));
                const parent = Option.getOrThrow(tree.ancestor(child.pid));
                const { instance, cpuTime } = yield* ProcessTable;

                assert.strictEqual(parent.pid, process.pid);
                assert.strictEqual(entry.commandLine, ['/bin/sh', '-c', READY, 'sh', ...words].join(' '));
                assertSome(yield* instance(child.pid), entry.instance);
                assert.isTrue(DateTime.between(entry.started, { minimum: DateTime.subtractDuration(before, '2 seconds'), maximum: DateTime.addDuration(after, '2 seconds') }));

                const stale = { ...parent, instance: `${parent.instance}:previous` };
                const initial = cpuMicros();
                const measured = Duration.toMicros(yield* cpuTime([stale, parent, parent]));
                assert.isAbove(measured, 0);
                assert.isAtLeast(measured, initial - 20_000);
                assert.isAtMost(measured, cpuMicros() + 20_000);
                assert.strictEqual(Duration.toMicros(yield* new ProcessTree({ processes: [parent, stale] }).cpuTime()), 0);
            }),
        );

        suite.effect(
            'lists writable files once per owner until unlink or exit, with canonical paths and the newest change first',
            Effect.fnUntraced(function* () {
                const fs = yield* FileSystem.FileSystem;
                const folder = yield* Effect.flatMap(fs.makeTempDirectoryScoped(), fs.realPath);
                const older = `${folder}/older (deleted)`;
                const newer = `${folder}/newer`;
                const readOnly = `${folder}/read`;
                const removed = `${folder}/removed`;
                const link = `${folder}/link`;
                yield* Effect.all([fs.writeFileString(older, 'a'), fs.writeFileString(newer, 'abc'), fs.writeFileString(readOnly, '')]);
                yield* Effect.all([fs.utimes(older, 1, 1), fs.utimes(newer, 2, 2), fs.symlink(older, link)]);
                const child = yield* start(`exec 3>>"$1" 4<>"$2" 5<"$3" 6>>"$1" 7>>"$4"; ${READY}`, older, newer, readOnly, removed);
                yield* fs.remove(removed);
                yield* fs.writeFileString(`${removed} (deleted)`, 'another file');
                const tree = Option.getOrThrow((yield* ProcessTree.read).subtree(child.pid));
                const entry = Option.getOrThrow(tree.get(child.pid));
                const { filesOpenForWrite, instance } = yield* ProcessTable;
                const olderFile = { pid: child.pid, path: older, modified: DateTime.makeUnsafe(1000), size: ByteSize.bytes(1) };

                assert.deepStrictEqual(
                    (yield* tree.filesOpenForWrite()).filter(({ path }) => path.startsWith(folder)),
                    [{ pid: child.pid, path: newer, modified: DateTime.makeUnsafe(2000), size: ByteSize.bytes(3) }, olderFile],
                );
                assert.deepStrictEqual(yield* tree.filesOpenForWrite([link, readOnly, removed]), [olderFile]);
                assert.deepStrictEqual(yield* filesOpenForWrite([{ ...entry, instance: 'previous' }]), []);
                yield* Stream.make('done\n').pipe(Stream.encodeText, Stream.run(child.stdin));
                yield* child.exitStatus;
                assert.deepStrictEqual(yield* tree.filesOpenForWrite(), []);
                assertNone(yield* instance(child.pid));
            }),
        );

        suite.effect(
            'signals the owner and its worker while a stale PID remains alive',
            Effect.fnUntraced(function* () {
                const owner = yield* start(`sleep 30 & worker=$!; trap 'wait "$worker" 2>/dev/null; exit "$?"' TERM; echo "$worker"; ${READY}`);
                const worker = Number(Option.getOrThrow(yield* owner.stdout.pipe(Stream.decodeText, Stream.splitLines, Stream.runHead)));
                const unaffected = yield* start(`${READY}; echo "$line"`);
                const tree = yield* ProcessTree.read;
                const subtree = Option.getOrThrow(tree.subtree(owner.pid));
                assert.sameMembers(subtree.processes.map(Struct.get('pid')), [owner.pid, worker]);
                const stale = { ...Option.getOrThrow(tree.get(unaffected.pid)), instance: 'previous' };
                const selection = new ProcessTree({ processes: [...subtree.processes, stale] });
                const unsupported = yield* Effect.flip(selection.signal(process.platform === 'linux' ? 'SIGINFO' : 'SIGSTKFLT'));
                assert.include(['Exited', 'Unknown'], unsupported.reason._tag);
                yield* selection.signal('SIGTERM');
                assert.deepStrictEqual(yield* owner.exitStatus.pipe(Effect.timeout('5 seconds')), { _tag: 'Exited', code: ChildProcessSpawner.ExitCode(convertProcessSignalToExitCode('SIGTERM')) });
                yield* Stream.make('alive\n').pipe(Stream.encodeText, Stream.run(unaffected.stdin));
                assert.strictEqual(yield* unaffected.stdout.pipe(Stream.decodeText, Stream.mkString), 'alive\n');
                const remaining = yield* ProcessTree.read;
                assertNone(remaining.get(owner.pid));
                assertNone(remaining.get(worker));
            }),
        );
    });

const cpuMicros = () => {
    const { user, system } = process.cpuUsage();
    return user + system;
};

const start = Effect.fnUntraced(function* (script: string, ...words: readonly string[]) {
    const child = yield* ChildProcess.make('/bin/sh', ['-c', script, 'sh', ...words], { detached: true, stdin: 'pipe', forceKillAfter: '1 second' });
    assertSome(yield* child.stderr.pipe(Stream.decodeText, Stream.splitLines, Stream.runHead), 'ready');
    return child;
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { processTableCases };
