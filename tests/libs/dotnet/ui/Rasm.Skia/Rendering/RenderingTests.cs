using System.Numerics;
using System.Runtime.InteropServices;
using Rasm.Editing;
using Rasm.Editing.Values;
using Rasm.Skia.Figures;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Motion;
using Rasm.Skia.Panels;
using Rasm.Skia.Rendering;
using Rasm.Skia.Sessions;
using Rasm.Skia.Styling;
using Rasm.Testing;
using SkiaSharp;
using Wacton.Unicolour;
using Wacton.Unicolour.Datasets;
using Xunit;

namespace Rasm.Skia.Tests.Rendering;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class RenderingTests(RasterFixture raster) {

    // --- [MOTION]

    [Fact]
    public void AShearedPictureKeepsItsSlantHalfwayThroughATranslation() {
        SKImageInfo info = raster.Format.WithSize(new SKSizeI(200, 120));
        using ImageSource.Still stripe = new(Snapshots.Draw(info, static canvas => {
            canvas.Clear(SKColors.Transparent);
            using SKPaint red = new() { Color = SKColors.Red };
            canvas.DrawRect(SKRect.Create(94f, 20f, 12f, 80f), red);
        }));
        NodaTime.Duration second = NodaTime.Duration.FromSeconds(1);
        StyleSheet motion = new(HashMap((StyleRole.Flex, new ViewStyle {
            Transition = Some<TimingCurve>(new TimingCurve.Eased(second, Easing.Linear)),
        })));
        PaneContent Positioned(float offset)
            => RasterFixture.Panel(new View.Layers(new View.Image(stripe).Grown()) {
                Key = new Key.Named(nameof(stripe)),
                Style = new(StyleRole.Flex) { Rules = motion, Transform = new SKMatrix(0.745f, -0.4f, offset, 0.152f, 0.335f, 0f, 0f, 0f, 1f) },
            }.Grown());

        Mount initial = raster.Stage(SKRect.Create(200f, 120f)).Show([Positioned(-48f)], NodaTime.Duration.Zero).ThrowIfFail().Next;
        Mount halfway = initial.Show([Positioned(48f)], second).ThrowIfFail().Next.Advance(NodaTime.Duration.FromMilliseconds(1500)).Next;
        using SKImage image = new ViewRenderer(halfway).Image(info, 1f).Run();
        using SKPixmap pixels = image.PeekPixels();

        Assert.Equal(SKColors.Red, pixels.GetPixelColor(100, 60));
        Assert.Equal(SKColors.Red, pixels.GetPixelColor(112, 50));
        Assert.NotEqual(SKColors.Red, pixels.GetPixelColor(88, 50));
        Assert.NotEqual(SKColors.Red, pixels.GetPixelColor(148, 60));
    }

    [Theory]
    [InlineData(0.4f, 0.6d, 0.15d)]
    [InlineData(0f, 1d, 0.15d)]
    [InlineData(-0.375f, 1.6d, 0.15d)]
    [InlineData(-0.96875f, 32d, 6.4d)]
    public void AFloatingPanesMotionFollowsTheDampedSpringEquation(float bounce, double damping, double seconds) {
        NodaTime.Duration response = NodaTime.Duration.FromMilliseconds(400);
        Theme declared = raster.Solved.Theme with {
            Metrics = raster.Solved.Theme.Metrics with { Stated = [(Gap.Float, 0f)] },
            Timing = new Timing { Move = new TimingCurve.Spring(response) { Bounce = Bounce.Validated(bounce).ThrowIfFail() } },
        };
        SolvedTheme theme = declared.Solved(raster.Host).ThrowIfFail();
        PaneContent pane = new(new Key.Ordinal(0), new Place.Floating(UnitPoint.Leading), Tier.Body, new View.Layers {
            Width = RasterFixture.Fixed(20f), Height = RasterFixture.Fixed(20f),
        }) { Entrance = Some<Entrance>(new Entrance.Cut()) };
        Mount initial = raster.Over(new Stage(SKRect.Create(120f, 80f), 1f), theme).Show([pane], NodaTime.Duration.Zero).ThrowIfFail().Next;
        Mount moving = initial.Show([pane with { Place = new Place.Floating(UnitPoint.Trailing) }], NodaTime.Duration.Zero).ThrowIfFail().Next;
        double Position(double time) => Assert.Single(moving.Advance(NodaTime.Duration.FromSeconds(time)).Next.Panes).Frame.Left / 100d;
        const double Interval = 0.002d;
        double before = Position(seconds - Interval);
        double at = Position(seconds);
        double after = Position(seconds + Interval);
        double velocity = (after - before) / (2d * Interval);
        double acceleration = (after - 2d * at + before) / (Interval * Interval);
        double rate = double.Tau / response.TotalSeconds;

        Assert.InRange(at, 0.1d, 0.98d);
        Assert.InRange(double.Abs(acceleration + 2d * damping * rate * velocity + rate * rate * (at - 1d)), 0d, 0.4d);
    }

