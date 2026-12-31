import { Buffer } from 'node:buffer';
import { constants } from 'node:os';
import process from 'node:process';
import { layer as nodeServices } from '@effect/platform-node/NodeServices';
import { assert, layer, vi } from '@effect/vitest';
import { assertInstanceOf } from '@effect/vitest/utils';
import { Ffi } from '@rasm/darwin/ffi';
import { DarwinNotifications } from '@rasm/darwin/notifications';
import { Processes } from '@rasm/darwin/processes';
import { sdk } from '@rasm/darwin/sdk';
import { Array, ByteSize, type Cause, DateTime, Duration, Effect, FileSystem, Layer, Option, Queue, Record, Stream, Struct } from 'effect';
import { ChildProcess } from 'effect/process';

// --- [FIXTURES] ------------------------------------------------------------------------

const PID = 700;
const STARTED = { pid: PID, instance: '100123456' };
const WAITING = String.raw`printf '%s\n' "$BASH"; IFS= read -r`;
const PRECISION = Duration.millis(10);
const { PROC_PIDTASKINFO, PROC_PIDLISTFDS, PROC_PIDVNODEPATHINFO } = sdk.constants;
const { kinfo_proc, proc_taskinfo, proc_fdinfo, proc_vnodepathinfo } = sdk.structs;

const startChild = Effect.fnUntraced(function* (command: ChildProcess.Command) {
    const child = yield* command;
    const ready = yield* child.stdout.pipe(Stream.decodeText, Stream.splitLines, Stream.runHead, Effect.flatMap(Effect.fromOption));
    return { pid: child.pid, exitStatus: child.exitStatus, ready };
});

const shell = (script: string, words: readonly string[] = [], options: ChildProcess.CommandOptions = {}) => startChild(ChildProcess.make('bash', ['-c', script, 'bash', ...words], { stdin: 'pipe', stderr: 'inherit', ...options }));

const readPs = Effect.fnUntraced(function* (pid: number) {
    const printed = yield* ChildProcess.make('ps', ['-o', 'ppid=,pgid=,uid=,ruid=,rgid=,vsz=,ucomm=,lstart=', '-p', `${pid}`], { env: { LC_ALL: 'C', TZ: 'UTC' }, extendEnv: true }).pipe(Effect.flatMap(({ stdout }) => stdout.pipe(Stream.decodeText, Stream.mkString)));
    const [ppid, pgid, uid, ruid, rgid, kibibytes, comm, ...start] = printed.trim().split(/\s+/v);
    return { ...Record.map({ ppid, pgid, uid, ruid, rgid }, Number), comm, virtual: ByteSize.kibibytes(Number(kibibytes)), started: yield* Effect.fromOption(DateTime.make(start.join(' '))) };
});

const record = ({ pid = PID, seconds = 100n }: { readonly pid?: number; readonly seconds?: bigint } = {}) => {
    const bytes = Buffer.alloc(kinfo_proc.size);
    bytes.writeInt32LE(pid, kinfo_proc.fields['kp_proc.p_pid'].offset);
    bytes.writeInt8(2, kinfo_proc.fields['kp_proc.p_stat'].offset);
    bytes.writeBigInt64LE(seconds, kinfo_proc.fields['kp_proc.p_starttime.tv_sec'].offset);
    bytes.writeInt32LE(123_456, kinfo_proc.fields['kp_proc.p_starttime.tv_usec'].offset);
    return bytes;
};

const mockKernel = Effect.fnUntraced(function* (answers: Record.ReadonlyRecord<string, readonly Buffer[]>) {
    const { ffi, functions } = yield* Ffi;
    const askCounts = new Map<string, number>();
    vi.spyOn(functions, 'sysctl').mockImplementation((mib, size, area, length) => {
        assertInstanceOf(mib, Int32Array);
        assertInstanceOf(length, BigUint64Array);
        const name = mib.subarray(0, size).join('.');
        const turn = askCounts.get(name) ?? 0;
        askCounts.set(name, turn + 1);
        const table = Record.get(answers, name).pipe(
            Option.flatMap((states) => Option.orElse(Array.get(states, turn), () => Array.last(states))),
            Option.getOrElse(() => Buffer.alloc(0)),
        );
        const target = area ?? Buffer.alloc(0);
        assertInstanceOf(target, Buffer);
        const row = mib[1] === sdk.constants.KERN_PROC ? kinfo_proc.size : 1;
        const answer = area === null ? table : table.subarray(0, Math.trunc(target.length / row) * row);
        length.set([BigInt(answer.length)]);
        answer.copy(target);
        const isCut = area !== null && row > 1 && answer.length < table.length;
        ffi.setInt32(functions.__error(), 0, isCut ? constants.errno.ENOMEM : 0);
        return isCut ? -1 : 0;
    });
    vi.spyOn(functions, 'proc_pidpath').mockImplementation((_pid, path) => {
        assertInstanceOf(path, Buffer);
        return path.write('/usr/local/bin/demo');
    });
    return { functions, processes: yield* Processes.make };
});

