using System.Numerics;
using Rasm.Masonry.Arches;
using Rasm.Masonry.Stability;
using Xunit;

namespace Rasm.Masonry.Tests.Stability;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class RingStabilityTests {
    [Fact]
    public void ASlopingSpanStatesTheSamePushWhicheverFootIsTheLower() {
        RingSection section = new(ArchShape.First(ArchType.Semicircular), new ArchRing(0.15, 0.2) { Count = 13 });
        Complex slope = Complex.FromPolarCoordinates(1d, -85d * double.Pi / 180d);
        RingStability right = Assessed(slope);
        RingStability left = Assessed(-Complex.Conjugate(slope));
        Assert.True(right.Stands);
        Assert.Equal(left.Push, right.Push, 1e-4);
        Assert.Equal(left.PushRange.ToFin().ThrowIfFail().Least, right.PushRange.ToFin().ThrowIfFail().Least, 1e-4);

        RingStability Assessed(Complex gravity) => RingStability.Assess(section, None, gravity, TestContext.Current.CancellationToken).ThrowIfFail();
    }
}
