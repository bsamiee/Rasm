import { Array, Data, DateTime, Duration, Effect, FileSystem, Filter, Function, Graph, Iterable, Option, Order, Predicate, Record, Result, Schema, String, Struct, flow, pipe } from 'effect';
import { run } from '#/child/run';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PS_ROWS = /^[\t ]*(?<pid>\d+)[\t ]+(?<parent>\d+)[\t ](?<command>.*)$/gmv;
const PS_STARTS = /^[\t ]*(?<pid>\d+)[\t ]+(?<start>\S.*\S)[\t ]*$/gmv;
const PS_TIMES = /^[\t ]*(?:(?<days>\d+)-)?(?:(?<hours>\d+):)?(?<minutes>\d+):(?<seconds>\d+(?:\.\d+)?)$/gmv;

// --- [MODELS] --------------------------------------------------------------------------

const decodeRusage = Schema.decodeEffect(Schema.Struct({ timebase: Schema.Uint8ArrayFromBase64, usage: Schema.Uint8ArrayFromBase64.pipe(Schema.NullOr, Schema.Array) }).pipe(Schema.fromJsonString));
const decodeLsof = Schema.decodeUnknownOption(
    Schema.Struct({ pid: Schema.FiniteFromString.check(Schema.isUint32()), parent: Schema.FiniteFromString.check(Schema.isUint32()), a: Schema.Literals(['w', 'u']), t: Schema.Literal('REG'), path: Schema.NonEmptyString }).pipe(Schema.encodeKeys({ pid: 'p', parent: 'R', path: 'n' })),
);

class ProcessTree extends Data.Class<{ readonly processes: readonly { readonly pid: number; readonly parent: number; readonly command: string }[] }> {
    // --- [CONSTRUCTION]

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

    static readonly started = Effect.fn('ProcessTree.started')(function* (pids: readonly number[]) {
        return yield* Array.match(Array.dedupe(pids), {
            onEmpty: () => Effect.succeed<ReadonlyMap<number, DateTime.Utc>>(new Map()),
            onNonEmpty: (some) =>
                run(['ps', '-o', 'pid=,lstart=', '-p', some.join(',')], { env: { LC_ALL: 'C' } }).pipe(
                    Effect.catchReason('ExitError', 'Exited', (reason, exited) => (reason.code === 1 && exited.stdout === '' ? Effect.succeed(exited) : exited)),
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
        });
    });

    static readonly openWrites = Effect.fn('ProcessTree.openWrites')(function* (paths: readonly string[]) {
        const fs = yield* FileSystem.FileSystem;
        const existing = yield* Effect.filter(Array.dedupe(paths), fs.exists, { concurrency: 'unbounded' });
        return yield* Option.liftPredicate(existing, Array.isReadonlyArrayNonEmpty).pipe(Option.map(Array.prepend('--')), readOpenWrites);
    });

    // --- [QUERIES]

    openWrites() {
        return Option.liftPredicate(this.processes, Array.isReadonlyArrayNonEmpty).pipe(
            Option.map((processes) => Array.make('-b', '-p', processes.map(Struct.get('pid')).join(','))),
            readOpenWrites,
            Effect.withSpan('ProcessTree.openWrites'),
        );
    }

    cpu() {
        return Option.liftPredicate(
            this.processes.map(({ pid }) => `${pid}`),
            Array.isReadonlyArrayNonEmpty,
        ).pipe(
            Option.map((pids) =>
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
                        run(['ps', '-o', 'time=', '-p', pids.join(',')], { env: { LC_ALL: 'C' } }).pipe(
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
            ),
            Effect.transposeOption,
            Effect.map(Option.getOrElse(() => Duration.zero)),
            Effect.withSpan('ProcessTree.cpu'),
        );
    }

    get(pid: number) {
        return this.pipe(indexOf, Graph.getNode(pid));
    }

    subtree(pid: number) {
        return this.get(pid).pipe(Option.map(() => new ProcessTree({ processes: indexOf(this).pipe(Graph.dfs({ start: [pid] }), Graph.values, Array.fromIterable) })));
    }

    ancestor(pid: number, predicate: (process: ProcessTree['processes'][number]) => boolean) {
        return this.get(pid).pipe(Option.flatMap(() => indexOf(this).pipe(Graph.dfs({ start: [pid], direction: 'incoming' }), Graph.values, Iterable.drop(1), Iterable.findFirst(predicate))));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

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

const readOpenWrites = flow(
    Option.map(
        Effect.fnUntraced(function* (words: Array.NonEmptyReadonlyArray<string>) {
            const fs = yield* FileSystem.FileSystem;
            const { stdout } = yield* run(['lsof', '-w', '-n', '-P', '-F', 'pRftan0', ...words]).pipe(Effect.catchReason('ExitError', 'Exited', (reason, exited) => (reason.code === 1 && exited.stderr === '' ? Effect.succeed(exited) : exited)));
            const [, written] = Array.mapAccum(stdout.split('\n'), Record.empty<string, string>(), (owner, line) => {
                const fields = Record.fromIterableWith(line.split('\0').filter(String.isNonEmpty), (field) => [field.charAt(0), field.slice(1)]);
                const held = Record.has(fields, 'p') ? fields : owner;
                return [held, decodeLsof({ ...held, ...fields }).pipe(Option.map(Struct.omit(['a', 't'])))];
            });
            const entries = Array.dedupe(Array.getSomes(written));
            const skipped = Function.constant(Effect.succeed(Result.failVoid));
            const modified = Record.fromEntries(
                yield* Effect.filterMapEffect(
                    Array.dedupe(entries.map(Struct.get('path'))),
                    (path) =>
                        fs.stat(path).pipe(
                            Effect.map(({ mtime }) =>
                                mtime.pipe(
                                    Option.map((date) => [path, DateTime.fromDateUnsafe(date)] as const),
                                    Result.fromOption(Function.constVoid),
                                ),
                            ),
                            Effect.catchReasons('PlatformError', { NotFound: skipped, PermissionDenied: skipped }),
                        ),
                    { concurrency: 'unbounded' },
                ),
            );
            return pipe(entries, Array.filterMap(Filter.fromPredicateOption((entry) => Option.map(Record.get(modified, entry.path), (at) => ({ ...entry, modified: at })))), Array.sortWith(Struct.get('modified'), Order.flip(DateTime.Order)));
        }),
    ),
    Effect.transposeOption,
    Effect.map(Option.getOrElse(Array.empty)),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { ProcessTree };
