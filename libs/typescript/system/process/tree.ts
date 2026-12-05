import { Array, Data, DateTime, Duration, Effect, FileSystem, Function, Graph, Option, Order, Result, String, Struct } from 'effect';
import { run } from '#/run';

// --- [CONSTANTS] -----------------------------------------------------------------------

const PS_ROW = /^\s*(?<pid>\d+)\s+(?<parent>\d+)\s+(?:(?<days>\d+)-)?(?:(?<hours>\d+):)?(?<minutes>\d+):(?<seconds>\d+(?:\.\d+)?)\s(?<command>.*)$/u;

// --- [MODELS] --------------------------------------------------------------------------

class ProcessTree extends Data.Class<{
    readonly processes: readonly { readonly pid: number; readonly parent: number; readonly cpu: Duration.Duration; readonly command: string }[];
}> {
    static readonly read = run(['ps', '-Aww', '-o', 'pid=,ppid=,time=,args='], { env: { LC_ALL: 'C' } }).pipe(
        Effect.map(
            ({ stdout }) =>
                new ProcessTree({
                    processes: Array.filterMap(stdout.split('\n'), (line) => {
                        const groups = PS_ROW.exec(line)?.groups;
                        if (groups === undefined) {
                            return Result.failVoid;
                        }
                        const { pid = '', parent = '', days = '0', hours = '0', minutes = '', seconds = '', command = '' } = groups;
                        return Result.succeed({
                            pid: Number(pid),
                            parent: Number(parent),
                            cpu: Duration.fromInputUnsafe({ days: Number(days), hours: Number(hours), minutes: Number(minutes), seconds: Number(seconds) }),
                            command,
                        });
                    }),
                }),
        ),
        Effect.withSpan('ProcessTree.read'),
    );

    static readonly openWrites = Effect.fn('ProcessTree.openWrites')(function* (paths: readonly string[]) {
        const fs = yield* FileSystem.FileSystem;
        const existing = yield* Effect.filter(Array.dedupe(paths), fs.exists, { concurrency: 'unbounded' });
        return yield* readOpenWrites(Option.map(Option.liftPredicate(existing, Array.isReadonlyArrayNonEmpty), (files) => ['--', ...files]));
    });

    get cpu() {
        return Duration.ReducerSum.combineAll(this.processes.map(Struct.get('cpu')));
    }

    openWrites() {
        return readOpenWrites(Option.map(Option.liftPredicate(this.processes, Array.isReadonlyArrayNonEmpty), (processes) => ['-b', '-p', processes.map(Struct.get('pid')).join(',')])).pipe(Effect.withSpan('ProcessTree.openWrites'));
    }

    get(pid: number) {
        return Graph.getNode(indexOf(this), pid);
    }

    subtree(pid: number) {
        const graph = indexOf(this);
        return Option.map(Graph.getNode(graph, pid), () => new ProcessTree({ processes: graph.pipe(Graph.dfs({ start: [pid] }), Graph.values, Array.fromIterable) }));
    }

    ancestor(pid: number, predicate: (process: ProcessTree['processes'][number]) => boolean) {
        const graph = indexOf(this);
        return Option.flatMap(Graph.getNode(graph, pid), () =>
            graph.pipe(
                Graph.dfs({ start: [pid], direction: 'incoming' }),
                Graph.values,
                Array.findFirst((process) => process.pid !== pid && predicate(process)),
            ),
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

const readOpenWrites = Option.match({
    onNone: () => Effect.succeed(Array.empty<{ readonly pid: number; readonly parent: number; readonly path: string; readonly modified: DateTime.Utc }>()),
    onSome: Effect.fnUntraced(function* (words: Array.NonEmptyReadonlyArray<string>) {
        const fs = yield* FileSystem.FileSystem;
        const { stdout } = yield* run(['lsof', '-w', '-n', '-P', '-F', 'pRftan0', ...words]).pipe(Effect.catchReason('ExitError', 'Exited', (reason, exited) => (reason.code === 1 && exited.stderr === '' ? Effect.succeed(exited) : exited)));
        const [, listed] = Array.mapAccum(stdout.split('\n').filter(String.isNonEmpty), Option.none<{ readonly pid: number; readonly parent: number }>(), (owner, line) => {
            const fields = new Map(
                line
                    .split('\0')
                    .values()
                    .filter(String.isNonEmpty)
                    .map((token) => [token.charAt(0), token.slice(1)] as const),
            );
            if (line.startsWith('p')) {
                const pid = fields.get('p');
                const parent = fields.get('R');
                return [pid !== undefined && parent !== undefined ? Option.some({ pid: Number(pid), parent: Number(parent) }) : Option.none(), Option.none()];
            }
            const access = fields.get('a');
            const path = fields.get('n');
            const writable = (access === 'w' || access === 'u') && fields.get('t') === 'REG' && path !== undefined && String.isNonEmpty(path);
            return [owner, writable ? Option.map(owner, (held) => ({ ...held, path })) : Option.none()];
        });
        const entries = Array.dedupe(Array.getSomes(listed));
        const skipMissing = Function.constant(Effect.succeed(Result.failVoid));
        const stated = yield* Effect.filterMapEffect(
            Array.dedupe(entries.map(Struct.get('path'))),
            (path) =>
                fs.stat(path).pipe(Effect.map(Struct.get('mtime')), Effect.map(Option.match({ onNone: Function.constant(Result.failVoid), onSome: (date) => Result.succeed([path, DateTime.fromDateUnsafe(date)] as const) })), Effect.catchReasons('PlatformError', { NotFound: skipMissing, PermissionDenied: skipMissing })),
            { concurrency: 'unbounded' },
        );
        const modifiedByPath = new Map(stated);
        const open = Array.filterMap(entries, (entry) => {
            const modified = modifiedByPath.get(entry.path);
            return modified === undefined ? Result.failVoid : Result.succeed({ ...entry, modified });
        });
        return Array.sortWith(open, Struct.get('modified'), Order.flip(DateTime.Order));
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { ProcessTree };
