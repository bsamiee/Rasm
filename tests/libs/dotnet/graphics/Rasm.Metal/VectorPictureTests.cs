using Rasm.Editing.Values;
using Rasm.Geometry.Curves;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Pixels;
using Wacton.Unicolour;
using Xunit;

namespace Rasm.Metal.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class VectorPictureTests {
    [Fact]
    public async Task AMaskByLightnessWeighsLinearLightByTheLuminanceOfItsPrimariesAsCssDoes() {
        VectorDrawing.Shape red = new(VectorPath.From("M0 0H4V4H0Z").ThrowIfFail(), new Unicolour(ColourSpace.Rgb, 1d, 0d, 0d));
        VectorDrawing masked = red with { Mask = new VectorMask(red with { Opacity = Fraction.Half }) { Key = MaskKey.Lightness(Gamut.StandardRgb) } };

        PixelFrame drawn = await TestHost.Renderer.Rendered(new VectorView(masked, PixelExtent.Validated(4, 4).ThrowIfFail()).Picture()).RunAsync(TestContext.Current.CancellationToken);

        Assert.Equal(0.5f * 0.2126f, drawn.Block[3], 0.002f);
    }
}