    // --- [PAINTING]

    [Theory]
    [InlineData(1)]
    [InlineData(2)]
    public void ACapsuleClipsItsChildToTheSameShapeAtEitherCaptureScale(int scale) {
        SKRect bounds = SKRect.Create(96f, 48f);
        using ImageSource.Still red = raster.Solid(bounds, SKColors.Red);
        View view = new View.Layers(new View.Image(red).Grown()) {
            Style = RasterFixture.Styled(ViewStyle.Unpainted with { Shape = Some<Shape>(new Shape.Capsule()), Clips = true }),
        }.Grown();
        using SKImage image = raster.Still(view, bounds).Image(raster.Format, scale).Run();
        using SKPixmap pixels = image.PeekPixels();

        Assert.Equal(new SKSizeI(96 * scale, 48 * scale), image.Info.Size);
        Assert.Equal(SKColors.Red, pixels.GetPixelColor(48 * scale, 24 * scale));
        Assert.Equal(SKColors.Red, pixels.GetPixelColor(12 * scale, 12 * scale));
        Assert.Equal(byte.MinValue, pixels.GetPixelColor(3 * scale, 3 * scale).Alpha);
        Assert.Equal(byte.MinValue, pixels.GetPixelColor(92 * scale, 44 * scale).Alpha);
    }

    public static TheoryData<SKEncodedOrigin, int, int, SKColor, SKColor, SKColor, SKColor> Orientations
        => new() {
            { SKEncodedOrigin.TopRight, 96, 64, SKColors.Lime, SKColors.Red, SKColors.White, SKColors.Blue },
            { SKEncodedOrigin.BottomRight, 96, 64, SKColors.White, SKColors.Blue, SKColors.Lime, SKColors.Red },
            { SKEncodedOrigin.BottomLeft, 96, 64, SKColors.Blue, SKColors.White, SKColors.Red, SKColors.Lime },
            { SKEncodedOrigin.LeftTop, 64, 96, SKColors.Red, SKColors.Blue, SKColors.Lime, SKColors.White },
            { SKEncodedOrigin.RightTop, 64, 96, SKColors.Blue, SKColors.Red, SKColors.White, SKColors.Lime },
            { SKEncodedOrigin.RightBottom, 64, 96, SKColors.White, SKColors.Lime, SKColors.Blue, SKColors.Red },
            { SKEncodedOrigin.LeftBottom, 64, 96, SKColors.Lime, SKColors.White, SKColors.Red, SKColors.Blue },
        };

