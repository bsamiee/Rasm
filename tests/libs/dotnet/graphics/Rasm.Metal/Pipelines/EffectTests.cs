using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Warping;
using Rasm.Testing;
using Xunit;

namespace Rasm.Metal.Tests.Pipelines;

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

    // --- [WARPING]

    public static TheoryData<CornerPin, ((int X, int Y) At, Vector2 Seen)[]> Pins { get; } = new() {
        {
            new CornerPin { Shown = [new(0.2f, 0.1f), new(0.85f, 0.15f), new(0.95f, 0.9f), new(0.12f, 0.82f)] },
            [((168, 80), new(0.501f, 0.4995f)), ((70, 24), new(0.0372f, 0.0598f)), ((262, 36), new(0.945f, 0.0931f)), ((292, 152), new(0.965f, 0.9471f)), ((50, 140), new(0.0412f, 0.953f))]
        },
        {
            new CornerPin { Taken = [new(0.2f, 0.1f), new(0.85f, 0.15f), new(0.95f, 0.9f), new(0.12f, 0.82f)] },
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
