import { platform } from 'node:process';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, layer as suite } from '@effect/vitest';
import { runProcess } from '@rasm/process/run';
import { ProcessTable } from '@rasm/process/table';
import { ProcessTree } from '@rasm/process/tree';
import { Arbitrary, Array, DateTime, Duration, Effect, FileSystem, Layer, Option, Schema, Stream, Struct } from 'effect';
import { ChildProcess } from 'effect/process';

// --- [TYPES] ---------------------------------------------------------------------------

const Step = Schema.TaggedUnion({ Start: {}, Read: {}, End: { at: Schema.Natural }, Signal: { at: Schema.Natural }, Reuse: {} });

// --- [FIXTURES] ------------------------------------------------------------------------

const RESOLUTION = Duration.seconds(2);
const TICK = Duration.millis(10);

const ownCpuTime = () => {
    const { user, system } = process.cpuUsage();
    return Duration.micros(BigInt(user + system));
};

const start = (script: string, ...words: readonly string[]) => ChildProcess.make('/bin/sh', ['-c', script, 'sh', ...words], { stdin: 'pipe', stderr: 'inherit', forceKillAfter: '1 second' });
const startReady = Effect.fnUntraced(function* (command: ChildProcess.Command) {
    const child = yield* command;
    yield* child.stdout.pipe(Stream.decodeText, Stream.splitLines, Stream.take(1), Stream.runDrain);
    return child;
});
const endedProcess = Effect.fnUntraced(function* () {
    const { pid, exitStatus } = yield* start('exit 0');
    yield* exitStatus;
    return { pid, instance: 'ended', parent: process.pid, started: yield* DateTime.now, command: 'sh' };
});
const list = ProcessTable.use(Struct.get('processes'));
const read = Effect.map(list, (processes) => new ProcessTree({ processes }));
const treeOf = Effect.fnUntraced(function* (pid: number) {
    const processes = yield* list;
    const tree = yield* Effect.fromOption(new ProcessTree({ processes }).subtree(pid));
    return processes.filter((listed) => Option.isSome(tree.get(listed.pid)));
});
const processOf = (pid: number) => Effect.flatMap(list, (processes) => Effect.fromOption(Array.findFirst(processes, (listed) => listed.pid === pid)));
const withEnded = (pid: number) => Effect.map(Effect.all([treeOf(pid), endedProcess()]), ([processes, gone]) => [...processes, gone]);

const former = <P extends { readonly instance: string }>(process: P) => ({ ...process, instance: `${process.instance}0` });
const pick = <A>(items: readonly A[], at: number) => {
    const index = at % items.length;
    return items.slice(index, index + 1);
};

// --- [TESTS] ---------------------------------------------------------------------------

