using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Modeling.Surfaces;

// --- [MODELS] --------------------------------------------------------------------------

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record FaceBendConstraint {

    // --- [CASES]

    public sealed record TrimCurve(int Trim, Curve Target) : FaceBendConstraint;

    public sealed record TrimSurface(int Trim, Surface Target) : FaceBendConstraint;

    public sealed record SideCurve(IsoStatus Side, Curve Target) : FaceBendConstraint;

    public sealed record SideSurface(IsoStatus Side, Surface Target) : FaceBendConstraint;

    public sealed record Point(Point2d At, Point3d Target) : FaceBendConstraint;

    public sealed record Singularity(IsoStatus Side, Point3d Target) : FaceBendConstraint;

    public sealed record Closed(IsoStatus Side) : FaceBendConstraint;

    public sealed record Seam(IsoStatus Side) : FaceBendConstraint;

    // --- [LOWERING]

    internal (rasm_rhino_bend_constraint Row, Option<GeometryBase> Target) Lowered
        => this switch {
            TrimCurve { Trim: var trim, Target: var target } => (new() { kind = rasm_rhino_bend_constraint_kind.trim_curve, trim_or_side = trim }, target),
            TrimSurface { Trim: var trim, Target: var target } => (new() { kind = rasm_rhino_bend_constraint_kind.trim_surface, trim_or_side = trim }, target),
            SideCurve { Side: var side, Target: var target } => (new() { kind = rasm_rhino_bend_constraint_kind.side_curve, trim_or_side = (int)side }, target),
            SideSurface { Side: var side, Target: var target } => (new() { kind = rasm_rhino_bend_constraint_kind.side_surface, trim_or_side = (int)side }, target),
            Point { At: var at, Target: var target } => (new() { kind = rasm_rhino_bend_constraint_kind.point, uv = new Vector2d(at.X, at.Y), point = target }, None),
            Singularity { Side: var side, Target: var target } => (new() { kind = rasm_rhino_bend_constraint_kind.singular_side, trim_or_side = (int)side, point = target }, None),
            Closed { Side: var side } => (new() { kind = rasm_rhino_bend_constraint_kind.closed_side, trim_or_side = (int)side }, None),
            Seam { Side: var side } => (new() { kind = rasm_rhino_bend_constraint_kind.seam, trim_or_side = (int)side }, None),
        };
}

public sealed record FaceBend(params Seq<FaceBendConstraint> Constraints) : IOperation<BrepFace, Shapes<NurbsSurface>> {
    public Option<NodaTime.Duration> TimeLimit { get; init; }

    public unsafe IO<Shapes<NurbsSurface>> Run(Conditions conditions, BrepFace face)
        => from lowered in IO.lift(() => Constraints.Map(static constraint => constraint.Lowered).Strict())
           from surface in IO.lift(() => Native.Geometry<NurbsSurface>(this, made => {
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
                   return ModelingNative.rasm_rhino_brep_edit_apply((void*)Interop.NativeGeometryConstPointer(face.Brep), &edit, (void**)made, complete: null);
               }
           }, [face.Brep, .. lowered.Choose(static row => row.Target)]))
           select new Shapes<NurbsSurface>(surface);
}
