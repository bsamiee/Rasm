using CsCheck;
using Rasm.Imaging.Analysis;
using Xunit;

namespace Rasm.Imaging.Tests.Analysis;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ScopeTests {
    [Fact]
    public void HistogramMassIncludesTheSelectedBinAndIgnoresExposureOfTheCounts()
        => Gen.UInt[1U, 200U].Sample(static weight => Assert.Equal(Some(0.5d), HistogramScale.Cumulative([weight, weight * 3U, weight * 4U], 1)));

    [Fact]
    public void AHistogramWithoutLightHasNoPercentile() => Assert.True(HistogramScale.Cumulative([0U, 0U], 0).IsNone);
}
