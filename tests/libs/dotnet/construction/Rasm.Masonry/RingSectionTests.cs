using System.Numerics;
using CsCheck;
using Rasm.Geometry.Curves;
using Rasm.Testing;
using Xunit;

namespace Rasm.Masonry.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class RingSectionTests {
    private static RingSection Laid(ArchType type, ArchRing ring) => RingSection.Of(ArchShape.First(type), ring).ThrowIfFail();

    public static TheoryData<ArchRing, MasonryReason> Limits
        => new() {
            { new ArchRing(0d), MasonryReason.RingClosed },
            { new ArchRing(double.NaN), MasonryReason.RingClosed },
            { new ArchRing(0.6), MasonryReason.HollowPassed },
            { new ArchRing(0.1) { Count = 0 }, MasonryReason.NoStone },
            { new ArchRing(0.1) { Count = 101, Keystone = true }, MasonryReason.StonesThin },
            { new ArchRing(0.1) { Keystone = true, KeyWidth = 0.4 }, MasonryReason.KeystoneNarrow },
            { new ArchRing(0.1) { Keystone = true, Projection = -0.1 }, MasonryReason.KeystoneSunk },
            { new ArchRing(0.1) { Joint = -0.01 }, MasonryReason.JointClosed },
            { new ArchRing(0.1) { Joint = 0.2, Rings = 2 }, MasonryReason.JointsWide },
            { new ArchRing(0.1) { Joint = 0.06, Count = 5, Rings = 3 }, MasonryReason.RingsThin },
        };

    [Theory]
    [MemberData(nameof(Limits), DisableDiscoveryEnumeration = true)]
    public void ARingIsRefusedByTheFirstLimitItPasses(ArchRing ring, MasonryReason reason)
        => Expect.FailedReason(RingSection.Of(ArchShape.First(ArchType.Tented), ring), reason);

    [Theory]
    [InlineData(0d, false)]
    [InlineData(95d, true)]
    public void TheAbutmentOfAFlatArchIsRefusedByTheSideItPasses(double degrees, bool steep)
        => Expect.FailedReason(RingSection.Of(ArchShape.First(ArchType.Flat), new ArchRing(0.1) { Slope = double.DegreesToRadians(degrees) }),
            steep ? MasonryReason.AbutmentSteep : MasonryReason.AbutmentFlat);

    public static TheoryData<ArchType, Func<double, double, (double Height, double Fall)>> Curves
        => new() {
            { ArchType.Catenary, static (x, _) => (double.Cosh(1d) - double.Cosh(x), double.Sinh(x)) },
            { ArchType.Parabolic, static (x, drop) => (drop * (1d - x * x), 2d * drop * x) },
            { ArchType.Elliptical, static (x, drop) => (drop * double.Sqrt(1d - x * x), drop * x / double.Sqrt(1d - x * x)) },
        };

    [Theory]
    [MemberData(nameof(Curves), DisableDiscoveryEnumeration = true)]
    public void AtEqualSagTheSoffitAndItsBedsFollowTheEquationOfTheCurve(ArchType type, Func<double, double, (double Height, double Fall)> ordinate) {
        double drop = double.Cosh(1d) - 1d;
        RingSection section = RingSection.Of(ArchShape.First(type).Risen(drop / 2d), new ArchRing(0.05)).ThrowIfFail();
        Assert.All(Enumerable.Range(1, 19), station => {
            Complex at = section.Inner(1d + station / 20d);
            Complex bed = section.Outer(1d + station / 20d) - at;
            (double height, double fall) = ordinate(2d * at.Real, drop);
            Assert.Equal(height / 2d, at.Imaginary, 1e-9);
            Assert.Equal(fall * bed.Imaginary, bed.Real, 1e-9);
        });
    }

