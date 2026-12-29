import { Array, type ByteSize, Context, DateTime, Duration, Effect, Exit, FileSystem, flow, Iterable, Layer, Option, Order, PlatformError, Predicate, Record, Result, Schema, String, Struct } from 'effect';
import { type ChildProcess, ChildProcessSpawner } from 'effect/process';
import type { ProcessError } from '#/errors';
import { ProcessStat } from '#/process-stat';
import type { ProcessResult } from '#/result';
import { runProcess } from '#/run';
import { Signal } from '#/signal';

// --- [VALUES] --------------------------------------------------------------------------

const READS = { concurrency: 'navigator' in globalThis ? navigator.hardwareConcurrency : 1 };

// --- [PROCFS]

const PROC = '/proc';
const BOOT_ID = `${PROC}/sys/kernel/random/boot_id`;
const BOOT_TIME = /^btime (?<seconds>\d+)$/mv;
const WRITABLE = /^flags:\s*[0-7]*[1256]\n(?:mnt_id:\s*\d+\n)?ino:\s*(?<inode>\d+)$/mv;

// --- [COMMAND_OUTPUT]

const ROWS = /^[\t ]*(?<pid>\d+)[\t ]+(?<parentPid>\d+)[\t ]+(?<started>\S+ +\S+ +\d+ +[\d:]+ +\d+)[\t ]+(?<commandLine>\S.*)$/gmv;
const TIMES = /^[\t ]*(?<pid>\d+)[\t ]+(?<started>\S+ +\S+ +\d+ +[\d:]+ +\d+)[\t ]+(?:(?<days>\d+)-)?(?:(?<hours>\d+):)?(?<minutes>\d+):(?<seconds>\d+(?:\.\d+)?)[\t ]*$/gmv;
const LSOF_ESCAPES: Record.ReadonlyRecord<string, string> = { '\\': '\\', b: '\b', f: '\f', n: '\n', r: '\r', t: '\t' };
const LSOF_TEXT = new TextDecoder('utf-8', { ignoreBOM: true });
const TIMEBASE_SIZE = 2 * Uint32Array.BYTES_PER_ELEMENT;
const RUSAGE_SIZE = 96;
const OUTPUT = { env: { LC_ALL: 'C', TZ: 'UTC' }, accepts: (result: ProcessResult) => result.hasExitCode(0) || (result.hasExitCode(1) && result.stderr === '') };

// --- [TYPES] ---------------------------------------------------------------------------

type Failure = PlatformError.PlatformError | ProcessError;
type Instance = { readonly pid: number; readonly instance: string };
interface Table<Paths, Metadata = { readonly dev?: bigint; readonly inode?: bigint }> {
    readonly instance: (pid: number) => Effect.Effect<Option.Option<string>, Failure>;
    readonly processes: Effect.Effect<readonly (Instance & { readonly parentPid: number; readonly started: DateTime.Utc; readonly commandLine: string })[], Failure>;
    readonly cpuTime: (processes: readonly Instance[]) => Effect.Effect<Duration.Duration, Failure>;
    readonly filesOpenForWrite: (processes: readonly Instance[], paths?: Paths) => Effect.Effect<readonly (Metadata & { readonly pid: number; readonly path: string })[], Failure>;
    readonly signal: (processes: readonly Instance[], signal: ChildProcess.Signal) => Effect.Effect<void, Failure>;
}

const Pid = Schema.FiniteFromString.check(Schema.isUint32());
const ProcFiles = Schema.Array(Schema.StringFromBase64);

