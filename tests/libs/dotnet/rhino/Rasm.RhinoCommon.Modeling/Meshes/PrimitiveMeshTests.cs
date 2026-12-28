using CsCheck;
using Rasm.RhinoCommon.Modeling.Meshes;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Meshes;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class PrimitiveMeshTests {
    [Fact]
    public Task ACylinderAwayFromItsPlaneStandsBetweenItsHeights()
        => ModelGrid.Frame.Select(ModelGrid.Size, ModelGrid.Size, Gen.Bool).SampleAsync(static async (frame, start, height, falling) => {
            Cylinder cylinder = new(new Circle(frame, 3d)) { Height1 = falling ? start + height : start, Height2 = falling ? start : start + height };
            using Mesh mesh = await RhinoHost.RunAsync(new PrimitiveMesh().Run(ModelGrid.Model, cylinder));
            Seq<double> levels = toSeq(mesh.Vertices.ToPoint3dArray()).Map(point => frame.DistanceTo(point)).Strict();
            Assert.Equal(start, levels.Min(double.MaxValue), ModelGrid.Model.Absolute);
            Assert.Equal(start + height, levels.Max(double.MinValue), ModelGrid.Model.Absolute);
        }, iter: 16);

    [Theory]
    [InlineData(true, 2d, 9d)]
    [InlineData(false, 2d, 9d)]
    [InlineData(true, 9d, 2d)]
    [InlineData(false, 9d, 2d)]
    public async Task OneCapClosesTheEndItNamesAndLeavesTheOtherOpen(bool bottom, double first, double second) {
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

    [Theory]
    [InlineData(CapFaces.Triangles)]
    [InlineData(CapFaces.Quads)]
    [InlineData(CapFaces.Ngon)]
    public async Task ASplitSeamAndItsCapsStillEncloseASolidFacingOut(CapFaces caps) {
        PrimitiveMesh operation = new() { Divisions = new FaceDivisions.Counts { Around = 8 }, CapFaces = caps };
        Interval turn = new(2d, 2d + double.Tau);
        Seq<GeometricPrimitive> primitives = [
            new Sphere(Point3d.Origin, 3d), new Revolution(new Cylinder(new Circle(Plane.WorldXY, 3d), 7d)) { Angles = turn }, new Cone(Plane.WorldXY, 7d, 3d),
            new Cone(Plane.WorldXY, -7d, 3d), new TruncatedCone(Plane.WorldXY, 7d, 3d, 1d), new TruncatedCone(Plane.WorldXY, -7d, 1d, 3d),
            new Revolution(new Torus(Plane.WorldXY, 9d, 2d)) { Angles = turn, ProfileAngles = new Interval(3d, 3d + double.Tau) },
        ];
        using Batch<Shapes<Mesh>> made = await RhinoHost.RunAsync(operation.Each(ModelGrid.Model, primitives));
        Assert.Empty(made.Refused);
        Assert.Equal(7, made.Made.Count);
        Assert.All(made.Made, static row => {
            Mesh mesh = Assert.Single(row.Made.Values);
            Assert.True(mesh.IsValidWithLog(out string log), log);
            Assert.True(mesh.IsClosed);
            Assert.Equal(1, mesh.SolidOrientation());
        });
    }

    [Fact]
    public async Task ALongestEdgeSetsEveryCountAndNoEdgeExceedsIt() {
        PrimitiveMesh operation = new() { Divisions = new FaceDivisions.Edges(2d), Caps = (false, false) };
        Seq<GeometricPrimitive> primitives = [
            new Rectangle3d(Plane.WorldXY, 7d, 3d), new Box(Plane.WorldXY, new Interval(0d, 7d), new Interval(0d, 3d), new Interval(0d, 5d)),
            new Cylinder(new Circle(Plane.WorldXY, 3d), 7d), new Torus(Plane.WorldXY, 9d, 2d),
            new Revolution(new TruncatedCone(Plane.WorldXY, 30d, 9d, 6d)) { Angles = new(0d, double.Pi), Wall = new(0d, 5d) },
        ];
        using Batch<Shapes<Mesh>> made = await RhinoHost.RunAsync(operation.Each(ModelGrid.Model, primitives));
        Assert.Empty(made.Refused);
        Assert.All(made.Made, static row => {
            Mesh mesh = Assert.Single(row.Made.Values);
            Assert.All(mesh.Faces, face => Assert.InRange(Seq((face.A, face.B), (face.B, face.C)).Map(edge =>
                mesh.Vertices.Point3dAt(edge.Item1).DistanceTo(mesh.Vertices.Point3dAt(edge.Item2))).Max(0d), 0d, 2d + ModelGrid.Model.Absolute));
        });
    }
}
