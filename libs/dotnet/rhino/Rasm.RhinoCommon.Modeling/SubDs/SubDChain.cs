using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;

namespace Rasm.RhinoCommon.Modeling.SubDs;

// --- [TYPES] ---------------------------------------------------------------------------

public enum StripStyle : byte { Single = 1, Double, HalfLeft, HalfRight }

public readonly union StripOffset(double, Interval);

// --- [MODELS] --------------------------------------------------------------------------

public closed record ChainSeed {
    public sealed record Sorted(Seq<uint> Edges) : ChainSeed;

    public sealed record Grown(uint Edge, ChainDirection Direction, SubDChainType Type) : ChainSeed {
        public Option<int> Steps { get; init; }
    }

    public sealed record Boundary(uint Edge) : ChainSeed;
}

public sealed record SubDChain(Seq<(uint Edge, bool Reversed)> Edges, bool Closed) {

    // --- [CHAINS]

    public static IO<Seq<SubDChain>> Of(SubD subd, ChainSeed seed)
        => Products.OnGeometry([subd], IO.lift(() => seed switch {
            ChainSeed.Sorted sorted => Sorted(subd, sorted.Edges).Map(static chains => chains.Map(static links => Of(links)).Strict()),
            ChainSeed.Boundary { Edge: var edge } =>
                from held in subd.Within(ComponentIndexType.SubdEdge, [(int)edge])
                from found in toSeq(SubDEdgeChain.SortEdgesIntoEdgeChains(subd, subd.Edges.Where(static link => link.FaceCount is 1)))
                    .Find(links => links.Any(link => link.Id == edge))
                    .ToFin(Fault.Of(RhinoReason.Missing, (ComponentIndexType.SubdEdge, edge)))
                let boundary = Bounding(toSeq(found))
                let chain = Of(boundary)
                select Seq(chain.Closed ? chain with { Edges = toSeq(chain.Edges.SkipWhile(row => row.Edge != edge)) + chain.Edges.TakeWhile(row => row.Edge != edge) } : chain),
            ChainSeed.Grown grown =>
                from edge in Resolved(subd, grown.Edge)
                from direction in Conversions.Known(grown.Direction)
                from type in Conversions.Known(grown.Type)
                from valid in Fault.Unless(grown.Steps.ForAll(static count => count >= 0), RhinoReason.OutOfRange, grown.Steps)
                from chain in Grow(subd, edge, grown)
                select Seq(chain),
        }));

    private static Fin<SubDChain> Grow(SubD subd, SubDEdge edge, ChainSeed.Grown seed) {
        using SubDEdgeChain chain = new(subd, edge);
        long added = seed.Steps.Match(
            Some: steps => Enumerable.Range(0, steps).Select(_ => (long)chain.AddOneNeighbor(seed.Direction, seed.Type)).TakeWhile(static count => count > 0).Sum(),
            None: () => (long)chain.AddAllNeighbors(seed.Direction, seed.Type));
        return Fault.Unless(chain.EdgeCount == added + 1, RhinoReason.Declined, seed).Map(_ => Of(toSeq(chain.Edges)));
    }

    private static Fin<SubDEdge> Resolved(SubD subd, uint id, Option<int> index = default)
        => Optional(subd.Edges.Find(id)).ToFin(Fault.Of(RhinoReason.OutOfRange, (ComponentIndexType.SubdEdge, id), index));

    private static SubDChain Of(Seq<SubDEdge> links)
        => new(links.Map(static link => (link.Id, link.ComponentDirection)).Strict(), Looped(links));

    internal static bool Looped(Seq<SubDEdge> links) => links.Count > 2 && links[0].RelativeVertexFrom.Id == links[^1].RelativeVertexTo.Id;

    internal static Fin<Seq<Seq<SubDEdge>>> Sorted(SubD subd, Seq<uint> edges)
        => Products.Each(edges, (id, index) => Resolved(subd, id, index))
            .Map(links => toSeq(SubDEdgeChain.SortEdgesIntoEdgeChains(subd, links)).Map(static chain => toSeq(chain)).Strict());

    internal static Seq<SubDEdge> Bounding(Seq<SubDEdge> naked)
        => naked[0].RelativeFaceLeft is null ? naked : naked.Rev().Map(static link => (SubDEdge)link.ReverseComponentDirection()).Strict();

    internal Fin<Seq<SubDEdge>> On(SubD subd)
        => from present in Fault.Unless(!Edges.IsEmpty, RhinoReason.Missing, ComponentIndexType.SubdEdge)
           from unique in Conversions.Unique(Edges, static row => row.Edge)
           from links in Products.Each(unique, (row, index) => Resolved(subd, row.Edge, index)
               .Map(link => row.Reversed ? (SubDEdge)link.ReverseComponentDirection() : link))
           from joined in Fault.Unless(links.Zip(links.Tail).ForAll(static pair => pair.First.RelativeVertexTo.Id == pair.Second.RelativeVertexFrom.Id)
               && Closed == Looped(links), RhinoReason.Invalid, this)
           select links;

    // --- [LIMIT CURVES]

    internal static IO<SubD> Evaluated(SubD subd)
        => Products.Acquired(Products.Copied(subd, static copy => copy.UpdateSurfaceMeshCache(lazyUpdate: false)));

    public IO<(Option<NurbsCurve> Edge, Option<NurbsCurve> Loft)> Curves(SubD subd)
        => Products.OnGeometry([subd],
            (from evaluated in Evaluated(subd)
             from links in IO.lift(() => On(evaluated))
             from chain in use(() => new SubDEdgeChain(evaluated, links[0]))
             from connected in IO.lift(() => links.Tail.FoldM(unit, (_, link) => Fault.Unless(chain.AddEdge(link) is 1, RhinoReason.Declined, link.Id)).As())
             from curves in Products.Transfer(Seq(Products.Maybe(chain.ToNurbsCurve), Products.Maybe(chain.ToLoftCurve)))
             select (curves[0], curves[1])).Bracket());
}
