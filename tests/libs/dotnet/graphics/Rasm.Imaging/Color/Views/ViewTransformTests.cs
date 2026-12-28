using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Views;
using Rasm.Testing;
using UnitsNet;
using Xunit;

namespace Rasm.Imaging.Tests.Color.Views;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ViewTransformTests {
    [Theory]
    [InlineData(99.99d)]
    [InlineData(10_000.01d)]
    public void DisplayPeaksOutsideTheRenderingRangeAreRefused(double nits)
        => Expect.FailedReason(new ToneMapping.AcesOutput().Transform(Gamut.Acescg, DisplayDevice.Srgb with { Peak = Luminance.FromNits(nits) }), ImagingReason.Range);

    [Fact]
    public void ARepeatedLegendColorStartsANewBandAfterAnInterveningColor() {
        Seq<(Vector4 Color, float Low, float High)> bands = ViewTransform.Bands([Vector4.UnitX, Vector4.UnitX, Vector4.UnitY, Vector4.UnitX], -3f, 3f);

        Assert.Collection(bands,
            static first => Assert.Equal((Vector4.UnitX, -3f, -1f), first),
            static middle => Assert.Equal((Vector4.UnitY, 1f, 1f), middle),
            static last => Assert.Equal((Vector4.UnitX, 3f, 3f), last));
    }
}
