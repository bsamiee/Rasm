using System.Numerics;
using Rasm.Editing.Values;
using Rasm.Geometry.Curves;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Pixels;
using Rasm.Testing;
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

    // --- [LEVELS]

    [Fact]
    public async Task LevelsFindEveryLoopOfAFieldWithMoreOfThemThanItsFirstRoom() {
        PixelExtent extent = PixelExtent.Validated(256, 256).ThrowIfFail();
        Picture dots = extent.Sampled(static p => new Vector4(p.X % 3 is 1 && p.Y % 3 is 1 ? 1f : 0f));

        Seq<(float Level, VectorPath Path)> loops = await new LevelLines(dots, extent, [0.5f]) { Smoothness = 0f }.Traced(TestHost.Renderer).RunAsync(TestContext.Current.CancellationToken);

        Assert.All(loops, static loop => Assert.Equal(0.5f, loop.Level));
        Assert.Equal(85 * 85, loops.Count);
        Assert.Equal(85 * 85, loops.Choose(static loop => loop.Path.Bounds).Map(static box => ((int)(box.Min.X + box.Max.X) / 6, (int)(box.Min.Y + box.Max.Y) / 6)).Distinct().Count);
    }
}
