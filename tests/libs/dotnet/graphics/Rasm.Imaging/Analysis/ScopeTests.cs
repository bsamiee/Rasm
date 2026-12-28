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
        => Gen.UInt[1U, 200U].Sample(static weight => {
            double share = Assert.Single(HistogramScale.Cumulative([weight, weight * 3, weight * 4], 1).ToSeq());

            Assert.Equal(0.5d, share);
        });

    [Fact]
    public void AHistogramWithoutLightHasNoPercentile() => Assert.True(HistogramScale.Cumulative([0U, 0U], 0).IsNone);
}