    [Theory(DisableDiscoveryEnumeration = true)]
    [MemberData(nameof(Orientations))]
    public void AnOrientedJpegPaintsAsymmetricQuadrantsAtTheirDisplayPositions(
        SKEncodedOrigin orientation, int width, int height, SKColor topLeft, SKColor topRight, SKColor bottomLeft, SKColor bottomRight) {
        using SKImage stored = Snapshots.Draw(raster.Format.WithSize(new SKSizeI(96, 64)), static canvas => {
            canvas.Clear(SKColors.White);
            using SKPaint paint = new() { Color = SKColors.Red };
            canvas.DrawRect(SKRect.Create(48f, 32f), paint);
            paint.Color = SKColors.Lime;
            canvas.DrawRect(SKRect.Create(48f, 0f, 48f, 32f), paint);
            paint.Color = SKColors.Blue;
            canvas.DrawRect(SKRect.Create(0f, 32f, 48f, 32f), paint);
        });
        using SKData jpeg = stored.Encode(SKEncodedImageFormat.Jpeg, 100);
        byte[] container = [
            .. jpeg.AsSpan()[..2],
            0xff, 0xe1, 0, 34, .. "Exif\0\0"u8,
            .. "II"u8, 42, 0, 8, 0, 0, 0,
            1, 0, 0x12, 1, 3, 0, 1, 0, 0, 0, (byte)orientation, 0, 0, 0, 0, 0, 0, 0,
            .. jpeg.AsSpan()[2..],
        ];
        using SKData oriented = SKData.CreateCopy(container);
        using ImageSource.Encoded encoded = ImageSource.Encoded.Validated(oriented).ThrowIfFail();
        View view = new View.Image(encoded).Grown();
        using SKImage image = raster.Still(view, SKRect.Create(width, height)).Image(raster.Format, 1f).Run();
        using SKPixmap pixels = image.PeekPixels();

        Assert.Equal(new SKSizeI(width, height), encoded.Info.Size);
        Assert.All(Seq((topLeft, width / 4, height / 4), (topRight, 3 * width / 4, height / 4),
            (bottomLeft, width / 4, 3 * height / 4), (bottomRight, 3 * width / 4, 3 * height / 4)), entry => {
                (SKColor expected, int x, int y) = entry;
                SKColor actual = pixels.GetPixelColor(x, y);
                Expect.Close(expected, actual, 6d, static (one, other) => Math.Max(Math.Abs(one.Red - other.Red),
                    Math.Max(Math.Abs(one.Green - other.Green), Math.Abs(one.Blue - other.Blue))));
                Assert.Equal(byte.MaxValue, actual.Alpha);
            });
    }

    [Fact]
    public void DamageRedrawLeavesPixelsOutsideItsRectangleUntouched() {
        SKImageInfo info = raster.Format.WithSize(new SKSizeI(64, 40));
        SKRect bounds = SKRect.Create(64f, 40f);
        View view = new View.Layers {
            Style = RasterFixture.Styled(ViewStyle.Unpainted with { Fills = Seq<Paint>(new ColorValue.Fixed(Css.Red)) }),
        }.Grown();
        Painting painting = Assert.Single(raster.Still(view, bounds).Panes).Painting;
        using SKSurface target = Snapshots.Raster(info);
        target.Canvas.Clear(SKColors.Blue);
        using PaneRenderer renderer = raster.Renderer(info);

        renderer.Render(target.Canvas, painting, PaneBackdrop.Empty, Some(Seq(SKRect.Create(19f, 6f, 28f, 17f)))).Run().Dispose();
        using SKPixmap pixels = target.PeekPixels();

        Assert.Equal(SKColors.Red, pixels.GetPixelColor(28, 13));
        Assert.Equal(SKColors.Blue, pixels.GetPixelColor(17, 13));
        Assert.Equal(SKColors.Blue, pixels.GetPixelColor(28, 25));
    }

