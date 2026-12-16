using Rasm.Geometry;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Intersections;
using Rasm.RhinoCommon.Modeling.Placement;
using Rhino;

namespace Rasm.RhinoCommon.Modeling.Meshes;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ImplicitMesh(int Resolution) : IOperation<ScalarField, Shapes<Mesh>> {
    public int RootSteps { get; init; } = 4;

    public Option<BoundingBox> Within { get; init; }

    public IO<Shapes<Mesh>> Run(Conditions conditions, ScalarField field)
        => from grid in IO.lift(() => Gridded(field))
           from rejected in atomIO(Option<(Point3d Point, double Distance)>.None)
           from token in cancelToken
           from meshed in IO.lift(() => Mesh.CreateFromIsosurface(point => {
               double distance = token.IsCancellationRequested ? 0d : field.Distance(point.ToVector3D());
               return double.IsFinite(distance) ? distance : ignore(rejected.Swap(prior => prior | Some((Point: point, Distance: distance)))).Return(0d);
           }, grid.Box, grid.Resolution, RootSteps))
           from mesh in (token.IsCancellationRequested, rejected.Value) switch {
               (false, { IsNone: true }) => Products.Of(() => meshed),
               (var cancelled, var sample) => IO.lift(() => meshed?.Dispose()).Bind(_ =>
                   IO.fail<Mesh>(cancelled ? Errors.Cancelled : Fault.Of(RhinoReason.Invalid, sample))),
           }
           select new Shapes<Mesh>(mesh);

    private Fin<(BoundingBox Box, int Resolution)> Gridded(ScalarField field)
        => from sized in Fault.Unless(Resolution is > 0 and < int.MaxValue - 2 && RootSteps > 0, RhinoReason.OutOfRange, (Resolution, RootSteps))
           from found in Within.Match(
               Some: given => Fin.Succ((Box: given, Resolution)),
               None: () => Conversions.Required(field.Bounds.Bind(bounds => bounds.Inflated(bounds.ToBoundingBox().Diagonal.MaximumCoordinate / Resolution).ToOption())
                   .Map(inflated => (Box: inflated.ToBoundingBox(), Resolution: Resolution + 2))))
           from valid in Fault.Unless(found.Box.IsValid && found.Box.IsDegenerate(0d) is 0, RhinoReason.Invalid, found.Box)
           let span = found.Box.Diagonal
           let cell = span.MinimumCoordinate / found.Resolution
           let samples = (double.Floor(span.X / cell) + 1d) * (double.Floor(span.Y / cell) + 1d) * (double.Floor(span.Z / cell) + 1d)
           from fits in Fault.Unless(samples <= System.Array.MaxLength, RhinoReason.OutOfRange, (found.Box, found.Resolution))
           select found;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class GeometryFields {
    public static Fin<ScalarField.Moved> Solid(Box box)
        => from valid in Fault.Unless(box.IsValid, RhinoReason.Invalid, box)
           from extent in Bounds.Validated(new(box.X.Min, box.Y.Min, box.Z.Min), new(box.X.Max, box.Y.Max, box.Z.Max))
           from map in Transform.PlaneToPlane(Plane.WorldXY, box.Plane).ToAffine()
           from moved in ScalarField.Moved.Of(new ScalarField.Box(extent), map, RhinoMath.ZeroTolerance)
           select moved;

    public static IO<A> Distance<A>(GeometryBase source, Func<ScalarField, IO<A>> sampled)
        => (from measured in Products.OnGeometry([source], IO.pure(source)
                .Bind(geometry => geometry switch {
                    Extrusion { CapCount: > 0 } extrusion => Products.Acquired(Products.Of<GeometryBase>(() => extrusion.ToBrep(splitKinkyFaces: false))),
                    { IsDocumentControlled: true } => Products.Acquired(Products.Copied(geometry)),
                    _ => IO.pure(geometry),
                }))
            let box = measured.GetBoundingBox(accurate: true)
            from bounds in IO.lift(() => box.ToBounds())
            from reachable in IO.lift(() => Closest.Distance(measured, box.Center))
            from value in sampled(new ScalarField.Measured(point => Closest.Distance(measured, point.ToPoint3d()).IfFail(double.NaN), bounds, MinimumSlope: 1d))
            select value).Bracket();

    public static Fin<ScalarField> Signed(Conditions conditions, Interior region)
        => (region switch {
            Interior.Solid solid => Some<GeometryBase>(solid.Brep),
            Interior.Closed closed => Some<GeometryBase>(closed.Mesh),
            Interior.Planar => Option<GeometryBase>.None,
        })
            .Traverse(static held => held.GetBoundingBox(accurate: true).ToBounds())
            .As()
            .Map(ScalarField (bounds) => new ScalarField.Measured(point => region.Distance(conditions, point.ToPoint3d()).IfFail(double.NaN), bounds, MinimumSlope: 1d));
}