class ProcessTable extends Context.Service<ProcessTable, Table<readonly string[], { readonly modified: DateTime.Utc; readonly size: ByteSize.ByteSize }>>()('@rasm/process/table/ProcessTable') {
    static driver<E, R>(make: Effect.Effect<Table<ReadonlySet<string>>, E, R>): Layer.Layer<ProcessTable, E, R | FileSystem.FileSystem> {
        return Layer.effect(
            this,
            Effect.zipWith(make, FileSystem.FileSystem, (table, fs) => ({
                instance: table.instance,
                processes: table.processes,
                cpuTime: flow(instances, table.cpuTime),
                signal: (processes: readonly Instance[], signal: ChildProcess.Signal) => table.signal(instances(processes.filter(({ pid }) => pid > 0)), signal),
                filesOpenForWrite: Effect.fnUntraced(function* (processes: readonly Instance[], paths?: readonly string[]) {
                    const selected = paths && new Set(Array.getSomes(yield* Effect.forEach(new Set(paths), (path) => unlessGone(fs.realPath(path)), READS)));
                    const openFiles = selected?.size === 0 ? [] : yield* table.filesOpenForWrite(instances(processes), selected);
                    const files = yield* Effect.forEach(
                        Map.groupBy(openFiles, Struct.get('path')),
                        ([path, owners]) =>
                            Effect.map(
                                unlessGone(fs.stat(path)),
                                Option.flatMap(({ type, mtime, size, dev, ino }) => {
                                    const inode = Option.getOrUndefined(ino);
                                    const pids = owners.flatMap((owner) => ((owner.dev ?? dev) === dev && (inode === undefined || (owner.inode ?? inode) === inode) ? [owner.pid] : []));
                                    return type === 'File' ? Option.map(mtime, (date) => ({ path, pids, size, modified: DateTime.fromDateUnsafe(date) })) : Option.none();
                                }),
                            ),
                        READS,
                    );
                    return Array.getSomes(files)
                        .flatMap(({ pids, ...file }) => Array.dedupe(pids).map((pid) => ({ pid, ...file })))
                        .toSorted(Order.Struct({ modified: Order.flip(DateTime.Order), path: Order.String, pid: Order.Number }));
                }),
            })),
        );
    }

