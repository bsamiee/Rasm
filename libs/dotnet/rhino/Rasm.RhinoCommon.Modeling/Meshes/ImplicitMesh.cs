using Rasm.Geometry.Fields;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Intersections;
using Rasm.RhinoCommon.Modeling.Placement;
using Rasm.RhinoCommon.Modeling.Solids;
using Rhino;

namespace Rasm.RhinoCommon.Modeling.Meshes;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ImplicitMesh(int Resolution) : IOperation<ScalarField, Shapes<Mesh>> {
    public double Level { get; init; }

    public int RootSteps { get; init; } = 4;

    public Option<BoundingBox> Within { get; init; }

    public IO<Shapes<Mesh>> Run(Conditions conditions, ScalarField field)
        => (from grid in IO.lift(() => Gridded(field))
            let positioned = Transform.Translation(grid.Origin - Point3d.Origin) * Transform.Scale(Point3d.Origin, grid.Cell)
            from token in cancelToken
            from made in Scopes.Captured(() => {
                Atom<Option<(Point3d Point, double Distance)>> rejected = Atom(Option<(Point3d Point, double Distance)>.None);
                Mesh? meshed = Mesh.CreateFromIsosurface(point => {
                    Point3d world = positioned * point;
                    double distance = token.IsCancellationRequested ? 0d : (field.Distance(world.ToVector3D()) - Level) / grid.Cell;
                    return double.IsFinite(distance) ? distance : ignore(rejected.Swap(prior => prior | Some((Point: world, Distance: distance)))).Return(0d);
                }, grid.Box, grid.Resolution, RootSteps);
                return (Mesh: meshed, Rejected: rejected.Value);
            }, static result => [result.Mesh])
            from accepted in IO.lift(token.IsCancellationRequested ? Errors.Cancelled : Fault.Unless(made.Rejected.IsNone, RhinoReason.Invalid, made.Rejected))
            from mesh in Calls.Of(() => made.Mesh)
            from precise in IO.lift(() => mesh.Vertices.UseDoublePrecisionVertices = true)
            from moved in Calls.Accepted(() => mesh.Transform(positioned))
            select new Shapes<Mesh>(mesh)).BracketFail();

    private Fin<(Point3d Origin, BoundingBox Box, double Cell, int Resolution)> Gridded(ScalarField field)
        => from sized in Fault.Unless(Resolution is > 0 and < int.MaxValue - 2 && RootSteps > 0, RhinoReason.OutOfRange, (Resolution, RootSteps))
           from level in Fault.Ensure(Level, RhinoMath.IsValidDouble, RhinoReason.OutOfRange)
           from found in Within.Match(
               Some: given => (Box: given, Resolution),
               None: () => Conversions.Required(field.BoundsAt(level), subject: level)
                   .Bind(bounds => bounds.Inflated(bounds.ToBoundingBox().Diagonal.MaximumCoordinate / Resolution)
                       .MapFail(error => Fault.Contextualize(error, RhinoReason.OutOfRange, bounds)))
                   .Map(inflated => (Box: inflated.ToBoundingBox(), Resolution: Resolution + 2)))
           from valid in Fault.Unless(found.Box.IsValid && found.Box.IsDegenerate(0d) is 0, RhinoReason.Invalid, found.Box)
           let cell = found.Box.Diagonal.MinimumCoordinate / found.Resolution
           let span = found.Box.Diagonal / cell
           let samples = (double.Floor(span.X) + 1d) * (double.Floor(span.Y) + 1d) * (double.Floor(span.Z) + 1d)
           from fits in Fault.Unless(samples <= System.Array.MaxLength, RhinoReason.OutOfRange, (found.Box, found.Resolution))
           select (found.Box.Min, new BoundingBox(Point3d.Origin, new Point3d(span.X, span.Y, span.Z)), cell, found.Resolution);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class GeometryFields {
    public static Fin<ScalarField.Moved> Solid(Box box)
        => from valid in Fault.Unless(box.IsValid, RhinoReason.Invalid, box)
           from extent in new BoundingBox(box.X.Min, box.Y.Min, box.Z.Min, box.X.Max, box.Y.Max, box.Z.Max).ToBounds()
           from map in Transform.PlaneToPlane(Plane.WorldXY, box.Plane).ToAffine()
           from moved in ScalarField.Moved.Of(new ScalarField.Box(extent), map, RhinoMath.ZeroTolerance).MapFail(error => Fault.Contextualize(error, RhinoReason.Invalid, box))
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
            from value in sampled(new ScalarField.Measured(point => Closest.Distance(measured, point.ToPoint3d()).IfFail(double.NaN), bounds, MinimumSlope: 1d))
            select value).Bracket();

    public static IO<T> Signed<T>(Conditions conditions, Interior region, Func<ScalarField, IO<T>> sampled)
        => (from held in region.Detached
            from bounds in IO.lift(() => (held switch {
                Interior.Solid solid => Some<GeometryBase>(solid.Brep),
                Interior.Closed closed => Some<GeometryBase>(closed.Mesh),
                Interior.Planar => Option<GeometryBase>.None,
            }).Traverse(static shape => shape.GetBoundingBox(accurate: true).ToBounds()).As())
            from value in sampled(new ScalarField.Measured(point => held.Distance(conditions, point.ToPoint3d()).IfFail(double.NaN), bounds, MinimumSlope: 1d))
            select value).Bracket();
}
