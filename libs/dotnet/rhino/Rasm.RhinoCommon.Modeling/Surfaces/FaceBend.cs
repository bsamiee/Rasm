using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Modeling.Surfaces;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly union FaceBendConstraint(
    (int Trim, Curve Target), (int Trim, Surface Target), (IsoStatus Side, Curve Target), (IsoStatus Side, Surface Target),
    (Point2d At, Point3d Target), (IsoStatus Side, Point3d Target), (IsoStatus Side, bool SeamFromEnds)) {
    internal Fin<(rhino_bend_constraint Row, Option<GeometryBase> Target)> Lowered(int index) {
        static (rhino_bend_constraint, Option<GeometryBase>) Match(rhino_bend_constraint_kind kind, int at, GeometryBase? target = null)
            => (new() { kind = kind, trim_or_side = at }, Optional(target));

        static Surface Own(Surface surface) => surface is BrepFace face ? face.UnderlyingSurface() : surface;

        return this switch {
            ValueTuple<int, Curve>(var trim, var curve) => Match(rhino_bend_constraint_kind.trim_curve, trim, curve),
            ValueTuple<int, Surface>(var trim, var surface) => Match(rhino_bend_constraint_kind.trim_surface, trim, Own(surface)),
            ValueTuple<IsoStatus, Curve>(var side, var curve) => Match(rhino_bend_constraint_kind.side_curve, (int)side, curve),
            ValueTuple<IsoStatus, Surface>(var side, var surface) => Match(rhino_bend_constraint_kind.side_surface, (int)side, Own(surface)),
            ValueTuple<Point2d, Point3d>(var at, var target) =>
                (new rhino_bend_constraint { kind = rhino_bend_constraint_kind.point, uv = new Vector2d(at.X, at.Y), point = target }, Option<GeometryBase>.None),
            ValueTuple<IsoStatus, Point3d>(var side, var target) =>
                (new rhino_bend_constraint { kind = rhino_bend_constraint_kind.singular_side, trim_or_side = (int)side, point = target }, Option<GeometryBase>.None),
            ValueTuple<IsoStatus, bool>(var side, var seam) => Match(seam ? rhino_bend_constraint_kind.seam : rhino_bend_constraint_kind.closed_side, (int)side),
            null => Fault.Of(RhinoReason.Missing, nameof(FaceBendConstraint), index),
        };
    }
}

public sealed record FaceBend(params Seq<FaceBendConstraint> Constraints) : ISingleOperation<BrepFace, NurbsSurface> {
    public Option<NodaTime.Duration> TimeLimit { get; init; }

    public unsafe IO<NurbsSurface> Run(Conditions conditions, BrepFace face)
        => from token in cancelToken
           from lowered in IO.lift(() => Calls.Each(Constraints, static (constraint, index) => constraint.Lowered(index)))
           from bent in Operations.Abandonable((Seq<GeometryBase>(face.Brep) + lowered.Choose(static row => row.Target)).Strict(), held => IO.lift(() => Native.Cancelable(cancellation =>
               Operations.Refusing(refused => Native.Geometry<NurbsSurface>(this, made => {
                   rhino_bend_constraint[] rows = [.. lowered.Map((row, index) => row.Target.IsNone ? row.Row : row.Row with {
                       geometry = (ON_Geometry*)Interop.NativeGeometryConstPointer(held[1 + lowered.Take(index).Count(static prior => prior.Target.IsSome)]),
                   })];
                   fixed (rhino_bend_constraint* first = rows) {
                       rhino_face_bend bend = new() {
                           constraints = first,
                           constraint_count = (nuint)rows.Length,
                           tolerance = conditions.Tolerances.Absolute,
                           seconds = TimeLimit.Map(static limit => limit.TotalSeconds).IfNone(0d),
                           cancellation = cancellation,
                           face = face.FaceIndex,
                       };
                       return ModelingNative.rhino_brep_face_bend((ON_Geometry*)Interop.NativeGeometryConstPointer(held[0]), &bend, (ON_Geometry**)made, refused);
                   }
               }, held)), token).BindFail(error => token.IsCancellationRequested ? Errors.Cancelled : error)))
           select bent;
}
