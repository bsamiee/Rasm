using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Modeling.Solids;

// --- [TYPES] ---------------------------------------------------------------------------

public enum EdgeTangentMode { Automatic = 0, Isocurve = 1, Perpendicular = 2 }

// --- [MODELS] --------------------------------------------------------------------------

public closed record TopologyTrim(Curve Curve) {
    public sealed record Along(int Edge, bool Rev3d, Curve Curve, Option<IsoStatus> Iso) : TopologyTrim(Curve);

    public sealed record Singular(int Vertex, Curve Curve, IsoStatus Iso) : TopologyTrim(Curve);

    internal Fin<(BrepTrim Trim, Option<IsoStatus> Iso)> Attached(BrepLoop loop, Seq<BrepVertex> vertices, Seq<BrepEdge> edges, int at)
        => from index in Conversions.Required(Conversions.Present(loop.Brep.AddTrimCurve(Curve)), at)
           from made in this switch {
               Along along => BrepTopology.Picked(edges, along.Edge, at)
                   .Bind(edge => Conversions.Required(loop.Brep.Trims.Add(edge, along.Rev3d, loop, index), at))
                   .Map(value => (Trim: value, along.Iso)),
               Singular singular => BrepTopology.Picked(vertices, singular.Vertex, at)
                   .Bind(vertex => Conversions.Required(loop.Brep.Trims.AddSingularTrim(vertex, loop, singular.Iso, index), at))
                   .Map(value => (Trim: value, Iso: Some(singular.Iso))),
           }
           select made;
}

public closed record TopologyFace {
    public abstract int Surface { get; init; }

    public sealed record Trimmed(int Surface, bool Reversed, IterableNE<(BrepLoopType Type, IterableNE<TopologyTrim> Trims)> Loops) : TopologyFace;

    public sealed record Planar(int Surface, IterableNE<(BrepLoopType Type, IterableNE<Curve> Boundary)> Loops) : TopologyFace;

    internal Fin<Seq<(BrepTrim Trim, Option<IsoStatus> Iso)>> Attached(BrepFace face, Seq<BrepVertex> vertices, Seq<BrepEdge> edges, int at)
        => this switch {
            Trimmed trimmed =>
                from oriented in Try.lift(() => face.OrientationIsReversed = trimmed.Reversed).Run()
                from loops in Products.Each(toSeq(trimmed.Loops), (loop, _) =>
                    from added in Conversions.Required(face.Brep.Loops.Add(loop.Type, face), at)
                    from trims in Products.Each(toSeq(loop.Trims), (trim, _) => trim.Attached(added, vertices, edges, at))
                    select trims)
                select loops.Flatten(),
            Planar planar => Products.Each(toSeq(planar.Loops), (loop, _) =>
                    Conversions.Required(face.Brep.Loops.AddPlanarFaceLoop(face.FaceIndex, loop.Type, loop.Boundary), at, loop.Type))
                .Map(static _ => Seq<(BrepTrim Trim, Option<IsoStatus> Iso)>()),
        };
}

