using Rasm.RhinoCommon.Modeling.Meshes;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Meshes;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class PrimitiveMeshTests {
    private static readonly Interval s_turn = new(2d, 2d + double.Tau);

    private static readonly Seq<GeometricPrimitive> s_round = [
        new Revolution(new Sphere(Point3d.Origin, 3d)) { Angles = s_turn }, new Revolution(new Cylinder(new Circle(Plane.WorldXY, 3d), 7d)) { Angles = s_turn },
        new Revolution(new Cone(Plane.WorldXY, 7d, 3d)) { Angles = s_turn }, new Revolution(new Cone(Plane.WorldXY, -7d, 3d)) { Angles = s_turn },
        new Revolution(new TruncatedCone(Plane.WorldXY, 7d, 3d, 1d)) { Angles = s_turn }, new Revolution(new TruncatedCone(Plane.WorldXY, -7d, 1d, 3d)) { Angles = s_turn },
        new Revolution(new Torus(Plane.WorldXY, 9d, 2d)) { Angles = s_turn, ProfileAngles = new Interval(3d, 3d + double.Tau) },
    ];

    [Theory]
    [InlineData(CapFaces.Triangles)]
    [InlineData(CapFaces.Quads)]
    [InlineData(CapFaces.Ngon)]
    public async Task ASplitSeamAndItsCapsStillEncloseASolidFacingOut(CapFaces caps) {
        PrimitiveMesh operation = new() { Divisions = new FaceDivisions.Counts { Around = 8 }, CapFaces = caps };
        using Batch<Shapes<Mesh>> made = await RhinoHost.RunAsync(operation.Each(ModelGrid.Model, s_round));
        Assert.Empty(made.Refused);
        Assert.All(made.Made, static row => {
            Mesh mesh = Assert.Single(row.Made.Values);
            Assert.True(mesh.IsValidWithLog(out string log), log);
            Assert.True(mesh.IsClosed);
            Assert.Equal(1, mesh.SolidOrientation());
        });
    }

    [Fact]
    public async Task NoFaceOfAWallCarriesThePatternBackAcrossTheSeam() {
        PrimitiveMesh open = new() { Divisions = new FaceDivisions.Counts { Around = 8, Along = 4 }, Caps = (false, false) };
        using Batch<Shapes<Mesh>> made = await RhinoHost.RunAsync(open.Each(ModelGrid.Model, s_round));
        Assert.Empty(made.Refused);
        Assert.All(made.Made, static row => {
            Mesh mesh = Assert.Single(row.Made.Values);
            Assert.All(mesh.Faces, face => {
                Point2f[] corners = [mesh.TextureCoordinates[face.A], mesh.TextureCoordinates[face.B], mesh.TextureCoordinates[face.C], mesh.TextureCoordinates[face.D]];
                Assert.InRange(corners.Max(static at => at.X) - corners.Min(static at => at.X), 0f, 0.126f);
                Assert.InRange(corners.Max(static at => at.Y) - corners.Min(static at => at.Y), 0f, 0.251f);
            });
        });
    }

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
        Assert.All(made.Made, row => Assert.All(Assert.Single(Assert.Single(row.Made.Values).GetNakedEdges()), point =>
            Assert.Equal(bottom ? second : first, point.Z, ModelGrid.Model.Absolute)));
    }

    [Fact]
    public async Task NoFaceIsLongerThanTheEdgeAskedFor() {
        PrimitiveMesh operation = new() { Divisions = new FaceDivisions.Edges(2d), Caps = (false, false) };
        using Batch<Shapes<Mesh>> made = await RhinoHost.RunAsync(operation.Each(ModelGrid.Model, [
            new Rectangle3d(Plane.WorldXY, 7d, 3d), new Box(Plane.WorldXY, new Interval(0d, 7d), new Interval(0d, 3d), new Interval(0d, 5d)), new Torus(Plane.WorldXY, 9d, 2d),
            new Revolution(new TruncatedCone(Plane.WorldXY, 30d, 9d, 6d)) { Angles = new(0d, double.Pi), Wall = new(0d, 5d) },
        ]));
        Assert.Empty(made.Refused);
        Assert.All(made.Made, static row => {
            Mesh mesh = Assert.Single(row.Made.Values);
            Point3d[] points = mesh.Vertices.ToPoint3dArray();
            Assert.All(mesh.Faces, face => Assert.InRange(
                double.Max(points[face.A].DistanceTo(points[face.B]), points[face.B].DistanceTo(points[face.C])), 0d, 2d + ModelGrid.Model.Absolute));
        });
    }
}