    [Theory]
    [InlineData(false, false)]
    [InlineData(true, false)]
    [InlineData(true, true)]
    public void ABackdropAppliesFiltersOnlyToThePictureItCanSample(bool hasBehind, bool partial) {
        SKRect bounds = SKRect.Create(128f, 96f);
        SKImageInfo info = raster.Format.WithSize(SKRectI.Round(bounds).Size);
        ViewStyle frosted = ViewStyle.Unpainted with {
            Backdrop = Some<Backdrop>(new Backdrop.Blur(Gap.Cell) { Filters = [FilterEffect.Css.Validated(FilterFunction.Invert, 1f).ThrowIfFail()] }),
        };
        View view = new View.Layers { Style = RasterFixture.Styled(frosted) }.Grown();
        ViewRenderer still = raster.Still(view, bounds);
        using SKImage drawn = hasBehind
            ? Snapshots.Draw(info, canvas => {
                using ImageSource.Still behind = raster.Solid(bounds, SKColors.Cyan);
                using PaneRenderer renderer = raster.Renderer(info);
                SKRect coverage = partial ? SKRect.Inflate(bounds, -24f, 0f) : bounds;
                renderer.Render(canvas, Assert.Single(still.Panes).Painting, new PaneBackdrop { Behind = Some<(ImageSource, SKRect)>((behind, coverage)) }, Some(Seq<SKRect>())).Run().Dispose();
            })
            : still.Image(info, 1f).Run();
        using SKPixmap pixels = drawn.PeekPixels();

        Assert.Equal(hasBehind ? SKColors.Red : SKColors.White, pixels.GetPixelColor(64, 48));
        Assert.Equal(hasBehind && !partial ? SKColors.Red : SKColors.White, pixels.GetPixelColor(12, 48));
    }

    [Fact]
    public void ZeroContrastFindsPerceptualMidGrayOnALinearSurface() {
        SKRect bounds = SKRect.Create(32f, 24f);
        using SKColorSpace linear = SKColorSpace.CreateSrgbLinear();
        SKImageInfo info = new(32, 24, SKColorType.RgbaF16, SKAlphaType.Premul, linear);
        using ImageSource.Still source = raster.Solid(bounds, SKColors.Red);
        FilterEffect filter = FilterEffect.Css.Validated(FilterFunction.Contrast, 0f).ThrowIfFail();
        View view = new View.Image(source) { Style = RasterFixture.Styled(ViewStyle.Unpainted with { Filters = Seq(filter) }) }.Grown();
        using PaneRenderer renderer = raster.Renderer(info);
        using SKImage image = Snapshots.Draw(info, canvas => renderer.Render(canvas, raster.Still(view, bounds).Panes, bounds).Run().Dispose());
        using SKPixmap pixels = image.PeekPixels();
        SKColorF shown = pixels.GetPixelColorF(16, 12);

        Expect.Close(new Vector3(SKColorSpaceTransferFn.Srgb.Transform(0.5f)), new Vector3(shown.Red, shown.Green, shown.Blue), 0.002d);
    }

    [Fact]
    public void AnSvgStrokeClassKeepsTheInteriorUnfilled() {
        using SKData svg = SKData.CreateCopy("""
            <svg xmlns="http://www.w3.org/2000/svg" width="32" height="32">
              <rect width="32" height="32" fill="blue"/>
              <rect x="4" y="4" width="24" height="24" stroke-width="4" stroke="black" fill="none" class="edge"/>
            </svg>
            """u8);
        Paint.Art fill = new(new Icon.Art(nameof(fill), svg) { Classes = [(("edge", SKPaintStyle.Stroke), new ColorValue.Fixed(Css.Red))] });
        View box = new View.Layers { Style = RasterFixture.Styled(ViewStyle.Unpainted with { Fills = Seq<Paint>(fill) }) }.Grown();

        Assert.Equal((SKColors.Red, SKColors.Blue), raster.Read(box, SKRect.Create(32f, 32f), static pixels => (pixels.GetPixelColor(4, 16), pixels.GetPixelColor(16, 16))));
    }

    [Fact]
    public void TwoFillsOfTheSameHalfOpaqueArtAccumulateThreeQuartersCoverage() {
        using SKData svg = SKData.CreateCopy("<svg xmlns='http://www.w3.org/2000/svg' width='32' height='32'><rect width='32' height='32' fill='red' fill-opacity='.5'/></svg>"u8);
        Paint.Art fill = new(new Icon.Art(nameof(fill), svg));
        View box = new View.Layers { Style = RasterFixture.Styled(ViewStyle.Unpainted with { Fills = Seq<Paint>(fill, fill) }) }.Grown();

        Assert.InRange(raster.Read(box, SKRect.Create(32f, 32f), static pixels => pixels.GetPixelColor(16, 16).Alpha), (byte)190, (byte)192);
    }

    // --- [CAPTURE]

