import { Array, Context, DateTime, Duration, Effect, FileSystem, flow, HashSet, Layer, Option, Order, type PlatformError, Predicate, Record, Result, Schema, String, Struct } from 'effect';
import { Base64 } from 'effect/encoding';
import type { ChildProcess, ChildProcessSpawner } from 'effect/process';
import type { ProcessError } from '#/errors';
import type { ProcessResult } from '#/result';
import { runProcess } from '#/run';
import { Signal } from '#/signal';

// --- [VALUES] --------------------------------------------------------------------------

const PROC = '/proc';
const BOOT_ID = `${PROC}/sys/kernel/random/boot_id`;
const BOOT_TIME = /^btime (?<seconds>\d+)$/mv;
const TICK = Duration.millis(10);
const STAT = /^\d+ \((?<name>.*)\) \S (?<parent>\d+)(?: -?\d+){9} (?<user>\d+) (?<system>\d+)(?: -?\d+){6} (?<start>\d+) /sv;
const WRITABLE = /^flags:\t\d*[1256]$/mv;
const ROWS = /^[\t ]*(?<pid>\d+)[\t ]+(?<parent>\d+)[\t ]+(?<started>\S+ +\S+ +\d+ +[\d:]+ +\d+)[\t ]+(?<command>\S.*)$/gmv;
const TIMES = /^[\t ]*(?:(?<days>\d+)-)?(?:(?<hours>\d+):)?(?<minutes>\d+):(?<seconds>\d+(?:\.\d+)?)[\t ]*$/gmv;
const UNBOUNDED = { concurrency: 'unbounded' } as const;

// --- [TYPES] ---------------------------------------------------------------------------

type Instance = { readonly pid: number; readonly instance: string };
type Failure = PlatformError.PlatformError | ProcessError;

class ProcessTable extends Context.Service<
    ProcessTable,
    {
        readonly processes: Effect.Effect<readonly { readonly pid: number; readonly instance: string; readonly parentPid: number; readonly started: DateTime.Utc; readonly commandLine: string }[], Failure>;
        readonly cpuTime: (processes: readonly Instance[]) => Effect.Effect<Duration.Duration, Failure>;
        readonly filesOpenForWrite: (processes: readonly Instance[], paths?: readonly string[]) => Effect.Effect<readonly { readonly pid: number; readonly path: string; readonly modified: DateTime.Utc }[], Failure>;
        readonly signal: (processes: readonly Instance[], signal: ChildProcess.Signal) => Effect.Effect<void, Failure>;
    }
