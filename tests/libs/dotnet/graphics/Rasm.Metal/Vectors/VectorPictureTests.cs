using Rasm.Editing.Values;
using Rasm.Geometry.Curves;
using Rasm.Imaging;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Color;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Pixels;
using Rasm.Testing;
using Wacton.Unicolour;
using Xunit;

namespace Rasm.Metal.Tests.Vectors;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class VectorPictureTests {
    private const uint Stated = 0x4000_0001;

    private static readonly Unicolour s_red = new(ColourSpace.Rgb, 1d, 0d, 0d);

    private static VectorDrawing.Shape Shape(string outline, VectorInk ink) => new(VectorPath.From(outline).ThrowIfFail(), ink);

    [Fact]
    public async Task EachPixelNamesTheShapeOnTopOfItAsAWholeNumberThatNoMeasurementMixes() {
        CancellationToken token = TestContext.Current.CancellationToken;
        VectorDrawing pieces = new VectorDrawing.Group(
            Shape("M0 0H4V2H0Z", new VectorInk.Fill(s_red)),
            Shape("M4 0H6V2H4Z", new VectorInk.Fill(s_red)) with { Number = Stated },
            Shape("M0 0H1V2H0Z", new VectorInk.Fill(s_red)),
            Shape("M2 0V2", new VectorInk.Stroke(s_red, 2 * VectorDrawing.UserUnit)));
        uint[] row = [3u, 0u, 0u, 1u, Stated, Stated, 0u, 0u];
        uint[] expected = [.. row, .. row];

        PixelFrame named = await TestHost.Renderer.Rendered(pieces.Read(new VectorView(PixelExtent.Validated(8, 2).ThrowIfFail()), VectorReading.Shape)).RunAsync(token);
        PixelFrame again = await TestHost.Renderer.Rendered(Picture.Of(named)).RunAsync(token);

        Assert.All([named, again], frame => {
            Assert.Equal(new PixelContent.Values { Whole = true }, frame.Content);
            Assert.Equal(expected, frame.UInt32Samples.Map(static samples => samples.ToArray().Cast<uint>().ToArray()).IfNone([]));
        });
        _ = await Expect.FailReasonAsync(TestHost.Renderer.Measured(Picture.Of(named).Read(new Measurement.Statistics())), ImagingReason.Unsupported);
    }

    [Fact]
    public async Task AMaskByLightnessWeighsLinearLightByTheLuminanceOfItsPrimariesAsCssDoes() {
        VectorDrawing half = Shape("M0 0H4V4H0Z", new VectorInk.Fill(s_red)) with { Opacity = Fraction.Half };
        VectorDrawing masked = Shape("M0 0H4V4H0Z", new VectorInk.Fill(s_red)) with { Mask = new VectorMask(half) { Key = MaskKey.Lightness(Gamut.StandardRgb) } };

        PixelFrame drawn = await TestHost.Renderer.Rendered(masked.Read(new VectorView(PixelExtent.Validated(4, 4).ThrowIfFail()), VectorReading.Ink)).RunAsync(TestContext.Current.CancellationToken);

        Assert.Equal(0.5f * 0.2126f, drawn.Block[3], 0.002f);
    }
}
