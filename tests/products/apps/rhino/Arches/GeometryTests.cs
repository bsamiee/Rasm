using System.Collections.Generic;
using Arches.Masonry;
using Arches.Profiles;
using Arches.Widgets;
using Rasm.RhinoCommon.Documents.Units;
using Rhino;
using Xunit;

namespace Arches.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class GeometryTests {

    // --- [SPAN]

    [Fact]
    public void SlopedSpanCreatesAnOrthonormalFrame() {
        ArchSpan span = ArchSpan.Validated(new(2d, 3d, 4d), new(2d, 7d, 7d), new(2d, 0d, 0d)).ThrowIfFail();
        Assert.Equal(new Point3d(2d, 5d, 5.5), span.Frame.Origin);
        Assert.InRange((span.Frame.XAxis - new Vector3d(0d, 0.8, 0.6)).Length, 0d, RhinoMath.ZeroTolerance);
        Assert.InRange((span.Frame.YAxis - new Vector3d(0d, -0.6, 0.8)).Length, 0d, RhinoMath.ZeroTolerance);
        Assert.InRange((span.Normal - Vector3d.XAxis).Length, 0d, RhinoMath.ZeroTolerance);
    }

    [Fact]
    public void ZeroLengthParallelNormalAndZeroNormalAreRejectedAsDegenerate() {
        Assert.Equal(ArchReason.Degenerate, ArchSpan.Validated(Point3d.Origin, Point3d.Origin, Vector3d.ZAxis).RequireFailure().Single<Fault<ArchReason>>().Reason);
        Assert.Equal(ArchReason.Degenerate, ArchSpan.Validated(Point3d.Origin, new(1d, 0d, 0d), Vector3d.XAxis).RequireFailure().Single<Fault<ArchReason>>().Reason);
        Assert.Equal(ArchReason.Degenerate, ArchSpan.Validated(Point3d.Origin, new(1d, 0d, 0d), Vector3d.Zero).RequireFailure().Single<Fault<ArchReason>>().Reason);
    }

    // --- [PROFILES]

    public static IEnumerable<TheoryDataRow<string>> ProfileCases => ArchType.Items.Select(static type => new TheoryDataRow<string>(type.Key));

    [Theory]
    [MemberData(nameof(ProfileCases))]
    public async Task ProfilesTraverseTheSpringingsAndCrownOnATiltedPlane(string name) {
        ArchSpan span = ArchSpan.Validated(new(2d, 3d, 4d), new(2d, 11d, 10d), Vector3d.XAxis).ThrowIfFail();
        Arch arch = new(ArchShape.First(ArchType.Get(name)) switch { var shape => shape.Risen(-shape.Rise) }, span);
        using GeometryBase geometry = await RhinoHost.RunAsync(new ArchGeometry().Run(s_tolerance, arch).Bind(static made => made.Only));
        Curve profile = Assert.IsType<Curve>(geometry, exactMatch: false);
        Assert.True(profile.IsValidWithLog(out string log), log);
        Assert.False(profile.IsClosed);
        Assert.InRange(profile.PointAtStart.DistanceTo(span.Start), 0d, s_tolerance.Absolute);
        Assert.InRange(profile.PointAtEnd.DistanceTo(span.End), 0d, s_tolerance.Absolute);
        Assert.InRange(profile.PointAtNormalizedLength(0.5).DistanceTo(span.Frame.Origin + span.Frame.YAxis * arch.Rise), 0d, s_tolerance.Absolute);
        Assert.All(Range(0, 21), at => Assert.InRange(double.Abs(span.Frame.DistanceTo(profile.PointAtNormalizedLength(at / 20d))), 0d, s_tolerance.Absolute));
    }

