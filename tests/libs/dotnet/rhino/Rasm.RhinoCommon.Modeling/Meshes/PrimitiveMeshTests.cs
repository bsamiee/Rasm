using CsCheck;
using Rasm.RhinoCommon.Modeling.Meshes;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Meshes;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class PrimitiveMeshTests {
    [Fact]
    public Task ACylinderAwayFromItsPlaneStandsBetweenItsHeightsAndClosesTheEndAsked()
        => ModelGrid.Frame.Select(ModelGrid.Size, ModelGrid.Size, Gen.Bool).SampleAsync(static async (frame, start, height, bottom) => {
            Cylinder cylinder = new(new Circle(frame, 3d)) { Height1 = start, Height2 = start + height };
            using Mesh mesh = await RhinoHost.RunAsync(new PrimitiveMesh { Caps = (bottom, !bottom) }.Run(ModelGrid.Model, cylinder));
            Seq<double> levels = toSeq(mesh.Vertices.ToPoint3dArray()).Map(point => frame.DistanceTo(point)).Strict();
            Assert.Equal(start, levels.Min(double.MaxValue), ModelGrid.Model.Absolute);
            Assert.Equal(start + height, levels.Max(double.MinValue), ModelGrid.Model.Absolute);
            Assert.All(Assert.Single(mesh.GetNakedEdges()), point =>
                Assert.Equal(bottom ? start + height : start, frame.DistanceTo(point), ModelGrid.Model.Absolute));
        }, iter: 16);

    [Fact]
    public async Task NoFaceOfAWallCarriesThePatternBackAcrossTheSeam() {
        PrimitiveMesh open = new() {
            Divisions = new FaceDivisions.Counts { Around = 8, Along = 4 }, Revolution = new() { Seam = 2d, TubeSeam = 3d }, Caps = (false, false),
        };
        Seq<GeometricPrimitive> primitives = [
            new Sphere(Point3d.Origin, 3d), new Cylinder(new Circle(Plane.WorldXY, 3d), 7d), new Cone(Plane.WorldXY, 7d, 3d), new Torus(Plane.WorldXY, 9d, 2d),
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
        PrimitiveMesh operation = new() { Divisions = new FaceDivisions.Counts { Around = 8 }, Revolution = new() { Seam = 2d, TubeSeam = 3d }, CapFaces = caps };
        Seq<GeometricPrimitive> primitives = [
            new Sphere(Point3d.Origin, 3d), new Cylinder(new Circle(Plane.WorldXY, 3d), 7d), new Cone(Plane.WorldXY, 7d, 3d), new Cone(Plane.WorldXY, -7d, 3d),
            new Torus(Plane.WorldXY, 9d, 2d),
        ];
        using Batch<Shapes<Mesh>> made = await RhinoHost.RunAsync(operation.Each(ModelGrid.Model, primitives));
        Assert.Empty(made.Refused);
        Assert.Equal(5, made.Made.Count);
        Assert.All(made.Made, static row => {
            Mesh mesh = Assert.Single(row.Made.Values);
            Assert.True(mesh.IsValidWithLog(out string log), log);
            Assert.True(mesh.IsClosed);
            Assert.Equal(1, mesh.SolidOrientation());
        });
    }

    [Fact]
    public async Task ABarrelTileCoversHalfATurnAndNoMore() {
        PrimitiveMesh half = new() { Divisions = new FaceDivisions.Counts { Around = 8 }, Revolution = new() { Sweep = double.Pi } };
        using Mesh tile = await RhinoHost.RunAsync(half.Run(ModelGrid.Model, new Cylinder(new Circle(Plane.WorldXY, 100d), 400d)));
        Assert.Equal(8, tile.Faces.Count);
        Assert.Equal(18, tile.Vertices.Count);
        BoundingBox bounds = tile.GetBoundingBox(accurate: true);
        RhinoHost.PointsClose(new Point3d(-100d, 0d, 0d), bounds.Min, ModelGrid.Model.Absolute);
        RhinoHost.PointsClose(new Point3d(100d, 100d, 400d), bounds.Max, ModelGrid.Model.Absolute);
    }

    [Fact]
    public async Task ALongestEdgeSetsEveryCountAndNoEdgeExceedsIt() {
        PrimitiveMesh operation = new() { Divisions = new FaceDivisions.Edges(2d), Caps = (false, false) };
        Seq<GeometricPrimitive> primitives = [
            new Rectangle3d(Plane.WorldXY, 7d, 3d), new Box(Plane.WorldXY, new Interval(0d, 7d), new Interval(0d, 3d), new Interval(0d, 5d)),
            new Cylinder(new Circle(Plane.WorldXY, 3d), 7d), new Torus(Plane.WorldXY, 9d, 2d),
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
