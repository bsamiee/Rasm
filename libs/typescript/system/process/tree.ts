import { Array, Data, DateTime, Duration, Effect, FileSystem, flow, Function, Graph, Iterable, Option, Order, pipe, Record, Result, Schema, String, Struct } from 'effect';
import { run } from '#/run';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PS_ROWS = /^[ \t]*(?<pid>\d+)[ \t]+(?<parent>\d+)[ \t]+(?:(?<days>\d+)-)?(?:(?<hours>\d+):)?(?<minutes>\d+):(?<seconds>\d+(?:\.\d+)?)[ \t](?<command>.*)$/gmu;

// --- [MODELS] --------------------------------------------------------------------------

const LsofProcess = Schema.Struct({ pid: Schema.FiniteFromString.check(Schema.isUint32()), parent: Schema.FiniteFromString.check(Schema.isUint32()) }).pipe(Schema.encodeKeys({ pid: 'p', parent: 'R' }));
const LsofFile = Schema.Struct({ a: Schema.Literals(['w', 'u']), t: Schema.Literal('REG'), path: Schema.NonEmptyString }).pipe(Schema.encodeKeys({ path: 'n' }));

class ProcessTree extends Data.Class<{
    readonly processes: readonly { readonly pid: number; readonly parent: number; readonly cpu: Duration.Duration; readonly command: string }[];
}> {
    // --- [CONSTRUCTION]

    static readonly read = run(['ps', '-Aww', '-o', 'pid=,ppid=,time=,args='], { env: { LC_ALL: 'C' } }).pipe(
        Effect.map(
            ({ stdout }) =>
                new ProcessTree({
                    processes: stdout
                        .matchAll(PS_ROWS)
                        .map(({ groups: { pid = '', parent = '', days = '0', hours = '0', minutes = '', seconds = '', command = '' } = {} }) => ({
                            pid: Number(pid),
                            parent: Number(parent),
                            cpu: Duration.fromInputUnsafe({ days: Number(days), hours: Number(hours), minutes: Number(minutes), seconds: Number(seconds) }),
                            command,
                        }))
                        .toArray(),
                }),
        ),
        Effect.withSpan('ProcessTree.read'),
    );

    static readonly openWrites = Effect.fn('ProcessTree.openWrites')(function* (paths: readonly string[]) {
        const fs = yield* FileSystem.FileSystem;
        const existing = yield* Effect.filter(Array.dedupe(paths), fs.exists, { concurrency: 'unbounded' });
        return yield* Option.liftPredicate(existing, Array.isReadonlyArrayNonEmpty).pipe(Option.map(Array.prepend('--')), readOpenWrites);
    });

    // --- [QUERIES]

    get cpu() {
        return Duration.ReducerSum.combineAll(this.processes.map(Struct.get('cpu')));
    }

    openWrites() {
        return Option.liftPredicate(this.processes, Array.isReadonlyArrayNonEmpty).pipe(
            Option.map((processes) => Array.make('-b', '-p', processes.map(Struct.get('pid')).join(','))),
            readOpenWrites,
            Effect.withSpan('ProcessTree.openWrites'),
        );
    }

    get(pid: number) {
        return this.pipe(indexOf, Graph.getNode(pid));
    }

    subtree(pid: number) {
        const graph = indexOf(this);
        return graph.pipe(
            Graph.getNode(pid),
            Option.map(() => new ProcessTree({ processes: graph.pipe(Graph.dfs({ start: [pid] }), Graph.values, Array.fromIterable) })),
        );
    }

    ancestor(pid: number, predicate: (process: ProcessTree['processes'][number]) => boolean) {
        const graph = indexOf(this);
        return graph.pipe(
            Graph.getNode(pid),
            Option.flatMap(() => graph.pipe(Graph.dfs({ start: [pid], direction: 'incoming' }), Graph.values, Iterable.drop(1), Iterable.findFirst(predicate))),
        );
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
                return [held, Option.zipWith(Schema.decodeUnknownOption(LsofProcess)(held), Schema.decodeUnknownOption(LsofFile)(fields), (process, { path }) => ({ ...process, path }))];
            });
            const entries = Array.dedupe(Array.getSomes(written));
            const skipped = Function.constant(Effect.succeed(Result.failVoid));
            const modified = Record.fromEntries(
                yield* Effect.filterMapEffect(
                    Array.dedupe(entries.map(Struct.get('path'))),
                    (path) =>
                        fs.stat(path).pipe(
                            Effect.map(({ mtime }) => Option.match(mtime, { onNone: () => Result.failVoid, onSome: (date) => Result.succeed([path, DateTime.fromDateUnsafe(date)] as const) })),
                            Effect.catchReasons('PlatformError', { NotFound: skipped, PermissionDenied: skipped }),
                        ),
                    { concurrency: 'unbounded' },
                ),
            );
            return pipe(
                entries,
                Array.filterMap((entry) => Option.match(Record.get(modified, entry.path), { onNone: () => Result.failVoid, onSome: (at) => Result.succeed({ ...entry, modified: at }) })),
                Array.sortWith(Struct.get('modified'), Order.flip(DateTime.Order)),
            );
        }),
    ),
    Effect.transposeOption,
    Effect.map(Option.getOrElse(Array.empty)),
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { ProcessTree };
