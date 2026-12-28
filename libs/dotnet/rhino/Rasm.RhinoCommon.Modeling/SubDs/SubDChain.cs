using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;

namespace Rasm.RhinoCommon.Modeling.SubDs;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly union ChainSeed(Seq<uint>, ChainSeed.Grown, uint) {
    public sealed record Grown(uint Edge, ChainDirection Direction, SubDChainType Type) {
        public Option<int> Steps { get; init; }
    }
}

public sealed record SubDChain(Seq<(uint Edge, bool Reversed)> Edges, bool Closed) {
    public Option<SubD> Owner { get; private init; }

    private FrozenDictionary<uint, (uint From, uint To, Seq<uint> Faces)> Incidence { get; init; }
        = FrozenDictionary<uint, (uint, uint, Seq<uint>)>.Empty;

    // --- [CHAINS]

    public static IO<Seq<SubDChain>> Of(SubD subd, ChainSeed seed)
        => Calls.OnGeometry([subd], IO.lift(Fin<Seq<SubDChain>> () => seed switch {
            Seq<uint> sorted => Sorted(subd, sorted).Map(chains => chains.Map(links => Of(subd, links)).Strict()),
            uint edge =>
                from start in Resolved(subd, edge)
                from naked in Fault.Unless(start.FaceCount is 1, RhinoReason.Missing, (ComponentIndexType.SubdEdge, edge))
                from found in toSeq(SubDEdgeChain.SortEdgesIntoEdgeChains(subd, subd.Edges.Where(static link => link.FaceCount is 1)))
                    .Find(links => links.Any(link => link.Id == edge))
                    .ToFin(Fault.Of(RhinoReason.Missing, (ComponentIndexType.SubdEdge, edge)))
                let boundary = Bounding(toSeq(found))
                let chain = Of(subd, boundary)
                select Seq(chain.Closed ? chain with { Edges = toSeq(chain.Edges.SkipWhile(row => row.Edge != edge)) + chain.Edges.TakeWhile(row => row.Edge != edge) } : chain),
            ChainSeed.Grown grown =>
                from edge in Resolved(subd, grown.Edge)
                from direction in Conversions.Known(grown.Direction)
                from type in Conversions.Known(grown.Type)
                from set in Fault.Unless(direction is not ChainDirection.Unset && type is not SubDChainType.Unset, RhinoReason.Invalid, (direction, type))
                from valid in Fault.Unless(grown.Steps.ForAll(static count => count >= 0), RhinoReason.OutOfRange, grown.Steps)
                from chain in Grow(subd, edge, grown)
                select Seq(chain),
            null => Fault.Of(RhinoReason.Missing, nameof(ChainSeed)),
        }));

    private static Fin<SubDChain> Grow(SubD subd, SubDEdge edge, ChainSeed.Grown seed) {
        using SubDEdgeChain chain = new(subd, edge);
        long added = seed.Steps.Match(
            Some: steps => Enumerable.Range(0, steps).Select(_ => (long)chain.AddOneNeighbor(seed.Direction, seed.Type)).TakeWhile(static count => count > 0).Sum(),
            None: () => chain.AddAllNeighbors(seed.Direction, seed.Type));
        return Fault.Unless(chain.EdgeCount == added + 1, RhinoReason.Declined, seed).Map(_ => Of(subd, toSeq(chain.Edges)));
    }

    internal static Fin<SubDEdge> Resolved(SubD subd, uint id, Option<int> index = default)
        => Optional(subd.Edges.Find(id)).ToFin(Fault.Of(RhinoReason.OutOfRange, (ComponentIndexType.SubdEdge, id), index));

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
               from link in Resolved(subd, row.Edge, index)
               from stable in Fault.Unless(Owner.IsNone || (Incidence.TryGetValue(row.Edge, out (uint From, uint To, Seq<uint> Faces) prior) && prior == Adjacent(link)),
                   RhinoReason.Mismatched, row.Edge, index)
               select row.Reversed ? (SubDEdge)link.ReverseComponentDirection() : link)
           from joined in Fault.Unless(links.Zip(links.Tail).ForAll(static pair => pair.First.RelativeVertexTo.Id == pair.Second.RelativeVertexFrom.Id)
               && Closed == Looped(links), RhinoReason.Invalid, this)
           select links;

    // --- [LIMIT_CURVES]

    public IO<(Option<NurbsCurve> Edge, Option<NurbsCurve> Loft)> Curves(SubD subd)
        => Evaluated(subd, static chain => Scopes.Transfer(Seq(Calls.Maybe(chain.ToNurbsCurve), Calls.Maybe(chain.ToLoftCurve)))
            .Map(static curves => (curves[0], curves[1])));

    public IO<NurbsCurve> Curve(bool forLoft = false)
        => IO.lift(Conversions.Required(Owner)).Bind(owner => Evaluated(owner, chain => forLoft ? Calls.Of(chain.ToLoftCurve) : Calls.Of(chain.ToNurbsCurve)));

    private IO<T> Evaluated<T>(SubD subd, Func<SubDEdgeChain, IO<T>> read)
        => Calls.OnGeometry([subd],
            (from held in IO.lift(Fault.Unless(BelongsTo(subd), RhinoReason.Mismatched, this))
             from evaluated in Scopes.Acquired(EditSequence<SubD>.Stage.Copy(subd))
             from settled in IO.lift(() => evaluated.UpdateSurfaceMeshCache(lazyUpdate: true))
             from links in IO.lift(() => On(evaluated))
             from chain in use(() => new SubDEdgeChain(evaluated, links[0]))
             from oriented in when(links[0].ComponentDirection, IO.lift(chain.Reverse)).As()
             from connected in IO.lift(() => links.Tail.FoldM(unit, (_, link) => Fault.Unless(chain.AddEdge(link) is 1, RhinoReason.Declined, link.Id)).As())
             from value in read(chain)
             select value).Bracket());
}
