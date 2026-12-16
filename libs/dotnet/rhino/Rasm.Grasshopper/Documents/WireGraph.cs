using System.Collections.Generic;
using GraphShape.Algorithms;
using GraphShape.Algorithms.Layout;
using Grasshopper2.Doc;
using QuikGraph;
using QuikGraph.Algorithms;
using QuikGraph.Algorithms.Condensation;
using QuikGraph.Graphviz;
using QuikGraph.Graphviz.Dot;

namespace Rasm.Grasshopper.Documents;

// --- [MODELS] --------------------------------------------------------------------------

public sealed class WireGraph {

    // --- [CONSTRUCTION]

    private readonly Connectivity _connectivity;
    private readonly Lazy<Seq<Seq<Guid>>> _layers;
    private readonly Lazy<Seq<SEquatableEdge<Guid>>> _redundant;

    private WireGraph(Connectivity connectivity) {
        _connectivity = connectivity;
        Graph = connectivity.AllNodes.Select(static node => node.Id)
            .ToBidirectionalGraph(id => connectivity.FindImmediateOutputs(id).Select(target => new SEquatableEdge<Guid>(id, target.Id)), allowParallelEdges: false)
            .ToArrayBidirectionalGraph();
        Components = Graph.CondensateStronglyConnected<Guid, SEquatableEdge<Guid>, AdjacencyGraph<Guid, SEquatableEdge<Guid>>>();
        (Ranks, _layers) = Ranked(Components);
        Cycles = toSeq(Components.Vertices)
            .Filter(static component => component.VertexCount > 1 || !component.IsEdgesEmpty)
            .Map(static component => toSeq(component.Vertices).Strict())
            .Strict();
        _redundant = new(() => {
            BidirectionalGraph<AdjacencyGraph<Guid, SEquatableEdge<Guid>>, CondensedEdge<Guid, SEquatableEdge<Guid>, AdjacencyGraph<Guid, SEquatableEdge<Guid>>>> reduced = Components.ComputeTransitiveReduction();
            FrozenSet<SEquatableEdge<Guid>> shortcuts = Components.Edges.Where(edge => !reduced.ContainsEdge(edge.Source, edge.Target)).SelectMany(static edge => edge.Edges).ToFrozenSet();
            return toSeq(Graph.Edges.Where(shortcuts.Contains)).Strict();
        });
    }

    public static WireGraph Of(Connectivity connectivity) => new(connectivity);

    public ArrayBidirectionalGraph<Guid, SEquatableEdge<Guid>> Graph { get; }

    public IMutableBidirectionalGraph<AdjacencyGraph<Guid, SEquatableEdge<Guid>>, CondensedEdge<Guid, SEquatableEdge<Guid>, AdjacencyGraph<Guid, SEquatableEdge<Guid>>>> Components { get; }

    public Seq<Seq<Guid>> Cycles { get; }

    public IReadOnlyDictionary<Guid, int> Ranks { get; }

    // --- [QUERIES]

    public static Seq<WireEnds> WiresOf(Document document, SEquatableEdge<Guid> pair) {
        Func<Guid, Guid> node = memoUnsafe<Guid, Guid>(id => Connectivity.GetConnectiveId(document, id));
        return toSeq(document.Objects.AllWires.Where(wire => node(wire.Source) == pair.Source && node(wire.Target) == pair.Target)).Strict();
    }

    public Seq<SEquatableEdge<Guid>> Redundant() => _redundant.Value;

    public Option<Seq<SEquatableEdge<Guid>>> Path(Guid upstream, Guid downstream)
        => Graph.ContainsVertex(upstream) && Graph.ContainsVertex(downstream) && Graph.TreeBreadthFirstSearch(upstream)(downstream, out IEnumerable<SEquatableEdge<Guid>> path)
            ? Some(toSeq(path).Strict())
            : None;

    public string Dot()
        => Graph.ToGraphviz(algorithm => {
            algorithm.GraphFormat.RankDirection = GraphvizRankDirection.LR;
            algorithm.FormatVertex += (_, args) => args.VertexFormat.Label = _connectivity.Find(args.Vertex, out ConnectiveObject node) ? node.Description : null;
        });

    // --- [LAYERS]

    public Seq<Seq<Guid>> Layers() => _layers.Value;

    private (FrozenDictionary<Guid, int> Ranks, Lazy<Seq<Seq<Guid>>> Layers) Ranked<TVertex, TEdge>(IVertexAndEdgeListGraph<TVertex, TEdge> graph)
        where TVertex : class, IVertexSet<Guid> where TEdge : IEdge<TVertex> {
        LayeredTopologicalSortAlgorithm<TVertex, TEdge> sort = new(graph);
        sort.Compute();
        return (sort.LayerIndices.SelectMany(static row => row.Key.Vertices.Select(vertex => KeyValuePair.Create(vertex, row.Value))).ToFrozenDictionary(),
            sort.LayerCount switch {
                0 => new(static () => []),
                1 => new(() => Seq(toSeq(Graph.Vertices).Strict())),
                _ => new(() => {
                    FrozenDictionary<Guid, int> order = Graph.Vertices.Index().ToFrozenDictionary(static row => row.Item, static row => row.Index);
                    SugiyamaLayoutAlgorithm<TVertex, TEdge, IVertexAndEdgeListGraph<TVertex, TEdge>> layout = new(graph, new SugiyamaLayoutParameters { MinimizeEdgeLength = false }) { Rand = new Random(0) };
                    layout.Compute();
                    return toSeq(sort.Layers.Select(layer => toSeq(layer
                        .OrderBy(component => layout.VerticesPositions[component].X)
                        .ThenBy(component => component.Vertices.Min(vertex => order[vertex]))
                        .SelectMany(component => component.Vertices.OrderBy(vertex => order[vertex]))).Strict())).Strict();
                }),
            });
    }
}
