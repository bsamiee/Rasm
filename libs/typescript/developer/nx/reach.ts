import { Array, Filter, Graph, Option } from 'effect';

// --- [OPERATIONS] ----------------------------------------------------------------------

const Reach = <N>(nodes: readonly N[], edges: Iterable<readonly [source: N, target: N]>) => {
    const indices = new Map(nodes.map((node, index) => [node, index] as const));
    const indexOf = (node: N) => Option.fromUndefinedOr(indices.get(node));
    const graph = Graph.fromSnapshot({
        type: 'directed',
        nodes: nodes.map((data, index) => ({ index, data })),
        edges: Iterator.from(edges)
            .flatMap(([source, target]) => Option.toArray(Option.all({ source: indexOf(source), target: indexOf(target) })))
            .map((ends, index) => ({ ...ends, index, data: undefined }))
            .toArray(),
    });
    return {
        reach: (start: Iterable<N>, direction: 'outgoing' | 'incoming' = 'outgoing'): readonly N[] => Array.fromIterable(graph.pipe(Graph.dfs({ start: Array.filterMap(start, Filter.fromPredicateOption(indexOf)), direction }), Graph.values)),
        topo: (): readonly N[] => Array.fromIterable(graph.pipe(Graph.topo(), Graph.values)),
    };
};

// --- [EXPORTS] -------------------------------------------------------------------------

export { Reach };
