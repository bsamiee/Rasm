using CsCheck;
using Rasm.Imaging.Filters;
using Rasm.Testing;
using Xunit;

namespace Rasm.Imaging.Tests.Filters;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class GaussianTests {
    [Fact]
    public void GaussianBlurPreservesConstantLightWithoutMovingItsCentroid()
        => Gen.Int[1, 32].Sample(static sigma => {
            ImmutableArray<double> weights = ImageFilter.Gaussian.Weights(sigma).ThrowIfFail();

            Assert.Equal(1d, weights.Sum(), 1e-12d);
            Assert.Equal(0d, weights.Select((weight, i) => weight * (i - (weights.Length - 1) / 2d)).Sum(), 1e-12d);
            Assert.Equal(double.Exp(-0.5d), weights[weights.Length / 2 + sigma] / weights[weights.Length / 2], 1e-10d);
        });

    [Fact]
    public void FilteringIndependentNoisePreservesItsVariance()
        => Gen.Int[1, 128].Sample(static quarters => {
            ImmutableArray<double> weights = ImageFilter.Gaussian.Weights(quarters / 4d, norm: 2d).ThrowIfFail();

            Assert.Equal(1d, weights.Sum(static weight => weight * weight), 1e-12d);
        });

    [Fact]
    public void ZeroBlurLeavesOnlyTheOriginalSample() => Assert.Equal([1d], ImageFilter.Gaussian.Weights(0d).ThrowIfFail());

    [Theory]
    [InlineData(-0.5d)]
    [InlineData(double.NaN)]
    [InlineData(double.PositiveInfinity)]
    [InlineData(double.MaxValue)]
    public void AnUnrepresentableBlurCannotAllocateAKernel(double sigma) => Expect.FailedReason(ImageFilter.Gaussian.Weights(sigma), ImagingReason.Range);
}
