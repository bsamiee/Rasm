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

    public static TheoryData<Dither, float> Diffusion => new() {
        { Dither.Atkinson, 0.75f }, { Dither.FloydSteinberg, 1f }, { Dither.Burkes, 1f },
        { Dither.JarvisJudiceNinke, 1f }, { Dither.Sierra2, 1f }, { Dither.Sierra3, 1f },
        { Dither.SierraLite, 1f }, { Dither.StevensonArce, 1f }, { Dither.Stucki, 1f },
    };

    [Theory]
    [MemberData(nameof(Diffusion))]
    public void DiffusionSendsItsErrorBudgetOnlyToPixelsStillToBeWritten(Dither method, float budget) {
        DiffusionKernel kernel = method.Pattern.IfLeft(static _ => throw new InvalidOperationException());
        float[] weights = kernel.Weights.ToArray().Cast<float>().ToArray();

        Assert.All(weights.Take(kernel.Offset + 1), static weight => Assert.Equal(0f, weight));
        Assert.All(weights, static weight => Assert.InRange(weight, 0f, 1f));
        Assert.Equal(budget, weights.Sum(), 1e-6f);
    }
}
