using System.Collections.Generic;
using GraphShape.Algorithms.Layout;
using Grasshopper2.Doc;
using QuikGraph;
using QuikGraph.Algorithms;
using QuikGraph.Algorithms.Condensation;
using QuikGraph.Graphviz;
using QuikGraph.Graphviz.Dot;
using Rasm.Traversals;

namespace Rasm.Grasshopper.Documents;

// --- [MODELS] --------------------------------------------------------------------------

public sealed class WireGraph {

    // --- [CONSTRUCTION]

    private readonly Connectivity _connectivity;
    private readonly FrozenDictionary<Guid, int> _component;

    private WireGraph(Connectivity connectivity, ArrayBidirectionalGraph<Guid, SEquatableEdge<Guid>> graph) {
        (_connectivity, Graph) = (connectivity, graph);
        Seq<Seq<Guid>> members = graph.Components;
        _component = members.Index().SelectMany(static component => component.Item.Map(vertex => KeyValuePair.Create(vertex, component.Index))).ToFrozenDictionary();
        HashMap<int, int> ranks = members.Index().Aggregate(HashMap<int, int>(), (held, component) => held.Add(
            component.Index,
            component.Item
                .Bind(vertex => toSeq(graph.InEdges(vertex)))
                .Map(wire => _component[wire.Source])
                .Filter(upstream => upstream != component.Index)
                .Fold(0, (rank, upstream) => int.Max(rank, held[upstream] + 1))));
        Ranks = _component.ToFrozenDictionary(static held => held.Key, held => ranks[held.Value]);
    }

    public ArrayBidirectionalGraph<Guid, SEquatableEdge<Guid>> Graph { get; }

    public IMutableBidirectionalGraph<AdjacencyGraph<Guid, SEquatableEdge<Guid>>, CondensedEdge<Guid, SEquatableEdge<Guid>, AdjacencyGraph<Guid, SEquatableEdge<Guid>>>> Components
        => field ??= Graph.Condensed;

    public Seq<Seq<Guid>> Cycles => Graph.Cycles;

    public IReadOnlyDictionary<Guid, int> Ranks { get; }

    public static WireGraph Of(Connectivity connectivity)
        => new(connectivity, connectivity.AllNodes.Select(static node => node.Id)
            .ToBidirectionalGraph(id => connectivity.FindImmediateOutputs(id).Select(target => new SEquatableEdge<Guid>(id, target.Id)), allowParallelEdges: false)
            .ToArrayBidirectionalGraph());

    public static Seq<WireEnds> WiresOf(Document document, SEquatableEdge<Guid> pair)
        => toSeq(document.Objects.AllWires)
            .Filter(wire => Connectivity.GetConnectiveId(document, wire.Source) == pair.Source && Connectivity.GetConnectiveId(document, wire.Target) == pair.Target)
            .Strict();

    // --- [QUERIES]

    public Seq<SEquatableEdge<Guid>> Redundant() {
        Seq<(SEquatableEdge<Guid> Wire, SEquatableEdge<int> Between)> crossing = toSeq(Graph.Edges)
            .Map(wire => (Wire: wire, Between: new SEquatableEdge<int>(_component[wire.Source], _component[wire.Target])))
            .Filter(static edge => edge.Between.Source != edge.Between.Target)
            .Strict();
        BidirectionalGraph<int, SEquatableEdge<int>> reduced = crossing.Map(static edge => edge.Between)
            .ToAdjacencyGraph<int, SEquatableEdge<int>>(allowParallelEdges: false)
            .ComputeTransitiveReduction();
        return crossing.Filter(edge => !reduced.ContainsEdge(edge.Between)).Map(static edge => edge.Wire).Strict();
    }

    public Option<Seq<SEquatableEdge<Guid>>> Path(Guid upstream, Guid downstream)
        => Graph.ContainsVertex(upstream) && Graph.TreeBreadthFirstSearch(upstream)(downstream, out IEnumerable<SEquatableEdge<Guid>> path) ? Some(toSeq(path).Strict()) : None;

    public string Dot()
        => Graph.ToGraphviz(algorithm => {
            algorithm.GraphFormat.RankDirection = GraphvizRankDirection.LR;
            algorithm.FormatVertex += (_, args) => args.VertexFormat.Label = _connectivity.Find(args.Vertex, out ConnectiveObject node) ? node.Description : null;
        });

    // --- [LAYERS]

    public Seq<Seq<Guid>> Layers()
        => (Ranks.Values.Any(static rank => rank > 0), Graph.IsVerticesEmpty) switch {
            (true, _) => Ordered(Components),
            (false, true) => [],
            (false, false) => Seq(toSeq(Graph.Vertices)),
        };

    private Seq<Seq<Guid>> Ordered<TVertex, TEdge>(IVertexAndEdgeListGraph<TVertex, TEdge> graph)
        where TVertex : class, IVertexSet<Guid> where TEdge : IEdge<TVertex> {
        FrozenDictionary<Guid, int> order = Graph.Vertices.Index().ToFrozenDictionary(static row => row.Item, static row => row.Index);
        SugiyamaLayoutAlgorithm<TVertex, TEdge, IVertexAndEdgeListGraph<TVertex, TEdge>> layout = new(graph, new SugiyamaLayoutParameters { MinimizeEdgeLength = false }) { Rand = new Random(0) };
        layout.Compute();
        return toSeq(graph.Vertices
            .GroupBy(component => Ranks[component.Vertices.First()])
            .OrderBy(static layer => layer.Key)
            .Select(layer => toSeq(layer
                .OrderBy(component => layout.VerticesPositions[component].X)
                .ThenBy(component => component.Vertices.Min(vertex => order[vertex]))
                .SelectMany(component => component.Vertices.OrderBy(vertex => order[vertex]))).Strict())).Strict();
    }
}
