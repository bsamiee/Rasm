using System.Collections.Generic;
using System.Numerics;
using Eto.Drawing;
using Eto.Forms;
using GraphShape.Algorithms;
using GraphShape.Algorithms.Layout;
using Grasshopper2.Doc;
using Grasshopper2.Doc.Attributes;
using Grasshopper2.Extensions;
using Grasshopper2.Framework;
using Grasshopper2.Parameters;
using Grasshopper2.Parsing;
using Grasshopper2.UI;
using Grasshopper2.UI.Canvas;
using QuikGraph;
using QuikGraph.Algorithms;
using QuikGraph.Algorithms.Condensation;
using QuikGraph.Graphviz;
using QuikGraph.Graphviz.Dot;
using Rasm.Grasshopper.UI;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Blocks;

namespace Rasm.Grasshopper.Doc;

// --- [MODELS] --------------------------------------------------------------------------

public sealed class WireGraph {

    // --- [CONSTRUCTION]

    private readonly Connectivity _connectivity;
    private readonly Dictionary<Guid, int> _component = [];
    private readonly ILookup<int, Guid> _members;

    private WireGraph(Connectivity connectivity, ArrayBidirectionalGraph<Guid, SEquatableEdge<Guid>> graph) {
        (_connectivity, Graph) = (connectivity, graph);
        _ = graph.StronglyConnectedComponents(_component);
        _members = _component.ToLookup(static held => held.Value, static held => held.Key);
        HashMap<int, int> ranks = Enumerable.Range(0, _members.Count).Reverse().Aggregate(HashMap<int, int>(), (held, component) => held.Add(
            component, Beside(component, graph.InEdges, static edge => edge.Source).Select(upstream => held[upstream] + 1).DefaultIfEmpty().Max()));
        Ranks = _component.ToDictionary(static held => held.Key, held => ranks[held.Value]);
    }

    public ArrayBidirectionalGraph<Guid, SEquatableEdge<Guid>> Graph { get; }

    public IMutableBidirectionalGraph<AdjacencyGraph<Guid, SEquatableEdge<Guid>>, CondensedEdge<Guid, SEquatableEdge<Guid>, AdjacencyGraph<Guid, SEquatableEdge<Guid>>>> Components
        => field ??= Graph.Condensed;

    public IReadOnlyDictionary<Guid, int> Ranks { get; }

    public static WireGraph Of(Connectivity connectivity)
        => new(connectivity, connectivity.AllNodes.Select(static node => node.Id)
            .ToBidirectionalGraph(id => connectivity.FindImmediateOutputs(id).Select(target => new SEquatableEdge<Guid>(id, target.Id)), allowParallelEdges: false)
            .ToArrayBidirectionalGraph());

    public static Seq<WireEnds> WiresOf(Document document, SEquatableEdge<Guid> pair)
        => document.Objects.Find(pair.Target) is { } target
            ? toSeq(from parameter in target.EntireFamily.OfType<IParameter>().Concat(target is IPinCushion cushion ? cushion.Pins.AboveAndBelow.OfType<IParameter>() : [])
                    from source in parameter.Inputs.Forwards
                    where Connectivity.GetConnectiveId(document, source) == pair.Source
                    select new WireEnds(source, parameter.InstanceId)).Strict()
            : [];

    private IEnumerable<int> Beside(int component, Func<Guid, IEnumerable<SEquatableEdge<Guid>>> edges, Func<SEquatableEdge<Guid>, Guid> end)
        => _members[component].SelectMany(edges).Select(edge => _component[end(edge)]).Where(other => other != component);

    // --- [QUERIES]

    public Seq<SEquatableEdge<Guid>> Redundant() {
        Seq<(BigInteger Reached, BigInteger Detoured)> sets = toSeq(Enumerable.Range(0, _members.Count)).Fold(Seq<(BigInteger Reached, BigInteger Detoured)>(), (held, component) =>
            held.Add(Beside(component, Graph.OutEdges, static edge => edge.Target).Aggregate((Reached: BigInteger.Zero, Detoured: BigInteger.Zero), (set, near) =>
                (set.Reached | (BigInteger.One << near) | held[near].Reached, set.Detoured | held[near].Reached))));
        return toSeq(Graph.Edges).Filter(edge => !(sets[_component[edge.Source]].Detoured >> _component[edge.Target]).IsEven).Strict();
    }

