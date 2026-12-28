using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Intersections;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Intersections;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ClosestTests {
    [Fact]
    public void TheClosestStationClampsToTheSegmentAndUsesItsOwnParameterDomain()
        => ModelGrid.Point.Select(ModelGrid.Size, ModelGrid.Fraction, ModelGrid.Size).Sample(static (origin, width, fraction, height) => {
            using LineCurve line = new(new Line(origin, origin + width * Vector3d.XAxis), -5d, 3d);
            double station = 2d * fraction - 0.5d;
            double nearest = double.Clamp(station, 0d, 1d);
            Point3d query = origin + station * width * Vector3d.XAxis + height * Vector3d.ZAxis;
            ClosestPoint closest = Assert.Single(Closest.Foot(line, query, None).ThrowIfFail().ToSeq());
            RhinoHost.PointsClose(origin + nearest * width * Vector3d.XAxis, closest.Point, ModelGrid.Model.Absolute);
            Assert.Equal(8d * nearest - 5d, Assert.Single(closest.Parameters), ModelGrid.Model.Absolute);
            Assert.Equal(1, Vector3d.XAxis.IsParallelTo(Assert.Single(closest.Tangent.ToSeq()), ModelGrid.Model.Angle));
        });

    [Fact]
    public void PointCloudSearchIncludesAPointExactlyAtTheDistanceLimit()
        => ModelGrid.NearTolerance(ModelGrid.Model.Absolute).Select(ModelGrid.Point).Sample(static (distance, origin) => {
            using PointCloud cloud = new();
            cloud.Add(origin + new Vector3d(0, 0, 40), Vector3d.YAxis);
            cloud.Add(origin, Vector3d.XAxis);
            Point3d query = origin + distance * Vector3d.ZAxis;
            double limit = double.Abs(query.Z - origin.Z);
            ClosestPoint found = Assert.Single(Closest.Foot(cloud, query, Some(limit)).ThrowIfFail().ToSeq());
            Assert.Equal((origin, Some(new ComponentIndex(ComponentIndexType.PointCloudPoint, 1)), Some(Vector3d.XAxis)), (found.Point, found.Component, found.Normal));
            Assert.True(Closest.Foot(cloud, query, Some(double.BitDecrement(limit))).ThrowIfFail().IsNone);
        });

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public async Task CurveSearchReturnsTheWinningCandidateAndBothClosestPoints() {
        using LineCurve source = new(new Point3d(0, 0, 0), new Point3d(10, 0, 0));
        using LineCurve farther = new(new Point3d(8, 5, 9), new Point3d(8, 5, 12));
        using LineCurve closer = new(new Point3d(3, 0, 2), new Point3d(3, 0, 4));
        Seq<GeometryBase> candidates = [farther, closer];
        ClosestPair found = Assert.Single((await RhinoHost.RunAsync(new Closest(candidates).Run(ModelGrid.Model, source))).ToSeq());
        Assert.Equal(1, found.Candidate);
        RhinoHost.PointsClose(new Point3d(3, 0, 0), found.OnSubject.Point, ModelGrid.Model.Absolute);
        RhinoHost.PointsClose(new Point3d(3, 0, 2), found.OnOther.Point, ModelGrid.Model.Absolute);
    }

    [Theory]
    [InlineData(0d)]
    [InlineData(-1d)]
    [InlineData(double.NaN)]
    public async Task AnInvalidDistanceLimitCannotSilentlyBecomeAnUnboundedSearch(double limit) {
        using LineCurve line = new(Point3d.Origin, new Point3d(8, 0, 0));
        using Point beside = new(new Point3d(2, 0, 1));
        _ = await Expect.FailReasonAsync(new Closest(beside) { Within = Some(limit) }.Run(ModelGrid.Model, line), RhinoReason.OutOfRange);
    }

    [Fact]
    public async Task CurveDistanceUsesTheClosestPointIncludingPastTheEndpoint() {
        using LineCurve line = new(new Point3d(1, 3, 5), new Point3d(9, 3, 5));
        (double beside, double past, double on) = await RhinoHost.RunAsync(Closest.Field(line, static field =>
            IO.pure((field.Distance(new(4, 0, 1)), field.Distance(new(21, 0, 1)), field.Distance(new(7, 3, 5))))));
        Assert.Equal(5d, beside, ModelGrid.Model.Absolute);
        Assert.Equal(13d, past, ModelGrid.Model.Absolute);
        Assert.Equal(0d, on, ModelGrid.Model.Absolute);
    }
}