>()('@rasm/process/table/ProcessTable') {
    static readonly driver = <E, R>(make: Effect.Effect<Omit<ProcessTable['Service'], 'filesOpenForWrite'> & { readonly filesOpenForWrite: (processes: readonly Instance[], paths?: ReadonlySet<string>) => Effect.Effect<readonly { readonly pid: number; readonly path: string }[], Failure> }, E, R>) => ({
        layer: Layer.effect(
            ProcessTable,
            Effect.map(Effect.all([make, FileSystem.FileSystem]), ([table, fs]) => ({
                ...table,
                filesOpenForWrite: Effect.fnUntraced(function* (processes, paths) {
                    const realPaths = paths && new Set(Array.getSomes(yield* Effect.forEach(paths, (path) => unlessGone(fs.realPath(path)), UNBOUNDED)));
                    const openFiles = realPaths?.size === 0 ? [] : Array.dedupe(yield* table.filesOpenForWrite(processes, realPaths));
                    const files = yield* Effect.forEach(
                        Array.dedupe(openFiles.map(Struct.get('path'))),
                        (path) =>
                            Effect.map(
                                unlessGone(fs.stat(path)),
                                Option.flatMap(({ mtime, type }) => (type === 'File' ? Option.map(mtime, (date) => [path, DateTime.fromDateUnsafe(date)] as const) : Option.none())),
                            ),
                        UNBOUNDED,
                    );
                    const modifiedByPath = new Map(Array.getSomes(files));
                    return Array.sortWith(
                        openFiles.flatMap((entry) => Array.fromNullishOr(modifiedByPath.get(entry.path)).map((modified) => ({ ...entry, modified }))),
                        Struct.get('modified'),
                        Order.flip(DateTime.Order),
                    );
                }),
            })),
        ),
    });

    static readonly layer = FileSystem.FileSystem.use((fs) => Effect.all([fs.readFileString(BOOT_ID), fs.readFileString(`${PROC}/self/stat`)])).pipe(
        Effect.isSuccess,
        Effect.map((readsItself) => ProcessTable.driver(readsItself ? readProc : runCommands).layer),
        Layer.unwrap,
    );
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const encodeSignal = Schema.encodeSync(Signal);

const unlessGone = <A, R>(read: Effect.Effect<A, PlatformError.PlatformError, R>) =>
    Effect.asSome(read).pipe(
        Effect.catchIf(
            ({ reason, cause }) => reason._tag === 'NotFound' || reason._tag === 'PermissionDenied' || (Predicate.hasProperty(cause, 'code') && cause.code === 'ESRCH'),
            () => Effect.succeed(Option.none<A>()),
        ),
    );

const filterInstances = <A extends Instance>(processes: readonly Instance[], candidates: readonly A[]) => {
    const instances = HashSet.fromIterable(processes.map(Struct.pick(['pid', 'instance'])));
    return candidates.filter(({ pid, instance }) => HashSet.has(instances, { pid, instance }));
};

const sendSignal = (processes: readonly Instance[], signal: ChildProcess.Signal) =>
    Array.match(processes, {
        onEmpty: () => Effect.void,
        onNonEmpty: (running) =>
            Effect.asVoid(
                runProcess(['sh', '-c', 'kill -s "$0" "$@"', encodeSignal(signal), ...running.map(({ pid }) => `${pid}`)], {
                    env: { LC_ALL: 'C' },
                    accepts: (result) => (result.stderr === '' ? result.hasExitCode(0) : Array.fromIterable(String.linesIterator(result.stderr)).every((line) => line === '' || line.endsWith('No such process'))),
                }),
            ),
    });

// --- [LINUX]

const readProc = Effect.gen(function* () {
    const fs = yield* FileSystem.FileSystem;
    const provide = Effect.provideContext(yield* Effect.context<ChildProcessSpawner.ChildProcessSpawner>());
    const readFiles = Effect.fnUntraced(function* (paths: readonly string[]) {
        const files = yield* Effect.forEach(
            paths,
            (path) =>
                fs.readFileString(path).pipe(
                    Effect.map((text): Result.Result<string, string> => Result.succeed(text)),
                    Effect.catchReason('PlatformError', 'PermissionDenied', () => Effect.succeed<Result.Result<string, string>>(Result.fail(path))),
                    unlessGone,
                ),
            UNBOUNDED,
        );
        const lines = yield* Array.match(Array.getFailures(Array.getSomes(files)), {
            onEmpty: () => Effect.succeed([]),
            onNonEmpty: (deniedPaths) => Effect.map(provide(runProcess(['sh', '-c', 'for file; do base64 -w0 "$file"; echo; done', 'sh', ...deniedPaths], { accepts: () => true })), ({ stdout }) => Array.zip(deniedPaths, stdout.split('\n'))),
        });
        const encoded = new Map(lines);
        return files.map(Option.flatMap(Result.match({ onSuccess: Option.some<string>, onFailure: (path) => Option.flatMap(Option.fromUndefinedOr(encoded.get(path)), (text) => Result.getSuccess(Base64.decodeString(text))) })));
    });
    const readStats = Effect.fnUntraced(function* (pids: readonly number[]) {
        const boot = (yield* fs.readFileString(BOOT_ID)).trim();
        const stats = Array.map(
            yield* readFiles(pids.map((pid) => `${PROC}/${pid}/stat`)),
            Option.flatMapNullishOr((stat) => STAT.exec(stat)?.groups),
        );
        return Array.zip(pids, stats).flatMap(([pid, stat]) => Option.toArray(stat).map(({ name = '', parent, user, system, start }) => ({ pid, instance: `${boot}:${start}`, name, parent: Number(parent), start: Duration.times(TICK, Number(start)), cpu: Duration.times(TICK, Number(user) + Number(system)) })));
    });
    const find = (processes: readonly Instance[]) => Effect.map(readStats(Array.dedupe(processes.map(Struct.get('pid')))), (stats) => filterInstances(processes, stats));
    return {
        processes: Effect.gen(function* () {
            const stats = yield* Effect.flatMap(fs.readDirectory(PROC), (names) => readStats(names.map(Number).filter(Number.isInteger)));
            const boot = Duration.seconds(Number(BOOT_TIME.exec(yield* fs.readFileString(`${PROC}/stat`))?.groups?.['seconds']));
            const commands = yield* readFiles(stats.map(({ pid }) => `${PROC}/${pid}/cmdline`));
            return Array.zipWith(stats, commands, ({ pid, instance, name, parent, start }, words) => ({
                pid,
                instance,
                parentPid: parent,
                started: boot.pipe(Duration.sum(start), Duration.toMillis, DateTime.makeUnsafe, DateTime.startOf('second')),
                commandLine: words.pipe(
                    Option.map((text) => text.replaceAll('\0', ' ').trimEnd()),
                    Option.filter(String.isNonEmpty),
                    Option.getOrElse(() => `[${name}]`),
                ),
            }));
        }),
        cpuTime: (processes: readonly Instance[]) => Effect.map(find(processes), (stats) => Duration.ReducerSum.combineAll(stats.map(Struct.get('cpu')))),
        filesOpenForWrite: Effect.fnUntraced(function* (processes: readonly Instance[], paths: ReadonlySet<string> | undefined) {
            const readDescriptor = Effect.fnUntraced(function* (pid: number, descriptor: string) {
                const path = yield* fs.readLink(`${PROC}/${pid}/fd/${descriptor}`);
                const isHeld = (paths?.has(path) ?? path.startsWith('/')) && WRITABLE.test(yield* fs.readFileString(`${PROC}/${pid}/fdinfo/${descriptor}`));
                return isHeld ? [{ pid, path }] : [];
            });
            const descriptors = yield* Effect.forEach(
                yield* find(processes),
                ({ pid }) =>
                    unlessGone(
                        Effect.flatMap(
                            fs.readDirectory(`${PROC}/${pid}/fd`),
                            Effect.forEach((descriptor) => unlessGone(readDescriptor(pid, descriptor))),
                        ),
                    ),
                UNBOUNDED,
            );
            return Array.getSomes(Array.getSomes(descriptors).flat()).flat();
        }),
        signal: (processes: readonly Instance[], signal: ChildProcess.Signal) => Effect.flatMap(find(processes), (running) => provide(sendSignal(running, signal))),
    };
});

// --- [OTHER_SYSTEMS]

const decodeRusage = Schema.decodeEffect(Schema.Struct({ timebase: Schema.Uint8ArrayFromBase64, usage: Schema.Uint8ArrayFromBase64.pipe(Schema.NullOr, Schema.Array) }).pipe(Schema.fromJsonString));
const decodeLsof = Schema.decodeUnknownOption(Schema.Struct({ pid: Schema.FiniteFromString.check(Schema.isUint32()), a: Schema.Literals(['w', 'u']), t: Schema.Literal('REG'), path: Schema.NonEmptyString }).pipe(Schema.encodeKeys({ pid: 'p', path: 'n' })));

const isAnswer = (result: ProcessResult) => result.hasExitCode(0) || (result.hasExitCode(1) && result.stderr === '');

const listProcesses = (...selection: Array.NonEmptyReadonlyArray<string>) =>
    Effect.map(runProcess(['ps', ...selection, '-ww', '-o', 'pid=,ppid=,lstart=,args='], { env: { LC_ALL: 'C', TZ: 'UTC' }, accepts: isAnswer }), ({ stdout }) =>
        stdout
            .matchAll(ROWS)
            .flatMap(({ groups: { pid = '', parent = '', started = '', command = '' } = {} }) =>
                DateTime.make(started).pipe(
                    Option.map((start) => ({ pid: Number(pid), instance: `${DateTime.toEpochMillis(start) / 1000}`, parentPid: Number(parent), started: start, commandLine: command })),
                    Option.toArray,
                ),
            )
            .toArray(),
    );

const readRusage = (pids: Array.NonEmptyReadonlyArray<string>) =>
    runProcess([
        'osascript',
        '-l',
        'JavaScript',
        '-e',
        `ObjC.bindFunction('proc_pid_rusage', ['int', ['int', 'int', 'void *']]); ObjC.bindFunction('mach_timebase_info', ['int', ['void *']]); function run(pids) { const read = (size, fill) => { const data = $.NSMutableData.dataWithLength(size); return fill(data.mutableBytes) === 0 ? data.base64EncodedStringWithOptions(0).js : null; }; return JSON.stringify({ timebase: read(8, $.mach_timebase_info), usage: pids.map((pid) => read(96, (bytes) => $.proc_pid_rusage(Number(pid), 0, bytes))) }); }`,
        ...pids,
    ]).pipe(
        Effect.flatMap(({ stdout }) => Effect.orDie(decodeRusage(stdout))),
        Effect.map(({ timebase, usage }) => {
            const scale = new DataView(timebase.buffer, timebase.byteOffset, timebase.byteLength);
            return usage.filter(Predicate.isNotNull).map((bytes) => {
                const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
                return Duration.nanos(((view.getBigUint64(16, true) + view.getBigUint64(24, true)) * BigInt(scale.getUint32(0, true))) / BigInt(scale.getUint32(4, true)));
            });
        }),
        Effect.catchReason('PlatformError', 'NotFound', () => listTimes(pids)),
    );

const listTimes = (pids: Array.NonEmptyReadonlyArray<string>) =>
    Effect.map(runProcess(['ps', '-o', 'time=', '-p', pids.join(',')], { env: { LC_ALL: 'C' }, accepts: isAnswer }), ({ stdout }) =>
        stdout
            .matchAll(TIMES)
            .map(({ groups: { days = '0', hours = '0', minutes = '', seconds = '' } = {} }) => Duration.fromInputUnsafe({ days: Number(days), hours: Number(hours), minutes: Number(minutes), seconds: Number(seconds) }))
            .toArray(),
    );

const listDescriptors = (pids: Array.NonEmptyReadonlyArray<string>, paths: ReadonlySet<string> | undefined) =>
    Effect.map(runProcess(['lsof', '-w', '-n', '-P', '-F', 'pftan0', '-p', pids.join(','), ...(paths === undefined ? ['-b'] : ['-a', ...paths])], { accepts: isAnswer }), ({ stdout }) => {
        const [, openFiles] = Array.mapAccum(stdout.split('\n'), Record.empty<string, string>(), (previous, line) => {
            const fields = Record.fromIterableWith(line.split('\0').filter(String.isNonEmpty), (field) => [field.charAt(0), field.slice(1)]);
            const owner = Record.has(fields, 'p') ? fields : previous;
            return [owner, Option.map(decodeLsof({ ...owner, ...fields }), Struct.pick(['pid', 'path']))];
        });
        return Array.getSomes(openFiles);
    });

const runCommands = Effect.map(Effect.context<ChildProcessSpawner.ChildProcessSpawner>(), (context) => {
    const provide = Effect.provideContext(context);
    const find = (processes: readonly Instance[]) => Array.match(Array.dedupe(processes.map(Struct.get('pid'))), { onEmpty: () => Effect.succeed([]), onNonEmpty: (pids) => Effect.map(listProcesses('-p', pids.join(',')), (candidates) => filterInstances(processes, candidates)) });
    const readFound = <A>(processes: readonly Instance[], read: (pids: Array.NonEmptyReadonlyArray<string>) => Effect.Effect<readonly A[], Failure, ChildProcessSpawner.ChildProcessSpawner>) =>
        provide(
            Effect.flatMap(
                find(processes),
                flow(
                    Array.map(({ pid }) => `${pid}`),
                    Array.match({ onEmpty: () => Effect.succeed([]), onNonEmpty: read }),
                ),
            ),
        );
    return {
        processes: provide(listProcesses('-A')),
        cpuTime: (processes: readonly Instance[]) => Effect.map(readFound(processes, readRusage), Duration.ReducerSum.combineAll),
        filesOpenForWrite: (processes: readonly Instance[], paths: ReadonlySet<string> | undefined) => readFound(processes, (pids) => listDescriptors(pids, paths)),
        signal: (processes: readonly Instance[], signal: ChildProcess.Signal) => provide(Effect.flatMap(find(processes), (running) => sendSignal(running, signal))),
    };
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { ProcessTable };
