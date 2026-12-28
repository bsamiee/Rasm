using System.Drawing;
using System.Numerics;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Files;
using Rasm.Imaging.Film;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Media;
using Rasm.Imaging.Pixels;
using Rasm.Testing;
using Xunit;

namespace Rasm.Metal.Tests.Passes;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class FilmTests {
    private static readonly PixelExtent s_extent = PixelExtent.Validated(512, 384).ThrowIfFail();
    private static readonly Picture s_street = TextureSamples.Pass(PixelSamples.Create(s_extent.Width, s_extent.Height, static p =>
        new Vector4(new Vector3(1f, 0.6f, 0.3f) * (0.05f + 0.9f * ((p.X / 9 * 31 + p.Y / 7 * 17) % 11) / 10f), 1f)), s_extent);

    private static FilmRun Seen(double seconds) => new(s_extent, NodaTime.Duration.FromSeconds(seconds)) { Reel = 7u };

    private static Vector4[] Drawn(Picture picture, PixelExtent extent) => [.. TestHost.Renderer.Rendered(picture, extent).Run().View.Span];

    // --- [WINDOWS]

    public static TheoryData<Func<FilmRun, ImageFilter>> Films => new() {
        static run => new ImageFilter.Photographed(FilmPhotograph.Default with { Gauge = FilmGauge.Super8, Camera = FilmWear.Dusty, Print = FilmWear.Vintage }, run, Gamut.StandardRgb),
        static run => new ImageFilter.Worn(WornFilm.Damaged with { Gauge = FilmGauge.Super8, Leaks = [LightLeak.CameraBack] }, run, Gamut.StandardRgb),
        static run => new ImageFilter.Photographed(s_burning, run, Gamut.StandardRgb) {
            Held = [(film_role.heat, Heat(run, static small => new ImageFilter.Photographed(s_burning, small, Gamut.StandardRgb) { Wanted = film_role.heat }))],
        },
        static run => new ImageFilter.Burned(s_hot, run) {
            Held = [(imaging_film_burn_role.heat, Heat(run, static small => new ImageFilter.Burned(s_hot, small) { Wanted = imaging_film_burn_role.heat }))],
        },
    };

    private static readonly FilmBurn s_hot = FilmBurn.Default with { Stop = FilmStop.Default with { Crawl = UnitsNet.Length.Zero }, Lamp = FilmBurn.Default.Lamp with { Pace = 12f } };
    private static readonly FilmPhotograph s_burning = FilmPhotograph.Default with { Gauge = FilmGauge.Super8, Burn = s_hot };

    private static Picture Heat(FilmRun run, Func<FilmRun, ImageFilter> film) {
        PixelExtent small = PixelExtent.Validated(256, 192).ThrowIfFail();
        return new Picture.Filtered(new Picture.Filtered(s_street, new ImageFilter.Scale(small, Sampling.Linear)), film(new FilmRun(small, run.Time) { Reel = run.Reel }));
    }

    [Theory]
    [MemberData(nameof(Films), DisableDiscoveryEnumeration = true)]
    public void AWindowWidenedByTheStatedReachShowsWhatTheWholeFrameShowsThere(Func<FilmRun, ImageFilter> film) {
        Rectangle cell = new(224, 160, 48, 32);
        EffectReach reach = MetalRenderer.FilterReach(film(Seen(1d))).ThrowIfFail();
        (int left, int top) = ((cell.X - reach.Pixels) / reach.Grid * reach.Grid, (cell.Y - reach.Pixels) / reach.Grid * reach.Grid);
        Rectangle window = Rectangle.FromLTRB(left, top, s_extent.Width, s_extent.Height);
        PixelExtent size = PixelExtent.Validated(window.Width, window.Height).ThrowIfFail();

        Vector4[] whole = Drawn(new Picture.Filtered(s_street, film(Seen(1d))), s_extent);
        Vector4[] part = Drawn(new Picture.Filtered(new Picture.Filtered(s_street, new ImageFilter.Crop(window)), film(Seen(1d) with { Origin = window.Location })), size);

        Assert.True(left > 0 && top > 0, $"{reach} leaves no window smaller than {s_extent}");
        Point[] pixels = [.. Enumerable.Range(0, cell.Width * cell.Height).Select(index => new Point(cell.X + index % cell.Width, cell.Y + index / cell.Width))];
        Expect.Close(
            [.. pixels.Select(at => whole[at.Y * s_extent.Width + at.X])],
            [.. pixels.Select(at => part[(at.Y - window.Y) * window.Width + at.X - window.X])], 2e-3f);
    }

    [Fact]
    public void FilmThatBurnsReadsTheWholeFrameOnceItSticks() {
        FilmPhotograph burning = FilmPhotograph.Default with { Burn = FilmBurn.Default with { Stop = FilmStop.Default with { Start = NodaTime.Duration.FromSeconds(4) } } };

        Assert.True(MetalRenderer.FilterReach(new ImageFilter.Photographed(burning, Seen(3d), Gamut.StandardRgb)).IsSucc);
        _ = Expect.FailedReason(MetalRenderer.FilterReach(new ImageFilter.Photographed(burning, Seen(6d), Gamut.StandardRgb)), ImagingReason.Unsupported);
    }

    // --- [STAGES]

    private static readonly Picture s_dark = TextureSamples.Pass(PixelSamples.Create(s_extent.Width, s_extent.Height, Vector4.UnitW), s_extent);

