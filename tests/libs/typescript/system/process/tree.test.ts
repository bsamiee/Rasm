import { layer as nodeServices } from '@effect/platform-node/NodeServices';
import { assert, describe, it } from '@effect/vitest';
import { assertDefined, assertNone, assertTrue } from '@effect/vitest/utils';
import { ProcessTree } from '@rasm/process/tree';
import { Array, ByteSize, DateTime, Duration, Effect, FileSystem, Number, Option, PlatformError, Ref, Sink, Stream } from 'effect';
import { ChildProcess, ChildProcessSpawner } from 'effect/process';

// --- [OPERATIONS] ----------------------------------------------------------------------

const encode = (text: string) => new TextEncoder().encode(text);

const makeHandle = (stdout: string, stderr: string, exitStatus: ChildProcessSpawner.ExitStatus) =>
    ChildProcessSpawner.makeHandle({
        pid: ChildProcessSpawner.ProcessId(1),
        exitCode: Effect.succeed(ChildProcessSpawner.ExitCode(exitStatus._tag === 'Exited' ? exitStatus.code : 1)),
        exitStatus: Effect.succeed(exitStatus),
        isRunning: Effect.succeed(false),
        kill: () => Effect.void,
        stdin: Sink.drain,
        stdout: Stream.make(encode(stdout)),
        stderr: Stream.make(encode(stderr)),
        all: Stream.empty,
        getInputFd: () => Sink.drain,
        getOutputFd: () => Stream.empty,
        unref: Effect.succeed(Effect.void),
    });

