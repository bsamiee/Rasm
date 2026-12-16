using System.Diagnostics.CodeAnalysis;
using System.Numerics;
using System.Text;
using System.Xml.Linq;
using Rasm.Testing;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Values;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Media;
using Rasm.UI.Mounting;
using Rasm.UI.Plotting;
using Rasm.UI.Rendering;
using Rasm.UI.Styling;
using Rasm.UI.Tests.Styling;
using Rasm.UI.Typography;
using SkiaSharp;
using Xunit;
using Xunit.Sdk;

namespace Rasm.UI.Tests.Rendering;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class RenderingTests {

    // --- [CAPTURE]

    [Fact]
    public async Task APlotSpriteSurvivesBothRasterAndVectorCapture() {
        using Shaping shaping = new();
        SKRect bounds = SKRect.Create(120f, 80f);
        float[] sizes = [1f];
        Figure.Points points = new([new Vector2(0.5f, 0.5f)]) { Sizes = new Samples(sizes) };
        StyleSheet sheet = new(HashMap((StyleRole.Series, new ViewStyle { Strokes = Seq(new Stroke(new ColorValue.Ink(Ink.Strong))) })));
        View view = new View.Plotted(PlotPlane.Cartesian.Unit, new Pinned(PlotPlane.Cartesian.Unit.Center, new View.Mark(points) { Style = new(StyleRole.Series) })) {
            Style = Look.None with { Rules = sheet },
        };

        using SKColorSpace srgb = SKColorSpace.CreateSrgb();
        SKImageInfo format = new(0, 0, SKColorType.Rgba8888, SKAlphaType.Premul, srgb);

        Mount mounted = Mount.Over(new Stage(bounds, 1f) { Panel = Some((UnitPoint.Start, bounds)) }, ThemeTests.Solved(ThemeTests.Appearance(shaping)), shaping)
            .Show([new PaneContent(new Key.Named("capture"), new Place.Panel(), Tier.Panel, view) { Entrance = Some<Entrance>(new Entrance.Cut()) }], NodaTime.Duration.Zero)
            .ThrowIfFail().Next;
        using SKImage raster = await Capture.Image(format).Run(Composed(mounted), 1f).RunAsync(TestContext.Current.CancellationToken);
        Assert.Equal(120, raster.Width);
        Assert.Equal(80, raster.Height);
        using SKPixmap captured = raster.PeekPixels();
        Assert.NotEqual(captured.GetPixelColor(0, 0), captured.GetPixelColor(60, 40));

        await using MemoryStream svgStream = new();
        await Capture.Svg(svgStream).Run(Composed(mounted), 1f).RunAsync(TestContext.Current.CancellationToken);
        svgStream.Position = 0;
        XElement svg = await XElement.LoadAsync(svgStream, LoadOptions.None, TestContext.Current.CancellationToken);
        Assert.Single(svg.Descendants(svg.GetDefaultNamespace() + "image"));
    }

    private static Composition Composed(Mount mount) => new(mount.Stage.Bounds.Size, mount.Panes.Map(static pane => (pane.Painting, pane.Frame, pane.Opacity)));

    // --- [PLOT_CACHES]

