using QuikGraph;
using QuikGraph.Algorithms;
using QuikGraph.Algorithms.Condensation;

namespace Rasm.Traversals;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class GraphTraversals {

    // --- [COMPONENTS]

    extension<TVertex, TEdge>(IVertexAndEdgeListGraph<TVertex, TEdge> graph) where TVertex : notnull where TEdge : IEdge<TVertex> {
        public IMutableBidirectionalGraph<AdjacencyGraph<TVertex, TEdge>, CondensedEdge<TVertex, TEdge, AdjacencyGraph<TVertex, TEdge>>> Condensed
            => graph.CondensateStronglyConnected<TVertex, TEdge, AdjacencyGraph<TVertex, TEdge>>();

        public Seq<Seq<TVertex>> Components {
            get {
                System.Collections.Generic.Dictionary<TVertex, int> found = [with(graph.VertexCount)];
                _ = graph.StronglyConnectedComponents(found);
                return toSeq(found.GroupBy(static row => row.Value, static row => row.Key).OrderByDescending(static component => component.Key)).Map(static component => toSeq(component).Strict()).Strict();
            }
        }

        public Seq<Seq<TVertex>> Cycles => graph.Components.Filter(component => component.Count > 1 || graph.ContainsEdge(component[0], component[0])).Strict();

        public Fin<Seq<TVertex>> SourceFirst(Func<Seq<TVertex>, Error> cyclic)
            => graph.Cycles switch {
                { IsEmpty: true } => toSeq(graph.TopologicalSort()).Strict(),
                var cycles => Error.Many(cycles.Map(cyclic)),
            };
    }

    // --- [REACH]

    public static IO<(ArrayBidirectionalGraph<TVertex, TEdge> Graph, HashMap<TVertex, Fin<TRead>> Readings)> Reached<TVertex, TRead, TEdge>(
        TVertex root, Func<TVertex, IO<TRead>> read, Func<TRead, Seq<TEdge>> edges) where TVertex : notnull where TEdge : IEdge<TVertex>
        => from first in read(root)
           from walked in Monad.recur(
               new Reach<TVertex, TRead, TEdge>([], [], []).Joined([(root, first)], edges),
               state => state.Frontier.IsEmpty
                   ? IO.pure(Next.Done<Reach<TVertex, TRead, TEdge>, Reach<TVertex, TRead, TEdge>>(state))
                   : state.Frontier.MapM(vertex => (read(vertex).Map(Fin.Succ) | @catch(static error => error.IsExpected && !error.Is(Errors.Cancelled), static error => IO.pure(Fin.Fail<TRead>(error))))
                       .Map(reading => (vertex, reading))).Map(layer => Next.Loop<Reach<TVertex, TRead, TEdge>, Reach<TVertex, TRead, TEdge>>(state.Joined(layer, edges)))).As()
           select (walked.Order.ToBidirectionalGraph(
                   vertex => walked.Visits[vertex].Edges.Filter(edge => walked.Visits[edge.Source].Reading.IsFail || edge.Source.Equals(vertex)),
                   allowParallelEdges: true).ToArrayBidirectionalGraph(),
               walked.Visits.Map(static visit => visit.Reading));

    private sealed record Reach<TVertex, TRead, TEdge>(Seq<TVertex> Order, HashMap<TVertex, (Fin<TRead> Reading, Seq<TEdge> Edges)> Visits, Seq<TVertex> Frontier)
        where TVertex : notnull where TEdge : IEdge<TVertex> {
        public Reach<TVertex, TRead, TEdge> Joined(Seq<(TVertex Vertex, Fin<TRead> Reading)> layer, Func<TRead, Seq<TEdge>> edges) {
            Seq<(TVertex Vertex, (Fin<TRead> Reading, Seq<TEdge> Edges) Visit)> visited = layer.Map(row => (row.Vertex, Visit: (row.Reading, Edges: row.Reading.ToSeq().Bind(edges).Strict()))).Strict();
            HashMap<TVertex, (Fin<TRead> Reading, Seq<TEdge> Edges)> visits = Visits.AddRange(visited);
            return new(
                Order + visited.Map(static row => row.Vertex),
                visits,
                visited.Bind(static row => row.Visit.Edges.Map(edge => edge.GetOtherVertex(row.Vertex))).Filter(vertex => !visits.ContainsKey(vertex)).Distinct().Strict());
        }
    }
}