    [Fact]
    public void ARecordedPictureCanBeReopenedAfterTheCaptureCacheIsGone() {
        SKRect bounds = SKRect.Create(96f, 50f);
        View view = new View.Layers {
            Style = RasterFixture.Styled(ViewStyle.Unpainted with { Fills = Seq<Paint>(new ColorValue.Fixed(Css.Red)) }),
            Width = RasterFixture.Fixed(78f), Height = Sizing.Fill,
        };
        using SKPicture recorded = raster.Still(new View.Layers(View.Empty, view) { Align = UnitPoint.Trailing, Style = RasterFixture.Styled(ViewStyle.Unpainted) }.Grown(), bounds).Picture(raster.Format).Run();
        using SKData bytes = recorded.Serialize();
        using SKPicture reopened = SKPicture.Deserialize(bytes);
        using SKSurface target = Snapshots.Raster(raster.Format.WithSize(new SKSizeI(96, 50)));
        target.Canvas.Clear(SKColors.Transparent);
        target.Canvas.DrawPicture(reopened);
        using SKPixmap pixels = target.PeekPixels();

        Assert.Equal(SKColors.Red, pixels.GetPixelColor(48, 25));
        Assert.Equal(byte.MinValue, pixels.GetPixelColor(16, 25).Alpha);
    }

    [Fact]
    public void AnEmptyRasterCaptureIsRefusedByTheRenderer() => Expect.FailedReason(new View.Text("").Renderer(raster.Solved, SKSize.Empty), SkiaReason.Refused);

    [Fact]
    public void RasterFixturesCompositeSavedLayersAndKeepEarlierPixelsOnReuse() {
        using SKSurface surface = Snapshots.Raster(raster.Format.WithSize(new SKSizeI(4, 2)));
        using SKImage first = surface.Captured(static canvas => {
            canvas.Clear(SKColors.Red);
            canvas.ClipRect(SKRect.Create(2f, 2f));
            _ = canvas.SaveLayer();
            canvas.Clear(SKColors.Blue);
        });
        using SKImage second = surface.Captured(static canvas => canvas.Clear(SKColors.Lime));
        using SKPixmap earlier = first.PeekPixels();
        using SKPixmap later = second.PeekPixels();

        Assert.Equal(SKColors.Blue, earlier.GetPixelColor(0, 0));
        Assert.Equal(SKColors.Red, earlier.GetPixelColor(3, 0));
        Assert.Equal(SKColors.Lime, later.GetPixelColor(0, 0));
        Assert.Equal(SKColors.Lime, later.GetPixelColor(3, 0));
    }

    [Fact]
    public void AFailedRasterDrawingLeavesTheCallersCanvasStateAvailableForRetry() {
        using SKSurface surface = Snapshots.Raster(raster.Format.WithSize(new SKSizeI(4, 2)));
        surface.Canvas.Translate(1f, 0f);

        Assert.Throws<InvalidOperationException>(() => {
            using SKImage rejected = surface.Captured(static canvas => {
                canvas.Translate(1f, 0f);
                canvas.ClipRect(SKRect.Empty);
                throw new InvalidOperationException();
            });
        });

        using SKImage image = surface.Captured(static canvas => {
            canvas.Clear(SKColors.Red);
            using SKPaint blue = new() { Color = SKColors.Blue };
            canvas.DrawRect(SKRect.Create(1f, 1f), blue);
        });
        using SKPixmap pixels = image.PeekPixels();

        Assert.Equal(SKColors.Red, pixels.GetPixelColor(0, 0));
        Assert.Equal(SKColors.Blue, pixels.GetPixelColor(1, 0));
        Assert.Equal(SKColors.Red, pixels.GetPixelColor(2, 0));
    }

