using System.Collections.Generic;
using GraphShape.Algorithms;
using GraphShape.Algorithms.Layout;
using Grasshopper2.Doc;
using Grasshopper2.Parameters;
using QuikGraph;
using QuikGraph.Algorithms;
using QuikGraph.Algorithms.Condensation;
using QuikGraph.Graphviz;
using QuikGraph.Graphviz.Dot;
using Rasm.RhinoCommon;

namespace Rasm.Grasshopper.Documents;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class WireGraph {
    private readonly Connectivity _connectivity;
    private readonly Lazy<Seq<Seq<Guid>>> _layers;
    private readonly Lazy<Seq<SEquatableEdge<Guid>>> _redundant;

    public ArrayBidirectionalGraph<Guid, SEquatableEdge<Guid>> Graph { get; }
    public Seq<Seq<Guid>> Cycles { get; }
    public IReadOnlyDictionary<Guid, int> Ranks { get; }

    public WireGraph(Connectivity connectivity, int seed = 0, Option<Document> document = default) {
        _connectivity = connectivity;
        ILookup<Guid, Guid>? listeners = document.Map(Relationship.Listeners).ValueUnsafe();
        Graph = connectivity.AllNodes.Select(static node => node.Id)
            .ToBidirectionalGraph(id => connectivity.FindImmediateOutputs(id)
                .Concat(listeners is null ? [] : connectivity.FindNodes(listeners[id]))
                .Select(target => new SEquatableEdge<Guid>(id, target.Id)), allowParallelEdges: false)
            .ToArrayBidirectionalGraph();
        IMutableBidirectionalGraph<AdjacencyGraph<Guid, SEquatableEdge<Guid>>, CondensedEdge<Guid, SEquatableEdge<Guid>, AdjacencyGraph<Guid, SEquatableEdge<Guid>>>> components =
            Graph.CondensateStronglyConnected<Guid, SEquatableEdge<Guid>, AdjacencyGraph<Guid, SEquatableEdge<Guid>>>();
        (Ranks, _layers) = Ranked(components, seed);
        Cycles = toSeq(components.Vertices)
            .Filter(static component => component.VertexCount > 1 || !component.IsEdgesEmpty)
            .Map(static component => toSeq(component.Vertices).Strict())
            .Strict();
        _redundant = new(() => {
            BidirectionalGraph<AdjacencyGraph<Guid, SEquatableEdge<Guid>>, CondensedEdge<Guid, SEquatableEdge<Guid>, AdjacencyGraph<Guid, SEquatableEdge<Guid>>>> reduced = components.ComputeTransitiveReduction();
            FrozenSet<SEquatableEdge<Guid>> shortcuts = components.Edges.Where(edge => !reduced.ContainsEdge(edge.Source, edge.Target)).SelectMany(static edge => edge.Edges).ToFrozenSet();
            return toSeq(Graph.Edges.Where(shortcuts.Contains)).Strict();
        });
    }

    public Seq<SEquatableEdge<Guid>> Redundant => _redundant.Value;
    public Seq<Seq<Guid>> Layers => _layers.Value;

    private (FrozenDictionary<Guid, int> Ranks, Lazy<Seq<Seq<Guid>>> Layers) Ranked<TVertex, TEdge>(IVertexAndEdgeListGraph<TVertex, TEdge> graph, int seed)
        where TVertex : class, IVertexSet<Guid> where TEdge : IEdge<TVertex> {
        LayeredTopologicalSortAlgorithm<TVertex, TEdge> sort = new(graph);
        sort.Compute();
        return (sort.LayerIndices.SelectMany(static row => row.Key.Vertices.Select(vertex => KeyValuePair.Create(vertex, row.Value))).ToFrozenDictionary(),
            sort.LayerCount switch {
                0 => new(static () => []),
                1 => new(() => Seq(toSeq(Graph.Vertices).Strict())),
                _ => new(() => {
                    FrozenDictionary<Guid, int> order = Graph.Vertices.Index().ToFrozenDictionary(static row => row.Item, static row => row.Index);
                    SugiyamaLayoutAlgorithm<TVertex, TEdge, IVertexAndEdgeListGraph<TVertex, TEdge>> layout = new(graph, new SugiyamaLayoutParameters { MinimizeEdgeLength = false }) { Rand = new Random(seed) };
                    layout.Compute();
                    return toSeq(sort.Layers.Select(layer => toSeq(layer
                        .OrderBy(component => layout.VerticesPositions[component].X)
                        .ThenBy(component => component.Vertices.Min(vertex => order[vertex]))
                        .SelectMany(component => component.Vertices.OrderBy(vertex => order[vertex]))).Strict())).Strict();
                }),
            });
    }

    public static Option<(IParameter Source, IParameter Target)> Endpoints(Document document, WireEnds wire)
        => from source in Optional(document.Objects.FindParameter(wire.Source))
           from target in Optional(document.Objects.FindParameter(wire.Target))
           select (source, target);

    internal static Seq<IParameter> Ends(Document document, Connections links) => Conversions.Rows(links.Forwards.Select(document.Objects.FindParameter));

    public static Seq<WireEnds> WiresOf(Document document, SEquatableEdge<Guid> pair)
        => Optional(document.Objects.Find(pair.Target)).ToSeq()
            .Bind(static target => target.Cons(target is IPinCushion cushion ? toSeq(cushion.Pins.AboveAndBelow.OfType<IDocumentObject>()) : []))
            .Bind(static member => toSeq(member.EntireFamily.OfType<IParameter>()))
            .Bind(parameter => toSeq(parameter.Inputs.Forwards)
                .Filter(source => Connectivity.GetConnectiveId(document, source) == pair.Source)
                .Map(source => new WireEnds(source, parameter.InstanceId)))
            .Strict();

    public string Dot(GraphvizRankDirection direction = GraphvizRankDirection.LR)
        => Graph.ToGraphviz(algorithm => {
            algorithm.GraphFormat.RankDirection = direction;
            algorithm.FormatVertex += (_, args) => args.VertexFormat.Label = _connectivity.Find(args.Vertex, out ConnectiveObject node) ? node.Description : null;
        });
}
