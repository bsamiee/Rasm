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
    private static readonly Picture.Pattern s_blank = new(s_page, Vector4.Zero);
    private static readonly Picture.Frame s_stroked = new();
    private static readonly Picture.Frame s_other = new();
    private static readonly Figure.Curve s_line = new(AxisRange.Validated(0f, 4f).ThrowIfFail(), Samples.Of(Enumerable.Repeat(2f, 3))) {
        Fill = Samples.Of([1f, 1f, 1f, 0f, 0f]),
    };

    private readonly MetalRenderer _renderer = MetalRenderer.Default.Run();

    [Fact]
    public async Task ALongerFloorKeepsItsOwnSpacingUnderTheLine() {
        using ChartBuffers buffers = new(_renderer.Textures);
        ReducedLines lines = buffers.Lines(s_line, new PlotDrawing(s_page, new PlotScale(0f, 4f), new PlotScale(0f, 2f)), new Series("held", s_line)).ThrowIfFail();

        Picture band = lines.Band(s_blank, 0, PlotResponse.Color(Vector4.One), lower: 1).ThrowIfFail();
        PixelFrame drawn = await _renderer.Rendered(band).RunAsync(TestContext.Current.CancellationToken);
        ReadOnlySpan<Vector4> bottom = drawn.View.Span.GetRowSpan(drawn.Size.Height - 1);

        Assert.Equal(s_page, drawn.Size);
        Expect.Coverage(1f, drawn.View.Span.GetRowSpan(1), 1e-3f);
        Expect.Coverage(0f, bottom[..4], 1e-3f);
        Expect.Coverage(1f, bottom[6..], 1e-3f);
    }

    [Theory]
    [InlineData(1, true)]
    [InlineData(2, false)]
    [InlineData(3, true)]
    [InlineData(5, true)]
    public void AFloorTooShortForItsLineIsLeftToTheOtherDrawing(int samples, bool held) {
        using ChartBuffers buffers = new(_renderer.Textures);
        Chart chart = new(new Series("held", s_line with { Fill = Samples.Of(Enumerable.Repeat(1f, samples)) }));

        Fin<Picture> drawn = buffers.Drawn(chart, new QuantityFormat(CultureInfo.InvariantCulture), s_page, s_blank, static (_, _) => (Vector4.One, 1f, 1f),
            static (_, _, _, _) => s_stroked, static (_, _, _) => s_other);

        Assert.Same(held ? s_stroked : s_other, drawn.ThrowIfFail());
    }

    public void Dispose() => _renderer.Dispose();
}
