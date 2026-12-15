using System.ComponentModel.DataAnnotations;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;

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
    public sealed record Box(Interval X, Interval Y, Interval Z) : BrepForm;

    public sealed record Sphere([property: Range(0d, double.MaxValue, MinimumIsExclusive = true)] double Radius) : BrepForm {
        public SphereSeams Seams { get; init; } = SphereSeams.Revolved;
    }

    public sealed record Cylinder([property: Range(0d, double.MaxValue, MinimumIsExclusive = true)] double Radius, Interval Height) : BrepForm {
        public (bool Bottom, bool Top) Caps { get; init; } = (true, true);
    }

    public sealed record Cone([property: Range(0d, double.MaxValue, MinimumIsExclusive = true)] double Radius, double Height) : BrepForm {
        public bool Cap { get; init; } = true;
    }

    public sealed record Torus(
        [property: Range(0d, double.MaxValue, MinimumIsExclusive = true)] double Major,
        [property: Range(0d, double.MaxValue, MinimumIsExclusive = true)] double Minor) : BrepForm;

    public sealed record TrimmedPlane(Seq<Curve> Boundary) : BrepForm;

    public IO<Shapes<Brep>> Run(Conditions conditions, Plane frame)
        => Products.Of(() => this switch {
            Box { X: var x, Y: var y, Z: var z } => Brep.CreateFromBox(new Rhino.Geometry.Box(frame, x, y, z)),
            Sphere { Radius: var radius, Seams: var seams } => seams.Made(new Rhino.Geometry.Sphere(frame, radius), conditions.Tolerances.Absolute),
            Cylinder { Radius: var radius, Height: var height, Caps: var caps } =>
                Brep.CreateFromCylinder(new Rhino.Geometry.Cylinder(new Circle(frame, radius)) { Height1 = height.T0, Height2 = height.T1 }, caps.Bottom, caps.Top),
            Cone { Radius: var radius, Height: var height, Cap: var cap } => Brep.CreateFromCone(new Rhino.Geometry.Cone(frame, height, radius), cap),
            Torus { Major: var major, Minor: var minor } => Brep.CreateFromTorus(new Rhino.Geometry.Torus(frame, major, minor)),
            TrimmedPlane { Boundary: var boundary } => Brep.CreateTrimmedPlane(frame, boundary),
        }).Map(static made => new Shapes<Brep>(made));
}

public sealed record BrepConversion : IOperation<GeometryBase, Shapes<Brep>> {
    public bool SplitKinkyFaces { get; init; }

    public bool TrimMeshTriangles { get; init; } = true;

    public bool PackFaces { get; init; }

    public Option<SubDToBrepOptions.ExtraordinaryVertexProcessOption> ExtraordinaryVertices { get; init; }

    public IO<Shapes<Brep>> Run(Conditions conditions, GeometryBase subject)
        => Products.OnGeometry([subject], subject switch {
            Extrusion extrusion => Products.Of(() => extrusion.ToBrep(SplitKinkyFaces)),
            Mesh mesh => Products.Of(() => Brep.CreateFromMesh(mesh, TrimMeshTriangles)),
            SubD subd => (from options in use(static () => new SubDToBrepOptions())
                          from packed in IO.lift(() => options.PackFaces = PackFaces)
                          from processed in IO.lift(() => ExtraordinaryVertices.Iter(process => options.ExtraordinaryVertexProcess = process))
                          from made in Products.Of(() => subd.ToBrep(options))
                          select made).Bracket(),
            _ => Products.Of(() => Brep.TryConvertBrep(subject)),
        }).Map(static made => new Shapes<Brep>(made));
}

public closed record ProfileExtrusion : IOperation<Seq<Curve>, Shapes<Extrusion>> {
    public sealed record Each(Plane Plane, double Height) : ProfileExtrusion {
        public bool Cap { get; init; } = true;
    }

    public sealed record Nested(Plane Plane, double Height) : ProfileExtrusion {
        public bool Cap { get; init; } = true;
    }

    public IO<Shapes<Extrusion>> Run(Conditions conditions, Seq<Curve> profiles)
        => Products.OnGeometry(profiles.Map(static GeometryBase (profile) => profile).Strict(), this switch {
            Each { Plane: var plane, Height: var height, Cap: var cap } =>
                Products.Transfer(profiles.Map(profile => Products.Of(() => Extrusion.Create(profile, plane, height, cap))).Strict())
                    .Map(static made => new Shapes<Extrusion>(made) { Sources = made.Map(static (_, index) => Seq(index)).Strict() }),
            Nested { Plane: var plane, Height: var height, Cap: var cap } =>
                Profiled(plane, height, cap, profiles).Map(made => new Shapes<Extrusion>(made) { Sources = [toSeq(Range(0, profiles.Count))] }),
        });

    private static IO<Extrusion> Profiled(Plane plane, double height, bool cap, Seq<Curve> profiles)
        => (from outer in IO.lift(profiles.Head.ToFin(Fault.Of(RhinoReason.Mismatched, (nameof(Nested), profiles.Count))))
            from made in use(static () => new Extrusion())
            from pathed in Products.Accepted(() => made.SetPathAndUp(plane.PointAt(0d, 0d, double.Min(height, 0d)), plane.PointAt(0d, 0d, double.Max(height, 0d)), plane.YAxis))
            let flat = Transform.PlaneToPlane(plane, Plane.WorldXY)
            from bounded in use(Flattened(outer, flat)).Bind(profile => Products.Accepted(() => made.SetOuterProfile(profile, cap))).Bracket()
            from holes in Products.Each(profiles.Tail.Map(inner => use(Flattened(inner, flat)).Bind(profile => Products.Accepted(() => made.AddInnerProfile(profile))).Bracket()).Strict())
            from valid in IO.lift(() => made.IsValidWithLog(out string log) ? Fin.Succ(made) : Fault.Of(RhinoReason.Invalid, nameof(Nested), inner: Error.New(log)))
            select valid).BracketFail();

    private static IO<Curve> Flattened(Curve profile, Transform flat) => EditStage.Geometry<Curve>().Apply(profile, [Step.Transformed<Curve>(flat)]);
}

public closed record FaceExtrusion : IOperation<BrepFace, Shapes<Brep>> {
    public sealed record Along(Curve Path) : FaceExtrusion {
        public bool Cap { get; init; } = true;

        public Option<int> Loop { get; init; }
    }

    public sealed record ToPoint(Point3d Apex) : FaceExtrusion;

    public IO<Shapes<Brep>> Run(Conditions conditions, BrepFace face)
        => Products.OnGeometry([face.Brep], this switch {
            Along { Path: var path, Cap: var cap, Loop: var loop } => loop
                .Map(index => IO.lift(() => face.Brep.Within(ComponentIndexType.BrepLoop, [index]).Bind(_ => face.Brep.Loops[index] switch {
                        { Face.FaceIndex: var owner } held when owner == face.FaceIndex => Fin.Succ(held),
                    _ => Fault.Of(RhinoReason.Mismatched, (Loop: index, Face: face.FaceIndex)),
                }))
                    .Bind(held => Products.Of(() => held.CreateExtrusion(path, cap))))
                .IfNone(() => Products.Of(() => face.CreateExtrusion(path, cap))),
            ToPoint { Apex: var apex } => Products.Of(() => face.CreateExtrusionToPoint(apex))
                .Bind(static made => when(made.SolidOrientation is BrepSolidOrientation.Inward, IO.lift(made.Flip)).As().Map(_ => made)),
        }).Map(static made => new Shapes<Brep>(made));
}
