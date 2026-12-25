import { symlink } from 'node:fs/promises';
import { layer as nodeServices } from '@effect/platform-node/NodeServices';
import { assert, describe, it } from '@effect/vitest';
import { ProcessTable } from '@rasm/process/table';
import { Array, DateTime, Duration, Effect, FileSystem, Layer, Option, PlatformError, Record, Ref, Schema, Stream } from 'effect';
import { ChildProcess, ChildProcessSpawner } from 'effect/process';
import { Assert } from 'effect/testing';
import { conformance } from '#/conformance';

// --- [FIXTURES] ------------------------------------------------------------------------

const encodeRusage = Schema.encodeSync(Schema.fromJsonString(Schema.Struct({ timebase: Schema.Uint8ArrayFromBase64, usage: Schema.Uint8ArrayFromBase64.pipe(Schema.NullOr, Schema.Array) })));
const rusage = (user: bigint, system: bigint) => new Uint8Array(new BigUint64Array([0n, 0n, user, system, ...Array.replicate(0n, 8)]).buffer);
const failing = (reason: PlatformError.SystemErrorTag, cause?: unknown) => Effect.fail(PlatformError.systemError({ _tag: reason, module: 'FileSystem', method: 'read', cause }));

const answering = (answers: Record.ReadonlyRecord<string, { readonly stdout?: string; readonly stderr?: string; readonly code?: number }>, files: Partial<FileSystem.FileSystem> = {}) =>
    Effect.map(Ref.make<readonly (readonly string[])[]>([]), (asked) => ({
        asked: Ref.get(asked),
        layer: Layer.provide(ProcessTable.layer, [
            Layer.succeed(FileSystem.FileSystem, FileSystem.make(FileSystem.makeNoop({ access: (path) => (path.startsWith('/proc') ? failing('NotFound') : Effect.void), realPath: (path) => (path === '/missing.log' ? failing('NotFound') : Effect.succeed(path)), ...files }))),
            ChildProcessSpawner.ChildProcessSpawner.pipe(
                Effect.map((node) =>
                    ChildProcessSpawner.make((command) => {
                        const words = ChildProcess.isStandardCommand(command) ? [command.command, ...command.args.map(String)] : [];
                        const { stdout = '', stderr = '', code = 0 } = Option.getOrThrow(Record.get(answers, words[0] ?? ''));
                        return Effect.andThen(Ref.update(asked, Array.append(words)), node.spawn(ChildProcess.make('/bin/sh', ['-c', 'cat; printf %s "$1" >&2; exit "$2"', 'sh', stderr, `${code}`], { stdin: Stream.encodeText(Stream.make(stdout)) })));
                    }),
                ),
                Layer.effect(ChildProcessSpawner.ChildProcessSpawner),
                Layer.provide(nodeServices),
            ),
        ]),
    }));

const STARTED = DateTime.makeUnsafe('2026-12-18T04:39:00.000Z');
const row = (pid: number) => ({ pid, parent: 1, started: STARTED, command: 'worker' });
const ps = (...pids: readonly number[]) => ({ stdout: pids.map((pid) => `${pid} 1 Fri Dec 18 04:39:00 2026 worker\n`).join('') });

const file = (seconds: number) =>
    FileSystem.FileSystem.use((fs) => fs.stat(process.execPath)).pipe(
        Effect.map((info) => ({ ...info, mtime: Option.map(DateTime.make(seconds * 1000), DateTime.toDate) })),
        Effect.provide(nodeServices),
    );

// --- [TESTS] ---------------------------------------------------------------------------

conformance(ProcessTable.layer);

