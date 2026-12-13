using System.Runtime.Versioning;
using Rasm.RhinoCommon.Document.Units;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Modeling.Solids;

// --- [MODELS] --------------------------------------------------------------------------

[RegularUnion(MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record FaceBendConstraint {
    public sealed record TrimCurve(int Trim, Curve Target) : FaceBendConstraint;

    public sealed record TrimSurface(int Trim, Surface Target) : FaceBendConstraint;

    public sealed record SideCurve(IsoStatus Side, Curve Target) : FaceBendConstraint;

    public sealed record SideSurface(IsoStatus Side, Surface Target) : FaceBendConstraint;

    public sealed record Point(Point2d At, Point3d Target) : FaceBendConstraint;

    public sealed record Singularity(IsoStatus Side, Point3d Target) : FaceBendConstraint;

    public sealed record Closed(IsoStatus Side) : FaceBendConstraint;

    public sealed record Seam(IsoStatus Side) : FaceBendConstraint;

    internal (rasm_rhino_bend_constraint Row, GeometryBase? Target) Lowered => Switch(
        trimCurve: static item => Constraint(rasm_rhino_bend_constraint_kind.trim_curve, item.Trim, item.Target),
        trimSurface: static item => Constraint(rasm_rhino_bend_constraint_kind.trim_surface, item.Trim, item.Target),
        sideCurve: static item => Constraint(rasm_rhino_bend_constraint_kind.side_curve, (int)item.Side, item.Target),
        sideSurface: static item => Constraint(rasm_rhino_bend_constraint_kind.side_surface, (int)item.Side, item.Target),
        point: static item => (new rasm_rhino_bend_constraint { kind = rasm_rhino_bend_constraint_kind.point, uv = new Vector2d(item.At.X, item.At.Y), point = item.Target }, null),
        singularity: static item => (new rasm_rhino_bend_constraint { kind = rasm_rhino_bend_constraint_kind.singular_side, trim_or_side = (int)item.Side, point = item.Target }, null),
        closed: static item => Constraint(rasm_rhino_bend_constraint_kind.closed_side, (int)item.Side),
        seam: static item => Constraint(rasm_rhino_bend_constraint_kind.seam, (int)item.Side));

    private static (rasm_rhino_bend_constraint, GeometryBase?) Constraint(rasm_rhino_bend_constraint_kind kind, int component, GeometryBase? target = null)
        => (new() { kind = kind, trim_or_side = component }, target);
}

public enum EdgeTangentMode { Automatic = 0, Isocurve = 1, Perpendicular = 2 }

public sealed record EdgeChainSample(Point3d Point, Vector3d Tangent, Vector3d Binormal, Vector3d Isocurve, Vector3d SurfaceTangent, Vector3d Normal, Vector3d NormalCurvature,
                                     (Vector3d U, Vector3d V) Derivatives, (Vector3d UU, Vector3d UV, Vector3d VV) SecondDerivatives, Point2d Uv, int Face, int Edge);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class BrepFaces {
    [SupportedOSPlatform("macos")]
    public static unsafe IO<NurbsSurface> Bend(Tolerances tolerances, BrepFace face, Seq<FaceBendConstraint> constraints, Option<TimeSpan> timeLimit = default)
        => from source in Native.WithGeometry([face], () => Fin.Succ((face.Brep, face.FaceIndex)))
           let lowered = constraints.Map(static constraint => constraint.Lowered).Strict()
           from surface in Native.Made<NurbsSurface>(nameof(Bend), [source.Brep, .. lowered.Select(static constraint => constraint.Target).OfType<GeometryBase>()], (_, made) => {
               rasm_rhino_bend_constraint[] rows = [.. lowered.Map(static constraint => constraint.Row with {
                geometry = constraint.Target is { } target ? (void*)Interop.NativeGeometryConstPointer(target) : null,
            })];
               fixed (rasm_rhino_bend_constraint* first = rows)
                   return NativeMethods.rasm_rhino_modeling_brep_face_bend((void*)Interop.NativeGeometryConstPointer(source.Brep), source.FaceIndex, first, (nuint)rows.Length,
                       tolerances.Absolute, timeLimit.Map(static duration => duration.TotalSeconds).IfNone(0d), (void**)made);
           })
           select surface;

    [SupportedOSPlatform("macos")]
    public static unsafe IO<EdgeChainSample> Along(Brep brep, Seq<(int Trim, bool Reversed)> chain, double normalized, EdgeTangentMode mode)
        => Native.WithGeometry([brep], () => {
            rasm_rhino_edge_link[] rows = [.. chain.Map(static link => new rasm_rhino_edge_link { trim = link.Trim, reversed = link.Reversed })];
            fixed (rasm_rhino_edge_link* first = rows) {
                rasm_rhino_edge_tangents result = default;
                rasm_rhino_status status = NativeMethods.rasm_rhino_modeling_edge_chain_read((void*)Interop.NativeGeometryConstPointer(brep), first, (nuint)rows.Length,
                    normalized, (rasm_rhino_edge_tangent_mode)mode, &result);
                return status.ToFin(normalized, result).Map(static sample => new EdgeChainSample(sample.point, sample.tangent, sample.binormal, sample.isocurve, sample.surface_tangent,
                    sample.normal, sample.normal_curvature, (sample.du, sample.dv), (sample.duu, sample.duv, sample.dvv), new Point2d(sample.uv.X, sample.uv.Y), sample.face, sample.edge));
            }
        });
}
