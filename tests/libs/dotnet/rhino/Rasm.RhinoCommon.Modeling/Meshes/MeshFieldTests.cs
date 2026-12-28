using CsCheck;
using Rasm.Geometry;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Meshes;
using Rasm.RhinoCommon.Modeling.Placement;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Meshes;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MeshFieldTests {
    [Fact]
    public void MeshFieldReportsEveryNonFiniteScalarAtItsOriginalVertex() {
        using Mesh sheet = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(0, 8), new Interval(0, 4), 1, 1);
        Error failure = MeshField.Validated(sheet, MeshVertexSpace.Vertex, [double.NaN, 4d, double.PositiveInfinity, double.NegativeInfinity]).RequireFailure();
        Assert.Equal([Some(0), Some(2), Some(3)], failure.Failures<Fault<RhinoReason>>().Select(static fault => {
            Assert.Equal(Some(RhinoReason.OutOfRange), fault.Reason);
            return fault.Index;
        }));
    }

    [Theory]
    [InlineData(false, 1d / 8d, 1d / 4d, 1d / 8d, 1d / 8d, 1d / 8d, 1d / 4d)]
    [InlineData(true, 1d / 4d, 1d / 4d, 1d / 4d, 1d / 4d)]
    public async Task AreasOfAnUnweldedRectangleGiveEachRightAngleCornerAQuarterAndEachAcuteCornerAnEighth(bool topology, params double[] shares) {
        const double Width = 1.5;
        const double Height = 7d;
        Point3d opposite = new(Width, Height, 0d);
        using Mesh sheet = new();
        sheet.Vertices.AddVertices([Point3d.Origin, new Point3d(Width, 0d, 0d), opposite, Point3d.Origin, opposite, new Point3d(0d, Height, 0d)]);
        sheet.Faces.AddFaces([new MeshFace(0, 1, 2), new MeshFace(3, 4, 5)]);
        MeshField areas = await RhinoHost.RunAsync(MeshField.Areas(sheet, topology ? MeshVertexSpace.TopologyVertex : MeshVertexSpace.Vertex));
        Assert.Equal(shares.Length, areas.Values.Count);
        Assert.All(shares.Zip(areas.Values), static pair => Assert.Equal(pair.First, pair.Second / (Width * Height), RhinoMath.ZeroTolerance));
    }

    [Fact]
    public async Task TheLaplacianRefusesVertexValuesEvenWhenTheTopologyHasTheSameCount() {
        using Mesh sheet = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(0, 8), new Interval(0, 4), 1, 1);
        MeshField field = MeshField.Validated(sheet, MeshVertexSpace.Vertex, [0d, 4d, 8d, 12d]).ThrowIfFail();
        _ = await Expect.FailReasonAsync(field.Laplacian(), RhinoReason.Mismatched);
    }

    [Fact]
    public Task HeightLevelsOfAFoldedMeshAreItsHorizontalPlaneSections()
        => Gen.Int[1, 4].Select(Gen.Int[0, 7], Gen.Bool, Gen.Bool).SampleAsync(static async (divisions, eighth, welded, topology) => {
            using Mesh? mesh = Mesh.CreateFromBox(new BoundingBox(0, 0, 0, 12, 6, 8), divisions, divisions, divisions);
            Assert.NotNull(mesh);
            mesh.Unweld(0.5d, modifyNormals: true);
            mesh.Vertices.CombineIdentical(ignoreNormals: welded, ignoreAdditional: welded);
            double level = eighth + 0.3;
            ScalarField height = ScalarField.HalfSpace.Validated(Point3d.Origin.ToVector3D(), Vector3d.ZAxis.ToVector3D()).ThrowIfFail();
            MeshField field = await RhinoHost.RunAsync(MeshField.Of(mesh, topology ? MeshVertexSpace.TopologyVertex : MeshVertexSpace.Vertex, height));
            using Shapes<Curve> contours = await RhinoHost.RunAsync(field.Levels(ModelGrid.Model, [level]));
            Curve section = Assert.Single(contours.Values);
            Assert.True(section.IsClosed);
            Assert.Equal(36d, section.GetLength(), ModelGrid.Model.Absolute);
            BoundingBox bounds = section.GetBoundingBox(accurate: true);
            RhinoHost.PointsClose(new Point3d(0d, 0d, level), bounds.Min, ModelGrid.Model.Absolute);
            RhinoHost.PointsClose(new Point3d(12d, 6d, level), bounds.Max, ModelGrid.Model.Absolute);
        });

    [Fact]
    public async Task AFailedLevelIdentifiesItsRequestEvenWhenEarlierHeightsWereUsable() {
        using Mesh sheet = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(0, 8), new Interval(0, 4), 1, 1);
        MeshField field = MeshField.Validated(sheet, MeshVertexSpace.Vertex, [0d, 4d, 8d, 12d]).ThrowIfFail();
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(field.Levels(ModelGrid.Model, [6d, 2d, double.NaN]), RhinoReason.OutOfRange);
        Assert.Equal(Some(2), fault.Index);
    }
}

public sealed class ImplicitMeshTests {
    [Fact]
    public async Task SphereIsosurfaceEnclosesTheAnalyticVolumeWithinOneCell() {
        Point3d center = new(3, -2, 5);
        const double Radius = 4d;
        const int Resolution = 32;
        ScalarField field = ScalarField.Sphere(center.ToVector3D(), Radius).ThrowIfFail();
        using Mesh mesh = await RhinoHost.RunAsync(new ImplicitMesh(Resolution) { RootSteps = 5 }.Single(ModelGrid.Model, field));
        Assert.True(mesh.IsValidWithLog(out string log), log);
        Assert.True(mesh.IsClosed);
        Assert.NotEmpty(mesh.Vertices);
        const double Cell = 2d * Radius / Resolution;
        Assert.All(mesh.Vertices, point => Assert.Equal(Radius, center.DistanceTo(new Point3d(point)), Cell / 4d));
        using VolumeMassProperties? mass = VolumeMassProperties.Compute(mesh);
        Assert.InRange(
            Assert.IsType<VolumeMassProperties>(mass).Volume, 4d / 3d * Math.PI * Math.Pow(Radius - Cell, 3d), 4d / 3d * Math.PI * Math.Pow(Radius + Cell, 3d));
    }

    [Theory]
    [InlineData(double.NaN)]
    [InlineData(double.PositiveInfinity)]
    [InlineData(double.NegativeInfinity)]
    public async Task AnyNonFiniteSampleInvalidatesTheIsosurface(double nonFinite) {
        ScalarField field = new ScalarField.Function(point => point.X > 5d ? nonFinite : Math.Sqrt(point.X * point.X + point.Y * point.Y + point.Z * point.Z) - 4d, None);
        Assert.Equal(RhinoReason.Invalid, (await RhinoHost.RunSafeAsync(new ImplicitMesh(16) { Within = new BoundingBox(-6, -6, -6, 6, 6, 6) }
            .Run(ModelGrid.Model, field))).RequireFailure().Single<Fault<RhinoReason>>().Reason);
    }
}
