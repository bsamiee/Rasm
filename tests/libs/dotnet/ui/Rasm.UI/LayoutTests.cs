using System.Numerics;
using CsCheck;
using Rasm.Testing;
using Rasm.UI.Controls.Primitives;
using Rasm.UI.Hosting;
using Rasm.UI.Input;
using Rasm.UI.Layout;
using Rasm.UI.Rendering;
using Rasm.UI.Styling;
using Rasm.UI.Typography;
using SkiaSharp;

namespace Rasm.UI.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class LayoutTests {

    // --- [SIZING_AND_DISTRIBUTION]

    [Fact]
    public void SizingSharedShrinksGrowTierBeforeFitAndLeavesFixedUnchanged() {
        Seq<Sizing> sizes = [
            new Sizing.Fixed(60f),
            new Sizing.Fit { Limits = Limits.Validated(20f, 100f).ThrowIfFail() },
            new Sizing.Grow(Factor.Unit) { Limits = Limits.Validated(10f, 200f).ThrowIfFail() },
        ];
        Seq<float> content = [60f, 80f, 80f];

        Seq<float> mildDeficit = Sizing.Shared(sizes, content, 170f);
        Assert.Equal(60f, mildDeficit[0], precision: 3);
        Assert.Equal(80f, mildDeficit[1], precision: 3);
        Assert.Equal(30f, mildDeficit[2], precision: 3);

        Seq<float> deepDeficit = Sizing.Shared(sizes, content, 120f);
        Assert.Equal(60f, deepDeficit[0], precision: 3);
        Assert.Equal(50f, deepDeficit[1], precision: 3);
        Assert.Equal(10f, deepDeficit[2], precision: 3);
    }

    [Fact]
    public void SizingSharedWaterFillsGrowWeightsRespectingMaxCaps() {
        Seq<Sizing> sizes = [
            new Sizing.Grow(Factor.Validated(1f).ThrowIfFail()) { Limits = Limits.Validated(0f, 50f).ThrowIfFail() },
            new Sizing.Grow(Factor.Validated(1f).ThrowIfFail()) { Limits = Limits.Validated(0f, 200f).ThrowIfFail() },
            new Sizing.Grow(Factor.Validated(2f).ThrowIfFail()) { Limits = Limits.Validated(0f, 200f).ThrowIfFail() },
        ];
        Seq<float> allocated = Sizing.Shared(sizes, [0f, 0f, 0f], 200f);

        Assert.Equal(50f, allocated[0], precision: 3);
        Assert.Equal(50f, allocated[1], precision: 3);
        Assert.Equal(100f, allocated[2], precision: 3);
    }

    [Fact]
    public void SizingSharedConservesSpaceAndRespectsLimitsAcrossGeneratedInputs() =>
        Gen.Float[1f, 5f].Select(Gen.Float[1f, 5f], Gen.Float[10f, 80f], Gen.Float[10f, 80f], Gen.Float[0f, 200f]).Sample(static (w1, w2, cap1, cap2, space) => {
            Limits lim1 = Limits.Validated(0f, cap1).ThrowIfFail();
            Limits lim2 = Limits.Validated(0f, cap2).ThrowIfFail();
            Seq<Sizing> sizes = [
                new Sizing.Grow(Factor.Validated(w1).ThrowIfFail()) { Limits = lim1 },
                new Sizing.Grow(Factor.Validated(w2).ThrowIfFail()) { Limits = lim2 },
            ];
            Seq<float> result = Sizing.Shared(sizes, [0f, 0f], space);
            Assert.InRange(result[0], 0f, cap1 + 1e-3f);
            Assert.InRange(result[1], 0f, cap2 + 1e-3f);
            Assert.Equal(float.Min(space, cap1 + cap2), result[0] + result[1], precision: 2);
        });

    [Fact]
    public void SizingSharedReturnsBasisOnInfiniteSpace() {
        Seq<Sizing> sizes = [new Sizing.Fixed(40f), Sizing.Fit.Content, new Sizing.Percent(Fraction.Half)];
        Seq<float> result = Sizing.Shared(sizes, [40f, 25f, 30f], float.PositiveInfinity);
        Assert.Equal([40f, 25f, 30f], result);
    }

