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

    public static TheoryData<Dither, (int Right, int Down, float Share)[]> PublishedKernels { get; } = new() {
        { Dither.FloydSteinberg, [(1, 0, 7f / 16f), (-1, 1, 3f / 16f), (0, 1, 5f / 16f), (1, 1, 1f / 16f)] },
        { Dither.Atkinson, [(1, 0, 1f / 8f), (2, 0, 1f / 8f), (-1, 1, 1f / 8f), (0, 1, 1f / 8f), (1, 1, 1f / 8f), (0, 2, 1f / 8f)] },
        { Dither.Burkes, [(1, 0, 8f / 32f), (2, 0, 4f / 32f), (-2, 1, 2f / 32f), (-1, 1, 4f / 32f), (0, 1, 8f / 32f), (1, 1, 4f / 32f), (2, 1, 2f / 32f)] },
        {
            Dither.JarvisJudiceNinke, [
                (1, 0, 7f / 48f), (2, 0, 5f / 48f),
                (-2, 1, 3f / 48f), (-1, 1, 5f / 48f), (0, 1, 7f / 48f), (1, 1, 5f / 48f), (2, 1, 3f / 48f),
                (-2, 2, 1f / 48f), (-1, 2, 3f / 48f), (0, 2, 5f / 48f), (1, 2, 3f / 48f), (2, 2, 1f / 48f),
            ]
        },
        { Dither.Sierra2, [(1, 0, 4f / 16f), (2, 0, 3f / 16f), (-2, 1, 1f / 16f), (-1, 1, 2f / 16f), (0, 1, 3f / 16f), (1, 1, 2f / 16f), (2, 1, 1f / 16f)] },
        {
            Dither.Sierra3, [
                (1, 0, 5f / 32f), (2, 0, 3f / 32f),
                (-2, 1, 2f / 32f), (-1, 1, 4f / 32f), (0, 1, 5f / 32f), (1, 1, 4f / 32f), (2, 1, 2f / 32f),
                (-1, 2, 2f / 32f), (0, 2, 3f / 32f), (1, 2, 2f / 32f),
            ]
        },
        { Dither.SierraLite, [(1, 0, 2f / 4f), (-1, 1, 1f / 4f), (0, 1, 1f / 4f)] },
        {
            Dither.StevensonArce, [
                (2, 0, 32f / 200f),
                (-3, 1, 12f / 200f), (-1, 1, 26f / 200f), (1, 1, 30f / 200f), (3, 1, 16f / 200f),
                (-2, 2, 12f / 200f), (0, 2, 26f / 200f), (2, 2, 12f / 200f),
                (-3, 3, 5f / 200f), (-1, 3, 12f / 200f), (1, 3, 12f / 200f), (3, 3, 5f / 200f),
            ]
        },
        {
            Dither.Stucki, [
                (1, 0, 8f / 42f), (2, 0, 4f / 42f),
                (-2, 1, 2f / 42f), (-1, 1, 4f / 42f), (0, 1, 8f / 42f), (1, 1, 4f / 42f), (2, 1, 2f / 42f),
                (-2, 2, 1f / 42f), (-1, 2, 2f / 42f), (0, 2, 4f / 42f), (1, 2, 2f / 42f), (2, 2, 1f / 42f),
            ]
        },
    };

    [Theory]
    [MemberData(nameof(PublishedKernels), DisableDiscoveryEnumeration = true)]
    public void APublishedDiffusionKernelSendsEachShareToItsNamedNeighbor(Dither method, (int Right, int Down, float Share)[] shares) {
        DiffusionKernel kernel = method.Pattern.IfLeft(static _ => throw new InvalidOperationException());
        float[] weights = [.. kernel.Weights.ToArray().Cast<float>()];
        int width = kernel.Weights.Width;

        Expect.Close(
            [.. weights.Index().Select(cell => shares.Where(share => share.Down * width + kernel.Offset + share.Right == cell.Index).Sum(static share => share.Share))],
            weights, 1e-7f);
    }

    public static TheoryData<float[,], int> UnspendableKernels { get; } = new() {
        { new float[,] { { 0f, 1f, 1f }, { 1f, 1f, 1f } }, 1 },
        { new float[,] { { 1f, 0f, 1f }, { 1f, 1f, 1f } }, 1 },
        { new float[,] { { 0f, 0f, 0.5f }, { 0.25f, -0.25f, 0.5f } }, 1 },
        { new float[,] { { 0f, 0f, 0.5f }, { 0.25f, float.PositiveInfinity, 0.0625f } }, 1 },
        { new float[,] { { 0f, 0f, 0f }, { 0f, 0f, 0f } }, 1 },
        { new float[,] { { 0f, 0f, 0.4375f }, { 0.1875f, 0.3125f, 0.0625f } }, 3 },
    };

    [Theory]
    [MemberData(nameof(UnspendableKernels), DisableDiscoveryEnumeration = true)]
    public void ADiffusionKernelRefusesErrorItCannotSpendOnPixelsStillToBeWritten(float[,] weights, int offset) => Expect.FailedReason(DiffusionKernel.Validated(weights, offset), ImagingReason.Range);

    [Fact]
    public void AFourByFourBayerMapRanksItsCellsInThePublishedOrder() {
        float[] thresholds = [.. ThresholdMap.Bayer(4).ThrowIfFail().Thresholds.ToArray().Cast<float>()];

        Expect.Close([0f, 8f, 2f, 10f, 12f, 4f, 14f, 6f, 3f, 11f, 1f, 9f, 15f, 7f, 13f, 5f], [.. thresholds.Select(static threshold => 16f * (threshold + 0.5f) - 0.5f)], 1e-4f);
    }

    [Theory]
    [InlineData(2)]
    [InlineData(3)]
    [InlineData(5)]
    [InlineData(8)]
    public void AnOrderedMapSpendsEachThresholdLevelOnce(int side) {
        float[] thresholds = [.. ThresholdMap.Bayer(side).ThrowIfFail().Thresholds.ToArray().Cast<float>()];

        Expect.Close([.. Enumerable.Range(0, side * side).Select(level => (level + 0.5f) / (side * side) - 0.5f)], [.. thresholds.Order()], 1e-6f);
    }
}
