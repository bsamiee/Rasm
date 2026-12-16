using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Modeling.Solids;

// --- [TYPES] ---------------------------------------------------------------------------

public enum EdgeTangentMode { Automatic = 0, Isocurve = 1, Perpendicular = 2 }

// --- [MODELS] --------------------------------------------------------------------------

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record TopologyTrim {
    public sealed record Along(int Edge, bool Rev3d, Curve Curve, Option<IsoStatus> Iso) : TopologyTrim;

    public sealed record Singular(int Vertex, Curve Curve, IsoStatus Iso) : TopologyTrim;
}

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record TopologyFace {
    public abstract int Surface { get; init; }

    public sealed record Trimmed(int Surface, bool Reversed, IterableNE<(BrepLoopType Type, IterableNE<TopologyTrim> Trims)> Loops) : TopologyFace;

    public sealed record Planar(int Surface, IterableNE<(BrepLoopType Type, IterableNE<Curve> Boundary)> Loops) : TopologyFace;
}

public sealed record BrepTopology(
    Seq<Surface> Surfaces, Seq<Curve> Curves, Seq<(Point3d Point, Option<double> Tolerance)> Vertices,
    Seq<(int Curve, int Start, int End, Option<Interval> Domain, Option<double> Tolerance)> Edges, Seq<TopologyFace> Faces) {
    public IO<Brep> ToBrep()
        => (from brep in use(static () => new Brep())
            from trims in IO.lift(() => Declared(brep))
            from computed in IO.lift(brep.SetTrimIsoFlags)
            from assigned in IO.lift(() => trims.Iter(static held => held.Iso.Iter(iso => held.Trim.IsoStatus = iso)))
            from flagged in IO.lift(() => brep.SetTolerancesBoxesAndFlags(
                bLazy: true, bSetVertexTolerances: true, bSetEdgeTolerances: true, bSetTrimTolerances: true,
                bSetTrimIsoFlags: false, bSetTrimTypeFlags: true, bSetLoopTypeFlags: true, bSetTrimBoxes: true))
            from valid in IO.lift(() => brep.IsValidTopology(out string log) ? Fin.Succ(brep) : Fault.Of(RhinoReason.Invalid, nameof(BrepTopology), inner: Error.New(log)))
            select valid).BracketFail();

    private Fin<Seq<(BrepTrim Trim, Option<IsoStatus> Iso)>> Declared(Brep brep)
        => from surfaces in Products.Each(Surfaces, (surface, at) => Conversions.Required(Conversions.Present(brep.AddSurface(surface)), at))
           from curves in Products.Each(Curves, (curve, at) => Conversions.Required(Conversions.Present(brep.AddEdgeCurve(curve)), at))
           from vertices in Products.Each(Vertices, (vertex, at) => Conversions.Required(brep.Vertices.Add(vertex.Point, Conversions.Unset(vertex.Tolerance)), at))
           from edges in Products.Each(Edges, (edge, at) =>
               (Picked(vertices, edge.Start, at), Picked(vertices, edge.End, at), Picked(curves, edge.Curve, at))
                   .Apply((start, end, curve) => Conversions.Required(edge.Domain
                       .Map(domain => brep.Edges.Add(start, end, curve, domain, Conversions.Unset(edge.Tolerance)))
                       .IfNone(() => brep.Edges.Add(start, end, curve, Conversions.Unset(edge.Tolerance))), at))
                   .As()
                   .Flatten())
           from trims in Products.Each(Faces, (face, at) =>
               from surface in Picked(surfaces, face.Surface, at)
               from added in Conversions.Required(brep.Faces.Add(surface), at)
               from declared in Faced(added, vertices, edges, at, face)
               select declared)
           select trims.Flatten();

    private static Fin<Seq<(BrepTrim Trim, Option<IsoStatus> Iso)>> Faced(BrepFace added, Seq<BrepVertex> vertices, Seq<BrepEdge> edges, int at, TopologyFace face)
        => face switch {
            TopologyFace.Trimmed { Reversed: var reversed, Loops: var loops } =>
                from oriented in Try.lift(() => added.OrientationIsReversed = reversed).Run()
                from trims in Products.Each(toSeq(loops), (loop, _) => Conversions.Required(added.Brep.Loops.Add(loop.Type, added), at)
                    .Bind(held => Products.Each(toSeq(loop.Trims), (trim, _) => Trimmed(held, vertices, edges, at, trim))))
                select trims.Flatten(),
            TopologyFace.Planar { Loops: var loops } => Products.Each(toSeq(loops), (loop, _) =>
                    Conversions.Required(added.Brep.Loops.AddPlanarFaceLoop(added.FaceIndex, loop.Type, loop.Boundary), at, loop.Type))
                .Map(static _ => Seq<(BrepTrim Trim, Option<IsoStatus> Iso)>()),
        };

    private static Fin<(BrepTrim Trim, Option<IsoStatus> Iso)> Trimmed(BrepLoop loop, Seq<BrepVertex> vertices, Seq<BrepEdge> edges, int at, TopologyTrim trim)
        => trim switch {
            TopologyTrim.Along along =>
                from edge in Picked(edges, along.Edge, at)
                from curve in Conversions.Required(Conversions.Present(loop.Brep.AddTrimCurve(along.Curve)), at)
                from added in Conversions.Required(loop.Brep.Trims.Add(edge, along.Rev3d, loop, curve), at)
                select (Trim: added, along.Iso),
            TopologyTrim.Singular singular =>
                from vertex in Picked(vertices, singular.Vertex, at)
                from curve in Conversions.Required(Conversions.Present(loop.Brep.AddTrimCurve(singular.Curve)), at)
                from added in Conversions.Required(loop.Brep.Trims.AddSingularTrim(vertex, loop, singular.Iso, curve), at)
                select (Trim: added, Iso: Some(singular.Iso)),
        };

    private static Fin<T> Picked<T>(Seq<T> rows, int index, int at) => rows.At(index).ToFin(Fault.Of(RhinoReason.OutOfRange, (Type: typeof(T), Index: index, rows.Count), at));
}

