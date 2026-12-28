using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Video;
using Rasm.Testing;
using Xunit;

namespace Rasm.Imaging.Tests.Video;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class CodecStreamTests {
    [Fact]
    public void ScanlineCountsStartAtOne() {
        Assert.True(ScanLines.TryCreate(1, out _, out _));
        _ = Expect.FailedReason(ScanLines.TryCreate(0, out _, out Fault<ImagingReason>? fault), fault, ImagingReason.Range);
    }

    [Theory]
    [InlineData(2, 2)]
    [InlineData(6, 8)]
    public void AnAspectRatioHalfwayBetweenTwoCodedWidthsRoundsToTheEvenWidth(int lines, int width) {
        EffectContext context = EffectSamples.Context() with { Extent = PixelExtent.Validated(5, 4).ThrowIfFail() };

        EffectGraph graph = EffectSamples.Chain(new CodecStream { Saves = 1, Coded = ScanLines.Create(lines) }).Graph(new Picture.Frame(), context, EffectFiles.Create()).Run();

        Assert.Equal(Some(PixelExtent.Validated(width, lines).ThrowIfFail()), Assert.Single(Saves(graph.Root)).Size);
    }

    private static Seq<JpegSave> Saves(Picture picture)
        => picture switch {
            Picture.Quantized { Scheme: QuantizationScheme.Jpeg { Saves: var saves } } => saves,
            Picture.InputPass pass => Saves(pass.Input),
            _ => [],
        };
}
