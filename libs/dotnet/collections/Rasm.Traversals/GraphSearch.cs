using System.Collections.Generic;
using QuikGraph;
using QuikGraph.Algorithms.ConnectedComponents;

namespace Rasm.Traversals;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class GraphSearch {

    // --- [STRONG_CONNECTIVITY]

    extension<TVertex, TEdge>(IVertexListGraph<TVertex, TEdge> graph) where TVertex : notnull where TEdge : IEdge<TVertex> {
        public (Seq<Seq<TVertex>> All, Seq<Seq<TVertex>> Cyclic) Components {
            get {
                StronglyConnectedComponentsAlgorithm<TVertex, TEdge> search = new(graph);
                search.Compute();
                ILookup<int, TVertex> vertices = search.Components.ToLookup(static row => row.Value, static row => row.Key);
                Seq<Seq<TVertex>> all = toSeq(Enumerable.Range(0, search.ComponentCount).Reverse().Select(index => toSeq(vertices[index]).Strict())).Strict();
                return (all, all.Filter(component => component.Count > 1 || graph.ContainsEdge(component[0], component[0])).Strict());
            }
        }

        public Fin<Seq<TVertex>> SourceFirst(Func<Seq<TVertex>, Error> cyclic)
            => graph.Components switch {
                { Cyclic.IsEmpty: true, All: var components } => components.Map(static component => component[0]).Strict(),
                var found => Error.Many(found.Cyclic.Map(cyclic)),
            };
    }

    // --- [REACHABILITY]

    public static IO<(ArrayBidirectionalGraph<TVertex, TEdge> Graph, HashMap<TVertex, Fin<TRead>> Readings)> Reach<TVertex, TRead, TEdge>(
        TVertex root, Func<TVertex, IO<TRead>> read, Func<TRead, Seq<TEdge>> edges) where TVertex : notnull where TEdge : IEdge<TVertex>
        => Monad.recur(
            (Order: Seq(root), Visits: HashMap<TVertex, (Fin<TRead> Reading, Seq<TEdge> Edges)>()),
            state => state.Order.Skip(state.Visits.Count).MapM(vertex =>
                (read(vertex).Map(Fin.Succ) | @catch(error => !state.Visits.IsEmpty && error.IsExpected && !error.Is(Errors.Cancelled),
                    static error => IO.pure(Fin.Fail<TRead>(error))))
                .Map(reading => (Vertex: vertex, Visit: (Reading: reading, Edges: reading.ToSeq().Bind(edges).Strict()))))
            .Map<Next<(Seq<TVertex> Order, HashMap<TVertex, (Fin<TRead> Reading, Seq<TEdge> Edges)> Visits),
                (Seq<TVertex> Order, HashMap<TVertex, (Fin<TRead> Reading, Seq<TEdge> Edges)> Visits)>>(layer => {
                    HashMap<TVertex, (Fin<TRead> Reading, Seq<TEdge> Edges)> visits = state.Visits.AddRange(layer);
                    Seq<TVertex> frontier = layer.Bind(static row => row.Visit.Edges.Map(edge => edge.GetOtherVertex(row.Vertex)))
                        .Filter(vertex => !visits.ContainsKey(vertex)).Distinct().Strict();
                    return frontier.IsEmpty
                        ? Pure((state.Order, visits))
                        : new Loop<(Seq<TVertex>, HashMap<TVertex, (Fin<TRead> Reading, Seq<TEdge> Edges)>)>((state.Order + frontier, visits));
                })).As().Map(walk => {
                    (Seq<(TVertex Vertex, TEdge Edge)> sent, Seq<(TVertex Vertex, TEdge Edge)> received) = walk.Order
                        .Bind(vertex => walk.Visits[vertex].Edges.Map(edge => (Vertex: vertex, Edge: edge)))
                        .Partition(static row => EqualityComparer<TVertex>.Default.Equals(row.Vertex, row.Edge.Source));
                    FrozenDictionary<(TVertex Source, TVertex Target), int> reported = sent.CountBy(static row => (row.Edge.Source, row.Edge.Target)).ToFrozenDictionary();
                    ILookup<TVertex, TEdge> outgoing = sent.AsEnumerable().Concat(received.GroupBy(static row => (row.Edge.Source, row.Edge.Target))
                        .SelectMany(pair => pair.Skip(reported.GetValueOrDefault(pair.Key)))).ToLookup(static row => row.Edge.Source, static row => row.Edge);
                    return (walk.Order.ToBidirectionalGraph(vertex => outgoing[vertex]).ToArrayBidirectionalGraph(), walk.Visits.Map(static visit => visit.Reading));
                });
}