// --- [TESTS] ---------------------------------------------------------------------------

layer(Layer.mergeAll(Processes.layer, Ffi.layer, nodeServices), { excludeTestServices: true })('Processes of the kernel', (suite) => {
    suite.effect(
        'reads a child as `ps` states it, alone and among all processes',
        Effect.fnUntraced(function* () {
            const processes = yield* Processes;
            const { pid, ready } = yield* shell(WAITING);
            const [instance, entries, psFacts] = yield* Effect.all([processes.instance(pid), processes.list, readPs(pid)]);
            assert.deepStrictEqual({ ...Struct.pick(instance, ['ppid', 'pgid', 'uid', 'ruid', 'rgid', 'comm']), started: DateTime.startOf(instance.started, 'second'), virtual: (yield* processes.taskInfo(instance)).pti_virtual_size }, psFacts);
            assert.deepStrictEqual(instance.executable, Option.some(yield* FileSystem.FileSystem.use((fs) => fs.realPath(ready))));
            assert.deepStrictEqual(Array.findFirst(entries, (entry) => entry.pid === pid).pipe(Option.map(Struct.omit(['stat']))), Option.some(Struct.omit(instance, ['stat'])));
            yield* processes.verify(instance);
            assert.include((yield* Effect.flip(processes.verify({ pid, instance: String(BigInt(instance.instance) + 1n) }))).reason, { _tag: 'NotFound', pathOrDescriptor: pid });
        }),
    );

    suite.effect(
        'reads all processes at once before and after the path of each',
        Effect.fnUntraced(function* () {
            const [{ functions }, { list }] = yield* Effect.all([Ffi, Processes]);
            const called = (['sysctl', 'proc_pidpath', 'proc_pidinfo'] as const).map((name) => vi.spyOn(functions, name));
            yield* list;
            const [tables, paths, others] = called.map(({ mock }) => mock.calls.map(([target]) => target));
            assert.deepStrictEqual([tables?.length, others?.length, paths?.length], [4, 0, new Set(paths).size]);
        }),
    );

    suite.effect.each([
        { subject: 'a program of the system, whose environment macOS withholds', program: '/bin/cat', script: ['-'], isShown: false },
        { subject: 'a program of its own', program: process.execPath, script: ['-e', 'process.stdin.pipe(process.stdout)'], isShown: true },
    ])(
        'reads the arguments of $subject',
        Effect.fnUntraced(function* ({ program, script, isShown }) {
            const processes = yield* Processes;
            const words = [...script, 'two words', '', 'démo'];
            const environment = { MODE: 'hello=world', EMPTY: '' };
            const stdin = Stream.concat(Stream.make(Buffer.from('ready\n')), Stream.never);
            const { pid } = yield* startChild(ChildProcess.make(program, words, { stdin, stderr: 'inherit', env: environment, extendEnv: false }));
            assert.deepStrictEqual(yield* Effect.flatMap(processes.instance(pid), processes.invocation), { executable: program, arguments: [program, ...words], environment: isShown ? Option.some(environment) : Option.none() });
        }),
    );

    suite.effect(
        'reads the folder of a child and the files it holds open',
        Effect.fnUntraced(function* () {
            const [processes, fs] = yield* Effect.all([Processes, FileSystem.FileSystem]);
            const folder = yield* Effect.flatMap(fs.makeTempDirectoryScoped(), fs.realPath);
            const files = [
                { descriptor: 3, path: `${folder}/written`, writable: true, seconds: 1_700_000_000 },
                { descriptor: 4, path: `${folder}/read`, writable: false, seconds: 1_600_000_000 },
            ];
            yield* Effect.forEach(files, ({ path, seconds }) => Effect.andThen(fs.writeFileString(path, path), fs.utimes(path, seconds, seconds)));
            const [holding, plain] = yield* Effect.all([shell(`exec 3>>"$1" 4<"$2"; ${WAITING}`, files.map(Struct.get('path')), { cwd: folder }), shell(WAITING)]);
            const [child, other] = yield* Effect.all([processes.instance(holding.pid), processes.instance(plain.pid)]);
            assert.strictEqual(yield* processes.workingDirectory(child), folder);
            const expected = yield* Effect.forEach(files, ({ descriptor, path, writable, seconds }) => Effect.map(fs.stat(path), ({ mode }) => ({ descriptor, path: Option.some(path), mode, links: 1, modified: DateTime.makeUnsafe(seconds * 1000), writable })));
            assert.deepStrictEqual(
                (yield* processes.openFiles(child)).filter(({ path }) => Option.exists(path, (file) => file.startsWith(`${folder}/`))),
                expected,
            );
            assert.strictEqual((yield* processes.descriptorCount(child)) - (yield* processes.descriptorCount(other)), files.length);
        }),
    );

    suite.effect(
        'follows a process through its replacement and ends when it exits',
        Effect.fnUntraced(function* () {
            const processes = yield* Processes;
            const input = yield* Queue.make<Uint8Array, Cause.Done>();
            const { pid, ready } = yield* shell(`${WAITING}; exec /bin/cat`, [], { stdin: Stream.fromQueue(input) });
            const initial = yield* FileSystem.FileSystem.use((fs) => fs.realPath(ready));
            const executables = yield* processes.watch(pid).pipe(
                Stream.map(({ executable }) => Option.getOrThrow(executable)),
                Stream.tap((executable) => (executable === initial ? Queue.offer(input, Buffer.from('\n')) : Queue.end(input))),
                Stream.runCollect,
            );
            assert.deepStrictEqual(executables, [initial, '/bin/cat']);
        }),
    );

    suite.effect(
        'refuses every question about a process that ended',
        Effect.fnUntraced(function* () {
            const processes = yield* Processes;
            const input = yield* Queue.make<Uint8Array, Cause.Done>();
            const child = yield* shell(WAITING, [], { stdin: Stream.fromQueue(input) });
            const ended = yield* processes.instance(child.pid);
            yield* Queue.end(input);
            yield* child.exitStatus;
            const questions = [processes.instance(ended.pid), processes.verify(ended), processes.invocation(ended), processes.workingDirectory(ended), processes.architecture(ended), processes.taskInfo(ended), processes.descriptorCount(ended), processes.openFiles(ended), processes.resourceUsage(ended)];
            const reasons = yield* Effect.forEach(questions, (question) => Effect.map(Effect.flip(question), ({ reason }) => reason._tag));
            assert.deepStrictEqual(
                reasons,
                questions.map(() => 'NotFound'),
            );
        }),
    );

    suite.effect(
        'counts the processor time and names the architecture of this process as Node does',
        Effect.fnUntraced(function* () {
            const processes = yield* Processes;
            const used = Effect.sync(() => {
                const { user, system } = process.cpuUsage();
                return Duration.micros(BigInt(user + system));
            });
            const self = yield* processes.instance(process.pid);
            const before = yield* used;
            const { ri_user_time, ri_system_time } = yield* processes.resourceUsage(self);
            const range = { minimum: Duration.subtract(before, PRECISION), maximum: Duration.sum(yield* used, PRECISION) };
            const counted = Duration.sum(ri_user_time, ri_system_time);
            assert.isTrue(Duration.between(counted, range), `${Duration.format(counted)} outside ${Duration.format(range.minimum)} to ${Duration.format(range.maximum)}`);
            assert.strictEqual(yield* processes.architecture(self), process.arch);
        }),
    );
});

