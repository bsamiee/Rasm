import { Array, Boolean, Data, DateTime, Duration, Effect, FileSystem, Filter, flow, Function, Graph, Number, Option, Order, pipe, Record, Result, String, Struct } from 'effect';
import { run } from '#/run';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PS_ROW = /^\s*(?<pid>\d+)\s+(?<parent>\d+)\s+(?:(?<days>\d+)-)?(?:(?<hours>\d+):)?(?<minutes>\d+):(?<seconds>\d+(?:\.\d+)?)\s(?<command>.*)$/u;

// --- [MODELS] --------------------------------------------------------------------------

class ProcessTree extends Data.Class<{
    readonly processes: readonly { readonly pid: number; readonly parent: number; readonly cpu: Duration.Duration; readonly command: string }[];
}> {
    // --- [CONSTRUCTION]

    static readonly read = run(['ps', '-Aww', '-o', 'pid=,ppid=,time=,args='], { env: { LC_ALL: 'C' } }).pipe(
        Effect.map(({ stdout }) => new ProcessTree({ processes: Array.filterMap(stdout.split('\n'), parseProcessRow) })),
        Effect.withSpan('ProcessTree.read'),
    );

    static readonly openWrites = Effect.fn('ProcessTree.openWrites')(function* (paths: readonly string[]) {
        const fs = yield* FileSystem.FileSystem;
        const existing = yield* Effect.filter(Array.dedupe(paths), fs.exists, { concurrency: 'unbounded' });
        return yield* pipe(existing, Option.liftPredicate(Array.isReadonlyArrayNonEmpty), Option.map(Array.prepend('--')), readOpenWrites);
    });

    // --- [QUERIES]

    get cpu() {
        return Duration.ReducerSum.combineAll(this.processes.map(Struct.get('cpu')));
    }

    openWrites() {
        return Option.map(Option.liftPredicate(this.processes, Array.isReadonlyArrayNonEmpty), (processes) => Array.make('-b', '-p', processes.map(Struct.get('pid')).join(','))).pipe(readOpenWrites, Effect.withSpan('ProcessTree.openWrites'));
    }

    get(pid: number) {
        return this.pipe(indexOf, Graph.getNode(pid));
    }

    subtree(pid: number) {
        const graph = indexOf(this);
        return Graph.getNode(graph, pid).pipe(Option.map(() => new ProcessTree({ processes: graph.pipe(Graph.dfs({ start: [pid] }), Graph.values, Array.fromIterable) })));
    }

    ancestor(pid: number, predicate: (process: ProcessTree['processes'][number]) => boolean) {
        const graph = indexOf(this);
        return Graph.getNode(graph, pid).pipe(Option.flatMap(() => Array.findFirst(graph.pipe(Graph.dfs({ start: [pid], direction: 'incoming' }), Graph.values), (process) => process.pid !== pid && predicate(process))));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

const parseNonNegativeInt = (raw: string): Option.Option<number> => Number.parse(raw).pipe(Option.filter((value) => Number.Number.isSafeInteger(value) && value >= 0));

const parseProcessRow = Filter.fromPredicateOption((line: string) =>
    Option.map(Option.fromUndefinedOr(PS_ROW.exec(line)?.groups), ({ pid = '', parent = '', days = '0', hours = '0', minutes = '', seconds = '', command = '' }) => ({
        pid: Number.Number(pid),
        parent: Number.Number(parent),
        cpu: Duration.fromInputUnsafe({ days: Number.Number(days), hours: Number.Number(hours), minutes: Number.Number(minutes), seconds: Number.Number(seconds) }),
        command,
    })),
);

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

const parseLsofFields = (line: string): Record.ReadonlyRecord<string, string> => Record.fromEntries(Array.filterMap(line.split('\0'), (token) => (String.isNonEmpty(token) ? Result.succeed([token.charAt(0), token.slice(1)] as const) : Result.failVoid)));

const readOpenWrites = Option.match({
    onNone: () => Effect.succeed(Array.empty<{ readonly pid: number; readonly parent: number; readonly path: string; readonly modified: DateTime.Utc }>()),
    onSome: Effect.fnUntraced(function* (words: Array.NonEmptyReadonlyArray<string>) {
        const fs = yield* FileSystem.FileSystem;
        const { stdout } = yield* run(['lsof', '-w', '-n', '-P', '-F', 'pRftan0', ...words]).pipe(Effect.catchReason('ExitError', 'Exited', (reason, exited) => (reason.code === 1 && exited.stderr === '' ? Effect.succeed(exited) : exited)));
        const [, listed] = Array.mapAccum(stdout.split('\n').filter(String.isNonEmpty), Option.none<{ readonly pid: number; readonly parent: number }>(), (owner, line) => {
            const fields = parseLsofFields(line);
            return Boolean.match(line.startsWith('p'), {
                onTrue: () =>
                    [
                        Option.all({
                            pid: Record.get(fields, 'p').pipe(Option.flatMap(parseNonNegativeInt)),
                            parent: Record.get(fields, 'R').pipe(Option.flatMap(parseNonNegativeInt)),
                        }),
                        Option.none<{ readonly pid: number; readonly parent: number; readonly path: string }>(),
                    ] as const,
                onFalse: () => {
                    const writable = Option.exists(Record.get(fields, 'a'), (mode) => mode === 'w' || mode === 'u') && Option.contains(Record.get(fields, 't'), 'REG');
                    const path = Option.filter(Record.get(fields, 'n'), String.isNonEmpty);
                    const entry = Option.filter(Option.all({ held: owner, path }), () => writable).pipe(Option.map(({ held, path: file }) => ({ ...held, path: file })));
                    return [owner, entry] as const;
                },
            });
        });
        const entries = Array.dedupe(Array.getSomes(listed));
        const skipMissing = Function.constant(Effect.succeed(Result.failVoid));
        const stated = yield* Effect.filterMapEffect(
            Array.dedupe(entries.map(Struct.get('path'))),
            (path) =>
                fs.stat(path).pipe(
                    Effect.map(
                        flow(
                            Struct.get('mtime'),
                            Option.map((date) => [path, DateTime.fromDateUnsafe(date)] as const),
                            Result.fromOption(Function.constVoid),
                        ),
                    ),
                    Effect.catchReasons('PlatformError', { NotFound: skipMissing, PermissionDenied: skipMissing }),
                ),
            { concurrency: 'unbounded' },
        );
        const modifiedByPath = Record.fromEntries(stated);
        const open = Array.filterMap(entries, (entry) =>
            Record.get(modifiedByPath, entry.path).pipe(
                Option.map((modified) => ({ ...entry, modified })),
                Result.fromOption(Function.constVoid),
            ),
        );
        return Array.sortWith(open, Struct.get('modified'), Order.flip(DateTime.Order));
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { ProcessTree };
