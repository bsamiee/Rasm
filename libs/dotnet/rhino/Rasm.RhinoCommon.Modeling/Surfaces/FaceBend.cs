using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Modeling.Surfaces;

// --- [MODELS] --------------------------------------------------------------------------

public readonly union BendTarget(Curve, Surface);

public closed record FaceBendConstraint {

    // --- [CASES]

    public sealed record Trim(int Index, BendTarget Target) : FaceBendConstraint;

    public sealed record Boundary(IsoStatus Side, BendTarget Target) : FaceBendConstraint;

    public sealed record Point(Point2d At, Point3d Target) : FaceBendConstraint;

    public sealed record Singularity(IsoStatus Side, Point3d Target) : FaceBendConstraint;

    public sealed record Closed(IsoStatus Side) : FaceBendConstraint;

    public sealed record Seam(IsoStatus Side) : FaceBendConstraint;

    // --- [LOWERING]

    internal (rhino_bend_constraint Row, Option<GeometryBase> Target) Lowered
        => this switch {
            Trim { Index: var trim, Target: var target } => target switch {
                Curve curve => (new() { kind = rhino_bend_constraint_kind.trim_curve, trim_or_side = trim }, curve),
                Surface surface => (new() { kind = rhino_bend_constraint_kind.trim_surface, trim_or_side = trim }, surface),
            },
            Boundary { Side: var side, Target: var target } => target switch {
                Curve curve => (new() { kind = rhino_bend_constraint_kind.side_curve, trim_or_side = (int)side }, curve),
                Surface surface => (new() { kind = rhino_bend_constraint_kind.side_surface, trim_or_side = (int)side }, surface),
            },
            Point { At: var at, Target: var target } => (new() { kind = rhino_bend_constraint_kind.point, uv = new Vector2d(at.X, at.Y), point = target }, None),
            Singularity { Side: var side, Target: var target } => (new() { kind = rhino_bend_constraint_kind.singular_side, trim_or_side = (int)side, point = target }, None),
            Closed { Side: var side } => (new() { kind = rhino_bend_constraint_kind.closed_side, trim_or_side = (int)side }, None),
            Seam { Side: var side } => (new() { kind = rhino_bend_constraint_kind.seam, trim_or_side = (int)side }, None),
        };
}

public sealed record FaceBend(params Seq<FaceBendConstraint> Constraints) : IOperation<BrepFace, Shapes<NurbsSurface>> {
    public Option<NodaTime.Duration> TimeLimit { get; init; }

    public unsafe IO<Shapes<NurbsSurface>> Run(Conditions conditions, BrepFace face)
        => IO.lift(() => Constraints.Map(static constraint => constraint.Lowered).Strict()).Bind(lowered =>
            Calls.OnGeometry([face.Brep, .. lowered.Choose(static row => row.Target)], IO.lift(() => Native.Geometry<NurbsSurface>(this, made => {
                rhino_bend_constraint[] rows = [.. lowered.Map(static row => row.Row with { geometry = (void*)row.Target.Map(Interop.NativeGeometryConstPointer).IfNone(nint.Zero) })];
                fixed (rhino_bend_constraint* first = rows) {
                    rhino_brep_edit edit = new() {
                        kind = rhino_brep_edit_kind.bend_face,
                        data = new() {
                            bend = new() {
                                constraints = first,
                                constraint_count = (nuint)rows.Length,
                                tolerance = conditions.Tolerances.Absolute,
                                seconds = TimeLimit.Map(static limit => limit.TotalSeconds).IfNone(0d),
                                face = face.FaceIndex,
                            },
                        },
                    };
                    return ModelingNative.rhino_brep_edit_apply((void*)Interop.NativeGeometryConstPointer(face.Brep), &edit, (void**)made, complete: null);
                }
            }, face.Brep, lowered)))).Map(static surface => new Shapes<NurbsSurface>(surface));
}