    [Theory]
    [InlineData(film_role.light, false)]
    [InlineData(film_role.negative, false)]
    [InlineData(film_role.negative, true)]
    [InlineData(film_role.print, false)]
    [InlineData(film_role.print, true)]
    [InlineData(film_role.transmitted, false)]
    [InlineData(film_role.projected, false)]
    public void AStageGivenBackOverADarkSceneShowsWhatTheFilmShows(film_role stage, bool straight) {
        ImageFilter.Photographed film = new(FilmPhotograph.Default with { Gauge = FilmGauge.Super8, Camera = FilmWear.Dusty, Print = FilmWear.Vintage }, Seen(1d), Gamut.StandardRgb) { Straight = straight };
        Picture taken = new Picture.Filtered(s_street, film with { Wanted = stage });

        Vector4[] whole = Drawn(new Picture.Filtered(s_street, film), s_extent);
        Vector4[] given = Drawn(new Picture.Filtered(s_dark, film with { Held = [(stage, taken)] }), s_extent);

        Expect.Close(whole, given, 2e-3f);
    }

    [Fact]
    public void AStopOfPrinterLightDarkensThePlacesItFallsOnAlone() {
        ImageFilter.Photographed film = new(FilmPhotograph.Default with { CameraGrain = Vector3.Zero, PrintGrain = Vector3.Zero }, Seen(1d), Gamut.StandardRgb);
        Picture dodging = TextureSamples.Pass(PixelSamples.Create(s_extent.Width, s_extent.Height, static p => p.X < s_extent.Width / 2 ? new Vector4(Vector3.One, 0f) : Vector4.Zero), s_extent);

        Vector4[] plain = Drawn(new Picture.Filtered(s_street, film), s_extent);
        Vector4[] burned = Drawn(new Picture.Filtered(s_street, film with { Held = [(film_role.dodging, dodging)] }), s_extent);

        int[] right = [.. Enumerable.Range(0, plain.Length).Where(static index => index % s_extent.Width > 320)];
        Expect.Close([.. right.Select(index => plain[index])], [.. right.Select(index => burned[index])], 2e-3f);
        Assert.All(Enumerable.Range(0, plain.Length).Where(static index => index % s_extent.Width < 192), index => Assert.True(burned[index].Y < plain[index].Y, $"{index}: {plain[index]} and {burned[index]}"));
    }


    [Fact]
    public void AnExposureTheLayersHeldBeforeMovesWithTheGateAsTheSceneDoes() {
        const int Shift = 10;
        FilmGate moved = FilmGate.Camera with {
            WeaveAcross = UnitsNet.Length.Zero,
            WeaveAlong = UnitsNet.Length.Zero,
            Jump = UnitsNet.Length.Zero,
            ShiftAcross = Shift * FilmGauge.Super35.PictureWidth / s_extent.Width,
        };
        FilmPhotograph film = FilmPhotograph.Default with { CameraGrain = Vector3.Zero, PrintGrain = Vector3.Zero, Print = new FilmWear { Gate = moved } };
        ImageFilter.Photographed layered = new(film, Seen(1d), Gamut.StandardRgb) { Layered = true };

        Vector4[] scene = Drawn(new Picture.Filtered(s_street, layered), s_extent);
        Vector4[] before = Drawn(new Picture.Filtered(s_dark, layered with { Held = [(film_role.exposed, s_street)], Straight = true }), s_extent);

        int[] inside = [.. Enumerable.Range(0, scene.Length).Where(static index => index % s_extent.Width is > 64 and < 448)];
        Expect.Close([.. inside.Select(index => scene[index])], [.. inside.Select(index => before[index])], 0.01f);
    }

    // --- [BURNS]

    public static TheoryData<Func<FilmBurn, IEffect>, bool> Burning { get; } = new() {
        { static burn => FilmPhotograph.Default with { Gauge = burn.Gauge, Burn = burn }, false },
        { static burn => burn, true },
    };

    [Theory]
    [MemberData(nameof(Burning), DisableDiscoveryEnumeration = true)]
    public void WhatLiesBehindBurningFilmShowsThroughItsHoleAlone(Func<FilmBurn, IEffect> effect, bool printed) {
        FilmBurn burn = FilmBurn.Default with { Stop = FilmStop.Default with { Crawl = UnitsNet.Length.Zero } };
        PictureSequence sea = new(s_extent, 24d, static _ => TextureSamples.Pass(PixelSamples.Create(s_extent.Width, s_extent.Height, new Vector4(0f, 0.1f, 0.4f, 1f)), s_extent)) { Count = 1 };
        EffectContext light = new(s_extent, Gamut.StandardRgb, DisplayDevice.Srgb);
        EffectContext seen = printed ? light.Shown(DisplayDevice.Srgb) : light;
        EffectContext shot = seen with {
            Time = NodaTime.Duration.FromSeconds(60),
            Shot = new Shot(24d, static number => (UInt128)number, (_, _) => (s_street, seen)),
            Clips = [("sea.mov", sea)],
        };
        double pixel = burn.Gauge.PictureWidth / UnitsNet.Length.FromMicrometers(s_extent.Width);
        int hottest = (int)(s_extent.Height / 2d + burn.Lamp.CenterY.Micrometers / pixel) * s_extent.Width + (int)(s_extent.Width / 2d + burn.Lamp.CenterX.Micrometers / pixel);

        (Vector4[] lamp, Vector4[] filled) = (Shown(burn), Shown(burn with { Behind = new Clip("sea.mov") }));

        Assert.True(lamp[hottest].X - filled[hottest].X > 0.5f && filled[hottest].Z > filled[hottest].X, $"{lamp[hottest]} and {filled[hottest]}");
        Expect.Close([lamp[0]], [filled[0]], 2e-3f);

        Vector4[] Shown(FilmBurn burning) => Drawn(EffectSamples.Chain(effect(burning)).Graph(s_street, shot, EffectFiles.Create()).Run().Root, s_extent);
    }
}
