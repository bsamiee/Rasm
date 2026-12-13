using Rasm.Geometry;
using Rasm.RhinoCommon.Document.Units;
using Rhino;

namespace Rasm.RhinoCommon.Modeling;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ScalarFields {

    // --- [LEAVES]

    public static Fin<ScalarField.Moved> Solid(Box box)
        => from valid in Fault.Unless(box.IsValid, RhinoReason.Invalid, box)
           from extent in Bounds.Validated(new(box.X.Min, box.Y.Min, box.Z.Min), new(box.X.Max, box.Y.Max, box.Z.Max))
           from map in Transform.PlaneToPlane(Plane.WorldXY, box.Plane).ToAffine()
           from moved in ScalarField.Moved.Of(new ScalarField.Box(extent), map, RhinoMath.ZeroTolerance)
           select moved;

    public static Fin<ScalarField> Distance(GeometryBase source)
        => source.GetBoundingBox(accurate: true).ToBounds().Map(ScalarField (bounds) => new ScalarField.Measured(point => Unsigned(source, point.ToPoint3d()), bounds));

    public static Fin<ScalarField> Signed(Tolerances tolerances, Interior region)
        => region.Switch<Option<GeometryBase>>(solid: static solid => solid.Brep, closed: static closed => closed.Mesh, planar: static _ => None)
            .Traverse(static held => held.GetBoundingBox(accurate: true).ToBounds()).As().Map(ScalarField (bounds) => new ScalarField.Measured(
            point => region.Contains(tolerances, point.ToPoint3d()) switch {
                PointContainment.Inside => -Unsigned(region, point.ToPoint3d()),
                PointContainment.Coincident => 0d,
                PointContainment.Outside => Unsigned(region, point.ToPoint3d()),
                PointContainment.Unset => double.NaN,
            },
            bounds));

    private static double Unsigned(Interior region, Point3d point)
        => region.Switch(
            point,
            solid: static (at, solid) => Unsigned(solid.Brep, at),
            closed: static (at, closed) => Unsigned(closed.Mesh, at),
            planar: static (at, planar) => Unsigned(planar.Curve, planar.Plane.ClosestPoint(at)));

    private static double Unsigned(GeometryBase source, Point3d point)
        => Proximity.Nearest(source, point, None).Match(Succ: found => found.Map(at => point.DistanceTo(at.Point)).IfNone(double.NaN), Fail: static _ => double.NaN);

    // --- [MESHING]

    public static IO<Mesh> Isosurface(ScalarField field, int resolution, int rootFindingSteps, Option<BoundingBox> box = default)
        => from grid in IO.lift(() =>
            from sized in Fault.Unless(resolution > 0 && resolution < int.MaxValue - 2 && rootFindingSteps > 0, RhinoReason.OutOfRange, (resolution, rootFindingSteps))
            from found in Conversions.Required(box.Map(given => (Box: given, Resolution: resolution))
                | field.Bounds.Bind(bounds => bounds.Inflated(bounds.ToBoundingBox().Diagonal.MinimumCoordinate / resolution).ToOption()).Map(inflated => (Box: inflated.ToBoundingBox(), Resolution: resolution + 2)))
            from valid in Fault.Unless(found.Box.IsValid && found.Box.IsDegenerate(0d) is 0, RhinoReason.Invalid, found.Box)
            select found)
           from rejected in IO.lift(static () => Atom(0d))
           from meshed in IO.lift(() => Mesh.CreateFromIsosurface(point => {
               double distance = field.Distance(point.ToVector3D());
               return double.IsFinite(distance) ? distance : rejected.Swap(_ => distance);
           }, grid.Box, grid.Resolution, rootFindingSteps))
           let sample = rejected.Value
           from mesh in double.IsFinite(sample)
               ? Products.Of(() => meshed)
               : IO.lift(() => meshed?.Dispose()) >> IO.fail<Mesh>(Fault.Of(RhinoReason.Invalid, sample))
           select mesh;
}
