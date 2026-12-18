using CsCheck;
using Rasm.Geometry;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Meshes;
using Rasm.RhinoCommon.Modeling.Placement;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Meshes;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ImplicitMeshTests {

    // --- [ISOSURFACES]

    [Fact]
    public async Task SphereIsosurfaceEnclosesTheAnalyticVolumeWithinOneCell() {
        Point3d center = new(3, -2, 5);
        const double Radius = 4d;
        const int Resolution = 32;
        ScalarField field = ScalarField.Ball.Validated(center.ToVector3D(), Radius).ThrowIfFail();
        using Mesh mesh = await RhinoHost.RunAsync(new ImplicitMesh(Resolution) { RootSteps = 5 }.Run(ModelGrid.Model, field).Bind(static made => made.Only));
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
        ScalarField field = new ScalarField.Measured(point => point.X > 5d ? nonFinite : Math.Sqrt(point.X * point.X + point.Y * point.Y + point.Z * point.Z) - 4d, None);
        Assert.Equal(RhinoReason.Invalid, (await RhinoHost.RunSafeAsync(new ImplicitMesh(16) { Within = new BoundingBox(-6, -6, -6, 6, 6, 6) }
            .Run(ModelGrid.Model, field))).RequireFailure().Single<Fault<RhinoReason>>().Reason);
    }

    // --- [DISTANCE_FIELDS]

    [Fact]
    public void SignedDistancesFollowTheOrientedBoxFaces()
        => ModelGrid.Frame.Sample(static plane => {
            ScalarField field = GeometryFields.Solid(new Box(plane, new Interval(-2, 5), new Interval(1, 7), new Interval(-3, 2))).ThrowIfFail();
            Assert.Equal(-2d, field.Distance(plane.PointAt(0, 4, 0).ToVector3D()), ModelGrid.Model.Absolute);
            Assert.Equal(0d, field.Distance(plane.PointAt(5, 4, 0).ToVector3D()), ModelGrid.Model.Absolute);
            Assert.Equal(5d, field.Distance(plane.PointAt(8, 11, 0).ToVector3D()), ModelGrid.Model.Absolute);
        });

    [Fact]
    public async Task CurveDistanceUsesTheClosestPointIncludingPastTheEndpoint() {
        using LineCurve line = new(new Point3d(1, 3, 5), new Point3d(9, 3, 5));
        (double before, double past, double onCurve) = await RhinoHost.RunAsync(GeometryFields.Distance(line, static field =>
            IO.pure((field.Distance(new(4, 0, 1)), field.Distance(new(21, 0, 1)), field.Distance(new(7, 3, 5))))));
        Assert.Equal(5d, before, ModelGrid.Model.Absolute);
        Assert.Equal(13d, past, ModelGrid.Model.Absolute);
        Assert.Equal(0d, onCurve, ModelGrid.Model.Absolute);
    }
}
