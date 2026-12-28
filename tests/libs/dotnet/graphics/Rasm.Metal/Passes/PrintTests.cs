using System.Drawing;
using System.Numerics;
using CommunityToolkit.HighPerformance;
using Rasm.Imaging;
using Rasm.Imaging.Files;
using Rasm.Imaging.Media;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Print;
using Rasm.Imaging.Warping;
using Rasm.Testing;
using Xunit;

namespace Rasm.Metal.Tests.Passes;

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
            Process = clean.Process.EachPlate(static plate => plate with { press = plate.press with { misregistration = 0.002f, starvation = 0.5f, wear = 5e-5f, ghost = 0.5f } }),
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
        PrintedSheet sheet = drawn with { Process = drawn.Process.AlongForm().EachPlate(static plate => plate with { offset = new Vector2(3e-4f, -2e-4f) }) };
        SheetView window = sheet.View.Part(part).ThrowIfFail();
        Vector4[] whole = Listed(Pixels(sheet.Proof, s_extent).Slice(part.Y, part.X, part.Height, part.Width));
        Vector4[] shown = Listed(Pixels((sheet with { Window = Some(window) }).Proof, window.Extent));

        Assert.All(whole.Zip(shown), static pair => Assert.True(Vector4.Distance(pair.First, pair.Second) < 0.01f, $"{pair}"));
    }

    [Fact]
    public void AStrokeTurnsTheRowsOfAPlateThatFollowsTheForm() {
        PrintedSheet drawn = Sheet(static _ => 0.5f);
        PrintedSheet still = drawn with { Process = drawn.Process.EachPlate(static plate => plate with { screen = plate.screen with { mark = MediaTypes.screen_mark_line } }).AlongForm() };
        PrintedSheet turned = still with { Strokes = [new BrushStroke(Falloff: 0f) { Travel = Vector2.UnitY, Radius = ShortSideLength.Create(1f) }] };
        (float across, float down) = Changes(still);
        (float acrossTurned, float downTurned) = Changes(turned);

        Assert.True(down > 4f * across, $"{(across, down)}");
        Assert.True(acrossTurned > 4f * downTurned, $"{(acrossTurned, downTurned)}");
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

    private static PrintedSheet Sheet(Func<Vector2, float> light) {
        PrintProcess process = PrintProcess.BlackNewsprint.EachPlate(static plate => plate with { screen = plate.screen with { angle = 0f, least_dot = 0f } });
        float side = s_inch / process.Plates[0].Settings.screen.ruling * CellsPerSide;
        Vector4[] pixels = [.. Enumerable.Range(0, s_extent.Width * s_extent.Height).Select(index =>
            new Vector4(new Vector3(light(new Vector2(index % s_extent.Width, index / s_extent.Width) / s_extent.Width)), 1f))];
        return new(TextureSamples.Pass(pixels, s_extent), s_extent, new Vector2(side), process, PaperSheet.Flat);
    }

    private static InkPlate Plate(PrintedSheet sheet)
        => Assert.Single(sheet.Exposed(new Plate_setter { resolution = DotsPerPixel * s_inch / sheet.View.TexelSize, trim = sheet.Size }, TestHost.Renderer).ThrowIfFail());

    private static Vector4[] Dots(PrintedSheet sheet) {
        InkPlate plate = Plate(sheet);
        return Listed(plate.Coverage.Read(plate.Coverage.Window).Run().View);
    }

    private static Vector4[] Listed(ReadOnlyMemory2D<Vector4> pixels) => [.. pixels.Span];

    private static ReadOnlyMemory2D<Vector4> Pixels(Picture picture, PixelExtent extent) => TestHost.Renderer.Rendered(picture, extent).Run().View;

    private static (float Across, float Down) Changes(PrintedSheet sheet) {
        Vector4[,] edges = Pixels(sheet.At(PrintStage.Plates), s_extent).ToArray();
        return (Enumerable.Range(0, s_extent.Height).Sum(y => Enumerable.Range(1, s_extent.Width - 1).Sum(x => float.Abs(edges[y, x].X - edges[y, x - 1].X))),
            Enumerable.Range(1, s_extent.Height - 1).Sum(y => Enumerable.Range(0, s_extent.Width).Sum(x => float.Abs(edges[y, x].X - edges[y - 1, x].X))));
    }
}
