import { layer } from '@effect/platform-node/NodeServices';
import { assert, describe, it } from '@effect/vitest';
import { assertDefined, assertTrue } from '@effect/vitest/utils';
import { ProcessTree } from '@rasm/process/tree';
import { ByteSize, DateTime, Duration, Effect, FileSystem, Number, Option, PlatformError, Sink, Stream } from 'effect';
import { ChildProcess, ChildProcessSpawner } from 'effect/process';
import { vi } from 'vitest';

// --- [CONSTANTS] -----------------------------------------------------------------------

const OK = { _tag: 'Exited', code: ChildProcessSpawner.ExitCode(0) } as const;
const EARLIER = DateTime.makeUnsafe('2026-01-01T00:00:10.000Z');
const LATER = DateTime.makeUnsafe('2026-01-01T00:00:20.000Z');

// --- [OPERATIONS] ----------------------------------------------------------------------

const row = (pid: number, parent: number, { seconds = 0, command = 'fixture' }: { readonly seconds?: number; readonly command?: string } = {}) => ({ pid, parent, cpu: Duration.seconds(seconds), command });

const tree = new ProcessTree({ processes: [row(1, 0, { seconds: 1 }), row(10, 1, { seconds: 2 }), row(20, 10, { seconds: 3 }), row(30, 20, { seconds: 5 }), row(40, 1, { seconds: 7 })] });

const replying = (stdout: string, stderr = '', status: ChildProcessSpawner.ExitStatus = OK) => {
    const handle = ChildProcessSpawner.makeHandle({
        pid: ChildProcessSpawner.ProcessId(1),
        exitCode: Effect.succeed(ChildProcessSpawner.ExitCode(status._tag === 'Exited' ? status.code : 1)),
        exitStatus: Effect.succeed(status),
        isRunning: Effect.succeed(false),
        kill: () => Effect.void,
        stdin: Sink.drain,
        stdout: Stream.make(new TextEncoder().encode(stdout)),
        stderr: Stream.make(new TextEncoder().encode(stderr)),
        all: Stream.empty,
        getInputFd: () => Sink.drain,
        getOutputFd: () => Stream.empty,
        unref: Effect.succeed(Effect.void),
    });

    const respond = vi.fn<Parameters<typeof ChildProcessSpawner.make>[0]>(() => Effect.succeed(handle));
    return { respond, service: ChildProcessSpawner.make(respond) };
};

const makeFileInfo = (mtime: DateTime.Utc | undefined): FileSystem.File.Info => ({
    type: 'File',
    mtime: Option.map(Option.fromUndefinedOr(mtime), DateTime.toDate),
    atime: Option.none(),
    birthtime: Option.none(),
    dev: 0n,
    ino: Option.none(),
    mode: 0o644,
    nlink: Option.none(),
    uid: Option.none(),
    gid: Option.none(),
    rdev: Option.none(),
    size: ByteSize.bytes(1),
    blksize: Option.none(),
    blocks: Option.none(),
});

const filesystem = (stat: FileSystem.FileSystem['stat']) => FileSystem.make(FileSystem.makeNoop({ stat }));

