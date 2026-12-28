using System.Drawing;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Film;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Media;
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

    public static TheoryData<IEffect> Stuck => new() {
        FilmPhotograph.Default with { Stop = s_stop },
        FilmPhotograph.Default with { Burn = FilmBurn.Default with { Stop = s_stop } },
        FilmPhotograph.Default with { Stop = s_stop with { Start = NodaTime.Duration.Zero }, Burn = FilmBurn.Default with { Stop = s_stop } },
        FilmBurn.Default with { Stop = s_stop },
    };

    [Theory]
    [MemberData(nameof(Stuck), DisableDiscoveryEnumeration = true)]
    public void TheSceneStandsAtTheFrameThatSticksAndRunsOnOnceTheFilmDoes(IEffect film)
        => Assert.Equal<int>([99, 100, 100, 100, 101, 152], Seq(99, 100, 101, 148, 149, 200).Map(frame => {
            Picture scene = Scene(Graph(film, s_frames[frame], s_scene with {
                Time = NodaTime.Duration.FromSeconds(frame / Rate),
                Shot = new Shot(Rate, static number => (UInt128)number, static (number, _) => (s_frames[number], s_scene)),
            }).Root);
            return toSeq(Range(0, s_frames.Count)).Find(at => ReferenceEquals(s_frames[at], scene)).IfNone(-1);
        }));

    public static TheoryData<IEffect> Burning => new() { FilmPhotograph.Default with { Burn = FilmBurn.Default with { Stop = s_stop } }, FilmBurn.Default with { Stop = s_stop } };

    [Theory]
    [MemberData(nameof(Burning), DisableDiscoveryEnumeration = true)]
    public void APartOfABurningFrameTakesItsHeatFromAllOfTheFrameThatStands(IEffect film) {
        EffectContext part = s_scene with { Window = Some((PixelExtent.Validated(3200, 1800).ThrowIfFail(), new Point(320, 180))), Time = NodaTime.Duration.FromSeconds(120 / Rate) };
        Seq<Picture> small = [.. s_frames.Map(static _ => new Picture.Frame())];
        Shot shot = new(Rate, static number => (UInt128)number, (number, size) => size.Match<(Picture, EffectContext)>(
            Some: extent => (small[number], s_scene with { Extent = extent }), None: () => (s_frames[number], part)));

        Option<Picture> heat = Heat(Graph(film, s_frames[120], part with { Shot = shot }).Root);

        Assert.Same(small[100], heat.Map(Scene).IfNone(s_frames[0]));
        Assert.True(Heat(Graph(film, s_frames[120], part with { Shot = new Shot(Rate, static number => (UInt128)number, (_, _) => (s_frames[120], part)) }).Root).IsNone);
    }

    private static Option<Picture> Heat(Picture picture)
        => picture switch {
            Picture.Filtered { Filter: ImageFilter.Photographed { Held: var held } } => held.Find(film_role.heat),
            Picture.Filtered { Filter: ImageFilter.Burned { Held: var held } } => held.Find(imaging_film_burn_role.heat),
            Picture.InputPass pass => Heat(pass.Input),
            _ => throw new InvalidOperationException($"{picture.GetType().Name} leads to no film"),
        };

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
    public void ADrawnMarkAsksForItsPicture()
        => Assert.Equal(["ink.png"], EffectSamples.Chain(WornFilm.Default with { Drawings = ["ink.png"] }).Needs.Images);
}