public sealed record BrepTopology(
    Seq<Surface> Surfaces, Seq<Curve> Curves, Seq<(Point3d Point, Option<double> Tolerance)> Vertices,
    Seq<(int Curve, int Start, int End, Option<Interval> Domain, Option<double> Tolerance)> Edges, Seq<TopologyFace> Faces) {
    public IO<Brep> ToBrep()
        => Products.OnGeometry([.. Surfaces, .. Curves, .. Faces.Bind(static face => face switch {
            TopologyFace.Trimmed trimmed => toSeq(trimmed.Loops).Bind(static loop => toSeq(loop.Trims).Map(static trim => trim.Curve)),
            TopologyFace.Planar planar => toSeq(planar.Loops).Bind(static loop => toSeq(loop.Boundary)),
        })], (from brep in use(static () => new Brep())
            from surfaces in IO.lift(() => Products.Each(Surfaces, (surface, at) => Conversions.Required(Conversions.Present(brep.AddSurface(surface)), at)))
            from curves in IO.lift(() => Products.Each(Curves, (curve, at) => Conversions.Required(Conversions.Present(brep.AddEdgeCurve(curve)), at)))
            from vertices in IO.lift(() => Products.Each(Vertices, (vertex, at) =>
                Fault.Unless(vertex.Tolerance.ForAll(static value => value is >= 0d and < double.PositiveInfinity), RhinoReason.OutOfRange, vertex.Tolerance, at)
                    .Bind(_ => Conversions.Required(brep.Vertices.Add(vertex.Point, Conversions.Unset(vertex.Tolerance)), at))))
            from edges in IO.lift(() => Products.Each(Edges, ((int Curve, int Start, int End, Option<Interval> Domain, Option<double> Tolerance) edge, int at) =>
                Edged(brep, vertices, curves, edge, at)))
            from faces in IO.lift(() => Products.Each(Faces, (TopologyFace face, int at) => Faced(brep, surfaces, vertices, edges, face, at)))
            from computed in IO.lift(brep.SetTrimIsoFlags)
            from assigned in IO.lift(() => faces.Flatten().Iter(static held => held.Iso.Iter(iso => held.Trim.IsoStatus = iso)))
            from flagged in IO.lift(() => brep.SetTolerancesBoxesAndFlags(
                bLazy: true, bSetVertexTolerances: true, bSetEdgeTolerances: true, bSetTrimTolerances: true,
                bSetTrimIsoFlags: false, bSetTrimTypeFlags: true, bSetLoopTypeFlags: true, bSetTrimBoxes: true))
            from valid in Products.Of(() => brep)
            select valid).BracketFail());

    private static Fin<BrepEdge> Edged(
        Brep brep, Seq<BrepVertex> vertices, Seq<int> curves, (int Curve, int Start, int End, Option<Interval> Domain, Option<double> Tolerance) edge, int at)
        => from endpoints in (Picked(vertices, edge.Start, at), Picked(vertices, edge.End, at), Picked(curves, edge.Curve, at))
               .Apply(static (BrepVertex start, BrepVertex end, int curve) => (Start: start, End: end, Curve: curve)).As()
           from bounded in Fault.Unless(edge.Domain.ForAll(static (Interval domain) => domain.IsIncreasing)
               && edge.Tolerance.ForAll(static (double value) => value is >= 0d and < double.PositiveInfinity), RhinoReason.OutOfRange, edge, at)
           let tolerance = Conversions.Unset(edge.Tolerance)
           from added in Conversions.Required(edge.Domain.Match(
               Some: (Interval domain) => brep.Edges.Add(endpoints.Start, endpoints.End, endpoints.Curve, domain, tolerance),
               None: () => brep.Edges.Add(endpoints.Start, endpoints.End, endpoints.Curve, tolerance)), at)
           select added;

    private static Fin<Seq<(BrepTrim Trim, Option<IsoStatus> Iso)>> Faced(
        Brep brep, Seq<int> surfaces, Seq<BrepVertex> vertices, Seq<BrepEdge> edges, TopologyFace face, int at)
        => from surface in Picked(surfaces, face.Surface, at)
           from added in Conversions.Required(brep.Faces.Add(surface), at)
           from trims in face.Attached(added, vertices, edges, at)
           select trims;

    internal static Fin<T> Picked<T>(Seq<T> rows, int index, int at) => rows.At(index).ToFin(Fault.Of(RhinoReason.OutOfRange, (Type: typeof(T), Index: index, rows.Count), at));
}

public sealed record EdgeChainSample(
    Point3d Point, Vector3d Tangent, Vector3d Binormal, Vector3d Isocurve, Vector3d SurfaceTangent, Vector3d Normal, Vector3d NormalCurvature,
    (Vector3d U, Vector3d V) Derivatives, (Vector3d UU, Vector3d UV, Vector3d VV) SecondDerivatives, Point2d Uv, int Face, int Edge);

public sealed record EdgeChain(Brep Brep, Seq<(int Trim, bool Reversed)> Trims) {
    public unsafe IO<EdgeChainSample> At(double normalized, EdgeTangentMode mode = EdgeTangentMode.Automatic)
        => Products.OnGeometry([Brep], IO.lift(() => Fault.Unless(normalized is >= 0d and <= 1d, RhinoReason.OutOfRange, normalized)
            .Bind(_ => Products.Each(Trims, (link, index) => Fault.Unless(link.Trim >= 0 && link.Trim < Brep.Trims.Count && Brep.Trims[link.Trim].Edge is not null,
                    RhinoReason.OutOfRange, link.Trim, index)
                .Map(_ => new rhino_edge_link { trim = link.Trim, reversed = link.Reversed })))
            .Bind(links => Native.Value<rhino_edge_tangents>((Trims.Count, normalized, mode), tangents => {
                fixed (rhino_edge_link* first = links.AsSpan()) {
                    return ModelingNative.rhino_edge_chain_read(
                        (void*)Interop.NativeGeometryConstPointer(Brep), first, (nuint)links.Count, normalized, (rhino_tangent_direction)mode, tangents);
                }
            }, Brep))
            .Map(static sample => new EdgeChainSample(
                sample.point, sample.tangent, sample.binormal, sample.isocurve, sample.surface_tangent, sample.normal, sample.normal_curvature,
                (sample.du, sample.dv), (sample.duu, sample.duv, sample.dvv), new Point2d(sample.uv.X, sample.uv.Y), sample.face, sample.edge))));
}
