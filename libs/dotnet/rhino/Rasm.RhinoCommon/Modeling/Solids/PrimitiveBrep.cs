using System.Collections.Generic;
using Rasm.RhinoCommon.Modeling.Surfaces;
using Rasm.RhinoCommon.Units;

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

public sealed record BrepConversion : ISingleOperation<GeometryBase, Brep> {
    public bool SplitKinkyFaces { get; init; }
    public bool TrimMeshTriangles { get; init; } = true;
    public bool PackFaces { get; init; }
    public Option<SubDToBrepOptions.ExtraordinaryVertexProcessOption> ExtraordinaryVertices { get; init; }

    public IO<Brep> Run(Conditions conditions, GeometryBase subject) => Converted(subject);
    internal static IO<Brep> Scoped(GeometryBase source) => source is Brep brep ? IO.pure(brep) : Scopes.Acquired(new BrepConversion().Converted(source));

    private IO<Brep> Converted(GeometryBase subject)
        => Calls.OnGeometry([subject], subject switch {
            Brep brep => Calls.Of(brep.DuplicateBrep),
            BrepFace face => Calls.Of(() => face.DuplicateFace(duplicateMeshes: false)),
            Extrusion extrusion => Calls.Of(() => extrusion.ToBrep(SplitKinkyFaces)),
            Surface surface => Calls.Of(surface.ToBrep),
            Mesh mesh => Calls.Of(() => Brep.CreateFromMesh(mesh, TrimMeshTriangles)),
            SubD subd => use(() => ExtraordinaryVertices.Map(process => new SubDToBrepOptions(PackFaces, process))
                    .IfNone(() => PackFaces ? SubDToBrepOptions.DefaultPacked : SubDToBrepOptions.DefaultUnpacked))
                .Bind(options => Calls.Of(() => subd.ToBrep(options)))
                .Bracket(),
            _ => Calls.Of(() => Brep.TryConvertBrep(subject)),
        });
}

[SmartEnum]
public sealed partial class BrepCombination : IOperation<Seq<Brep>, Shapes<Brep>> {
    public static readonly BrepCombination Joined = new(static (tolerances, breps) =>
        Shapes<Brep>.Mapped(() => (Brep.JoinBreps(breps, tolerances.Absolute, tolerances.Angle, out List<int[]> map), map), minimum: 1)
            .Map(joined => joined is { Values.Count: 1, Sources.IsEmpty: true } ? joined with { Sources = [toSeq(Range(0, breps.Count))] } : joined));

    public static readonly BrepCombination Appended = new(static (_, breps) => Whole(breps,
        Scopes.Transfer(static () => new Brep(), made => IO.lift(() => breps.Iter(made.Append)).Bind(_ => Calls.Of(() => made)))));

    public static readonly BrepCombination Merged = new(static (tolerances, breps) => Whole(breps, Calls.Of(() => Brep.MergeBreps(breps, tolerances.Absolute))));

    public static readonly BrepCombination Enclosed = new(static (tolerances, breps) =>
        Calls.Many(() => Brep.CreateSolid(breps, tolerances.Absolute)).Map(static solids => new Shapes<Brep>(solids)));

    [UseDelegateFromConstructor]
    internal partial IO<Shapes<Brep>> Combined(Tolerances tolerances, Seq<Brep> breps);

    public IO<Shapes<Brep>> Run(Conditions conditions, Seq<Brep> breps) => Attempt(conditions, breps).Bind(static made => made.Whole);

    public IO<Shapes<Brep>> Attempt(Conditions conditions, Seq<Brep> breps)
        => Operations.Abandonable(breps, held =>
            from sorted in held.Map(static (brep, source) => (Source: source, Item: brep))
                .Apart(conditions with { Progress = None }, static brep => IO.lift(() => Calls.Validated<Brep>(brep, nameof(BrepCombination))))
            from made in sorted.Made.IsEmpty && !sorted.Refused.IsEmpty
                ? IO.pure(new Shapes<Brep>())
                : Combined(conditions.Tolerances, sorted.Made.Map(static row => row.Made).Strict())
            select made with {
                Sources = made.Sources.Map(owners => owners.Map(owner => sorted.Made[owner].Source).Strict()).Strict(),
                Refused = sorted.Refused,
            });

    private static IO<Shapes<Brep>> Whole(Seq<Brep> breps, IO<Brep> combined)
        => combined.Map(made => new Shapes<Brep>(made) { Sources = [toSeq(Range(0, breps.Count))] });
}