layer(Layer.mergeAll(Ffi.layer, Layer.mock(DarwinNotifications, {})))('Processes of a scripted kernel', (suite) => {
    suite.effect.each([
        { name: 'each that started since the size of the table was asked', tables: [[record()], [record(), record({ pid: 701 }), record({ pid: 702 }), ...Array.makeBy(40, (index) => record({ pid: 800 + index }))]], expected: [PID, 701, 702, ...Array.range(800, 839)] },
        { name: 'none that ended or gave its number away while its path was read', tables: [Array.make(record(), record({ pid: 701 }), record({ pid: 702 })), Array.make(record(), record({ pid: 701 }), record({ pid: 702 })), [record(), record({ pid: 702, seconds: 102n })]], expected: [PID] },
    ])(
        'lists $name',
        Effect.fnUntraced(function* ({ tables, expected }) {
            const { processes } = yield* mockKernel({ '1.14.0': Array.map(tables, (rows) => Buffer.concat(rows)) });
            assert.deepStrictEqual(
                (yield* processes.list).map(({ pid }) => pid),
                expected,
            );
        }),
    );

    suite.effect.each([
        { name: 'terminated environment with duplicate keys', header: '020000002f62696e2f780000', bytes: 'démo\0\0APP_ENV=hello=world\0MODE=first\0MODE=second\0\0', executable: '/bin/x', argv: ['démo', ''], environment: Option.some({ APP_ENV: 'hello=world', MODE: 'first' }) },
        { name: 'unterminated environment with a trailing assignment', header: '010000002f62696e2f790000', bytes: 'other\0ONLY=one\0', executable: '/bin/y', argv: ['other'], environment: Option.none() },
    ])(
        'reads arguments with $name, longer than when their size was asked',
        Effect.fnUntraced(function* ({ header, bytes, executable, argv, environment }) {
            const { processes } = yield* mockKernel({ [`1.14.1.${PID}`]: [record()], [`1.49.${PID}`]: [Buffer.alloc(8), Buffer.concat([Buffer.from(header, 'hex'), Buffer.from(bytes)])] });
            assert.deepStrictEqual(yield* processes.invocation(STARTED), { executable, arguments: argv, environment });
        }),
    );

    suite.effect(
        'refuses an argument area holding fewer strings than it counts',
        Effect.fnUntraced(function* () {
            const { processes } = yield* mockKernel({ [`1.14.1.${PID}`]: [record()], [`1.49.${PID}`]: [Buffer.concat([Buffer.from('030000002f62696e2f780000', 'hex'), Buffer.from('demo\0')])] });
            assert.include((yield* Effect.flip(processes.invocation(STARTED))).reason, { _tag: 'InvalidData', method: 'invocation', pathOrDescriptor: PID });
        }),
    );

    suite.effect.each([
        { name: 'returns the working directory of the process it was given', seconds: 100n, outcome: '/tmp/work' },
        { name: 'refuses the working directory of a process that reused its identifier', seconds: 102n, outcome: 'NotFound' },
    ])(
        '$name',
        Effect.fnUntraced(function* ({ seconds, outcome }) {
            const { functions, processes } = yield* mockKernel({ [`1.14.1.${PID}`]: [record({ seconds })] });
            vi.spyOn(functions, 'proc_pidinfo').mockImplementation((_pid, flavor, _argument, info, size) => {
                assert.strictEqual(flavor, PROC_PIDVNODEPATHINFO);
                assertInstanceOf(info, Buffer);
                info.write('/tmp/work\0', proc_vnodepathinfo.fields['pvi_cdir.vip_path'].offset);
                return size;
            });
            assert.strictEqual(yield* Effect.match(processes.workingDirectory(STARTED), { onSuccess: (path): string => path, onFailure: ({ reason }) => reason._tag }), outcome);
        }),
    );

    suite.effect(
        'refuses a task record the kernel wrote short',
        Effect.fnUntraced(function* () {
            const { functions, processes } = yield* mockKernel({ [`1.14.1.${PID}`]: [record()] });
            vi.spyOn(functions, 'proc_pidinfo').mockImplementation((_pid, flavor) => {
                assert.strictEqual(flavor, PROC_PIDTASKINFO);
                return proc_taskinfo.size - 1;
            });
            assert.include((yield* Effect.flip(processes.taskInfo(STARTED))).reason, { _tag: 'InvalidData', method: 'taskInfo', pathOrDescriptor: PID });
        }),
    );

    suite.effect(
        'counts descriptors again when more opened than fit',
        Effect.fnUntraced(function* () {
            const { functions, processes } = yield* mockKernel({ [`1.14.1.${PID}`]: [record()] });
            const readDescriptors = vi.spyOn(functions, 'proc_pidinfo').mockImplementation((_pid, flavor, _argument, listed, size) => {
                assert.strictEqual(flavor, PROC_PIDLISTFDS);
                return listed === null ? (readDescriptors.mock.calls.length === 1 ? 3 : 27) * proc_fdinfo.size : Math.min(27 * proc_fdinfo.size, size);
            });
            assert.strictEqual(yield* processes.descriptorCount(STARTED), 27);
        }),
    );
});