    [Fact]
    public void MarkSeparatesTheRampsOfIdenticalFiguresInThePaintCache() {
        using Shaping shaping = new();
        using SKColorSpace srgb = SKColorSpace.CreateSrgb();
        SKImageInfo info = new(64, 64, SKColorType.Rgba8888, SKAlphaType.Premul, srgb);
        using SKSurface surface = SKSurface.Create(info);
        using PaintCache cache = new(new PaintDevice.Raster(), info, new SKSurfaceProperties(SKPixelGeometry.Unknown));
        PlotFrame frame = PlotPlane.Cartesian.Unit.In(SKRect.Create(info.Size));
        PaintContext context = new(SKMatrix.Identity);
        float[] values = [0f, 1f];
        Figure.Field field = Figure.Field.Validated(2, 1, new Samples(values)).ThrowIfFail();
        Figure.Points points = new([new Vector2(0.25f, 0.5f), new Vector2(0.75f, 0.5f)]) { Values = field.Values };

        Assert.Equal((SKColors.Red, SKColors.Red), Render(SKColors.Red));
        Assert.Equal((SKColors.Blue, SKColors.Blue), Render(SKColors.Blue));

        (SKColor Field, SKColor Point) Render(SKColor rampColor) {
            StyleSheet sheet = new(HashMap((StyleRole.Series, new ViewStyle {
                Scale = new ColorRamp.Stepped([new Stop(new ColorValue.Fixed(((SKColorF)rampColor).ToUnicolour()), Fraction.MinValue)]),
                Strokes = Seq(new Stroke(new ColorValue.Ink(Ink.Strong))),
                Lengths = [(StyleLength.Stroke, new Metric.Points(12f))],
            })));
            return (Pixel(field), Pixel(points));

            SKColor Pixel(Figure figure) {
                LayoutNode laid = Laid(shaping, info.Size, new View.Mark(figure) { Style = new(StyleRole.Series) { Rules = sheet } });
                surface.Canvas.Clear(SKColors.Transparent);
                Marks.Mark(surface.Canvas, new PaintPass(cache, new Painting(laid, shaping, NodaTime.Duration.Zero)), laid, context, figure, frame);
                using SKPixmap pixels = surface.PeekPixels();
                return pixels.GetPixelColor(16, 32);
            }
        }
    }

    // --- [LABELS]

    [Fact]
    public void LabelPositionsSharedTypesettingAtEachOffset() {
        using Shaping shaping = new();
        SKImageInfo info = new(128, 64, SKColorType.Rgba8888, SKAlphaType.Premul);
        using SKSurface surface = SKSurface.Create(info);
        using PaintCache cache = new(new PaintDevice.Raster(), info, new SKSurfaceProperties(SKPixelGeometry.Unknown));
        Figure.Label label = new(new Figure.Path([new Vector2(0f, 0.5f), new Vector2(1f, 0.5f)]), ["Ink"]);
        LayoutNode.Text layout = Assert.IsType<LayoutNode.Text>(Laid(shaping, info.Size, new View.Mark(label) { Style = new(StyleRole.Label) }));
        PaintContext context = new(SKMatrix.Identity) { Plot = PlotPlane.Cartesian.Unit.In(SKRect.Create(info.Size)) };
        PaintPass pass = new(cache, new Painting(layout, shaping, NodaTime.Duration.Zero));
        const float Advance = 40f;

        Marks.Label(surface.Canvas, pass, layout, context, label, SKColors.Black);
        Marks.Label(surface.Canvas, pass, layout, context, label with { Offset = Advance }, SKColors.Black);
        Marks.Label(surface.Canvas, pass, layout, context, label with { Offset = info.Width + Advance }, SKColors.Black);

        float[] left = [.. cache.Labels.Values.Somes().Map(static blob => blob.Bounds.Left).Order()];
        Assert.Equal(2, left.Length);
        Assert.Equal(Advance, left[1] - left[0], tolerance: 0.25f);
    }

    private static LayoutNode Laid(Shaping shaping, SKSize size, View view) {
        SolvedTheme theme = ThemeTests.Solved(ThemeTests.Appearance(shaping));
        return Layouts.Arrange(new LayoutPass([], [], shaping, theme.Host.Format, Tier.Panel, size.Width), Cascade.Root(theme, theme.Over(Tier.Panel, None), Tier.Panel),
            new Key.Named("pane"), view, size);
    }

    // --- [OUTLINE]

