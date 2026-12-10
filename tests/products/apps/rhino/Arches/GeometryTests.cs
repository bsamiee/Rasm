using Rasm.Rhino.Document.Units;
using Rhino;
using Xunit;

namespace Arches.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class GeometryTests {

    // --- [SPAN]

    [Fact]
    public void SlopedSpanCreatesAnOrthonormalFrameAndProjectsCursorAlongItsRise() {
        ArchSpan span = ArchSpan.Validated(new(2d, 3d, 4d), new(2d, 7d, 7d), new(2d, 0d, 0d)).ThrowIfFail();
        Assert.Equal(new Point3d(2d, 5d, 5.5), span.Frame.Origin);
        Assert.InRange((span.Frame.XAxis - new Vector3d(0d, 0.8, 0.6)).Length, 0d, RhinoMath.ZeroTolerance);
        Assert.InRange((span.Frame.YAxis - new Vector3d(0d, -0.6, 0.8)).Length, 0d, RhinoMath.ZeroTolerance);
        Assert.InRange((span.Normal - Vector3d.XAxis).Length, 0d, RhinoMath.ZeroTolerance);
        Assert.Equal(3d, span.Rise(new(10d, 3.2, 7.9)), RhinoMath.ZeroTolerance);
    }

    [Fact]
    public void ZeroLengthParallelNormalAndZeroNormalAreRejectedAsDegenerate() {
        Assert.Equal(ArchReason.Degenerate, Expect<Fault<ArchReason>>.Failed(ArchSpan.Validated(Point3d.Origin, Point3d.Origin, Vector3d.ZAxis)).Reason);
        Assert.Equal(ArchReason.Degenerate, Expect<Fault<ArchReason>>.Failed(ArchSpan.Validated(Point3d.Origin, new(1d, 0d, 0d), Vector3d.XAxis)).Reason);
        Assert.Equal(ArchReason.Degenerate, Expect<Fault<ArchReason>>.Failed(ArchSpan.Validated(Point3d.Origin, new(1d, 0d, 0d), Vector3d.Zero)).Reason);
    }

    // --- [PROFILES]

    [Theory]
    [InlineData(nameof(Arch.Semicircular))]
    [InlineData(nameof(Arch.Segmental))]
    [InlineData(nameof(Arch.Horseshoe))]
    [InlineData(nameof(Arch.PointedHorseshoe))]
    [InlineData(nameof(Arch.Equilateral))]
    [InlineData(nameof(Arch.Lancet))]
    [InlineData(nameof(Arch.Drop))]
    [InlineData(nameof(Arch.ThreeCenteredOgee))]
    [InlineData(nameof(Arch.ReverseOgee))]
    [InlineData(nameof(Arch.Tented))]
    [InlineData(nameof(Arch.FourCenteredOgee))]
    [InlineData(nameof(Arch.BasketHandle))]
    [InlineData(nameof(Arch.Depressed))]
    [InlineData(nameof(Arch.Tudor))]
    [InlineData(nameof(Arch.Persian))]
    [InlineData(nameof(Arch.Keel))]
    [InlineData(nameof(Arch.Cinquefoil))]
    [InlineData(nameof(Arch.Trefoil))]
    [InlineData(nameof(Arch.Multifoil))]
    [InlineData(nameof(Arch.Parabolic))]
    [InlineData(nameof(Arch.Elliptical))]
    public async Task ProfilesTraverseTheSpringingsAndCrownOnATiltedPlane(string name) {
        ArchChoice choice = ArchChoice.First(Arch.Items.Single(type => type.Key.Equals(name, StringComparison.Ordinal)));
        ArchSpan span = ArchSpan.Validated(new(2d, 3d, 4d), new(2d, 11d, 10d), Vector3d.XAxis).ThrowIfFail();
        Interval rises = choice.Construction.RiseRatios;
        double ratio = rises.IsSingleton ? rises.T0 : double.IsFinite(rises.T1) ? rises.Mid : rises.T0 + 0.7;
        ArchState state = new(choice, span, -10d * ratio, ArchForm.Profile, ArchBody.Proportioned(10d));
        using GeometryBase geometry = await RhinoHost.RunAsync(state.Form.Geometry(s_tolerance, state));
        Curve profile = Assert.IsType<Curve>(geometry, exactMatch: false);
        Assert.True(profile.IsValidWithLog(out string log), log);
        Assert.False(profile.IsClosed);
        Assert.InRange(profile.PointAtStart.DistanceTo(span.Start), 0d, s_tolerance.Absolute);
        Assert.InRange(profile.PointAtEnd.DistanceTo(span.End), 0d, s_tolerance.Absolute);
        Assert.InRange(profile.PointAtNormalizedLength(0.5).DistanceTo(span.Frame.Origin + (span.Frame.YAxis * state.Rise)), 0d, s_tolerance.Absolute);
        Assert.All(Range(0, 21), at => Assert.InRange(double.Abs(span.Frame.DistanceTo(profile.PointAtNormalizedLength(at / 20d))), 0d, s_tolerance.Absolute));
    }

