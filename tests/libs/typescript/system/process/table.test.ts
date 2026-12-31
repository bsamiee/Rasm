import { Buffer } from 'node:buffer';
import { layer } from '@effect/platform-node/NodeServices';
import { assert, it } from '@effect/vitest';
import { assertNone, assertSome } from '@effect/vitest/utils';
import { ProcessTable } from '@rasm/process/table';
import { processTableCases } from '@rasm/testing-process/process-table-cases';
import { ByteSize, Context, DateTime, Duration, Effect, FileSystem, Layer, Option, PlatformError, Record, Ref, Schema, Stream, Struct } from 'effect';
import { ChildProcess, ChildProcessSpawner } from 'effect/process';
import { Assert } from 'effect/testing';

// --- [FIXTURES] ------------------------------------------------------------------------

// --- [HOST]

const unavailable = (method: string, pathOrDescriptor: string, _tag: PlatformError.SystemErrorTag = 'NotFound', cause?: unknown) => Effect.fail(PlatformError.systemError({ _tag, module: 'host', method, pathOrDescriptor, cause }));

const host = Effect.fnUntraced(function* (answers: Record.ReadonlyRecord<string, (words: readonly string[]) => { readonly stdout?: string; readonly stderr?: string; readonly code?: number }>, files: Partial<FileSystem.FileSystem> = {}) {
    const { spawn } = yield* ChildProcessSpawner.ChildProcessSpawner;
    const programs = ChildProcessSpawner.make((command) =>
        ChildProcess.isStandardCommand(command)
            ? Option.match(Record.get(answers, command.command), {
                  onNone: () => unavailable('spawn', command.command),
                  onSome: (answer) => {
                      const { stdout = '', stderr = '', code = 0 } = answer(command.args.map(String));
                      return spawn(ChildProcess.make('/bin/sh', ['-c', 'cat; printf "%s" "$1" >&2; exit "$2"', command.command, stderr, String(code)], { stdin: Stream.encodeText(Stream.make(stdout)) }));
                  },
              })
            : Effect.die('Expected a single host command'),
    );
    const table = Layer.provide(ProcessTable.layer, [FileSystem.layerNoop(files), Layer.succeed(ChildProcessSpawner.ChildProcessSpawner, programs)]);
    return Context.get(yield* Layer.build(table), ProcessTable);
});

// --- [PROCFS]

const BOOT_ID = '/proc/sys/kernel/random/boot_id';
const PROC_STAT = '41 (job) R 8 41 41 0 -1 0 0 0 0 0 13 5 0 0 20 0 1 0 1234 0 0\n';

const clock = { getconf: (words: readonly string[]) => (words.includes('CLK_TCK') ? { stdout: '250\n' } : { code: 1 }) };

const proc = (files: Record.ReadonlyRecord<string, string | ReturnType<FileSystem.FileSystem['readFileString']>>): FileSystem.FileSystem['readFileString'] => {
    const records: typeof files = { [BOOT_ID]: 'boot\n', '/proc/self/stat': PROC_STAT, '/proc/stat': 'btime 1000\n', ...files };
    return (path) => {
        const value = records[path];
        return typeof value === 'string' ? Effect.succeed(value) : (value ?? unavailable('readFileString', path));
    };
};

// --- [HOST_COMMANDS]

const STARTED = DateTime.makeUnsafe('2026-12-18T04:39:00.000Z');

const encode = Schema.encodeEffect(Schema.fromJsonString(Schema.Unknown));
const instance = (pid: number) => ({ pid, instance: String(DateTime.toEpochSeconds(STARTED)) });
const ps = (...pids: readonly number[]) => ({ stdout: pids.map((pid) => `${pid} 1 Fri Dec 18 04:39:00 2026 worker\n`).join('') });
const times = (...rows: readonly [number, string][]) => ({ stdout: rows.map(([pid, time]) => `${pid} Fri Dec 18 04:39:00 2026 ${time}\n`).join('') });

// --- [TESTS] ---------------------------------------------------------------------------

processTableCases(ProcessTable.layer);

