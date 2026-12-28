using System.Drawing;
using System.Numerics;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Files;
using Rasm.Imaging.Film;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Pixels;
using Rasm.Testing;
using Xunit;

namespace Rasm.Metal.Tests.Passes;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class FilmTests {
    private static readonly PixelExtent s_extent = PixelExtent.Validated(512, 384).ThrowIfFail();
    private static readonly FilmGate s_still = FilmGate.Camera with { WeaveAcross = UnitsNet.Length.Zero, WeaveAlong = UnitsNet.Length.Zero, Jump = UnitsNet.Length.Zero };

    private static readonly Picture s_street = TextureSamples.Pass(PixelSamples.Create(s_extent.Width, s_extent.Height, static p =>
        new Vector4(new Vector3(1f, 0.6f, 0.3f) * (0.05f + 0.9f * ((p.X / 9 * 31 + p.Y / 7 * 17) % 11) / 10f), 1f)), s_extent);

    private static readonly Picture s_gray = TextureSamples.Pass(PixelSamples.Create(s_extent.Width, s_extent.Height, new Vector4(0.5f, 0.5f, 0.5f, 1f)), s_extent);

    private static FilmRun Seen(double seconds) => new(s_extent, NodaTime.Duration.FromSeconds(seconds)) { Reel = 7u };

    private static Vector4[] Drawn(Picture picture, PixelExtent extent) => [.. TestHost.Renderer.Rendered(picture, extent).Run().View.Span];

    private static Vector4[] Worn(WornFilm film, double seconds) => Drawn(new Picture.Filtered(s_gray, new ImageFilter.Worn(film, Seen(seconds), Gamut.StandardRgb)), s_extent);

    // --- [WINDOWS]

    public static TheoryData<Func<FilmRun, ImageFilter>> Films => new() {
        static run => new ImageFilter.Photographed(FilmPhotograph.Default with { Gauge = FilmGauge.Super8, Camera = FilmWear.Dusty, Print = FilmWear.Vintage }, run, Gamut.StandardRgb),
        static run => new ImageFilter.Worn(WornFilm.Damaged with { Gauge = FilmGauge.Super8, Leaks = [LightLeak.CameraBack] }, run, Gamut.StandardRgb),
    };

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

    // --- [MARKS]

    [Theory]
    [InlineData(FilmPlace.Strip, false, true, false)]
    [InlineData(FilmPlace.Gate, true, true, true)]
    public void AMarkOnTheStripPassesWithItsFrameAndOneInTheGateStays(FilmPlace place, bool before, bool on, bool after) {
        const int Frame = 24;
        FilmMarks speck = FilmMarks.Dust with {
            Place = place,
            Span = new FilmSpan { First = place is FilmPlace.Strip ? Frame : 0 },
            Density = 0f,
            Size = UnitsNet.Length.FromMillimeters(2),
            SizeSpread = 0f,
            Opacity = 3f,
        };
        WornFilm film = new(new FilmWear { Gate = s_still, Marks = [speck] });
        int middle = s_extent.Height / 2 * s_extent.Width + s_extent.Width / 2;

        bool[] dark = [.. Seq(Frame - 1, Frame, Frame + 1).Map(frame => Worn(film, frame / 24d)[middle].Y < 0.05f)];

        Assert.Equal([before, on, after], dark);
    }

    [Fact]
    public void LightThatLeakedInIsBrightestOnTheSideItCameFromAndRedWhereItCrossedTheBase() {
        LightLeak leak = LightLeak.CameraBack with { Exposure = 8f, Drift = UnitsNet.Length.Zero, Flicker = 0f, Width = UnitsNet.Length.FromMillimeters(30) };

        Vector4[] shown = Worn(new WornFilm(new FilmWear()) { Leaks = [leak] }, seconds: 0d);

        int row = s_extent.Height / 2 * s_extent.Width;
        (Vector4 near, Vector4 far) = (shown[row], shown[row + s_extent.Width - 1]);
        Assert.True(near.X > far.X && far.X >= 0.5f, $"{near} and {far}");
        Assert.True(near.X > near.Z, $"{near}");
    }

    // --- [BURNS]

    [Fact]
    public void WhatLiesBehindBurningFilmShowsThroughTheHoleOfAPhotographAlone() {
        FilmBurn burn = FilmBurn.Default with { Stop = FilmStop.Default with { Crawl = UnitsNet.Length.Zero } };
        PictureSequence sea = new(s_extent, 24d, static _ => TextureSamples.Pass(PixelSamples.Create(s_extent.Width, s_extent.Height, new Vector4(0f, 0.1f, 0.4f, 1f)), s_extent)) { Count = 1 };
        EffectContext scene = new EffectContext(s_extent, Gamut.StandardRgb, DisplayDevice.Srgb) with {
            Time = NodaTime.Duration.FromSeconds(60),
            Shot = new Shot(24d, static number => (UInt128)number, static (_, _) => (s_street, new EffectContext(s_extent, Gamut.StandardRgb, DisplayDevice.Srgb))),
            Clips = [("sea.mov", sea)],
        };
        double pixel = burn.Gauge.PictureWidth / UnitsNet.Length.FromMicrometers(s_extent.Width);
        int hottest = (int)(s_extent.Height / 2d + burn.Lamp.CenterY.Micrometers / pixel) * s_extent.Width + (int)(s_extent.Width / 2d + burn.Lamp.CenterX.Micrometers / pixel);

        (Vector4[] lamp, Vector4[] filled) = (Shown(burn), Shown(burn with { Behind = new Clip("sea.mov") }));

        Assert.True(lamp[hottest].X - filled[hottest].X > 0.5f && filled[hottest].Z > filled[hottest].X, $"{lamp[hottest]} and {filled[hottest]}");
        Expect.Close([lamp[0]], [filled[0]], 2e-3f);

        Vector4[] Shown(FilmBurn burning)
            => Drawn(EffectSamples.Chain(FilmPhotograph.Default with { Gauge = burning.Gauge, Burn = burning }).Graph(s_street, scene, EffectFiles.Create()).Run().Root, s_extent);
    }
}
