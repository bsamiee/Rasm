using System.Numerics;
using Xunit;

namespace Rasm.Masonry.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class RingStabilityTests {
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
