using System.Numerics;
using Rasm.Geometry;
using Rasm.Geometry.Statics;
using Rasm.Testing;
using Xunit;

namespace Rasm.Masonry.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class RingStabilityTests {
    [Fact]
    public void TheLimitingDrySemicircleHasAThrustLineOnlyOnTheThickerSide() {
        ArchShape shape = ArchShape.First(ArchType.Semicircular);
        ArchRing ring = new(1d) { Count = ArchRing.MaximumStones };
        CancellationToken token = TestContext.Current.CancellationToken;
        ParameterSpan span = ParameterSpan.Validated(0.004, 0.5).ThrowIfFail();
        double limit = RigidBlockRing.Critical(crown => Section(crown).Bind(static section => section.Loaded()), span, token: token).ThrowIfFail();
        Assert.Equal(0.0568, limit, 0.0001);
        Assert.False(At(limit - 0.0001).Stands);
        Assert.True(At(limit + 0.0001).Stands);

        Fin<RingSection> Section(double crown) => RingSection.Of(shape, ring with { Crown = crown });
        RingStability At(double crown) => Section(crown).Bind(section => section.Assess(token: token)).ThrowIfFail();
    }

    [Fact]
    public void TheMortarLipAndBondedHeadersFitAtTheLeastStandingCrown() {
        ArchShape shape = ArchShape.First(ArchType.Semicircular);
        ArchRing ring = new(0.1) {
            Joint = 0.01, Taper = 0.8,
            Orders = [new() { Headers = 2 }, new() { Strip = true, Thickness = 0.5, Kind = UnitKind.Mortar }],
        };
        CancellationToken token = TestContext.Current.CancellationToken;
        (Option<double> standing, Option<double> central) = RingSection.LeastCrowns(shape, ring, ParameterSpan.Validated(0.004, 0.5).ThrowIfFail(), token: token);
        double least = standing.ToFin().ThrowIfFail();
        Assert.False(At(least - 0.0001).Stands);
        Assert.True(At(least + 0.0001).Stands);
        Assert.True(central.ToFin().ThrowIfFail() > least);

        RingStability At(double crown) => RingSection.Of(shape, ring with { Crown = crown }).Bind(section => section.Assess(token: token)).ThrowIfFail();
    }

    [Fact]
    public void AnInvertedSegmentHasACompressionLineOutsideTheRing() {
        RingSection section = RingSection.Of(ArchShape.First(ArchType.Segmental).Risen(-0.3), new ArchRing(0.8 * 0.1)).ThrowIfFail();
        RingStability hanging = section.Assess(gravity: Complex.ImaginaryOne, token: TestContext.Current.CancellationToken).ThrowIfFail();
        Assert.False(hanging.Stands);
        Assert.NotEmpty(hanging.Line.Departures(ThrustBand.Ring));
    }

    [Theory]
    [InlineData(13, 0.15)]
    [InlineData(12, 2d * ArchProfile.Tolerance)]
    [InlineData(13, 3d * ArchProfile.Tolerance)]
    [InlineData(12, 4d * ArchProfile.Tolerance)]
    public void EachSemicircularStoneCarriesTheWeightAndCentroidOfItsAnnularSector(int count, double thickness) {
        RingSection section = RingSection.Of(ArchShape.First(ArchType.Semicircular), new ArchRing(thickness) { Count = count }).ThrowIfFail();
        Assert.All(section.Stones, static stone => Assert.True(stone.Face.IsSimple(ArchProfile.Tolerance)));
        RigidBlockRing ring = section.Loaded().ThrowIfFail();
        const double Inner = 0.5;
        double outer = Inner + thickness;
        double half = double.Pi / (2d * count);
        double area = half * thickness * (outer + Inner);
        double radius = 2d * (outer * outer + outer * Inner + Inner * Inner) * double.Sin(half) / (3d * (outer + Inner) * half);
        Assert.Equal(count, ring.Blocks.Count);
        Assert.All(ring.Blocks, (block, index) => {
            Load weight = Assert.Single(block);
            Complex center = Complex.FromPolarCoordinates(radius, double.Pi - (2 * index + 1) * half);
            Expect.Close(-area * Complex.ImaginaryOne, weight.Force, 1e-15);
            Expect.Close(center, weight.At, 1e-15 / area);
        });
    }

    [Fact]
    public void ASlopingSpanStatesTheSamePushWhicheverFootIsTheLower() {
        RingSection section = RingSection.Of(ArchShape.First(ArchType.Semicircular), new ArchRing(0.15)).ThrowIfFail();
        Complex slope = Complex.FromPolarCoordinates(1d, -85d * double.Pi / 180d);
        RingStability right = Assessed(slope);
        RingStability left = Assessed(-Complex.Conjugate(slope));
        Assert.True(right.Stands);
        Assert.Equal(left.Push, right.Push, 1e-4);
        Assert.Equal(left.PushRange.ToFin().ThrowIfFail().Least, right.PushRange.ToFin().ThrowIfFail().Least, 1e-4);

        RingStability Assessed(Complex gravity) => section.Assess(gravity: gravity, token: TestContext.Current.CancellationToken).ThrowIfFail();
    }
}
