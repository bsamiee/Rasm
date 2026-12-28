using Rasm.Geometry;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Intersections;
using Rasm.RhinoCommon.Modeling.Placement;
using Rasm.RhinoCommon.Modeling.Solids;
using Rhino;

namespace Rasm.RhinoCommon.Modeling.Analysis;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class GeometryFields {
    public static Fin<ScalarField.Transformed> Solid(Box box)
        => from valid in Fault.Unless(box.IsValid, RhinoReason.Invalid, box)
           from extent in new BoundingBox(box.X.Min, box.Y.Min, box.Z.Min, box.X.Max, box.Y.Max, box.Z.Max).ToBounds()
           from map in Transform.PlaneToPlane(Plane.WorldXY, box.Plane).ToAffine()
           from moved in ScalarField.Transformed.Validated(new ScalarField.Box(extent), map, RhinoMath.ZeroTolerance).MapFail(error => Fault.Contextualize(error, RhinoReason.Invalid, box))
           select moved;

    public static IO<T> Distance<T>(GeometryBase source, Func<ScalarField, IO<T>> sampled)
        => (from measured in Calls.OnGeometry([source], IO.pure(source)
                .Bind(geometry => geometry switch {
                    Extrusion { CapCount: > 0 } => BrepConversion.Scoped(geometry).Map(static GeometryBase (brep) => brep),
                    { IsDocumentControlled: true } => Scopes.Acquired(Calls.Copied(geometry)),
                    _ => IO.pure(geometry),
                }))
            let box = measured.GetBoundingBox(accurate: true)
            from bounds in IO.lift(() => box.ToBounds())
            from reachable in IO.lift(() => Closest.Distance(measured, box.Center))
            from value in sampled(new ScalarField.Function(point => Closest.Distance(measured, point.ToPoint3d()).IfFail(double.NaN), bounds, MinimumSlope: 1d))
            select value).Bracket();

    public static IO<T> Signed<T>(Conditions conditions, Interior region, Func<ScalarField, IO<T>> sampled)
        => (from held in region.Detached
            from bounds in IO.lift(() => (held switch {
                Interior.Solid solid => Some<GeometryBase>(solid.Brep),
                Interior.Closed closed => Some<GeometryBase>(closed.Mesh),
                Interior.Planar => Option<GeometryBase>.None,
            }).Traverse(static shape => shape.GetBoundingBox(accurate: true).ToBounds()).As())
            from value in sampled(new ScalarField.Function(point => held.Distance(conditions, point.ToPoint3d()).IfFail(double.NaN), bounds, MinimumSlope: 1d))
            select value).Bracket();
}
