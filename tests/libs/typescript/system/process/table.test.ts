import { Buffer } from 'node:buffer';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, describe, it } from '@effect/vitest';
import { ProcessTable } from '@rasm/process/table';
import { processTableCases } from '@rasm/testing-process/process-table-cases';
import { ByteSize, DateTime, Duration, Effect, FileSystem, Layer, Option, PlatformError, Record, Ref, Schema, Stream, Struct } from 'effect';
import { ChildProcess, ChildProcessSpawner } from 'effect/process';
import { Assert } from 'effect/testing';

// --- [FIXTURES] ------------------------------------------------------------------------

// --- [HOST]

const unavailable = (method: string, pathOrDescriptor: string, _tag: PlatformError.SystemErrorTag = 'NotFound', cause?: unknown) => Effect.fail(PlatformError.systemError({ _tag, module: 'host', method, pathOrDescriptor, cause }));

const host = (answers: Record.ReadonlyRecord<string, (words: readonly string[]) => { readonly stdout?: string; readonly stderr?: string; readonly code?: number }>, files: Partial<FileSystem.FileSystem> = {}) => {
    const programs = Layer.effect(
        ChildProcessSpawner.ChildProcessSpawner,
        Effect.map(ChildProcessSpawner.ChildProcessSpawner, ({ spawn }) =>
            ChildProcessSpawner.make((command) =>
                ChildProcess.isStandardCommand(command)
                    ? Option.match(Record.get(answers, command.command), {
                          onNone: () => unavailable('spawn', command.command),
                          onSome: (answer) => {
                              const { stdout = '', stderr = '', code = 0 } = answer(command.args.map(String));
                              return spawn(ChildProcess.make('/bin/sh', ['-c', 'cat; printf "%s" "$1" >&2; exit "$2"', command.command, stderr, String(code)], { stdin: Stream.encodeText(Stream.make(stdout)) }));
                          },
                      })
                    : Effect.die('Expected a single host command'),
            ),
        ),
    );
    return Layer.provide(ProcessTable.layer, [FileSystem.layerNoop(files), Layer.provide(programs, layer)]);
};

// --- [PROCFS]

const BOOT_ID = '/proc/sys/kernel/random/boot_id';
const PROC_STAT = '41 (job) R 8 41 41 0 -1 0 0 0 0 0 13 5 0 0 20 0 1 0 1234 0 0\n';
const clockTicks = (rate: number) => ({ getconf: (words: readonly string[]) => (words.includes('CLK_TCK') ? { stdout: `${rate}\n` } : { code: 1 }) });
const readText =
    (files: Record.ReadonlyRecord<string, string>): FileSystem.FileSystem['readFileString'] =>
    (path) =>
        Option.match(Record.get(files, path), { onNone: () => unavailable('readFileString', path), onSome: Effect.succeed });
const procFiles = (files: Record.ReadonlyRecord<string, string>) => ({ [BOOT_ID]: 'boot\n', '/proc/self/stat': PROC_STAT, '/proc/stat': 'btime 1000\n', ...files });

// --- [HOST_COMMANDS]

const STARTED = DateTime.makeUnsafe('2026-12-18T04:39:00.000Z');
const instance = (pid: number) => ({ pid, instance: String(DateTime.toEpochSeconds(STARTED)) });
const ps = (...pids: readonly number[]) => ({ stdout: pids.map((pid) => `${pid} 1 Fri Dec 18 04:39:00 2026 worker\n`).join('') });
const file = (modified: number, size: number, type: FileSystem.File.Info['type'] = 'File'): FileSystem.File.Info => ({
    type,
    mtime: Option.some(DateTime.toDateUtc(DateTime.makeUnsafe(modified))),
    dev: 0n,
    mode: 0o644,
    size: ByteSize.bytes(size),
    ...Struct.Record(['atime', 'birthtime', 'ino', 'nlink', 'uid', 'gid', 'rdev', 'blksize', 'blocks'], Option.none()),
});

// --- [TESTS] ---------------------------------------------------------------------------

processTableCases(ProcessTable.layer);

