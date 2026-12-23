import { Array, Data, DateTime, Duration, Effect, FileSystem, Filter, Function, Graph, Iterable, Option, Order, type PlatformError, Predicate, Record, Result, Schema, String, Struct, pipe } from 'effect';
import { run } from '#/child/run';

// --- [VALUES] --------------------------------------------------------------------------

const PROC = '/proc';
const WRITABLE = /^flags:\t\d*[1256]$/mv;
const PS_ROWS = /^[\t ]*(?<pid>\d+)[\t ]+(?<parent>\d+)[\t ](?<command>.*)$/gmv;
const PS_STARTS = /^[\t ]*(?<pid>\d+)[\t ]+(?<start>\S.*\S)[\t ]*$/gmv;
const PS_TIMES = /^[\t ]*(?:(?<days>\d+)-)?(?:(?<hours>\d+):)?(?<minutes>\d+):(?<seconds>\d+(?:\.\d+)?)$/gmv;

// --- [TYPES] ---------------------------------------------------------------------------

class ProcessTree extends Data.Class<{ readonly processes: readonly { readonly pid: number; readonly parent: number; readonly command: string }[] }> {
    static readonly read = run(['ps', '-Aww', '-o', 'pid=,ppid=,args='], { env: { LC_ALL: 'C' } }).pipe(
        Effect.map(
            ({ stdout }) =>
                new ProcessTree({
                    processes: stdout
                        .matchAll(PS_ROWS)
                        .map(({ groups: { pid = '', parent = '', command = '' } = {} }) => ({ pid: Number(pid), parent: Number(parent), command }))
                        .toArray(),
                }),
        ),
        Effect.withSpan('ProcessTree.read'),
    );

    static readonly started = Effect.fn('ProcessTree.started')((pids: readonly number[]) =>
        Array.match(Array.dedupe(pids), {
            onEmpty: () => Effect.succeed<ReadonlyMap<number, DateTime.Utc>>(new Map()),
            onNonEmpty: (some) =>
                query(['ps', '-o', 'pid=,lstart=', '-p', some.join(',')], { env: { LC_ALL: 'C', TZ: 'UTC' } }).pipe(
                    Effect.map(
                        ({ stdout }): ReadonlyMap<number, DateTime.Utc> =>
                            new Map(
                                stdout.matchAll(PS_STARTS).flatMap(({ groups: { pid = '', start = '' } = {} }) =>
                                    DateTime.make(start).pipe(
                                        Option.map((at) => [Number(pid), at] as const),
                                        Option.toArray,
                                    ),
                                ),
                            ),
                    ),
                ),
        }),
    );

    static readonly openWrites = Effect.fn('ProcessTree.openWrites')(function* (paths: readonly string[]) {
        const fs = yield* FileSystem.FileSystem;
        const existing = yield* Effect.filter(Array.dedupe(paths), fs.exists, { concurrency: 'unbounded' });
        return yield* readOpenWrites(existing, {
            flags: Array.prepend('--'),
            kernel: Effect.fnUntraced(function* (selected) {
                const [{ processes }, real] = yield* Effect.all([ProcessTree.read, Effect.forEach(selected, fs.realPath, { concurrency: 'unbounded' })]);
                return yield* readDescriptors(processes, (path) => real.includes(path));
            }),
        });
    });

    openWrites() {
        return readOpenWrites(this.processes, { flags: (processes) => ['-b', '-p', processes.map(Struct.get('pid')).join(',')], kernel: (processes) => readDescriptors(processes, String.startsWith('/')) }).pipe(Effect.withSpan('ProcessTree.openWrites'));
    }

