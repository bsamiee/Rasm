import { layer } from '@effect/platform-node/NodeServices';
import { assert, describe, it } from '@effect/vitest';
import { assertSome, assertTrue } from '@effect/vitest/utils';
import { ProcessTree } from '@rasm/process/tree';
import { Array, ByteSize, DateTime, Duration, Effect, FileSystem, Function, Number, Option, PlatformError, Predicate, Record, Ref, Schema } from 'effect';
import { ChildProcess, ChildProcessSpawner } from 'effect/process';
import { scriptedSpawner } from '#/scripted-spawner';

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeRusage = Schema.encodeEffect(Schema.fromJsonString(Schema.Struct({ timebase: Schema.Uint8ArrayFromBase64, usage: Schema.Uint8ArrayFromBase64.pipe(Schema.NullOr, Schema.Array) })));

// --- [FIXTURES] ------------------------------------------------------------------------

const EARLIER = DateTime.makeUnsafe('2026-01-01T00:00:10.000Z');
const LATER = DateTime.makeUnsafe('2026-01-01T00:00:20.000Z');
const SLEEPING = ['-e', 'setTimeout(() => {}, 60_000)'];
const ISOLATED = { extendEnv: false, env: {}, detached: false };
const CLOCK_TOLERANCE = Duration.seconds(2);

const row = (pid: number, parent: number, command = 'worker') => ({ pid, parent, command });

const TREE = new ProcessTree({ processes: [row(1, 0), row(10, 1), row(20, 10), row(30, 20), row(40, 1)] });