    [Fact]
    public async Task ParabolaAndEllipsePassThroughTheirAnalyticInteriorPoints() {
        ArchSpan span = ArchSpan.Validated(new(-5d, 0d, 0d), new(5d, 0d, 0d), Vector3d.ZAxis).ThrowIfFail();
        Arch parabola = new(ArchShape.First(ArchType.Parabolic).Risen(0.4), span);
        Arch ellipse = new(ArchShape.First(ArchType.Elliptical).Risen(0.4), span);
        using Curve parabolicCurve =
            Assert.IsType<Curve>(await RhinoHost.RunAsync(new ArchGeometry().Run(s_tolerance, parabola).Bind(static made => made.Only)), exactMatch: false);
        using Curve ellipticalCurve =
            Assert.IsType<Curve>(await RhinoHost.RunAsync(new ArchGeometry().Run(s_tolerance, ellipse).Bind(static made => made.Only)), exactMatch: false);
        Point3d quarterParabola = new(2.5, 3d, 0d);
        Point3d quarterEllipse = new(2.5, 2d * Math.Sqrt(3d), 0d);
        Assert.True(parabolicCurve.ClosestPoint(quarterParabola, out double p));
        Assert.True(ellipticalCurve.ClosestPoint(quarterEllipse, out double e));
        Assert.InRange(parabolicCurve.PointAt(p).DistanceTo(quarterParabola), 0d, s_tolerance.Absolute);
        Assert.InRange(ellipticalCurve.PointAt(e).DistanceTo(quarterEllipse), 0d, s_tolerance.Absolute);
    }

    // --- [STONES]

    [Theory]
    [InlineData(1, 3d)]
    [InlineData(4, 2d)]
    [InlineData(5, 1d)]
    public async Task SemicircularRingContainsExactlyTheRequestedClosedStonesAndAnnularVolume(int count, double depth) {
        Arch arch = Circular(new ArchRing(1d, depth) { Count = count });
        using Brep body = Assert.IsType<Brep>(await RhinoHost.RunAsync(new ArchGeometry().Run(s_tolerance, arch).Bind(static made => made.Only)));
        Assert.True(body.IsValidTopology(out string topology), topology);
        Assert.True(body.IsValidGeometry(out string geometry), geometry);
        Brep[] stones = body.GetConnectedComponents();
        Assert.True(body.IsSolid);
        Assert.Equal(count, int.Max(1, stones.Length));
        Assert.All(stones, static stone => {
            using Brep owned = stone;
            Assert.True(owned.IsValidWithLog(out string log), log);
            Assert.True(owned.IsSolid);
        });
        double volume = 5.5 * Math.PI * depth;
        Assert.Equal(volume, body.GetVolume(), volume * s_tolerance.Relative);
        BoundingBox bounds = body.GetBoundingBox(accurate: true);
        Assert.Equal(-depth, bounds.Min.Z, s_tolerance.Absolute);
        Assert.Equal(0d, bounds.Max.Z, s_tolerance.Absolute);
    }

    [Theory]
    [InlineData(0d)]
    [InlineData(1d)]
    public async Task DoubleWidthKeystoneReachesTheCrownAtItsRequestedProjection(double projection) {
        Arch arch = Circular(new ArchRing(1d, 2d) { Count = 4, KeyWidth = 2d, KeyProjection = projection });
        using Brep body = Assert.IsType<Brep>(await RhinoHost.RunAsync(new ArchGeometry().Run(s_tolerance, arch).Bind(static made => made.Only)));
        Brep[] stones = body.GetConnectedComponents();
        Assert.Equal(5, stones.Length);
        BoundingBox[] bounds = [.. stones.Select(static stone => {
            using Brep owned = stone;
            Assert.True(owned.IsSolid);
            return owned.GetBoundingBox(accurate: true);
        })];
        BoundingBox central = Assert.Single(bounds, static box => box.Min.X < 0d && box.Max.X > 0d);
        double crown = 6d + projection;
        Assert.Equal(crown, central.Max.Y, s_tolerance.Absolute);
        Assert.Equal(-crown / 2d, central.Min.X, s_tolerance.Absolute);
        Assert.Equal(crown / 2d, central.Max.X, s_tolerance.Absolute);
    }

    [Fact]
    public void RingsPastTheCenterOfAHollowArcAreRefused()
        => Assert.Equal(
            ArchReason.HollowPassed,
            ArchParts.Ring.Written(new ArchState(Circular(new ArchRing(1d, 2d)) with { Shape = ArchShape.First(ArchType.Tented) }, [], 1d), 5d).RequireFailure().Single<Fault<ArchReason>>().Reason);

    // --- [FIXTURES]

    private static readonly Tolerances s_tolerance = Tolerances.Validated(0.001, 0.01, double.DegreesToRadians(1d)).ThrowIfFail();

    private static Arch Circular(ArchRing ring)
        => new(ArchShape.First(ArchType.Semicircular), ArchSpan.Validated(new(-5d, 0d, 0d), new(5d, 0d, 0d), Vector3d.ZAxis).ThrowIfFail()) { Ring = ring };
}
