using Rasm.Editing.Values;
using Rasm.Geometry.Curves;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Pixels;
using Rasm.Testing;
using Wacton.Unicolour;
using Xunit;

namespace Rasm.Metal.Tests.Vectors;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class VectorPictureTests {
    private static readonly Unicolour s_red = new(ColourSpace.Rgb, 1d, 0d, 0d);

    private static VectorDrawing.Shape Shape(string outline, VectorInk ink) => new(VectorPath.From(outline).ThrowIfFail(), ink);

    [Fact]
    public async Task AMaskByLightnessWeighsLinearLightByTheLuminanceOfItsPrimariesAsCssDoes() {
        VectorDrawing half = Shape("M0 0H4V4H0Z", new VectorInk.Fill(s_red)) with { Opacity = Fraction.Half };
        VectorDrawing masked = Shape("M0 0H4V4H0Z", new VectorInk.Fill(s_red)) with { Mask = new VectorMask(half) { Key = MaskKey.Lightness(Gamut.StandardRgb) } };

        PixelFrame drawn = await TestHost.Renderer.Rendered(masked.Read(new VectorView(PixelExtent.Validated(4, 4).ThrowIfFail()), VectorReading.Ink)).RunAsync(TestContext.Current.CancellationToken);

        Assert.Equal(0.5f * 0.2126f, drawn.Block[3], 0.002f);
    }
}
