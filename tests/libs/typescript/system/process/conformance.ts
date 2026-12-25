import { platform } from 'node:process';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, layer as suite } from '@effect/vitest';
import { ProcessTable } from '@rasm/process/table';
import { ProcessTree } from '@rasm/process/tree';
import { DateTime, Duration, Effect, FileSystem, Layer, Option, Stream, Struct } from 'effect';
import { ChildProcess } from 'effect/process';

// --- [FIXTURES] ------------------------------------------------------------------------

const RESOLUTION = Duration.seconds(2);
const TICK = Duration.millis(10);

const used = () => {
    const { user, system } = process.cpuUsage();
    return Duration.micros(BigInt(user + system));
};

const start = (script: string, ...words: readonly string[]) => ChildProcess.make('/bin/sh', ['-c', script, 'sh', ...words], { stdin: 'pipe', stderr: 'inherit', forceKillAfter: '1 second' });
const ready = Effect.fnUntraced(function* (command: ChildProcess.Command) {
    const child = yield* command;
    yield* child.stdout.pipe(Stream.decodeText, Stream.splitLines, Stream.take(1), Stream.runDrain);
    return child;
});
const ended = Effect.fnUntraced(function* () {
    const { pid, exitStatus } = yield* start('exit 0');
    yield* exitStatus;
    return { pid, parent: process.pid, started: yield* DateTime.now, command: 'sh' };
});
const read = ProcessTable.use(({ processes }) => Effect.map(processes, (listed) => new ProcessTree({ processes: listed })));
const treeOf = (pid: number) => Effect.flatMap(read, (tree) => Effect.map(Effect.fromOption(tree.subtree(pid)), Struct.get('processes')));
const processOf = (pid: number) => Effect.flatMap(read, (tree) => Effect.fromOption(tree.get(pid)));
const withEnded = (pid: number) => Effect.map(Effect.all([treeOf(pid), ended()]), ([processes, gone]) => [...processes, gone]);

// --- [TESTS] ---------------------------------------------------------------------------

const conformance = <E>(table: Layer.Layer<ProcessTable, E, Layer.Success<typeof layer>>) => {
    suite(Layer.provideMerge(table, layer), { excludeTestServices: true })('process table contract', (it) => {
        it.effect(
            'lists a child with its parent, start and whole command line, and nothing of one that ended',
            Effect.fnUntraced(function* () {
                const gone = yield* ended();
                const words = ['two words', 'x'.repeat(4096)];
                const before = yield* DateTime.now;
                const child = yield* ready(start('echo; read -r line', ...words));
                const after = yield* DateTime.now;
                const tree = yield* read;
                assert.deepStrictEqual(Option.map(tree.get(child.pid), Struct.pick(['parent', 'command'])), Option.some({ parent: process.pid, command: ['/bin/sh', '-c', 'echo; read -r line', 'sh', ...words].join(' ') }));
                assert.isTrue(Option.exists(tree.get(child.pid), ({ started }) => DateTime.between(started, { minimum: DateTime.subtractDuration(before, RESOLUTION), maximum: DateTime.addDuration(after, RESOLUTION) })));
                assert.deepStrictEqual(tree.get(gone.pid), Option.none());
            }),
        );

        it.effect(
            'adds the CPU time of a tree younger than a second, counting an ended process as nothing',
            Effect.fnUntraced(function* () {
                const child = yield* ready(start('count=0; while [ $count -lt 40000 ]; do count=$((count + 1)); done; echo; read -r line'));
                const { cpuTime } = yield* ProcessTable;
                const spent = yield* Effect.flatMap(withEnded(child.pid), cpuTime);
                assert.isTrue(Duration.between(spent, { minimum: TICK, maximum: Duration.seconds(5) }));
                const self = yield* processOf(process.pid);
                const before = used();
                const own = yield* cpuTime([self]);
                assert.isTrue(Duration.between(own, { minimum: Duration.subtract(before, Duration.times(TICK, 2)), maximum: used() }));
            }),
        );

        it.effect(
            'lists each file a tree holds open for writing once for each process, newest change first, under whatever name it is asked for, and no file it reads',
            Effect.fnUntraced(function* () {
                const fs = yield* FileSystem.FileSystem;
                const folder = yield* Effect.flatMap(fs.makeTempDirectoryScoped(), fs.realPath);
                const older = `${folder}/older`;
                const newer = `${folder}/newer`;
                const readOnly = `${folder}/read`;
                const idle = `${folder}/idle`;
                yield* Effect.forEach([older, newer, readOnly, idle], (path) => fs.writeFileString(path, path));
                yield* Effect.all([fs.utimes(older, 1, 1), fs.symlink(older, `${folder}/link`)]);
                const child = yield* ready(start('exec 3>>"$1" 4<>"$2" 5<"$3" 6>>"$1"; echo; read -r line', older, newer, readOnly));
                const tree = yield* withEnded(child.pid);
                const { filesOpenForWrite } = yield* ProcessTable;
                const listed = [
                    { pid: Number(child.pid), path: newer },
                    { pid: Number(child.pid), path: older },
                ];
                const [all, named] = yield* Effect.all([filesOpenForWrite(tree, Option.none()), filesOpenForWrite(tree, Option.some([older, `${folder}/link`, readOnly, idle, `${folder}/missing`]))]);
                assert.deepStrictEqual(all.filter(({ path }) => path.startsWith(folder)).map(Struct.pick(['pid', 'path'])), listed);
                assert.deepStrictEqual(named, [{ pid: child.pid, path: older, modified: DateTime.makeUnsafe(1000) }]);
            }),
        );

        it.effect(
            'signals every process of a tree, one that ended before included',
            Effect.fnUntraced(function* () {
                const child = yield* ready(start('sleep 30 & echo; wait'));
                const tree = yield* withEnded(child.pid);
                yield* ProcessTable.use(({ signal }) => signal(tree, 'SIGTERM'));
                assert.deepStrictEqual(yield* child.exitStatus, { _tag: 'Signaled', signal: 'SIGTERM' });
                const left = yield* read;
                assert.deepStrictEqual(
                    tree.filter(({ pid }) => Option.isSome(left.get(pid))),
                    [],
                );
            }),
        );

        it.effect(
            'neither measures, lists nor signals a process that took over the PID of one that ended',
            Effect.fnUntraced(function* () {
                const fs = yield* FileSystem.FileSystem;
                const file = yield* fs.makeTempFileScoped();
                const child = yield* ready(start('exec 3>>"$1"; count=0; while [ $count -lt 40000 ]; do count=$((count + 1)); done; echo; read -r line', file));
                const current = yield* processOf(child.pid);
                const former = { ...current, started: DateTime.subtract(current.started, { minutes: 1 }) };
                const { cpuTime, filesOpenForWrite, signal } = yield* ProcessTable;
                yield* signal([former], 'SIGKILL');
                assert.deepStrictEqual([yield* cpuTime([former]), yield* filesOpenForWrite([former], Option.none()), yield* child.isRunning], [Duration.zero, [], true]);
            }),
        );

        it.effect(
            'fails on a signal the system lacks',
            Effect.fnUntraced(function* () {
                const child = yield* ready(start('echo; read -r line'));
                const tree = yield* treeOf(child.pid);
                yield* Effect.flip(ProcessTable.use(({ signal }) => signal(tree, platform === 'linux' ? 'SIGINFO' : 'SIGSTKFLT')));
                assert.isTrue(yield* child.isRunning);
            }),
        );
    });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { conformance };
