import { Array, Filter, Graph, Option } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const traverse = <N>(frontier: readonly N[], seen: ReadonlySet<N>, neighbors: (node: N) => Iterable<N>): readonly N[] => {
    const next = Array.dedupe(frontier.flatMap((node) => Array.fromIterable(neighbors(node)))).filter((node) => !seen.has(node));
    return Array.isReadonlyArrayNonEmpty(next) ? [...next, ...traverse(next, seen.union(new Set(next)), neighbors)] : [];
};

// --- [COMPOSITION] ---------------------------------------------------------------------

const Reach = Object.assign(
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
            reach: (start: Iterable<N>, direction: 'outgoing' | 'incoming' = 'outgoing', excludeStart = false): readonly N[] => {
                const seeds = Array.fromIterable(start);
                const found = Array.fromIterable(graph.pipe(Graph.dfs({ start: Array.filterMap(seeds, Filter.fromPredicateOption(indexOf)), direction }), Graph.values));
                return excludeStart ? Array.difference(found, seeds) : found;
            },
            topo: (): readonly N[] => Array.fromIterable(graph.pipe(Graph.topo(), Graph.values)),
        };
    },
    {
        from: <N>(start: Iterable<N>, neighbors: (node: N) => Iterable<N>, excludeStart = false): readonly N[] => {
            const seeds = Array.dedupe(Array.fromIterable(start));
            const rest = traverse(seeds, new Set(seeds), neighbors);
            return excludeStart ? rest : [...seeds, ...rest];
        },
    },
);

// --- [EXPORTS] -------------------------------------------------------------------------

export { Reach };