    // --- [COLOR]

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void OnlyPrimariesOutsideStandardRgbRequireAWiderSurface(bool wide) {
        RgbConfiguration rgb = wide ? RgbConfiguration.DisplayP3 : RgbConfiguration.StandardRgb;
        RgbConfiguration linear = new(rgb.ChromaticityR, rgb.ChromaticityG, rgb.ChromaticityB, rgb.WhitePoint, identity, identity);
        Theme theme = raster.Solved.Theme with { ColorScheme = raster.Host.ColorScheme with { Gamut = new Configuration(linear) } };
        ViewRenderer still = raster.Still(new View.Layers().Grown(), SKRect.Create(64f, 48f), theme.Solved(raster.Host).ThrowIfFail());

        Assert.Equal(wide, Assert.Single(still.Panes).Painting.Extended);
    }

    [Fact]
    public void ALinearExtendedPictureKeepsItsHighlightsWhenCapturedWithEncodedGamma() {
        using SKColorSpace linear = SKColorSpace.CreateSrgbLinear();
        SKImageInfo target = raster.Format.WithColorSpace(linear);
        SKImageInfo stored = target.WithSize(new SKSizeI(1, 1)).WithColorType(SKColorType.RgbaF16);
        ReadOnlySpan<Half> texel = [(Half)2f, (Half)0.25f, (Half)0.5f, (Half)1f];
        SKImage copied = SKImage.FromPixelCopy(stored, MemoryMarshal.AsBytes(texel));
        Assert.NotNull(copied);
        using ImageSource.Still source = new(copied);
        View view = new View.Image(source).Grown();
        using SKImage image = raster.Still(view, SKRect.Create(24f, 16f)).Image(target, 1f).Run();
        using SKPixmap pixels = image.PeekPixels();
        SKColorF shown = pixels.GetPixelColorF(12, 8);

        Assert.Equal(SKColorType.RgbaF16, image.ColorType);
        static float Encoded(float linear) => 1.055f * float.Pow(linear, 1f / 2.4f) - 0.055f;
        Expect.Close(new Vector4(Encoded(2f), Encoded(0.25f), Encoded(0.5f), 1f), new Vector4(shown.Red, shown.Green, shown.Blue, shown.Alpha), 0.004d);
    }

    // --- [FIELDS]

    [Theory]
    [InlineData(true, 0.25f)]
    [InlineData(false, 1f)]
    public void FiniteExtremesKeepBothEndpointColorsEvenWhenTheirDifferenceOverflows(bool mapped, float high) {
        PlotPlane.Cartesian square = PlotPlane.Cartesian.Unit;
        PlotPlane plane = mapped
            ? PlotPlane.Mapped.Validated(square.X, square.Y, identity, identity, static (_, _) => SKRect.Create(1f, 1f)).ThrowIfFail()
            : square;
        Figure.Field field = Figure.Field.Validated(2, 1, new Samples(new[] { float.MinValue, high * float.MaxValue })).ThrowIfFail();
        ViewStyle colors = ViewStyle.Unpainted with {
            Scale = new ColorRamp.Stepped([new RampStop(Css.Red, Fraction.MinValue), new RampStop(Css.Blue, Fraction.Half)]),
        };
        View mark = new View.Mark(field) { Style = RasterFixture.Styled(colors) }.Grown();
        View plot = new View.Plotted(plane, new Positioned(plane.Center, mark) { Span = Vector2.One }).Grown();

        Assert.Equal((SKColors.Red, SKColors.Blue), raster.Read(plot, SKRect.Create(64f, 64f),
            static pixels => (pixels.GetPixelColor(16, 32), pixels.GetPixelColor(48, 32))));
    }

