using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Intersections;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Intersections;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ClosestTests {
    [Fact]
    public void AReturnExactlyAtTheDistanceLimitIsFoundAndNoneIsWithinALesserOne() {
        using PointCloud cloud = new();
        cloud.Add(new Point3d(0, 0, 40), Vector3d.YAxis);
        cloud.Add(Point3d.Origin, Vector3d.XAxis);
        Point3d query = new(0, 0, 2);
        ClosestPoint found = Assert.Single(Closest.Foot(cloud, query, Some(2d)).ThrowIfFail().ToSeq());
        Assert.Equal((Point3d.Origin, Some(new ComponentIndex(ComponentIndexType.PointCloudPoint, 1)), Some(Vector3d.XAxis)), (found.Point, found.Component, found.Normal));
        Assert.True(Closest.Foot(cloud, query, Some(double.BitDecrement(2d))).ThrowIfFail().IsNone);
    }

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public async Task CurveSearchReturnsTheWinningCandidateAndBothClosestPoints() {
        using LineCurve source = new(new Point3d(0, 0, 0), new Point3d(10, 0, 0));
        using LineCurve farther = new(new Point3d(8, 5, 9), new Point3d(8, 5, 12));
        using LineCurve closer = new(new Point3d(3, 0, 2), new Point3d(3, 0, 4));
        Seq<GeometryBase> candidates = [farther, closer];
        ClosestPair found = Assert.Single((await RhinoHost.RunAsync(new Closest(candidates).Run(source))).ToSeq());
        Assert.Equal(Some(1), found.Candidate);
        RhinoHost.PointsClose(new Point3d(3, 0, 0), found.OnSubject.Point, ModelGrid.Model.Absolute);
        RhinoHost.PointsClose(new Point3d(3, 0, 2), found.OnOther.Point, ModelGrid.Model.Absolute);
    }

    [Theory]
    [InlineData(0d)]
    [InlineData(double.NaN)]
    public async Task AnInvalidDistanceLimitCannotSilentlyBecomeAnUnboundedSearch(double limit) {
        using LineCurve line = new(Point3d.Origin, new Point3d(8, 0, 0));
        _ = await Expect.FailReasonAsync(new Closest(new Point3d(2, 0, 1)) { Within = Some(limit) }.Run(line), RhinoReason.OutOfRange);
    }
}