    static readonly layer = ProcessTable.driver(
        Effect.gen(function* () {
            const fs = yield* FileSystem.FileSystem;
            const provide = Effect.provideService(ChildProcessSpawner.ChildProcessSpawner, yield* ChildProcessSpawner.ChildProcessSpawner);
            const self = yield* unlessGone(Effect.all([fs.readFileString(BOOT_ID), fs.readFileString(`${PROC}/self/stat`)]));
            const table = Option.isSome(self) ? yield* readProc(fs) : fromCommands();
            return {
                instance: flow(table.instance, provide),
                processes: provide(table.processes),
                cpuTime: flow(table.cpuTime, provide),
                filesOpenForWrite: Effect.fnUntraced(function* (processes: readonly Instance[], paths?: ReadonlySet<string>) {
                    const running = yield* table.find(processes);
                    const files = yield* table.filesOpenForWrite(running, paths);
                    const owners = Map.groupBy(files, Struct.get('pid'));
                    const current = yield* table.find(running.filter(({ pid }) => owners.has(pid)));
                    return current.flatMap(({ pid }) => owners.get(pid) ?? []);
                }, provide),
                signal: Effect.fnUntraced(function* (processes: readonly Instance[], signal: ChildProcess.Signal) {
                    return yield* sendSignal(yield* table.find(processes), signal);
                }, provide),
            };
        }),
    );
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const dataView = ({ buffer, byteOffset, byteLength }: Uint8Array) => new DataView(buffer, byteOffset, byteLength);
const encodeSignal = Schema.encodeSync(Signal);
const instances = (processes: readonly Instance[]) => Array.dedupe(processes.map(Struct.pick(['pid', 'instance'])));
const missingCommand = ({ reason }: Failure) => reason._tag === 'NotFound' || (reason._tag === 'Exited' && reason.code === 127);
const invalidData = (method: keyof ProcessTable['Service'] | 'clockRate', pathOrDescriptor?: string) => (cause: Schema.SchemaError) => PlatformError.systemError({ _tag: 'InvalidData', module: ProcessTable.key, method, pathOrDescriptor, cause });

const unlessGone = <A, E extends Failure, R>(read: Effect.Effect<A, E, R>): Effect.Effect<Option.Option<A>, E, R> =>
    Effect.asSome(read).pipe(
        Effect.catchIf(
            ({ reason, cause }) => reason._tag === 'NotFound' || reason._tag === 'PermissionDenied' || (Predicate.hasProperty(cause, 'code') && cause.code === 'ESRCH'),
            () => Effect.succeedNone,
        ),
    );

const findInstances =
    <A extends Instance, R>(read: (pids: Array.NonEmptyReadonlyArray<number>) => Effect.Effect<readonly A[], Failure, R>) =>
    (processes: readonly Instance[]): Effect.Effect<readonly A[], Failure, R> => {
        const candidates = Map.groupBy(processes, Struct.get('pid'));
        return Array.match([...candidates.keys()], { onEmpty: () => Effect.succeed([]), onNonEmpty: (pids) => Effect.map(read(pids), (rows) => rows.filter(({ pid, instance }) => candidates.get(pid)?.some((asked) => asked.instance === instance))) });
    };

const sendSignal = (processes: readonly Instance[], signal: ChildProcess.Signal) =>
    Array.match(processes, {
        onEmpty: () => Effect.void,
        onNonEmpty: (running) =>
            runProcess(['sh', '-c', 'kill -s "$0" "$@"', encodeSignal(signal), ...running.map(({ pid }) => `${pid}`)], {
                env: OUTPUT.env,
                accepts: (result) => Array.match(result.stderr.split('\n').filter(String.isNonEmpty), { onEmpty: () => result.hasExitCode(0), onNonEmpty: (errors) => result.hasExitCode(0, 1) && errors.every((line) => line.endsWith('No such process')) }),
            }).pipe(Effect.asVoid),
    });

// --- [PROCFS]

const decodeBoot = Schema.decodeUnknownEffect(Schema.BigIntFromString);
const decodeClockRate = Schema.decodeUnknownEffect(Schema.Union([Schema.BigInt, Schema.BigIntFromString]).check(Schema.isGreaterThanBigInt(0n)));

const auxClockRate = (bytes: Uint8Array) => {
    const view = dataView(bytes);
    return Iterable.findFirst([BigUint64Array.BYTES_PER_ELEMENT, Uint32Array.BYTES_PER_ELEMENT], (width) =>
        Iterable.findFirst([true, false], (little) => {
            const word = (offset: number) => (width === BigUint64Array.BYTES_PER_ELEMENT ? view.getBigUint64(offset, little) : BigInt(view.getUint32(offset, little)));
            const entries = Iterable.takeWhile(
                Iterable.makeBy((index) => index * width * 2),
                (offset) => offset + width * 2 <= view.byteLength && word(offset) !== 0n,
            );
            return Iterable.findFirst(entries, (offset) => (word(offset) === 17n ? Option.some(word(offset + width)) : Option.none<bigint>()));
        }),
    );
};

const readProc = Effect.fnUntraced(function* (fs: FileSystem.FileSystem) {
    const clockRate = yield* Effect.gen(function* () {
        const aux = yield* unlessGone(fs.readFile(`${PROC}/self/auxv`));
        const rate = Option.getOrUndefined(Option.flatMap(aux, auxClockRate)) ?? (yield* runProcess(['getconf', 'CLK_TCK'])).stdout.trim();
        return yield* Effect.mapError(decodeClockRate(rate), invalidData('clockRate'));
    }).pipe(Effect.cachedWithTTL((exit) => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero)));
    const readFiles = Effect.fnUntraced(function* (pids: readonly number[], field: 'stat' | 'cmdline') {
        const path = (pid: number) => `${PROC}/${pid}/${field}`;
        const files = yield* Effect.forEach(
            pids,
            (pid) =>
                fs.readFileString(path(pid)).pipe(
                    Effect.map((text) => Result.succeed([pid, text] as const)),
                    Effect.catchReason('PlatformError', 'PermissionDenied', () => Effect.succeed(Result.fail(pid))),
                    unlessGone,
                ),
            READS,
        );
        const [read, denied] = Array.separate(Array.getSomes(files));
        return yield* Array.match(denied, {
            onEmpty: () => Effect.succeed(new Map(read)),
            onNonEmpty: Effect.fnUntraced(function* (missing: Array.NonEmptyReadonlyArray<number>) {
                const { stdout } = yield* runProcess(['sh', '-c', 'for file; do { row=$(base64 -w0) && printf %s "$row" || [ ! -e "$file" ] || exit 1; } < "$file"; echo; done', 'sh', ...missing.map(path)]);
                const decode = Schema.decodeEffect(ProcFiles.check(Schema.isBetweenLength(missing.length, missing.length)));
                const rows = yield* Effect.mapError(decode([...String.linesIterator(stdout)]), invalidData('processes'));
                return new Map([...read, ...Array.zip(missing, rows).filter(([, row]) => String.isNonEmpty(row))]);
            }),
        });
    });
    const readStats = Effect.fnUntraced(function* (pids: readonly number[]) {
        const boot = yield* fs.readFileString(BOOT_ID);
        const files = yield* readFiles(pids, 'stat');
        return yield* Effect.fromResult(Result.all(Array.flatMapNullishOr(pids, (pid) => files.get(pid)).map((text) => ProcessStat.parse(text, boot)))).pipe(Effect.mapError(invalidData('processes')));
    });
    const find = findInstances(readStats);
    return {
        find,
        instance: (pid: number) => Effect.map(readStats([pid]), (rows) => Array.findFirst(rows, ({ state, instance }) => (ProcessStat.isDead(state) ? Option.none() : Option.some(instance)))),
        processes: Effect.gen(function* () {
            const stats = yield* Effect.flatMap(fs.readDirectory(PROC), (names) => readStats(names.filter((name) => /^\d+$/v.test(name)).map(Number)));
            const system = yield* fs.readFileString(`${PROC}/stat`);
            const boot = yield* Effect.mapError(decodeBoot(BOOT_TIME.exec(system)?.groups?.['seconds']), invalidData('processes', `${PROC}/stat`));
            const perSecond = yield* clockRate;
            const commands = yield* readFiles(stats.map(Struct.get('pid')), 'cmdline');
            return (yield* find(stats)).map(({ pid, instance, name, parentPid, start }) => ({
                pid,
                instance,
                parentPid,
                started: DateTime.makeUnsafe(Number(boot * 1000n + (start * 1000n) / perSecond)),
                commandLine: Option.fromUndefinedOr(commands.get(pid)).pipe(Option.filter(String.isNonEmpty), Option.match({ onNone: () => `[${name}]`, onSome: (text) => text.replace(/\0$/v, '').replaceAll('\0', ' ') })),
            }));
        }),
        cpuTime: (processes: readonly Instance[]) =>
            Effect.flatMap(find(processes), Array.match({ onEmpty: () => Effect.succeed(Duration.zero), onNonEmpty: (stats) => Effect.map(clockRate, (perSecond) => Duration.nanos((stats.reduce((total, { cpu }) => total + cpu, 0n) * Duration.toNanosUnsafe('1 second')) / perSecond)) })),
        filesOpenForWrite: Effect.fnUntraced(function* (processes: readonly Instance[], paths: ReadonlySet<string> | undefined) {
            const readDescriptor = Effect.fnUntraced(function* (pid: number, descriptor: string) {
                const link = `${PROC}/${pid}/fd/${descriptor}`;
                const path = yield* fs.readLink(link);
                const selected = paths?.has(path) ?? path.startsWith('/');
                const inode = selected ? WRITABLE.exec(yield* fs.readFileString(`${PROC}/${pid}/fdinfo/${descriptor}`))?.groups?.['inode'] : undefined;
                const identity = inode === undefined ? undefined : yield* fs.stat(link);
                const matches = identity !== undefined && (Option.isSome(identity.ino) ? `${identity.ino.value}` === inode : (yield* runProcess(['test', link, '-ef', path], OUTPUT)).hasExitCode(0));
                return matches && inode !== undefined ? [{ pid, path, dev: identity.dev, inode: BigInt(inode) }] : [];
            });
            const opened = ({ pid }: Instance) =>
                fs.readDirectory(`${PROC}/${pid}/fd`).pipe(
                    Effect.flatMap(Effect.forEach((descriptor) => unlessGone(readDescriptor(pid, descriptor)))),
                    Effect.map((results) => Array.getSomes(results).flat()),
                    unlessGone,
                );
            return Array.getSomes(yield* Effect.forEach(processes, opened, READS)).flat();
        }),
    };
});