    // --- [FLOW_AND_FLEX]

    [Fact]
    public void FlexWrapBreaksItemsIntoRowsAndChoicePicksFirstFittingAlternative() {
        using Shaping shaping = new();
        Host host = CoreStateTests.DefaultHost(size: new SKSize(110f, 200f));
        View wrapped = new View.Flex(PhysicalAxis.Horizontal, [
            new View.Box { Key = new Key.Named("a"), Width = new Sizing.Fixed(50f), Height = new Sizing.Fixed(20f) },
            new View.Box { Key = new Key.Named("b"), Width = new Sizing.Fixed(50f), Height = new Sizing.Fixed(20f) },
            new View.Box { Key = new Key.Named("c"), Width = new Sizing.Fixed(50f), Height = new Sizing.Fixed(20f) },
        ]) { Key = new Key.Named("wrap"), Wraps = true };
        Scene scene = Scene.Of(Cascade.Root(host.Theme, StyleSheet.Empty, host.Root), wrapped, host, shaping).ThrowIfFail();

        SKRect frameA = scene.Frame([new Key.Named("a")]).IfNone(SKRect.Empty);
        SKRect frameB = scene.Frame([new Key.Named("b")]).IfNone(SKRect.Empty);
        SKRect frameC = scene.Frame([new Key.Named("c")]).IfNone(SKRect.Empty);
        Assert.Equal(frameA.Top, frameB.Top, precision: 3);
        Assert.True(frameC.Top >= frameA.Bottom);

        View choice = new View.Choice(PhysicalAxis.Horizontal, [
            new View.Box { Key = new Key.Named("wide"), Width = new Sizing.Fixed(200f), Height = new Sizing.Fixed(20f) },
            new View.Box { Key = new Key.Named("narrow"), Width = new Sizing.Fixed(80f), Height = new Sizing.Fixed(20f) },
        ]);
        Scene chosen = Scene.Of(Cascade.Root(host.Theme, StyleSheet.Empty, host.Root), choice, host, shaping).ThrowIfFail();
        Assert.True(chosen.Frame([new Key.Named("narrow")]).IsSome);
        Assert.True(chosen.Frame([new Key.Named("wide")]).IsNone);
    }

    [Fact]
    public void FlexBaselineAlignsTextsOfDifferentFontSizes() {
        using Shaping shaping = new();
        Host host = CoreStateTests.DefaultHost(size: new SKSize(300f, 100f));
        View small = new View.Text([new Span("small")]) { Key = new Key.Named("small"), Role = StyleRole.Caption };
        View large = new View.Text([new Span("LARGE")]) { Key = new Key.Named("large"), Role = StyleRole.Title };
        View row = new View.Flex(PhysicalAxis.Horizontal, [small, large]) { Baseline = Baseline.First };
        Scene scene = Scene.Of(Cascade.Root(host.Theme, StyleSheet.Base, host.Root), row, host, shaping).ThrowIfFail();

        SKRect smallFrame = scene.Frame([new Key.Named("small")]).IfNone(SKRect.Empty);
        SKRect largeFrame = scene.Frame([new Key.Named("large")]).IfNone(SKRect.Empty);
        Assert.True(smallFrame.Top > largeFrame.Top);
    }

    [Fact]
    public void UniqueRejectsDuplicateSiblingKeysWithRepeatedFault() {
        using Shaping shaping = new();
        Host host = CoreStateTests.DefaultHost();
        View duplicate = new View.Flex(PhysicalAxis.Vertical, [
            new View.Box { Key = new Key.Named("dup"), Width = new Sizing.Fixed(20f), Height = new Sizing.Fixed(20f) },
            new View.Box { Key = new Key.Named("dup"), Width = new Sizing.Fixed(20f), Height = new Sizing.Fixed(20f) },
        ]);
        Fin<Mount> created = Mount.Create(host, StyleSheet.Empty, duplicate, shaping);
        Expect.FailedReason(created, UIReason.Repeated);
    }

