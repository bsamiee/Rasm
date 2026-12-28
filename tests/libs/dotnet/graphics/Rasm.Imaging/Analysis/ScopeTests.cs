using Rasm.Imaging.Analysis;
using Xunit;

namespace Rasm.Imaging.Tests.Analysis;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ScopeTests {
    [Fact]
    public void ThePercentileOfABinCountsTheBinItselfAndADarkPlaneHasNone() {
        Assert.Equal(Some(0.5d), HistogramScale.Cumulative([1U, 3U, 4U], 1));
        Assert.True(HistogramScale.Cumulative([0U, 0U], 0).IsNone);
    }
}