describe(ProcessTable, () => {
    // --- [PROCFS]

    it.effect(
        'reads birth and CPU time in host clock ticks and preserves a command’s final empty argument',
        Effect.fnUntraced(
            function* () {
                const { processes, cpuTime } = yield* ProcessTable;
                const snapshot = yield* processes;
                assert.deepStrictEqual(snapshot, [{ pid: 41, instance: 'boot:1234', parentPid: 8, started: DateTime.makeUnsafe(1_004_936), commandLine: '/bin/worker report\t  ' }]);
                assert.strictEqual(Duration.toMillis(yield* cpuTime(snapshot)), 72);
            },
            Effect.provide(host(clockTicks(250), { readDirectory: () => Effect.succeed(['41']), readFileString: readText(procFiles({ '/proc/41/stat': PROC_STAT.replace('(job)', '(job) R 1 (part)'), '/proc/41/cmdline': '/bin/worker\0report\t \0\0' })) })),
        ),
    );

    it.effect(
        'reads the auxiliary vector’s clock rate when getconf is unavailable',
        Effect.fnUntraced(
            function* () {
                const { cpuTime } = yield* ProcessTable;
                assert.strictEqual(Duration.toMillis(yield* cpuTime([{ pid: 41, instance: 'boot:1234' }])), 36);
            },
            Effect.provide(host({}, { readFileString: readText(procFiles({ '/proc/41/stat': PROC_STAT })), readFile: (path) => (path === '/proc/self/auxv' ? Effect.succeed(new Uint8Array(BigUint64Array.of(6n, 4096n, 17n, 500n, 0n, 0n).buffer)) : unavailable('readFile', path)) })),
        ),
    );

    it.effect(
        'uses boot and start ticks for identity even after the reported start time moves',
        Effect.fnUntraced(function* () {
            const system = yield* Ref.make({ boot: 'boot', seconds: 1000 });
            const table = host(clockTicks(100), { readDirectory: () => Effect.succeed(['41']), readFileString: (path) => Effect.flatMap(Ref.get(system), ({ boot, seconds }) => readText(procFiles({ [BOOT_ID]: `${boot}\n`, '/proc/stat': `btime ${seconds}\n`, '/proc/41/stat': PROC_STAT }))(path)) });
            yield* Effect.gen(function* () {
                const { processes, cpuTime, signal } = yield* ProcessTable;
                const original = yield* processes;
                yield* Ref.set(system, { boot: 'boot', seconds: 4600 });
                assert.deepStrictEqual((yield* processes).map(Struct.get('started')), [DateTime.makeUnsafe(4_612_340)]);
                assert.strictEqual(Duration.toMillis(yield* cpuTime(original)), 180);
                yield* Ref.set(system, { boot: 'next', seconds: 4600 });
                yield* signal(original, 'SIGKILL');
                assert.strictEqual(Duration.toMillis(yield* cpuTime(original)), 0);
            }).pipe(Effect.provide(table));
        }),
    );

    it.effect(
        'recovers denied proc records and leaves vanished records out of the snapshot',
        Effect.fnUntraced(function* () {
            const denied: Record.ReadonlyRecord<string, string> = { '/proc/41/stat': PROC_STAT, '/proc/41/cmdline': '/bin/worker\0' };
            const read = readText(procFiles({}));
            const table = host(
                {
                    ...clockTicks(100),
                    sh: (words) => ({
                        stdout: words
                            .flatMap((path) =>
                                Record.get(denied, path).pipe(
                                    Option.map((text) => Buffer.from(text).toString('base64')),
                                    Option.toArray,
                                ),
                            )
                            .join('\n'),
                    }),
                },
                { readDirectory: () => Effect.succeed(['40', '41']), readFileString: (path) => (Record.has(denied, path) ? unavailable('readFileString', path, 'PermissionDenied') : read(path)) },
            );

            const entries = yield* ProcessTable.use(Struct.get('processes')).pipe(Effect.provide(table));
            assert.deepStrictEqual(entries.map(Struct.pick(['pid', 'parentPid', 'commandLine'])), [{ pid: 41, parentPid: 8, commandLine: '/bin/worker' }]);
        }),
    );

    it.effect(
        'skips a process that exits while opening its record but propagates an exhausted descriptor table',
        Effect.fnUntraced(function* () {
            const read = readText(procFiles({}));
            const reading = (code: string) => ProcessTable.use(({ cpuTime }) => cpuTime([{ pid: 41, instance: 'boot:1234' }])).pipe(Effect.provide(host(clockTicks(100), { readFileString: (path) => (path === '/proc/41/stat' ? unavailable('readFileString', path, 'Unknown', { code }) : read(path)) })));

            assert.strictEqual(Duration.toMillis(yield* reading('ESRCH')), 0);
            const failure = yield* Effect.flip(reading('EMFILE'));
            Assert.hasTag(failure, 'PlatformError');
            assert.deepStrictEqual({ reason: failure.reason._tag, cause: failure.cause }, { reason: 'Unknown', cause: { code: 'EMFILE' } });
        }),
    );

    it.effect(
        'distinguishes a vanished owner from unreadable process metadata',
        Effect.fnUntraced(
            function* () {
                const table = yield* ProcessTable;
                assert.isTrue(Option.isNone(yield* table.instance(40)));
                const failure = yield* Effect.flip(table.instance(41));
                Assert.hasTag(failure, 'PlatformError');
                Assert.hasTag(failure.reason, 'InvalidData');
            },
            Effect.provide(host({}, { readFileString: readText(procFiles({ '/proc/41/stat': '41 (job) R' })) })),
        ),
    );

    // --- [PROCESS_LIST]

    it.effect(
        'falls back to ps when procfs denies the process its own record',
        Effect.fnUntraced(
            function* () {
                assert.deepStrictEqual(yield* ProcessTable.use(Struct.get('processes')), [
                    { ...instance(41), parentPid: 1, started: STARTED, commandLine: 'worker' },
                    { pid: 42, instance: '1767600426', parentPid: 41, started: DateTime.makeUnsafe('2026-01-05T08:07:06.000Z'), commandLine: '/bin/child  --title a:b' },
                ]);
            },
            Effect.provide(
                host(
                    { ps: () => ({ stdout: `  ${ps(41).stdout}  42   41 Mon Jan  5 08:07:06 2026 /bin/child  --title a:b\n43 41 Mon Jan  5 XX:07:06 2026 /bin/malformed\n` }) },
                    { readFileString: (path) => (path === '/proc/self/stat' ? unavailable('readFileString', path, 'PermissionDenied') : Effect.succeed('boot\n')) },
                ),
            ),
        ),
    );

    it.effect(
        'sums elapsed CPU fields from ps for current instances when osascript is absent',
        Effect.fnUntraced(
            function* () {
                const usage = yield* ProcessTable.use(({ cpuTime }) => cpuTime([instance(10), instance(20), instance(30), { ...instance(40), instance: 'earlier' }]));
                assert.strictEqual(Duration.toMillis(usage), 93_786_500);
            },
            Effect.provide(
                host({
                    ps: (words) => {
                        const selected = words[words.indexOf('-p') + 1]?.split(',') ?? [];
                        const times: Record.ReadonlyRecord<string, string> = { '10': '  0:01.50', '20': '  02:03:04', '30': '1-00:00:01', '40': '5:00' };
                        return words.includes('time=') ? { stdout: selected.flatMap((pid) => Option.toArray(Record.get(times, pid))).join('\n') } : ps(...selected.map(Number));
                    },
                }),
            ),
        ),
    );

    it.effect(
        'applies the Mach timebase to user and kernel ticks and skips ended rows',
        Effect.fnUntraced(
            function* () {
                assert.strictEqual(Duration.toNanosUnsafe(yield* ProcessTable.use(({ cpuTime }) => cpuTime([instance(10), instance(20), instance(30)]))), 175_000n);
            },
            Effect.provide(
                host({
                    ps: () => ps(10, 20, 30),
                    osascript: () => {
                        const record = (user: bigint, system: bigint) => {
                            const usage = Buffer.alloc(96);
                            usage.writeBigUInt64LE(user, 16);
                            usage.writeBigUInt64LE(system, 24);
                            return usage.toString('base64');
                        };
                        return { stdout: Schema.encodeSync(Schema.fromJsonString(Schema.Unknown))({ timebase: 'fQAAAAMAAAA=', usage: [record(2400n, 600n), null, record(900n, 300n)] }) };
                    },
                }),
            ),
        ),
    );

    // --- [OPEN_FILES]

    it.effect(
        'reads escaped lsof names and keeps each writable owner once',
        Effect.fnUntraced(function* () {
            const newline = '/logs/line\nbreak.log';
            const backslash = String.raw`/logs/line\nbreak.log`;
            const unicode = '/logs/café.log';
            const entry = (...fields: readonly string[]) => [...fields, ''].join('\0');
            const records: Record.ReadonlyRecord<string, FileSystem.File.Info> = { [newline]: file(2000, 2), [backslash]: file(1000, 3), [unicode]: file(500, 9), '/logs/read.log': file(3000, 4), '/dev/tty': file(4000, 0, 'CharacterDevice') };
            const table = host(
                {
                    ps: () => ps(10, 20),
                    lsof: () => ({
                        stdout: [
                            entry('p10'),
                            entry('f3', 'aw', 'tREG', `n${backslash}`),
                            entry('f4', 'au', 'tREG', `n${backslash}`),
                            entry('f5', 'ar', 'tREG', 'n/logs/read.log'),
                            entry('f6', 'aw', 'tCHR', 'n/dev/tty'),
                            entry('f7', 'aw', 'tREG', 'n/dev/tty'),
                            entry('p20'),
                            entry('f3', 'au', 'tREG', String.raw`n/logs/line\\nbreak.log`),
                            entry('f4', 'aw', 'tREG', `n${backslash}`),
                            entry('f5', 'aw', 'tREG', String.raw`n/logs/caf\xc3\xa9.log`),
                        ].join('\n'),
                    }),
                },
                { stat: (path) => Option.match(Record.get(records, path), { onNone: () => unavailable('stat', path), onSome: Effect.succeed }) },
            );
            const owners = yield* ProcessTable.use(({ filesOpenForWrite }) => filesOpenForWrite([instance(10), instance(20)])).pipe(Effect.provide(table));
            assert.sameDeepMembers(owners.slice(0, 2), [
                { pid: 10, path: newline, modified: DateTime.makeUnsafe(2000), size: ByteSize.bytes(2) },
                { pid: 20, path: newline, modified: DateTime.makeUnsafe(2000), size: ByteSize.bytes(2) },
            ]);
            assert.deepStrictEqual(owners.slice(2), [
                { pid: 20, path: backslash, modified: DateTime.makeUnsafe(1000), size: ByteSize.bytes(3) },
                { pid: 20, path: unicode, modified: DateTime.makeUnsafe(500), size: ByteSize.bytes(9) },
            ]);
        }),
    );

    it.effect(
        'keeps a path query empty after all its names disappear',
        Effect.fnUntraced(function* () {
            const target = '/logs/report.log';
            const link = '/logs/today.log';
            const table = host(
                { ps: () => ps(10), lsof: (words) => (words.includes(target) || !words.includes('-a') ? { stdout: `p10\0\nf3\0aw\0tREG\0n${target}\0\n` } : { code: 1 }) },
                { realPath: (path) => (path === target || path === link ? Effect.succeed(target) : unavailable('realPath', path)), stat: () => Effect.succeed(file(1000, 7)) },
            );
            const query = (paths: readonly string[]) => ProcessTable.use(({ filesOpenForWrite }) => filesOpenForWrite([instance(10)], paths)).pipe(Effect.provide(table));

            assert.deepStrictEqual(yield* query(['/logs/missing.log']), []);
            assert.deepStrictEqual(yield* query([target, link]), [{ pid: 10, path: target, modified: DateTime.makeUnsafe(1000), size: ByteSize.bytes(7) }]);
        }),
    );

    it.effect.each([
        { code: 1, stderr: 'bad option' },
        { code: 2, stderr: '' },
    ])(
        'propagates lsof exit $code with stderr "$stderr"',
        Effect.fnUntraced(function* ({ code, stderr }) {
            const table = host({ ps: () => ps(10), lsof: () => ({ code, stderr }) });
            const error = yield* ProcessTable.use(({ filesOpenForWrite }) => filesOpenForWrite([instance(10)])).pipe(Effect.flip, Effect.provide(table));
            Assert.hasTag(error, 'ProcessError');
            assert.deepStrictEqual({ reason: error.reason, stderr: error.stderr }, { reason: { _tag: 'Exited', code }, stderr });
        }),
    );

    // --- [SIGNALS]

    it.effect.each([
        { shell: 'dash', gone: 'TERM: 1: kill: No such process\n\n', denied: 'TERM: 1: kill: Operation not permitted\n' },
        { shell: 'bash', gone: 'TERM: line 1: kill: (10) - No such process\n', denied: 'TERM: line 1: kill: (20) - Operation not permitted\n' },
    ])(
        'tolerates a vanished PID but propagates a denied signal from $shell',
        Effect.fnUntraced(function* ({ gone, denied }) {
            const send = (code: number, stderr: string) => ProcessTable.use(({ signal }) => signal([instance(10), instance(20)], 'SIGTERM')).pipe(Effect.provide(host({ ps: () => ps(10, 20), sh: () => ({ code, stderr }) })));
            yield* send(1, gone);
            const failure = yield* Effect.flip(send(1, gone + denied));
            Assert.hasTag(failure, 'ProcessError');
            assert.deepStrictEqual({ reason: failure.reason, stderr: failure.stderr }, { reason: { _tag: 'Exited', code: 1 }, stderr: gone + denied });
            const partial = yield* Effect.flip(send(0, denied));
            Assert.hasTag(partial, 'ProcessError');
            assert.deepStrictEqual({ reason: partial.reason, stderr: partial.stderr }, { reason: { _tag: 'Exited', code: 0 }, stderr: denied });
        }),
    );
});
