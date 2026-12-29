using System.Numerics;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Painting;
using Rasm.Imaging.Pixels;
using Rasm.Testing;
using Xunit;

namespace Rasm.Metal.Tests.Passes;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class PalettesAndGlyphsTests {
    [Fact]
    public async Task PaletteMappingReturnsTheNearestSwatchForEachPosition() {
        PixelExtent extent = PixelExtent.Validated(8, 4).ThrowIfFail();
        Vector4 aubergine = new(0.25f, 0f, 0.75f, 1f);
        Vector4 ochre = new(0.75f, 0.5f, 0.125f, 1f);
        Picture palette = TextureSamples.Pass([aubergine, ochre], PixelExtent.Validated(2, 1).ThrowIfFail()).Opaque;
        Vector4[] pixels = PixelSamples.Create(extent.Width, extent.Height, static sample =>
            sample.X < sample.Y + 1 ? new(0.1875f, 0.0625f, 0.625f, 1f) : new(0.625f, 0.4375f, 0.25f, 1f));
        Picture color = TextureSamples.Pass(pixels, extent).Opaque;
        Picture mapped = new Picture.Quantized(color, new QuantizationScheme.Palettized(palette, Dither.Off, 1f));

        PixelFrame actual = await TestHost.Renderer.Rendered(mapped, extent).RunAsync(TestContext.Current.CancellationToken);

        Vector4[] expected = PixelSamples.Create(extent.Width, extent.Height, sample => sample.X < sample.Y + 1 ? aubergine : ochre);
        Expect.Close(expected, [.. actual.View.Span], 0.01f);
    }

    [Theory]
    [InlineData(2)]
    [InlineData(130)]
    public async Task PaletteReductionUsesNoMoreSwatchesThanItsBudget(int swatches) {
        PixelExtent extent = PixelExtent.Validated(64, 16).ThrowIfFail();
        Picture source = TextureSamples.Pass(PixelSamples.Create(extent.Width, extent.Height, sample =>
            new(sample.X / (float)extent.Width, sample.Y / (float)extent.Height, (sample.X + sample.Y) / (float)(extent.Width + extent.Height), 1f)), extent).Opaque;
        Picture reduced = new Picture.Quantized(source, new QuantizationScheme.Palettized(new PaletteClustering(swatches), Dither.Off, 1f));

        PixelFrame actual = await TestHost.Renderer.Rendered(reduced, extent).RunAsync(TestContext.Current.CancellationToken);

        Vector4[] pixels = [.. actual.View.Span];
        Assert.InRange(pixels.Distinct().Count(), 2, swatches);
    }

    [Fact]
    public async Task ABlankCharacterOwnsAnEmptyTileBeforeTheFollowingGlyph() {
        Tiling.Glyphs glyphs = Tiling.Glyphs.Validated(" I", 16d).ThrowIfFail();

        PixelFrame atlas = await TestHost.Renderer.Rendered(new Picture.Generated(glyphs.Extent, glyphs), glyphs.Extent).RunAsync(TestContext.Current.CancellationToken);

        Vector4[] pixels = [.. atlas.View.Span];
        Assert.All(pixels.Where((_, index) => index % glyphs.Extent.Width < glyphs.Side), static pixel => Assert.Equal(Vector4.Zero, pixel));
        Assert.Contains(pixels.Where((_, index) => index % glyphs.Extent.Width >= glyphs.Side), static pixel => pixel.W > 0.5f);
    }

    [Fact]
    public async Task AGlyphAtlasRejectsADestinationThatEndsInsideACell() {
        Tiling.Glyphs glyphs = Tiling.Glyphs.Validated("AB", 16d).ThrowIfFail();
        PixelExtent cropped = PixelExtent.Validated(glyphs.Extent.Width - 1, glyphs.Extent.Height).ThrowIfFail();

        await Expect.FailReasonAsync(TestHost.Renderer.Rendered(new Picture.Generated(cropped, glyphs), cropped), MetalReason.Mismatch);
    }
}
