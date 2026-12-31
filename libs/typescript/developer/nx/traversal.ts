import { Array, Graph, Iterable } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const Traversal = Object.assign(
    <N>(nodes: readonly N[], edges: Iterable<readonly [source: N, target: N]>) => {
        const indices = new Map(nodes.map((node, index) => [node, index] as const));
        const graph = Graph.fromSnapshot({
            type: 'directed',
            nodes: nodes.map((data, index) => ({ index, data })),
            edges: Iterator.from(edges)
                .flatMap(([from, to]) => {
                    const source = indices.get(from);
                    const target = indices.get(to);
                    return source === undefined || target === undefined ? [] : [{ source, target }];
                })
                .map(({ source, target }, index) => ({ source, target, index, data: undefined }))
                .toArray(),
        });
        const walk =
            (order: typeof Graph.dfs) =>
            (start: Iterable<N>, direction: 'outgoing' | 'incoming' = 'outgoing', excludeStart = false): readonly N[] => {
                const seeds = new Set(start);
                const roots = seeds
                    .values()
                    .flatMap((node) => Array.fromNullishOr(indices.get(node)))
                    .toArray();
                const visited = graph.pipe(order({ start: roots, direction }), Graph.values);
                return Array.fromIterable(excludeStart ? Iterable.filter(visited, (node) => !seeds.has(node)) : visited);
            };
        return { reachable: walk(Graph.dfs), postOrder: walk(Graph.dfsPostOrder), topo: (): readonly N[] => Array.fromIterable(graph.pipe(Graph.topo(), Graph.values)) };
    },
    {
        from: <N>(start: Iterable<N>, neighbors: (node: N) => Iterable<N>, excludeStart = false): readonly N[] => {
            const visited = new Set(start);
            const offset = excludeStart ? visited.size : 0;
            visited.forEach((node) => {
                Iterable.forEach(neighbors(node), (next) => {
                    visited.add(next);
                });
            });
            return visited.values().drop(offset).toArray();
        },
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Traversal };
