import { Array, type ByteSize, Context, DateTime, Duration, Effect, Exit, FileSystem, flow, Iterable, Layer, Option, Order, PlatformError, Predicate, Record, Result, Schema, String, Struct } from 'effect';
import { type ChildProcess, ChildProcessSpawner } from 'effect/process';
import type { ProcessError } from '#/errors';
import { processStat } from '#/process-stat';
import type { ProcessResult } from '#/result';
import { runProcess } from '#/run';
import { Signal } from '#/signal';

// --- [VALUES] --------------------------------------------------------------------------

const READS = { concurrency: 'navigator' in globalThis ? navigator.hardwareConcurrency : 1 };

// --- [PROCFS]

const PROC = '/proc';
const BOOT_ID = `${PROC}/sys/kernel/random/boot_id`;
const BOOT_TIME = /^btime (?<seconds>\d+)$/mv;
const commandLines = Schema.Array(Schema.StringFromBase64);
const WRITABLE = /^flags:\s*[0-7]*[1256]$/mv;

// --- [COMMAND_OUTPUT]

const ROWS = /^[\t ]*(?<pid>\d+)[\t ]+(?<parentPid>\d+)[\t ]+(?<started>\S+ +\S+ +\d+ +[\d:]+ +\d+)[\t ]+(?<commandLine>\S.*)$/gmv;
const TIMES = /^[\t ]*(?:(?<days>\d+)-)?(?:(?<hours>\d+):)?(?<minutes>\d+):(?<seconds>\d+(?:\.\d+)?)[\t ]*$/gmv;
const LSOF_ESCAPES = new Map([
    ['\\', '\\'],
    ['b', '\b'],
    ['f', '\f'],
    ['n', '\n'],
    ['r', '\r'],
    ['t', '\t'],
]);
const LSOF_TEXT = new TextDecoder('utf-8', { ignoreBOM: true });
const TIMEBASE_SIZE = 2 * Uint32Array.BYTES_PER_ELEMENT;
const RUSAGE_SIZE = 96;
const OUTPUT = { env: { LC_ALL: 'C', TZ: 'UTC' }, accepts: (result: ProcessResult) => result.hasExitCode(0) || (result.hasExitCode(1) && result.stderr === '') };

// --- [TYPES] ---------------------------------------------------------------------------

type Failure = PlatformError.PlatformError | ProcessError;
type FileOwner = { readonly pid: number; readonly path: string };
type Instance = { readonly pid: number; readonly instance: string };
type Table<Paths, File extends FileOwner = FileOwner> = {
    readonly instance: (pid: number) => Effect.Effect<Option.Option<string>, Failure>;
    readonly processes: Effect.Effect<readonly (Instance & { readonly parentPid: number; readonly started: DateTime.Utc; readonly commandLine: string })[], Failure>;
    readonly cpuTime: (processes: readonly Instance[]) => Effect.Effect<Duration.Duration, Failure>;
    readonly filesOpenForWrite: (processes: readonly Instance[], paths?: Paths) => Effect.Effect<readonly File[], Failure>;
    readonly signal: (processes: readonly Instance[], signal: ChildProcess.Signal) => Effect.Effect<void, Failure>;
};

const Pid = Schema.FiniteFromString.check(Schema.isUint32());

class ProcessTable extends Context.Service<ProcessTable, Table<readonly string[], FileOwner & { readonly modified: DateTime.Utc; readonly size: ByteSize.ByteSize }>>()('@rasm/process/table/ProcessTable') {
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
                                Option.flatMap(({ type, mtime, size }) => (type === 'File' ? Option.map(mtime, (date) => ({ path, owners, size, modified: DateTime.fromDateUnsafe(date) })) : Option.none())),
                            ),
                        READS,
                    );
                    return Array.getSomes(files)
                        .flatMap(({ owners, ...file }) => Array.dedupe(owners.map(Struct.get('pid'))).map((pid) => ({ pid, ...file })))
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
                instance: (pid: number) => provide(table.instance(pid)),
                processes: provide(table.processes),
                cpuTime: (processes: readonly Instance[]) => provide(table.cpuTime(processes)),
                filesOpenForWrite: (processes: readonly Instance[], paths?: ReadonlySet<string>) => provide(table.filesOpenForWrite(processes, paths)),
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

