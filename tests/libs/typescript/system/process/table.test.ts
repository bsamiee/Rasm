import { symlink } from 'node:fs/promises';
import { layer as nodeServices } from '@effect/platform-node/NodeServices';
import { assert, describe, it } from '@effect/vitest';
import { runProcess } from '@rasm/process/run';
import { ProcessTable } from '@rasm/process/table';
import { processTableCases } from '@rasm/testing-process/process-table-cases';
import { Array, DateTime, Duration, Effect, FileSystem, Layer, Option, PlatformError, Record, Ref, Schema, Stream, Struct } from 'effect';
import { ChildProcess, ChildProcessSpawner } from 'effect/process';
import { Assert } from 'effect/testing';

// --- [FIXTURES] ------------------------------------------------------------------------

const encodeRusage = Schema.encodeSync(Schema.fromJsonString(Schema.Struct({ timebase: Schema.Uint8ArrayFromBase64, usage: Schema.Uint8ArrayFromBase64.pipe(Schema.NullOr, Schema.Array) })));
const rusage = (user: bigint, system: bigint) => new Uint8Array(new BigUint64Array([0n, 0n, user, system, ...Array.replicate(0n, 8)]).buffer);
const failing = (reason: PlatformError.SystemErrorTag, cause?: unknown) => Effect.fail(PlatformError.systemError({ _tag: reason, module: 'host', method: 'read', cause }));

const fakeTable = (answers: Record.ReadonlyRecord<string, { readonly stdout?: string; readonly stderr?: string; readonly code?: number }>, files: Partial<FileSystem.FileSystem> = {}) =>
    Effect.map(Ref.make<readonly (readonly string[])[]>([]), (commands) => ({
        commands: Ref.get(commands),
        layer: Layer.provide(ProcessTable.layer, [
            Layer.succeed(FileSystem.FileSystem, FileSystem.make(FileSystem.makeNoop({ access: (path) => (path.startsWith('/proc') ? failing('NotFound') : Effect.void), realPath: (path) => (path === '/missing.log' ? failing('NotFound') : Effect.succeed(path)), ...files }))),
            ChildProcessSpawner.ChildProcessSpawner.pipe(
                Effect.map((node) =>
                    ChildProcessSpawner.make((command) => {
                        const words = ChildProcess.isStandardCommand(command) ? [command.command, ...command.args.map(String)] : [];
                        return Option.match(Record.get(answers, words[0] ?? ''), {
                            onNone: () => failing('NotFound'),
                            onSome: ({ stdout = '', stderr = '', code = 0 }) => Effect.andThen(Ref.update(commands, Array.append(words)), node.spawn(ChildProcess.make('/bin/sh', ['-c', 'cat; printf %s "$1" >&2; exit "$2"', 'sh', stderr, `${code}`], { stdin: Stream.encodeText(Stream.make(stdout)) }))),
                        });
                    }),
                ),
                Layer.effect(ChildProcessSpawner.ChildProcessSpawner),
                Layer.provide(nodeServices),
            ),
        ]),
    }));

const BOOT_ID = '/proc/sys/kernel/random/boot_id';
const STARTED = DateTime.makeUnsafe('2026-12-18T04:39:00.000Z');
const row = (pid: number) => ({ pid, instance: `${DateTime.toEpochMillis(STARTED) / 1000}` });
const ps = (...pids: readonly number[]) => ({ stdout: pids.map((pid) => `${pid} 1 Fri Dec 18 04:39:00 2026 worker\n`).join('') });

const file = (seconds: number) =>
    FileSystem.FileSystem.use((fs) => fs.stat(process.execPath)).pipe(
        Effect.map((info) => ({ ...info, mtime: Option.map(DateTime.make(seconds * 1000), DateTime.toDate) })),
        Effect.provide(nodeServices),
    );

// --- [TESTS] ---------------------------------------------------------------------------

processTableCases(ProcessTable.layer);