// --- [COMMAND_OUTPUT]

const decodeLsof = Schema.decodeUnknownOption(
    Schema.Struct({ pid: Pid, a: Schema.Literals(['w', 'u']), inode: Schema.optionalKey(Schema.BigIntFromString), k: Schema.optionalKey(Schema.BigIntFromString.check(Schema.isGreaterThanBigInt(0n))), t: Schema.Literal('REG'), path: Schema.NonEmptyString }).pipe(Schema.encodeKeys({ pid: 'p', inode: 'i', path: 'n' })),
);
const decodeProcess = Schema.decodeUnknownOption(Schema.Struct({ pid: Pid, parentPid: Pid, started: Schema.DateTimeUtcFromString, commandLine: Schema.NonEmptyString }));
const decodeTime = Schema.decodeUnknownOption(Schema.Struct({ pid: Pid, started: Schema.DateTimeUtcFromString, ...Struct.Record(['days', 'hours'], Schema.UndefinedOr(Schema.FiniteFromString)), ...Struct.Record(['minutes', 'seconds'], Schema.FiniteFromString) }));
const decodeRusage = Schema.decodeEffect(
    Schema.fromJsonString(
        Schema.Struct({
            timebase: Schema.Uint8ArrayFromBase64.check(Schema.makeFilter((bytes) => bytes.length === TIMEBASE_SIZE && dataView(bytes).getUint32(Uint32Array.BYTES_PER_ELEMENT, true) > 0)),
            usage: Schema.Array(Schema.NullOr(Schema.Uint8ArrayFromBase64.check(Schema.isBetweenLength(RUSAGE_SIZE, RUSAGE_SIZE)))),
        }),
    ),
);