    [Fact]
    public void ContinuousCurveWithOversizedCornerRadiusStaysWithinFrameBounds() {
        using Shaping shaping = new();
        StyleSheet sheet = new(HashMap((StyleRole.Card, new ViewStyle {
            Curve = CornerCurve.Continuous,
            Lengths = [(StyleLength.Radius, new Metric.Points(24f))],
        })));
        View box = new View.Layers {
            Key = new Key.Named("smooth"),
            Style = new(StyleRole.Card) { Rules = sheet },
            BoxSizing = new BoxSizing(new Sizing.Fixed(new Metric.Points(20f)), new Sizing.Fixed(new Metric.Points(20f))),
        };
        SolvedTheme theme = ThemeTests.Solved(ThemeTests.Appearance(shaping));
        LayoutNode laid = Layouts.Arrange(new LayoutPass([], [], shaping, theme.Host.Format, Tier.Panel, 60f), Cascade.Root(theme, theme.Over(Tier.Panel, None), Tier.Panel),
            new Key.Named("pane"), box, new SKSize(60f, 60f));
        using Slot<OutlineKey, Outline> outlines = new(static value => value.Dispose());

        LayoutNode smoothed = laid with { Corners = Corners.Validated(24f, 24f, 24f, 24f).ThrowIfFail() };
        Outline.Traced traced = Assert.IsType<Outline.Traced>(Outline.Of(outlines, smoothed, SKRect.Create(20f, 20f), 0f).ThrowIfFail());
        Assert.True(traced.Path.Bounds.Left >= -0.5f && traced.Path.Bounds.Top >= -0.5f);
        Assert.True(traced.Path.Bounds.Right <= 20.5f && traced.Path.Bounds.Bottom <= 20.5f);
    }

    // --- [SLOTS]

    [Fact]
    public void ReleasingTheOwnerCannotInvalidateAPictureHeldByThePainter() {
        using Shaping shaping = new();
        SKRect bounds = SKRect.Create(96f, 64f);
        SKImageInfo info = new(96, 64, SKColorType.Rgba8888, SKAlphaType.Premul);
        using SKSurface source = SKSurface.Create(info);
        source.Canvas.Clear(SKColors.Coral);
        using SKSurface target = SKSurface.Create(info);
        Atom<int> releases = Atom(0);
        ImageSource.Backed picture = new(info, device => device is PaintDevice.Raster
            ? source.Snapshot() : Fault.Of(UIReason.Refused, device), () => releases.Swap(static count => count + 1));
        Mount mount = Mount.Over(new Stage(bounds, 1f) { Panel = Some((UnitPoint.Start, bounds)) }, ThemeTests.Solved(ThemeTests.Appearance(shaping)), shaping)
            .Show([new PaneContent(new Key.Named("image"), new Place.Panel(), Tier.Panel, new View.Image(picture).Grown()) {
                Entrance = Some<Entrance>(new Entrance.Cut()),
            }], NodaTime.Duration.Zero).ThrowIfFail().Next;
        Painting painting = Assert.Single(mount.Panes).Painting;
        using (Painter painter = new(new PaintDevice.Raster(), info, new SKSurfaceProperties(SKPixelGeometry.Unknown))) {
            _ = painter.Draw(target.Canvas, painting, []).Run();
            picture.Dispose();
            Assert.Equal(0, releases.Value);
            target.Canvas.Clear(SKColors.Transparent);
            _ = painter.Draw(target.Canvas, painting, []).Run();
            using SKImage drawn = target.Snapshot();
            using SKPixmap pixels = drawn.PeekPixels();
            Assert.Equal(SKColors.Coral, pixels.GetPixelColor(48, 32));
        }
        Assert.Equal(1, releases.Value);
        Assert.True(picture.Retain().IsNone);
    }

