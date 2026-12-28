using CsCheck;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Pixels;
using Rasm.Testing;
using Xunit;

namespace Rasm.Imaging.Tests.Analysis;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ScopeTests {
    [Fact]
    public void HistogramMassIncludesTheSelectedBinAndIgnoresExposureOfTheCounts()
        => Gen.Int[1, 200].Sample(static weight => {
            double share = Assert.Single(Scope.Histogram.Cumulative([weight, weight * 3, weight * 4], 1).ToSeq());

            Assert.Equal(0.5d, share);
        });

    [Fact]
    public void AHistogramWithoutLightHasNoPercentile() => Assert.True(Scope.Histogram.Cumulative([0f, 0f], 0).IsNone);
}
