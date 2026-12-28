using CsCheck;
using Rasm.Imaging.Video;
using Rasm.Testing;
using Xunit;

namespace Rasm.Imaging.Tests.Video;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class VideoSignalTests {
    [Fact]
    public void ASharpVideoEchoDelaysItsShareOfLightByTheRequestedFractionOfAPixel()
        => Gen.Int[-40, 40].Select(Gen.Int[1, 16]).Sample(static sample => {
            (int quarters, int parts) = sample;
            double delay = quarters / 4d;
            float share = parts / 16f;
            ImmutableArray<double> echo = VideoSignal.Echo(0d, delay, share).ThrowIfFail();

            Assert.Equal(1d, echo.Sum(), 1e-12d);
            Assert.Equal(delay * share, echo.Select((weight, i) => weight * (echo.Length / 2 - i)).Sum(), 1e-12d);
        });

    [Fact]
    public void HalationRequiresAtLeastOneScatteringLayer() => Expect.FailedReason(VideoSignal.Halation(new Picture.Frame(), []), ImagingReason.NoSamples);
}
