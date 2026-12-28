using Rasm.Editing.Values;
using Xunit;

namespace Rasm.Editing.Tests.Values;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class EmpiricalDistributionTests {
    [Fact]
    public void AShareCountsTheWeightOfTheSamplesItCovers() {
        EmpiricalDistribution exposed = EmpiricalDistribution.Of([(0d, 3d), (10d, 1d)]).ThrowIfFail();

        Assert.Equal(0.75d, exposed.ShareBelow(0d));
        Assert.Equal(4d, exposed.ValueAt(0.85d), tolerance: 1e-12d);
        Assert.Equal(0d, exposed.ValueAt(0.5d));
    }
}
