using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Film;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Pixels;
using Rasm.Testing;
using Xunit;

namespace Rasm.Imaging.Tests.Film;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class FilmBurnTests {
    private const double Rate = 24d;

    private static readonly Seq<Picture> s_frames = [.. Range(0, 240).Map(static _ => new Picture.Frame())];
    private static readonly EffectContext s_print = new(PixelExtent.Validated(320, 180).ThrowIfFail(), Gamut.StandardRgb, DisplayDevice.Srgb);

    private static Option<Picture.Filtered> Burned(Picture input, EffectContext context, FilmStop stop)
        => EffectSamples.Chain(FilmBurn.Default with { Stop = stop }).Graph(input, context.Shown(context.Display), EffectFiles.Create()).Run().Steps.Head
            .Map(static step => Found(Assert.IsType<EffectResult.Replacement>(step.Result).Pass));

    private static Picture.Filtered Found(Picture picture)
        => picture switch {
            Picture.Filtered { Filter: ImageFilter.Burned } burned => burned,
            Picture.InputPass pass => Found(pass.Input),
            _ => throw new InvalidOperationException($"{picture.GetType().Name} leads to no burned film"),
        };

    private static Picture Scene(Picture picture) => picture is Picture.InputPass pass ? Scene(pass.Input) : picture;

    [Theory]
    [InlineData(99, -1)]
    [InlineData(100, -1)]
    [InlineData(101, 100)]
    [InlineData(148, 100)]
    [InlineData(149, 101)]
    [InlineData(200, 152)]
    public void TheSceneStandsAtTheFrameThatSticksAndRunsOnOnceTheFilmDoes(int frame, int scene) {
        EffectContext context = s_print with {
            Time = NodaTime.Duration.FromSeconds(frame / Rate),
            Shot = new Shot(Rate, static number => (UInt128)number, static (number, _) => (s_frames[number], s_print.Shown(s_print.Display))),
        };
        FilmStop stop = FilmStop.Default with { Start = NodaTime.Duration.FromSeconds(100 / Rate), Length = NodaTime.Duration.FromSeconds(2) };

        Assert.Equal(scene, Burned(s_frames[frame], context, stop).Map(static burned => s_frames.Map(static (picture, index) => (picture, index))
            .Find(row => ReferenceEquals(row.picture, Scene(burned))).Map(static row => row.index).IfNone(-2)).IfNone(-1));
    }

    [Fact]
    public void AStillShowsTheBurnAsLongAfterTheStopAsItIsToldTo() {
        FilmStop stop = FilmStop.Default with { Start = NodaTime.Duration.FromSeconds(5) };

        Picture still = new Picture.Frame();
        Picture.Filtered burned = Burned(still, s_print, stop).ToFin(Errors.None).ThrowIfFail();

        Assert.Same(still, Scene(burned));
        Assert.Equal(NodaTime.Duration.FromSeconds(16), Assert.IsType<ImageFilter.Burned>(burned.Filter).Time);
    }
}
