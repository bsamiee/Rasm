using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Surfaces;

namespace Rasm.RhinoCommon.Modeling.Solids;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class SphereSeams {
    public static readonly SphereSeams Quads = new(static (sphere, _) => Brep.CreateQuadSphere(sphere));
    public static readonly SphereSeams Baseball = new(static (sphere, tolerance) => Brep.CreateBaseballSphere(Point3d.Origin, sphere.Radius, tolerance) is { } ball
        && ball.Transform(Transform.PlaneToPlane(Plane.WorldXY, sphere.EquatorialPlane)) ? ball : null);

    [UseDelegateFromConstructor]
    internal partial Brep? Made(Sphere sphere, double tolerance);
}

public sealed record PrimitiveBrep : ISingleOperation<GeometricPrimitive, Brep> {
    public Option<SphereSeams> SphereSeams { get; init; }

    public (bool Bottom, bool Top) Caps { get; init; } = (true, true);

    public IO<Brep> Run(Conditions conditions, GeometricPrimitive primitive)
        => primitive.Made(
            static flat => Scopes.Acquired(Calls.Of(() => new PlaneSurface(flat.Plane, flat.X, flat.Y))).Bind(static face => Calls.Of(face.ToBrep)).Bracket(),
            static box => Calls.Of(() => Brep.CreateFromBox(box)),
            round =>
                from covered in IO.lift(() => round.Covered(SphereSeams))
                from region in IO.lift(() => round.Region(Caps.Bottom, Caps.Top))
                from made in covered.Match(
                    Some: row => Calls.Of(() => row.Cover.Made(row.Sphere, conditions.Tolerances.Absolute)),
                    None: () => Revolved(conditions.Tolerances, region))
                select made);

    private static IO<Brep> Revolved(Tolerances tolerances, RevolvedRegion region) {
        IO<Brep> outside = Scopes.Acquired(PrimitiveSurface.Revolved(region, region.Outer, flipped: false)).Bind(side => Calls.Of(() => Brep.CreateFromRevSurface(side,
            region.Rims.Exists(static rim => rim.IsDisc && rim.Flipped), region.Rims.Exists(static rim => rim.IsDisc && !rim.Flipped)))).Bracket();
        Seq<IO<Brep>> walls = region.Sides.Tail.Map(side => Scopes.Acquired(PrimitiveSurface.Revolved(region, side.Edge, side.Flipped))
            .Bind(static surface => Calls.Of(() => Brep.CreateFromSurface(surface))).Bracket()) + region.Ends.Map(end => Ended(tolerances, region, end.Turn, end.Inner));
        return (walls.IsEmpty, region.HasCavity) switch {
            (true, _) => outside,
            (false, true) => Scopes.Transfer(outside, body => Scopes.Acquired(Scopes.Transfer(walls)).Bind(faces => IO.lift(() => faces.Iter(body.Append))).Bracket().Map(_ => body)),
            (false, false) => (from body in Scopes.Acquired(outside)
                               from faces in Scopes.Acquired(Scopes.Transfer(walls))
                               from joined in Calls.Many(() => Brep.JoinBreps(body.Cons(faces), tolerances.Absolute, tolerances.Angle))
                               from made in new Shapes<Brep>(joined).Only.Bind(BrepEdit.Outward)
                               select made).Bracket(),
        };
    }

    private static IO<Brep> Ended(Tolerances tolerances, RevolvedRegion region, double turn, Profile inner)
        => (from edges in Scopes.Acquired(Scopes.Transfer(region.Boundary(inner).Map(edge => Calls.Of(() => edge.Drawn(region.Section(turn), edge.Extent)))))
            from loops in Scopes.Acquired(Calls.Many(() => Curve.JoinCurves(edges, tolerances.Absolute)))
            from faces in Calls.Many(() => Brep.CreatePlanarBreps(loops, tolerances.Absolute))
            from face in new Shapes<Brep>(faces).Only
            select face).Bracket();
}
