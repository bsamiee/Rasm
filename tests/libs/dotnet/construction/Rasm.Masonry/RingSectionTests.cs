using System.Numerics;
using CsCheck;
using Rasm.Geometry.Curves;
using Rasm.Testing;
using Xunit;

namespace Rasm.Masonry.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class RingSectionTests {
    [Fact]
    public void ARingIsRefusedByTheLimitItPassesAndNotByOneBesideIt() {
        static Fin<RingSection> Of(ArchType type, ArchRing ring) => RingSection.Of(ArchShape.First(type), ring);
        Expect.FailedReason(Of(ArchType.Semicircular, new ArchRing(0d)), MasonryReason.RingClosed);
        Expect.FailedReason(Of(ArchType.Semicircular, new ArchRing(0.1) { Count = 0 }), MasonryReason.NoStone);
        Expect.FailedReason(Of(ArchType.Flat, new ArchRing(0.1) { Count = 1, Keystone = true }), MasonryReason.KeystoneAlone);
        Expect.FailedReason(Of(ArchType.Semicircular, new ArchRing(0.1) { Count = 101, Keystone = true }), MasonryReason.StonesThin);
        Expect.FailedReason(Of(ArchType.Semicircular, new ArchRing(0.1) { Keystone = true, KeyWidth = 0.4 }), MasonryReason.KeystoneNarrow);
        Expect.FailedReason(Of(ArchType.Semicircular, new ArchRing(0.1) { Keystone = true, Projection = -0.1 }), MasonryReason.KeystoneSunk);
        Expect.FailedReason(Of(ArchType.Semicircular, new ArchRing(0.1) { Joint = -0.01 }), MasonryReason.JointClosed);
        Expect.FailedReason(Of(ArchType.Flat, new ArchRing(0.1) { Slope = 2d }), MasonryReason.AbutmentSteep);
    }

    [Fact]
    public void AKeelRefusesAnOffsetThatWouldEraseItsHollowQuarterCircle()
        => Assert.All(Seq(new ArchRing(0.25), new ArchRing(0.1) { Taper = 2.5 }), static ring =>
            Expect.FailedReason(RingSection.Of(ArchShape.First(ArchType.Keel), ring), MasonryReason.HollowPassed));

    public static TheoryData<ArchType, Func<double, double, (double Height, double Fall)>> Curves
        => new() {
            { ArchType.Catenary, static (x, _) => (double.Cosh(1d) - double.Cosh(x), double.Sinh(x)) },
            { ArchType.Parabolic, static (x, drop) => (drop * (1d - x * x), 2d * drop * x) },
            { ArchType.Elliptical, static (x, drop) => (drop * double.Sqrt(1d - x * x), drop * x / double.Sqrt(1d - x * x)) },
        };

    [Theory]
    [MemberData(nameof(Curves), DisableDiscoveryEnumeration = true)]
    public void AtEqualSagTheCurveAndItsBedsFollowTheAnalyticProfile(ArchType type, Func<double, double, (double Height, double Fall)> ordinate) {
        double drop = double.Cosh(1d) - 1d;
        Assert.All(Seq(0d, 0.25d, -0.25d), slope => {
            RingSection section = RingSection.Of(ArchShape.First(type).Risen(drop / 2d) with { Slope = slope }, new ArchRing(0.05)).ThrowIfFail();
            Assert.All(Enumerable.Range(1, 39), station => {
                Complex at = section.Inner(station / 20d);
                Complex bed = section.Outer(station / 20d) - at;
                (double height, double fall) = ordinate(2d * at.Real, drop);
                Assert.Equal(height / 2d + slope * at.Real, at.Imaginary, 1e-9);
                Assert.Equal((fall - slope) * bed.Imaginary, bed.Real, 1e-9);
            });
        });
    }

