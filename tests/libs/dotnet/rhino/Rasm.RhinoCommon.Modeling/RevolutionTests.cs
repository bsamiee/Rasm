using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Meshes;
using Rasm.RhinoCommon.Modeling.Solids;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class RevolutionTests {
    private static readonly Interval s_half = new(0d, double.Pi);

    [Fact]
    public async Task ASolidAndAMeshEncloseTheVolumeOfTheShape() {
        double slant = double.Hypot(20d, 400d) / 400d * 14d;
        double bore = 30d - double.Hypot(30d, 80d) / 80d * 6d;
        double spire = double.Pi / 3d * 80d * (900d - bore * bore * bore / 30d);
        const double Shell = 64_000d - 50_653d;
        await Assert.AllAsync<(string Name, GeometricPrimitive Shape, double Volume)>([
            ("Tapered barrel tile", new Revolution(new TruncatedCone(Plane.WorldXY, 400d, 100d, 80d)) { Angles = s_half, Wall = new(0d, 14d) },
                double.Pi / 2d * 400d * slant * (180d + slant)),
            ("Tube", new Revolution(new Cylinder(new Circle(Plane.WorldXY, 10d), 30d)) { Wall = new(-2d, 1d) }, double.Pi * (121d - 64d) * 30d),
            ("Half log, its wall thicker than its radius", new Revolution(new Cylinder(new Circle(Plane.WorldXY, 10d), 30d)) { Angles = s_half, Wall = new(-25d, 0d) },
                double.Pi / 2d * 100d * 30d),
            ("Spire with a bore that ends below its point", new Revolution(new TruncatedCone(Plane.WorldXY, 80d, 30d, 0d)) { Wall = new(-6d, 0d) }, spire),
            ("Half of that spire", new Revolution(new TruncatedCone(Plane.WorldXY, 80d, 30d, 0d)) { Angles = s_half, Wall = new(-6d, 0d) }, spire / 2d),
            ("Dome", new Revolution(new Sphere(Plane.WorldXY, 40d)) { ProfileAngles = new Interval(0d, double.Pi / 2d), Wall = new(-3d, 0d) }, 2d / 3d * double.Pi * Shell),
            ("Segment of an orange", new Revolution(new Sphere(Plane.WorldXY, 40d)) { Angles = new(0d, 1d), Wall = new(-40d, 0d) }, 2d / 3d * 64_000d),
            ("Hollow ball", new Revolution(new Sphere(Plane.WorldXY, 40d)) { Wall = new(-3d, 0d) }, 4d / 3d * double.Pi * Shell),
            ("Pipe bend", new Revolution(new Torus(Plane.WorldXY, 50d, 10d)) { Angles = new(0d, double.Pi / 2d), Wall = new(-2d, 0d) },
                double.Pi * (100d - 64d) * 50d * double.Pi / 2d),
        ], static async row => {
            using Brep solid = await RhinoHost.RunAsync(new PrimitiveBrep().Run(ModelGrid.Model, row.Shape));
            using Mesh mesh = await RhinoHost.RunAsync(new PrimitiveMesh { Divisions = new FaceDivisions.Counts { Around = 96, Along = 48 } }.Run(ModelGrid.Model, row.Shape));
            Assert.True(solid.IsSolid);
            Assert.True(mesh.IsClosed);
            Assert.Equal(row.Volume, solid.GetVolume(), 1e-4 * row.Volume);
            Assert.Equal(row.Volume, Math.Abs(mesh.Volume()), 0.01 * row.Volume);
        });
    }

    [Theory]
    [InlineData(60d)]
    [InlineData(100d)]
    public async Task DraggingTheTaperThroughACylinderKeepsEveryFaceOfATile(double top) {
        Revolution tile = new(new TruncatedCone(Plane.WorldXY, 400d, 100d, top)) { Angles = s_half, Wall = new(0d, 14d) };
        using Mesh mesh = await RhinoHost.RunAsync(new PrimitiveMesh { Divisions = new FaceDivisions.Counts { Around = 8 } }.Run(ModelGrid.Model, tile));
        double wall = double.Hypot(top - 100d, 400d) / 400d * 14d;
        double volume = 4d * double.Sin(double.Pi / 8d) * 400d * wall * (100d + top + wall);
        Assert.Equal((34, 34), (mesh.Faces.QuadCount, mesh.Faces.Count));
        Assert.Equal(volume, Math.Abs(mesh.Volume()), 1e-6 * volume);
    }

    [Fact]
    public async Task APatternRunsFromADrumOntoItsDomeWithoutAStepOrABreak() {
        Interval turn = new(2d, 2d + double.Tau);
        PrimitiveMesh operation = new() { Divisions = new FaceDivisions.Counts { Around = 16 }, Caps = (false, false) };
        using Batch<Shapes<Mesh>> made = await RhinoHost.RunAsync(operation.Each(ModelGrid.Model, [
            new Revolution(new Cylinder(new Circle(Plane.WorldXY, 40d), -30d)) { Angles = turn },
            new Revolution(new Sphere(Plane.WorldXY, 40d)) { Angles = turn, ProfileAngles = new Interval(0d, double.Pi / 2d) },
        ]));
        Assert.Equal(2, made.Made.Count);
        Assert.All(made.Made, static row => {
            Mesh mesh = Assert.Single(row.Made.Values);
            (Point3d At, float U)[] springing = [.. Enumerable.Range(0, mesh.Vertices.Count).Select(index => (At: mesh.Vertices.Point3dAt(index), U: mesh.TextureCoordinates[index].X))
                .Where(static vertex => double.Abs(vertex.At.Z) <= ModelGrid.Model.Absolute).OrderBy(static vertex => vertex.U)];
            Assert.Equal(17, springing.Length);
            Assert.All(springing, static (vertex, index) => {
                (double sin, double cos) = double.SinCos(2d + index * double.Pi / 8d);
                RhinoHost.PointsClose(new Point3d(40d * cos, 40d * sin, 0d), vertex.At, ModelGrid.Model.Absolute);
                Assert.Equal(index / 16f, vertex.U);
            });
        });
    }

    [Fact]
    public async Task AWallThatSwellsARingAcrossItsAxisIsRefused()
        => _ = await Expect.FailReasonAsync(
            new PrimitiveMesh().Run(ModelGrid.Model, new Revolution(new Torus(Plane.WorldXY, 9d, 2d)) { Wall = new(0d, 7d) }), RhinoReason.Invalid);
}
