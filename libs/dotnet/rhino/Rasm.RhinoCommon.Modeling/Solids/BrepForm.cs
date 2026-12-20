using System.ComponentModel.DataAnnotations;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Surfaces;
using Rasm.Traversals;

namespace Rasm.RhinoCommon.Modeling.Solids;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class SphereSeams {
    public static readonly SphereSeams Revolved = new(static (sphere, _) => Brep.CreateFromSphere(sphere));
    public static readonly SphereSeams Quads = new(static (sphere, _) => Brep.CreateQuadSphere(sphere));
    public static readonly SphereSeams Baseball = new(static (sphere, tolerance) => Brep.CreateBaseballSphere(sphere.Center, sphere.Radius, tolerance));

    [UseDelegateFromConstructor]
    internal partial Brep? Made(Sphere sphere, double tolerance);
}

public closed record BrepForm : IOperation<Plane, Shapes<Brep>> {
    public sealed record Cuboid(Interval X, Interval Y, Interval Z) : BrepForm;

    public sealed record Spherical([property: Range(0d, double.MaxValue, MinimumIsExclusive = true)] double Radius) : BrepForm {
        public SphereSeams Seams { get; init; } = SphereSeams.Revolved;
    }

    public sealed record Cylindrical([property: Range(0d, double.MaxValue, MinimumIsExclusive = true)] double Radius, Interval Height) : BrepForm {
        public (bool Bottom, bool Top) Caps { get; init; } = (true, true);
    }

    public sealed record Conical([property: Range(0d, double.MaxValue, MinimumIsExclusive = true)] double Radius, double Height) : BrepForm {
        public bool Cap { get; init; } = true;
    }

    public sealed record Toroidal(
        [property: Range(0d, double.MaxValue, MinimumIsExclusive = true)] double Major,
        [property: Range(0d, double.MaxValue, MinimumIsExclusive = true)] double Minor) : BrepForm;

    public sealed record TrimmedPlane(Seq<Curve> Boundary) : BrepForm;

    public IO<Shapes<Brep>> Run(Conditions conditions, Plane frame)
        => Shapes<Brep>.Framed(frame, () => this switch {
            Cuboid box => Calls.Of(() => Brep.CreateFromBox(new Box(frame, box.X, box.Y, box.Z))),
            Spherical sphere => SurfaceForm.Radii(sphere.Radius)
                .Bind(_ => Calls.Of(() => sphere.Seams.Made(new Sphere(frame, sphere.Radius), conditions.Tolerances.Absolute))),
            Cylindrical cylinder => SurfaceForm.CylinderOn(frame, cylinder.Radius, cylinder.Height)
                .Bind(shape => Calls.Of(() => Brep.CreateFromCylinder(shape, cylinder.Caps.Bottom, cylinder.Caps.Top))),
            Conical cone => SurfaceForm.Radii(cone.Radius).Bind(_ => Calls.Of(() => Brep.CreateFromCone(new Cone(frame, cone.Height, cone.Radius), cone.Cap))),
            Toroidal torus => SurfaceForm.Radii(torus.Major, torus.Minor).Bind(_ => Calls.Of(() => Brep.CreateFromTorus(new Torus(frame, torus.Major, torus.Minor)))),
            TrimmedPlane { Boundary: var boundary } => Calls.OnGeometry([.. boundary], Calls.Of(() => Brep.CreateTrimmedPlane(frame, boundary))),
        });
}

public sealed record BrepConversion : IOperation<GeometryBase, Shapes<Brep>> {
    public bool SplitKinkyFaces { get; init; }

    public bool TrimMeshTriangles { get; init; } = true;

    public bool PackFaces { get; init; }

    public Option<SubDToBrepOptions.ExtraordinaryVertexProcessOption> ExtraordinaryVertices { get; init; }

    public IO<Shapes<Brep>> Run(Conditions conditions, GeometryBase subject) => Converted(subject).Map(static made => new Shapes<Brep>(made));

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

public sealed record ProfileExtrusion(Plane Plane, double Height) : IOperation<Seq<Curve>, Shapes<Extrusion>> {
    public bool Cap { get; init; } = true;

    public bool Nested { get; init; }

    public IO<Shapes<Extrusion>> Run(Conditions conditions, Seq<Curve> profiles)
        => Calls.OnGeometry([.. profiles], (Nested, profiles) switch {
            (false, _) => Shapes<Extrusion>.Converted(profiles, profile => Extrusion.Create(profile, Plane, Height, Cap), minimum: 0),
            (true, []) => IO.fail<Shapes<Extrusion>>(Fault.Of(RhinoReason.Mismatched, (nameof(Nested), profiles.Count))),
            (true, _) =>
                (from made in use(static () => new Extrusion())
                 from pathed in Calls.Accepted(() => made.SetPathAndUp(Plane.PointAt(0d, 0d, double.Min(Height, 0d)), Plane.PointAt(0d, 0d, double.Max(Height, 0d)), Plane.YAxis))
                 let flat = Step.Transformed<Curve>(Transform.PlaneToPlane(Plane, Plane.WorldXY))
                 from loops in profiles.Map(static (profile, index) => (Profile: profile, Index: index))
                     .FoldM(unit, (_, loop) => Profiled(made, flat, loop.Profile, loop.Index))
                 from valid in Calls.Of(() => made)
                 select new Shapes<Extrusion>(valid) { Sources = [toSeq(Range(0, profiles.Count))] }).BracketFail(),
        });

    private IO<Unit> Profiled(Extrusion made, Step<Curve> flat, Curve profile, int index)
        => Scopes.Retained(profile, EditStage.Geometry<Curve>().Apply(profile, [flat]))
            .Bind(curve => IO.lift(() => Fault.Unless(index is 0 ? made.SetOuterProfile(curve, Cap) : made.AddInnerProfile(curve), RhinoReason.Declined, nameof(Nested), index)))
            .Bracket();
}

public closed record FaceExtrusion : IOperation<BrepFace, Shapes<Brep>> {
    public sealed record Along(Curve Path) : FaceExtrusion {
        public bool Cap { get; init; } = true;

        public Option<int> Loop { get; init; }
    }

    public sealed record ToPoint(Point3d Apex) : FaceExtrusion;

    public IO<Shapes<Brep>> Run(Conditions conditions, BrepFace face)
        => Calls.OnGeometry(this is Along along ? [face, along.Path] : [face], this switch {
            Along { Path: var path, Cap: var cap, Loop: var loop } => loop.Match(
                Some: index =>
                    from held in IO.lift(() => face.Brep.Within(ComponentIndexType.BrepLoop, [index]))
                    let boundary = face.Brep.Loops[index]
                    from belongs in IO.lift(Fault.Unless(boundary.Face.FaceIndex == face.FaceIndex, RhinoReason.Mismatched, (Loop: index, Face: face.FaceIndex)))
                    from made in Calls.Of(() => boundary.CreateExtrusion(path, cap))
                    select made,
                None: () => Calls.Of(() => face.CreateExtrusion(path, cap))),
            ToPoint { Apex: var apex } => Calls.Of(() => face.CreateExtrusionToPoint(apex)),
        }).Bind(BrepEdit.Outward).Map(static made => new Shapes<Brep>(made));
}