    [Theory]
    [InlineData(1d)]
    [InlineData(1.5)]
    public void GothicBackAndRaisedKeyMeetOnTheChosenCompassArc(double taper) => Assert.All(ArcCorner.Items, corner => {
        RingSection section = Laid(ArchType.Equilateral, new ArchRing(0.1) { Taper = taper, Corner = corner, Keystone = true, Projection = 0.5 });
        Assert.All(Seq(0d, 0.05), raised => {
            double thickness = 0.1 + raised;
            double peak = corner == ArcCorner.Round ? double.Sqrt(3d) / 2d + thickness : double.Sqrt(double.Pow(1d + thickness, 2d) - 0.25);
            Assert.Equal(peak, section.Outer(1d, raised).Imaginary, 1e-9);
            Assert.Equal(peak, section.Extrados(0.9, 1.1, raised).Max(static at => at.Imaginary), 2e-5);
            if (raised > 0d)
                Assert.Equal(peak, section.Outline(0d).Max(static at => at.Imaginary), 2e-5);
        });
    });

    [Fact]
    public void HollowCrownedBacksFollowCurvatureAndTallLancetsKeepTheirExactApex() {
        RingSection lancet = RingSection.Of(ArchShape.First(ArchType.Lancet).Risen(5d), new ArchRing(0.2)).ThrowIfFail();
        const double Radius = 25.25 + 0.2;
        Assert.Equal(double.Sqrt(Radius * Radius - 24.75 * 24.75), lancet.Outer(1d).Imaginary, 1e-9);

        Assert.All(Seq(ArchType.ThreeCenteredOgee, ArchType.FourCenteredOgee, ArchType.Tented), static type =>
            Assert.Equal(double.Sqrt(3d) / 2d + 0.1, Laid(type, new ArchRing(0.1)).Outer(1d).Imaginary, 1e-9));
    }

    [Fact]
    public void AKeelWithARaisedKeystonePastItsHollowHaunchKeepsTheRadiusOfItsCrown() {
        const double CrownRadius = 0.5 + 0.35;
        RingSection section = Laid(ArchType.Keel, new ArchRing(0.2) { Keystone = true, Projection = 0.75 });
        Assert.Equal(0.25 + double.Sqrt(CrownRadius * CrownRadius - 0.0625), section.Outer(1d, section.Ring.KeyProjection).Imaginary, 1e-9);
    }

    [Fact]
    public void SwitchingAKeystonedLancetIntoAnOgeeClampsItsProjectionInsideTheHollowCenter() {
        ArchRing ring = new(0.4) { Keystone = true, Projection = 0.5 };
        Assert.Equal(0.2, Laid(ArchType.Lancet, ring).Ring.KeyProjection, 1e-9);
        ArchRing clamped = Laid(ArchType.ThreeCenteredOgee, ring).Ring;
        Assert.Equal(0.4, clamped.Crown, 1e-9);
        Assert.Equal(0.09, clamped.KeyProjection, 1e-9);
    }

    [Fact]
    public void ASteppedBackKeepsTheSmoothSpringerLengthForItsStiltCourses() {
        const double Floor = -0.825;
        ArchRing ring = new(0.1) { CourseHeight = 0.05 };
        RingSection section = RingSection.Of(ArchShape.First(ArchType.Semicircular), ring, floor: Floor).ThrowIfFail();
        double length = double.Pi * (0.5 + ring.Crown) / ring.Count;
        Assert.Equal(length, section.Stones[0].Lengths.Extrados, RingSection.Drawn);
        Seq<MasonryUnit> jambs = section.Units(RingSection.Drawn, Floor).Filter(static unit => unit.Kind.Is(UnitKind.Jamb));
        Assert.Equal(12, jambs.Count);
        Assert.Equal(6, jambs.Map(static unit => unit.Address.Course).Distinct().Count);
    }