const unlessGone = <A, R>(read: Effect.Effect<A, PlatformError.PlatformError, R>): Effect.Effect<Option.Option<A>, PlatformError.PlatformError, R> =>
    Effect.asSome(read).pipe(
        Effect.catchIf(
            ({ reason, cause }) => reason._tag === 'NotFound' || reason._tag === 'PermissionDenied' || (Predicate.hasProperty(cause, 'code') && cause.code === 'ESRCH'),
            () => Effect.succeedNone,
        ),
    );

const findInstances =
    <A extends Instance, R>(read: (pids: Array.NonEmptyReadonlyArray<number>) => Effect.Effect<readonly A[], Failure, R>) =>
    (processes: readonly Instance[]) => {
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
    return Option.getOrUndefined(
        Iterable.findFirst([BigUint64Array.BYTES_PER_ELEMENT, Uint32Array.BYTES_PER_ELEMENT], (width) =>
            Iterable.findFirst([true, false], (little) => {
                const word = (offset: number) => (width === BigUint64Array.BYTES_PER_ELEMENT ? view.getBigUint64(offset, little) : BigInt(view.getUint32(offset, little)));
                const entries = Iterable.takeWhile(
                    Iterable.makeBy((index) => index * width * 2),
                    (offset) => offset + width * 2 <= view.byteLength && word(offset) !== 0n,
                );
                return Iterable.findFirst(entries, (offset) => (word(offset) === 17n ? Option.some(word(offset + width)) : Option.none<bigint>()));
            }),
        ),
    );
};

