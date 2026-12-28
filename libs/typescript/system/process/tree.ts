import { Array, Data, Effect, Function, Graph, Iterable, Option, Order, type Predicate, Struct } from 'effect';
import type { ChildProcess } from 'effect/process';
import { ProcessTable } from '#/table';

// --- [TYPES] ---------------------------------------------------------------------------

class ProcessTree extends Data.Class<{ readonly processes: Effect.Success<ProcessTable['Service']['processes']> }> {
    readonly #byPid: ReadonlyMap<number, ProcessTree['processes'][number]>;

    static readonly read = ProcessTable.use(Struct.get('processes')).pipe(
        Effect.map((processes) => new ProcessTree({ processes })),
        Effect.withSpan('ProcessTree.read'),
    );

    constructor({ processes }: Pick<ProcessTree, 'processes'>) {
        const byPid = new Map(processes.values().map((entry) => [entry.pid, entry] as const));
        super({ processes: Array.sortWith(byPid.values(), Struct.get('pid'), Order.Number) });
        this.#byPid = byPid;
    }

    // --- [TRAVERSAL]

    get(pid: number) {
        return Option.fromUndefinedOr(this.#byPid.get(pid));
    }

    subtree(pid: number, options?: Pick<Graph.SearchConfig, 'radius'>) {
        return this.#walk(pid, 'outgoing', options).pipe(Option.map((nodes) => new ProcessTree({ processes: [...nodes] })));
    }

    ancestor(pid: number, predicate: Predicate.Predicate<ProcessTree['processes'][number]> = Function.constTrue, options?: Pick<Graph.SearchConfig, 'radius'>) {
        return this.#walk(pid, 'incoming', options).pipe(Option.flatMap((nodes) => Iterable.findFirst(Iterable.drop(nodes, 1), predicate)));
    }

    static readonly #index = Function.memoize((tree: ProcessTree) =>
        Graph.fromSnapshot({
            type: 'directed',
            nodes: tree.processes.map((entry) => ({ index: entry.pid, data: entry })),
            edges: tree.processes
                .values()
                .filter(({ pid, parentPid }) => parentPid !== pid && tree.#byPid.has(parentPid))
                .map(({ pid, parentPid }, index) => ({ index, source: parentPid, target: pid, data: undefined }))
                .toArray(),
        }),
    );

    #walk(pid: number, direction: Graph.Direction, options?: Pick<Graph.SearchConfig, 'radius'>) {
        return Option.map(this.get(pid), () => Graph.values(Graph.dfs(ProcessTree.#index(this), { ...options, start: [pid], direction })));
    }

    // --- [LIVE_PROCESSES]

    cpuTime() {
        return ProcessTable.use((table) => table.cpuTime(this.processes)).pipe(Effect.withSpan('ProcessTree.cpuTime'));
    }

    filesOpenForWrite(paths?: readonly string[]) {
        return ProcessTable.use((table) => table.filesOpenForWrite(this.processes, paths)).pipe(Effect.withSpan('ProcessTree.filesOpenForWrite'));
    }

    signal(signal: ChildProcess.Signal) {
        return ProcessTable.use((table) => table.signal(this.processes, signal)).pipe(Effect.withSpan('ProcessTree.signal'));
    }
}

// --- [EXPORTS] -------------------------------------------------------------------------

export { ProcessTree };
