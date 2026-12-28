using System.Drawing;
using System.Numerics;
using CommunityToolkit.HighPerformance;
using Rasm.Imaging;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Print;
using Rasm.Testing;
using UnitsNet;
using Xunit;

namespace Rasm.Metal.Tests.Passes;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class PrintTests {
    private const float CellsPerSide = 16f;
    private const float DotsPerPixel = 4f;
    private static readonly PixelExtent s_extent = PixelExtent.Validated(256, 256).ThrowIfFail();
    private static readonly float s_inch = (float)Length.FromInches(1m).Meters;

    [Theory]
    [InlineData(0.2f)]
    [InlineData(0.5f)]
    [InlineData(0.8f)]
    public void ThePlateCoversTheShareOfPaperItsToneStates(float light) {
        PrintedSheet sheet = Sheet(_ => light);
        float tone = Listed(Pixels(Assert.Single(sheet.Separations).Tones, s_extent)).Average(static pixel => pixel.X);
        Vector4[] dots = Dots(sheet);

        Assert.All(dots, static dot => Assert.True(dot.X is 0f or 1f));
        Assert.InRange(tone, 0.05f, 0.95f);
        Assert.Equal(tone, dots.Average(static dot => dot.X), 0.02f);
    }

    [Fact]
    public void FaultsOfThePressReachTheProofAndLeaveThePlateClean() {
        PrintedSheet clean = Sheet(static _ => 0.5f);
        PrintedSheet faulty = clean with {
            Print = clean.Print.EachPlate(static plate => plate with {
                Press = plate.Press with { Misregistration = Length.FromMillimeters(2d), Starvation = 0.5f, Wear = Length.FromMicrometers(50d), Ghost = 0.5f },
            }),
        };

        Assert.Equal(Dots(clean), Dots(faulty));
        Assert.NotEqual(Listed(Pixels(clean.Proof, s_extent)), Listed(Pixels(faulty.Proof, s_extent)));
    }

    [Fact]
    public void APartOfAPlateHoldsTheDotsOfTheWholePlate() {
        InkPlate plate = Plate(Sheet(static _ => 0.5f));
        Rectangle part = new(13, 40, 101, 57);
        ReadOnlyMemory2D<Vector4> whole = plate.Coverage.Read(plate.Coverage.Window).Run().View;

        Assert.Equal(whole.Slice(part.Y, part.X, part.Height, part.Width).ToArray(), plate.Coverage.Read(part).Run().View.ToArray());
    }

    [Fact]
    public void APartOfASheetShowsWhatTheWholeShowsWithRowsAlongAFormAndAPlateOffRegister() {
        Rectangle part = new(61, 90, 120, 83);
        PrintedSheet drawn = Sheet(static at => 0.5f + 0.4f * float.Sin(9f * at.X * at.Y));
        PrintedSheet sheet = drawn with {
            Print = drawn.Print.AlongForm().EachPlate(static plate => plate with { OffsetRight = Length.FromMillimeters(0.3d), OffsetDown = Length.FromMillimeters(-0.2d) }),
        };
        SheetView window = sheet.View.Part(part).ThrowIfFail();
        Vector4[] whole = Listed(Pixels(sheet.Proof, s_extent).Slice(part.Y, part.X, part.Height, part.Width));
        Vector4[] shown = Listed(Pixels((sheet with { Window = Some(window) }).Proof, window.Extent));

        Assert.All(whole.Zip(shown), static pair => Assert.True(Vector4.Distance(pair.First, pair.Second) < 0.01f, $"{pair}"));
    }

    [Fact]
    public void APrintOnTheBackShowsThroughAtTheMirroredPlace() {
        PrintedSheet blank = Sheet(static _ => 1f);
        PrintedSheet printed = blank with { Back = Some(Sheet(static at => at.X < 0.5f ? 0f : 1f)) };
        float left = Lost(new Rectangle(16, 16, 96, 224));
        float right = Lost(new Rectangle(144, 16, 96, 224));

        Assert.True(right > 4f * float.Abs(left), $"{(left, right)}");

        float Lost(Rectangle part) => Mean(blank, part) - Mean(printed, part);

        static float Mean(PrintedSheet sheet, Rectangle part)
            => Listed(Pixels(sheet.Surface.Reflectance, s_extent).Slice(part.Y, part.X, part.Height, part.Width)).Average(static pixel => pixel.Y);
    }

    [Fact]
    public void AnOpaqueInkCoversADarkSheet() {
        ReadOnlyMemory2D<Vector4> colors = Pixels(PrintProof.ScreenPrintOnDark.Chart().ThrowIfFail(), PixelExtent.Validated(4, 4).ThrowIfFail());

        Assert.InRange(colors.Span[0, 0].Y, 0f, 0.1f);
        Assert.InRange(colors.Span[0, 1].Y, 0.4f, 1f);
    }

    private static PrintedSheet Sheet(Func<Vector2, float> light) {
        PrintProof print = PrintProof.BlackNewsprint.EachPlate(static plate => plate with { Screen = plate.Screen with { Angle = Angle.Zero, LeastDot = 0f } });
        float side = s_inch / print.Plates[0].Screen.Ruling * CellsPerSide;
        Vector4[] pixels = [.. Enumerable.Range(0, s_extent.Width * s_extent.Height).Select(index =>
            new Vector4(new Vector3(light(new Vector2(index % s_extent.Width, index / s_extent.Width) / s_extent.Width)), 1f))];
        return new(TextureSamples.Pass(pixels, s_extent), s_extent, new Vector2(side), print);
    }

    private static InkPlate Plate(PrintedSheet sheet)
        => Assert.Single(sheet.Exposed(new PlateSetter {
            Resolution = DotsPerPixel * s_inch / sheet.View.TexelSize, TrimWidth = Length.FromMeters(sheet.Size.X), TrimHeight = Length.FromMeters(sheet.Size.Y), Margin = Length.Zero,
        }, TestHost.Renderer).ThrowIfFail());

    private static Vector4[] Dots(PrintedSheet sheet) {
        InkPlate plate = Plate(sheet);
        return Listed(plate.Coverage.Read(plate.Coverage.Window).Run().View);
    }

    private static Vector4[] Listed(ReadOnlyMemory2D<Vector4> pixels) => [.. pixels.Span];

    private static ReadOnlyMemory2D<Vector4> Pixels(Picture picture, PixelExtent extent) => TestHost.Renderer.Rendered(picture, extent).Run().View;
}