const modified = (mtime: DateTime.Utc | undefined) =>
    Effect.succeed<FileSystem.File.Info>({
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

const failing = (module: string, method: string, tag: PlatformError.SystemErrorTag) => Effect.fail(PlatformError.systemError({ _tag: tag, module, method }));

const scripted = Effect.fnUntraced(function* <A, E>(probe: Effect.Effect<A, E, ChildProcessSpawner.ChildProcessSpawner | FileSystem.FileSystem>, respond?: Parameters<typeof scriptedSpawner>[0], files: Partial<FileSystem.FileSystem> = {}) {
    const { commands, service } = yield* scriptedSpawner(respond);
    const value = yield* probe.pipe(Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, service), Effect.provideService(FileSystem.FileSystem, FileSystem.make(FileSystem.makeNoop({ stat: () => modified(EARLIER), ...files }))));
    return { value, commands: (yield* commands).filter(ChildProcess.isStandardCommand) };
});

const printing = (stdout: string) => () => Effect.succeed({ stdout });

const withoutOsascript =
    (reply: Effect.Success<ReturnType<NonNullable<Parameters<typeof scriptedSpawner>[0]>>>): NonNullable<Parameters<typeof scriptedSpawner>[0]> =>
    (command) =>
        ChildProcess.isStandardCommand(command) && command.command === 'osascript' ? failing('ChildProcess', 'spawn', 'NotFound') : Effect.succeed(reply);

const exiting = ({ code, stderr }: { readonly code: number; readonly stderr?: string | undefined }) => withoutOsascript({ stderr, exitStatus: { _tag: 'Exited', code: ChildProcessSpawner.ExitCode(code) } });

const rusage = (user: bigint, system: bigint) => new Uint8Array(new BigUint64Array([0n, 0n, user, system, ...Array.replicate(0n, 8)]).buffer);

// --- [TESTS] ---------------------------------------------------------------------------

describe(ProcessTree, () => {
    it.effect.each([
        { name: 'start times of no process', probe: scripted(ProcessTree.started([])), expected: new Map() },
        { name: 'CPU time of an empty tree', probe: scripted(new ProcessTree({ processes: [] }).cpu()), expected: Duration.zero },
        { name: 'files an empty tree writes', probe: scripted(new ProcessTree({ processes: [] }).openWrites()), expected: [] },
        { name: 'writers of a missing file', probe: scripted(ProcessTree.openWrites(['/tmp/missing.log'])), expected: [] },
    ])(
        'answers $name without a command',
        Effect.fnUntraced(function* ({ probe, expected }) {
            assert.deepStrictEqual<unknown>(yield* probe, { value: expected, commands: [] });
        }),
    );

    it.effect.each([
        { name: 'started', probe: scripted(ProcessTree.started([10]), exiting({ code: 1 })), expected: new Map() },
        { name: 'cpu', probe: scripted(TREE.cpu(), exiting({ code: 1 })), expected: Duration.zero },
        { name: 'openWrites', probe: scripted(TREE.openWrites(), exiting({ code: 1 })), expected: [] },
    ])(
        'takes a silent exit 1 in $name as no match',
        Effect.fnUntraced(function* ({ probe, expected }) {
            assert.deepStrictEqual((yield* probe).value, expected);
        }),
    );

    it.effect.each(
        [
            { code: 1, stderr: 'bad option' },
            { code: 2, stderr: '' },
        ].flatMap((exit) => [
            { name: 'started', ...exit, probe: scripted(Effect.flip(ProcessTree.started([10])), exiting(exit)) },
            { name: 'cpu', ...exit, probe: scripted(Effect.flip(TREE.cpu()), exiting(exit)) },
            { name: 'openWrites', ...exit, probe: scripted(Effect.flip(TREE.openWrites()), exiting(exit)) },
        ]),
    )(
        'fails $name on exit $code with stderr "$stderr"',
        Effect.fnUntraced(function* ({ probe, code, stderr }) {
            const { value } = yield* probe;
            assertTrue(value._tag === 'ExitError');
            assert.deepStrictEqual({ reason: value.reason, stderr: value.stderr }, { reason: { _tag: 'Exited', code }, stderr });
        }),
    );

    it.effect(
        'reads padded rows, keeps the spacing inside a command, and drops lines that are not rows',
        Effect.fnUntraced(function* () {
            const { value } = yield* scripted(ProcessTree.read, printing('    1     0 (launchd)\nnot a process row\n   20     1 /usr/bin/child  --title a:b\n'));
            assert.deepStrictEqual(value.processes, [row(1, 0, '(launchd)'), row(20, 1, '/usr/bin/child  --title a:b')]);
        }),
    );

    it.effect(
        'reads start times as UTC and drops a date it cannot parse',
        Effect.fnUntraced(function* () {
            const { value } = yield* scripted(ProcessTree.started([10, 20, 30]), printing('  10 Fri Dec 18 04:39:00 2026    \n  20 not-a-date\n  30 Mon Jan  5 08:07:06 2026\n'));
            assert.deepStrictEqual(
                value,
                new Map([
                    [10, DateTime.makeUnsafe('2026-12-18T04:39:00.000Z')],
                    [30, DateTime.makeUnsafe('2026-01-05T08:07:06.000Z')],
                ]),
            );
        }),
    );

    describe('ancestry', () => {
        it('answers nothing for a PID outside the tree', () => {
            assert.deepStrictEqual([TREE.get(999), TREE.subtree(999), TREE.ancestor(999, Function.constTrue)], [Option.none(), Option.none(), Option.none()]);
        });

        it('finds the nearest ancestor that matches', () => {
            assert.deepStrictEqual(
                TREE.ancestor(30, ({ pid }) => pid < 20),
                Option.some(row(10, 1)),
            );
        });

        it.prop(
            'agrees with a walk up the last row of each PID, through cycles, orphans, and self-parents',
            { links: Schema.Array(Schema.Struct({ pid: Schema.Int.check(Schema.isBetween({ minimum: 1, maximum: 8 })), parent: Schema.Int.check(Schema.isBetween({ minimum: 0, maximum: 9 })) })).check(Schema.isMaxLength(12)) },
            ({ links }) => {
                const rows = links.map(({ pid, parent }, index) => row(pid, parent, `row ${index}`));
                const last = new Map(rows.map((entry) => [entry.pid, entry]));
                const tree = new ProcessTree({ processes: rows });
                const lineage = (start: number) =>
                    Array.unfold({ pid: start, steps: last.size }, ({ pid, steps }) =>
                        Option.fromUndefinedOr(last.get(pid)).pipe(
                            Option.filter(() => steps > 0),
                            Option.map(({ parent }) => [pid, { pid: parent, steps: steps - 1 }] as const),
                        ),
                    );
                const pids = Array.sort(last.keys(), Number.Order);
                assert.deepStrictEqual(
                    pids.map((pid) => ({
                        entry: Option.getOrUndefined(tree.get(pid)),
                        members: Option.map(tree.subtree(pid), ({ processes }) =>
                            Array.sort(
                                processes.map((held) => held.pid),
                                Number.Order,
                            ),
                        ),
                        ancestors: pids.filter((other) => Option.isSome(tree.ancestor(pid, (held) => held.pid === other))),
                    })),
                    pids.map((pid) => ({ entry: last.get(pid), members: Option.some(pids.filter((other) => lineage(other).includes(pid))), ancestors: pids.filter((other) => other !== pid && lineage(pid).includes(other)) })),
                );
            },
        );
    });

    describe('cpu', () => {
        it.effect(
            'converts Mach ticks by the timebase, counting a repeated PID once and an exited one as nothing',
            Effect.fnUntraced(function* () {
                const usage: Record.ReadonlyRecord<string, Uint8Array | null> = { '10': rusage(2400n, 600n), '20': null, '30': rusage(900n, 300n) };
                const { value } = yield* scripted(new ProcessTree({ processes: [row(10, 1, 'old'), row(10, 1, 'new'), row(20, 1), row(30, 1)] }).cpu(), (command) =>
                    encodeRusage({ timebase: new Uint8Array(new Uint32Array([125, 3]).buffer), usage: ChildProcess.isStandardCommand(command) ? Array.getSomes(command.args.filter(Predicate.isString).map((word) => Record.get(usage, word))) : [] }).pipe(
                        Effect.orDie,
                        Effect.map((stdout) => ({ stdout })),
                    ),
                );
                assert.deepStrictEqual(value, Duration.nanos(175_000n));
            }),
        );

        it.effect(
            'sums the days, hours, minutes, and fractions ps prints where osascript is missing',
            Effect.fnUntraced(function* () {
                const { value } = yield* scripted(TREE.cpu(), withoutOsascript({ stdout: '  0:01.25\n01:02:03.50\n2-03:04:05\n' }));
                assert.deepStrictEqual(value, Duration.millis(187_569_750));
            }),
        );

        it.effect(
            'asks ps nothing when osascript is refused',
            Effect.fnUntraced(function* () {
                const { value, commands } = yield* scripted(Effect.flip(TREE.cpu()), () => failing('ChildProcess', 'spawn', 'PermissionDenied'));
                assertTrue(value._tag === 'PlatformError');
                assert.strictEqual(value.reason._tag, 'PermissionDenied');
                assert.deepStrictEqual(
                    commands.map(({ command }) => command),
                    ['osascript'],
                );
            }),
        );
    });

    describe('openWrites', () => {
        it.effect(
            'lists each regular file open for writing once per process that holds it, newest first, reading its time once',
            Effect.fnUntraced(function* () {
                const inspected = yield* Ref.make<readonly string[]>([]);
                const output = ['p10\0R1\0\nf3\0aw\0tREG\0n/tmp/written.log\0\nf4\0aw\0tREG\0n/tmp/written.log\0\nf5\0au\0tREG\0n/tmp/updated.log\0\nf6\0ar\0tREG\0n/tmp/read.log\0\nf7\0au\0tCHR\0n/dev/tty\0', 'p30\0\nf3\0aw\0tREG\0n/tmp/parentless.log\0', 'p20\0R10\0\nf3\0au\0tREG\0n/tmp/written.log\0'].join('\n');
                const { value } = yield* scripted(TREE.openWrites(), printing(output), { stat: (path) => Ref.update(inspected, Array.append(path)).pipe(Effect.andThen(modified(path === '/tmp/updated.log' ? LATER : EARLIER))) });
                assert.deepStrictEqual(value, [
                    { pid: 10, parent: 1, path: '/tmp/updated.log', modified: LATER },
                    { pid: 10, parent: 1, path: '/tmp/written.log', modified: EARLIER },
                    { pid: 20, parent: 10, path: '/tmp/written.log', modified: EARLIER },
                ]);
                assert.deepStrictEqual((yield* Ref.get(inspected)).toSorted(), ['/tmp/updated.log', '/tmp/written.log']);
            }),
        );

        it.effect.each([
            { name: 'gone', stat: () => failing('FileSystem', 'stat', 'NotFound') },
            { name: 'unreadable', stat: () => failing('FileSystem', 'stat', 'PermissionDenied') },
            { name: 'without a modification time', stat: () => modified(undefined) },
        ])(
            'skips a file that is $name and keeps the others',
            Effect.fnUntraced(function* ({ stat }) {
                const { value } = yield* scripted(TREE.openWrites(), printing('p10\0R1\0\nf3\0aw\0tREG\0n/tmp/skipped.log\0\nf4\0aw\0tREG\0n/tmp/kept.log\0'), { stat: (path) => (path === '/tmp/kept.log' ? modified(EARLIER) : stat()) });
                assert.deepStrictEqual(value, [{ pid: 10, parent: 1, path: '/tmp/kept.log', modified: EARLIER }]);
            }),
        );

        it.effect(
            'passes on any other failure to read a file',
            Effect.fnUntraced(function* () {
                const { value } = yield* scripted(Effect.flip(TREE.openWrites()), printing('p10\0R1\0\nf3\0aw\0tREG\0n/tmp/app.log\0'), { stat: () => failing('FileSystem', 'stat', 'BadResource') });
                assertTrue(value._tag === 'PlatformError');
                assert.strictEqual(value.reason._tag, 'BadResource');
            }),
        );

        it.effect(
            'puts each existing path once behind the separator that ends the options',
            Effect.fnUntraced(function* () {
                const { commands } = yield* scripted(ProcessTree.openWrites(['-p', '/tmp/missing.log', '-p', '/tmp/b.log']), printing(''), { access: (path) => (path === '/tmp/missing.log' || path.startsWith('/proc/') ? failing('FileSystem', 'access', 'NotFound') : Effect.void) });
                assert.deepStrictEqual(
                    commands.map(({ args }) => args.slice(args.indexOf('--') + 1)),
                    [['-p', '/tmp/b.log']],
                );
            }),
        );
    });

    it.layer(layer, { excludeTestServices: true })('operating system', (suite) => {
        suite.effect(
            'reads the parent and the whole command of a child',
            Effect.fnUntraced(function* () {
                const args = [...SLEEPING, 'x'.repeat(4096)];
                const { pid } = yield* ChildProcess.make(process.execPath, args, ISOLATED);
                assertSome((yield* ProcessTree.read).get(pid), row(pid, process.pid, [process.execPath, ...args].join(' ')));
            }),
        );

        suite.effect(
            'reads when a child started, and nothing of one that exited',
            Effect.fnUntraced(function* () {
                const exited = yield* ChildProcess.make(process.execPath, ['-e', ''], ISOLATED);
                yield* exited.exitStatus;
                const before = yield* DateTime.now;
                const { pid } = yield* ChildProcess.make(process.execPath, SLEEPING, ISOLATED);
                const after = yield* DateTime.now;
                const starts = yield* ProcessTree.started([pid, exited.pid]);
                assert.deepStrictEqual([...starts.keys()], [pid]);
                assert.isTrue(Option.exists(Option.fromUndefinedOr(starts.get(pid)), DateTime.between({ minimum: DateTime.subtractDuration(before, CLOCK_TOLERANCE), maximum: DateTime.addDuration(after, CLOCK_TOLERANCE) })));
                assert.deepStrictEqual(yield* ProcessTree.started([exited.pid]), new Map());
            }),
        );

        suite.effect(
            'finds the file this process writes beside one nothing has open and one that is missing',
            Effect.fnUntraced(function* () {
                const fs = yield* FileSystem.FileSystem;
                const directory = yield* Effect.flatMap(fs.makeTempDirectoryScoped(), fs.realPath);
                const path = `${directory}/open.log`;
                const idle = `${directory}/idle.log`;
                yield* fs.writeFileString(idle, 'idle');
                const file = yield* fs.open(path, { flag: 'w' });
                yield* file.writeAll(new TextEncoder().encode('pending'));
                const date = yield* fs.stat(path).pipe(
                    Effect.map(({ mtime }) => mtime),
                    Effect.flatMap(Effect.fromOption),
                );
                assert.deepStrictEqual(yield* ProcessTree.openWrites([path, idle, `${directory}/missing.log`]), [{ pid: process.pid, parent: process.ppid, path, modified: DateTime.fromDateUnsafe(date) }]);
            }),
        );

        suite.effect(
            'measures the CPU time this process reports about itself',
            Effect.fnUntraced(function* () {
                const reported = Effect.sync(() => {
                    const { user, system } = process.cpuUsage();
                    return Duration.micros(BigInt(user + system));
                });
                const before = yield* reported;
                const measured = yield* new ProcessTree({ processes: [row(process.pid, process.ppid)] }).cpu();
                const after = yield* reported;
                const resolution = process.platform === 'darwin' ? Duration.millis(10) : Duration.seconds(1);
                assert.isTrue(Duration.between(measured, { minimum: Duration.subtract(before, resolution), maximum: after }));
            }),
        );
    });
});