it.layer(layer, { excludeTestServices: true })('ProcessTable', (suite) => {
    // --- [PROCFS]

    suite.effect(
        'lists zombies alongside stopped processes but returns only live owner identities',
        Effect.fnUntraced(function* () {
            const readFileString = proc({ '/proc/41/stat': PROC_STAT.replace(' R ', ' Z '), '/proc/42/stat': PROC_STAT.replace('41 (job) R', '42 (job) T') });
            const table = yield* host(clock, { readDirectory: () => Effect.succeed(['41', '42']), readFileString });
            assert.deepStrictEqual((yield* table.processes).map(Struct.get('pid')), [41, 42]);
            assertNone(yield* table.instance(41));
            assertSome(yield* table.instance(42), 'boot:1234');
        }),
    );

    suite.effect(
        'keeps the boot ID and start ticks across clock changes and drops earlier boots from sampling and signals',
        Effect.fnUntraced(function* () {
            const boot = yield* Ref.make({ id: 'boot', seconds: 1000 });
            const readFileString = proc({ [BOOT_ID]: Effect.map(Ref.get(boot), ({ id }) => `${id}\n`), '/proc/stat': Effect.map(Ref.get(boot), ({ seconds }) => `btime ${seconds}\n`), '/proc/41/stat': PROC_STAT.replace('(job)', '(job) R 1 (part)'), '/proc/41/cmdline': '/bin/worker\0report\t \0\0' });
            const { processes, cpuTime, signal } = yield* host(clock, { readDirectory: () => Effect.succeed(['41']), readFileString });
            const original = yield* processes;
            assert.deepStrictEqual(original, [{ pid: 41, instance: 'boot:1234', parentPid: 8, started: DateTime.makeUnsafe(1_004_936), commandLine: '/bin/worker report\t  ' }]);
            yield* Ref.set(boot, { id: 'boot', seconds: 4600 });
            assert.deepStrictEqual((yield* processes).map(Struct.get('started')), [DateTime.makeUnsafe(4_604_936)]);
            assert.strictEqual(Duration.toMillis(yield* cpuTime(original)), 72);
            yield* Ref.set(boot, { id: 'next', seconds: 4600 });
            yield* signal(original, 'SIGKILL');
            assert.strictEqual(Duration.toMillis(yield* cpuTime(original)), 0);
        }),
    );

    suite.effect(
        'reads the target clock rate from a big-endian 32-bit auxiliary vector',
        Effect.fnUntraced(function* () {
            const files = { readFileString: proc({ '/proc/41/stat': PROC_STAT }), readFile: (path: string) => (path === '/proc/self/auxv' ? Effect.succeed(Uint8Array.fromHex('000000060000100000000011000001f40000000000000000')) : unavailable('readFile', path)) };
            const { cpuTime } = yield* host({}, files);
            assert.strictEqual(Duration.toMillis(yield* cpuTime([{ pid: 41, instance: 'boot:1234' }])), 36);
        }),
    );

    suite.effect(
        'keeps recovered procfs rows aligned when a denied process exits during the shell read',
        Effect.fnUntraced(function* () {
            const denied: Record.ReadonlyRecord<string, string> = { '/proc/40/stat': '', '/proc/41/stat': PROC_STAT, '/proc/41/cmdline': '/bin/worker\0' };
            const read = proc({});
            const sh = (words: readonly string[]) => ({
                stdout: words
                    .flatMap((path) => Option.toArray(Record.get(denied, path)))
                    .map((text) => `${Buffer.from(text).toString('base64')}\n`)
                    .join(''),
            });
            const { processes } = yield* host({ ...clock, sh }, { readDirectory: () => Effect.succeed(['39', '40', '41']), readFileString: (path) => (Record.has(denied, path) ? unavailable('readFileString', path, 'PermissionDenied') : read(path)) });
            assert.deepStrictEqual((yield* processes).map(Struct.pick(['pid', 'parentPid', 'commandLine'])), [{ pid: 41, parentPid: 8, commandLine: '/bin/worker' }]);
        }),
    );

    suite.effect(
        'distinguishes absent and exiting processes from malformed records and descriptor exhaustion',
        Effect.fnUntraced(function* () {
            const failure = (pid: number, code: string) => unavailable('readFileString', `/proc/${pid}/stat`, 'Unknown', { code });
            const table = yield* host({}, { readFileString: proc({ '/proc/41/stat': '41 (job) R', '/proc/42/stat': failure(42, 'ESRCH'), '/proc/43/stat': failure(43, 'EMFILE') }) });
            assertNone(yield* table.instance(40));
            const malformed = yield* Effect.flip(table.instance(41));
            Assert.hasTag(malformed, 'PlatformError');
            Assert.hasTag(malformed.reason, 'InvalidData');
            const usage = (pid: number) => table.cpuTime([{ pid, instance: 'boot:1234' }]);
            assert.strictEqual(Duration.toMillis(yield* usage(42)), 0);
            const exhausted = yield* Effect.flip(usage(43));
            Assert.hasTag(exhausted, 'PlatformError');
            assert.deepStrictEqual({ reason: exhausted.reason._tag, cause: exhausted.cause }, { reason: 'Unknown', cause: { code: 'EMFILE' } });
        }),
    );

    suite.effect(
        'discards commands and writes from a replacement process that takes the PID during sampling',
        Effect.fnUntraced(function* () {
            const fs = yield* FileSystem.FileSystem;
            const path = yield* fs.makeTempFileScoped();
            const { ino } = yield* fs.stat(path);
            const read = Effect.fnUntraced(function* (next: string) {
                const stat = yield* Ref.make(PROC_STAT);
                const change = Ref.set(stat, next);
                const { processes, filesOpenForWrite } = yield* host(clock, {
                    readFileString: proc({ '/proc/41/stat': Ref.get(stat), '/proc/41/cmdline': Effect.as(change, 'worker\0'), '/proc/41/fdinfo/3': `flags:\t0100002\nino:\t${Option.getOrThrow(ino)}\n` }),
                    readDirectory: (directory) => (directory === '/proc' ? Effect.succeed(['41']) : Effect.as(change, ['3'])),
                    readLink: () => Effect.succeed(path),
                    stat: () => fs.stat(path),
                });
                const owner = { pid: 41, instance: 'boot:1234' };
                const commands = (yield* processes).filter((entry) => entry.instance === owner.instance).map(Struct.get('commandLine'));
                yield* Ref.set(stat, PROC_STAT);
                const files = (yield* filesOpenForWrite([owner])).map(Struct.pick(['pid', 'path']));
                return { commands, files };
            });
            assert.deepStrictEqual(yield* read(PROC_STAT), { commands: ['worker'], files: [{ pid: 41, path }] });
            assert.deepStrictEqual(yield* read(PROC_STAT.replace('1234', '1235')), { commands: [], files: [] });
        }),
    );

    // --- [PROCESS_LIST]

    suite.effect(
        'reads complete ps listings and keeps UTC identities for stopped processes while excluding zombies',
        Effect.fnUntraced(function* () {
            const start = 'Fri Dec 18 04:39:00 2026';
            const table = yield* host(
                { ps: (words) => ({ stdout: words.includes('stat=,lstart=') ? `${words.includes('41') ? 'T+' : 'Z+'} ${start}` : `  ${ps(41).stdout}  42   41 Mon Jan  5 08:07:06 2026 /bin/child  --title a:b\n43 41 Mon Jan  5 XX:07:06 2026 /bin/malformed\n` }) },
                { readFileString: proc({ '/proc/self/stat': unavailable('readFileString', '/proc/self/stat', 'PermissionDenied') }) },
            );
            assert.deepStrictEqual(yield* table.processes, [
                { ...instance(41), parentPid: 1, started: STARTED, commandLine: 'worker' },
                { pid: 42, instance: '1767600426', parentPid: 41, started: DateTime.makeUnsafe('2026-01-05T08:07:06.000Z'), commandLine: '/bin/child  --title a:b' },
            ]);
            assertSome(yield* table.instance(41), instance(41).instance);
            assertNone(yield* table.instance(42));
        }),
    );

    suite.effect(
        'sums ps times only for current processes when a remote shell cannot run osascript',
        Effect.fnUntraced(function* () {
            const { cpuTime } = yield* host({ osascript: () => ({ code: 127 }), ps: () => times([40, '5:00'], [10, '0:01.50'], [30, '1-00:00:01'], [20, '02:03:04']) });
            assert.strictEqual(Duration.toMillis(yield* cpuTime([instance(10), instance(20), instance(30), { pid: 40, instance: 'earlier' }])), 93_786_500);
        }),
    );

    suite.effect(
        'applies the Mach timebase to matching PIDs across exits, reuse and reordered ps rows',
        Effect.fnUntraced(function* () {
            const record = (user: bigint, system: bigint) => {
                const usage = Buffer.alloc(96);
                usage.writeBigUInt64LE(user, 16);
                usage.writeBigUInt64LE(system, 24);
                return usage.toString('base64');
            };
            const stdout = yield* encode({ timebase: 'fQAAAAMAAAA=', usage: [record(2400n, 600n), null, record(900n, 300n), record(4200n, 0n)] });
            const { cpuTime } = yield* host({ ps: () => times([30, '0:01.00'], [40, '0:00.01'], [10, '0:00.25']), osascript: () => ({ stdout }) });
            assert.strictEqual(Duration.toNanosUnsafe(yield* cpuTime([instance(10), instance(20), instance(30), { pid: 40, instance: 'earlier' }])), 175_000n);
        }),
    );

    // --- [OPEN_FILES]

    suite.effect(
        'decodes escaped lsof paths, resolves links and orders simultaneous writes by path and owner',
        Effect.fnUntraced(function* () {
            const fs = yield* FileSystem.FileSystem;
            const folder = yield* Effect.flatMap(fs.makeTempDirectoryScoped(), fs.realPath);
            const newline = `${folder}/line\nbreak.log`;
            const backslash = String.raw`${folder}/line\nbreak.log`;
            const unicode = `${folder}/café.log`;
            const link = `${folder}/latest`;
            yield* Effect.all([fs.writeFileString(newline, 'ab'), fs.writeFileString(backslash, 'abc'), fs.writeFileString(unicode, 'x')]);
            yield* Effect.all([fs.utimes(newline, 2, 2), fs.utimes(backslash, 1, 1), fs.utimes(unicode, 1, 1), fs.symlink(newline, link)]);
            const entry = (...fields: readonly string[]) => [...fields, '\n'].join('\0');
            const owners = [entry('p20'), entry('f3', 'aw', 'tREG', `n${backslash}`), entry('p10'), entry('f3', 'aw', 'tREG', `n${backslash}`), entry('f4', 'au', 'tREG', `n${backslash}`)];
            const inode = Option.getOrThrow((yield* fs.stat(unicode)).ino);
            const others = [
                entry('f5', 'ar', 'tREG', `n${unicode}`),
                entry('f6', 'aw', 'tCHR', `n${unicode}`),
                entry('f7', 'aw', 'tREG', `n${folder}`),
                entry('f8', 'aw', 'tREG', `i${inode + 1n}`, `n${unicode}`),
                entry('f9', 'aw', 'tREG', 'k0', `n${unicode}`),
                entry('p20'),
                entry('f3', 'au', 'tREG', String.raw`n${folder}/line\\nbreak.log`),
                entry('f5', 'aw', 'tREG', `i${inode}`, String.raw`n${folder}/caf\xc3\xa9.log`),
            ];
            const lsof = (words: readonly string[]) => {
                const selected = words.includes('-a');
                return selected && !words.includes(newline) ? { code: 1 } : { stdout: [...owners, ...(selected ? [] : others)].join('') };
            };
            const { filesOpenForWrite } = yield* host({ ps: () => ps(10, 20), lsof }, Struct.pick(fs, ['stat', 'realPath']));
            const query = (paths?: readonly string[]) => filesOpenForWrite([instance(10), instance(20)], paths);
            const latest = [10, 20].map((pid) => ({ pid, path: newline, modified: DateTime.makeUnsafe(2000), size: ByteSize.bytes(2) }));
            assert.deepStrictEqual(yield* query(), [...latest, { pid: 20, path: unicode, modified: DateTime.makeUnsafe(1000), size: ByteSize.bytes(1) }, { pid: 20, path: backslash, modified: DateTime.makeUnsafe(1000), size: ByteSize.bytes(3) }]);
            assert.deepStrictEqual(yield* query([link]), latest);
            yield* fs.remove(newline);
            assert.deepStrictEqual(yield* query([link, newline]), []);
        }),
    );

    suite.effect.each([
        { code: 1, stderr: 'bad option' },
        { code: 2, stderr: '' },
    ])(
        'propagates lsof exit $code with stderr "$stderr"',
        Effect.fnUntraced(function* ({ code, stderr }) {
            const { filesOpenForWrite } = yield* host({ ps: () => ps(10), lsof: () => ({ code, stderr }) });
            const error = yield* Effect.flip(filesOpenForWrite([instance(10)]));
            Assert.hasTag(error, 'ProcessError');
            assert.deepStrictEqual({ reason: error.reason, stderr: error.stderr }, { reason: { _tag: 'Exited', code }, stderr });
        }),
    );

    // --- [SIGNALS]

    suite.effect.each([
        { shell: 'dash', gone: 'TERM: 1: kill: No such process\n\n', denied: 'TERM: 1: kill: Operation not permitted\n' },
        { shell: 'bash', gone: 'TERM: line 1: kill: (10) - No such process\n', denied: 'TERM: line 1: kill: (20) - Operation not permitted\n' },
    ])(
        'tolerates a vanished PID but propagates denied signals from $shell even on partial success',
        Effect.fnUntraced(function* ({ gone, denied }) {
            const send = (code: number, stderr: string) => Effect.flatMap(host({ ps: () => ps(10, 20), sh: () => ({ code, stderr }) }), ({ signal }) => signal([instance(10), instance(20)], 'SIGTERM'));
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