describe(ProcessTable, () => {
    it.effect(
        'reads padded rows with their start in UTC, keeps the spacing inside a command, and drops lines that are no row',
        Effect.fnUntraced(function* () {
            const { layer } = yield* answering({ ps: { stdout: '    1     0 Fri Dec 18 04:39:00 2026     (launchd)\nnot a process row\n   20     1 Mon Jan  5 08:07:06 2026 /usr/bin/child  --title a:b\n   30     1 not-a-date /usr/bin/other\n' } });
            assert.deepStrictEqual(yield* ProcessTable.use(({ processes }) => processes).pipe(Effect.provide(layer)), [
                { pid: 1, parent: 0, started: DateTime.makeUnsafe('2026-12-18T04:39:00.000Z'), command: '(launchd)' },
                { pid: 20, parent: 1, started: DateTime.makeUnsafe('2026-01-05T08:07:06.000Z'), command: '/usr/bin/child  --title a:b' },
            ]);
        }),
    );

    it.effect.skipIf(process.platform !== 'linux')(
        'reads the CPU time of a program whose name looks like the fields behind it',
        Effect.fnUntraced(
            function* () {
                const folder = yield* FileSystem.FileSystem.use((fs) => fs.makeTempDirectoryScoped());
                const program = `${folder}/a) R 1 2 (b`;
                yield* Effect.promise(() => symlink('/bin/sh', program));
                const child = yield* ChildProcess.make(program, ['-c', 'count=0; while [ $count -lt 40000 ]; do count=$((count + 1)); done; echo; read -r line']);
                yield* Stream.runHead(child.stdout);
                const { cpuTime, processes } = yield* ProcessTable;
                const spent = yield* cpuTime((yield* processes).filter(({ pid }) => pid === child.pid));
                assert.isTrue(Duration.between(spent, { minimum: Duration.millis(10), maximum: Duration.seconds(5) }));
            },
            Effect.provide(ProcessTable.layer.pipe(Layer.provideMerge(nodeServices))),
        ),
    );

    it.effect(
        'counts a process that ends between the opening and the read of its record as nothing, and fails on a record it cannot read',
        Effect.fnUntraced(function* () {
            const reading = (cause: NodeJS.ErrnoException) =>
                Effect.flatMap(answering({}, { access: () => Effect.void, readFile: (path) => (path === '/proc/stat' ? Effect.succeed(new TextEncoder().encode('btime 1\n')) : failing('Unknown', cause)) }), ({ layer }) => ProcessTable.use(({ cpuTime }) => cpuTime([row(1)])).pipe(Effect.provide(layer)));
            assert.deepStrictEqual(yield* reading(Object.assign(new Error('read'), { code: 'ESRCH' })), Duration.zero);
            assert.strictEqual((yield* Effect.flip(reading(Object.assign(new Error('read'), { code: 'EMFILE' }))))._tag, 'PlatformError');
        }),
    );

    describe('without /proc', () => {
        it.effect(
            'converts Mach ticks by the timebase and counts an ended process as nothing',
            Effect.fnUntraced(function* () {
                const { layer } = yield* answering({ ps: ps(10, 20, 30), osascript: { stdout: encodeRusage({ timebase: new Uint8Array(new Uint32Array([125, 3]).buffer), usage: [rusage(2400n, 600n), null, rusage(900n, 300n)] }) } });
                assert.deepStrictEqual(yield* ProcessTable.use(({ cpuTime }) => cpuTime([10, 20, 30].map(row))).pipe(Effect.provide(layer)), Duration.nanos(175_000n));
            }),
        );

        it.effect(
            'lists each regular file lsof states open for writing once for each process',
            Effect.fnUntraced(function* () {
                const stdout = ['p10\0\nf3\0aw\0tREG\0n/written.log\0\nf4\0aw\0tREG\0n/written.log\0\nf5\0au\0tREG\0n/updated.log\0\nf6\0ar\0tREG\0n/read.log\0\nf7\0au\0tCHR\0n/dev/tty\0', 'p20\0\nf3\0au\0tREG\0n/written.log\0\n'].join('\n');
                const { layer } = yield* answering({ ps: ps(10, 20), lsof: { stdout } }, { stat: (path) => file(path === '/updated.log' ? 2 : 1) });
                assert.deepStrictEqual(yield* ProcessTable.use(({ filesOpenForWrite }) => filesOpenForWrite([10, 20].map(row), Option.none())).pipe(Effect.provide(layer)), [
                    { pid: 10, path: '/updated.log', modified: DateTime.makeUnsafe(2000) },
                    { pid: 10, path: '/written.log', modified: DateTime.makeUnsafe(1000) },
                    { pid: 20, path: '/written.log', modified: DateTime.makeUnsafe(1000) },
                ]);
            }),
        );

        it.effect(
            'asks lsof for each stated file that exists once, and for none where all are missing',
            Effect.fnUntraced(function* () {
                const { asked, layer } = yield* answering({ ps: ps(10), lsof: { code: 1 } }, { realPath: (path) => (path === '/missing.log' ? failing('NotFound') : Effect.succeed(`/real${path}`)) });
                const search = (...paths: readonly string[]) => ProcessTable.use(({ filesOpenForWrite }) => filesOpenForWrite([row(10)], Option.some(paths))).pipe(Effect.provide(layer));
                assert.deepStrictEqual([yield* search('/missing.log'), yield* search('/a.log', '/missing.log', '/a.log', '/b.log')], [[], []]);
                assert.deepStrictEqual(
                    (yield* asked).filter(([program]) => program === 'lsof').map((words) => words.slice(words.indexOf('-a') + 1)),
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
                const { layer } = yield* answering({ ps: ps(10), lsof: { code, stderr } });
                const refused = yield* ProcessTable.use(({ filesOpenForWrite }) => filesOpenForWrite([row(10)], Option.none())).pipe(Effect.flip, Effect.provide(layer));
                Assert.hasTag(refused, 'ProcessError');
                assert.deepStrictEqual({ reason: refused.reason, stderr: refused.stderr }, { reason: { _tag: 'Exited', code }, stderr });
            }),
        );
    });

    it.effect(
        'fails where a process refuses the signal beside one that ended',
        Effect.fnUntraced(function* () {
            const send = (stderr: string) => Effect.flatMap(answering({ ps: ps(10, 20), kill: { code: 1, stderr } }), ({ layer }) => ProcessTable.use(({ signal }) => signal([10, 20].map(row), 'SIGTERM')).pipe(Effect.exit, Effect.provide(layer)));
            const gone = 'kill: (10): No such process\n';
            assert.deepStrictEqual([(yield* send(gone))._tag, (yield* send(`${gone}kill: (20): Operation not permitted\n`))._tag], ['Success', 'Failure']);
        }),
    );
});
