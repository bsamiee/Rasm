using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;

namespace Rasm.RhinoCommon.Modeling.SubDs;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record SubDChain(Seq<(uint Edge, bool Reversed)> Edges, bool Closed) {

    // --- [CHAINS]

    public static IO<Seq<SubDChain>> Of(SubD subd, ChainSeed seed)
        => seed switch {
            ChainSeed.Sorted { Edges: var edges } => IO.lift(() => subd.Within(ComponentIndexType.SubdEdge, edges.Map(static edge => (int)edge)))
                .Bind(_ => Products.Each(toSeq(SubDEdgeChain.SortEdgesIntoEdgeChains(subd, edges.Map(edge => subd.Edges.Find(edge))))
                    .Map(links => Read(subd, toSeq(links), static chain => IO.pure(Shaped(chain)))))),
            ChainSeed.Grown { Edge: var edge, Direction: var direction, Type: var type } => IO.lift(() => subd.Within(ComponentIndexType.SubdEdge, [(int)edge]))
                .Bind(_ => Read(subd, [subd.Edges.Find(edge)], chain => IO.lift(() => chain.AddAllNeighbors(direction, type)).Map(_ => Shaped(chain))))
                .Map(static chain => Seq(chain)),
            ChainSeed.Boundary { Edge: var edge } => IO.lift(() =>
                from held in subd.Within(ComponentIndexType.SubdEdge, [(int)edge])
                from found in toSeq(SubDEdgeChain.SortEdgesIntoEdgeChains(subd, subd.Edges.Where(static naked => naked.FaceCount is 1)))
                    .Map(static links => Bounding(toSeq(links)))
                    .Find(links => links.Exists(link => link.Id == edge))
                    .ToFin(Fault.Of(RhinoReason.Missing, (ComponentIndexType.SubdEdge, edge)))
                let closed = Looped(found)
                let started = closed ? toSeq(found.SkipWhile(link => link.Id != edge)) + found.TakeWhile(link => link.Id != edge) : found
                select Seq(new SubDChain(started.Map(static link => (Edge: link.Id, Reversed: link.ComponentDirection)).Strict(), closed))),
        };

    public IO<(Option<NurbsCurve> Edge, Option<NurbsCurve> Loft)> Curves(SubD subd)
        => IO.lift(() => subd.Within(ComponentIndexType.SubdEdge, Edges.Map(static row => (int)row.Edge)))
            .Bind(_ => Read(subd, Edges.Map(row => Directed(subd, row)), static chain =>
                from edge in Products.Maybe(chain.ToNurbsCurve)
                from loft in Products.Maybe(chain.ToLoftCurve)
                select (edge, loft)));

    // --- [EDGES]

    internal static SubDEdge Directed(SubD subd, (uint Edge, bool Reversed) row)
        => row.Reversed ? (SubDEdge)subd.Edges.Find(row.Edge).ReverseComponentDirection() : subd.Edges.Find(row.Edge);

    internal static bool Looped(Seq<SubDEdge> edges) => edges.Count > 2 && edges[0].RelativeVertexFrom.Id == edges[^1].RelativeVertexTo.Id;

    internal static Seq<SubDEdge> Bounding(Seq<SubDEdge> naked)
        => naked[0].RelativeFaceLeft is null ? naked : naked.Rev().Map(static link => (SubDEdge)link.ReverseComponentDirection()).Strict();

    private static IO<T> Read<T>(SubD subd, Seq<SubDEdge> links, Func<SubDEdgeChain, IO<T>> read)
        => links switch {
            [var first, ..] => use(() => new SubDEdgeChain(subd, first))
                .Bind(chain => IO.lift(() => links.Tail.Iter(link => chain.AddEdge(link))).Bind(_ => read(chain)))
                .Bracket(),
            [] => IO.fail<T>(Fault.Of(RhinoReason.Missing, ComponentIndexType.SubdEdge)),
        };

    private static SubDChain Shaped(SubDEdgeChain chain)
        => new(toSeq(chain.Edges).Map(static edge => (Edge: edge.Id, Reversed: edge.ComponentDirection)).Strict(), chain.IsClosedLoop);
}

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record ChainSeed {
    public sealed record Sorted(Seq<uint> Edges) : ChainSeed;

    public sealed record Grown(uint Edge, ChainDirection Direction, SubDChainType Type) : ChainSeed;

    public sealed record Boundary(uint Edge) : ChainSeed;
}

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record SubDStrip {
    public sealed record Single(Seq<uint> Edges, double Offset) : SubDStrip;

    public sealed record Double(Seq<uint> Edges, double Offset) : SubDStrip;

    public sealed record Left(SubDChain Chain, double Offset) : SubDStrip;

    public sealed record Right(SubDChain Chain, double Offset) : SubDStrip;

    public sealed record Tapered(SubDChain Chain, double Start, double End) : SubDStrip;

    // --- [LOWERING]

    internal (byte Style, Interval Offsets, bool Variable, Seq<(uint Edge, bool Reversed)> Edges) Lowered
        => this switch {
            Single { Edges: var edges, Offset: var offset } => (1, new Interval(offset, offset), false, edges.Map(static edge => (Edge: edge, Reversed: false))),
            Double { Edges: var edges, Offset: var offset } => (2, new Interval(offset, offset), false, edges.Map(static edge => (Edge: edge, Reversed: false))),
            Left { Chain.Edges: var edges, Offset: var offset } => (3, new Interval(offset, offset), false, edges),
            Right { Chain.Edges: var edges, Offset: var offset } => (4, new Interval(offset, offset), false, edges),
            Tapered { Chain.Edges: var edges, Start: var start, End: var end } => (1, new Interval(start, end), true, edges),
        };
}
