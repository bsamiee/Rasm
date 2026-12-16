using Rasm.Imaging.Quantization;
using Rasm.Testing;
using Xunit;

namespace Rasm.Imaging.Tests;

public sealed class QuantizationAndDitherTests {
    [Theory]
    [InlineData(0f)]
    [InlineData(-1f)]
    [InlineData(float.NaN)]
    [InlineData(float.PositiveInfinity)]
    public void APosterizationCellMustHaveFinitePositiveArea(float pitch)
        => Expect.FailedReason(QuantizationScheme.Posterized.Validated(Quantizer.Validated(8).ThrowIfFail(), 1f, 0.5f, pitch), ImagingReason.Range);

    public static TheoryData<string, float> Diffusion
        => [
            (Dither.Atkinson.Key, 0.75f), (Dither.FloydSteinberg.Key, 1f), (Dither.Burkes.Key, 1f),
            (Dither.JarvisJudiceNinke.Key, 1f), (Dither.Sierra2.Key, 1f), (Dither.Sierra3.Key, 1f),
            (Dither.SierraLite.Key, 1f), (Dither.StevensonArce.Key, 1f), (Dither.Stucki.Key, 1f),
        ];

    [Theory]
    [MemberData(nameof(Diffusion))]
    public void DiffusionSendsItsErrorBudgetOnlyToPixelsStillToBeWritten(string methodKey, float budget) {
        Assert.True(Dither.TryGet(methodKey, out Dither? method));
        DiffusionKernel kernel = method.Pattern.IfLeft(static _ => throw new InvalidOperationException());
        float[] weights = [.. kernel.Weights.ToArray().Cast<float>()];

        Assert.All(weights.Take(kernel.Offset + 1), static weight => Assert.Equal(0f, weight));
        Assert.All(weights, static weight => Assert.InRange(weight, 0f, 1f));
        Assert.Equal(budget, weights.Sum(), 1e-6f);
    }
}