describe(ProcessTable, () => {
    it.effect(
        'reads padded rows with their start in UTC, keeps the spacing inside a command, and drops lines that are no row',
        Effect.fnUntraced(function* () {
            const { layer } = yield* fakeTable({ ps: { stdout: '    1     0 Fri Dec 18 04:39:00 2026     (launchd)\nnot a process row\n   20     1 Mon Jan  5 08:07:06 2026 /usr/bin/child  --title a:b\n   30     1 not-a-date /usr/bin/other\n' } });
            assert.deepStrictEqual(yield* ProcessTable.use(({ processes }) => processes).pipe(Effect.provide(layer)), [
                { pid: 1, instance: '1797568740', parentPid: 0, started: DateTime.makeUnsafe('2026-12-18T04:39:00.000Z'), commandLine: '(launchd)' },
                { pid: 20, instance: '1767600426', parentPid: 1, started: DateTime.makeUnsafe('2026-01-05T08:07:06.000Z'), commandLine: '/usr/bin/child  --title a:b' },
            ]);
        }),
    );

    it.effect.each(process.platform === 'linux' ? ['/proc'] : [])(
        'states what ps states of a program whose name looks like the fields behind it, and its CPU time',
        Effect.fnUntraced(
            function* () {
                const folder = yield* FileSystem.FileSystem.use((fs) => fs.makeTempDirectoryScoped());
                const program = `${folder}/a) R 1 2 (b`;
                yield* Effect.promise(() => symlink('/bin/sh', program));
                const child = yield* ChildProcess.make(program, ['-c', 'count=0; while [ $count -lt 40000 ]; do count=$((count + 1)); done; echo; read -r line']);
                yield* Stream.runHead(child.stdout);
                const { cpuTime, processes } = yield* ProcessTable;
                const listed = (yield* processes).filter(({ pid }) => pid === child.pid);
                const { text } = yield* runProcess(['ps', '-ww', '-o', 'ppid=,lstart=,args=', '-p', `${child.pid}`], { env: { LC_ALL: 'C', TZ: 'UTC' } });
                const { parent, started = '', command = '' } = Option.getOrThrow(Option.fromNullishOr(/^ *(?<parent>\d+) (?<started>.{24}) (?<command>.*)$/v.exec(text)?.groups));
                assert.deepStrictEqual(listed.map(Struct.omit(['instance'])), [{ pid: child.pid, parentPid: Number(parent), started: DateTime.makeUnsafe(`${started} UTC`), commandLine: command }]);
                const spent = yield* cpuTime(listed);
                assert.isTrue(Duration.between(spent, { minimum: Duration.millis(10), maximum: Duration.seconds(5) }));
            },
            Effect.provide(ProcessTable.layer.pipe(Layer.provideMerge(nodeServices))),
        ),
    );

    it.effect(
        'counts a process that ends between the opening and the read of its record as nothing, and fails on a record it cannot read',
        Effect.fnUntraced(function* () {
            const reading = (cause: NodeJS.ErrnoException) =>
                Effect.flatMap(fakeTable({}, { access: () => Effect.void, readFile: (path) => (path === BOOT_ID || path === '/proc/self/stat' ? Effect.succeed(new TextEncoder().encode('boot\n')) : failing('Unknown', cause)) }), ({ layer }) =>
                    ProcessTable.use(({ cpuTime }) => cpuTime([row(1)])).pipe(Effect.provide(layer)),
                );
            assert.deepStrictEqual(yield* reading(Object.assign(new Error('read'), { code: 'ESRCH' })), Duration.zero);
            assert.strictEqual((yield* Effect.flip(reading(Object.assign(new Error('read'), { code: 'EMFILE' }))))._tag, 'PlatformError');
        }),
    );

    it.effect.each(process.platform === 'linux' ? ['/proc'] : [])(
        'reads a process whose files the file system refuses as it reads any other',
        Effect.fnUntraced(function* () {
            const refusing = Layer.effect(
                FileSystem.FileSystem,
                FileSystem.FileSystem.useSync((fs) => FileSystem.make({ ...fs, readFile: (path) => (path.startsWith(`/proc/${process.pid}/`) ? failing('PermissionDenied') : fs.readFile(path)) })),
            );
            const find = Effect.map(
                ProcessTable.use(({ processes }) => processes),
                Array.filter(({ pid }) => pid === process.pid),
            );
            const read = yield* Effect.provide(find, Layer.provide(ProcessTable.layer, nodeServices));

            assert.lengthOf(read, 1);
            assert.deepStrictEqual(yield* Effect.provide(find, ProcessTable.layer.pipe(Layer.provide(refusing), Layer.provide(nodeServices))), read);
        }),
    );

    it.effect.each(process.platform === 'linux' ? ['/proc'] : [])(
        'knows a process again after the system clock was set, and takes one of an earlier boot for another',
        Effect.fnUntraced(function* () {
            const system = yield* Ref.make({ ahead: 0, boot: '' });
            const table = Layer.provide(
                ProcessTable.layer,
                Layer.effect(
                    FileSystem.FileSystem,
                    FileSystem.FileSystem.useSync((fs) =>
                        FileSystem.make({
                            ...fs,
                            readFile: (path) =>
                                Effect.zipWith(fs.readFile(path), Ref.get(system), (bytes, { ahead, boot }) => {
                                    const text = new TextDecoder().decode(bytes);
                                    return new TextEncoder().encode(path === '/proc/stat' ? text.replace(/(?<=^btime )\d+/mv, (seconds) => `${Number(seconds) + ahead}`) : `${path === BOOT_ID ? boot : ''}${text}`);
                                }),
                        }),
                    ),
                ),
            );
            yield* Effect.gen(function* () {
                const written = yield* FileSystem.FileSystem.use((fs) => Effect.flatMap(fs.makeTempFileScoped(), fs.realPath));
                const child = yield* ChildProcess.make('/bin/sh', ['-c', 'exec 3>>"$1"; count=0; while [ $count -lt 40000 ]; do count=$((count + 1)); done; echo; read -r line', 'sh', written]);
                yield* Stream.runHead(child.stdout);
                const { processes, cpuTime, filesOpenForWrite, signal } = yield* ProcessTable;
                const find = Effect.map(processes, (listed) => listed.filter(({ pid }) => pid === child.pid));
                const before = yield* find;
                const ask = Effect.all({ hasRun: Effect.map(cpuTime(before), Duration.isGreaterThan(Duration.zero)), files: Effect.map(filesOpenForWrite(before), (files) => files.map(Struct.get('path'))) });
                yield* Ref.set(system, { ahead: 0, boot: 'earlier' });
                assert.deepStrictEqual(yield* Effect.andThen(signal(before, 'SIGKILL'), ask), { hasRun: false, files: [] });
                yield* Ref.set(system, { ahead: 3600, boot: '' });
                assert.deepStrictEqual(
                    (yield* find).map(({ started }) => started),
                    before.map(({ started }) => DateTime.add(started, { hours: 1 })),
                );
                assert.deepStrictEqual(yield* ask, { hasRun: true, files: [written] });
                yield* signal(before, 'SIGTERM');
                assert.deepStrictEqual(yield* Effect.timeout(child.exitStatus, '5 seconds'), { _tag: 'Signaled', signal: 'SIGTERM' });
            }).pipe(Effect.provide(Layer.provideMerge(table, nodeServices)));
        }),
    );

    it.effect(
        'asks ps where a program may read every record but its own, as in Claude Code, so that it finds itself too',
        Effect.fnUntraced(function* () {
            const { layer } = yield* fakeTable({ ps: ps(process.pid) }, { access: () => Effect.void, readFile: (path) => (path.startsWith('/proc/self/') ? failing('Unknown') : Effect.succeed(new TextEncoder().encode('boot\n'))) });
            const listed = yield* ProcessTable.use(({ processes }) => processes).pipe(Effect.provide(layer));
            assert.deepStrictEqual(listed.map(Struct.get('pid')), [process.pid]);
        }),
    );

    describe('without /proc', () => {
        it.effect(
            'reads the CPU time ps states where the system runs no JavaScript for Automation',
            Effect.fnUntraced(function* () {
                const { layer } = yield* fakeTable({ ps: { stdout: `${ps(10, 20, 30).stdout}   0:01.50\n  02:03:04\n1-00:00:01\n` } });
                assert.deepStrictEqual(yield* ProcessTable.use(({ cpuTime }) => cpuTime([10, 20, 30].map(row))).pipe(Effect.provide(layer)), Duration.fromInputUnsafe({ days: 1, hours: 2, minutes: 3, seconds: 6.5 }));
            }),
        );

        it.effect(
            'converts Mach ticks by the timebase and counts an ended process as nothing',
            Effect.fnUntraced(function* () {
                const { layer } = yield* fakeTable({ ps: ps(10, 20, 30), osascript: { stdout: encodeRusage({ timebase: new Uint8Array(new Uint32Array([125, 3]).buffer), usage: [rusage(2400n, 600n), null, rusage(900n, 300n)] }) } });
                assert.deepStrictEqual(yield* ProcessTable.use(({ cpuTime }) => cpuTime([10, 20, 30].map(row))).pipe(Effect.provide(layer)), Duration.nanos(175_000n));
            }),
        );

        it.effect(
            'lists each regular file lsof states open for writing once for each process',
            Effect.fnUntraced(function* () {
                const stdout = ['p10\0\nf3\0aw\0tREG\0n/written.log\0\nf4\0aw\0tREG\0n/written.log\0\nf5\0au\0tREG\0n/updated.log\0\nf6\0ar\0tREG\0n/read.log\0\nf7\0au\0tCHR\0n/dev/tty\0', 'p20\0\nf3\0au\0tREG\0n/written.log\0\n'].join('\n');
                const { layer } = yield* fakeTable({ ps: ps(10, 20), lsof: { stdout } }, { stat: (path) => file(path === '/updated.log' ? 2 : 1) });
                assert.deepStrictEqual(yield* ProcessTable.use(({ filesOpenForWrite }) => filesOpenForWrite([10, 20].map(row))).pipe(Effect.provide(layer)), [
                    { pid: 10, path: '/updated.log', modified: DateTime.makeUnsafe(2000) },
                    { pid: 10, path: '/written.log', modified: DateTime.makeUnsafe(1000) },
                    { pid: 20, path: '/written.log', modified: DateTime.makeUnsafe(1000) },
                ]);
            }),
        );

        it.effect(
            'asks lsof for each stated file that exists once, and for none where all are missing',
            Effect.fnUntraced(function* () {
                const { commands, layer } = yield* fakeTable({ ps: ps(10), lsof: { code: 1 } }, { realPath: (path) => (path === '/missing.log' ? failing('NotFound') : Effect.succeed(`/real${path}`)) });
                const search = (...paths: readonly string[]) => ProcessTable.use(({ filesOpenForWrite }) => filesOpenForWrite([row(10)], paths)).pipe(Effect.provide(layer));
                assert.deepStrictEqual([yield* search('/missing.log'), yield* search('/a.log', '/missing.log', '/a.log', '/b.log')], [[], []]);
                assert.deepStrictEqual(
                    (yield* commands).filter(([program]) => program === 'lsof').map((words) => words.slice(words.indexOf('-a') + 1)),
                    [['/real/a.log', '/real/b.log']],
                );
            }),
        );

        it.effect.each([
            { code: 1, stderr: 'bad option' },
            { code: 2, stderr: '' },
        ])(
            'fails on exit $code of lsof with stderr "$stderr"',
            Effect.fnUntraced(function* ({ code, stderr }) {
                const { layer } = yield* fakeTable({ ps: ps(10), lsof: { code, stderr } });
                const refused = yield* ProcessTable.use(({ filesOpenForWrite }) => filesOpenForWrite([row(10)])).pipe(Effect.flip, Effect.provide(layer));
                Assert.hasTag(refused, 'ProcessError');
                assert.deepStrictEqual({ reason: refused.reason, stderr: refused.stderr }, { reason: { _tag: 'Exited', code }, stderr });
            }),
        );
    });

    it.effect.each([
        { name: 'takes a process that ended', shell: 'dash', code: 1, stderr: 'TERM: 1: kill: No such process\n\n', expected: 'Success' },
        { name: 'takes a process that ended', shell: 'bash', code: 1, stderr: 'TERM: line 1: kill: (10) - No such process\n', expected: 'Success' },
        { name: 'fails where a process refuses it beside one that took it', shell: 'bash', code: 0, stderr: 'TERM: line 1: kill: (20) - Operation not permitted\n', expected: 'Failure' },
        { name: 'fails where a process refuses it beside one that ended', shell: 'dash', code: 1, stderr: 'TERM: 1: kill: No such process\n\nTERM: 1: kill: Operation not permitted\n\n', expected: 'Failure' },
    ])(
        '$name, as $shell reports it',
        Effect.fnUntraced(function* ({ code, stderr, expected }) {
            const { layer } = yield* fakeTable({ ps: ps(10, 20), sh: { code, stderr } });
            const sent = yield* ProcessTable.use(({ signal }) => signal([10, 20].map(row), 'SIGTERM')).pipe(Effect.exit, Effect.provide(layer));
            assert.strictEqual(sent._tag, expected);
        }),
    );
});
