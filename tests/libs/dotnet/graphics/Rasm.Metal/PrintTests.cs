using System.Drawing;
using System.Numerics;
using CommunityToolkit.HighPerformance;
using Rasm.Imaging;
using Rasm.Imaging.Files;
using Rasm.Imaging.Media;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Print;
using Rasm.Testing;
using Xunit;

namespace Rasm.Metal.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class PrintTests {
    private const float CellsPerSide = 16f;
    private const float DotsPerPixel = 4f;
    private static readonly PixelExtent s_extent = PixelExtent.Validated(256, 256).ThrowIfFail();
    private static readonly float s_inch = (float)UnitsNet.Length.FromInches(1m).Meters.ToDouble();

    [Theory]
    [InlineData(0.2f)]
    [InlineData(0.5f)]
    [InlineData(0.8f)]
    public void ThePlateCoversTheShareOfPaperItsToneStates(float light) {
        PrintedSheet sheet = Sheet(light);
        float tone = Pixels(Assert.Single(sheet.Separations).Tones).Average(static pixel => pixel.X);
        Vector4[] dots = Dots(sheet);

        Assert.All(dots, static dot => Assert.True(dot.X is 0f or 1f));
        Assert.InRange(tone, 0.05f, 0.95f);
        Assert.Equal(tone, dots.Average(static dot => dot.X), 0.02f);
    }

    [Fact]
    public void FaultsOfThePressReachTheProofAndLeaveThePlateClean() {
        PrintedSheet clean = Sheet(0.5f);
        PrintedSheet faulty = clean with {
            Process = clean.Process.EachPlate(static plate => plate with { press = plate.press with { misregistration = 0.002f, starvation = 0.5f, wear = 5e-5f, ghost = 0.5f } }),
        };

        Assert.Equal(Dots(clean), Dots(faulty));
        Assert.NotEqual(Pixels(clean.Proof), Pixels(faulty.Proof));
    }

    [Fact]
    public void APartOfAPlateHoldsTheDotsOfTheWholePlate() {
        InkPlate plate = Plate(Sheet(0.5f));
        Rectangle part = new(13, 40, 101, 57);
        ReadOnlyMemory2D<Vector4> whole = plate.Coverage.Read(plate.Coverage.Window).Run().View;

        Assert.Equal(whole.Slice(part.Y, part.X, part.Height, part.Width).ToArray(), plate.Coverage.Read(part).Run().View.ToArray());
    }

    private static PrintedSheet Sheet(float light) {
        PrintProcess process = PrintProcess.BlackNewsprint.EachPlate(static plate => plate with { screen = plate.screen with { angle = 0f, least_dot = 0f } });
        float texel = s_inch / process.Plates[0].Settings.screen.ruling * CellsPerSide / s_extent.Width;
        return new(TextureSamples.Pass(Enumerable.Repeat(new Vector4(new Vector3(light), 1f), s_extent.Width * s_extent.Height).ToArray(), s_extent), process,
            MediaTypes.paper_sheet_flat, s_extent, texel);
    }

    private static InkPlate Plate(PrintedSheet sheet)
        => Assert.Single(sheet.Exposed(new Plate_setter { resolution = DotsPerPixel * s_inch / sheet.TexelSize, trim = sheet.Covered.Size }, TestHost.Renderer).ThrowIfFail());

    private static Vector4[] Dots(PrintedSheet sheet) {
        InkPlate plate = Plate(sheet);
        return [.. plate.Coverage.Read(plate.Coverage.Window).Run().View.Span];
    }

    private static Vector4[] Pixels(Picture pass) => [.. TestHost.Renderer.Rendered(pass, s_extent).Run().View.Span];
}
