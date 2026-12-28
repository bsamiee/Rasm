using Rasm.Editing.Properties;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Print;
using Rasm.Imaging.Quantization;
using Rasm.Skia;
using Rasm.Testing;
using Xunit;

namespace Rasm.Imaging.Tests.Print;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class PosterizeTests {
    [Theory]
    [InlineData(0)]
    [InlineData(1)]
    public void PosterizeRejectsFewerThanTwoLevels(int levels)
        => _ = Expect.FailedReason((Posterize.Default with { Levels = levels }).Pass(new PixelPass.Frame(), EffectSamples.Context()), ImagingReason.Range);

    [Fact]
    public void PosterizeAcceptsTwoLevels() => Assert.True((Posterize.Default with { Levels = 2 }).Pass(new PixelPass.Frame(), EffectSamples.Context()).IsSucc);

    [Fact]
    public void PosterizeEditsReachEveryLevelCountItsPassAccepts() {
        Property<Posterize, int> levels = Property.Of(static (Posterize state) => state.Levels);

        Assert.True(levels.Written(Posterize.Default, 257).ThrowIfFail().Pass(new PixelPass.Frame(), EffectSamples.Context()).IsSucc);
        _ = Expect.FailedReason(levels.Written(Posterize.Default, 1), EditingReason.Range);
    }

    [Theory]
    [InlineData(0f)]
    [InlineData(-1f)]
    [InlineData(float.NaN)]
    [InlineData(float.PositiveInfinity)]
    public void APosterizationCellMustHaveFinitePositiveArea(float pitch)
        => Expect.FailedReason(Posterized.Validated(Quantizer.Validated(8).ThrowIfFail(), 1f, 0.5f, pitch), ImagingReason.Range);
}