const readProc = Effect.fnUntraced(function* (fs: FileSystem.FileSystem) {
    const clockRate = yield* runProcess(['getconf', 'CLK_TCK']).pipe(
        Effect.map(({ stdout }) => stdout.trim()),
        Effect.catchIf(missingCommand, () => Effect.map(fs.readFile(`${PROC}/self/auxv`), auxClockRate)),
        Effect.flatMap((text) => Effect.mapError(decodeClockRate(text), invalidData('clockRate'))),
        Effect.cachedWithTTL((exit) => (Exit.isSuccess(exit) ? Duration.infinity : Duration.zero)),
    );
    const readFiles = Effect.fnUntraced(function* (paths: readonly string[]) {
        const files = yield* Effect.forEach(
            paths,
            (path) =>
                fs.readFileString(path).pipe(
                    Effect.map(Result.succeed),
                    Effect.catchReason('PlatformError', 'PermissionDenied', () => Effect.succeed(Result.fail(path))),
                    unlessGone,
                ),
            READS,
        );
        const records = yield* Array.match(Array.getFailures(Array.getSomes(files)), {
            onEmpty: () => Effect.succeed([]),
            onNonEmpty: Effect.fnUntraced(function* (denied: Array.NonEmptyReadonlyArray<string>) {
                const { stdout } = yield* runProcess(['sh', '-c', 'for file; do { base64 -w0 || exit "$?"; } < "$file"; echo; done', 'sh', ...denied]);
                const decode = Schema.decodeEffect(commandLines.check(Schema.isBetweenLength(denied.length, denied.length)));
                return Array.zip(denied, yield* Effect.mapError(decode([...String.linesIterator(stdout)]), invalidData('processes')));
            }),
        });
        const recovered = new Map(records);
        return files.map(Option.flatMap(Result.match({ onSuccess: Option.some<string>, onFailure: (path: string) => Option.fromUndefinedOr(recovered.get(path)) })));
    });
    const readStats = Effect.fnUntraced(function* (pids: readonly number[]) {
        const boot = (yield* fs.readFileString(BOOT_ID)).trim();
        const stats = yield* readFiles(pids.map((pid) => `${PROC}/${pid}/stat`));
        const rows = yield* Effect.fromResult(Result.all(Array.getSomes(stats).map(processStat))).pipe(Effect.mapError(invalidData('processes')));
        return rows.map(({ pid, name, parentPid, start, cpu }) => ({ pid, name, parentPid, start, cpu, instance: `${boot}:${start}` }));
    });
    const find = findInstances(readStats);
    return {
        find,
        instance: (pid: number) => Effect.map(readStats([pid]), flow(Array.head, Option.map(Struct.get('instance')))),
        processes: Effect.gen(function* () {
            const stats = yield* Effect.flatMap(fs.readDirectory(PROC), (names) => readStats(names.filter((name) => /^\d+$/v.test(name)).map(Number)));
            const system = yield* fs.readFileString(`${PROC}/stat`);
            const boot = yield* Effect.mapError(decodeBoot(BOOT_TIME.exec(system)?.groups?.['seconds']), invalidData('processes', `${PROC}/stat`));
            const perSecond = yield* clockRate;
            const commands = yield* readFiles(stats.map(({ pid }) => `${PROC}/${pid}/cmdline`));
            return Array.zipWith(stats, commands, ({ pid, instance, name, parentPid, start }, words) => ({
                pid,
                instance,
                parentPid,
                started: DateTime.makeUnsafe(Number(boot * 1000n + (start * 1000n) / perSecond)),
                commandLine: words.pipe(
                    Option.filter(String.isNonEmpty),
                    Option.map((text) => text.replace(/\0$/v, '').replaceAll('\0', ' ')),
                    Option.getOrElse(() => `[${name}]`),
                ),
            }));
        }),
        cpuTime: (processes: readonly Instance[]) =>
            Effect.flatMap(find(processes), Array.match({ onEmpty: () => Effect.succeed(Duration.zero), onNonEmpty: (stats) => Effect.map(clockRate, (perSecond) => Duration.nanos((stats.reduce((total, { cpu }) => total + cpu, 0n) * Duration.toNanosUnsafe('1 second')) / perSecond)) })),
        filesOpenForWrite: Effect.fnUntraced(function* (processes: readonly Instance[], paths: ReadonlySet<string> | undefined) {
            const readDescriptor = Effect.fnUntraced(function* (pid: number, descriptor: string) {
                const path = yield* fs.readLink(`${PROC}/${pid}/fd/${descriptor}`);
                const isHeld = (paths?.has(path) ?? path.startsWith('/')) && WRITABLE.test(yield* fs.readFileString(`${PROC}/${pid}/fdinfo/${descriptor}`));
                return isHeld ? [{ pid, path }] : [];
            });
            const opened = ({ pid }: Instance) =>
                fs.readDirectory(`${PROC}/${pid}/fd`).pipe(
                    Effect.flatMap(Effect.forEach((descriptor) => unlessGone(readDescriptor(pid, descriptor)))),
                    Effect.map((results) => Array.getSomes(results).flat()),
                    unlessGone,
                );
            return Array.getSomes(yield* Effect.forEach(yield* find(processes), opened, READS)).flat();
        }),
    };
});

// --- [COMMAND_OUTPUT]

const decodeLsof = Schema.decodeUnknownOption(Schema.Struct({ pid: Pid, a: Schema.Literals(['w', 'u']), t: Schema.Literal('REG'), path: Schema.NonEmptyString }).pipe(Schema.encodeKeys({ pid: 'p', path: 'n' })));
const decodeProcess = Schema.decodeUnknownOption(Schema.Struct({ pid: Pid, parentPid: Pid, started: Schema.DateTimeUtcFromString, commandLine: Schema.NonEmptyString }));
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

