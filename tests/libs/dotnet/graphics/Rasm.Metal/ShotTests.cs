using System.Numerics;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Files;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Video;
using Rasm.Testing;
using Xunit;

namespace Rasm.Metal.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ShotTests {
    private const double Rate = 24d;
    private const int Speed = 4;

    private static readonly PixelExtent s_extent = PixelExtent.Validated(128, 64).ThrowIfFail();

    private static readonly EffectContext s_print = new EffectContext(s_extent, Gamut.StandardRgb, DisplayDevice.Srgb).Shown(DisplayDevice.Srgb);

    private static Picture Textured(int shift, Vector3 tint)
        => TextureSamples.Pass(PixelSamples.Create(s_extent.Width, s_extent.Height, p => {
            int x = p.X - shift + 4 * s_extent.Width;
            return new Vector4(tint * (0.25f + 0.5f * ((x / 7 * 31 + p.Y / 5 * 17) % 11) / 10f), 1f);
        }), s_extent);

    private static readonly PictureSequence s_dancer = new(s_extent, Rate, static index => Textured(index * Speed, Vector3.One)) { Count = 48 };

    private static EffectContext At(int frame, Func<int, Picture> frames, int rendering = 0)
        => s_print with {
            Time = NodaTime.Duration.FromSeconds(frame / Rate),
            Shot = new Shot(Rate, number => new UInt128((ulong)rendering, (ulong)number), (number, _) => (frames(number), s_print)),
            Clips = [("dancer.mov", s_dancer)],
        };

    private static Vector4[] Drawn(int frame, Func<int, Picture> frames, IEffect effect, int rendering = 0)
        => [.. TestHost.Renderer.Rendered(EffectSamples.Chain(effect).Graph(frames(frame), At(frame, frames, rendering), EffectFiles.Create()).Run().Root, s_extent).Run().View.Span];

    // --- [STREAMS]

    private static readonly CodecStream s_torn = CodecStream.PacketLoss with {
        Clip = new Clip("dancer.mov"),
        Coded = None,
        Damage = CodecStream.PacketLoss.Damage with { CorrectionsLight = 0.5f, CorrectionsColor = 0.5f, Vectors = 0.1f, Stale = 0.05f },
    };

    private static Picture Street(int frame) => Textured(-frame, new Vector3(1f, 0.6f, 0.3f));

    public static TheoryData<int, int[]> Orders => new() {
        { 1, [12] },
        { 2, [20, 5, 12] },
    };

    [Theory]
    [MemberData(nameof(Orders), DisableDiscoveryEnumeration = true)]
    public void AFrameOfATornShotIsTheSameWhateverFramesWereDrawnBeforeIt(int rendering, int[] order) {
        Vector4[] played = [.. Enumerable.Range(0, 13).Select(static frame => Drawn(frame, Street, s_torn)).Last()];

        Vector4[][] shown = [.. order.Select(frame => Drawn(frame, Street, s_torn, rendering))];

        Assert.NotEqual([.. TestHost.Renderer.Rendered(Street(12), s_extent).Run().View.Span], played);
        Assert.Equal(played, shown[^1]);
    }

    [Fact]
    public void APictureThatStandsStillIsCarriedTheWayTheClipMoves() {
        const int Frames = 8;
        CodecStream dragged = CodecStream.Datamosh with { Clip = new Clip("dancer.mov"), Coded = None };
        Vector4[] street = [.. TestHost.Renderer.Rendered(Street(0), s_extent).Run().View.Span];

        Vector4[] shown = Drawn(Frames, static _ => Street(0), dragged);

        Assert.InRange(Moved(street, shown, Speed * Frames), Speed * Frames - 2, Speed * Frames + 2);
    }

    [Theory]
    [InlineData(3)]
    [InlineData(-3)]
    public void TheBlocksOfAGlitchAreCarriedByTheMotionOfTheClipForTheTimeStated(int frames) {
        Glitch broken = Glitch.Default with {
            Blocks = new Scatter(ShortSideLength.Create(1f), ShortSideLength.Create(0.5f)) { Density = 1f },
            Divided = 0f,
            BlockShift = None,
            Clip = new Clip("dancer.mov"),
            Carried = NodaTime.Duration.FromSeconds(frames / Rate),
        };
        Vector4[] street = [.. TestHost.Renderer.Rendered(Street(0), s_extent).Run().View.Span];

        Assert.InRange(Moved(street, Drawn(8, static _ => Street(0), broken), 24), Speed * frames - 2, Speed * frames + 2);
    }

    private static int Moved(Vector4[] still, Vector4[] shown, int farthest)
        => Enumerable.Range(-farthest - 4, 2 * farthest + 9).MinBy(shift => Enumerable.Range(0, s_extent.Width * s_extent.Height)
            .Where(static index => index % s_extent.Width is > 48 and < 80)
            .Sum(index => Vector4.DistanceSquared(shown[index], still[index - shift])));
}
