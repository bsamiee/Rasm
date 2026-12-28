using System.Numerics;
using CsCheck;
using Rasm.Geometry.Curves;
using Rasm.Masonry.Arches;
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
}