const errorAt = (tag: PlatformError.SystemErrorTag, path: string) => PlatformError.systemError({ _tag: tag, module: 'FileSystem', method: 'stat', pathOrDescriptor: path });

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(ProcessTree, () => {
    it.effect.each([
        { name: 'minutes and fractional seconds', line: '   10     1    00:12.25 /usr/bin/parent --title a:b', pid: 10, parent: 1, time: 12_250, command: '/usr/bin/parent --title a:b' },
        { name: 'hours', line: '   20    10    01:02:03 /usr/bin/child arg1', pid: 20, parent: 10, time: 3_723_000, command: '/usr/bin/child arg1' },
        { name: 'days with hours and fractional seconds', line: '    1     0 1-02:03:04.50 /sbin/init --flag value', pid: 1, parent: 0, time: 93_784_500, command: '/sbin/init --flag value' },
        { name: 'zero PID and zero CPU', line: '    0     0    00:00.00 kernel_task', pid: 0, parent: 0, time: 0, command: 'kernel_task' },
    ])(
        'parses ps $name',
        Effect.fnUntraced(function* ({ line, pid, parent, time, command }) {
            const observed = yield* ProcessTree.read.pipe(Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, replying(line).service));
            assert.deepStrictEqual(observed.processes, [{ pid, parent, cpu: Duration.millis(time), command }]);
        }),
    );

    it.effect(
        'requests an untruncated locale-independent process table',
        Effect.fnUntraced(function* () {
            const reply = replying('1 0 00:02.00 init\nmalformed line ignored\n2 1 00:01.00 worker\n');
            const observed = yield* ProcessTree.read.pipe(Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, reply.service));
            assert.deepStrictEqual(observed.processes, [row(1, 0, { seconds: 2, command: 'init' }), row(2, 1, { seconds: 1, command: 'worker' })]);
            const [call] = reply.respond.mock.calls;
            assertDefined(call);
            const [command] = call;
            assertTrue(ChildProcess.isStandardCommand(command));
            assert.strictEqual(command.command, 'ps');
            assert.deepStrictEqual(command.args, ['-Aww', '-o', 'pid=,ppid=,time=,args=']);
            assert.strictEqual(command.options.env?.['LC_ALL'], 'C');
        }),
    );

    it('gets the process by PID rather than parent', () => {
        assert.deepStrictEqual(tree.get(20), Option.some(row(20, 10, { seconds: 3 })));
    });

    it('returns no process for an absent PID', () => {
        assert.deepStrictEqual(tree.get(999), Option.none());
    });

    it('sums CPU over every process', () => {
        assert.strictEqual(Duration.toMillis(tree.cpu), 18_000);
    });

    it('gives an empty tree zero CPU', () => {
        assert.deepStrictEqual(new ProcessTree({ processes: [] }).cpu, Duration.zero);
    });

    it('includes all descendants but excludes other branches from a subtree', () => {
        const sub = tree.subtree(10);
        assertTrue(Option.isSome(sub));
        assert.deepStrictEqual(sub.value.processes.map(({ pid }) => pid).toSorted(Number.Order), [10, 20, 30]);
        assert.strictEqual(Duration.toMillis(sub.value.cpu), 10_000);
    });

    it('returns no subtree for an absent root', () => {
        assert.deepStrictEqual(tree.subtree(999), Option.none());
    });

    it.each([
        { name: 'nearest matching ancestor', pid: 30, matching: [10, 1], expected: Option.some(10) },
        { name: 'the process itself is excluded', pid: 10, matching: [10], expected: Option.none() },
        { name: 'siblings and descendants are excluded', pid: 20, matching: [40, 30], expected: Option.none() },
        { name: 'unknown root has no ancestors', pid: 999, matching: [1, 10], expected: Option.none() },
    ])('finds ancestors: $name', ({ pid, matching, expected }) => {
        assert.deepStrictEqual(
            Option.map(
                tree.ancestor(pid, (process) => matching.includes(process.pid)),
                (entry) => entry.pid,
            ),
            expected,
        );
    });

    it('does not follow edges to a missing parent', () => {
        const orphan = new ProcessTree({ processes: [row(20, 99), row(99_000, 0)] });
        assert.deepStrictEqual(
            orphan.ancestor(20, () => true),
            Option.none(),
        );
    });

    it('excludes a self-loop from ancestry', () => {
        const self = new ProcessTree({ processes: [row(10, 10)] });
        assert.deepStrictEqual(
            self.ancestor(10, () => true),
            Option.none(),
        );
    });

    it('visits each member of a cyclic parent chain only once', () => {
        const cyclic = new ProcessTree({ processes: [row(4, 6), row(5, 4), row(6, 5)] });
        const sub = cyclic.subtree(4);
        assertTrue(Option.isSome(sub));
        assert.deepStrictEqual(sub.value.processes.map(({ pid }) => pid).toSorted(Number.Order), [4, 5, 6]);
    });

    it('does not return the starting PID as its ancestor in a cycle', () => {
        const cyclic = new ProcessTree({ processes: [row(4, 6), row(5, 4), row(6, 5)] });
        assert.deepStrictEqual(
            cyclic.ancestor(4, ({ pid }) => pid === 4),
            Option.none(),
        );
    });

    it('uses the last row for a duplicate PID without retaining stale ancestry', () => {
        const duplicated = new ProcessTree({ processes: [row(1, 0), row(2, 0), row(10, 1, { seconds: 2, command: 'stale' }), row(10, 2, { seconds: 3, command: 'current' })] });
        assert.deepStrictEqual(duplicated.get(10), Option.some(row(10, 2, { seconds: 3, command: 'current' })));
        assert.deepStrictEqual(
            duplicated.ancestor(10, ({ pid }) => pid === 1),
            Option.none(),
        );
        assert.deepStrictEqual(
            duplicated.ancestor(10, ({ pid }) => pid === 2),
            Option.some(row(2, 0)),
        );
    });

    describe('openWrites', () => {
        it.effect(
            'requests NUL-delimited fields for the specified process IDs',
            Effect.fnUntraced(function* () {
                const reply = replying('');
                yield* tree.openWrites().pipe(
                    Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, reply.service),
                    Effect.provideService(
                        FileSystem.FileSystem,
                        filesystem(() => Effect.die('unexpected stat')),
                    ),
                );
                const [call] = reply.respond.mock.calls;
                assertDefined(call);
                const [command] = call;
                assertTrue(ChildProcess.isStandardCommand(command));
                assert.strictEqual(command.command, 'lsof');
                assert.deepStrictEqual(command.args, ['-w', '-n', '-P', '-F', 'pRftan0', '-b', '-p', '1,10,20,30,40']);
            }),
        );

        it.effect.each([
            { name: 'write-only regular file', fields: 'aw\0tREG\0n/tmp/fixture.log\0', expected: [{ pid: 10, parent: 1, path: '/tmp/fixture.log', modified: EARLIER }] },
            { name: 'read/write regular file', fields: 'au\0tREG\0n/tmp/fixture.log\0', expected: [{ pid: 10, parent: 1, path: '/tmp/fixture.log', modified: EARLIER }] },
            { name: 'read-only file', fields: 'ar\0tREG\0n/tmp/fixture.log\0', expected: [] },
            { name: 'character device', fields: 'au\0tCHR\0n/dev/tty\0', expected: [] },
            { name: 'empty name', fields: 'aw\0tREG\0n\0', expected: [] },
            { name: 'missing access mode', fields: 'tREG\0n/tmp/fixture.log\0', expected: [] },
        ])(
            'classifies $name by its lsof fields',
            Effect.fnUntraced(function* ({ fields, expected }) {
                const reply = replying(`p10\0R1\0\nf3\0${fields}`);
                const writes = yield* tree.openWrites().pipe(
                    Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, reply.service),
                    Effect.provideService(
                        FileSystem.FileSystem,
                        filesystem(() => EARLIER.pipe(makeFileInfo, Effect.succeed)),
                    ),
                );
                assert.deepStrictEqual(writes, expected);
            }),
        );

        it.effect.each([
            { name: 'file preceding its process record', output: 'f3\0aw\0tREG\0n/tmp/fixture.log\0' },
            { name: 'process record without parent', output: 'p30\0\nf3\0aw\0tREG\0n/tmp/fixture.log\0' },
            { name: 'parent of a previous process must not flow into a new one', output: 'p10\0R1\0\np30\0\nf3\0aw\0tREG\0n/tmp/fixture.log\0' },
        ])(
            'excludes an ownerless record: $name',
            Effect.fnUntraced(function* ({ output }) {
                const reply = replying(output);
                const writes = yield* tree.openWrites().pipe(
                    Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, reply.service),
                    Effect.provideService(
                        FileSystem.FileSystem,
                        filesystem(() => Effect.die('ownerless file was inspected')),
                    ),
                );
                assert.deepStrictEqual(writes, []);
            }),
        );

        it.effect(
            'deduplicates repeated file descriptors while preserving distinct owning processes and statting each path once',
            Effect.fnUntraced(function* () {
                const reply = replying('p10\0R1\0\nf3\0aw\0tREG\0n/tmp/shared.log\0\nf4\0aw\0tREG\0n/tmp/shared.log\0\np20\0R10\0\nf3\0au\0tREG\0n/tmp/shared.log\0');
                const stat = vi.fn<FileSystem.FileSystem['stat']>(() => EARLIER.pipe(makeFileInfo, Effect.succeed));
                const writes = yield* tree.openWrites().pipe(Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, reply.service), Effect.provideService(FileSystem.FileSystem, filesystem(stat)));
                assert.deepStrictEqual(
                    writes.toSorted((left, right) => Number.Order(left.pid, right.pid)),
                    [
                        { pid: 10, parent: 1, path: '/tmp/shared.log', modified: EARLIER },
                        { pid: 20, parent: 10, path: '/tmp/shared.log', modified: EARLIER },
                    ],
                );
                assert.deepStrictEqual(stat.mock.calls, [['/tmp/shared.log']]);
            }),
        );

        it.effect(
            'sorts files newest first even when lsof lists older files before newer ones',
            Effect.fnUntraced(function* () {
                const reply = replying('p10\0R1\0\nf3\0aw\0tREG\0n/tmp/older.log\0\nf4\0aw\0tREG\0n/tmp/newer.log\0');
                const mtimes = new Map([
                    ['/tmp/older.log', EARLIER],
                    ['/tmp/newer.log', LATER],
                ]);
                const writes = yield* tree.openWrites().pipe(
                    Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, reply.service),
                    Effect.provideService(
                        FileSystem.FileSystem,
                        filesystem((path) => Effect.succeed(makeFileInfo(mtimes.get(path)))),
                    ),
                );
                assert.deepStrictEqual(writes, [
                    { pid: 10, parent: 1, path: '/tmp/newer.log', modified: LATER },
                    { pid: 10, parent: 1, path: '/tmp/older.log', modified: EARLIER },
                ]);
            }),
        );

        it.effect.each([
            { name: 'missing path', tag: 'NotFound' as const },
            { name: 'permission denied', tag: 'PermissionDenied' as const },
        ])(
            'skips an unstatable file: $name',
            Effect.fnUntraced(function* ({ tag }) {
                const reply = replying('p10\0R1\0\nf3\0aw\0tREG\0n/tmp/fixture.log\0');
                const stat = vi.fn<FileSystem.FileSystem['stat']>((path) => Effect.fail(errorAt(tag, path)));
                const writes = yield* tree.openWrites().pipe(Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, reply.service), Effect.provideService(FileSystem.FileSystem, filesystem(stat)));
                assert.deepStrictEqual(stat.mock.calls, [['/tmp/fixture.log']]);
                assert.deepStrictEqual(writes, []);
            }),
        );

        it.effect(
            'skips a file with no modification time',
            Effect.fnUntraced(function* () {
                const reply = replying('p10\0R1\0\nf3\0aw\0tREG\0n/tmp/fixture.log\0');
                const stat = vi.fn<FileSystem.FileSystem['stat']>(() => Effect.succeed(makeFileInfo(undefined)));
                const writes = yield* tree.openWrites().pipe(Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, reply.service), Effect.provideService(FileSystem.FileSystem, filesystem(stat)));
                assert.deepStrictEqual(stat.mock.calls, [['/tmp/fixture.log']]);
                assert.deepStrictEqual(writes, []);
            }),
        );

        it.effect(
            'passes only unique existing paths after the option separator',
            Effect.fnUntraced(function* () {
                const reply = replying('p55\0R1\0\nf3\0aw\0tREG\0n/tmp/a.log\0\nf4\0au\0tREG\0n/tmp/b.log\0');
                const mtimes = new Map([
                    ['/tmp/a.log', EARLIER],
                    ['/tmp/b.log', LATER],
                ]);
                const access = vi.fn<FileSystem.FileSystem['access']>((path) =>
                    Effect.succeed(path).pipe(
                        Effect.filterOrFail(
                            (candidate) => mtimes.has(candidate),
                            () => PlatformError.systemError({ _tag: 'NotFound', module: 'FileSystem', method: 'access', pathOrDescriptor: path }),
                        ),
                        Effect.asVoid,
                    ),
                );
                const fs = FileSystem.make(FileSystem.makeNoop({ access, stat: (path) => Effect.succeed(makeFileInfo(mtimes.get(path))) }));
                const writes = yield* ProcessTree.openWrites(['/tmp/a.log', '/tmp/missing.log', '/tmp/a.log', '/tmp/b.log']).pipe(Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, reply.service), Effect.provideService(FileSystem.FileSystem, fs));
                const [call] = reply.respond.mock.calls;
                assertDefined(call);
                const [command] = call;
                assertTrue(ChildProcess.isStandardCommand(command));
                assert.strictEqual(command.command, 'lsof');
                assert.deepStrictEqual(command.args, ['-w', '-n', '-P', '-F', 'pRftan0', '--', '/tmp/a.log', '/tmp/b.log']);
                assert.deepStrictEqual(access.mock.calls.map(([path]) => path).toSorted(), ['/tmp/a.log', '/tmp/b.log', '/tmp/missing.log']);
                assert.deepStrictEqual(writes, [
                    { pid: 55, parent: 1, path: '/tmp/b.log', modified: LATER },
                    { pid: 55, parent: 1, path: '/tmp/a.log', modified: EARLIER },
                ]);
            }),
        );

        it.effect(
            'returns empty for an empty process tree without spawning lsof',
            Effect.fnUntraced(function* () {
                const reply = replying('');
                const writes = yield* new ProcessTree({ processes: [] }).openWrites().pipe(
                    Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, reply.service),
                    Effect.provideService(
                        FileSystem.FileSystem,
                        filesystem(() => Effect.die('unexpected stat')),
                    ),
                );
                assert.deepStrictEqual(reply.respond.mock.calls, []);
                assert.deepStrictEqual(writes, []);
            }),
        );

        it.effect.each([[], ['/tmp/missing.log']])(
            'returns empty without spawning lsof when no paths exist (%j)',
            Effect.fnUntraced(function* (paths) {
                const reply = replying('');
                const fs = FileSystem.make(FileSystem.makeNoop({ access: (path) => Effect.fail(PlatformError.systemError({ _tag: 'NotFound', module: 'FileSystem', method: 'access', pathOrDescriptor: path })) }));
                const writes = yield* ProcessTree.openWrites(paths).pipe(Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, reply.service), Effect.provideService(FileSystem.FileSystem, fs));
                assert.deepStrictEqual(reply.respond.mock.calls, []);
                assert.deepStrictEqual(writes, []);
            }),
        );

        it.effect(
            'treats lsof exit 1 with empty stderr as no open files',
            Effect.fnUntraced(function* () {
                const reply = replying('', '', { _tag: 'Exited', code: ChildProcessSpawner.ExitCode(1) });
                const writes = yield* tree.openWrites().pipe(
                    Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, reply.service),
                    Effect.provideService(
                        FileSystem.FileSystem,
                        filesystem(() => Effect.die('unexpected stat')),
                    ),
                );
                assert.deepStrictEqual(writes, []);
            }),
        );

        it.effect.each([
            { name: 'exit 2', stderr: '', status: { _tag: 'Exited', code: ChildProcessSpawner.ExitCode(2) } as const },
            { name: 'exit 1 with diagnostics', stderr: 'lsof: bad option', status: { _tag: 'Exited', code: ChildProcessSpawner.ExitCode(1) } as const },
            { name: 'signal', stderr: '', status: { _tag: 'Signaled', signal: 'SIGKILL' } as const },
        ])(
            'propagates lsof failure on $name',
            Effect.fnUntraced(function* ({ stderr, status }) {
                const error = yield* tree.openWrites().pipe(
                    Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, replying('', stderr, status).service),
                    Effect.provideService(
                        FileSystem.FileSystem,
                        filesystem(() => Effect.die('unexpected stat')),
                    ),
                    Effect.flip,
                );
                assertTrue(error._tag === 'ExitError');
                assert.deepStrictEqual(error.reason, status);
                assert.strictEqual(error.stderr, stderr);
            }),
        );

        it.effect(
            'propagates unexpected file stat errors',
            Effect.fnUntraced(function* () {
                const reply = replying('p10\0R1\0\nf3\0aw\0tREG\0n/tmp/fixture.log\0');
                const error = yield* tree.openWrites().pipe(
                    Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, reply.service),
                    Effect.provideService(
                        FileSystem.FileSystem,
                        filesystem((path) => Effect.fail(errorAt('BadResource', path))),
                    ),
                    Effect.flip,
                );
                assertTrue(error._tag === 'PlatformError');
                assert.strictEqual(error.reason._tag, 'BadResource');
            }),
        );
    });

    it.layer(layer, { excludeTestServices: true })('live own-process probes', (suite) => {
        suite.effect(
            'reads the current process with its actual parent',
            Effect.fnUntraced(function* () {
                const observed = yield* ProcessTree.read;
                const own = observed.get(process.pid);
                assertTrue(Option.isSome(own));
                assert.strictEqual(own.value.parent, process.ppid);
            }),
        );

        suite.effect(
            'finds the scoped temporary file open for writing in the current process',
            Effect.fnUntraced(function* () {
                const fs = yield* FileSystem.FileSystem;
                const path = yield* fs.makeTempFileScoped({ prefix: 'rasm-process-test-' }).pipe(Effect.flatMap(fs.realPath));
                const file = yield* fs.open(path, { flag: 'w' });
                yield* file.writeAll(new TextEncoder().encode('test fixture'));
                const { mtime } = yield* fs.stat(path);
                assertTrue(Option.isSome(mtime));
                const observed = yield* ProcessTree.openWrites([path]);
                assert.deepStrictEqual(observed, [{ pid: process.pid, parent: process.ppid, path, modified: DateTime.fromDateUnsafe(mtime.value) }]);
            }),
        );
    });
});