    // --- [TRACKS_GRID_AND_LAZY]

    [Fact]
    public void GridPlacesCellSpansWithoutCollisionAndAutoStretchesTrailingCell() {
        using Shaping shaping = new();
        Host host = CoreStateTests.DefaultHost(size: new SKSize(300f, 120f));
        Tracks columns = new([new Sizing.Fixed(100f), new Sizing.Fixed(100f), new Sizing.Fixed(100f)]);
        View grid = new View.Grid(columns, [
            [
                new View.Box { Key = new Key.Named("tall"), Width = Sizing.Grow.Unit, Height = new Sizing.Fixed(60f), Spanning = new CellSpan(Columns: 1, Rows: 2) },
                new View.Box { Key = new Key.Named("r0c1"), Width = Sizing.Grow.Unit, Height = new Sizing.Fixed(30f) },
            ],
            [
                new View.Box { Key = new Key.Named("r1c1"), Width = Sizing.Grow.Unit, Height = new Sizing.Fixed(30f) },
                new View.Box { Key = new Key.Named("r1c2"), Width = Sizing.Grow.Unit, Height = new Sizing.Fixed(30f) },
            ],
        ]);
        Scene scene = Scene.Of(Cascade.Root(host.Theme, StyleSheet.Empty, host.Root), grid, host, shaping).ThrowIfFail();

        SKRect tall = scene.Frame([new Key.Named("tall")]).IfNone(SKRect.Empty);
        SKRect r0c1 = scene.Frame([new Key.Named("r0c1")]).IfNone(SKRect.Empty);
        SKRect r1c1 = scene.Frame([new Key.Named("r1c1")]).IfNone(SKRect.Empty);
        SKRect r1c2 = scene.Frame([new Key.Named("r1c2")]).IfNone(SKRect.Empty);

        Assert.Equal(0f, tall.Left, precision: 3);
        Assert.Equal(60f, tall.Height, precision: 3);
        Assert.Equal(100f, r0c1.Left, precision: 3);
        Assert.Equal(200f, r0c1.Width, precision: 3);
        Assert.Equal(100f, r1c1.Left, precision: 3);
        Assert.Equal(200f, r1c2.Left, precision: 3);
        Assert.False(SKRect.Intersect(tall, r1c1) is { Width: > 0f, Height: > 0f });
    }

    [Fact]
    public void LazyVirtualizesThreeViewportsAndAutoFillsColumns() {
        using Shaping shaping = new();
        Host host = CoreStateTests.DefaultHost(size: new SKSize(200f, 100f));
        Seq<Key> items = toSeq(Range(0, 100)).Map(static i => (Key)new Key.Ordinal((uint)i)).Strict();
        View.Lazy lazy = new(PhysicalAxis.Vertical, new Tracks([new Sizing.Fixed(50f)]) { AutoFill = true }, items) {
            Key = new Key.Named("list"),
            Extent = 20f,
            Realized = toHashMap(items.Take(8).Map(static key => (key, (View)new View.Box { Key = key, Height = new Sizing.Fixed(20f) }))),
        };
        View scroller = new View.Scroll(PhysicalAxis.Vertical, lazy) { Key = new Key.Named("scroll") };
        Scene scene = Scene.Of(Cascade.Root(host.Theme, StyleSheet.Empty, host.Root), scroller, host, shaping).ThrowIfFail();

        LayoutNode lazyNode = scene.Index[Seq<Key>(new Key.Named("list"))];
        Seq<Key> visible = Layouts.Visible(scene, lazyNode, lazy);
        Assert.NotEmpty(visible);
        Assert.Contains(items[0], visible);
        Assert.True(visible.Count < items.Count);

        SKRect reserved0 = Layouts.Reserved(lazyNode, lazy, items[0]).IfNone(SKRect.Empty);
        SKRect reserved4 = Layouts.Reserved(lazyNode, lazy, items[4]).IfNone(SKRect.Empty);
        Assert.Equal(20f, reserved0.Height, precision: 3);
        Assert.Equal(20f, reserved4.Top - reserved0.Top, precision: 3);
    }

