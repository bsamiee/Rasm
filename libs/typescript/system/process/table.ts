import { Array, Context, DateTime, Duration, Effect, FileSystem, flow, Layer, Option, Order, type PlatformError, Predicate, Record, Schema, String, Struct } from 'effect';
import { type ChildProcess, ChildProcessSpawner } from 'effect/process';
import type { ProcessError } from '#/errors';
import type { ProcessResult } from '#/result';
import { runProcess } from '#/run';
import { Signal } from '#/signal';

// --- [VALUES] --------------------------------------------------------------------------

const PROC = '/proc';
const BOOT = /^btime (?<seconds>\d+)$/mv;
const TICK = Duration.millis(10);
const STAT = /^.*\) \S(?: -?\d+){10} (?<user>\d+) (?<system>\d+)(?: -?\d+){6} (?<started>\d+) /sv;
const UNBOUNDED = { concurrency: 'unbounded' } as const;
const WRITABLE = /^flags:\t\d*[1256]$/mv;
const ROWS = /^[\t ]*(?<pid>\d+)[\t ]+(?<parent>\d+)[\t ]+(?<started>\S+ +\S+ +\d+ +[\d:]+ +\d+)[\t ]+(?<command>\S.*)$/gmv;

// --- [TYPES] ---------------------------------------------------------------------------

interface Process {
    readonly pid: number;
    readonly parent: number;
    readonly started: DateTime.Utc;
    readonly command: string;
}

type Failure = PlatformError.PlatformError | ProcessError;

class ProcessTable extends Context.Service<
    ProcessTable,
    {
        readonly processes: Effect.Effect<readonly Process[], Failure>;
        readonly cpuTime: (processes: readonly Process[]) => Effect.Effect<Duration.Duration, Failure>;
        readonly filesOpenForWrite: (processes: readonly Process[], paths: Option.Option<readonly string[]>) => Effect.Effect<readonly { readonly pid: number; readonly path: string; readonly modified: DateTime.Utc }[], Failure>;
        readonly signal: (processes: readonly Process[], signal: ChildProcess.Signal) => Effect.Effect<void, Failure>;
    }
