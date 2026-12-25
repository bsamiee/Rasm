import { Array, Filter, Graph, Iterable, Option } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const Traversal = Object.assign(
    <N>(nodes: readonly N[], edges: Iterable<readonly [source: N, target: N]>) => {
        const indices = new Map(nodes.map((node, index) => [node, index] as const));
        const indexOf = (node: N) => Option.fromUndefinedOr(indices.get(node));
        const graph = Graph.fromSnapshot({
            type: 'directed',
            nodes: nodes.map((data, index) => ({ index, data })),
            edges: Array.fromIterable(edges)
                .flatMap(([source, target]) => Option.toArray(Option.all({ source: indexOf(source), target: indexOf(target) })))
                .map((ends, index) => ({ ...ends, index, data: undefined })),
        });
        return {
            reachable: (start: Iterable<N>, direction: 'outgoing' | 'incoming' = 'outgoing', excludeStart = false): readonly N[] => {
                const seeds = Array.fromIterable(start);
                const visited = Array.fromIterable(graph.pipe(Graph.dfs({ start: Array.filterMap(seeds, Filter.fromPredicateOption(indexOf)), direction }), Graph.values));
                return excludeStart ? Array.difference(visited, seeds) : visited;
            },
            topo: (): readonly N[] => Array.fromIterable(graph.pipe(Graph.topo(), Graph.values)),
        };
    },
    {
        from: <N>(start: Iterable<N>, neighbors: (node: N) => Iterable<N>, excludeStart = false): readonly N[] => {
            const seeds = new Set(start);
            const visited = new Set(seeds);
            visited.forEach((node) => {
                Iterable.forEach(neighbors(node), (next) => {
                    visited.add(next);
                });
            });
            return [...(excludeStart ? visited.difference(seeds) : visited)];
        },
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Traversal };