    [Theory]
    [InlineData(1d)]
    [InlineData(1.5)]
    public void GothicBackAndRaisedKeyMeetOnTheChosenCompassArc(double taper) {
        Assert.All(ArcCorner.Items, corner => {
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
    }

    [Fact]
    public void HollowCrownedBacksFollowCurvatureAndTallLancetsKeepTheirExactApex() {
        RingSection lancet = RingSection.Of(ArchShape.First(ArchType.Lancet).Risen(5d), new ArchRing(0.2)).ThrowIfFail();
        const double Radius = 25.25 + 0.2;
        Assert.Equal(double.Sqrt(Radius * Radius - 24.75 * 24.75), lancet.Outer(1d).Imaginary, 1e-9);

        Assert.All(Seq(ArchType.ThreeCenteredOgee, ArchType.FourCenteredOgee, ArchType.Tented), static type =>
            Assert.Equal(double.Sqrt(3d) / 2d + 0.1, Laid(type, new ArchRing(0.1)).Outer(1d).Imaginary, 1e-9));
    }

    [Fact]
    public void AKeystoneThatStandsFreeOnALancetIsShortenedToStayInsideTheHollowOfAnOgee() {
        const double Hollow = 0.5;
        ArchRing ring = new(0.4) { Keystone = true, Projection = 0.5 };

        Assert.Equal(0.2, Laid(ArchType.Lancet, ring).Ring.KeyProjection, 1e-9);
        Assert.True(Laid(ArchType.ThreeCenteredOgee, ring).Ring.KeyProjection is > 0d and < Hollow - 0.4);
    }

    [Fact]
    public void JackArchJointsConvergeBelowTheMiddleWhileTheExtradosStaysLevel()
        => Gen.Int[45, 85].Select(Gen.Int[3, 30], Gen.Int[0, 8]).Sample(static (degrees, count, camber) => {
            ArchShape shape = ArchShape.First(ArchType.Flat).Risen(camber / 100d);
            RingSection section = RingSection.Of(shape, new ArchRing(0.1) { Count = count, Slope = double.DegreesToRadians(degrees) }).ThrowIfFail();
            double below = 0.5 / double.TanPi((90d - degrees) / 180d);
            Assert.Equal(count + 1, section.Beds.Count);
            Assert.Equal(camber / 100d, section.Inner(1d).Imaginary, 1e-9);
            Assert.All(section.Beds, along => {
                Complex inner = section.Inner(along);
                Complex outer = section.Outer(along);
                Assert.Equal(0.1, outer.Imaginary, 1e-9);
                Assert.Equal(inner.Real * (below + outer.Imaginary), outer.Real * (below + inner.Imaginary), 1e-9);
            });
        }, iter: 64);

    [Fact]
    public void EachVoussoirIsOneCounterclockwiseAnnularSectorBetweenItsJointsNumberedFromTheCrown()
        => Gen.Int[2, 40].Select(Gen.Int[1, 40], Gen.OneOf(0d, 0.004d)).Sample(static (count, percent, joint) => {
            double outer = 0.5 + percent / 100d;
            RingSection section = Laid(ArchType.Semicircular, new ArchRing(outer - 0.5) { Count = count, Joint = joint });
            Seq<MasonryUnit> units = section.Units(1e-7);
            Assert.Equal(count, units.Count);
            Assert.Equal(count, units.Map(static unit => unit.Element).Distinct().Count);
            Assert.All(units, (unit, stone) => {
                double angle = double.Pi / count - ((stone is 0 ? 0d : 1d) + (stone == count - 1 ? 0d : 1d)) * joint;
                Assert.Equal(4, unit.Face.Shell.Count);
                Assert.Equal((outer * outer - 0.25) * angle / 2d, unit.Face.Area, 1e-9);
                Assert.Equal(stone - count / 2, unit.Address.Place);
                Assert.True(unit.Face.Contains(Complex.FromPolarCoordinates((0.5 + outer) / 2d, double.Pi * (1d - (stone + 0.5) / count))));
                Assert.Equal(0.5 * angle, unit.Lengths.Intrados, 1e-9);
                Assert.Equal(outer * angle, unit.Lengths.Extrados, 1e-9);
            });
        }, iter: 64);

    [Fact]
    public void ABrickAcrossTheBackOfARingKeepsTheClayOutsideOneWallJoint() {
        RingSection section = Laid(ArchType.Semicircular, new ArchRing(0.1));
        const double Reach = 0.5 + 0.1 + 0.01;
        ArcPolygon cut = Assert.Single(ArcPolygon.Rectangle(0d, 0d, 1d, 1d).Difference(section.Opening(0.01, 1e-7), 1e-7));
        Assert.Equal(1d - double.Pi * Reach * Reach / 4d, cut.Area, 1e-9);
        ArcVertex sawn = Assert.Single(cut.Shell, static corner => corner.IsCut);
        Expect.Close(new Complex(0d, Reach), sawn.Position, 1e-9);
        Assert.Equal(-double.Tan(double.Pi / 8d), sawn.Bulge, 1e-9);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void AnOuterRingTakesMoreVoussoirsOfTheSameWidthAndWholeBricksLeaveTheirWedgeToTheJoint(bool rough) {
        const double Joint = 0.004;
        const double Thick = (0.2 - Joint) / 2d;
        Seq<MasonryUnit> units = Laid(ArchType.Semicircular, new ArchRing(0.2) { Count = 13, Joint = Joint, Rings = 2, Rough = rough, Step = 0.05 }).Units(1e-7);
        Assert.All(Seq((Ring: 0, Radius: 0.5, Count: 13), (Ring: 1, Radius: 0.5 + Thick + Joint, Count: 16)), row => {
            Seq<MasonryUnit> ring = units.Filter(unit => unit.Address.Course == row.Ring).Strict();
            Assert.Equal(row.Count, ring.Count);
            Assert.All(ring, (unit, stone) => {
                int joints = (stone is 0 ? 0 : 1) + (stone == row.Count - 1 ? 0 : 1);
                double angle = double.Pi / row.Count - joints * Joint / (2d * row.Radius);
                double outer = row.Radius + Thick;
                Assert.Equal(rough ? row.Radius * Thick * double.Sin(angle) : (outer * outer - row.Radius * row.Radius) * angle / 2d, unit.Face.Area, 1e-6);
                Assert.Equal((row.Ring - 1) * 0.05, unit.Kind.Projection, 1e-12);
            });
        });
    }

    [Fact]
    public void AStiltedRingIsNumberedUpItsLeftJambOverTheArchAndDownTheRight() {
        RingSection section = Laid(ArchType.Semicircular, new ArchRing(0.1) { Count = 5, Joint = 0.01 });
        Seq<MasonryUnit> units = section.Units(1e-7, floor: -0.6);
        int rows = (units.Count - 5) / 2;

        Assert.Equal((toSeq(Range(-rows, rows)).Map(static row => new UnitAddress(-1, row)) + toSeq(Range(-2, 5)).Map(static place => new UnitAddress(place, 0))
            + toSeq(Range(-rows, rows)).Rev().Map(static row => new UnitAddress(1, row))).Strict(), units.Map(static unit => unit.Address));
        Assert.All(units, static unit => Assert.Equal(unit.Kind == UnitKind.Jamb, unit.Face.Bounds.Max.Y <= 0d));
        Assert.Equal(0.06 - (2d * rows - 1d) * 0.0005, units.Take(rows).Sum(static unit => unit.Face.Area), 1e-9);
    }
}