    public Option<Seq<SEquatableEdge<Guid>>> Path(Guid upstream, Guid downstream)
        => Graph.ContainsVertex(upstream) && Graph.TreeBreadthFirstSearch(upstream)(downstream, out IEnumerable<SEquatableEdge<Guid>> path) ? Some(toSeq(path).Strict()) : None;

    public string Dot()
        => Graph.ToGraphviz(algorithm => {
            algorithm.GraphFormat.RankDirection = GraphvizRankDirection.LR;
            algorithm.FormatVertex += (_, args) => args.VertexFormat.Label = _connectivity.FindNodes([args.Vertex]).First().Description;
        });

    // --- [LAYERS]

    public Seq<Seq<Guid>> Layers() => (Ranks.Values.Any(static rank => rank > 0), Graph.IsVerticesEmpty) switch {
        (true, _) => Ordered(Components),
        (false, true) => [],
        (false, false) => Seq(toSeq(Graph.Vertices)),
    };

    private Seq<Seq<Guid>> Ordered<TVertex, TEdge>(IVertexAndEdgeListGraph<TVertex, TEdge> graph)
        where TVertex : class, IVertexSet<Guid> where TEdge : IEdge<TVertex> {
        Dictionary<Guid, int> order = Graph.Vertices.Index().ToDictionary(static row => row.Item, static row => row.Index);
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

[SmartEnum]
public sealed partial class Relationship {

    // --- [ITEMS]

    public static readonly Relationship Inputs = new("Sources", static (_, connectivity, ids) =>
        toSeq(connectivity.FindNodes(ids).SelectMany(connectivity.FindImmediateInputs).Select(static node => node.Id)));
    public static readonly Relationship Outputs = new("Recipients", static (_, connectivity, ids) =>
        toSeq(connectivity.FindNodes(ids).SelectMany(connectivity.FindImmediateOutputs).Select(static node => node.Id)));
    public static readonly Relationship Neighbours = new("Neighbours", static (document, connectivity, ids) => Inputs.Next(document, connectivity, ids) + Outputs.Next(document, connectivity, ids));
    public static readonly Relationship Content = new("Group Content", static (_, connectivity, ids) =>
        toSeq(connectivity.FindNodes(ids).OfType<ConnectiveGroup>().SelectMany(static group => group.Contents)));
    public static readonly Relationship Groups = new("Containing Groups", static (document, _, ids) =>
        toSeq(document.Objects.Groups.Where(group => ids.Exists(group.IsContent)).Select(static group => group.InstanceId)));
    public static readonly Relationship Type = new("Objects Of Same Type", static (document, _, ids) => Kin(document, ids, static type => Some(type)));
    public static readonly Relationship Plugin = new("Objects Of Same Plug-in", static (document, _, ids) => Kin(document, ids, OwnedBy));

    public string Noun { get; }

    [UseDelegateFromConstructor]
    public partial Seq<Guid> Next(Document document, Connectivity connectivity, Seq<Guid> ids);

    // --- [TRAVERSALS]

    public Seq<IDocumentObject> Reach(Document document, Seq<Guid> roots, int depth, Func<IDocumentObject, bool> through) {
        Connectivity connectivity = document.Objects.Connectivity;
        return Traversals.Reached(
            Found(document, roots),
            members => Found(document, Next(document, connectivity, members.Map(static member => member.InstanceId))).Filter(through),
            depth).Strict();
    }

    private static Seq<IDocumentObject> Found(Document document, Seq<Guid> ids) => Conversions.Rows(ids.Map(document.Objects.Find));

    private static Seq<Guid> Kin<TKey>(Document document, Seq<Guid> ids, Func<Type, Option<TKey>> key) {
        LanguageExt.HashSet<TKey> shared = toHashSet(Found(document, ids).Map(static member => member.GetType()).Distinct().Choose(key));
        return toSeq(document.Objects.Forwards
            .GroupBy(static member => member.GetType(), static member => member.InstanceId)
            .Where(kind => key(kind.Key).Exists(shared.Contains))
            .SelectMany(static kind => kind));
    }

    private static Option<Guid> OwnedBy(Type type)
        => Optional(GrasshopperIO.IO.TryGetIoId(type, out Guid id) && ObjectProxies.FindById(id) is { Type: var registered } proxy && registered == type
            ? proxy.Plugin : PluginServer.FindPluginForObject(type)).Map(static owner => owner.Id);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Traversals {
    public static Seq<T> Reached<T>(Seq<T> roots, Func<Seq<T>, Seq<T>> next, int depth = int.MaxValue) where T : notnull
        => toSeq(LanguageExt.List.unfold((roots, toHashSet(roots)), (frontier, seen) => {
            Seq<T> found = next(frontier).Filter(node => !seen.Contains(node)).Distinct().Strict();
            return Conversions.Present(!found.IsEmpty, (found, found, seen.AddRange(found)));
        }).Take(depth)).Flatten();
}

public static class ObjectSelections {

    // --- [SELECTION]

    public static IO<int> Select(Document document, Relationship relation, int depth, SelectionMode mode)
        => IO.lift(() => (
            Prior: toHashSet(toSeq(document.Objects.PrimaryAndSecondary).Filter(static member => member.Selected).Map(static member => member.InstanceId)),
            Reached: toHashSet(relation.Reach(document, toSeq(document.Objects.SelectedObjects).Map(static member => Connectivity.GetConnectiveId(member)).Distinct(), depth, static _ => true)
                .Map(static member => member.InstanceId))) switch {
                    var (prior, reached) => Selected(document, mode switch {
                        SelectionMode.Promote => reached,
                        SelectionMode.Include => prior.Union(reached),
                        SelectionMode.Exclude => prior.Except(reached),
                        SelectionMode.Inverse => prior.SymmetricExcept(reached),
                    }),
                });

    public static Seq<IDocumentObject> Find(Document document, string pattern) {
        string wildcard = pattern.AsSpan().ContainsAny('*', '?') ? pattern : $"*{pattern}*";
        return toSeq(document.Objects.Forwards)
            .Filter(member => Matches(member.Nomen.Name) || Matches(member.UserName) || Matches(member.DisplayName) || Matches(member.GetType().Name)).Strict();

        bool Matches(string? name) => !string.IsNullOrEmpty(name) && name.WildcardMatch(wildcard, StringComparison.OrdinalIgnoreCase);
    }

    public static IO<Unit> Search(Canvas canvas)
        => from document in IO.lift(() => canvas.Document)
           from prior in IO.lift(() => toHashSet(toSeq(document.Objects.SelectedObjects).Map(static member => member.InstanceId)))
           from anchor in IO.lift(() => (Frame: canvas.VisibleFrame, Size: new SizeF(StandardLayout.LargeObjectWidth, StandardLayout.ParameterMinHeight)) switch {
               var (frame, size) => new RectangleF(new PointF(frame.MiddleX - (size.Width / 2f), frame.Top + size.Height), size),
           })
           from shown in IO.lift(() => canvas.ShowInlineEditor(
               anchor,
               "",
               text => Session.Run(
                   IO.lift(() => text.Length is 0
                       ? Result<int>.Succeed(Selected(document, prior), text)
                       : Find(document, text).Map(static member => member.InstanceId) switch {
                           { IsEmpty: true } => Result<int>.Fail(Fault.Of(RhinoReason.Missing, text).Message, text),
                           var found => Result<int>.Succeed(Selected(document, toHashSet(found)), text),
                       }),
                   Result<int>.Fail("", text)),
               () => Session.Run(IO.lift(() => Selected(document, prior)), 0)))
           select unit;

    private static int Selected(Document document, LanguageExt.HashSet<Guid> chosen) {
        Seq<IDocumentObject> changed = toSeq(document.Objects.PrimaryAndSecondary).Filter(member => member.Selected != chosen.Contains(member.InstanceId)).Strict();
        changed.Iter(static member => member.Selection = member.Selected ? ObjectSelection.Unselected : ObjectSelection.Selected);
        return changed.Count;
    }

    // --- [COMMANDS]

    public static Seq<Command> Commands
        => (from relation in toSeq(Relationship.Items)
            from mode in toSeq(Enum.GetValues<SelectionMode>())
            let phrase = mode switch {
                SelectionMode.Promote => (Verb: "Select", Info: "Replaces the selection with"),
                SelectionMode.Include => (Verb: "Add", Info: "Adds to the selection"),
                SelectionMode.Exclude => (Verb: "Remove", Info: "Removes from the selection"),
                SelectionMode.Inverse => (Verb: "Toggle", Info: "Toggles in the selection"),
            }
            select Chrome.Run(
                new Nomen($"{phrase.Verb} {relation.Noun}", $"{phrase.Info} the {relation.Noun} of the selected objects"),
                canvas => Select(canvas.Document, relation, 1, mode).Map(static _ => unit)))
            .Add(Chrome.Run(new Nomen("Find Objects", "Selects the objects whose name, nickname or type matches a wildcard pattern"), Search, Application.Instance.CommonModifier | Keys.F));
}
