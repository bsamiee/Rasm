using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Film;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Pixels;
using Rasm.Testing;
using Xunit;

namespace Rasm.Imaging.Tests.Film;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class FilmPhotographTests {
    private const double Rate = 24d;

    private static readonly Seq<Picture> s_frames = [.. Range(0, 240).Map(static _ => new Picture.Frame())];
    private static readonly EffectContext s_scene = new(PixelExtent.Validated(320, 180).ThrowIfFail(), Gamut.StandardRgb, DisplayDevice.Srgb);
    private static readonly FilmStop s_stop = FilmStop.Default with { Start = NodaTime.Duration.FromSeconds(100 / Rate), Length = NodaTime.Duration.FromSeconds(2) };

    private static EffectGraph Graph(IEffect effect, Picture input, EffectContext context) => EffectSamples.Chain(effect).Graph(input, context, EffectFiles.Create()).Run();

    private static Picture Scene(Picture picture) => picture is Picture.InputPass pass ? Scene(pass.Input) : picture;

    public static TheoryData<FilmPhotograph> Stuck => new() {
        FilmPhotograph.Default with { Stop = s_stop },
        FilmPhotograph.Default with { Burn = FilmBurn.Default with { Stop = s_stop } },
        FilmPhotograph.Default with { Stop = s_stop with { Start = NodaTime.Duration.Zero }, Burn = FilmBurn.Default with { Stop = s_stop } },
    };

    [Theory]
    [MemberData(nameof(Stuck), DisableDiscoveryEnumeration = true)]
    public void TheSceneOnFilmStandsAtTheFrameThatSticks(FilmPhotograph photograph) {
        Seq<int> drawn = [99, 100, 101, 148, 149, 200];

        Seq<int> scenes = drawn.Map(frame => {
            EffectContext context = s_scene with {
                Time = NodaTime.Duration.FromSeconds(frame / Rate),
                Shot = new Shot(Rate, static number => (UInt128)number, static (number, _) => (s_frames[number], s_scene)),
            };
            Picture scene = Scene(Assert.IsType<EffectResult.Replacement>(Assert.Single(Graph(photograph, s_frames[frame], context).Steps).Result).Pass);
            return s_frames.Map(static (picture, index) => (picture, index)).Find(row => ReferenceEquals(row.picture, scene)).Map(static row => row.index).IfNone(-1);
        }).Strict();

        Assert.Equal([99, 100, 100, 100, 101, 152], scenes);
    }

    public static TheoryData<IEffect, bool> Read => new() {
        { FilmPhotograph.Default, true },
        { FilmPhotograph.Default with { Marked = Coverage.Center }, false },
        { WornFilm.Default, true },
        { WornFilm.Default with { Marked = Coverage.Center }, false },
    };

    [Theory]
    [MemberData(nameof(Read), DisableDiscoveryEnumeration = true)]
    public void FilmReadsAsFarAsItsRendererSaysUnlessAMaskOfTheWholeFrameHoldsItsMarksOff(IEffect effect, bool windowed) {
        EffectReach stated = new(12, 4);

        Option<EffectReach> reach = Graph(effect, new Picture.Frame(), s_scene with { Reads = Some<Func<ImageFilter, Fin<EffectReach>>>(_ => stated) }).Reach;

        Assert.Equal(windowed ? Some(stated) : None, reach);
        Assert.True(Graph(effect, new Picture.Frame(), s_scene).Reach.IsNone);
    }

    [Fact]
    public void AMarkThatTakesAPictureAsksForItsFile() {
        WornFilm painted = WornFilm.Default with { Drawings = ["ink.png"], Wear = FilmWear.Default with { Marks = [FilmMarks.Dust with { Shape = FilmMark.Picture, Drawing = 1 }] } };

        Assert.Equal(["ink.png"], EffectSamples.Chain(painted).Needs.Images);
        _ = Expect.FailedReason(EffectSamples.Chain(painted).Graph(new Picture.Frame(), s_scene, EffectFiles.Create()).RunSafe(), ImagingReason.Unreadable);
    }
}