    [Fact]
    public void LazyWithZeroExtentAndZeroGapDoesNotOverflowInLineAt() {
        using Shaping shaping = new();
        Host host = CoreStateTests.DefaultHost(size: new SKSize(200f, 0f));
        Seq<Key> items = [new Key.Ordinal(0), new Key.Ordinal(1), new Key.Ordinal(2)];
        View.Lazy lazy = new(PhysicalAxis.Vertical, new Tracks([new Sizing.Fixed(100f)]), items) {
            Key = new Key.Named("zero-list"),
            Extent = 0f,
        };
        View view = new Part.Choice(items, Selection.Empty, static _ => IO.pure(unit)).Drawn(
            static key => new View.Box { Key = key },
            PhysicalAxis.Vertical,
            new Tracks([new Sizing.Fixed(100f)]),
            []) with { Extent = 0f, Key = new Key.Named("zero-list") };

        Scene scene = Scene.Of(Cascade.Root(host.Theme, StyleSheet.Empty, host.Root), view, host, shaping).ThrowIfFail();
        LayoutNode lazyNode = scene.Layout;
        Seq<Key> visible = Layouts.Visible(scene, lazyNode, lazy);
        Assert.NotEmpty(visible);
    }

    // --- [SCROLLING_AND_PLACEMENT]

    [Fact]
    public void ScrollerRevealsTargetsSnapsToStopsAndHonorsKeepsEnd() {
        Overflow overflow = new(Content: 500f, Viewport: 100f);
        Assert.Equal(400f, overflow.Max);
        Assert.Equal(0f, overflow.Clamped(-20f));
        Assert.Equal(400f, overflow.Clamped(900f));

        Scroller scroller = new([], [], PhysicalAxis.Vertical, Value: 100f, overflow, ThumbRatio: 1f, Step: 40f) {
            Stops = [0f, 120f, 250f, 400f],
            KeepsEnd = true,
        };

        Assert.Equal(float.PositiveInfinity, scroller.Held(400f));
        Assert.Equal(150f, scroller.Held(150f));

        Assert.Equal(Some(120f), scroller.Navigated(new Bearing(PhysicalAxis.Vertical, 1, Granularity.Step)));
        Assert.Equal(Some(0f), scroller.Navigated(new Bearing(PhysicalAxis.Vertical, -1, Granularity.End)));
        Assert.Equal(Some(400f), scroller.Navigated(new Bearing(PhysicalAxis.Vertical, 1, Granularity.End)));
        Assert.True(scroller.Navigated(new Bearing(PhysicalAxis.Horizontal, 1, Granularity.Step)).IsNone);

        SKRect viewport = SKRect.Create(0f, 100f, 100f, 100f);
        Assert.Equal(-30f, scroller.Revealing(viewport, SKRect.Create(0f, 70f, 100f, 20f)), precision: 3);
        Assert.Equal(0f, scroller.Revealing(viewport, SKRect.Create(0f, 120f, 100f, 20f)), precision: 3);
        Assert.Equal(50f, scroller.Revealing(viewport, SKRect.Create(0f, 230f, 100f, 20f)), precision: 3);

        Assert.True(scroller.Scrolls(new Vector2(2f, 10f)));
        Assert.False(scroller.Scrolls(new Vector2(10f, 2f)));
    }

