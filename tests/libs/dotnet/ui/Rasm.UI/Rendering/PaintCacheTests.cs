using Rasm.UI.Editing;
using Rasm.UI.Layout;
using Rasm.UI.Media;
using Rasm.UI.Rendering;
using Rasm.UI.Styling;
using Rasm.UI.Tests.Styling;
using Rasm.UI.Typography;
using SkiaSharp;
using Xunit;
using Xunit.Sdk;

namespace Rasm.UI.Tests.Rendering;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class PaintCacheTests {

    // --- [SLOTS]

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

    // --- [OFFSCREENS]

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
}
