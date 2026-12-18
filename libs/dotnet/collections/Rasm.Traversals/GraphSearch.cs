using System.Collections.Generic;
using QuikGraph;
using QuikGraph.Algorithms.ConnectedComponents;
using QuikGraph.Algorithms.Observers;
using QuikGraph.Algorithms.Search;
using QuikGraph.Algorithms.TopologicalSort;

namespace Rasm.Traversals;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class GraphSearch {

    // --- [STRONG_CONNECTIVITY]

    extension<TVertex, TEdge>(IVertexListGraph<TVertex, TEdge> graph) where TVertex : notnull where TEdge : IEdge<TVertex> {
        public (Seq<Seq<TVertex>> All, Seq<Seq<TVertex>> Cyclic) Components {
            get {
                StronglyConnectedComponentsAlgorithm<TVertex, TEdge> search = new(graph, new Dictionary<TVertex, int>(graph.VertexCount));
                search.Compute();
                ILookup<int, TVertex> vertices = graph.Vertices.ToLookup(vertex => search.Components[vertex]);
                Seq<Seq<TVertex>> all = toSeq(Enumerable.Range(0, search.ComponentCount).Reverse().Select(index => toSeq(vertices[index]).Strict())).Strict();
                return (all, all.Filter(component => component.Count > 1 || graph.ContainsEdge(component[0], component[0])).Strict());
            }
        }

        public Fin<Seq<TVertex>> SourceFirst(Func<Seq<TVertex>, Error> cyclic) {
            TopologicalSortAlgorithm<TVertex, TEdge> search = new(graph, graph.VertexCount);
            try {
                search.Compute();
                return new Seq<TVertex>(search.SortedVertices.AsSpan());
            } catch (NonAcyclicGraphException) {
                return Error.Many(graph.Components.Cyclic.Map(cyclic));
            }
        }

        public Option<Seq<TEdge>> ShortestPath(TVertex source, TVertex target) {
            if (!graph.ContainsVertex(source) || !graph.ContainsVertex(target))
                return None;

            EqualityComparer<TVertex> comparer = EqualityComparer<TVertex>.Default;
            if (comparer.Equals(source, target))
                return Some(Seq<TEdge>());

            BreadthFirstSearchAlgorithm<TVertex, TEdge> search = new(graph);
            VertexPredecessorRecorderObserver<TVertex, TEdge> predecessors = new();
            using IDisposable observation = predecessors.Attach(search);
            search.DiscoverVertex += vertex => {
                if (comparer.Equals(vertex, target))
                    search.Abort();
            };
            search.Compute(source);
            return predecessors.TryGetPath(target, out IEnumerable<TEdge> path) ? Some(toSeq(path).Strict()) : None;
        }
    }

    // --- [REACHABILITY]

    public static IO<(Seq<TVertex> Vertices, HashMap<TVertex, Fin<TRead>> Readings)> Reach<TVertex, TRead>(
        Seq<TVertex> roots, Func<TVertex, IO<TRead>> read, Func<TVertex, TRead, Seq<TVertex>> neighbors) where TVertex : notnull
        => IO.lift(() => roots.Distinct().Strict()).Bind(first => Monad.recur<IO, Search<TVertex, TRead>, Search<TVertex, TRead>>(
                new(first, [], HashMap<TVertex, Fin<TRead>>()),
                state => state.Frontier.IsEmpty
                    ? IO.pure(Next.Done<Search<TVertex, TRead>, Search<TVertex, TRead>>(state))
                    : state.Frontier.MapM(vertex =>
                        (IO.lift(() => read(vertex)).Flatten().Map(Fin.Succ)
                         | @catch(error => !state.Readings.IsEmpty && error.IsExpected && !error.Is(Errors.Cancelled), static error => IO.pure(Fin.Fail<TRead>(error))))
                        .Map(reading => (Vertex: vertex, Reading: reading)))
                        .Map(layer => {
                            HashMap<TVertex, Fin<TRead>> readings = state.Readings.AddRange(layer);
                            Seq<TVertex> frontier = layer.Bind(row => row.Reading.ToSeq().Bind(value => neighbors(row.Vertex, value)))
                                .Filter(vertex => !readings.ContainsKey(vertex)).Distinct().Strict();
                            return Next.Loop<Search<TVertex, TRead>, Search<TVertex, TRead>>(new(frontier, state.Layers.Add(state.Frontier), readings));
                        })).As().Map(static state => (Vertices: state.Layers.Bind(static layer => layer).Strict(), state.Readings)));

    private sealed record Search<TVertex, TRead>(Seq<TVertex> Frontier, Seq<Seq<TVertex>> Layers, HashMap<TVertex, Fin<TRead>> Readings) where TVertex : notnull;
}
