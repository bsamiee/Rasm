using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Meshes;
using Rasm.RhinoCommon.Modeling.Solids;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class RevolutionTests {
    private static readonly Interval s_half = new(0d, double.Pi);

    private static readonly double s_slant = double.Hypot(20d, 400d) / 400d * 14d;

    private static readonly double s_bore = 30d - double.Hypot(30d, 80d) / 80d * 6d;

    private static readonly Seq<(string Name, GeometricPrimitive Shape, double Volume)> s_walled = [
        ("Tapered barrel tile", new Revolution(new TruncatedCone(Plane.WorldXY, 400d, 100d, 80d)) { Angles = s_half, Wall = new(0d, 14d) },
            double.Pi / 2d * 400d * s_slant * (180d + s_slant)),
        ("Tube", new Revolution(new Cylinder(new Circle(Plane.WorldXY, 10d), 30d)) { Wall = new(-2d, 1d) }, double.Pi * (121d - 64d) * 30d),
        ("Half log, its wall thicker than its radius", new Revolution(new Cylinder(new Circle(Plane.WorldXY, 10d), 30d)) { Angles = s_half, Wall = new(-25d, 0d) },
            double.Pi / 2d * 100d * 30d),
        ("Spire with a bore that ends below its point", new Revolution(new TruncatedCone(Plane.WorldXY, 80d, 30d, 0d)) { Wall = new(-6d, 0d) },
            double.Pi / 3d * (900d * 80d - s_bore * s_bore * 80d * s_bore / 30d)),
        ("Half of that spire", new Revolution(new TruncatedCone(Plane.WorldXY, 80d, 30d, 0d)) { Angles = s_half, Wall = new(-6d, 0d) },
            double.Pi / 6d * (900d * 80d - s_bore * s_bore * 80d * s_bore / 30d)),
        ("Dome", new Revolution(new Sphere(Plane.WorldXY, 40d)) { ProfileAngles = new Interval(0d, double.Pi / 2d), Wall = new(-3d, 0d) },
            2d / 3d * double.Pi * (64_000d - 50_653d)),
        ("Segment of an orange", new Revolution(new Sphere(Plane.WorldXY, 40d)) { Angles = new(0d, 1d), Wall = new(-40d, 0d) }, 2d / 3d * 64_000d),
        ("Hollow ball", new Revolution(new Sphere(Plane.WorldXY, 40d)) { Wall = new(-3d, 0d) }, 4d / 3d * double.Pi * (64_000d - 50_653d)),
        ("Pipe bend", new Revolution(new Torus(Plane.WorldXY, 50d, 10d)) { Angles = new(0d, double.Pi / 2d), Wall = new(-2d, 0d) },
            double.Pi * (100d - 64d) * 50d * double.Pi / 2d),
    ];

    public static TheoryData<string> Walled => [.. s_walled.Map(static row => row.Name)];

    [Theory]
    [MemberData(nameof(Walled))]
    public async Task ASolidAndAMeshEncloseTheVolumeOfTheShape(string name) {
        (_, GeometricPrimitive shape, double volume) = Assert.Single(s_walled, row => row.Name == name);
        using Brep solid = await RhinoHost.RunAsync(new PrimitiveBrep().Run(ModelGrid.Model, shape));
        Assert.True(solid.IsValidWithLog(out string solidLog), solidLog);
        Assert.True(solid.IsSolid);
        using VolumeMassProperties? exact = VolumeMassProperties.Compute(solid);
        Assert.Equal(volume, Assert.IsType<VolumeMassProperties>(exact).Volume, 1e-4 * volume);

        using Mesh mesh = await RhinoHost.RunAsync(new PrimitiveMesh { Divisions = new FaceDivisions.Counts { Around = 96, Along = 48 } }.Run(ModelGrid.Model, shape));
        Assert.True(mesh.IsValidWithLog(out string meshLog), meshLog);
        Assert.True(mesh.IsClosed);
        using VolumeMassProperties? faceted = VolumeMassProperties.Compute(mesh);
        Assert.Equal(volume, Assert.IsType<VolumeMassProperties>(faceted).Volume, 0.01 * volume);
    }

    [Theory]
    [InlineData(60d)]
    [InlineData(100d)]
    [InlineData(140d)]
    public async Task DraggingTheTaperThroughACylinderKeepsEveryFaceOfATile(double top) {
        Revolution tile = new(new TruncatedCone(Plane.WorldXY, 400d, 100d, top)) { Angles = s_half, Wall = new(0d, 14d) };
        using Mesh mesh = await RhinoHost.RunAsync(new PrimitiveMesh { Divisions = new FaceDivisions.Counts { Around = 8 } }.Run(ModelGrid.Model, tile));
        Assert.Equal(34, mesh.Faces.QuadCount);
        Assert.Equal(34, mesh.Faces.Count);
        double wall = double.Hypot(top - 100d, 400d) / 400d * 14d;
        using VolumeMassProperties? mass = VolumeMassProperties.Compute(mesh);
        double volume = 4d * double.Sin(double.Pi / 8d) * 400d * wall * (100d + top + wall);
        Assert.Equal(volume, Assert.IsType<VolumeMassProperties>(mass).Volume, 1e-6 * volume);
    }

    [Fact]
    public async Task ABandRunsFromADrumOntoItsDomeWithoutAStepOrABreak() {
        PrimitiveMesh operation = new() { Divisions = new FaceDivisions.Counts { Around = 16 }, Caps = (false, false) };
        Interval turn = new(2d, 2d + double.Tau);
        using Batch<Shapes<Mesh>> made = await RhinoHost.RunAsync(operation.Each(ModelGrid.Model, [
            new Revolution(new Cylinder(new Circle(Plane.WorldXY, 40d), -30d)) { Angles = turn },
            new Revolution(new Sphere(Plane.WorldXY, 40d)) { Angles = turn, ProfileAngles = new Interval(0d, double.Pi / 2d) },
        ]));
        Assert.Empty(made.Refused);
        Seq<Seq<(Point3d At, float U)>> springing = made.Made.Map(static row => {
            Mesh mesh = Assert.Single(row.Made.Values);
            return toSeq(Enumerable.Range(0, mesh.Vertices.Count).Select(index => (At: mesh.Vertices.Point3dAt(index), U: mesh.TextureCoordinates[index].X))
                .Where(static vertex => double.Abs(vertex.At.Z) <= ModelGrid.Model.Absolute).OrderBy(static vertex => vertex.U)).Strict();
        }).Strict();
        Assert.Equal(17, springing[0].Count);
        Assert.Equal(17, springing[1].Count);
        Assert.All(springing[0].Zip(springing[1]), static pair => {
            RhinoHost.PointsClose(pair.First.At, pair.Second.At, ModelGrid.Model.Absolute);
            Assert.Equal(pair.First.U, pair.Second.U);
        });
        RhinoHost.PointsClose(springing[0][0].At, springing[0][16].At, ModelGrid.Model.Absolute);
        Assert.Equal((0f, 1f), (springing[0][0].U, springing[0][16].U));
    }

    [Fact]
    public async Task AWallThatSwellsARingAcrossItsAxisIsRefused()
        => _ = await Expect.FailReasonAsync(
            new PrimitiveMesh().Run(ModelGrid.Model, new Revolution(new Torus(Plane.WorldXY, 9d, 2d)) { Wall = new(0d, 7d) }), RhinoReason.Invalid);
}
