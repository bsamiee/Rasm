import { Array, Data, DateTime, Duration, Effect, FileSystem, Function, flow, Graph, Option, Order, Result, String, Struct } from 'effect';
import { run } from '#/run';

// --- [CONSTANTS] -----------------------------------------------------------------------

const psRow = /^\s*(?<pid>\d+)\s+(?<parent>\d+)\s+(?:(?<days>\d+)-)?(?:(?<hours>\d+):)?(?<minutes>\d+):(?<seconds>\d+(?:\.\d+)?)\s(?<command>.*)$/u;

// --- [MODELS] --------------------------------------------------------------------------

class ProcessTree extends Data.Class<{
    readonly processes: readonly { readonly pid: number; readonly parent: number; readonly cpu: Duration.Duration; readonly command: string }[];
}> {
    static readonly read = Effect.map(
        run(['ps', '-A', '-o', 'pid=,ppid=,time=,command=']),
        ({ stdout }) =>
            new ProcessTree({
                processes: Array.filterMap(stdout.split('\n'), (line) =>
                    Result.map(Result.fromNullishOr(psRow.exec(line)?.groups, Function.constVoid), ({ pid = '', parent = '', days = '0', hours = '0', minutes = '', seconds = '', command = '' }) => ({
                        pid: Number(pid),
                        parent: Number(parent),
                        cpu: Duration.fromInputUnsafe({ days: Number(days), hours: Number(hours), minutes: Number(minutes), seconds: Number(seconds) }),
                        command,
                    })),
                ),
            }),
    );
    static readonly openWrites = Effect.fn('ProcessTree.openWrites')(function* (paths: readonly string[]) {
        const fs = yield* FileSystem.FileSystem;
        const existing = yield* Effect.filter(Array.dedupe(paths), (file) => fs.exists(file), { concurrency: 'unbounded' });
        return yield* readOpenWrites(Option.map(Option.liftPredicate(existing, Array.isReadonlyArrayNonEmpty), (files) => ['--', ...files]));
    });

    get cpu() {
        return Duration.ReducerSum.combineAll(this.processes.map(Struct.get('cpu')));
    }

    openWrites() {
        return readOpenWrites(Option.map(Option.liftPredicate(this.processes, Array.isReadonlyArrayNonEmpty), (processes) => ['-b', '-p', processes.map(({ pid }) => pid).join(',')])).pipe(Effect.withSpan('ProcessTree.openWrites'));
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
        edges: Array.filterMap(byPid.values(), ({ pid, parent }) => (parent !== pid && byPid.has(parent) ? Result.succeed({ source: parent, target: pid, data: undefined }) : Result.failVoid)).map((edge, index) => ({ index, ...edge })),
    });
});

const readOpenWrites = Option.match({
    onNone: () => Effect.succeed(Array.empty<{ readonly pid: number; readonly parent: number; readonly path: string; readonly modified: DateTime.Utc }>()),
    onSome: Effect.fnUntraced(function* (words: Array.NonEmptyReadonlyArray<string>) {
        const fs = yield* FileSystem.FileSystem;
        const { stdout } = yield* run(['lsof', '-w', '-n', '-P', '-F', 'pRftan0', ...words]).pipe(Effect.catchTag('ExitError', (exited) => (exited.code === 1 && exited.stderr === '' ? Effect.succeed(exited) : exited)));
        const [, listed] = Array.mapAccum(stdout.split('\n'), Option.none<{ readonly pid: number; readonly parent: number }>(), (owner, line) => {
            const tokens = line.split('\0');
            if (line.startsWith('p')) {
                const pid = Option.map(Array.findFirst(tokens, String.startsWith('p')), flow(String.slice(1), Number));
                const parent = Option.map(Array.findFirst(tokens, String.startsWith('R')), flow(String.slice(1), Number));
                return [Option.all({ pid, parent }), Option.none()];
            }
            const writable = tokens.includes('aw') || tokens.includes('au');
            const path = Option.filter(Option.map(Array.findFirst(tokens, String.startsWith('n')), String.slice(1)), String.isNonEmpty);
            return [owner, writable && tokens.includes('tREG') ? Option.map(Option.all([owner, path]), ([held, file]) => ({ ...held, path: file })) : Option.none()];
        });
        const open = yield* Effect.filterMapEffect(
            Array.dedupe(Array.getSomes(listed)),
            (file) =>
                fs.stat(file.path).pipe(
                    Effect.map(({ mtime }) => Option.map(mtime, DateTime.fromDateUnsafe)),
                    Effect.map(Result.fromOption(Function.constVoid)),
                    Effect.map(Result.map((modified) => ({ ...file, modified }))),
                    Effect.catchReasons('PlatformError', { NotFound: () => Effect.succeed(Result.failVoid), PermissionDenied: () => Effect.succeed(Result.failVoid) }),
                ),
            { concurrency: 'unbounded' },
        );
        return Array.sortWith(open, Struct.get('modified'), Order.flip(DateTime.Order));
    }),
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { ProcessTree };