const readRusage = (pids: Array.NonEmptyReadonlyArray<string>) =>
    runProcess([
        'osascript',
        '-l',
        'JavaScript',
        '-e',
        `ObjC.bindFunction('proc_pid_rusage', ['int', ['int', 'int', 'void *']]); ObjC.bindFunction('mach_timebase_info', ['int', ['void *']]); function run(pids) { const read = (size, fill) => { const data = $.NSMutableData.dataWithLength(size); return fill(data.mutableBytes) === 0 ? data.base64EncodedStringWithOptions(0).js : null; }; return JSON.stringify({ timebase: read(${TIMEBASE_SIZE}, $.mach_timebase_info), usage: pids.map((pid) => read(${RUSAGE_SIZE}, (bytes) => $.proc_pid_rusage(Number(pid), 0, bytes))) }); }`,
        ...pids,
    ]).pipe(
        Effect.flatMap(({ stdout }) => Effect.mapError(decodeRusage(stdout), invalidData('cpuTime'))),
        Effect.map(({ timebase, usage }) => {
            const scale = dataView(timebase);
            const numerator = BigInt(scale.getUint32(0, true));
            const denominator = BigInt(scale.getUint32(Uint32Array.BYTES_PER_ELEMENT, true));
            return usage
                .filter(Predicate.isNotNull)
                .map(dataView)
                .map((view) => Duration.nanos(((view.getBigUint64(16, true) + view.getBigUint64(24, true)) * numerator) / denominator));
        }),
        Effect.catchIf(missingCommand, () => listTimes(pids)),
    );

const listTimes = (pids: Array.NonEmptyReadonlyArray<string>) =>
    Effect.map(runProcess(['ps', '-o', 'time=', '-p', pids.join(',')], OUTPUT), ({ stdout }) =>
        stdout
            .matchAll(TIMES)
            .map(({ groups: { days = '0', hours = '0', minutes = '', seconds = '' } = {} }) => Duration.fromInputUnsafe({ days: Number(days), hours: Number(hours), minutes: Number(minutes), seconds: Number(seconds) }))
            .toArray(),
    );

const listDescriptors = (pids: Array.NonEmptyReadonlyArray<string>, paths: ReadonlySet<string> | undefined) =>
    Effect.map(runProcess(['lsof', '-w', '-n', '-P', '-F', 'pftan0', '-p', pids.join(','), ...(paths === undefined ? ['-b'] : ['-a', ...paths])], OUTPUT), ({ stdout }) => {
        const [, openFiles] = Array.mapAccum(stdout.split('\0\n'), '', (previous, line) => {
            const fields = Record.fromIterableWith(line.split('\0').filter(String.isNonEmpty), (field) => [field.charAt(0), field.slice(1)]);
            const owner = fields['p'] ?? previous;
            return [owner, Option.map(decodeLsof({ ...fields, p: owner }), ({ pid, path }) => ({ pid, path: path.replaceAll(/\\[\\bfnrt]|(?:\\x\p{ASCII_Hex_Digit}{2})+/gv, (escape) => LSOF_ESCAPES.get(escape.slice(1)) ?? LSOF_TEXT.decode(Uint8Array.fromHex(escape.replaceAll(/\P{ASCII_Hex_Digit}/gv, '')))) }))];
        });
        return Array.getSomes(openFiles);
    });

const fromCommands = () => {
    const instance = (pid: number) =>
        runProcess(['ps', '-p', `${pid}`, '-o', 'lstart='], OUTPUT).pipe(Effect.flatMap((result) => (result.hasExitCode(1) && result.stdout.trim() === '' ? Effect.succeedNone : Effect.mapBoth(decodeStarted(result.stdout.trim()), { onFailure: invalidData('instance'), onSuccess: flow(instanceOf, Option.some) }))));
    const find = findInstances((pids) => listProcesses('-p', pids.join(',')));
    const read = <A, R>(processes: readonly Instance[], query: (pids: Array.NonEmptyReadonlyArray<string>) => Effect.Effect<readonly A[], Failure, R>) =>
        Effect.flatMap(
            find(processes),
            flow(
                Array.map(({ pid }) => `${pid}`),
                Array.match({ onEmpty: () => Effect.succeed([]), onNonEmpty: query }),
            ),
        );
    return {
        find,
        instance,
        processes: listProcesses('-A'),
        cpuTime: (processes: readonly Instance[]) => Effect.map(read(processes, readRusage), Duration.ReducerSum.combineAll),
        filesOpenForWrite: (processes: readonly Instance[], paths?: ReadonlySet<string>) => read(processes, (pids) => listDescriptors(pids, paths)),
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { ProcessTable };