    [Fact]
    public async Task ParabolaAndEllipsePassThroughTheirAnalyticInteriorPoints() {
        ArchSpan span = ArchSpan.Validated(new(-5d, 0d, 0d), new(5d, 0d, 0d), Vector3d.ZAxis).ThrowIfFail();
        ArchState parabola = new(ArchChoice.First(Arch.Parabolic), span, 4d, ArchForm.Profile, ArchBody.Proportioned(10d));
        ArchState ellipse = parabola with { Choice = ArchChoice.First(Arch.Elliptical) };
        using Curve parabolicCurve = Assert.IsType<Curve>(await RhinoHost.RunAsync(parabola.Form.Geometry(s_tolerance, parabola)), exactMatch: false);
        using Curve ellipticalCurve = Assert.IsType<Curve>(await RhinoHost.RunAsync(ellipse.Form.Geometry(s_tolerance, ellipse)), exactMatch: false);
        Point3d quarterParabola = new(2.5, 3d, 0d);
        Point3d quarterEllipse = new(2.5, 2d * Math.Sqrt(3d), 0d);
        Assert.True(parabolicCurve.ClosestPoint(quarterParabola, out double p));
        Assert.True(ellipticalCurve.ClosestPoint(quarterEllipse, out double e));
        Assert.InRange(parabolicCurve.PointAt(p).DistanceTo(quarterParabola), 0d, s_tolerance.Absolute);
        Assert.InRange(ellipticalCurve.PointAt(e).DistanceTo(quarterEllipse), 0d, s_tolerance.Absolute);
    }

    // --- [STONES]

    [Theory]
    [InlineData(1, 2d)]
    [InlineData(4, 2d)]
    [InlineData(5, -2d)]
    public async Task SemicircularBodyContainsExactlyTheRequestedClosedStonesAndAnnularVolume(int count, double depth) {
        ArchState state = Circular(ArchBody.Validated(1d, depth, count, None).ThrowIfFail());
        using Brep body = Assert.IsType<Brep>(await RhinoHost.RunAsync(state.Form.Geometry(s_tolerance, state)));
        Assert.True(body.IsValidTopology(out string topology), topology);
        Assert.True(body.IsValidGeometry(out string geometry), geometry);
        Brep[] stones = body.GetConnectedComponents();
        Assert.True(body.IsSolid);
        Assert.Equal(count is 1 ? 0 : count, stones.Length);
        Assert.All(stones, static stone => {
            using Brep owned = stone;
            Assert.True(owned.IsValidWithLog(out string log), log);
            Assert.True(owned.IsSolid);
        });
        Assert.Equal(11d * Math.PI, body.GetVolume(), 11d * Math.PI * s_tolerance.Relative);
        BoundingBox bounds = body.GetBoundingBox(accurate: true);
        Assert.Equal(Math.Min(0d, depth), bounds.Min.Z, s_tolerance.Absolute);
        Assert.Equal(Math.Max(0d, depth), bounds.Max.Z, s_tolerance.Absolute);
    }

    [Fact]
    public async Task ProjectedDoubleWidthKeystoneIsTheOnlyStoneReachingTheRaisedCrown() {
        ArchState state = Circular(ArchBody.Validated(1d, 2d, 4, Some(Keystone.Validated(2d, 1d).ThrowIfFail())).ThrowIfFail());
        using Brep body = await RhinoHost.RunAsync(ArchGeometry.Body(s_tolerance, state));
        Brep[] stones = body.GetConnectedComponents();
        Assert.Equal(5, stones.Length);
        BoundingBox[] bounds = [.. stones.Select(static stone => {
            using Brep owned = stone;
            Assert.True(owned.IsSolid);
            return owned.GetBoundingBox(accurate: true);
        })];
        BoundingBox central = Assert.Single(bounds, static box => box.Max.Y > 6d + s_tolerance.Absolute);
        Assert.Equal(7d, central.Max.Y, s_tolerance.Absolute);
        Assert.Equal(-3.5, central.Min.X, s_tolerance.Absolute);
        Assert.Equal(3.5, central.Max.X, s_tolerance.Absolute);
    }

    [Fact]
    public async Task BodyWithConcaveRingAtItsRadiusFailsBeforeProducingStones() {
        ArchState state = Circular(ArchBody.Validated(5d, 2d, 5, None).ThrowIfFail()) with { Choice = ArchChoice.First(Arch.Tented) };
        Assert.Equal(ArchReason.RingThick, (await Expect<Fault<ArchReason>>.FailAsync(ArchGeometry.Body(s_tolerance, state))).Reason);
    }

    // --- [FIXTURES]

    private static readonly Tolerances s_tolerance = Tolerances.Validated(0.001, 0.01, Math.PI / 180d).ThrowIfFail();

    private static ArchState Circular(ArchBody body) =>
        new(ArchChoice.First(Arch.Semicircular), ArchSpan.Validated(new(-5d, 0d, 0d), new(5d, 0d, 0d), Vector3d.ZAxis).ThrowIfFail(), 5d, ArchForm.Body, body);
}
