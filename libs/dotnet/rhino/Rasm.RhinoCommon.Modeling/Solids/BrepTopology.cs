using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.DocObjects;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Modeling.Solids;

// --- [TYPES] ---------------------------------------------------------------------------

public enum EdgeTangentMode {
    Automatic = (int)rhino_tangent_direction.automatic,
    Isocurve = (int)rhino_tangent_direction.isocurve,
    Perpendicular = (int)rhino_tangent_direction.perpendicular,
}

// --- [MODELS] --------------------------------------------------------------------------

public closed record TopologyTrim(Curve Curve) {
    public sealed record Along(int Edge, bool Rev3d, Curve Curve, Option<IsoStatus> Iso) : TopologyTrim(Curve);

    public sealed record Singular(int Vertex, Curve Curve, IsoStatus Iso) : TopologyTrim(Curve);

    internal Fin<(BrepTrim Trim, Option<IsoStatus> Iso)> Attached(BrepLoop loop, Seq<BrepVertex> vertices, Seq<BrepEdge> edges, int at)
        => Conversions.Required(Conversions.Present(loop.Brep.AddTrimCurve(Curve)), at).Bind(index => this switch {
            Along along => BrepTopology.Picked(edges, along.Edge, at, ComponentIndexType.BrepEdge)
                .Bind(edge => Conversions.Required(loop.Brep.Trims.Add(edge, along.Rev3d, loop, index), at))
                .Map(value => (Trim: value, along.Iso)),
            Singular singular => BrepTopology.Picked(vertices, singular.Vertex, at, ComponentIndexType.BrepVertex)
                .Bind(vertex => Conversions.Required(loop.Brep.Trims.AddSingularTrim(vertex, loop, singular.Iso, index), at))
                .Map(value => (Trim: value, Iso: Some(singular.Iso))),
        });
}

public closed record TopologyFace(int Surface) {
    public sealed record Trimmed(int Surface, bool Reversed, IterableNE<(BrepLoopType Type, IterableNE<TopologyTrim> Trims)> Loops) : TopologyFace(Surface);

    public sealed record Planar(int Surface, IterableNE<(BrepLoopType Type, IterableNE<Curve> Boundary)> Loops) : TopologyFace(Surface);

    internal Fin<Seq<(BrepTrim Trim, Option<IsoStatus> Iso)>> Added(Brep brep, Seq<int> surfaces, Seq<BrepVertex> vertices, Seq<BrepEdge> edges, int at)
        => from surface in BrepTopology.Picked(surfaces, Surface, at, ObjectType.Surface)
           from added in Conversions.Required(brep.Faces.Add(surface), at)
           from trims in Attached(added, vertices, edges, at)
           select trims;

    internal Fin<Seq<(BrepTrim Trim, Option<IsoStatus> Iso)>> Attached(BrepFace face, Seq<BrepVertex> vertices, Seq<BrepEdge> edges, int at)
        => this switch {
            Trimmed trimmed =>
                from oriented in Try.lift(() => face.OrientationIsReversed = trimmed.Reversed).Run()
                from loops in Calls.Each(toSeq(trimmed.Loops), (loop, _) =>
                    Conversions.Required(face.Brep.Loops.Add(loop.Type, face), at)
                        .Bind(added => Calls.Each(toSeq(loop.Trims), (trim, _) => trim.Attached(added, vertices, edges, at))))
                select loops.Flatten(),
            Planar planar => Calls.Each(toSeq(planar.Loops), (loop, _) =>
                    Conversions.Required(face.Brep.Loops.AddPlanarFaceLoop(face.FaceIndex, loop.Type, loop.Boundary), at, loop.Type))
                .Map(static _ => Seq<(BrepTrim Trim, Option<IsoStatus> Iso)>()),
        };
}

