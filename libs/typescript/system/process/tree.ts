import { Array, Data, DateTime, Duration, Effect, FileSystem, Function, Graph, Iterable, Option, Order, type PlatformError, Predicate, Record, Schema, String, Struct } from 'effect';
import { run } from '#/child/run';

// --- [VALUES] --------------------------------------------------------------------------

const PROC = '/proc';
const WRITABLE = /^flags:\t\d*[1256]$/mv;
const ROWS = /^[\t ]*(?<pid>\d+)[\t ]+(?<parent>\d+)[\t ]+(?<started>\S+ +\S+ +\d+ +[\d:]+ +\d+)[\t ]+(?<command>\S.*)$/gmv;
const TIMES = /^[\t ]*(?:(?<days>\d+)-)?(?:(?<hours>\d+):)?(?<minutes>\d+):(?<seconds>\d+(?:\.\d+)?)$/gmv;

// --- [TYPES] ---------------------------------------------------------------------------

class ProcessTree extends Data.Class<{ readonly processes: readonly { readonly pid: number; readonly parent: number; readonly started: DateTime.Utc; readonly command: string }[] }> {
    static readonly read = run(['ps', '-Aww', '-o', 'pid=,ppid=,lstart=,args='], { env: { LC_ALL: 'C', TZ: 'UTC' } }).pipe(
        Effect.map(
            ({ stdout }) =>
                new ProcessTree({
                    processes: stdout
                        .matchAll(ROWS)
                        .flatMap(({ groups: { pid = '', parent = '', started = '', command = '' } = {} }) =>
                            DateTime.make(started).pipe(
                                Option.map((at) => ({ pid: Number(pid), parent: Number(parent), started: at, command })),
                                Option.toArray,
                            ),
                        )
                        .toArray(),
                }),
        ),
        Effect.withSpan('ProcessTree.read'),
    );

    get(pid: number) {
        return this.pipe(indexOf, Graph.getNode(pid));
    }

    subtree(pid: number) {
        return this.#walk(pid, 'outgoing').pipe(Option.map((nodes) => new ProcessTree({ processes: Array.fromIterable(nodes) })));
    }

    ancestor(pid: number, predicate: Predicate.Predicate<ProcessTree['processes'][number]>) {
        return this.#walk(pid, 'incoming').pipe(Option.flatMap((nodes) => Iterable.findFirst(Iterable.drop(nodes, 1), predicate)));
    }

