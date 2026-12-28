using System.Numerics;
using Rasm.Imaging;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Testing;
using Xunit;

namespace Rasm.Metal.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class FourierTests {
    public static TheoryData<WrapMode, int, int, int> AsymmetricBorders { get; } = new() {
        { WrapMode.Black, 7, 11, 156 },
        { WrapMode.Black, 8, 11, 184 },
        { WrapMode.Clamp, 5, 35, 115 },
        { WrapMode.Clamp, 8, 35, 208 },
        { WrapMode.Periodic, 5, 115, 104 },
        { WrapMode.Periodic, 8, 187, 188 },
        { WrapMode.Mirror, 5, 51, 114 },
        { WrapMode.Mirror, 8, 51, 207 },
    };

    [Theory]
    [MemberData(nameof(AsymmetricBorders), DisableDiscoveryEnumeration = true)]
    public void AnAsymmetricPointSpreadConvolvesWithoutFlippingTheTapsOrLosingTheOuterColumns(
        WrapMode border, int width, int firstNumerator, int lastNumerator) {
        PixelExtent extent = PixelExtent.Validated(width, 3).ThrowIfFail();
        PixelExtent spreadExtent = PixelExtent.Validated(5, 1).ThrowIfFail();
        Vector4[] input = PixelSamples.Create(width, extent.Height, static p => new Vector4(p.X + 1f, p.Y + 1f, 0f, 1f));
        Vector4[] taps = [new(1f), new(2f), new(4f), new(8f), new(16f)];
        Picture convolved = new Picture.Convolved(TextureSamples.Pass(input, extent), TextureSamples.Pass(taps, spreadExtent), border);

        PixelFrame actual = TestHost.Renderer.Rendered(convolved, extent).Run();

        float[] expected = [firstNumerator / 31f, 57f / 31f, lastNumerator / 31f];
        float[] columns = [actual.View.Span[1, 0].X, actual.View.Span[1, 2].X, actual.View.Span[1, width - 1].X];
        Expect.Close(expected, columns, 1e-4f);
    }

    public static TheoryData<PointSpread> OpticalSpreads { get; } = [
        new PointSpread.Veiling(0.05d),
        new PointSpread.Diffraction(Iris.Create(6, 0d, 0.2d, 0d, 1d), 2d, Gamut.StandardRgb),
    ];

    [Theory]
    [MemberData(nameof(OpticalSpreads), DisableDiscoveryEnumeration = true)]
    public void PeriodicOpticalSpreadRedistributesAnImpulseAndConservesEnergyInEveryChannel(PointSpread spread) {
        PixelExtent extent = PixelExtent.Validated(16, 12).ThrowIfFail();
        Vector4 energy = new(2f, 0.75f, 0.25f, 1f);
        Vector4[] input = PixelSamples.Create(extent.Width, extent.Height, p => p is { X: 4, Y: 7 } ? energy : Vector4.UnitW);
        Picture convolved = spread.Convolved(TextureSamples.Pass(input, extent), extent, WrapMode.Periodic).ThrowIfFail();

        PixelFrame actual = TestHost.Renderer.Rendered(convolved, extent).Run();

        Vector4[] texels = [.. actual.View.Span];
        Vector3 total = texels.Aggregate(Vector3.Zero, static (sum, pixel) => sum + pixel.AsVector3());
        Expect.Close(energy.AsVector3(), total, 0.01);
        Assert.InRange(actual.View.Span[7, 4].X, 0f, 0.99f * energy.X);
    }

    [Fact]
    public void ZeroSpectralDensityLeavesAnEmptyFieldWithoutDividingByZero() {
        PixelExtent extent = PixelExtent.Validated(17, 9).ThrowIfFail();
        HashSeed seed = new(7, 0, 0);
        Picture empty = new Picture.Generated(extent, new ProceduralField.Spectral(2d, 1d, 0d, seed));

        PixelFrame actual = TestHost.Renderer.Rendered(empty, extent).Run();

        Assert.All(actual.Block.ToArray(), static channel => Assert.Equal(0f, channel));
    }

    [Theory]
    [InlineData(0.25d, 192)]
    [InlineData(0.75d, 64)]
    public void SpectralDensitySelectsTheRequestedShareOfTexels(double density, int zeroCount) {
        PixelExtent extent = PixelExtent.Validated(16, 16).ThrowIfFail();
        Picture field = new Picture.Generated(extent, new ProceduralField.Spectral(2d, 1d, density, new HashSeed(7, 0, 0)));

        PixelFrame actual = TestHost.Renderer.Rendered(field, extent).Run();

        Vector4[] texels = [.. actual.View.Span];
        float[] levels = [.. texels.Select(static pixel => pixel.X)];
        Assert.Equal(zeroCount, levels.Count(static level => level is 0f));
        Assert.Equal(1f, levels.Max(), 1e-5f);
    }
}