public sealed record BrepTopology(
    Seq<Surface> Surfaces, Seq<Curve> Curves, Seq<(Point3d Point, Option<double> Tolerance)> Vertices,
    Seq<(int Curve, int Start, int End, Option<Interval> Domain, Option<double> Tolerance)> Edges, Seq<TopologyFace> Faces) {
    public IO<Brep> ToBrep()
        => Calls.OnGeometry([.. Surfaces, .. Curves, .. Faces.Bind(static face => face switch {
            TopologyFace.Trimmed trimmed => toSeq(trimmed.Loops).Bind(static loop => toSeq(loop.Trims).Map(static trim => trim.Curve)),
            TopologyFace.Planar planar => toSeq(planar.Loops).Bind(static loop => toSeq(loop.Boundary)),
        })], (from brep in use(static () => new Brep())
              from surfaces in IO.lift(() => Calls.Each(Surfaces, (surface, at) => Conversions.Required(Conversions.Present(brep.AddSurface(surface)), at)))
              from curves in IO.lift(() => Calls.Each(Curves, (curve, at) => Conversions.Required(Conversions.Present(brep.AddEdgeCurve(curve)), at)))
              from vertices in IO.lift(() => Calls.Each(Vertices, (vertex, at) =>
                  Fault.Unless(vertex.Tolerance.ForAll(static value => value is >= 0d and < double.PositiveInfinity), RhinoReason.OutOfRange, vertex.Tolerance, at)
                      .Bind(_ => Conversions.Required(brep.Vertices.Add(vertex.Point, Conversions.Unset(vertex.Tolerance)), at))))
              from edges in IO.lift(() => Calls.Each(Edges, (edge, at) => Edge(brep, vertices, curves, edge, at)))
              from faces in IO.lift(() => Calls.Each(Faces, (face, at) => face.Added(brep, surfaces, vertices, edges, at)))
              from computed in IO.lift(brep.SetTrimIsoFlags)
              from assigned in IO.lift(() => faces.Flatten().Iter(static held => held.Iso.Iter(iso => held.Trim.IsoStatus = iso)))
              from flagged in IO.lift(() => brep.SetTolerancesBoxesAndFlags(
                  bLazy: true, bSetVertexTolerances: true, bSetEdgeTolerances: true, bSetTrimTolerances: true,
                  bSetTrimIsoFlags: false, bSetTrimTypeFlags: true, bSetLoopTypeFlags: true, bSetTrimBoxes: true))
              from valid in Calls.Of(() => brep)
              select valid).BracketFail());

    private Fin<BrepEdge> Edge(
        Brep brep, Seq<BrepVertex> vertices, Seq<int> curves, (int Curve, int Start, int End, Option<Interval> Domain, Option<double> Tolerance) edge, int at)
        => from endpoints in (Picked(vertices, edge.Start, at, ComponentIndexType.BrepVertex), Picked(vertices, edge.End, at, ComponentIndexType.BrepVertex),
                   Picked(curves, edge.Curve, at, ObjectType.Curve))
               .Apply(static (start, end, curve) => (Start: start, End: end, Curve: curve)).As()
           from bounded in Fault.Unless(edge.Domain.ForAll(domain => domain.IsIncreasing && Curves[edge.Curve].Domain.IncludesInterval(domain))
               && edge.Tolerance.ForAll(static value => value is >= 0d and < double.PositiveInfinity), RhinoReason.OutOfRange, edge, at)
           from added in Conversions.Required(brep.Edges.Add(
               endpoints.Start, endpoints.End, endpoints.Curve, Conversions.Unset(edge.Domain), Conversions.Unset(edge.Tolerance)), at)
           select added;

    internal static Fin<T> Picked<T, TKind>(Seq<T> rows, int index, int at, TKind kind) where TKind : struct, Enum
        => index >= 0 && index < rows.Count ? rows[index] : Fault.Of(RhinoReason.OutOfRange, (Kind: kind, Index: index, rows.Count), at);
}

public sealed record EdgeChainSample(
    Point3d Point, Vector3d Tangent, Vector3d Binormal, Vector3d Isocurve, Vector3d SurfaceTangent, Vector3d Normal, Vector3d NormalCurvature,
    (Vector3d U, Vector3d V) Derivatives, (Vector3d UU, Vector3d UV, Vector3d VV) SecondDerivatives, Point2d Uv, int Face, int Edge);

public sealed record EdgeChain(Brep Brep, Seq<(int Trim, bool Reversed)> Trims) {
    public IO<EdgeChainSample> At(double normalized, EdgeTangentMode mode = EdgeTangentMode.Automatic)
        => At([normalized], mode).Bind(static samples => IO.lift(Conversions.Required(samples.Head)));

    public unsafe IO<Seq<EdgeChainSample>> At(Seq<double> normalized, EdgeTangentMode mode = EdgeTangentMode.Automatic)
        => Calls.OnGeometry([Brep], IO.lift(() => Calls.Each(normalized, static (value, index) => Fault.Unless(value is >= 0d and <= 1d, RhinoReason.OutOfRange, value, index))
            .Bind(_ => Calls.Each(Trims, (link, index) => Fault.Unless(link.Trim >= 0 && link.Trim < Brep.Trims.Count && Brep.Trims[link.Trim].Edge is not null,
                    RhinoReason.OutOfRange, link.Trim, index)
                .Map(_ => new rhino_edge_link { trim = link.Trim, reversed = link.Reversed })))
            .Bind(links => Native.Rows<rhino_edge_tangents, EdgeChainSample>((Trims.Count, normalized.Count, mode),
                static sample => new EdgeChainSample(
                    sample.point, sample.tangent, sample.binormal, sample.isocurve, sample.surface_tangent, sample.normal, sample.normal_curvature,
                    (sample.du, sample.dv), (sample.duu, sample.duv, sample.dvv), new Point2d(sample.uv.X, sample.uv.Y), sample.face, sample.edge),
                tangents => {
                    fixed (rhino_edge_link* first = links.AsSpan())
                    fixed (double* parameters = normalized.AsSpan()) {
                        return ModelingNative.rhino_edge_chain_sample((void*)Interop.NativeGeometryConstPointer(Brep), first, (nuint)links.Count,
                            (rhino_tangent_direction)mode, parameters, (nuint)normalized.Count, *tangents);
                    }
                }, Brep))));
}