    [Fact]
    public void PlaceStickyHeaderClampsWithinScrollViewportAndTransformInverts() {
        using Shaping shaping = new();
        Host host = CoreStateTests.DefaultHost(size: new SKSize(200f, 100f));
        View sticky = new View.Box { Key = new Key.Named("header"), Width = Sizing.Grow.Unit, Height = new Sizing.Fixed(20f), Sticks = PhysicalAxis.Vertical };
        View body = new View.Box { Key = new Key.Named("body"), Width = Sizing.Grow.Unit, Height = new Sizing.Fixed(300f) };
        View content = new View.Flex(PhysicalAxis.Vertical, [sticky, body]) { Key = new Key.Named("content") };
        View scroll = new View.Scroll(PhysicalAxis.Vertical, content) { Key = new Key.Named("scroll") };

        Mount mounted = Mount.Create(host, StyleSheet.Empty, scroll, shaping).ThrowIfFail();
        Mount scrolled = mounted.Receive(new InputEvent.Scroll(new SKPoint(50f, 50f), Edit.Of(EditPhase.Step, new Vector2(0f, -60f))), Duration.FromMilliseconds(10));
        SKRect headerFrame = scrolled.Scene.Frame([new Key.Named("content"), new Key.Named("header")]).IfNone(SKRect.Empty);
        Assert.Equal(0f, headerFrame.Top, precision: 2);

        Place transformed = new(SKPoint.Empty, SKRect.Create(0f, 0f, 100f, 100f), None) {
            Transform = SKMatrix.CreateScaleTranslation(2f, 2f, 10f, 20f),
        };
        SKPoint local = transformed.Local(new SKPoint(30f, 50f)).IfNone(SKPoint.Empty);
        Assert.Equal(10f, local.X, precision: 3);
        Assert.Equal(15f, local.Y, precision: 3);
    }

    // --- [LAYERS]

    [Fact]
    public void LayerFlipsToOppositeEdgeWhenClippedAndPromotesOverflowingPopup() {
        using Shaping shaping = new();
        Host host = CoreStateTests.DefaultHost(size: new SKSize(200f, 100f));
        View anchor = new View.Box {
            Key = new Key.Named("anchor"),
            Width = new Sizing.Fixed(80f),
            Height = new Sizing.Fixed(20f),
            Align = UnitPoint.Bottom,
        };
        View flippingLayer = new View.Layer(new View.Box { Key = new Key.Named("menu"), Width = new Sizing.Fixed(80f), Height = new Sizing.Fixed(40f) }) {
            Key = new Key.Named("flip-layer"),
            Anchor = Some(Seq<Key>(new Key.Named("anchor"))),
            Side = UnitPoint.Bottom,
            Flips = true,
        };
        View nonFlippingLayer = new View.Layer(new View.Box { Key = new Key.Named("popup-menu"), Width = new Sizing.Fixed(80f), Height = new Sizing.Fixed(40f) }) {
            Key = new Key.Named("noflip-layer"),
            Anchor = Some(Seq<Key>(new Key.Named("anchor"))),
            Side = UnitPoint.Bottom,
            Flips = false,
        };

        View positioned = new View.Flex(PhysicalAxis.Vertical, [
            new View.Box { Height = new Sizing.Fixed(75f) },
            new View.Overlay(anchor, [flippingLayer, nonFlippingLayer]) { Key = new Key.Named("wrap") },
        ]);
        Scene scene = Scene.Of(Cascade.Root(host.Theme, StyleSheet.Empty, host.Root), positioned, host, shaping).ThrowIfFail();

        SKRect anchorRect = scene.Frame([new Key.Named("wrap"), new Key.Named("anchor")]).IfNone(SKRect.Empty);
        SKRect flippedRect = scene.Frame([new Key.Named("wrap"), new Key.Named("flip-layer")]).IfNone(SKRect.Empty);
        SKRect unflippedRect = scene.Frame([new Key.Named("wrap"), new Key.Named("noflip-layer")]).IfNone(SKRect.Empty);

        Assert.True(flippedRect.Bottom <= anchorRect.Top + 0.01f);
        Assert.True(unflippedRect.Top >= anchorRect.Bottom - 0.01f);

        LayoutNode noFlipNode = scene.Layers.Find(static l => l.Path.Last == Some<Key>(new Key.Named("noflip-layer"))).IfNone(scene.Layout);
        Option<Hosted> popup = LayerStack.Popup(noFlipNode, SKRect.Create(host.Size));
        Assert.True(popup.Exists(static hosted => hosted is Hosted.Popup));
    }
}