const makeFileInfo = (mtime: Date | undefined): FileSystem.File.Info => ({
    type: 'File',
    mtime: Option.fromUndefinedOr(mtime),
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

// --- [COMPOSITION] ---------------------------------------------------------------------

describe(ProcessTree, () => {
    it.effect(
        'reads ps with LC_ALL=C and args=, parses all CPU formats, and navigates subtree and ancestors',
        Effect.fnUntraced(function* () {
            const seen = yield* Ref.make<readonly ChildProcess.StandardCommand[]>([]);
            const psOutput = [
                '    0     0    00:00.00 kernel_task',
                '    1     0 1-02:03:04.50 /sbin/init --flag value',
                '   10     1    00:12.25 /usr/bin/parent --title a:b',
                '   20    10       01:02:03 /usr/bin/child arg1',
                '   30    20          00:05.00 /usr/bin/grandchild',
                '   40     1          00:01.00 /usr/bin/sibling',
                'malformed line ignored',
                '',
            ].join('\n');
            const spawner = ChildProcessSpawner.make((command) => Effect.as(ChildProcess.isStandardCommand(command) ? Ref.update(seen, Array.append(command)) : Effect.void, makeHandle(psOutput, '', { _tag: 'Exited', code: ChildProcessSpawner.ExitCode(0) })));
            const tree = yield* ProcessTree.read.pipe(Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, spawner));
            const [psCommand] = yield* Ref.get(seen);
            assertDefined(psCommand);
            assert.strictEqual(psCommand.command, 'ps');
            assert.deepStrictEqual(psCommand.args, ['-Aww', '-o', 'pid=,ppid=,time=,args=']);
            assert.strictEqual(psCommand.options.env?.['LC_ALL'], 'C');
            assert.strictEqual(tree.processes.length, 6);
            assert.deepStrictEqual(
                Option.map(tree.get(1), ({ cpu, command }) => ({ ms: Duration.toMillis(cpu), command })),
                Option.some({ ms: (1 * 86_400 + 2 * 3600 + 3 * 60 + 4) * 1000 + 500, command: '/sbin/init --flag value' }),
            );
            assertNone(tree.get(999));
            assert.deepStrictEqual(new ProcessTree({ processes: [] }).cpu, Duration.zero);

            const sub = tree.subtree(10);
            assertTrue(Option.isSome(sub));
            assert.deepStrictEqual(
                sub.value.processes.map(({ pid }) => pid).toSorted((a, b) => a - b),
                [10, 20, 30],
            );
            assert.strictEqual(Duration.toMillis(sub.value.cpu), 12_250 + (3600 + 120 + 3) * 1000 + 5000);
            assertNone(tree.subtree(999));

            assert.deepStrictEqual(
                Option.map(
                    tree.ancestor(30, ({ pid }) => pid === 10 || pid === 1),
                    ({ pid }) => pid,
                ),
                Option.some(10),
            );
            assertNone(tree.ancestor(10, ({ pid }) => pid === 10));
            assertNone(tree.ancestor(20, ({ pid }) => pid === 40 || pid === 30));
            assertNone(tree.ancestor(999, () => true));
        }),
    );

    it.effect(
        'parses lsof NUL records, passes -b -p pids, deduplicates stat calls, skips missing/denied/unmodified/orphan files, and sorts descending',
        Effect.fnUntraced(function* () {
            const seen = yield* Ref.make<readonly ChildProcess.StandardCommand[]>([]);
            const stated = yield* Ref.make<readonly string[]>([]);
            const lsofOutput = [
                'f1\0aw\0tREG\0n/tmp/before-owner.log\0',
                'p10\0R1\0',
                'f3\0aw\0tREG\0n/tmp/shared.log\0',
                'f4\0aw\0tREG\0n/tmp/shared.log\0',
                'f5\0ar\0tREG\0n/tmp/readonly.log\0',
                'f6\0au\0tCHR\0n/dev/tty\0',
                'f7\0au\0tREG\0n/tmp/missing.log\0',
                'f8\0aw\0tREG\0n/tmp/denied.log\0',
                'f9\0aw\0tREG\0n/tmp/no-mtime.log\0',
                'f10\0aw\0tREG\0n\0',
                'p20\0R10\0',
                'f3\0au\0tREG\0n/tmp/shared.log\0',
                'f4\0aw\0tREG\0n/tmp/newer.log\0',
                'p30\0',
                'f3\0aw\0tREG\0n/tmp/orphan.log\0',
            ].join('\n');
            const mtimes: Readonly<Record<string, Date>> = {
                '/tmp/shared.log': DateTime.toDate(DateTime.makeUnsafe('2026-01-01T00:00:10.000Z')),
                '/tmp/newer.log': DateTime.toDate(DateTime.makeUnsafe('2026-01-01T00:00:20.000Z')),
            };
            const spawner = ChildProcessSpawner.make((command) => Effect.as(ChildProcess.isStandardCommand(command) ? Ref.update(seen, Array.append(command)) : Effect.void, makeHandle(lsofOutput, '', { _tag: 'Exited', code: ChildProcessSpawner.ExitCode(0) })));
            const fs = FileSystem.make({
                ...FileSystem.makeNoop({}),
                stat: (path) =>
                    Ref.update(stated, Array.append(path)).pipe(
                        Effect.andThen(() => {
                            if (path === '/tmp/missing.log') {
                                return Effect.fail(PlatformError.systemError({ _tag: 'NotFound', module: 'FileSystem', method: 'stat', pathOrDescriptor: path }));
                            }
                            if (path === '/tmp/denied.log') {
                                return Effect.fail(PlatformError.systemError({ _tag: 'PermissionDenied', module: 'FileSystem', method: 'stat', pathOrDescriptor: path }));
                            }
                            return Effect.succeed(makeFileInfo(mtimes[path]));
                        }),
                    ),
            });
            const tree = new ProcessTree({
                processes: [
                    { pid: 10, parent: 1, cpu: Duration.zero, command: 'a' },
                    { pid: 20, parent: 10, cpu: Duration.zero, command: 'b' },
                ],
            });
            const writes = yield* tree.openWrites().pipe(Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, spawner), Effect.provideService(FileSystem.FileSystem, fs));
            const [lsofCommand] = yield* Ref.get(seen);
            assertDefined(lsofCommand);
            assert.strictEqual(lsofCommand.command, 'lsof');
            assert.deepStrictEqual(lsofCommand.args, ['-w', '-n', '-P', '-F', 'pRftan0', '-b', '-p', '10,20']);
            assert.deepStrictEqual(writes, [
                { pid: 20, parent: 10, path: '/tmp/newer.log', modified: DateTime.makeUnsafe('2026-01-01T00:00:20.000Z') },
                { pid: 10, parent: 1, path: '/tmp/shared.log', modified: DateTime.makeUnsafe('2026-01-01T00:00:10.000Z') },
                { pid: 20, parent: 10, path: '/tmp/shared.log', modified: DateTime.makeUnsafe('2026-01-01T00:00:10.000Z') },
            ]);
            assert.deepStrictEqual((yield* Ref.get(stated)).toSorted(), ['/tmp/denied.log', '/tmp/missing.log', '/tmp/newer.log', '/tmp/no-mtime.log', '/tmp/shared.log']);
        }),
    );

    it.effect(
        'ProcessTree.openWrites deduplicates paths, filters missing files, and passes -- separator to lsof',
        Effect.fnUntraced(function* () {
            const seen = yield* Ref.make<readonly ChildProcess.StandardCommand[]>([]);
            const checked = yield* Ref.make<readonly string[]>([]);
            const lsofOutput = ['p55\0R1\0', 'f3\0aw\0tREG\0n/tmp/a.log\0', 'f4\0au\0tREG\0n/tmp/b.log\0'].join('\n');
            const mtimes: Readonly<Record<string, Date>> = {
                '/tmp/a.log': DateTime.toDate(DateTime.makeUnsafe('2026-01-01T00:00:05.000Z')),
                '/tmp/b.log': DateTime.toDate(DateTime.makeUnsafe('2026-01-01T00:00:15.000Z')),
            };
            const spawner = ChildProcessSpawner.make((command) => Effect.as(ChildProcess.isStandardCommand(command) ? Ref.update(seen, Array.append(command)) : Effect.void, makeHandle(lsofOutput, '', { _tag: 'Exited', code: ChildProcessSpawner.ExitCode(0) })));
            const fs = FileSystem.make({
                ...FileSystem.makeNoop({}),
                access: (path) => Ref.update(checked, Array.append(path)).pipe(Effect.andThen(() => (path in mtimes ? Effect.void : Effect.fail(PlatformError.systemError({ _tag: 'NotFound', module: 'FileSystem', method: 'access', pathOrDescriptor: path }))))),
                stat: (path) => Effect.succeed(makeFileInfo(mtimes[path])),
            });
            const writes = yield* ProcessTree.openWrites(['/tmp/a.log', '/tmp/missing.log', '/tmp/a.log', '/tmp/b.log']).pipe(Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, spawner), Effect.provideService(FileSystem.FileSystem, fs));
            const [lsofCommand] = yield* Ref.get(seen);
            assertDefined(lsofCommand);
            assert.strictEqual(lsofCommand.command, 'lsof');
            assert.deepStrictEqual(lsofCommand.args, ['-w', '-n', '-P', '-F', 'pRftan0', '--', '/tmp/a.log', '/tmp/b.log']);
            assert.deepStrictEqual((yield* Ref.get(checked)).toSorted(), ['/tmp/a.log', '/tmp/b.log', '/tmp/missing.log']);
            assert.deepStrictEqual(writes, [
                { pid: 55, parent: 1, path: '/tmp/b.log', modified: DateTime.makeUnsafe('2026-01-01T00:00:15.000Z') },
                { pid: 55, parent: 1, path: '/tmp/a.log', modified: DateTime.makeUnsafe('2026-01-01T00:00:05.000Z') },
            ]);
        }),
    );

    it.effect(
        'treats lsof exit 1 with empty stderr as empty, fails on exit 2, stderr, signal, or non-missing stat error, and skips spawn on empty inputs',
        Effect.fnUntraced(function* () {
            const spawned = yield* Ref.make(0);
            const neverSpawn = ChildProcessSpawner.make(() => Effect.as(Ref.update(spawned, Number.increment), makeHandle('', '', { _tag: 'Exited', code: ChildProcessSpawner.ExitCode(0) })));
            const emptyTreeWrites = yield* new ProcessTree({ processes: [] }).openWrites().pipe(Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, neverSpawn), Effect.provideService(FileSystem.FileSystem, FileSystem.makeNoop({})));
            const emptyPathWrites = yield* ProcessTree.openWrites(['/no/such/file']).pipe(
                Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, neverSpawn),
                Effect.provideService(FileSystem.FileSystem, FileSystem.make({ ...FileSystem.makeNoop({}), access: () => Effect.fail(PlatformError.systemError({ _tag: 'NotFound', module: 'FileSystem', method: 'access' })) })),
            );
            assert.deepStrictEqual([emptyTreeWrites, emptyPathWrites, yield* Ref.get(spawned)], [[], [], 0]);

            const tree = new ProcessTree({ processes: [{ pid: 99, parent: 1, cpu: Duration.zero, command: 'x' }] });
            const exitOneClean = yield* tree.openWrites().pipe(
                Effect.provideService(
                    ChildProcessSpawner.ChildProcessSpawner,
                    ChildProcessSpawner.make(() => Effect.succeed(makeHandle('', '', { _tag: 'Exited', code: ChildProcessSpawner.ExitCode(1) }))),
                ),
                Effect.provideService(FileSystem.FileSystem, FileSystem.makeNoop({})),
            );
            const exitTwoClean = yield* Effect.flip(
                tree.openWrites().pipe(
                    Effect.provideService(
                        ChildProcessSpawner.ChildProcessSpawner,
                        ChildProcessSpawner.make(() => Effect.succeed(makeHandle('', '', { _tag: 'Exited', code: ChildProcessSpawner.ExitCode(2) }))),
                    ),
                    Effect.provideService(FileSystem.FileSystem, FileSystem.makeNoop({})),
                ),
            );
            const exitOneStderr = yield* Effect.flip(
                tree.openWrites().pipe(
                    Effect.provideService(
                        ChildProcessSpawner.ChildProcessSpawner,
                        ChildProcessSpawner.make(() => Effect.succeed(makeHandle('', 'lsof: bad option', { _tag: 'Exited', code: ChildProcessSpawner.ExitCode(1) }))),
                    ),
                    Effect.provideService(FileSystem.FileSystem, FileSystem.makeNoop({})),
                ),
            );
            const signaled = yield* Effect.flip(
                tree.openWrites().pipe(
                    Effect.provideService(
                        ChildProcessSpawner.ChildProcessSpawner,
                        ChildProcessSpawner.make(() => Effect.succeed(makeHandle('', '', { _tag: 'Signaled', signal: 'SIGKILL' }))),
                    ),
                    Effect.provideService(FileSystem.FileSystem, FileSystem.makeNoop({})),
                ),
            );
            const badStat = yield* Effect.flip(
                tree.openWrites().pipe(
                    Effect.provideService(
                        ChildProcessSpawner.ChildProcessSpawner,
                        ChildProcessSpawner.make(() => Effect.succeed(makeHandle('p99\0R1\0\nf3\0aw\0tREG\0n/tmp/bad.log\0', '', { _tag: 'Exited', code: ChildProcessSpawner.ExitCode(0) }))),
                    ),
                    Effect.provideService(
                        FileSystem.FileSystem,
                        FileSystem.make({
                            ...FileSystem.makeNoop({}),
                            stat: (path) => Effect.fail(PlatformError.systemError({ _tag: 'BadResource', module: 'FileSystem', method: 'stat', pathOrDescriptor: path })),
                        }),
                    ),
                ),
            );
            assert.deepStrictEqual(exitOneClean, []);
            assertTrue(exitTwoClean._tag === 'ExitError');
            assert.deepStrictEqual(exitTwoClean.reason, { _tag: 'Exited', code: 2 });
            assertTrue(exitOneStderr._tag === 'ExitError');
            assert.deepStrictEqual(exitOneStderr.reason, { _tag: 'Exited', code: 1 });
            assertTrue(signaled._tag === 'ExitError');
            assert.deepStrictEqual(signaled.reason, { _tag: 'Signaled', signal: 'SIGKILL' });
            assertTrue(badStat._tag === 'PlatformError');
            assert.strictEqual(badStat.reason._tag, 'BadResource');
        }),
    );

    it.layer(nodeServices, { excludeTestServices: true })('live OS tree', (suite) => {
        suite.effect(
            'finds the current process in the live OS process table',
            Effect.fnUntraced(function* () {
                const tree = yield* ProcessTree.read;
                assert.isTrue(Option.isSome(tree.get(process.pid)));
                assert.isTrue(Option.isSome(tree.subtree(process.pid)));
            }),
        );
    });
});
