using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Modeling.Surfaces;

// --- [MODELS] --------------------------------------------------------------------------

public closed record FaceBendConstraint {
    internal (rasm_rhino_bend_constraint Row, Option<GeometryBase> Target) Lowered
        => this switch {
            TrimCurve { Trim: var trim, Target: var target } => Constraint(rasm_rhino_bend_constraint_kind.trim_curve, trim, target),
            TrimSurface { Trim: var trim, Target: var target } => Constraint(rasm_rhino_bend_constraint_kind.trim_surface, trim, target),
            SideCurve { Side: var side, Target: var target } => Constraint(rasm_rhino_bend_constraint_kind.side_curve, (int)side, target),
            SideSurface { Side: var side, Target: var target } => Constraint(rasm_rhino_bend_constraint_kind.side_surface, (int)side, target),
            Point { At: var at, Target: var target } => (new rasm_rhino_bend_constraint { kind = rasm_rhino_bend_constraint_kind.point, uv = new Vector2d(at.X, at.Y), point = target }, None),
            Singularity { Side: var side, Target: var target }
                => (new rasm_rhino_bend_constraint { kind = rasm_rhino_bend_constraint_kind.singular_side, trim_or_side = (int)side, point = target }, None),
            Closed { Side: var side } => Constraint(rasm_rhino_bend_constraint_kind.closed_side, (int)side, None),
            Seam { Side: var side } => Constraint(rasm_rhino_bend_constraint_kind.seam, (int)side, None),
        };

    private static (rasm_rhino_bend_constraint Row, Option<GeometryBase> Target) Constraint(rasm_rhino_bend_constraint_kind kind, int component, Option<GeometryBase> target)
        => (new rasm_rhino_bend_constraint { kind = kind, trim_or_side = component }, target);

    public sealed record TrimCurve(int Trim, Curve Target) : FaceBendConstraint;

    public sealed record TrimSurface(int Trim, Surface Target) : FaceBendConstraint;

    public sealed record SideCurve(IsoStatus Side, Curve Target) : FaceBendConstraint;

    public sealed record SideSurface(IsoStatus Side, Surface Target) : FaceBendConstraint;

    public sealed record Point(Point2d At, Point3d Target) : FaceBendConstraint;

    public sealed record Singularity(IsoStatus Side, Point3d Target) : FaceBendConstraint;

    public sealed record Closed(IsoStatus Side) : FaceBendConstraint;

    public sealed record Seam(IsoStatus Side) : FaceBendConstraint;
}

public sealed record FaceBend(params Seq<FaceBendConstraint> Constraints) : IOperation<BrepFace, Shapes<NurbsSurface>> {
    public Option<TimeSpan> TimeLimit { get; init; }

    public unsafe IO<Shapes<NurbsSurface>> Run(Conditions conditions, BrepFace face)
        => IO.lift(() => Constraints.Map(static constraint => constraint.Lowered).Strict())
            .Bind(lowered => IO.lift(() => Native.Geometry<NurbsSurface>(nameof(FaceBend), made => {
                rasm_rhino_bend_constraint[] rows = [.. lowered.Map(static row => row.Row with { geometry = (void*)row.Target.Map(Interop.NativeGeometryConstPointer).IfNone(nint.Zero) })];
                fixed (rasm_rhino_bend_constraint* first = rows) {
                    rasm_rhino_brep_edit edit = new() {
                        kind = rasm_rhino_brep_edit_kind.bend_face,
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
                    return ModelingNative.rasm_rhino_brep_edit_apply((void*)Interop.NativeGeometryConstPointer(face.Brep), &edit, (void**)made, null);
                }
            }, [face.Brep, .. lowered.Choose(static row => row.Target)])))
            .Map(static surface => new Shapes<NurbsSurface>(surface));
}
