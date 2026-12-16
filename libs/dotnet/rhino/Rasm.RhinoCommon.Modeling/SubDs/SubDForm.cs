using System.ComponentModel.DataAnnotations;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;

namespace Rasm.RhinoCommon.Modeling.SubDs;

// --- [MODELS] --------------------------------------------------------------------------

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record SubDForm : IOperation<Plane, Shapes<SubD>> {
    public sealed record Cuboid(Interval X, Interval Y, Interval Z, (int X, int Y, int Z) Faces) : SubDForm {
        public double Sharpness { get; init; } = SubDEdgeSharpness.SmoothValue;
    }

    public sealed record Spherical([property: Range(double.Epsilon, double.MaxValue)] double Radius, SphereTiling Tiling) : SubDForm {
        public SubDComponentLocation At { get; init; } = SubDComponentLocation.Surface;
    }

    public sealed record Cylindrical(
        [property: Range(double.Epsilon, double.MaxValue)] double Radius,
        Interval Height,
        [property: Range(1, int.MaxValue)] int Around,
        [property: Range(1, int.MaxValue)] int Vertical) : SubDForm {
        public SubDEndCapStyle Cap { get; init; } = SubDEndCapStyle.Quads;

        public SubDEdgeTag CapEdges { get; init; } = SubDEdgeTag.Crease;

        public SubDComponentLocation RadiusAt { get; init; } = SubDComponentLocation.Surface;
    }

    // --- [FORMS]

    public IO<Shapes<SubD>> Run(Conditions conditions, Plane frame)
        => IO.lift(this switch {
            Cuboid { X: var x, Y: var y, Z: var z, Faces: var faces, Sharpness: var sharpness } =>
                (Counted(faces.X), Counted(faces.Y), Counted(faces.Z))
                    .Apply((across, along, up) => fun(() => SubD.CreateSubDBox(new Box(frame, x, y, z), sharpness, across, along, up)))
                    .As(),
            Spherical { Radius: var radius, Tiling: var tiling, At: var at } => (Sphere: new Sphere(frame, radius), Tiling: tiling) switch {
                (var sphere, SphereTiling.Quad { Level: var level }) => Counted(level).Map(count => fun(() => SubD.CreateQuadSphere(sphere, at, count))),
                (var sphere, SphereTiling.Globe { Axial: var axial, Equatorial: var equatorial }) =>
                    (Counted(axial), Counted(equatorial)).Apply((rings, sectors) => fun(() => SubD.CreateGlobeSphere(sphere, at, rings, sectors))).As(),
                (var sphere, SphereTiling.Tri { Level: var level }) => Counted(level).Map(count => fun(() => SubD.CreateTriSphere(sphere, at, count))),
                (var sphere, SphereTiling.Icosahedron) => fun(() => SubD.CreateIcosahedron(sphere, at)),
            },
            Cylindrical { Radius: var radius, Height: var height, Around: var around, Vertical: var vertical } cylinder =>
                (Counted(around), Counted(vertical))
                    .Apply((sides, rows) => fun(() => SubD.CreateFromCylinder(
                        new Cylinder(new Circle(frame, radius)) { Height1 = height.T0, Height2 = height.T1 },
                        sides, rows, cylinder.Cap, cylinder.CapEdges, cylinder.RadiusAt)))
                    .As(),
        })
            .Bind(static make => Products.Of(make))
            .Map(static made => new Shapes<SubD>(made));

    private static Fin<uint> Counted(int count) => Fault.Unless(count >= 0, RhinoReason.OutOfRange, count).Map(_ => (uint)count);
}

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record SphereTiling {
    public sealed record Quad([property: Range(0, int.MaxValue)] int Level) : SphereTiling;

    public sealed record Globe([property: Range(1, int.MaxValue)] int Axial, [property: Range(1, int.MaxValue)] int Equatorial) : SphereTiling;

    public sealed record Tri([property: Range(0, int.MaxValue)] int Level) : SphereTiling;

    public sealed record Icosahedron : SphereTiling;
}