const processTableCases = <E>(table: Layer.Layer<ProcessTable, E, Layer.Success<typeof layer>>) => {
    suite(Layer.provideMerge(table, layer), { excludeTestServices: true })('process table contract', (it) => {
        it.effect(
            'lists a child with its parent, start and whole command line, and nothing of one that ended',
            Effect.fnUntraced(function* () {
                const gone = yield* endedProcess();
                const words = ['two words', 'x'.repeat(4096)];
                const before = yield* DateTime.now;
                const child = yield* startReady(start('echo; read -r line', ...words));
                const after = yield* DateTime.now;
                const tree = yield* read;
                assert.deepStrictEqual(Option.map(tree.get(child.pid), Struct.pick(['parentPid', 'commandLine'])), Option.some({ parentPid: process.pid, commandLine: ['/bin/sh', '-c', 'echo; read -r line', 'sh', ...words].join(' ') }));
                assert.isTrue(Option.exists(tree.get(child.pid), ({ started }) => DateTime.between(started, { minimum: DateTime.subtractDuration(before, RESOLUTION), maximum: DateTime.addDuration(after, RESOLUTION) })));
                assert.deepStrictEqual(tree.get(gone.pid), Option.none());
            }),
        );

        it.effect(
            'names a process by the text a shell reads for it, so that a script and a program can store it for each other',
            Effect.fnUntraced(function* () {
                const child = yield* startReady(start('echo; read -r line'));
                const { text } = yield* runProcess([
                    '/bin/sh',
                    '-c',
                    `if [ -r "/proc/$1/stat" ]; then
  stat=$(cat "/proc/$1/stat")
  set -- \${stat##*) }
  echo "$(cat /proc/sys/kernel/random/boot_id):\${20}"
else
  date -j -u -f '%a %b %e %T %Y' "$(LC_ALL=C TZ=UTC ps -o lstart= -p "$1")" +%s
fi`,
                    'sh',
                    `${child.pid}`,
                ]);
                assert.strictEqual((yield* processOf(child.pid)).instance, text);
            }),
        );

        it.effect(
            'adds the CPU time of a tree younger than a second, counting an ended process as nothing',
            Effect.fnUntraced(function* () {
                const child = yield* startReady(start('count=0; while [ $count -lt 40000 ]; do count=$((count + 1)); done; echo; read -r line'));
                const { cpuTime } = yield* ProcessTable;
                const spent = yield* Effect.flatMap(withEnded(child.pid), cpuTime);
                assert.isTrue(Duration.between(spent, { minimum: TICK, maximum: Duration.seconds(5) }));
                const self = yield* processOf(process.pid);
                const before = ownCpuTime();
                const own = yield* cpuTime([self]);
                assert.isTrue(Duration.between(own, { minimum: Duration.subtract(before, Duration.times(TICK, 2)), maximum: ownCpuTime() }));
            }),
        );

        it.effect(
            'lists each file a tree holds open for writing once for each process, newest change first, under whatever name it is asked for, and no file it reads or that was removed',
            Effect.fnUntraced(function* () {
                const fs = yield* FileSystem.FileSystem;
                const folder = yield* Effect.flatMap(fs.makeTempDirectoryScoped(), fs.realPath);
                const older = `${folder}/older`;
                const newer = `${folder}/newer`;
                const readOnly = `${folder}/read`;
                const idle = `${folder}/idle`;
                const removed = `${folder}/removed`;
                yield* Effect.forEach([older, newer, readOnly, idle, removed], (path) => fs.writeFileString(path, path));
                yield* Effect.all([fs.utimes(older, 1, 1), fs.symlink(older, `${folder}/link`)]);
                const child = yield* startReady(start('exec 3>>"$1" 4<>"$2" 5<"$3" 6>>"$1" 7>>"$4"; echo; read -r line', older, newer, readOnly, removed));
                yield* fs.remove(removed);
                const tree = yield* withEnded(child.pid);
                const { filesOpenForWrite } = yield* ProcessTable;
                const listed = [
                    { pid: Number(child.pid), path: newer },
                    { pid: Number(child.pid), path: older },
                ];
                const [all, named] = yield* Effect.all([filesOpenForWrite(tree), filesOpenForWrite(tree, [older, `${folder}/link`, readOnly, idle, removed, `${folder}/missing`])]);
                assert.deepStrictEqual(all.filter(({ path }) => path.startsWith(folder)).map(Struct.pick(['pid', 'path'])), listed);
                assert.deepStrictEqual(named, [{ pid: child.pid, path: older, modified: DateTime.makeUnsafe(1000) }]);
            }),
        );

        it.effect(
            'signals every process of a tree, one that ended before included',
            Effect.fnUntraced(function* () {
                const child = yield* startReady(start('sleep 30 & echo; wait'));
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
                const child = yield* startReady(start('exec 3>>"$1"; count=0; while [ $count -lt 40000 ]; do count=$((count + 1)); done; echo; read -r line', file));
                const taken = former(yield* processOf(child.pid));
                const { cpuTime, filesOpenForWrite, signal } = yield* ProcessTable;
                yield* signal([taken], 'SIGKILL');
                assert.deepStrictEqual([yield* cpuTime([taken]), yield* filesOpenForWrite([taken]), yield* child.isRunning], [Duration.zero, [], true]);
            }),
        );

        it.effect.prop(
            'lists, searches and signals the processes a plain list holds, in any order of starts, ends, reads, signals and PIDs used again',
            { steps: Arbitrary.array(Arbitrary.schema(Step), { maxLength: 10 }) },
            Effect.fnUntraced(function* ({ steps }) {
                const { processes, filesOpenForWrite, signal } = yield* ProcessTable;
                const folder = yield* FileSystem.FileSystem.use((fs) => Effect.flatMap(fs.makeTempDirectoryScoped(), fs.realPath));
                const listed = Effect.map(
                    processes,
                    Array.filter(({ commandLine }) => commandLine.includes(folder)),
                );
                const open = Effect.fnUntraced(function* (path: string) {
                    const { pid, kill, exitStatus } = yield* startReady(start('exec 3>>"$1"; echo; read -r line', path));
                    return { pid: Number(pid), path, end: kill(), ended: exitStatus };
                });
                yield* Effect.reduce(
                    [Step.cases.Start.make({}), Step.cases.Start.make({}), Step.cases.Read.make({}), ...steps, Step.cases.Read.make({})],
                    () => ({ alive: Array.empty<Effect.Success<ReturnType<typeof open>>>(), known: Array.empty<Effect.Success<typeof listed>[number]>() }),
                    Effect.fnUntraced(function* ({ alive, known }, step, index) {
                        const next = yield* Step.match(step, {
                            Start: () => Effect.map(open(`${folder}/${index}`), (child) => ({ alive: [...alive, child], known })),
                            Read: () => Effect.map(listed, (found) => ({ alive, known: found })),
                            End: Effect.fnUntraced(function* ({ at }) {
                                const gone = pick(alive, at);
                                yield* Effect.forEach(gone, ({ end }) => end);
                                return { alive: Array.difference(alive, gone), known };
                            }),
                            Signal: Effect.fnUntraced(function* ({ at }) {
                                const asked = pick(known, at);
                                const gone = alive.filter(({ pid }) => asked.some((one) => one.pid === pid));
                                yield* Effect.andThen(
                                    signal(asked, 'SIGTERM'),
                                    Effect.forEach(gone, ({ ended }) => ended),
                                );
                                return { alive: Array.difference(alive, gone), known };
                            }),
                            Reuse: () => Effect.as(signal(known.map(former), 'SIGKILL'), { alive, known }),
                        });
                        const pids = next.known.map(Struct.get('pid'));
                        const [found, reused] = yield* Effect.all([filesOpenForWrite(next.known), filesOpenForWrite(next.known.map(former))]);
                        assert.deepStrictEqual(reused, []);
                        assert.sameDeepMembers(found.map(Struct.pick(['pid', 'path'])), next.alive.filter(({ pid }) => pids.includes(pid)).map(Struct.pick(['pid', 'path'])));
                        assert.includeMembers(pids, step._tag === 'Read' ? next.alive.map(Struct.get('pid')) : []);
                        assert.isTrue(step._tag !== 'Read' || pids.length === next.alive.length);
                        return next;
                    }),
                );
            }, Effect.scoped),
            { arbitrary: { runs: 12, concurrency: 4 } },
        );

        it.effect(
            'fails on a signal the system lacks',
            Effect.fnUntraced(function* () {
                const child = yield* startReady(start('echo; read -r line'));
                const tree = yield* treeOf(child.pid);
                yield* Effect.flip(ProcessTable.use(({ signal }) => signal(tree, platform === 'linux' ? 'SIGINFO' : 'SIGSTKFLT')));
                assert.isTrue(yield* child.isRunning);
            }),
        );
    });
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { processTableCases };