    [Fact]
    public void ARefusedOpenReturnsTheBorrowedReference() {
        using Shaping shaping = new();
        SKRect bounds = SKRect.Create(96f, 64f);
        SKImageInfo info = new(96, 64, SKColorType.Rgba8888, SKAlphaType.Premul);
        Atom<int> releases = Atom(0);
        ImageSource.Backed picture = new(info, static _ => Fault.Of(UIReason.Unreadable, "frame"), () => releases.Swap(static count => count + 1));
        Mount mount = Mount.Over(new Stage(bounds, 1f) { Panel = Some((UnitPoint.Start, bounds)) }, ThemeTests.Solved(ThemeTests.Appearance(shaping)), shaping)
            .Show([new PaneContent(new Key.Named("image"), new Place.Panel(), Tier.Panel, new View.Image(picture).Grown()) {
                Entrance = Some<Entrance>(new Entrance.Cut()),
            }], NodaTime.Duration.Zero).ThrowIfFail().Next;
        using SKSurface target = SKSurface.Create(info);
        using Painter painter = new(new PaintDevice.Raster(), info, new SKSurfaceProperties(SKPixelGeometry.Unknown));
        Expect.FailedReason(painter.Draw(target.Canvas, Assert.Single(mount.Panes).Painting, []).RunSafe(), UIReason.Unreadable);
        picture.Dispose();

        Assert.Equal(1, releases.Value);
    }

    [Fact]
    public void TheLastConcurrentReaderReleasesTheBackingOnce() {
        Atom<int> releases = Atom(0);
        ImageSource.Backed picture = new(new SKImageInfo(1, 1), static _ => Fault.Of(UIReason.Refused, null), () => releases.Swap(static count => count + 1));
        ImageSource.Backed[] holders = [.. Enumerable.Range(0, 64).AsParallel().Select(_ => picture.Retain().ToSeq().Single())];
        holders.AsParallel().ForAll(static held => held.Dispose());
        Assert.Equal(0, releases.Value);
        picture.Dispose();

        Assert.Equal(1, releases.Value);
        Assert.True(picture.Retain().IsNone);
    }


    [Fact]
    public void NullColorSpaceKeepsLiveSrgbColorSpace() {
        SKImageInfo infoWithoutSpace = new(64, 64, SKColorType.Rgba8888, SKAlphaType.Premul);

        using PaintCache cache = new(new PaintDevice.Raster(), infoWithoutSpace, new SKSurfaceProperties(SKPixelGeometry.Unknown));
        Assert.NotEqual(IntPtr.Zero, cache.Space.Handle);
        Assert.True(cache.Space.GammaIsCloseToSrgb);

        using SKImage image = cache.Rasterized(new SKSize(16f, 16f), 1f, SKColorType.Rgba8888, static canvas => canvas.Clear(SKColors.CornflowerBlue))
            .IfNone(static () => throw FailException.ForFailure("expected rasterized image"));
        using SKPixmap pixels = image.PeekPixels();
        Assert.Equal(SKColors.CornflowerBlue, pixels.GetPixelColor(8, 8));
    }

    // --- [RETENTION]

    [Fact]
    public void RetainHandlesDuplicateIconArtAcrossMultipleArtFills() {
        using Shaping shaping = new();
        using SKData svg = SKData.CreateCopy("<svg xmlns='http://www.w3.org/2000/svg' width='16' height='16'><rect width='16' height='16' fill='red'/></svg>"u8);
        Icon.Art art = new("dup-art", svg);
        StyleSheet sheet = new(HashMap((StyleRole.Card, new ViewStyle {
            Fills = Seq<Material>(new Material.Art(art), new Material.Art(art)),
        })));
        View box = new View.Layers {
            Key = new Key.Named("dual-art"),
            Style = new(StyleRole.Card) { Rules = sheet },
            BoxSizing = new BoxSizing(new Sizing.Fixed(new Metric.Points(32f)), new Sizing.Fixed(new Metric.Points(32f))),
        };

        SolvedTheme theme = ThemeTests.Solved(ThemeTests.Appearance(shaping));
        LayoutNode laid = Layouts.Arrange(new LayoutPass([], [], shaping, theme.Host.Format, Tier.Panel, 64f), Cascade.Root(theme, theme.Over(Tier.Panel, None), Tier.Panel),
            new Key.Named("pane"), box, new SKSize(64f, 64f));
        using SKColorSpace srgb = SKColorSpace.CreateSrgb();
        SKImageInfo info = new(64, 64, SKColorType.Rgba8888, SKAlphaType.Premul, srgb);
        using PaintCache cache = new(new PaintDevice.Raster(), info, new SKSurfaceProperties(SKPixelGeometry.Unknown));

        Fin<Unit> retained = cache.Retain(new Painting(laid, shaping, NodaTime.Duration.Zero), 1f);
        Assert.True(retained.IsSucc);
        Assert.True(cache.Art(laid, art).IsSome);
    }

