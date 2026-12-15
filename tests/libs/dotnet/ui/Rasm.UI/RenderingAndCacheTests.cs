using System.Diagnostics.CodeAnalysis;
using System.Numerics;
using System.Text;
using System.Xml.Linq;
using Rasm.Testing;
using Rasm.UI.Hosting;
using Rasm.UI.Layout;
using Rasm.UI.Media;
using Rasm.UI.Plotting;
using Rasm.UI.Rendering;
using Rasm.UI.Styling;
using Rasm.UI.Typography;
using SkiaSharp;
using Xunit.Sdk;

namespace Rasm.UI.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class RenderingAndCacheTests {

    // --- [SLOT_AND_PAINT_CACHE]

    [Fact]
    public void SlotEvictsUnreferencedEntriesAfterTwoGenerationsAndDisposesOnce() {
        Atom<Seq<int>> released = Atom(Seq<int>());
        Slot<string, int> slot = new(value => released.Swap(prior => prior.Add(value)));

        Assert.Equal(1, slot.GetOrAdd("a", static () => 1));
        Assert.Equal(2, slot.GetOrAdd("b", static () => 2));

        slot.Evict();
        Assert.Empty(released.Value);

        Assert.Equal(Some(1), slot.Find("a"));
        slot.Evict();
        Assert.Equal([2], released.Value);

        slot.Dispose();
        Assert.Equal([2, 1], released.Value);
    }

    [Fact]
    public void PaintCacheWithNullColorSpaceKeepsLiveSrgbColorSpace() {
        using Shaping shaping = new();
        SKImageInfo infoWithoutSpace = new(64, 64, SKColorType.Rgba8888, SKAlphaType.Premul);

        using PaintCache cache = new(new PaintDevice.Raster(), infoWithoutSpace, new SKSurfaceProperties(SKPixelGeometry.Unknown));
        Assert.NotEqual(IntPtr.Zero, cache.Space.Handle);
        Assert.True(cache.Space.GammaIsCloseToSrgb);

        using SKImage image = cache.Rasterized(new SKSize(16f, 16f), 1f, SKColorType.Rgba8888, static canvas => canvas.Clear(SKColors.CornflowerBlue))
            .IfNone(static () => throw FailException.ForFailure("expected rasterized image"));
        using SKPixmap pixels = image.PeekPixels();
        Assert.Equal(SKColors.CornflowerBlue, pixels.GetPixelColor(8, 8));
    }

    [Fact]
    public void PaintCacheRetainHandlesDuplicateIconArtAcrossMultipleArtFills() {
        using Shaping shaping = new();
        using SKData svg = SKData.CreateCopy("<svg xmlns='http://www.w3.org/2000/svg' width='16' height='16'><rect width='16' height='16' fill='red'/></svg>"u8);
        Icon.Art art = new("dup-art", svg);
        StyleSheet sheet = new(HashMap((StyleRole.Card, new ViewStyle {
            Fills = Seq<Material>(new Material.Art(art), new Material.Art(art)),
        })));
        View box = new View.Box { Key = new Key.Named("dual-art"), Role = StyleRole.Card, Width = new Sizing.Fixed(32f), Height = new Sizing.Fixed(32f) };

        Host host = CoreStateTests.DefaultHost(size: new SKSize(64f, 64f));
        Mount mounted = Mount.Create(host, sheet, box, shaping).ThrowIfFail();
        using SKColorSpace srgb = SKColorSpace.CreateSrgb();
        using PaintCache cache = new(new PaintDevice.Raster(), new SKImageInfo(64, 64, SKColorType.Rgba8888, SKAlphaType.Premul, srgb), new SKSurfaceProperties(SKPixelGeometry.Unknown));

        Fin<Unit> retained = cache.Retain(mounted.Scene, [], 1f);
        Assert.True(retained.IsSucc);
        Assert.True(cache.Art(mounted.Scene.Layout, art).IsSome);
    }

