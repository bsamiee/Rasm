using Rasm.Geometry.Fields;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Placement;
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
