using System.Numerics;
using CsCheck;
using Rasm.Geometry.Curves;
using Rasm.Masonry.Arches;
using Rasm.Testing;
using Xunit;

namespace Rasm.Masonry.Tests.Arches;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class RingSectionTests {
    [Theory]
    [InlineData(1d)]
    [InlineData(1.5)]
    public void GothicBackAndRaisedKeyMeetOnTheChosenCompassArc(double taper) {
        ArchShape shape = ArchShape.First(ArchType.Equilateral);
        Assert.All(ArcCorner.Items, corner => {
            RingSection section = new(shape, new ArchRing(0.1, 0.2) { Taper = taper, Corner = corner, Keystone = true, Projection = 0.5 });
            Assert.All(Seq(0d, 0.05), raised => {
                double thickness = 0.1 + raised;
                double peak = corner == ArcCorner.Round ? double.Sqrt(3d) / 2d + thickness : double.Sqrt(double.Pow(1d + thickness, 2d) - 0.25);
                Assert.Equal(peak, section.Outer(1d, raised).Imaginary, 1e-9);
                Assert.Equal(peak, section.Extrados(0.9, 1.1, raised).Max(static at => at.Imaginary), 1e-9);
                if (raised > 0d)
                    Assert.Equal(peak, section.Outline(0d).Max(static at => at.Imaginary), 1e-9);
                Assert.Equal(taper is 1d, section.Rim(raised).Arcs.IsSome);
            });
        });
    }

    [Fact]
    public void HollowCrownedBacksFollowCurvatureAndTallLancetsKeepTheirExactApex() {
        ArchShape tall = ArchShape.First(ArchType.Lancet).Risen(5d);
        RingSection lancet = new(tall, new ArchRing(0.2, 0.2));
        const double Radius = 25.25 + 0.2;
        Assert.Equal(double.Sqrt(Radius * Radius - 24.75 * 24.75), lancet.Outer(1d).Imaginary, 1e-9);

        Assert.All(Seq(ArchType.ThreeCenteredOgee, ArchType.FourCenteredOgee, ArchType.Tented), static type => {
            ArchShape hollow = ArchShape.First(type);
            RingSection section = new(hollow, new ArchRing(0.1, 0.2));
            Assert.True(section.Rim(0d).Arcs.IsSome);
            Assert.Equal(double.Sqrt(3d) / 2d + 0.1, section.Outer(1d).Imaginary, 1e-9);
        });
    }

    [Fact]
    public void JackArchJointsConvergeBelowTheMiddleWhileTheExtradosStaysLevel()
        => Gen.Int[45, 85].Select(Gen.Int[3, 30], Gen.Int[0, 8]).Sample(static (degrees, count, camber) => {
            ArchShape shape = ArchShape.First(ArchType.Flat).Risen(camber / 100d);
            RingSection section = new(shape, new ArchRing(0.1, 0.2) { Count = count, Slope = double.DegreesToRadians(degrees) });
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
            RingSection section = new(ArchShape.First(ArchType.Semicircular), new ArchRing(outer - 0.5, 0.2) { Count = count, Joint = joint });
            Seq<MasonryUnit> units = section.Units(1e-7);
            Assert.Equal(count, units.Count);
            Assert.Equal(count, units.Map(static unit => unit.Element).Distinct().Count);
            Assert.All(units, (unit, stone) => {
                double angle = double.Pi / count - ((stone is 0 ? 0d : 1d) + (stone == count - 1 ? 0d : 1d)) * joint;
                Assert.Equal(4, unit.Face.Shell.Count);
                Assert.Equal((outer * outer - 0.25) * angle / 2d, unit.Face.Area, 1e-9);
                Assert.Equal(stone - count / 2, unit.Address.Place);
                Assert.True(unit.Face.Contains(Complex.FromPolarCoordinates((0.5 + outer) / 2d, double.Pi * (1d - (stone + 0.5) / count))));
            });
        }, iter: 64);

    [Fact]
    public void ABrickAcrossTheBackOfARingKeepsTheClayOutsideOneWallJoint() {
        RingSection section = new(ArchShape.First(ArchType.Semicircular), new ArchRing(0.1, 0.2));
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
        Seq<MasonryUnit> units = new RingSection(ArchShape.First(ArchType.Semicircular), new ArchRing(0.2, 0.2) { Count = 13, Joint = Joint, Rings = 2, Rough = rough, Step = 0.05 }).Units(1e-7);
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
        RingSection section = new(ArchShape.First(ArchType.Semicircular), new ArchRing(0.1, 0.2) { Count = 5, Joint = 0.01 });
        Seq<MasonryUnit> units = section.Units(1e-7, floor: -0.6);
        int rows = (units.Count - 5) / 2;

        Assert.Equal((toSeq(Range(-rows, rows)).Map(static row => new UnitAddress(-1, row)) + toSeq(Range(-2, 5)).Map(static place => new UnitAddress(place, 0))
            + toSeq(Range(-rows, rows)).Rev().Map(static row => new UnitAddress(1, row))).Strict(), units.Map(static unit => unit.Address));
        Assert.All(units, static unit => Assert.Equal(unit.Kind == UnitKind.Jamb, unit.Face.Bounds.Max.Y <= 0d));
        Assert.Equal(0.06 - (2d * rows - 1d) * 0.0005, units.Take(rows).Sum(static unit => unit.Face.Area), 1e-9);
    }
}