    // --- [DECODING]

    [Fact]
    public void LoadsSyntheticPngSvgLottieAndRejectsCorruptData() {
        using Shaping shaping = new();
        using SKColorSpace srgb = SKColorSpace.CreateSrgb();
        SKImageInfo info = new(64, 64, SKColorType.Rgba8888, SKAlphaType.Premul, srgb);

        using SKData garbage = SKData.CreateCopy("not an image"u8);
        Expect.FailedReason(ImageSource.Encoded.Validated(garbage), UIReason.Unreadable);

        using SKSurface sourceSurface = SKSurface.Create(new SKImageInfo(16, 12, SKColorType.Rgba8888, SKAlphaType.Premul, srgb));
        sourceSurface.Canvas.Clear(SKColors.MediumSeaGreen);
        using SKImage snapshot = sourceSurface.Snapshot();
        using SKData png = snapshot.Encode(SKEncodedImageFormat.Png, 100);
        ImageSource.Encoded encoded = ImageSource.Encoded.Validated(png).ThrowIfFail();
        Assert.Equal(16, encoded.Info.Width);
        Assert.Equal(12, encoded.Info.Height);

        Decoding decoding = new(info, shaping, static req => Optional(SKSurface.Create(req)));
        using Decoded decoded = decoding.Decode((encoded, new SKSizeI(16, 12))).ThrowIfFail();
        Assert.False(decoded.Animated);
        Assert.Equal(16, decoded.At(NodaTime.Duration.Zero).Width);

        using SKData svgData = SKData.CreateCopy("<svg xmlns='http://www.w3.org/2000/svg' width='20' height='20'><circle cx='10' cy='10' r='8' fill='currentColor'/></svg>"u8);
        Icon.Art svgGlyph = new("dot", svgData);
        using LoadedMedia loadedSvg = decoding.Load(new ArtKey.Vector(svgGlyph, Shaded: false, Some(SKColors.Red), [], [])).ThrowIfFail();
        Assert.False(loadedSvg.Animated);
        Assert.True(loadedSvg.Still.IsSome);

        using SKData lottieData = JsonData("""{"v":"5.7.4","fr":30,"ip":0,"op":30,"w":24,"h":24,"layers":[]}""");
        Icon.Art lottieGlyph = new("anim", lottieData);
        using LoadedMedia loadedLottie = decoding.Load(new ArtKey.Lottie(lottieGlyph, Shaded: false)).ThrowIfFail();
        Assert.True(loadedLottie.Animated);
        loadedLottie.Seek(NodaTime.Duration.FromMilliseconds(250));

        using SKData zeroLottieData = JsonData("""{"v":"5.7.4","fr":30,"ip":0,"op":0,"w":24,"h":24,"layers":[]}""");
        Icon.Art zeroLottieGlyph = new("zero-anim", zeroLottieData);
        using LoadedMedia zeroLottie = decoding.Load(new ArtKey.Lottie(zeroLottieGlyph, Shaded: false)).ThrowIfFail();
        zeroLottie.Seek(NodaTime.Duration.FromMilliseconds(100));
    }

    private static SKData JsonData([StringSyntax(StringSyntaxAttribute.Json)] string json) => SKData.CreateCopy(Encoding.UTF8.GetBytes(json));
}
