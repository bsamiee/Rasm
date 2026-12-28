using Rasm.RhinoCommon.Modeling;
using Rasm.RhinoCommon.Modeling.Meshes;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Modeling.Meshes;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class PrimitiveMeshTests {
    [Theory]
    [InlineData(true, 2d, 9d)]
    [InlineData(false, 2d, 9d)]
    [InlineData(true, 9d, 2d)]
    [InlineData(false, 9d, 2d)]
    public async Task OneCapClosesTheEndItNamesAndLeavesTheOtherOpenAtItsHeight(bool bottom, double first, double second) {
        Seq<GeometricPrimitive> primitives = [
            new Cylinder(new Circle(Plane.WorldXY, 3d)) { Height1 = first, Height2 = second },
            new TruncatedCone(new Plane(new Point3d(0d, 0d, first), Vector3d.ZAxis), second - first, 3d, 1d),
        ];
        using Batch<Shapes<Mesh>> made = await RhinoHost.RunAsync(new PrimitiveMesh { Caps = (bottom, !bottom) }.Each(ModelGrid.Model, primitives));
        Assert.Empty(made.Refused);
        Assert.All(made.Made, row => Assert.All(Assert.Single(Assert.IsType<Polyline[]>(Assert.Single(row.Made.Values).GetNakedEdges())), point =>
            Assert.Equal(bottom ? second : first, point.Z, ModelGrid.Model.Absolute)));
    }

    [Fact]
    public async Task NoFaceOfAWallCarriesThePatternBackAcrossTheSeam() {
        PrimitiveMesh open = new() { Divisions = new FaceDivisions.Counts { Around = 8, Along = 4 }, Caps = (false, false) };
        Interval turn = new(2d, 2d + double.Tau);
        Seq<GeometricPrimitive> primitives = [
            new Revolution(new Sphere(Point3d.Origin, 3d)) { Angles = turn }, new Revolution(new Cylinder(new Circle(Plane.WorldXY, 3d), 7d)) { Angles = turn },
            new Revolution(new Cone(Plane.WorldXY, 7d, 3d)) { Angles = turn },
            new Revolution(new Torus(Plane.WorldXY, 9d, 2d)) { Angles = turn, ProfileAngles = new Interval(3d, 3d + double.Tau) },
        ];
        using Batch<Shapes<Mesh>> made = await RhinoHost.RunAsync(open.Each(ModelGrid.Model, primitives));
        Assert.Empty(made.Refused);
        Assert.Equal(4, made.Made.Count);
        Assert.All(made.Made, static row => {
            Mesh mesh = Assert.Single(row.Made.Values);
            Assert.Equal(mesh.Vertices.Count, mesh.TextureCoordinates.Count);
            Assert.All(mesh.Faces, face => {
                Point2f[] corners = [mesh.TextureCoordinates[face.A], mesh.TextureCoordinates[face.B], mesh.TextureCoordinates[face.C], mesh.TextureCoordinates[face.D]];
                Assert.InRange(corners.Max(static at => at.X) - corners.Min(static at => at.X), 0f, 0.126f);
                Assert.InRange(corners.Max(static at => at.Y) - corners.Min(static at => at.Y), 0f, 0.251f);
            });
        });
    }
}
