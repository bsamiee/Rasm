using System.Numerics;
using Rasm.Editing.Values;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Painting;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Video;
using Rasm.Imaging.Warping;
using Rasm.Testing;
using Wacton.Unicolour;
using Xunit;

namespace Rasm.Metal.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class EffectTests {
    private static Vector4[] Drawn(Vector4[] pixels, PixelExtent extent, params Seq<IEffect> states)
        => Drawn(pixels, new EffectContext(extent, Gamut.StandardRgb, DisplayDevice.Srgb), states);

    private static Vector4[] Drawn(Vector4[] pixels, EffectContext context, params Seq<IEffect> states)
        => [.. TestHost.Renderer.Rendered(
            EffectSamples.Chain(states).Graph(TextureSamples.Pass(pixels, context.Extent), context, EffectFiles.Create()).Run().Root, context.Extent).Run().View.Span];

    // --- [LEVELS]

    public static TheoryData<int, Vector4[]> Posters { get; } = new() {
        { 2, [new(0f, 0f, 1f, 1f), new(1f, 0f, 1f, 1f)] },
        { 3, [new(0f, 0.5f, 0.5f, 1f), new(1f, 0f, 0.5f, 1f)] },
    };

    [Theory]
    [MemberData(nameof(Posters), DisableDiscoveryEnumeration = true)]
    public void APosterRoundsEachChannelToTheNearestOfItsLevels(int levels, Vector4[] expected)
        => Expect.Close(expected, Drawn([new(0.1f, 0.3f, 0.6f, 1f), new(0.9f, 0.2f, 0.7f, 1f)], PixelExtent.Validated(2, 1).ThrowIfFail(), Posterize.Default with { Levels = levels }), 1e-6f);

    public static TheoryData<OutputDepth, float> OutputCodes { get; } = new() {
        { OutputDepth.UInt8, 255f },
        { OutputDepth.UInt10, 1023f },
    };

    [Theory]
    [MemberData(nameof(OutputCodes), DisableDiscoveryEnumeration = true)]
    public void ADitheredPictureLandsOnTheCodesItsOutputCanStore(OutputDepth depth, float most) {
        PixelExtent extent = PixelExtent.Validated(64, 8).ThrowIfFail();
        EffectContext context = new(extent, Gamut.StandardRgb, DisplayDevice.Srgb) { Depth = Some(depth) };
        Vector4[] ramp = PixelSamples.Create(extent.Width, extent.Height, static p => new Vector4(new Vector3(0.1f + p.X / 640f), 1f));

        float[] codes = [.. Drawn(ramp, context, ImageFormation.Default, OutputDither.Default).Select(pixel => pixel.Y * most)];

        Assert.InRange(codes.Distinct().Count(), 8, codes.Length);
        Expect.Close([.. codes.Select(static code => float.Round(code, MidpointRounding.ToEven))], codes, 0.01f);
    }

    // --- [PAINTING]

    [Theory]
    [InlineData(4d, 4)]
    [InlineData(5d, 6)]
    public void AMosaicTileHoldsTheMeanOfThePixelsUnderItAndTilesFillThePictureEvenly(double size, int tile) {
        PixelExtent extent = PixelExtent.Validated(12, 4).ThrowIfFail();
        Vector4[] pixels = PixelSamples.Create(extent.Width, extent.Height, static p => new Vector4(p.X * p.X / 128f, p.Y / 4f, 0.5f, 1f));

        Vector4[] expected = PixelSamples.Create(extent.Width, extent.Height, p =>
            pixels.Where((_, index) => index % extent.Width / tile == p.X / tile).Aggregate(Vector4.Zero, static (sum, pixel) => sum + pixel) / (tile * extent.Height));
        Expect.Close(expected, Drawn(pixels, extent, Mosaic.Default with { Size = ShortSideLength.Of(size, extent).ThrowIfFail() }), 1e-3f);
    }