    [Fact]
    public void AReusedPainterDoesNotReuseThePreviousValueRampForTheSameFigure() {
        SKRect bounds = SKRect.Create(64f, 64f);
        SKImageInfo info = raster.Format.WithSize(new SKSizeI(64, 64));
        using SKSurface surface = Snapshots.Raster(info);
        using PaneRenderer renderer = raster.Renderer(info);
        float[] values = [0f, 1f];
        Figure.Field field = Figure.Field.Validated(2, 1, new Samples(values)).ThrowIfFail();

        Assert.Equal(SKColors.Red, Render(Css.Red));
        Assert.Equal(SKColors.Blue, Render(Css.Blue));

        SKColor Render(Unicolour color) {
            StyleSheet sheet = new(HashMap((StyleRole.Series, ViewStyle.Unpainted with {
                Scale = new ColorRamp.Stepped([new RampStop(color, Fraction.MinValue)]),
            })));
            View mark = new View.Mark(field) { Style = new(StyleRole.Series) { Rules = sheet } }.Grown();
            View plot = new View.Plotted(PlotPlane.Cartesian.Unit, new Positioned(PlotPlane.Cartesian.Unit.Center, mark) { Span = new Vector2(1f, 1f) }).Grown();
            Painting painting = Assert.Single(raster.Still(plot, bounds).Panes).Painting;
            renderer.Render(surface.Canvas, painting, PaneBackdrop.Empty, Some(Seq(bounds))).Run().Dispose();
            using SKPixmap pixels = surface.PeekPixels();

            return pixels.GetPixelColor(16, 32);
        }
    }

    // --- [OWNERSHIP]

    [Fact]
    public void ReleasingTheOwnerKeepsThePaintersPixelsAliveUntilItsLeaseEnds() {
        SKImageInfo info = raster.Format.WithSize(new SKSizeI(96, 64));
        using SKSurface target = Snapshots.Raster(info);
        int releases = 0;
        using (PaneRenderer renderer = raster.Renderer(info)) {
            Painting painting;
            using (ImageSource.Backed picture = new(info, _ => Snapshots.Draw(info, static canvas => canvas.Clear(SKColors.Coral)), () => Interlocked.Increment(ref releases))) {
                painting = Assert.Single(raster.Still(new View.Image(picture).Grown(), SKRect.Create(info.Width, info.Height)).Panes).Painting;
                renderer.Render(target.Canvas, painting, PaneBackdrop.Empty, Some(Seq<SKRect>())).Run().Dispose();
            }

            Assert.Equal(0, releases);
            target.Canvas.Clear(SKColors.Transparent);

            renderer.Render(target.Canvas, painting, PaneBackdrop.Empty, Some(Seq<SKRect>())).Run().Dispose();
            using SKPixmap pixels = target.PeekPixels();

            Assert.Equal(SKColors.Coral, pixels.GetPixelColor(48, 32));
        }

        Assert.Equal(1, releases);
    }

    [Fact]
    public void ARefusedPictureOpenDoesNotLeakItsLease() {
        SKImageInfo info = raster.Format.WithSize(new SKSizeI(96, 64));
        int releases = 0;
        using SKSurface target = Snapshots.Raster(info);
        using PaneRenderer renderer = raster.Renderer(info);
        using (ImageSource.Backed picture = new(info, static _ => Fault.Of(SkiaReason.Unreadable, nameof(ImageSource)), () => Interlocked.Increment(ref releases))) {
            Painting painting = Assert.Single(raster.Still(new View.Image(picture).Grown(), SKRect.Create(info.Width, info.Height)).Panes).Painting;
            Expect.FailedReason(renderer.Render(target.Canvas, painting, PaneBackdrop.Empty, Some(Seq<SKRect>())).RunSafe(), SkiaReason.Unreadable);
        }

        Assert.Equal(1, releases);
    }

    [Fact]
    public async Task ConcurrentReaderDisposalReleasesTheBackingOnlyAfterTheLastReader() {
        int releases = 0;
        ImageSource.Backed picture = new(new SKImageInfo(1, 1), static _ => Fault.Of(SkiaReason.Refused, nameof(ImageSource)), () => Interlocked.Increment(ref releases));
        ImageSource.Backed[] readers = await Fixtures.TogetherAsync([.. Enumerable.Range(0, 24)
            .Select(_ => fun(() => Task.FromResult(picture.Retain().IfNone(static () => throw new InvalidOperationException()))))]);

        picture.Dispose();
        Assert.Equal(0, Volatile.Read(ref releases));
        await Fixtures.TogetherAsync([.. readers.Concat(readers).Select(held => fun(() => {
            held.Dispose();
            return Task.FromResult(unit);
        }))]);

        picture.Dispose();
        Assert.Equal(1, Volatile.Read(ref releases));
        Assert.True(picture.Retain().IsNone);
    }
}
