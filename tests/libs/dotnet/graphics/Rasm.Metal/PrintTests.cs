using System.Numerics;
using Rasm.Imaging;
using Rasm.Imaging.Media;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Print;
using Rasm.Testing;
using Xunit;

namespace Rasm.Metal.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class PrintTests {
    private const float CellsPerSide = 16f;
    private static readonly PixelExtent s_extent = PixelExtent.Validated(256, 256).ThrowIfFail();

    [Theory]
    [InlineData(0.2f)]
    [InlineData(0.5f)]
    [InlineData(0.8f)]
    public void ThePlateCoversTheShareOfPaperItsToneStates(float light) {
        ExposedPlate plate = Assert.Single(Sheet(light).Plates);
        (float tone, _) = Mean(plate.Tones);
        (float covered, bool bits) = Mean(plate.Dots);

        Assert.True(bits);
        Assert.InRange(tone, 0.05f, 0.95f);
        Assert.Equal(tone, covered, 0.02f);
    }

    [Fact]
    public void FaultsOfThePressReachTheProofAndLeaveThePlateClean() {
        PrintedSheet clean = Sheet(0.5f);
        PrintedSheet faulty = clean with {
            Process = clean.Process with { Press = clean.Process.Press with { misregistration = 0.002f, starvation = 0.5f, wear = 5e-5f, ghost = 0.5f } },
        };

        Assert.Equal(Pixels(Assert.Single(clean.Plates).Dots), Pixels(Assert.Single(faulty.Plates).Dots));
        Assert.NotEqual(Pixels(clean.Proof), Pixels(faulty.Proof));
    }

    private static PrintedSheet Sheet(float light) {
        PrintProcess newsprint = MediaTypes.print_process_newsprint with { count = 1u };
        PrintProcess process = newsprint.Screened(static screen => screen with { angle = 0f, least_dot = 0f });
        float texel = (float)UnitsNet.Length.FromInches(1m).Meters.ToDouble() / process.Plates[0].Settings.screen.ruling * CellsPerSide / s_extent.Width;
        return new(TextureSamples.Pass(Enumerable.Repeat(new Vector4(new Vector3(light), 1f), s_extent.Width * s_extent.Height).ToArray(), s_extent), process,
            MediaTypes.paper_sheet_flat, s_extent, texel);
    }

    private static Vector4[] Pixels(Picture pass) => [.. TestHost.Renderer.Rendered(pass, s_extent).Run().View.Span];

    private static (float Mean, bool Bits) Mean(Picture pass) {
        Vector4[] pixels = Pixels(pass);
        return (pixels.Average(static pixel => pixel.X), pixels.All(static pixel => pixel.X is 0f or 1f));
    }
}
