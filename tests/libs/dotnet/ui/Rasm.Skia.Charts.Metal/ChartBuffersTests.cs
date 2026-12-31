using System.Globalization;
using System.Numerics;
using Rasm.Editing.Quantities;
using Rasm.Imaging;
using Rasm.Imaging.Pixels;
using Rasm.Metal;
using Rasm.Metal.Passes;
using Rasm.Skia.Figures;
using Rasm.Testing;
using Xunit;

namespace Rasm.Skia.Charts.Metal.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ChartBuffersTests : IDisposable {
    private static readonly PixelExtent s_page = PixelExtent.Validated(8, 8).ThrowIfFail();

    private readonly MetalRenderer _renderer = MetalRenderer.Default.Run();

    [Fact]
    public async Task ALongerFloorKeepsItsOwnSpacingUnderTheLine() {
        using ChartBuffers buffers = new(_renderer.Textures);
        Figure.Curve line = Filled(1f, 1f, 1f, 0f, 0f);
        ReducedLines lines = buffers.Lines(line, new PlotDrawing(s_page, new PlotScale(0f, 4f), new PlotScale(0f, 2f)), new Series("held", line)).ThrowIfFail();

        Picture band = lines.Band(s_page.Solid(Vector4.Zero), 0, PlotResponse.Color(Vector4.One), lower: 1).ThrowIfFail();
        PixelFrame drawn = await _renderer.Rendered(band).RunAsync(TestContext.Current.CancellationToken);

        Expect.Close([0f, 0f, 0f, 0f, 1f, 1f], [.. new[] { 0, 1, 2, 3, 6, 7 }.Select(x => drawn.View.Span[7, x].W)], 1e-3f);
        Assert.All(Enumerable.Range(0, s_page.Width), x => Assert.Equal(1f, drawn.View.Span[1, x].W, 1e-3f));
    }

    [Theory]
    [InlineData(1, true)]
    [InlineData(2, false)]
    [InlineData(3, true)]
    [InlineData(5, true)]
    public void AFloorTooShortForItsLineIsLeftToTheOtherDrawing(int samples, bool held) {
        using ChartBuffers buffers = new(_renderer.Textures);
        (Picture stroked, Picture other) = (s_page.Solid(Vector4.One), s_page.Solid(Vector4.UnitW));
        Chart chart = new(new Series("held", Filled([.. Enumerable.Repeat(1f, samples)])));

        Fin<Picture> drawn = buffers.Drawn(chart, new QuantityFormat(CultureInfo.InvariantCulture), s_page, s_page.Solid(Vector4.Zero), static (_, _) => (Vector4.One, 1f, 1f),
            (_, _, _, _) => stroked, (_, _, _) => other);

        Assert.Same(held ? stroked : other, drawn.ThrowIfFail());
    }

    private static Figure.Curve Filled(params float[] floor)
        => new(AxisRange.Validated(0f, 4f).ThrowIfFail(), new Samples(new[] { 2f, 2f, 2f })) { Fill = new Samples(floor) };

    public void Dispose() => _renderer.Dispose();
}