const decodeStarted = Schema.decodeEffect(Schema.DateTimeUtcFromString);
const instanceOf = (started: DateTime.Utc) => `${DateTime.toEpochSeconds(started)}`;
const listProcesses = (...selection: Array.NonEmptyReadonlyArray<string>) =>
    Effect.map(runProcess(['ps', ...selection, '-ww', '-o', 'pid=,ppid=,lstart=,args='], OUTPUT), ({ stdout }) => Array.getSomes(stdout.matchAll(ROWS).map(({ groups }) => decodeProcess(groups))).map((row) => ({ ...row, instance: instanceOf(row.started) })));

const readTimes = findInstances(
    Effect.fnUntraced(function* (pids: Array.NonEmptyReadonlyArray<number>) {
        const precise = yield* runProcess([
            'osascript',
            '-l',
            'JavaScript',
            '-e',
            `ObjC.bindFunction('proc_pid_rusage', ['int', ['int', 'int', 'void *']]); ObjC.bindFunction('mach_timebase_info', ['int', ['void *']]); function run(pids) { const read = (size, fill) => { const data = $.NSMutableData.dataWithLength(size); return fill(data.mutableBytes) === 0 ? data.base64EncodedStringWithOptions(0).js : null; }; return JSON.stringify({ timebase: read(${TIMEBASE_SIZE}, $.mach_timebase_info), usage: pids.map((pid) => read(${RUSAGE_SIZE}, (bytes) => $.proc_pid_rusage(Number(pid), 0, bytes))) }); }`,
            ...pids.map((pid) => `${pid}`),
        ]).pipe(
            Effect.flatMap(({ stdout }) => Effect.mapError(decodeRusage(stdout), invalidData('cpuTime'))),
            Effect.map(({ timebase, usage }) => {
                const scale = dataView(timebase);
                const numerator = BigInt(scale.getUint32(0, true));
                const denominator = BigInt(scale.getUint32(Uint32Array.BYTES_PER_ELEMENT, true));
                return new Map(
                    Array.zipWith(pids, usage, (pid, bytes) => {
                        const view = bytes && dataView(bytes);
                        return [pid, view && Duration.nanos(((view.getBigUint64(16, true) + view.getBigUint64(24, true)) * numerator) / denominator)] as const;
                    }),
                );
            }),
            Effect.catchIf(missingCommand, () => Effect.undefined),
        );
        const { stdout } = yield* runProcess(['ps', '-p', pids.join(','), '-o', 'pid=,lstart=,time='], OUTPUT);
        return Array.getSomes(stdout.matchAll(TIMES).map(({ groups }) => decodeTime(groups))).map(({ pid, started, ...time }) => ({ pid, instance: instanceOf(started), cpu: precise?.get(pid) ?? Duration.fromInputUnsafe(time) }));
    }),
);