    [Fact]
    public void PlotPaintCachesSeparateTheRampsOfIdenticalMarks() {
        using Shaping shaping = new();
        using SKColorSpace srgb = SKColorSpace.CreateSrgb();
        SKImageInfo info = new(64, 64, SKColorType.Rgba8888, SKAlphaType.Premul, srgb);
        using SKSurface surface = SKSurface.Create(info);
        using PaintCache cache = new(new PaintDevice.Raster(), info, new SKSurfaceProperties(SKPixelGeometry.Unknown));
        Host host = CoreStateTests.DefaultHost(size: info.Size);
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
                Strokes = Seq(new Stroke(new ColorValue.Host(Token.CanvasText))),
                Metrics = HashMap((Metric.Stroke, 12f)),
            })));
            return (Pixel(field), Pixel(points));

            SKColor Pixel(Figure figure) {
                Mount mount = Mount.Create(host, sheet, new View.Mark(figure) { Role = StyleRole.Series }, shaping).ThrowIfFail();
                using Slot<OutlineKey, Outline> outlines = mount.Scene.Outlines;
                surface.Canvas.Clear(SKColors.Transparent);
                Marks.Mark(surface.Canvas, new PaintPass(cache, new Painting(mount.Scene.Layout, shaping, NodaTime.Duration.Zero)), mount.Scene.Layout, context, figure, frame);
                using SKPixmap pixels = surface.PeekPixels();
                return pixels.GetPixelColor(16, 32);
            }
        }
    }

    [Fact]
    public void PathLabelCachePositionsSharedTypesettingAtEachOffset() {
        using Shaping shaping = new();
        SKImageInfo info = new(128, 64, SKColorType.Rgba8888, SKAlphaType.Premul);
        using SKSurface surface = SKSurface.Create(info);
        using PaintCache cache = new(new PaintDevice.Raster(), info, new SKSurfaceProperties(SKPixelGeometry.Unknown));
        Figure.Label label = new(new Figure.Path([new Vector2(0f, 0.5f), new Vector2(1f, 0.5f)]), ["Ink"]);
        Mount mount = Mount.Create(CoreStateTests.DefaultHost(size: info.Size), StyleSheet.Base, new View.Mark(label) { Role = StyleRole.Label }, shaping).ThrowIfFail();
        using Slot<OutlineKey, Outline> outlines = mount.Scene.Outlines;
        LayoutNode.Text layout = Assert.IsType<LayoutNode.Text>(mount.Scene.Layout);
        PaintContext context = new(SKMatrix.Identity) { Plot = PlotPlane.Cartesian.Unit.In(SKRect.Create(info.Size)) };
        PaintPass pass = new(cache, new Painting(mount.Scene.Layout, shaping, NodaTime.Duration.Zero));
        const float Advance = 40f;

        Marks.Label(surface.Canvas, pass, layout, context, label, SKColors.Black);
        Marks.Label(surface.Canvas, pass, layout, context, label with { Offset = Advance }, SKColors.Black);
        Marks.Label(surface.Canvas, pass, layout, context, label with { Offset = info.Width + Advance }, SKColors.Black);

        float[] left = [.. cache.Labels.Values.Somes().Map(static blob => blob.Bounds.Left).Order()];
        Assert.Equal(2, left.Length);
        Assert.Equal(Advance, left[1] - left[0], tolerance: 0.25f);
    }

    // --- [CAPTURE]

    [Fact]
    public async Task CaptureDrawsOneMountAsImagePdfSvgWithPlotSpritesAndPicture() {
        using Shaping shaping = new();
        Host host = CoreStateTests.DefaultHost(size: new SKSize(120f, 80f));
        float[] sizes = [1f];
        Figure.Points points = new([new Vector2(0.5f, 0.5f)]) { Sizes = new Samples(sizes) };
        View view = new View.Plot(PlotPlane.Cartesian.Unit, [new View.Mark(points) { Role = StyleRole.Series }]);
        StyleSheet sheet = new(HashMap((StyleRole.Series, new ViewStyle { Strokes = Seq(new Stroke(new ColorValue.Host(Token.CanvasText))) })));

        using SKColorSpace srgb = SKColorSpace.CreateSrgb();
        SKImageInfo format = new(0, 0, SKColorType.Rgba8888, SKAlphaType.Premul, srgb);

        Mount mounted = Mount.Create(host, sheet, view, shaping).ThrowIfFail();
        using SKImage raster = Capture.Image(format).Run(Composed(mounted), 1f).Run();
        Assert.Equal(120, raster.Width);
        Assert.Equal(80, raster.Height);
        using SKPixmap captured = raster.PeekPixels();
        Assert.NotEqual(captured.GetPixelColor(0, 0), captured.GetPixelColor(60, 40));

        await using MemoryStream pdfStream = new();
        await Capture.Pdf(pdfStream, SKDocumentPdfMetadata.Default).Run(Composed(mounted), 1f).RunAsync(TestContext.Current.CancellationToken);
        Assert.StartsWith("%PDF-", Encoding.ASCII.GetString(pdfStream.ToArray(), 0, 5), StringComparison.Ordinal);

        await using MemoryStream svgStream = new();
        await Capture.Svg(svgStream).Run(Composed(mounted), 1f).RunAsync(TestContext.Current.CancellationToken);
        svgStream.Position = 0;
        XElement svg = await XElement.LoadAsync(svgStream, LoadOptions.None, TestContext.Current.CancellationToken);
        Assert.Single(svg.Descendants(svg.GetDefaultNamespace() + "image"));

        using SKPicture picture = Capture.Picture(format).Run(Composed(mounted), 1f).Run();
        Assert.False(picture.CullRect.IsEmpty);
    }

    // --- [DECODING]

    [Fact]
    public void DecodingLoadsSyntheticPngSvgLottieAndRejectsCorruptData() {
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

    private static Composition Composed(Mount mount)
        => new(mount.Panes.Fold(SKRect.Empty, static (all, pane) => SKRect.Union(all, pane.Frame)).Size, mount.Panes.Map(static pane => (pane.Painting, pane.Frame, pane.Opacity)));

    private static SKData JsonData([StringSyntax(StringSyntaxAttribute.Json)] string json)
        => SKData.CreateCopy(Encoding.UTF8.GetBytes(json));

    // --- [OUTLINES_SCENE_AND_PAINTER]

    [Fact]
    public void OutlineSmoothingWithOversizedCornerRadiusStaysWithinFrameBounds() {
        using Shaping shaping = new();
        StyleSheet sheet = new(HashMap((StyleRole.Card, new ViewStyle {
            Metrics = HashMap((Metric.Radius, 24f), (Metric.Smoothing, 0.8f)),
        })));
        View box = new View.Box { Key = new Key.Named("smooth"), Role = StyleRole.Card, Width = new Sizing.Fixed(20f), Height = new Sizing.Fixed(20f) };
        Host host = CoreStateTests.DefaultHost(size: new SKSize(60f, 60f));
        Scene scene = Scene.Of(Cascade.Root(host.Theme, sheet, host.Root), box, host, shaping).ThrowIfFail();

        LayoutNode smoothed = scene.Layout with { Corners = Corners.Validated(24f, 24f, 24f, 24f).ThrowIfFail() };
        using Outline outline = Outline.Of(scene.Outlines, smoothed, SKRect.Create(20f, 20f), 0f).ThrowIfFail();
        Outline.Traced traced = Assert.IsType<Outline.Traced>(outline);
        Assert.True(traced.Path.Bounds.Left >= -0.5f && traced.Path.Bounds.Top >= -0.5f);
        Assert.True(traced.Path.Bounds.Right <= 20.5f && traced.Path.Bounds.Bottom <= 20.5f);
    }

    [Fact]
    public void SceneTracksIncrementalDamagePropagatesGlassBackdropAndEnforcesModalHitTesting() {
        using Shaping shaping = new();
        Host host = CoreStateTests.DefaultHost(size: new SKSize(200f, 100f));
        View left = new View.Box { Key = new Key.Named("left"), Role = StyleRole.Button, Width = new Sizing.Fixed(80f), Height = new Sizing.Fixed(40f) };
        View right = new View.Box { Key = new Key.Named("right"), Role = StyleRole.Button, Width = new Sizing.Fixed(80f), Height = new Sizing.Fixed(40f) };
        View row = new View.Flex(PhysicalAxis.Horizontal, [left, right]) { Key = new Key.Named("row"), Role = StyleRole.Panel };

        Scene initial = Scene.Of(Cascade.Root(host.Theme, StyleSheet.Base, host.Root), row, host, shaping).ThrowIfFail();
        View updatedRow = new View.Flex(PhysicalAxis.Horizontal, [left, right.WithState(StyleState.Selected)]) { Key = new Key.Named("row"), Role = StyleRole.Panel };
        SceneChange changed = initial.Reconcile(updatedRow).ThrowIfFail();
        Assert.NotEmpty(changed.Damage);
        SKRect leftFrame = changed.Scene.Frame([new Key.Named("left")]).IfNone(static () => throw FailException.ForFailure("expected left frame"));
        Assert.True(changed.Damage.ForAll(rect => !rect.IntersectsWith(leftFrame)));

        View under = new View.Box { Key = new Key.Named("under"), Width = new Sizing.Fixed(100f), Height = new Sizing.Fixed(100f) };
        View glass = new View.Box { Key = new Key.Named("glass"), Role = StyleRole.Panel, States = [StyleState.Glass], Width = new Sizing.Fixed(50f), Height = new Sizing.Fixed(50f) };
        Scene glassScene = Scene.Of(Cascade.Root(host.Theme, StyleSheet.Base, host.Root), new View.Overlay(under, [glass]), host, shaping).ThrowIfFail();
        Seq<SKRect> propagated = glassScene.Sampled([SKRect.Create(52f, 10f, 10f, 10f)]);
        Assert.True(propagated.Count >= 2);

        View withModal = new View.Overlay(left, [
            new View.Layer(new View.Box { Key = new Key.Named("dialog"), Width = new Sizing.Fixed(40f), Height = new Sizing.Fixed(40f) }) {
                Key = new Key.Named("modal"),
                Anchor = None,
                Modal = true,
            },
        ]);
        Scene modalScene = Scene.Of(Cascade.Root(host.Theme, StyleSheet.Base, host.Root), withModal, host, shaping).ThrowIfFail();
        Assert.True(modalScene.Inert([new Key.Named("left")]));
        Assert.DoesNotContain(Seq<Key>(new Key.Named("left")), modalScene.Hit(new SKPoint(10f, 10f)));
    }
}