    #walk(pid: number, direction: 'incoming' | 'outgoing') {
        return this.pipe(
            indexOf,
            Option.liftPredicate(Graph.hasNode(pid)),
            Option.map((index) => index.pipe(Graph.dfs({ start: [pid], direction }), Graph.values)),
        );
    }

    // --- [USAGE]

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
                                    .matchAll(TIMES)
                                    .map(({ groups: { days = '0', hours = '0', minutes = '', seconds = '' } = {} }) => Duration.fromInputUnsafe({ days: Number(days), hours: Number(hours), minutes: Number(minutes), seconds: Number(seconds) }))
                                    .toArray(),
                            ),
                        ),
                    ),
                    Effect.map(Duration.ReducerSum.combineAll),
                ),
        }).pipe(Effect.withSpan('ProcessTree.cpu'));
    }

    openWrites(paths?: readonly string[]) {
        const { processes } = this;
        return Effect.gen(function* () {
            const fs = yield* FileSystem.FileSystem;
            const named = yield* Option.fromUndefinedOr(paths).pipe(
                Option.map((stated) => Effect.filter(Array.dedupe(stated), fs.exists, { concurrency: 'unbounded' })),
                Effect.transposeOption,
            );
            const searched = Option.exists(named, Array.isReadonlyArrayEmpty) ? [] : processes;
            const entries = Array.dedupe((yield* fs.exists(`${PROC}/self/fdinfo`)) ? yield* readDescriptors(searched, named) : yield* listDescriptors(searched, named));
            const modified = yield* Effect.forEach(
                Array.dedupe(entries.map(Struct.get('path'))),
                (path) =>
                    readable(fs.stat(path)).pipe(
                        Effect.map(
                            Option.flatMap(({ mtime, type }) =>
                                mtime.pipe(
                                    Option.filter(() => type === 'File'),
                                    Option.map((date) => [path, DateTime.fromDateUnsafe(date)] as const),
                                ),
                            ),
                        ),
                    ),
                { concurrency: 'unbounded' },
            ).pipe(Effect.map((times) => new Map(Array.getSomes(times))));
            return Array.sortWith(
                entries.flatMap((entry) => Array.fromNullishOr(modified.get(entry.path)).map((at) => ({ ...entry, modified: at }))),
                Struct.get('modified'),
                Order.flip(DateTime.Order),
            );
        }).pipe(Effect.withSpan('ProcessTree.openWrites'));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const decodeRusage = Schema.decodeEffect(Schema.Struct({ timebase: Schema.Uint8ArrayFromBase64, usage: Schema.Uint8ArrayFromBase64.pipe(Schema.NullOr, Schema.Array) }).pipe(Schema.fromJsonString));
const decodeLsof = Schema.decodeUnknownOption(
    Schema.Struct({ pid: Schema.FiniteFromString.check(Schema.isUint32()), parent: Schema.FiniteFromString.check(Schema.isUint32()), a: Schema.Literals(['w', 'u']), t: Schema.Literal('REG'), path: Schema.NonEmptyString }).pipe(Schema.encodeKeys({ pid: 'p', parent: 'R', path: 'n' })),
);

const query = (target: Parameters<typeof run>[0], options?: Parameters<typeof run>[1]) => run(target, { ...options, accepts: ({ reason, stderr }) => reason._tag === 'Exited' && (reason.code === 0 || (reason.code === 1 && stderr === '')) });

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

const readable = <A, R>(read: Effect.Effect<A, PlatformError.PlatformError, R>) => Effect.asSome(read).pipe(Effect.catchReasons('PlatformError', { NotFound: () => Effect.succeed(Option.none<A>()), PermissionDenied: () => Effect.succeed(Option.none<A>()) }));

const readDescriptors = Effect.fnUntraced(function* (processes: ProcessTree['processes'], paths: Option.Option<readonly string[]>) {
    const fs = yield* FileSystem.FileSystem;
    const selects = yield* Option.match(paths, { onNone: () => Effect.succeed(String.startsWith('/')), onSome: (named) => Effect.map(Effect.forEach(named, fs.realPath, { concurrency: 'unbounded' }), (real) => (path: string) => real.includes(path)) });
    const held = yield* Effect.forEach(
        processes,
        ({ pid, parent }) =>
            fs.readDirectory(`${PROC}/${pid}/fd`).pipe(
                Effect.flatMap(
                    Effect.forEach((descriptor) =>
                        fs.readLink(`${PROC}/${pid}/fd/${descriptor}`).pipe(
                            Effect.flatMap((path) => (selects(path) ? Effect.map(fs.readFileString(`${PROC}/${pid}/fdinfo/${descriptor}`), (info) => (WRITABLE.test(info) ? [{ pid, parent, path }] : [])) : Effect.succeed([]))),
                            readable,
                        ),
                    ),
                ),
                readable,
            ),
        { concurrency: 'unbounded' },
    );
    return Array.getSomes(Array.getSomes(held).flat()).flat();
});

const listDescriptors = Effect.fnUntraced(function* (processes: ProcessTree['processes'], paths: Option.Option<readonly string[]>) {
    const { stdout } = yield* Array.isReadonlyArrayEmpty(processes) ? Effect.succeed({ stdout: '' }) : query(['lsof', '-w', '-n', '-P', '-F', 'pRftan0', '-p', processes.map(Struct.get('pid')).join(','), ...Option.match(paths, { onNone: () => ['-b'], onSome: (named) => ['-a', '--', ...named] })]);
    const [, written] = Array.mapAccum(stdout.split('\n'), Record.empty<string, string>(), (owner, line) => {
        const fields = Record.fromIterableWith(line.split('\0').filter(String.isNonEmpty), (field) => [field.charAt(0), field.slice(1)]);
        const held = Record.has(fields, 'p') ? fields : owner;
        return [held, decodeLsof({ ...held, ...fields }).pipe(Option.map(Struct.omit(['a', 't'])))];
    });
    return Array.getSomes(written);
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { ProcessTree };