public sealed record EdgeChainSample(
    Point3d Point, Vector3d Tangent, Vector3d Binormal, Vector3d Isocurve, Vector3d SurfaceTangent, Vector3d Normal, Vector3d NormalCurvature,
    (Vector3d U, Vector3d V) Derivatives, (Vector3d UU, Vector3d UV, Vector3d VV) SecondDerivatives, Point2d Uv, int Face, int Edge);

public sealed record EdgeChain(Brep Brep, Seq<(int Trim, bool Reversed)> Trims) {
    public unsafe IO<EdgeChainSample> At(double normalized, EdgeTangentMode mode = EdgeTangentMode.Automatic)
        => Products.OnGeometry([Brep], IO.lift(() => Brep.Within(ComponentIndexType.BrepTrim, Trims.Map(static link => link.Trim).Strict())
            .Map(_ => Trims.Map(static link => new rasm_rhino_edge_link { trim = link.Trim, reversed = link.Reversed }).ToArray())
            .Bind(links => Native.Value<rasm_rhino_edge_tangents>((Trims.Count, normalized, mode), tangents => {
                fixed (rasm_rhino_edge_link* first = links) {
                    return ModelingNative.rasm_rhino_edge_chain_read(
                        (void*)Interop.NativeGeometryConstPointer(Brep), first, (nuint)links.Length, normalized, (rasm_rhino_tangent_direction)mode, tangents);
                }
            }, Brep))
            .Map(static sample => new EdgeChainSample(
                sample.point, sample.tangent, sample.binormal, sample.isocurve, sample.surface_tangent, sample.normal, sample.normal_curvature,
                (sample.du, sample.dv), (sample.duu, sample.duv, sample.dvv), new Point2d(sample.uv.X, sample.uv.Y), sample.face, sample.edge))));
}