>()('@rasm/process/table/ProcessTable') {
    static readonly driver = <E, R>(make: Effect.Effect<ProcessTable['Service'], E, R>) => ({ layer: Layer.effect(ProcessTable, make) });

    static readonly layer = ProcessTable.driver(
        Effect.map(Effect.context<ChildProcessSpawner.ChildProcessSpawner | FileSystem.FileSystem>(), (context) => {
            const provide = Effect.provideContext(Context.pick(ChildProcessSpawner.ChildProcessSpawner, FileSystem.FileSystem)(context));
            return { processes: provide(listProcesses('-A')), cpuTime: flow(readCpuTime, provide), filesOpenForWrite: flow(readOpenFiles, provide), signal: flow(sendSignal, provide) };
        }),
    ).layer;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeRusage = Schema.decodeEffect(Schema.Struct({ timebase: Schema.Uint8ArrayFromBase64, usage: Schema.Uint8ArrayFromBase64.pipe(Schema.NullOr, Schema.Array) }).pipe(Schema.fromJsonString));
const decodeLsof = Schema.decodeUnknownOption(Schema.Struct({ pid: Schema.FiniteFromString.check(Schema.isUint32()), a: Schema.Literals(['w', 'u']), t: Schema.Literal('REG'), path: Schema.NonEmptyString }).pipe(Schema.encodeKeys({ pid: 'p', path: 'n' })));
const encodeSignal = Schema.encodeSync(Signal);

const hasProc = FileSystem.FileSystem.use((fs) => fs.exists(`${PROC}/self/fdinfo`));
const unlessGone = <A, R>(read: Effect.Effect<A, PlatformError.PlatformError, R>) =>
    Effect.asSome(read).pipe(
        Effect.catchIf(
            ({ reason, cause }) => reason._tag === 'NotFound' || reason._tag === 'PermissionDenied' || (Predicate.hasProperty(cause, 'code') && cause.code === 'ESRCH'),
            () => Effect.succeed(Option.none<A>()),
        ),
    );

const answered = (result: ProcessResult) => result.exited(0) || (result.exited(1) && result.stderr === '');

// --- [PROCESSES]

const listProcesses = (...selection: Array.NonEmptyReadonlyArray<string>) =>
    Effect.map(runProcess(['ps', ...selection, '-ww', '-o', 'pid=,ppid=,lstart=,args='], { env: { LC_ALL: 'C', TZ: 'UTC' }, accepts: answered }), ({ stdout }) =>
        stdout
            .matchAll(ROWS)
            .flatMap(({ groups: { pid = '', parent = '', started = '', command = '' } = {} }) =>
                DateTime.make(started).pipe(
                    Option.map((at): Process => ({ pid: Number(pid), parent: Number(parent), started: at, command })),
                    Option.toArray,
                ),
            )
            .toArray(),
    );

const readStats = Effect.fnUntraced(function* (processes: readonly Process[]) {
    const fs = yield* FileSystem.FileSystem;
    const boot = Number(BOOT.exec(yield* fs.readFileString(`${PROC}/stat`))?.groups?.['seconds']);
    const stats = yield* Effect.forEach(
        processes,
        ({ pid, started }) =>
            Effect.map(
                unlessGone(fs.readFileString(`${PROC}/${pid}/stat`)),
                flow(
                    Option.flatMapNullishOr((stat) => STAT.exec(stat)?.groups),
                    Option.filter((fields) => (boot + Math.floor(Duration.toSeconds(Duration.times(TICK, Number(fields['started']))))) * 1000 === DateTime.toEpochMillis(started)),
                    Option.map(({ user, system }) => ({ pid, cpu: Duration.times(TICK, Number(user) + Number(system)) })),
                ),
            ),
        UNBOUNDED,
    );
    return Array.getSomes(stats);
});

const listCurrent = (processes: readonly Process[]) =>
    Effect.map(Array.match(processes, { onEmpty: () => Effect.succeed(Array.empty<Process>()), onNonEmpty: (asked) => listProcesses('-p', asked.map(Struct.get('pid')).join(',')) }), (listed) => {
        const starts = new Map(listed.map(({ pid, started }) => [pid, started] as const));
        return processes.filter(({ pid, started }) => Option.exists(Option.fromUndefinedOr(starts.get(pid)), (at) => DateTime.Equivalence(at, started))).map(Struct.get('pid'));
    });

const currentPids = Effect.fnUntraced(function* (processes: readonly Process[]) {
    return yield* (yield* hasProc) ? Effect.map(readStats(processes), Array.map(Struct.get('pid'))) : listCurrent(processes);
});

// --- [CPU_TIME]

const readRusage = (pids: Array.NonEmptyReadonlyArray<number>) =>
    runProcess([
        'osascript',
        '-l',
        'JavaScript',
        '-e',
        `ObjC.bindFunction('proc_pid_rusage', ['int', ['int', 'int', 'void *']]); ObjC.bindFunction('mach_timebase_info', ['int', ['void *']]); function run(pids) { const read = (size, fill) => { const data = $.NSMutableData.dataWithLength(size); return fill(data.mutableBytes) === 0 ? data.base64EncodedStringWithOptions(0).js : null; }; return JSON.stringify({ timebase: read(8, $.mach_timebase_info), usage: pids.map((pid) => read(96, (bytes) => $.proc_pid_rusage(Number(pid), 0, bytes))) }); }`,
        ...pids.map((pid) => `${pid}`),
    ]).pipe(
        Effect.flatMap(({ stdout }) => Effect.orDie(decodeRusage(stdout))),
        Effect.map(({ timebase, usage }) => {
            const scale = new DataView(timebase.buffer, timebase.byteOffset, timebase.byteLength);
            return usage.filter(Predicate.isNotNull).map((bytes) => {
                const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
                return Duration.nanos(((view.getBigUint64(16, true) + view.getBigUint64(24, true)) * BigInt(scale.getUint32(0, true))) / BigInt(scale.getUint32(4, true)));
            });
        }),
    );

const readCpuTime = Effect.fnUntraced(function* (processes: readonly Process[]) {
    const times = yield* (yield* hasProc) ? Effect.map(readStats(processes), Array.map(Struct.get('cpu'))) : Effect.flatMap(listCurrent(processes), Array.match({ onEmpty: () => Effect.succeed(Array.empty<Duration.Duration>()), onNonEmpty: readRusage }));
    return Duration.ReducerSum.combineAll(times);
});

// --- [OPEN_FILES]

const readDescriptors = Effect.fnUntraced(function* (pids: Array.NonEmptyReadonlyArray<number>, paths: Option.Option<readonly string[]>) {
    const fs = yield* FileSystem.FileSystem;
    const selects = Option.match(paths, { onNone: () => String.startsWith('/'), onSome: (named) => (path: string) => named.includes(path) });
    const held = yield* Effect.forEach(
        pids,
        (pid) =>
            fs.readDirectory(`${PROC}/${pid}/fd`).pipe(
                Effect.flatMap(
                    Effect.forEach((descriptor) =>
                        fs.readLink(`${PROC}/${pid}/fd/${descriptor}`).pipe(
                            Effect.flatMap((path) => (selects(path) ? Effect.map(fs.readFileString(`${PROC}/${pid}/fdinfo/${descriptor}`), (info) => (WRITABLE.test(info) ? [{ pid, path }] : [])) : Effect.succeed([]))),
                            unlessGone,
                        ),
                    ),
                ),
                unlessGone,
            ),
        UNBOUNDED,
    );
    return Array.getSomes(Array.getSomes(held).flat()).flat();
});

const listDescriptors = (pids: Array.NonEmptyReadonlyArray<number>, paths: Option.Option<readonly string[]>) =>
    Effect.map(runProcess(['lsof', '-w', '-n', '-P', '-F', 'pftan0', '-p', pids.join(','), ...Option.match(paths, { onNone: () => ['-b'], onSome: (named) => ['-a', ...named] })], { accepts: answered }), ({ stdout }) => {
        const [, written] = Array.mapAccum(stdout.split('\n'), Record.empty<string, string>(), (owner, line) => {
            const fields = Record.fromIterableWith(line.split('\0').filter(String.isNonEmpty), (field) => [field.charAt(0), field.slice(1)]);
            const held = Record.has(fields, 'p') ? fields : owner;
            return [held, Option.map(decodeLsof({ ...held, ...fields }), Struct.pick(['pid', 'path']))];
        });
        return Array.getSomes(written);
    });

const readOpenFiles = Effect.fnUntraced(function* (processes: readonly Process[], paths: Option.Option<readonly string[]>) {
    const fs = yield* FileSystem.FileSystem;
    const named = yield* paths.pipe(
        Option.map((stated) =>
            Effect.map(
                Effect.forEach(stated, (path) => unlessGone(fs.realPath(path)), UNBOUNDED),
                flow(Array.getSomes, Array.dedupe),
            ),
        ),
        Effect.transposeOption,
    );
    const pids = yield* Option.exists(named, Array.isReadonlyArrayEmpty) ? Effect.succeed(Array.empty<number>()) : currentPids(processes);
    const search = (yield* hasProc) ? readDescriptors : listDescriptors;
    const held = Array.dedupe(yield* Array.match(pids, { onEmpty: () => Effect.succeed(Array.empty<{ readonly pid: number; readonly path: string }>()), onNonEmpty: (current) => search(current, named) }));
    const modified = yield* Effect.forEach(
        Array.dedupe(held.map(Struct.get('path'))),
        (path) =>
            Effect.map(
                unlessGone(fs.stat(path)),
                Option.flatMap(({ mtime, type }) => (type === 'File' ? Option.map(mtime, (date) => [path, DateTime.fromDateUnsafe(date)] as const) : Option.none())),
            ),
        UNBOUNDED,
    ).pipe(Effect.map((times) => new Map(Array.getSomes(times))));
    return Array.sortWith(
        held.flatMap((entry) => Array.fromNullishOr(modified.get(entry.path)).map((at) => ({ ...entry, modified: at }))),
        Struct.get('modified'),
        Order.flip(DateTime.Order),
    );
});

// --- [SIGNALS]

const sendSignal = (processes: readonly Process[], signal: ChildProcess.Signal) =>
    Effect.flatMap(
        currentPids(processes),
        Array.match({
            onEmpty: () => Effect.void,
            onNonEmpty: (pids) => Effect.asVoid(runProcess(['kill', '-s', encodeSignal(signal), ...pids.map((pid) => `${pid}`)], { env: { LC_ALL: 'C' }, accepts: (sent) => sent.exited(0) || (sent.stderr !== '' && Array.fromIterable(String.linesIterator(sent.stderr)).every(String.endsWith('No such process'))) })),
        }),
    );

// --- [EXPORTS] -------------------------------------------------------------------------

export { ProcessTable };
