using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;

namespace Rasm.RhinoCommon.Modeling.SubDs;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record SubDChain(Seq<(uint Edge, bool Reversed)> Edges, bool Closed) {
    public Option<SubD> Owner { get; private init; }

    private FrozenDictionary<uint, (uint From, uint To, Seq<uint> Faces)> Incidence { get; init; }
        = FrozenDictionary<uint, (uint, uint, Seq<uint>)>.Empty;

    // --- [CHAINS]

    public static IO<Seq<SubDChain>> Of(SubD subd, Seq<uint> edges)
        => Calls.OnGeometry([subd], IO.lift(() => Sorted(subd, edges).Map(chains => chains.Map(links => Of(subd, links)).Strict())));

    public static IO<SubDChain> Boundary(SubD subd, uint edge)
        => Calls.OnGeometry([subd], IO.lift(() =>
            from start in Resolved(subd, edge)
            from naked in Fault.Unless(start.FaceCount is 1, RhinoReason.Missing, (ComponentIndexType.SubdEdge, edge))
            from found in toSeq(SubDEdgeChain.SortEdgesIntoEdgeChains(subd, subd.Edges.Where(static link => link.FaceCount is 1)))
                .Find(links => links.Any(link => link.Id == edge))
                .ToFin(Fault.Of(RhinoReason.Missing, (ComponentIndexType.SubdEdge, edge)))
            let chain = Of(subd, Bounding(toSeq(found)))
            select chain.Closed ? chain with { Edges = toSeq(chain.Edges.SkipWhile(row => row.Edge != edge)) + chain.Edges.TakeWhile(row => row.Edge != edge) } : chain));

    public static IO<SubDChain> Grown(SubD subd, uint edge, ChainDirection direction, SubDChainType type, Option<int> steps = default) {
        return Calls.OnGeometry([subd], IO.lift(() =>
            from start in Resolved(subd, edge)
            from known in (Conversions.Known(direction), Conversions.Known(type)).Apply(static (_, _) => unit).As()
            from set in Fault.Unless(direction is not ChainDirection.Unset && type is not SubDChainType.Unset, RhinoReason.Invalid, (direction, type))
            from valid in Fault.Unless(steps.ForAll(static count => count >= 0), RhinoReason.OutOfRange, steps)
            from chain in Extended(start)
            select chain));

        Fin<SubDChain> Extended(SubDEdge start) {
            using SubDEdgeChain chain = new(subd, start);
            long added = steps.Match(
                Some: count => Enumerable.Range(0, count).Select(_ => (long)chain.AddOneNeighbor(direction, type)).TakeWhile(static made => made > 0).Sum(),
                None: () => chain.AddAllNeighbors(direction, type));
            return Fault.Unless(chain.EdgeCount == added + 1, RhinoReason.Declined, (edge, direction, type, steps)).Map(_ => Of(subd, toSeq(chain.Edges)));
        }
    }

    internal static Fin<SubDEdge> Resolved(SubD subd, uint id, Option<int> index = default)
        => Optional(subd.Edges.Find(id)).ToFin(Fault.Of(RhinoReason.OutOfRange, (ComponentIndexType.SubdEdge, id), index));

    internal static Fin<SubDEdge> Resolved(SubD subd, (uint Edge, bool Reversed) row, int index)
        => Resolved(subd, row.Edge, index).Map(link => row.Reversed ? (SubDEdge)link.ReverseComponentDirection() : link);

    private static SubDChain Of(SubD owner, Seq<SubDEdge> links)
        => new(links.Map(static link => (link.Id, link.ComponentDirection)).Strict(), Looped(links)) {
            Owner = owner, Incidence = links.ToFrozenDictionary(static link => link.Id, Adjacent),
        };

    private static (uint From, uint To, Seq<uint> Faces) Adjacent(SubDEdge edge)
        => (edge.VertexFrom.Id, edge.VertexTo.Id, toSeq(Enumerable.Range(0, edge.FaceCount).Select(index => edge.FaceAt(index).Id).Order()).Strict());

    public IO<SubDChain> Rebound(SubD owner) => Calls.OnGeometry([owner], IO.lift(() => On(owner).Map(links => Of(owner, links))));

    internal bool BelongsTo(SubD source) => Owner.ForAll(owner => ReferenceEquals(source, owner));

    internal static bool Looped(Seq<SubDEdge> links) => links.Count > 2 && links[0].RelativeVertexFrom.Id == links[^1].RelativeVertexTo.Id;

    internal static Fin<Seq<Seq<SubDEdge>>> Sorted(SubD subd, Seq<uint> edges)
        => Calls.Each(edges, (id, index) => Resolved(subd, id, index))
            .Map(links => toSeq(SubDEdgeChain.SortEdgesIntoEdgeChains(subd, links)).Map(static chain => toSeq(chain)).Strict());

    internal static Seq<SubDEdge> Bounding(Seq<SubDEdge> naked) => naked[0].RelativeFaceLeft is null ? naked : naked.Rev().Map(static link => (SubDEdge)link.ReverseComponentDirection()).Strict();

    internal Fin<Seq<SubDEdge>> On(SubD subd)
        => from present in Fault.Unless(!Edges.IsEmpty, RhinoReason.Missing, ComponentIndexType.SubdEdge)
           from unique in Conversions.Unique(Edges, static row => row.Edge)
           from links in Calls.Each(unique, (row, index) =>
               from link in Resolved(subd, row, index)
               from stable in Fault.Unless(Owner.IsNone || (Incidence.TryGetValue(row.Edge, out (uint From, uint To, Seq<uint> Faces) prior) && prior == Adjacent(link)),
                   RhinoReason.Mismatched, row.Edge, index)
               select link)
           from joined in Fault.Unless(links.Zip(links.Tail).ForAll(static pair => pair.First.RelativeVertexTo.Id == pair.Second.RelativeVertexFrom.Id)
               && Closed == Looped(links), RhinoReason.Invalid, this)
           select links;

    // --- [LIMIT_CURVES]

    public IO<NurbsCurve> Curve(bool forLoft = false)
        => IO.lift(Conversions.Required(Owner)).Bind(owner => Calls.OnGeometry([owner], (
            from evaluated in Scopes.Acquired(EditSequence<SubD>.Stage.Copy(owner))
            from settled in IO.lift(() => evaluated.UpdateSurfaceMeshCache(lazyUpdate: true))
            from links in IO.lift(() => On(evaluated))
            from chain in use(() => new SubDEdgeChain(evaluated, links[0]))
            from oriented in when(links[0].ComponentDirection, IO.lift(chain.Reverse)).As()
            from connected in IO.lift(() => links.Tail.FoldM(unit, (_, link) => Fault.Unless(chain.AddEdge(link) is 1, RhinoReason.Declined, link.Id)).As())
            from curve in forLoft ? Calls.Of(chain.ToLoftCurve) : Calls.Of(chain.ToNurbsCurve)
            select curve).Bracket()));
}