const listDescriptors = (pids: Array.NonEmptyReadonlyArray<string>, paths: ReadonlySet<string> | undefined) =>
    Effect.map(runProcess(['lsof', '-w', '-n', '-P', '+L', '-F', 'pftaikn0', '-p', pids.join(','), ...(paths === undefined ? ['-b'] : ['-a', ...paths])], OUTPUT), ({ stdout }) => {
        const [, openFiles] = Array.mapAccum(stdout.split('\0\n'), '', (previous, line) => {
            const fields = Record.fromIterableWith(line.split('\0').filter(String.isNonEmpty), (field) => [field.charAt(0), field.slice(1)]);
            const owner = fields['p'] ?? previous;
            return [
                owner,
                Option.map(decodeLsof({ ...fields, p: owner }), (file) => ({
                    ...Struct.pick(file, ['pid', 'inode']),
                    path: file.path.replaceAll(/\\[\\bfnrt]|(?:\\x\p{ASCII_Hex_Digit}{2})+/gv, (escape) => LSOF_ESCAPES[escape.slice(1)] ?? LSOF_TEXT.decode(Uint8Array.fromHex(escape.replaceAll(/\P{ASCII_Hex_Digit}/gv, '')))),
                })),
            ];
        });
        return Array.getSomes(openFiles);
    });

const fromCommands = () => {
    const instance = Effect.fnUntraced(function* (pid: number) {
        const result = yield* runProcess(['ps', '-p', `${pid}`, '-o', 'stat=,lstart='], OUTPUT);
        const [state = '', ...started] = result.stdout.trim().split(/\s+/v);
        return yield* (result.hasExitCode(1) && state === '') || ProcessStat.isDead(state) ? Effect.succeedNone : Effect.mapBoth(decodeStarted(started.join(' ')), { onFailure: invalidData('instance'), onSuccess: flow(instanceOf, Option.some) });
    });
    const find = findInstances((pids) => listProcesses('-p', pids.join(',')));
    return {
        find,
        instance,
        processes: listProcesses('-A'),
        cpuTime: flow(
            readTimes,
            Effect.map((rows) => Duration.ReducerSum.combineAll(rows.map(Struct.get('cpu')))),
        ),
        filesOpenForWrite: (processes: readonly Instance[], paths?: ReadonlySet<string>) =>
            Array.match(processes, {
                onEmpty: () => Effect.succeed([]),
                onNonEmpty: (selected) =>
                    listDescriptors(
                        Array.map(selected, ({ pid }) => `${pid}`),
                        paths,
                    ),
            }),
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { ProcessTable };