    [Fact]
    public void RingsOfAPointedArchFillItsThicknessUpToThePoint() {
        ArchRing ring = new(0.24) { Count = 21, Orders = [new(), new(), new()] };
        Assert.All(Seq(ring, ring with { CourseHeight = 0.05, Keystone = true, KeySteps = 1 }), static laid => {
            RingSection section = Laid(ArchType.Equilateral, laid);
            Assert.Equal(section.Opening(0d, 1e-7).Area - section.Shape.Profile.Line.Opening(1e-7).Area, section.Units(1e-7).Sum(static unit => unit.Face.Area), 1e-5);
            Assert.All(section.Roof.Zip(section.Roof.Tail), static pair => Assert.NotEqual(pair.First, pair.Second));
        });
    }

    public static TheoryData<int, Seq<int>, Seq<int>> Bonds
        => new() {
            { 2, [2], [1, 1] },
            { 3, [2, 1], [1, 2] },
            { 6, [2, 2, 2], [1, 2, 2, 1] },
        };

    [Theory]
    [MemberData(nameof(Bonds), DisableDiscoveryEnumeration = true)]
    public void ABondedRingTurnsLongBricksAndHeadersAsAtSavannahRosewellAndNorthMainStreet(int headers, Seq<int> atFoot, Seq<int> next) {
        Seq<MasonryUnit> units = Laid(ArchType.Semicircular, new ArchRing(0.3) { Orders = [new() { Headers = headers }] }).Units(1e-6);
        Assert.Equal(atFoot, Lengths(-6));
        Assert.Equal(next, Lengths(-5));
        Assert.Equal(atFoot, Lengths(6));

        Seq<int> Lengths(int place) => units.Filter(unit => unit.Address.Place == place).Map(unit => (int)double.Round(Complex.Abs(unit.Beds[0].Span) * headers / 0.3, MidpointRounding.ToEven)).Strict();
    }

    [Fact]
    public void JackArchJointsConvergeBelowTheMiddleWhileTheExtradosStaysLevel()
        => Gen.Int[45, 85].Select(Gen.Int[3, 30], Gen.Int[0, 8]).Sample(static (degrees, count, camber) => {
            ArchShape shape = ArchShape.First(ArchType.Flat).Risen(camber / 100d);
            RingSection section = RingSection.Of(shape, new ArchRing(0.1) { Count = count, Slope = double.DegreesToRadians(degrees), Joint = 0.001, CourseHeight = 0.05 }).ThrowIfFail();
            double below = 0.5 / double.TanPi((90d - degrees) / 180d);
            Assert.Equal(count + 1, section.Beds.Count);
            Assert.Equal(camber / 100d, section.Inner(1d).Imaginary, 1e-9);
            Assert.All(section.Roof, static at => Assert.Equal(0.1, at.Imaginary, 1e-9));
            Assert.All(section.Beds, along => {
                Complex inner = section.Inner(along);
                Complex outer = section.Outer(along);
                Assert.Equal(0.1, outer.Imaginary, 1e-9);
                Assert.Equal(inner.Real * (below + outer.Imaginary), outer.Real * (below + inner.Imaginary), 1e-9);
            });
        }, iter: 64);

    [Theory]
    [InlineData(9.99, 1)]
    [InlineData(10.01, 0)]
    public void ACompassCenterBeyondTenSpansIsOmittedFromTheJointGuides(double radius, int visible) {
        ArchShape shape = ArchShape.First(ArchType.Horseshoe).Risen(radius + double.Sqrt(radius * radius - 0.25));
        Assert.Equal(radius, shape.Profile.Arcs[0].Radius, 9);
        RingSection section = RingSection.Of(shape, new ArchRing(1d / 12d) { CourseHeight = 0.05 }).ThrowIfFail();
        Assert.Equal(visible, section.JointCenters.Map(static center => center.At).Distinct().Count);
        Expect.Close(section.Outer(0d), section.Roof[0], 1e-9);
        Assert.Equal(double.Ceiling((shape.Rise + section.Ring.Crown) / 0.05) * 0.05, section.Roof.Max(static at => at.Imaginary), 1e-9);
    }

    private static RingSection Laid(ArchType type, ArchRing ring) => RingSection.Of(ArchShape.First(type), ring).ThrowIfFail();
}
