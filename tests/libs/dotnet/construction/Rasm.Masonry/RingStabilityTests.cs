using System.Numerics;
using Rasm.Masonry.Arches;
using Rasm.Testing;
using Xunit;

namespace Rasm.Masonry.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class RingStabilityTests {
    [Fact]
    public void AnArcadeNamedInPersianIsRefusedArchByArchWhereItsRingIsThinnerThanThePublishedLeast() {
        const double LeastShare = 0.0568;
        const double Ring = 0.2;
        Seq<double> spans = toSeq(Range(0, 40)).Map(static bay => bay % 3 is 0 ? 4.4 : 2.6).Strict();
        Seq<Fin<RingStability>> arcade = spans.Map(static span =>
            from shape in ArchShape.Of("نیم دایره")
            from section in RingSection.Of(shape, new ArchRing(Ring / span) { Count = 41 })
            from assessed in section.Assess(token: TestContext.Current.CancellationToken)
            from standing in assessed.Standing
            select standing).Strict();
        Assert.All(arcade.Zip(spans), static bay => {
            if (Ring / bay.Second < LeastShare)
                Expect.FailedReason(bay.First, MasonryReason.Unstable);
            else
                Assert.True(bay.First.IsSucc);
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