    cpu() {
        return Array.match(Array.dedupe(this.processes.map(({ pid }) => `${pid}`)), {
            onEmpty: () => Effect.succeed(Duration.zero),
            onNonEmpty: (pids) =>
                run([
                    'osascript',
                    '-l',
                    'JavaScript',
                    '-e',
                    `ObjC.bindFunction('proc_pid_rusage', ['int', ['int', 'int', 'void *']]); ObjC.bindFunction('mach_timebase_info', ['int', ['void *']]); function run(pids) { const read = (size, fill) => { const data = $.NSMutableData.dataWithLength(size); return fill(data.mutableBytes) === 0 ? data.base64EncodedStringWithOptions(0).js : null; }; return JSON.stringify({ timebase: read(8, $.mach_timebase_info), usage: pids.map((pid) => read(96, (bytes) => $.proc_pid_rusage(Number(pid), 0, bytes))) }); }`,
                    ...pids,
                ]).pipe(
                    Effect.flatMap(({ stdout }) => decodeRusage(stdout)),
                    Effect.map(({ timebase, usage }) => {
                        const scale = new DataView(timebase.buffer, timebase.byteOffset, timebase.byteLength);
                        return usage.filter(Predicate.isNotNull).map((bytes) => {
                            const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
                            return Duration.nanos(((view.getBigUint64(16, true) + view.getBigUint64(24, true)) * BigInt(scale.getUint32(0, true))) / BigInt(scale.getUint32(4, true)));
                        });
                    }),
                    Effect.catchReason('PlatformError', 'NotFound', () =>
                        query(['ps', '-o', 'time=', '-p', pids.join(',')], { env: { LC_ALL: 'C' } }).pipe(
                            Effect.map(({ stdout }) =>
                                stdout
                                    .matchAll(PS_TIMES)
                                    .map(({ groups: { days = '0', hours = '0', minutes = '', seconds = '' } = {} }) => Duration.fromInputUnsafe({ days: Number(days), hours: Number(hours), minutes: Number(minutes), seconds: Number(seconds) }))
                                    .toArray(),
                            ),
                        ),
                    ),
                    Effect.map(Duration.ReducerSum.combineAll),
                ),
        }).pipe(Effect.withSpan('ProcessTree.cpu'));
    }

    get(pid: number) {
        return this.pipe(indexOf, Graph.getNode(pid));
    }

    subtree(pid: number) {
        return this.#walk(pid, 'outgoing').pipe(Option.map((nodes) => new ProcessTree({ processes: Array.fromIterable(nodes) })));
    }

    ancestor(pid: number, predicate: (process: ProcessTree['processes'][number]) => boolean) {
        return this.#walk(pid, 'incoming').pipe(Option.flatMap((nodes) => Iterable.findFirst(Iterable.drop(nodes, 1), predicate)));
    }

