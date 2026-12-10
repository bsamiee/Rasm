namespace Rasm.Rhino.Modeling;

// --- [MODELS] --------------------------------------------------------------------------

[RegularUnion(MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record ChainSeed {
    public sealed record Sorted(Seq<uint> Edges) : ChainSeed;

    public sealed record Grown(uint Edge, ChainDirection Direction, SubDChainType Type) : ChainSeed;
}

public sealed record SubDChain(Seq<(uint Edge, bool Reversed)> Edges, bool Closed, Option<NurbsCurve> Curve, Option<NurbsCurve> LoftCurve);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class SubDs {

    // --- [STEPS]

    public static Step<SubD> FillHole(uint boundaryEdge) =>
        new(subd => IO.lift(() =>
            from held in Held(subd, [boundaryEdge])
            from boundary in Boundary(Boundaries(subd), boundaryEdge)
            from closed in Fault.Unless(boundary.Closed, RhinoReason.Invalid, boundaryEdge)
            from filled in Fault.Unless(subd.Faces.Add(boundary.Edges) is not null, RhinoReason.Declined, boundaryEdge)
            select subd), nameof(SubD.Faces));

    public static Step<SubD> Bridge(uint edgeA, uint edgeB) =>
        new(subd => IO.lift(() =>
            from held in Held(subd, [edgeA, edgeB])
            let boundaries = Boundaries(subd)
            from ends in (Boundary(boundaries, edgeA), Boundary(boundaries, edgeB)).Apply(static (first, second) => (First: first, Second: second)).As()
            from apart in Fault.Unless(!ends.First.Edges.Exists(link => link.Id == edgeB), RhinoReason.Repeated, (edgeA, edgeB))
            from even in Fault.Unless(ends.First.Edges.Count == ends.Second.Edges.Count, RhinoReason.Mismatched, (ends.First.Edges.Count, ends.Second.Edges.Count))
            from faces in Products.Each(
                Rotated(ends.First, edgeA).Zip(Rotated(ends.Second with { Edges = ends.Second.Edges.Rev() }, edgeB)),
                (rail, index) => Quad(subd, rail.First, rail.Second).ToFin(Fault.Of(RhinoReason.Declined, nameof(SubD.Faces), index)))
            select subd), nameof(SubD.Faces));

    private static Fin<Seq<int>> Held(SubD subd, Seq<uint> edges) => subd.Within(ComponentIndexType.SubdEdge, edges.Map(static edge => (int)edge));

    private static Seq<(Seq<SubDEdge> Edges, bool Closed)> Boundaries(SubD subd) =>
        toSeq(SubDEdgeChain.SortEdgesIntoEdgeChains(subd, subd.Edges.Where(static edge => edge.FaceCount is 1))).Map(static links =>
            (links[0].RelativeFaceLeft is null ? toSeq(links) : toSeq(links).Rev().Map(static edge => (SubDEdge)edge.ReverseComponentDirection()).Strict()) switch {
                var edges => (Edges: edges, Closed: edges.Count > 2 && edges[0].RelativeVertexFrom.Id == edges[^1].RelativeVertexTo.Id),
            }).Strict();

    private static Fin<(Seq<SubDEdge> Edges, bool Closed)> Boundary(Seq<(Seq<SubDEdge> Edges, bool Closed)> boundaries, uint edge) =>
        boundaries.Find(boundary => boundary.Edges.Exists(link => link.Id == edge)).ToFin(Fault.Of(RhinoReason.Missing, ComponentIndexType.SubdEdge, (int)edge));

    private static Seq<SubDEdge> Rotated((Seq<SubDEdge> Edges, bool Closed) boundary, uint edge) =>
        boundary.Edges.Span(link => boundary.Closed && link.Id != edge) switch { var (lead, rest) => rest + lead };

    private static Option<SubDFace> Quad(SubD subd, SubDEdge a, SubDEdge b) =>
        from up in Optional(subd.Edges.FindOrAdd(a.RelativeVertexTo, b.RelativeVertexFrom))
        from down in Optional(subd.Edges.FindOrAdd(b.RelativeVertexTo, a.RelativeVertexFrom))
        from face in Optional(subd.Faces.Add([a, up, b, down]))
        select face;

    // --- [CHAINS]

    public static IO<Seq<SubDChain>> Chains(SubD subd, ChainSeed seed) =>
        seed.Switch(
            subd,
            sorted: static (at, of) => IO.lift(() => Held(at, of.Edges))
                .Bind(held => Products.Each(toSeq(SubDEdgeChain.SortEdgesIntoEdgeChains(at, held.Map(edge => at.Edges.Find(edge))))
                    .Map(links => Read(at, links[0], chain => toSeq(links).Tail.Iter(link => chain.AddEdge(link)))))),
            grown: static (at, of) => IO.lift(() => Held(at, [of.Edge]))
                .Bind(_ => Read(at, at.Edges.Find(of.Edge), chain => chain.AddAllNeighbors(of.Direction, of.Type)))
                .Map(static chain => Seq(chain)));

    private static IO<SubDChain> Read(SubD subd, SubDEdge start, Action<SubDEdgeChain> extend) =>
        (from chain in use(() => new SubDEdgeChain(subd, start))
         from extended in IO.lift(() => extend(chain))
         from curve in Products.Maybe(chain.ToNurbsCurve)
         from loft in Products.Maybe(chain.ToLoftCurve)
         select new SubDChain(toSeq(chain.Edges).Map(static edge => (Edge: edge.Id, Reversed: edge.ComponentDirection)).Strict(), chain.IsClosedLoop, curve, loft)).Bracket();
}
