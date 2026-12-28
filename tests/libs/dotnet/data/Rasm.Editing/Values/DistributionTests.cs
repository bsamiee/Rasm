using CsCheck;
using Rasm.Editing.Values;
using Xunit;

namespace Rasm.Editing.Tests.Values;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class DistributionTests {
    [Fact]
    public void AShareCountsTheWeightOfTheSamplesItCovers() {
        Distribution exposed = Distribution.Of([(0d, 3d), (10d, 1d)]).ThrowIfFail();

        Assert.Equal(0.75d, exposed.ShareBelow(0d));
        Assert.Equal(4d, exposed.ValueAt(0.85d), tolerance: 1e-12d);
        Assert.Equal(0d, exposed.ValueAt(0.5d));
    }

    [Fact]
    public void TheValueAtAShareHasThatShareBelowIt()
        => Gen.Select(Gen.Int[-50, 50].Array[2, 40], Gen.Double[0d, 1d]).Sample(static (values, share) => {
            Distribution spread = Distribution.Of(toSeq(values.Distinct()).Map(static value => (double)value)).ThrowIfFail();
            double covered = double.Max(share, spread.ShareBelow(spread.Least));

            Assert.Equal(covered, spread.ShareBelow(spread.ValueAt(covered)), tolerance: 1e-9d);
        });
}