    #walk(pid: number, direction: 'incoming' | 'outgoing') {
        return this.pipe(
            indexOf,
            Option.liftPredicate(Graph.hasNode(pid)),
            Option.map((index) => index.pipe(Graph.dfs({ start: [pid], direction }), Graph.values)),
        );
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeRusage = Schema.decodeEffect(Schema.Struct({ timebase: Schema.Uint8ArrayFromBase64, usage: Schema.Uint8ArrayFromBase64.pipe(Schema.NullOr, Schema.Array) }).pipe(Schema.fromJsonString));
const decodeLsof = Schema.decodeUnknownOption(
    Schema.Struct({ pid: Schema.FiniteFromString.check(Schema.isUint32()), parent: Schema.FiniteFromString.check(Schema.isUint32()), a: Schema.Literals(['w', 'u']), t: Schema.Literal('REG'), path: Schema.NonEmptyString }).pipe(Schema.encodeKeys({ pid: 'p', parent: 'R', path: 'n' })),
);

const query = (...command: Parameters<typeof run>) => run(...command).pipe(Effect.catchReason('ExitError', 'Exited', (reason, exited) => (reason.code === 1 && exited.stderr === '' ? Effect.succeed(exited) : exited)));

const indexOf = Function.memoize((tree: ProcessTree) => {
    const byPid = new Map(tree.processes.map((entry) => [entry.pid, entry] as const));
    return Graph.fromSnapshot({
        type: 'directed',
        nodes: Array.sortWith(byPid.values(), Struct.get('pid'), Order.Number).map((entry) => ({ index: entry.pid, data: entry })),
        edges: byPid
            .values()
            .filter(({ pid, parent }) => parent !== pid && byPid.has(parent))
            .map(({ pid, parent }, index) => ({ index, source: parent, target: pid, data: undefined }))
            .toArray(),
    });
});

const skipUnreadable = <A, R>(read: Effect.Effect<Result.Result<A, void>, PlatformError.PlatformError, R>) => Effect.catchReasons(read, 'PlatformError', { NotFound: () => Effect.succeed(Result.failVoid), PermissionDenied: () => Effect.succeed(Result.failVoid) });

const readDescriptors = Effect.fnUntraced(function* (processes: ProcessTree['processes'], selects: Predicate.Predicate<string>) {
    const fs = yield* FileSystem.FileSystem;
    const held = yield* Effect.filterMapEffect(
        processes,
        ({ pid, parent }) =>
            fs.readDirectory(`${PROC}/${pid}/fd`).pipe(
                Effect.flatMap(
                    Effect.filterMapEffect((descriptor) =>
                        fs.readLink(`${PROC}/${pid}/fd/${descriptor}`).pipe(
                            Effect.flatMap((path) => (selects(path) ? Effect.map(fs.readFileString(`${PROC}/${pid}/fdinfo/${descriptor}`), (info) => (WRITABLE.test(info) ? Result.succeed({ pid, parent, path }) : Result.failVoid)) : Effect.succeed(Result.failVoid))),
                            skipUnreadable,
                        ),
                    ),
                ),
                Effect.map(Result.succeed),
                skipUnreadable,
            ),
        { concurrency: 'unbounded' },
    );
    return held.flat();
});

const listDescriptors = Effect.fnUntraced(function* (flags: readonly string[]) {
    const { stdout } = yield* query(['lsof', '-w', '-n', '-P', '-F', 'pRftan0', ...flags]);
    const [, written] = Array.mapAccum(stdout.split('\n'), Record.empty<string, string>(), (owner, line) => {
        const fields = Record.fromIterableWith(line.split('\0').filter(String.isNonEmpty), (field) => [field.charAt(0), field.slice(1)]);
        const held = Record.has(fields, 'p') ? fields : owner;
        return [held, decodeLsof({ ...held, ...fields }).pipe(Option.map(Struct.omit(['a', 't'])))];
    });
    return Array.getSomes(written);
});

const readOpenWrites = <A, E, R>(targets: readonly A[], from: { readonly flags: (targets: Array.NonEmptyReadonlyArray<A>) => readonly string[]; readonly kernel: (targets: Array.NonEmptyReadonlyArray<A>) => Effect.Effect<Effect.Success<ReturnType<typeof readDescriptors>>, E, R> }) =>
    Array.match(targets, {
        onEmpty: () => Effect.succeed(Array.empty()),
        onNonEmpty: Effect.fnUntraced(function* (selected: Array.NonEmptyReadonlyArray<A>) {
            const fs = yield* FileSystem.FileSystem;
            const entries = Array.dedupe((yield* fs.exists(`${PROC}/self/fdinfo`)) ? yield* from.kernel(selected) : yield* listDescriptors(from.flags(selected)));
            const modified = Record.fromEntries(
                yield* Effect.filterMapEffect(
                    Array.dedupe(entries.map(Struct.get('path'))),
                    (path) =>
                        fs.stat(path).pipe(
                            Effect.map(({ mtime, type }) =>
                                mtime.pipe(
                                    Option.filter(() => type === 'File'),
                                    Option.map((date) => [path, DateTime.fromDateUnsafe(date)] as const),
                                    Result.fromOption(Function.constVoid),
                                ),
                            ),
                            skipUnreadable,
                        ),
                    { concurrency: 'unbounded' },
                ),
            );
            return pipe(entries, Array.filterMap(Filter.fromPredicateOption((entry) => Option.map(Record.get(modified, entry.path), (at) => ({ ...entry, modified: at })))), Array.sortWith(Struct.get('modified'), Order.flip(DateTime.Order)));
        }),
    });

// --- [EXPORTS] -------------------------------------------------------------------------

export { ProcessTree };
