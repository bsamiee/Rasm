using System.Numerics;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Testing;
using Xunit;

namespace Rasm.Metal.Tests.Passes;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MaskTests {
    private static readonly MaskKey s_lightness = MaskKey.Lightness(Gamut.StandardRgb);

    [Fact]
    public void SubtractingBeforeMultiplyingChangesWhichLightSurvives() {
        Picture result = BlendingMode.Normal.Composite(Gray(0.25f), Gray(1f), 1f, [
            new Mask(MaskOperation.Multiply, s_lightness, Some(Gray(0.5f)), Inverted: false),
            new Mask(MaskOperation.Subtract, s_lightness, Some(Gray(0.25f)), Inverted: false),
            new Mask(MaskOperation.Multiply, s_lightness, Some(Gray(0.5f)), Inverted: false),
        ]);

        Assert.Equal(0.25f + 0.75f / 8f, Assert.Single(Drawn(result)).X, 1e-5f);
    }

    [Fact]
    public void SubtractingWithoutAMatteReadsTheBackdropAtEachLayer() {
        Mask subtract = new(MaskOperation.Subtract, MaskKey.Value, None, Inverted: false);
        Picture darkened = BlendingMode.Normal.Composite(Gray(0.25f, 0.75f), Gray(0f, 0f), 1f, [subtract]);
        Picture lifted = BlendingMode.Normal.Composite(darkened, Gray(1f, 1f), 1f, [subtract with { Inverted = true }]);

        Expect.Close([new Vector4(new Vector3(31f / 256f), 1f), new Vector4(new Vector3(207f / 256f), 1f)], Drawn(lifted), 1e-5f);
    }

    [Fact]
    public void AddingTwoMasksTakesTheUnionAfterInvertingTheSecond() {
        Picture result = BlendingMode.Normal.Composite(Gray(0f, 0f), Gray(1f, 1f), 1f, [
            new Mask(MaskOperation.Add, s_lightness, Some(Gray(0.25f, 0.75f)), Inverted: false),
            new Mask(MaskOperation.Add, s_lightness, Some(Gray(0.25f, 0.75f)), Inverted: true),
        ]);

        Expect.Close([new Vector4(0.75f, 0.75f, 0.75f, 1f), new Vector4(0.75f, 0.75f, 0.75f, 1f)], Drawn(result), 1e-5f);
    }

    [Fact]
    public void ZeroCoveragePreservesEmissionAndTranslucencyBesideAFullyExposedPixel() {
        Vector4[] pixels = [new(3f, 2f, 1f, 0f), new(0.5f, 0.25f, 0.125f, 0.25f), Vector4.One];
        Picture input = TextureSamples.Pass(pixels);
        Picture graded = BlendingMode.Normal.Mixed(input, input.Exposed(2f), 1f, [new Mask(MaskOperation.Multiply, s_lightness, Some(Gray(0f, 0f, 1f)), Inverted: false)]).IfNone(input);

        Expect.Close([pixels[0], pixels[1], new Vector4(4f, 4f, 4f, 1f)], Drawn(graded), 1e-5f);
    }

    [Fact]
    public void PatchesThatCoverNothingLeaveAnEmptyField()
        => Assert.All(Patched(new Patches(Reach: 0.05f, Share: 0f), PixelExtent.Validated(17, 9).ThrowIfFail()), static pixel => Assert.Equal(Vector4.Zero, pixel));

    [Theory]
    [InlineData(0.25f)]
    [InlineData(0.75f)]
    public void ResolvedPatchesRiseAboveTheShareOfTheAreaTheyState(float share) {
        const float Reach = 0.05f;
        Vector4[] pixels = Patched(new Patches(Reach, share) { Finest = Reach }, PixelExtent.Validated(1024, 1024).ThrowIfFail());
        Assert.Equal(share, (float)pixels.Count(static pixel => pixel.X > 0f) / pixels.Length, 0.05f);
    }

    [Theory]
    [InlineData(0.25f)]
    [InlineData(0.75f)]
    public void FlatPatchesPreserveTheirAreaAcrossPixelScales(float share) {
        Patches patches = new(Reach: 0.05f, share) { Rise = 0f };
        PixelExtent extent = PixelExtent.Validated(256, 256).ThrowIfFail();
        Assert.Equal(share, Patched(patches, extent).Average(static pixel => pixel.X), 0.05f);
        Assert.Equal(share, Patched(patches with { Reach = patches.Finest }, extent).Average(static pixel => pixel.X), 0.05f);
    }

    private static Vector4[] Drawn(Picture picture) => [.. TestHost.Renderer.Rendered(picture).Run().View.Span];

    private static Picture Gray(params float[] levels)
        => TextureSamples.Pass(System.Array.ConvertAll(levels, static level => new Vector4(new Vector3(level), 1f)));

    private static Vector4[] Patched(Patches patches, PixelExtent extent)
        => [.. TestHost.Renderer.Rendered(patches.Drawn(new HashSeed(7, 0, 0)).Measured(extent), extent).Run().View.Span];
}
