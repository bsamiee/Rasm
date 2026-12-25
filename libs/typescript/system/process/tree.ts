import { Array, Data, Effect, Function, Graph, Iterable, Option, Order, type Predicate, Struct } from 'effect';
import type { ChildProcess } from 'effect/process';
import { ProcessTable } from '#/table';

// --- [TYPES] ---------------------------------------------------------------------------

class ProcessTree extends Data.Class<{ readonly processes: Effect.Success<ProcessTable['Service']['processes']> }> {
    static readonly read = ProcessTable.use(({ processes }) => processes).pipe(
        Effect.map((processes) => new ProcessTree({ processes })),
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

    cpuTime() {
        return ProcessTable.use((table) => table.cpuTime(this.#members)).pipe(Effect.withSpan('ProcessTree.cpuTime'));
    }

    filesOpenForWrite(paths?: readonly string[]) {
        return ProcessTable.use((table) => table.filesOpenForWrite(this.#members, paths)).pipe(Effect.withSpan('ProcessTree.filesOpenForWrite'));
    }

    signal(signal: ChildProcess.Signal) {
        return ProcessTable.use((table) => table.signal(this.#members, signal)).pipe(Effect.withSpan('ProcessTree.signal'));
    }

    get #members() {
        return Array.fromIterable(this.pipe(indexOf, Graph.nodes, Graph.values));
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

const indexOf = Function.memoize((tree: ProcessTree) => {
    const byPid = new Map(tree.processes.map((entry) => [entry.pid, entry] as const));
    return Graph.fromSnapshot({
        type: 'directed',
        nodes: Array.sortWith(byPid.values(), Struct.get('pid'), Order.Number).map((entry) => ({ index: entry.pid, data: entry })),
        edges: byPid
            .values()
            .filter(({ pid, parentPid }) => parentPid !== pid && byPid.has(parentPid))
            .map(({ pid, parentPid }, index) => ({ index, source: parentPid, target: pid, data: undefined }))
            .toArray(),
    });
});

// --- [EXPORTS] -------------------------------------------------------------------------

export { ProcessTree };