    [Theory]
    [InlineData(" #")]
    [InlineData("# ")]
    public void ALightCellTakesTheCharacterWithMostInkAndADarkOneTheLeast(string characters) {
        PixelExtent extent = PixelExtent.Validated(64, 32).ThrowIfFail();
        GlyphCells typed = GlyphCells.Default with {
            Characters = characters,
            Size = ShortSideLength.Of(16d, extent).ThrowIfFail(),
            Coloring = GlyphColoring.Text,
            Text = new Unicolour(ColourSpace.Rgb, 1d, 1d, 1d),
            Background = new Unicolour(ColourSpace.Rgb, 0d, 0d, 0d),
        };

        Vector4[] page = Drawn(PixelSamples.Create(extent.Width, extent.Height, static p => p.X < 32 ? Vector4.UnitW : Vector4.One), extent, typed);

        Assert.All(page.Where(static (_, index) => index % 64 < 32), static pixel => Expect.Close(Vector4.UnitW, pixel, 1e-4d));
        Assert.Contains(page.Where(static (_, index) => index % 64 >= 32), static pixel => pixel.X > 0.5f);
    }

    // --- [VIDEO]

    [Fact]
    public void ACodecAtFourLinesLosesFinerDetailAndKeepsTheRestInPlace() {
        PixelExtent extent = PixelExtent.Validated(64, 32).ThrowIfFail();
        const float HalfSignal = 0.21404114f;
        Vector4[] pixels = PixelSamples.Create(extent.Width, extent.Height, static p => p.X >= 32 || p.X % 2 is 1 ? Vector4.One : Vector4.UnitW);

        Vector4[] shown = Drawn(pixels, extent, CodecDamage.Default with { Generations = 0, Coded = Some(ScanLines.Create(4)) });

        Assert.All(shown.Where(static (_, index) => index % 64 < 24), static pixel => Assert.Equal(HalfSignal, pixel.X, 0.002f));
        Assert.All(shown.Where(static (_, index) => index % 64 >= 40), static pixel => Assert.Equal(1f, pixel.X, 0.002f));
    }

    // --- [WARPING]

    public static TheoryData<CornerPin, ((int X, int Y) At, Vector2 Seen)[]> Pins { get; } = new() {
        {
            new CornerPin(Inverse: false) {
                TopLeft = UnitPoint.Clamped(new(0.2f, 0.1f)), TopRight = UnitPoint.Clamped(new(0.85f, 0.15f)),
                BottomRight = UnitPoint.Clamped(new(0.95f, 0.9f)), BottomLeft = UnitPoint.Clamped(new(0.12f, 0.82f)),
            },
            [((168, 80), new(0.501f, 0.4995f)), ((70, 24), new(0.0372f, 0.0598f)), ((262, 36), new(0.945f, 0.0931f)), ((292, 152), new(0.965f, 0.9471f)), ((50, 140), new(0.0412f, 0.953f))]
        },
        {
            new CornerPin(Inverse: true) {
                TopLeft = UnitPoint.Clamped(new(0.2f, 0.1f)), TopRight = UnitPoint.Clamped(new(0.85f, 0.15f)),
                BottomRight = UnitPoint.Clamped(new(0.95f, 0.9f)), BottomLeft = UnitPoint.Clamped(new(0.12f, 0.82f)),
            },
            [((160, 90), new(0.527f, 0.4496f)), ((0, 0), new(0.2008f, 0.1016f)), ((319, 0), new(0.8492f, 0.1515f)), ((319, 179), new(0.9483f, 0.8972f)), ((0, 179), new(0.1216f, 0.8176f))]
        },
    };

    [Theory]
    [MemberData(nameof(Pins), DisableDiscoveryEnumeration = true)]
    public void APinnedPictureShowsEachPlaceWhereItsPerspectivePutsIt(CornerPin pin, ((int X, int Y) At, Vector2 Seen)[] places) {
        PixelExtent extent = PixelExtent.Validated(320, 180).ThrowIfFail();
        Vector4[] shown = Drawn(PixelSamples.Create(extent.Width, extent.Height, static p => new Vector4((p.X + 0.5f) / 320f, (p.Y + 0.5f) / 180f, 0f, 1f)), extent, pin);

        Assert.All(places, place => Expect.Close(place.Seen, shown[place.At.Y * extent.Width + place.At.X].AsVector2(), 0.004d));
    }
}
